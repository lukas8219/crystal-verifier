require "./spec_helper"
require "file_utils"
require "../src/frontend"
require "../src/analysis/lock_propagation"
require "../src/analysis/monitor_analyzer"
require "../src/analysis/mt_auditor"

private def with_yield_cir_module(source : String, &)
  dir = File.tempname("cv_fp_yield_")
  FileUtils.mkdir_p(dir)
  path = File.join(dir, "app.cr")
  File.write(path, source)
  begin
    analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
    yield mod
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def yspan(line : Int32 = 1) : CIR::Span
  CIR::Span.new("queue.cr", line, 1)
end

private def yfn(
  id : String,
  owner : String,
  name : String,
  body : Array(CIR::Stmt) = [] of CIR::Stmt,
  params : Array(CIR::Param) = [] of CIR::Param,
) : CIR::Function
  CIR::Function.new(
    id: id,
    owner: owner,
    name: name,
    params: params,
    return_type: "Nil",
    effects: [] of CIR::Effect,
    body: body,
    span: yspan,
  )
end

private def ystmt_yield(line : Int32 = 1) : CIR::Stmt
  CIR::Stmt.new(
    kind: "yield",
    expr: CIR::Expr.new(kind: "yield", type_name: "Unknown", name: "yield", span: yspan(line)),
    span: yspan(line),
  )
end

private def ysync(lock_name : String, body : Array(CIR::Stmt), line : Int32 = 1) : CIR::Stmt
  CIR::Stmt.new(kind: "sync", lock_name: lock_name, body: body, span: yspan(line))
end

private def find_all_stmts(stmts : Array(CIR::Stmt), acc : Array(CIR::Stmt) = [] of CIR::Stmt) : Array(CIR::Stmt)
  stmts.each do |s|
    acc << s
    if c = s.cond
      find_all_stmts_in_expr(c, acc)
    end
    if e = s.expr
      find_all_stmts_in_expr(e, acc)
    end
    find_all_stmts(s.body, acc)
    find_all_stmts(s.else_body, acc)
    find_all_stmts(s.ensure_body, acc)
  end
  acc
end

private def find_all_stmts_in_expr(expr : CIR::Expr, acc : Array(CIR::Stmt)) : Nil
  if t = expr.target
    find_all_stmts_in_expr(t, acc)
  end
  expr.args.each { |a| find_all_stmts_in_expr(a, acc) }
  if blk = expr.inlined_block
    find_all_stmts(blk, acc)
  end
end

private def find_all_exprs(stmts : Array(CIR::Stmt), acc : Array(CIR::Expr) = [] of CIR::Expr) : Array(CIR::Expr)
  stmts.each do |s|
    if c = s.cond
      find_all_exprs_tree(c, acc)
    end
    if e = s.expr
      find_all_exprs_tree(e, acc)
    end
    find_all_exprs(s.body, acc)
    find_all_exprs(s.else_body, acc)
    find_all_exprs(s.ensure_body, acc)
  end
  acc
end

private def find_all_exprs_tree(expr : CIR::Expr, acc : Array(CIR::Expr)) : Nil
  acc << expr
  if t = expr.target
    find_all_exprs_tree(t, acc)
  end
  expr.args.each { |a| find_all_exprs_tree(a, acc) }
  if blk = expr.inlined_block
    find_all_exprs(blk, acc)
  end
end

