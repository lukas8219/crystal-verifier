require "../spec_helper"
require "file_utils"
require "../../src/frontend"
require "../../src/analysis/toctou_analyzer"

private def analyze_toctou(
  source : String,
  library_mode : Bool = true,
  cluster : Bool = false,
) : Array(CrystalVerifier::Analysis::BugFinding)
  dir = File.tempname("cv_toctou_")
  FileUtils.mkdir_p(dir)
  path = File.join(dir, "app.cr")
  File.write(path, source)
  begin
    analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
    exec_ctx = CrystalVerifier::Analysis::ExecutionContextAnalyzer.new(mod).analyze
    CrystalVerifier::Analysis::ToctouAnalyzer.new(
      mod,
      exec_ctx: exec_ctx,
      repo: "toctou_spec",
      commit: "0",
      root_dir: dir,
      library_mode: library_mode,
      cluster: cluster,
    ).analyze
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe CrystalVerifier::Analysis::ToctouAnalyzer do
  it "BUG011 Pattern 1: flags check-outside-lock TOCTOU (direct, predicate, expr-sync, helper, lifecycle)" do
    source = <<-'CR'
      class Buffer
        @closed = false
        @items = [] of Int32
        @lock = Mutex.new
        @stopped = false

        def closed? : Bool
          @closed
        end

        def close : Nil
          @lock.synchronize do
            @closed = true
          end
        end

        def stop : Nil
          @stopped = true
        end

        def push_direct(x : Int32) : Nil
          return if @closed
          @lock.synchronize do
            @items << x
          end
        end

        def push_pred(x : Int32) : Nil
          return if closed?
          @lock.synchronize do
            @items << x
          end
        end

        def pop_expr_sync : Int32?
          return nil if @closed
          val = @lock.synchronize do
            @items.pop?
          end
          val
        end

        def enqueue_locked(x : Int32) : Nil
          @lock.synchronize do
            @items << x
          end
        end

        def push_via_helper(x : Int32) : Nil
          return if @closed
          enqueue_locked(x)
        end

        def push_lifecycle_unlocked(x : Int32) : Nil
          return if @stopped
          @lock.synchronize do
            @items << x
          end
        end
      end

      b = Buffer.new
      b.close
      b.stop
      b.push_direct(1)
      b.push_pred(2)
      puts b.pop_expr_sync
      b.push_via_helper(3)
      b.push_lifecycle_unlocked(4)
      CR

    findings = analyze_toctou(source)
    p1 = findings.select { |f| f.category == "TOCTOU_CHECK_OUTSIDE_LOCK" }
    p1.all? { |f| f.rule_id == "BUG011" }.should be_true

    direct = p1.find { |f| f.method == "push_direct" }
    direct.should_not be_nil
    direct.not_nil!.severity.should eq("high")
    direct.not_nil!.state_root.should eq("Buffer#@closed")

    pred = p1.find { |f| f.method == "push_pred" }
    pred.should_not be_nil
    pred.not_nil!.severity.should eq("high")

    expr_sync = p1.find { |f| f.method == "pop_expr_sync" }
    expr_sync.should_not be_nil
    expr_sync.not_nil!.severity.should eq("high")

    via_helper = p1.find { |f| f.method == "push_via_helper" }
    via_helper.should_not be_nil
    via_helper.not_nil!.severity.should eq("high")

    lifecycle = p1.find { |f| f.method == "push_lifecycle_unlocked" }
    lifecycle.should_not be_nil
    lifecycle.not_nil!.severity.should eq("medium")
  end

  it "BUG011 Pattern 1: suppresses re-checked, init-only, single-method, local, and logger-only cases" do
    source = <<-'CR'
      require "log"

      class SafeBuffer
        @closed = false
        @readonly_flag : Bool
        @single_mut = false
        @items = [] of Int32
        @lock = Mutex.new

        def initialize(@readonly_flag : Bool)
        end

        def closed? : Bool
          @closed
        end

        def close : Nil
          @lock.synchronize do
            @closed = true
          end
        end

        def push_rechecked(x : Int32) : Nil
          return if @closed
          @lock.synchronize do
            return if @closed
            @items << x
          end
        end

        def push_pred_rechecked(x : Int32) : Nil
          return if closed?
          @lock.synchronize do
            return if closed?
            @items << x
          end
        end

        def enqueue_safe_locked(x : Int32) : Nil
          @lock.synchronize do
            return if @closed
            @items << x
          end
        end

        def push_via_safe_helper(x : Int32) : Nil
          return if @closed
          enqueue_safe_locked(x)
        end

        def push_init_only(x : Int32) : Nil
          return if @readonly_flag
          @lock.synchronize do
            @items << x
          end
        end

        def push_single_method(x : Int32) : Nil
          return if @single_mut
          @lock.synchronize do
            @single_mut = true
            @items << x
          end
        end

        def push_local(flag : Bool, x : Int32) : Nil
          return if flag
          @lock.synchronize do
            @items << x
          end
        end

        def log_only : Nil
          return if @closed
          @lock.synchronize do
            Log.info { "checked" }
          end
        end
      end

      b = SafeBuffer.new(false)
      b.close
      b.push_rechecked(1)
      b.push_pred_rechecked(2)
      b.push_via_safe_helper(3)
      b.push_init_only(4)
      b.push_single_method(5)
      b.push_local(false, 6)
      b.log_only
      CR

    findings = analyze_toctou(source)
    p1 = findings.select { |f| f.category == "TOCTOU_CHECK_OUTSIDE_LOCK" }
    p1.should be_empty
  end

  it "BUG011 Pattern 2: flags check-yield-mutate TOCTOU across yield, spawn, sleep, receive, and can_yield calls" do
    source = <<-'CR'
      class Worker
        enum State
          Open
          Closing
          Closed
        end

        @state = State::Open
        @running = false
        @flushed = false
        @stopped_at = 0_i64
        @ch = Channel(Int32).new(1)

        def force_close : Nil
          @state = State::Closed
        end

        def stop_flag : Nil
          @running = false
        end

        def cleanup_resources : Nil
          @flushed = true
        end

        def flush_async : Nil
          Fiber.yield
        end

        def close_after_yield : Nil
          return if @state == State::Closed
          Fiber.yield
          @flushed = true
          @state = State::Closed
        end

        def stop_after_sleep : Nil
          return unless @running
          sleep 1.millisecond
          @stopped_at = 1_i64
        end

        def write_spawn_transition : Nil
          return if @running
          @running = true
          spawn do
            puts "bg"
          end
          cleanup_resources
        end

        def check_can_yield_call : Nil
          return if @state == State::Closed
          flush_async
          cleanup_resources
        end

        def check_receive_mutate : Nil
          return if @state == State::Closed
          @ch.receive?
          @flushed = true
        end

        def check_yield_return_stale : State
          return State::Closed if @state == State::Closed
          Fiber.yield
          return @state
        end
      end

      w = Worker.new
      w.force_close
      w.stop_flag
      w.close_after_yield
      w.stop_after_sleep
      w.write_spawn_transition
      w.check_can_yield_call
      w.check_receive_mutate
      puts w.check_yield_return_stale
      CR

    findings = analyze_toctou(source)
    p2 = findings.select { |f| f.category == "TOCTOU_CHECK_YIELD_MUTATE" }

    f_yield = p2.find { |f| f.method == "close_after_yield" }
    f_yield.should_not be_nil
    f_yield.not_nil!.severity.should eq("high")
    f_yield.not_nil!.state_root.should eq("Worker#@state")

    f_sleep = p2.find { |f| f.method == "stop_after_sleep" }
    f_sleep.should_not be_nil
    f_sleep.not_nil!.severity.should eq("high")

    f_spawn = p2.find { |f| f.method == "write_spawn_transition" }
    f_spawn.should_not be_nil
    f_spawn.not_nil!.severity.should eq("high")

    f_call = p2.find { |f| f.method == "check_can_yield_call" }
    f_call.should_not be_nil
    f_call.not_nil!.severity.should eq("high")

    f_recv = p2.find { |f| f.method == "check_receive_mutate" }
    f_recv.should_not be_nil
    f_recv.not_nil!.severity.should eq("high")

    f_ret = p2.find { |f| f.method == "check_yield_return_stale" }
    f_ret.should_not be_nil
    f_ret.not_nil!.severity.should eq("medium")
  end

  it "BUG011 Pattern 2: suppresses re-checked after yield, logging-only after yield, and single-method/init-only ivars" do
    source = <<-'CR'
      require "log"

      class SafeWorker
        @closed = false
        @only_here = false
        @init_only : Bool
        @flushed = false

        def initialize(@init_only : Bool)
        end

        def force_close : Nil
          @closed = true
        end

        def close_rechecked_early : Nil
          return if @closed
          Fiber.yield
          return if @closed
          @flushed = true
        end

        def close_rechecked_if : Nil
          return if @closed
          Fiber.yield
          if !@closed
            @flushed = true
          end
        end

        def close_log_only : Nil
          return if @closed
          @closed = true
          Fiber.yield
          Log.info { "closed=#{@closed}" }
        end

        def run_single_method : Nil
          return if @only_here
          @only_here = true
          Fiber.yield
          @flushed = true
        end

        def run_init_only : Nil
          return if @init_only
          Fiber.yield
          @flushed = true
        end
      end

      w = SafeWorker.new(false)
      w.force_close
      w.close_rechecked_early
      w.close_rechecked_if
      w.close_log_only
      w.run_single_method
      w.run_init_only
      CR

    findings = analyze_toctou(source)
    p2 = findings.select { |f| f.category == "TOCTOU_CHECK_YIELD_MUTATE" }
    p2.should be_empty
  end

  it "BUG011 Pattern 3: flags split multi-field atomic updates and suppresses locked/init/same-field cases" do
    source = <<-'CR'
      require "atomic"

      class Counter
        @count = Atomic(Int32).new(0)
        @other = Atomic(Int32).new(0)
        @flag = Atomic(Int32).new(0)
        @non_empty = false
        @last = 0
        @lock = Mutex.new

        def initialize
          @count.set(0)
          @other.set(0)
          @non_empty = false
        end

        def adj_atomic_and_plain : Nil
          n = @count.add(1)
          @last = n
        end

        def adj_two_atomics : Nil
          @count.set(1)
          @other.set(2)
        end

        def cond_inline_atomic : Nil
          if @count.add(1) == 1
            @non_empty = true
          end
        end

        def cond_result_var : Nil
          n = @count.add(1)
          if n == 0
            @non_empty = true
          end
        end

        def cond_cas_multi_assign : Nil
          _, ok = @flag.compare_and_set(0, 1)
          if ok
            @non_empty = true
          end
        end

        def cond_result_var_after_local : Nil
          n = @count.add(1)
          msg = 42
          puts msg
          if n == 0
            @non_empty = true
          end
        end

        def safe_locked : Nil
          @lock.synchronize do
            n = @count.add(1)
            @last = n
          end
        end

        def safe_same_atomic : Nil
          @count.add(1)
          @count.set(0)
        end

        def safe_unrelated_local : Nil
          n = @count.add(1)
          x = 42
          puts x
          @last = 0
        end

        def safe_read_after_atomic : Int32
          @count.add(1)
          @other.get
        end

        def safe_independent_counters : Nil
          @count.add(1, :relaxed)
          @other.sub(1, :relaxed)
        end
      end

      c = Counter.new
      c.adj_atomic_and_plain
      c.adj_two_atomics
      c.cond_inline_atomic
      c.cond_result_var
      c.cond_cas_multi_assign
      c.cond_result_var_after_local
      c.safe_locked
      c.safe_same_atomic
      c.safe_unrelated_local
      puts c.safe_read_after_atomic
      c.safe_independent_counters
      CR

    findings = analyze_toctou(source)
    p3 = findings.select { |f| f.category == "SPLIT_ATOMIC_UPDATE" }

    m_adj_plain = p3.find { |f| f.method == "adj_atomic_and_plain" }
    m_adj_plain.should_not be_nil
    m_adj_plain.not_nil!.severity.should eq("high")

    m_adj_two = p3.find { |f| f.method == "adj_two_atomics" }
    m_adj_two.should_not be_nil
    m_adj_two.not_nil!.severity.should eq("medium")

    m_cond_inline = p3.find { |f| f.method == "cond_inline_atomic" }
    m_cond_inline.should_not be_nil
    m_cond_inline.not_nil!.severity.should eq("high")

    m_cond_var = p3.find { |f| f.method == "cond_result_var" }
    m_cond_var.should_not be_nil
    m_cond_var.not_nil!.severity.should eq("high")

    m_cas = p3.find { |f| f.method == "cond_cas_multi_assign" }
    m_cas.should_not be_nil
    m_cas.not_nil!.severity.should eq("high")

    m_after_local = p3.find { |f| f.method == "cond_result_var_after_local" }
    m_after_local.should_not be_nil
    m_after_local.not_nil!.severity.should eq("high")

    p3.any? { |f| f.method == "initialize" }.should be_false
    p3.any? { |f| f.method == "safe_locked" }.should be_false
    p3.any? { |f| f.method == "safe_same_atomic" }.should be_false
    p3.any? { |f| f.method == "safe_unrelated_local" }.should be_false
    p3.any? { |f| f.method == "safe_read_after_atomic" }.should be_false
    p3.any? { |f| f.method == "safe_independent_counters" }.should be_false
  end

  it "clusters findings by {rule_id, state_root} and computes SHA-256 fingerprints" do
    source = <<-'CR'
      class Shared
        @closed = false
        @items = [] of Int32
        @lock = Mutex.new

        def close : Nil
          @lock.synchronize do
            @closed = true
          end
        end

        def op_a(x : Int32) : Nil
          return if @closed
          @lock.synchronize { @items << x }
        end

        def op_b(x : Int32) : Nil
          return if @closed
          @lock.synchronize { @items << x }
        end
      end

      s = Shared.new
      s.close
      s.op_a(1)
      s.op_b(2)
      CR

    unclustered = analyze_toctou(source, cluster: false)
    unclustered.size.should eq(2)
    unclustered.each do |f|
      f.rule_id.should eq("BUG011")
      expected = Digest::SHA256.hexdigest("BUG011|#{f.state_root}|#{f.method}")
      f.fingerprint.should eq(expected)
      f.suppressed_sites_count.should eq(0)
    end

    clustered = analyze_toctou(source, cluster: true)
    clustered.size.should eq(1)
    clustered.first.suppressed_sites_count.should eq(1)
  end

  it "filters unreachable methods when library_mode is false" do
    source = <<-'CR'
      class Filtered
        @closed = false
        @items = [] of Int32
        @lock = Mutex.new

        def close : Nil
          @lock.synchronize { @closed = true }
        end

        def live_push(x : Int32) : Nil
          return if @closed
          @lock.synchronize { @items << x }
        end

        def dead_push(x : Int32) : Nil
          return if @closed
          @lock.synchronize { @items << x }
        end
      end

      f = Filtered.new
      f.close
      f.live_push(1)
      CR

    findings = analyze_toctou(source, library_mode: false)
    findings.any? { |f| f.method == "live_push" }.should be_true
    findings.any? { |f| f.method == "dead_push" }.should be_false
  end
end