describe "FP reduction: callee-locked yield propagation" do
  it "lowers Crystal::Yield in statement and expression positions and computes yield lock summaries" do
    source = <<-CR
      require "mutex"

      class Queue
        def initialize
          @unack_lock = Mutex.new
          @msg_store_lock = Mutex.new
          @count = 0
        end

        def notify_has_capacity(&)
          @unack_lock.synchronize do
            yield
          end
        end

        def shift_with_lease?(lock : Mutex, &)
          lock.synchronize do
            val = yield 42
            val
          end
        end

        def run
          notify_has_capacity do
            helper
          end
          shift_with_lease?(@msg_store_lock) do |n|
            helper_lease(n)
          end
        end

        private def helper
          @count += 1
        end

        private def helper_lease(n : Int32)
          @count += n
        end
      end

      q = Queue.new
      q.run
      CR

    with_yield_cir_module(source) do |mod|
      notify_fn = mod.functions.find { |f| f.id == "Queue#notify_has_capacity" }.not_nil!
      notify_fn.effects.should contain(CIR::Effect::CanYield)
      notify_stmts = find_all_stmts(notify_fn.body)
      yield_stmt = notify_stmts.find { |s| s.kind == "yield" }
      yield_stmt.should_not be_nil
      yield_stmt.not_nil!.expr.try(&.kind).should eq("yield")
      yield_stmt.not_nil!.expr.try(&.name).should eq("yield")

      shift_fn = mod.functions.find { |f| f.id == "Queue#shift_with_lease?" }.not_nil!
      shift_fn.effects.should contain(CIR::Effect::CanYield)
      shift_exprs = find_all_exprs(shift_fn.body)
      yield_expr = shift_exprs.find { |e| e.kind == "yield" }
      yield_expr.should_not be_nil
      yield_expr.not_nil!.name.should eq("yield")
      yield_expr.not_nil!.args.size.should eq(1)

      yield_locks = CrystalVerifier::Analysis::LockPropagation.compute_yield_locks(mod)

      notify_summary = yield_locks[{"Queue", "notify_has_capacity"}]?
      notify_summary.should_not be_nil
      notify_summary.not_nil!.self_locks.should eq(Set{"@unack_lock"})
      notify_summary.not_nil!.param_lock_indices.should be_empty

      shift_summary = yield_locks[{"Queue", "shift_with_lease?"}]?
      shift_summary.should_not be_nil
      shift_summary.not_nil!.self_locks.should be_empty
      shift_summary.not_nil!.param_lock_indices.should eq(Set{0})

      prop = CrystalVerifier::Analysis::LockPropagation.compute(mod)
      prop["Queue#helper"]?.should eq(Set{"@unack_lock"})
      prop["Queue#helper_lease"]?.should eq(Set{"@msg_store_lock"})
    end
  end

  it "uses must-intersection across multiple yield sites in the same method" do
    source = <<-CR
      require "mutex"

      class Mixed
        def initialize
          @lock = Mutex.new
        end

        def partial(flag : Bool, &)
          if flag
            @lock.synchronize do
              yield
            end
          else
            yield
          end
        end
      end

      m = Mixed.new
      m.partial(true) { }
      CR

    with_yield_cir_module(source) do |mod|
      yield_locks = CrystalVerifier::Analysis::LockPropagation.compute_yield_locks(mod)
      yield_locks[{"Mixed", "partial"}]?.should be_nil
    end
  end

  it "resets held locks on spawn inside synchronize before yield" do
    mod_stmt = CIR::Module.new(
      entrypoint: "queue.cr",
      drift_hash: "yield-spawn-stmt",
      functions: [
        yfn("Queue#bad_spawn_stmt", "Queue", "bad_spawn_stmt", [
          ysync("@lock", [
            CIR::Stmt.new(kind: "spawn", body: [ystmt_yield], span: yspan(2)),
          ]),
        ]),
      ],
    )
    CrystalVerifier::Analysis::LockPropagation.compute_yield_locks(mod_stmt).should be_empty

    mod_call = CIR::Module.new(
      entrypoint: "queue.cr",
      drift_hash: "yield-spawn-call",
      functions: [
        yfn("Queue#bad_spawn_call", "Queue", "bad_spawn_call", [
          ysync("@lock", [
            CIR::Stmt.new(
              kind: "expr",
              expr: CIR::Expr.new(
                kind: "call",
                type_name: "Fiber",
                name: "spawn",
                inlined_block: [ystmt_yield],
                span: yspan(2),
              ),
              span: yspan(2),
            ),
          ]),
        ]),
      ],
    )
    CrystalVerifier::Analysis::LockPropagation.compute_yield_locks(mod_call).should be_empty
  end

  it "propagates locks through nested yield wrappers via fixed-point" do
    source = <<-CR
      require "mutex"

      class Nested
        def initialize
          @lock = Mutex.new
        end

        def inner(&)
          @lock.synchronize do
            yield
          end
        end

        def outer(&)
          inner do
            yield
          end
        end
      end

      n = Nested.new
      n.outer { }
      CR

    with_yield_cir_module(source) do |mod|
      yield_locks = CrystalVerifier::Analysis::LockPropagation.compute_yield_locks(mod)
      yield_locks[{"Nested", "inner"}]?.try(&.self_locks).should eq(Set{"@lock"})
      yield_locks[{"Nested", "outer"}]?.try(&.self_locks).should eq(Set{"@lock"})
    end
  end

  it "does not leak callee self_locks on non-self receiver while still resolving param lock ivar args" do
    yield_locks = {
      {"Queue", "notify_has_capacity"} => CrystalVerifier::Analysis::YieldLockSummary.new(
        self_locks: Set{"@unack_lock"},
      ),
      {"Queue", "shift_with_lease?"} => CrystalVerifier::Analysis::YieldLockSummary.new(
        param_lock_indices: Set{0},
      ),
    }

    caller_fn = yfn("Other#run", "Other", "run")
    other_target = CIR::Expr.new(kind: "var", type_name: "Queue", name: "q", span: yspan)

    self_lock_call = CIR::Expr.new(
      kind: "call",
      type_name: "Nil",
      name: "notify_has_capacity",
      target: other_target,
      inlined_block: [] of CIR::Stmt,
      span: yspan,
    )
    CrystalVerifier::Analysis::LockPropagation.resolve_block_locks(
      yield_locks,
      caller_fn,
      self_lock_call,
      {"q" => "Queue"},
      Set{"q"},
    ).should be_empty

    param_lock_call = CIR::Expr.new(
      kind: "call",
      type_name: "Nil",
      name: "shift_with_lease?",
      target: other_target,
      args: [CIR::Expr.new(kind: "ivar", type_name: "Mutex", name: "@my_lock", span: yspan)],
      inlined_block: [] of CIR::Stmt,
      span: yspan,
    )
    CrystalVerifier::Analysis::LockPropagation.resolve_block_locks(
      yield_locks,
      caller_fn,
      param_lock_call,
      {"q" => "Queue"},
      Set{"q"},
    ).should eq(["@my_lock"])
  end

  it "ignores reassigned lock parameters when computing param_lock_indices" do
    mod = CIR::Module.new(
      entrypoint: "queue.cr",
      drift_hash: "yield-reassigned-param",
      functions: [
        yfn(
          "Queue#reassigned",
          "Queue",
          "reassigned",
          [
            CIR::Stmt.new(
              kind: "assign",
              target: "lock",
              expr: CIR::Expr.new(kind: "ivar", type_name: "Mutex", name: "@other", span: yspan(1)),
              span: yspan(1),
            ),
            ysync("lock", [ystmt_yield(2)], line: 2),
          ],
          params: [CIR::Param.new("lock", "Mutex")],
        ),
      ],
    )
    CrystalVerifier::Analysis::LockPropagation.compute_yield_locks(mod).should be_empty
  end

  it "eliminates MT007 and MT002 inside callee-locked yield blocks while keeping spawn flagged" do
    source = <<-CR
      require "mutex"

      class Queue
        def initialize
          @unack_lock = Mutex.new
          @msg_store_lock = Mutex.new
          @unacked = Deque(Int32).new
          @msg_store = Deque(Int32).new
        end

        def notify_has_capacity(&)
          @unack_lock.synchronize do
            yield
          end
        end

        def shift_with_lease?(lock : Mutex, &)
          lock.synchronize do
            yield
          end
        end

        def run
          notify_has_capacity do
            @unacked.size
          end
          shift_with_lease?(@msg_store_lock) do
            @msg_store.shift?
          end
          spawn do
            @unacked << 1
            @msg_store << 2
          end
        end

        def bad_spawn_in_yield
          notify_has_capacity do
            spawn do
              @unacked.size
            end
          end
        end
      end

      q = Queue.new
      q.run
      q.bad_spawn_in_yield
      CR

    with_yield_cir_module(source) do |mod|
      guarded = {
        "Queue#@unacked"   => "@unack_lock",
        "Queue#@msg_store" => "@msg_store_lock",
      }
      mt007 = CrystalVerifier::Analysis::MonitorAnalyzer.audit(mod, guarded_by: guarded)
        .select { |d| d.code == CrystalVerifier::Analysis::MonitorAnalyzer::CODE_UNGUARDED_FIELD }
      # Only the unsynchronized spawn accesses should be flagged; neither yield block should fire.
      mt007.any?(&.message.includes?("Queue#run")).should be_true
      mt007.any?(&.message.includes?("Queue#bad_spawn_in_yield")).should be_true
      # Inside Queue#run, verify the yield-block lines are clean (only the spawn lines fire).
      run_lines = mt007.select(&.message.includes?("Queue#run")).map(&.span.line)
      run_lines.should_not contain(25) # @unacked.size inside notify_has_capacity
      run_lines.should_not contain(28) # @msg_store.shift? inside shift_with_lease?

      # MTAuditor should also not report MT002 on the yield-block accesses.
      mt002 = CrystalVerifier::Analysis::MTAuditor.new(mod).audit
        .select { |d| d.code == CrystalVerifier::Analysis::MTAuditor::CODE_COLLECTION_RACE }
      mt002.map(&.span.line).should_not contain(25)
      mt002.map(&.span.line).should_not contain(28)
    end
  end
end
