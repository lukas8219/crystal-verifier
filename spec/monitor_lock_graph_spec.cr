require "spec"
require "file_utils"
require "../src/analysis/monitor_analyzer"
require "../src/analysis/lock_graph"

private def make_span(file : String, line : Int32, col : Int32 = 1) : CIR::Span
  CIR::Span.new(file, line, col)
end

private def run_lean_check(source : String) : Tuple(Int32, String)
  lean_dir = File.expand_path("../lean", __DIR__)
  lake_bin = File.join(ENV["HOME"]? || "", ".elan/bin/lake")
  lake_cmd = File.exists?(lake_bin) ? lake_bin : "lake"
  tmp_path = File.tempname("monitor_vc_", ".lean")
  File.write(tmp_path, source)
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(
    lake_cmd,
    args: ["env", "lean", tmp_path],
    chdir: lean_dir,
    output: stdout,
    error: stderr,
  )
  {status.exit_code, stdout.to_s + stderr.to_s}
ensure
  File.delete(tmp_path) if tmp_path && File.exists?(tmp_path)
end

describe CrystalVerifier::Analysis::MonitorAnalyzer do
  describe "MT007_UNGUARDED_FIELD_ACCESS" do
    it "rejects unsynchronized read and write to @[GuardedBy] fields" do
      td = CIR::TypeDef.new(
        name: "Account",
        kind: CIR::TypeKind::Class,
        span: make_span("account.cr", 1),
        fields: [
          CIR::Field.new(name: "@lock", type_name: "Mutex", span: make_span("account.cr", 2)),
          CIR::Field.new(name: "@other_lock", type_name: "Mutex", span: make_span("account.cr", 3)),
          CIR::Field.new(name: "@balance", type_name: "Int64", guarded_by: "@lock", span: make_span("account.cr", 4)),
        ],
      )

      init_fn = CIR::Function.new(
        id: "Account#initialize",
        owner: "Account",
        name: "initialize",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::LocalMut],
        body: [
          CIR::Stmt.new(
            kind: "ivar_assign",
            target: "@balance",
            expr: CIR::Expr.new(kind: "lit_int", type_name: "Int64", value: JSON::Any.new(0_i64), span: make_span("account.cr", 7, 16)),
            span: make_span("account.cr", 7, 5),
          ),
        ],
        span: make_span("account.cr", 6),
      )

      bad_read = CIR::Function.new(
        id: "Account#peek_bad",
        owner: "Account",
        name: "peek_bad",
        params: [] of CIR::Param,
        return_type: "Int64",
        effects: [CIR::Effect::Pure],
        body: [
          CIR::Stmt.new(
            kind: "return",
            expr: CIR::Expr.new(kind: "ivar", type_name: "Int64", name: "@balance", span: make_span("account.cr", 12, 12)),
            span: make_span("account.cr", 12, 5),
          ),
        ],
        span: make_span("account.cr", 11),
      )

      bad_write = CIR::Function.new(
        id: "Account#set_bad",
        owner: "Account",
        name: "set_bad",
        params: [CIR::Param.new("v", "Int64")],
        return_type: "Nil",
        effects: [CIR::Effect::LocalMut],
        body: [
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@other_lock",
            body: [
              CIR::Stmt.new(
                kind: "ivar_assign",
                target: "@balance",
                expr: CIR::Expr.new(kind: "var", type_name: "Int64", name: "v", span: make_span("account.cr", 18, 18)),
                span: make_span("account.cr", 18, 7),
              ),
            ],
            span: make_span("account.cr", 17, 5),
          ),
        ],
        span: make_span("account.cr", 16),
      )

      other_lock_write = CIR::Function.new(
        id: "Account#set_with_other_instance_lock",
        owner: "Account",
        name: "set_with_other_instance_lock",
        params: [CIR::Param.new("other", "Account")],
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "other.@lock",
            body: [
              CIR::Stmt.new(
                kind: "ivar_assign",
                target: "@balance",
                expr: CIR::Expr.new(kind: "lit_int", type_name: "Int64", value: JSON::Any.new(1_i64), span: make_span("account.cr", 24, 18)),
                span: make_span("account.cr", 24, 7),
              ),
            ],
            span: make_span("account.cr", 23, 5),
          ),
        ],
        span: make_span("account.cr", 22),
      )

      mod = CIR::Module.new(
        entrypoint: "account.cr",
        drift_hash: "h1",
        types: [td],
        functions: [init_fn, bad_read, bad_write, other_lock_write],
      )

      diags = CrystalVerifier::Analysis::MonitorAnalyzer.new(mod).check_guarded_fields
      diags.size.should eq(3)
      diags.all? { |d| d.code == "MT007_UNGUARDED_FIELD_ACCESS" && d.severity == "error" }.should be_true
      diags.map { |d| "#{d.span.file}:#{d.span.line}:#{d.span.column}" }.should eq([
        "account.cr:12:12",
        "account.cr:18:7",
        "account.cr:24:7",
      ])
      diags[0].message.should contain("read")
      diags[1].message.should contain("write")
      diags[1].message.should contain("@other_lock")
      diags[2].message.should contain("Account#@balance")
    end

    it "passes cleanly when all accesses hold the required lock capability and supports manifest overlays" do
      td = CIR::TypeDef.new(
        name: "Queue",
        kind: CIR::TypeKind::Class,
        span: make_span("queue.cr", 1),
        fields: [
          CIR::Field.new(name: "@msg_store_lock", type_name: "Mutex", span: make_span("queue.cr", 2)),
          CIR::Field.new(name: "@count", type_name: "Int64", span: make_span("queue.cr", 3)),
        ],
      )

      safe_fn = CIR::Function.new(
        id: "Queue#push_safe",
        owner: "Queue",
        name: "push_safe",
        params: [] of CIR::Param,
        return_type: "Int64",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@msg_store_lock",
            body: [
              CIR::Stmt.new(
                kind: "ivar_assign",
                target: "@count",
                expr: CIR::Expr.new(
                  kind: "prim",
                  type_name: "Int64",
                  op: CIR::PrimOp::AddChecked,
                  args: [
                    CIR::Expr.new(kind: "ivar", type_name: "Int64", name: "@count", span: make_span("queue.cr", 8, 16)),
                    CIR::Expr.new(kind: "lit_int", type_name: "Int64", value: JSON::Any.new(1_i64), span: make_span("queue.cr", 8, 25)),
                  ],
                  span: make_span("queue.cr", 8, 16),
                ),
                span: make_span("queue.cr", 8, 7),
              ),
              CIR::Stmt.new(
                kind: "return",
                expr: CIR::Expr.new(kind: "ivar", type_name: "Int64", name: "@count", span: make_span("queue.cr", 9, 14)),
                span: make_span("queue.cr", 9, 7),
              ),
            ],
            span: make_span("queue.cr", 7, 5),
          ),
        ],
        span: make_span("queue.cr", 6),
      )

      unsafe_fn = CIR::Function.new(
        id: "Queue#count_unsafe",
        owner: "Queue",
        name: "count_unsafe",
        params: [] of CIR::Param,
        return_type: "Int64",
        effects: [CIR::Effect::Pure],
        body: [
          CIR::Stmt.new(
            kind: "return",
            expr: CIR::Expr.new(kind: "ivar", type_name: "Int64", name: "@count", span: make_span("queue.cr", 15, 12)),
            span: make_span("queue.cr", 15, 5),
          ),
        ],
        span: make_span("queue.cr", 14),
      )

      overlay = {"Queue#@count" => "@msg_store_lock"}

      clean_mod = CIR::Module.new(entrypoint: "queue.cr", drift_hash: "h2", types: [td], functions: [safe_fn])
      CrystalVerifier::Analysis::MonitorAnalyzer.new(clean_mod, guarded_by: overlay).check_guarded_fields.should be_empty

      dirty_mod = CIR::Module.new(entrypoint: "queue.cr", drift_hash: "h3", types: [td], functions: [safe_fn, unsafe_fn])
      diags = CrystalVerifier::Analysis::MonitorAnalyzer.new(dirty_mod, guarded_by: overlay).check_guarded_fields
      diags.size.should eq(1)
      diags.first.code.should eq("MT007_UNGUARDED_FIELD_ACCESS")
      diags.first.span.should eq(make_span("queue.cr", 15, 12))
    end
  end

  describe "MT005_REENTRANT_HOLD_ACROSS_CALL" do
    it "flags AMQP::Queue#expire_msg -> deliver_expired -> @dead_letter.route reentrancy trap" do
      queue_td = CIR::TypeDef.new(
        name: "AMQP::Queue",
        kind: CIR::TypeKind::Class,
        span: make_span("queue.cr", 1),
        fields: [
          CIR::Field.new(name: "@msg_store_lock", type_name: "Mutex", span: make_span("queue.cr", 2)),
          CIR::Field.new(name: "@dead_letter", type_name: "DeadLetterer", span: make_span("queue.cr", 3)),
        ],
      )

      expire_msg = CIR::Function.new(
        id: "AMQP::Queue#expire_msg",
        owner: "AMQP::Queue",
        name: "expire_msg",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        calls: ["AMQP::Queue#deliver_expired"],
        body: [
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@msg_store_lock",
            lock_is_reentrant: true,
            body: [
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(
                  kind: "call",
                  type_name: "Nil",
                  name: "deliver_expired",
                  span: make_span("queue.cr", 12, 7),
                ),
                span: make_span("queue.cr", 12, 7),
              ),
            ],
            span: make_span("queue.cr", 11, 5),
          ),
        ],
        span: make_span("queue.cr", 10),
      )

      deliver_expired = CIR::Function.new(
        id: "AMQP::Queue#deliver_expired",
        owner: "AMQP::Queue",
        name: "deliver_expired",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        calls: ["DeadLetterer#route"],
        body: [
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@msg_store_lock",
            lock_is_reentrant: true,
            body: [
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: make_span("queue.cr", 20, 9)),
                span: make_span("queue.cr", 20, 9),
              ),
            ],
            span: make_span("queue.cr", 19, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "route",
              target: CIR::Expr.new(kind: "ivar", type_name: "DeadLetterer", name: "@dead_letter", span: make_span("queue.cr", 23, 5)),
              span: make_span("queue.cr", 23, 5),
            ),
            span: make_span("queue.cr", 23, 5),
          ),
        ],
        span: make_span("queue.cr", 18),
      )

      mod = CIR::Module.new(
        entrypoint: "queue.cr",
        drift_hash: "h4",
        types: [queue_td],
        functions: [expire_msg, deliver_expired],
      )

      diags = CrystalVerifier::Analysis::MonitorAnalyzer.new(mod).check_reentrant_holds
      diags.size.should eq(1)
      diag = diags.first
      diag.code.should eq("MT005_REENTRANT_HOLD_ACROSS_CALL")
      diag.span.should eq(make_span("queue.cr", 23, 5))
      diag.message.should contain("@dead_letter.route")
      diag.message.should contain("AMQP::Queue#@msg_store_lock")
      diag.message.should contain("AMQP::Queue#expire_msg")
      diag.message.should contain("AMQP::Queue#deliver_expired")
    end

    it "passes cleanly when no ancestor caller holds the reentrant lock across the external call" do
      queue_td = CIR::TypeDef.new(
        name: "AMQP::Queue",
        kind: CIR::TypeKind::Class,
        span: make_span("queue.cr", 1),
        fields: [
          CIR::Field.new(name: "@msg_store_lock", type_name: "Mutex", span: make_span("queue.cr", 2)),
          CIR::Field.new(name: "@dead_letter", type_name: "DeadLetterer", span: make_span("queue.cr", 3)),
        ],
      )

      deliver_standalone = CIR::Function.new(
        id: "AMQP::Queue#deliver_standalone",
        owner: "AMQP::Queue",
        name: "deliver_standalone",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@msg_store_lock",
            lock_is_reentrant: true,
            body: [] of CIR::Stmt,
            span: make_span("queue.cr", 10, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "route",
              target: CIR::Expr.new(kind: "ivar", type_name: "DeadLetterer", name: "@dead_letter", span: make_span("queue.cr", 14, 5)),
              span: make_span("queue.cr", 14, 5),
            ),
            span: make_span("queue.cr", 14, 5),
          ),
        ],
        span: make_span("queue.cr", 9),
      )

      mod = CIR::Module.new(
        entrypoint: "queue.cr",
        drift_hash: "h5",
        types: [queue_td],
        functions: [deliver_standalone],
      )

      CrystalVerifier::Analysis::MonitorAnalyzer.new(mod).check_reentrant_holds.should be_empty
    end
  end

  describe "emit_monitor_invariant_vcs" do
    it "emits Lean 4 obligations verified when invariant is restored across normal, early return, and try_ensure exits" do
      counter_td = CIR::TypeDef.new(
        name: "BoundedCounter",
        kind: CIR::TypeKind::Class,
        span: make_span("counter.cr", 1),
        fields: [
          CIR::Field.new(name: "@lock", type_name: "Mutex", span: make_span("counter.cr", 2)),
          CIR::Field.new(name: "@count", type_name: "Int64", guarded_by: "@lock", span: make_span("counter.cr", 3)),
        ],
        invariants: ["@count >= 0"],
      )

      good_fn = CIR::Function.new(
        id: "BoundedCounter#safe_ops",
        owner: "BoundedCounter",
        name: "safe_ops",
        params: [] of CIR::Param,
        return_type: "Int64",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@lock",
            body: [
              # Temporarily decrement then guard early return
              CIR::Stmt.new(
                kind: "ivar_assign",
                target: "@count",
                expr: CIR::Expr.new(
                  kind: "prim",
                  type_name: "Int64",
                  op: CIR::PrimOp::SubChecked,
                  args: [
                    CIR::Expr.new(kind: "ivar", type_name: "Int64", name: "@count", span: make_span("counter.cr", 8, 16)),
                    CIR::Expr.new(kind: "lit_int", type_name: "Int64", value: JSON::Any.new(1_i64), span: make_span("counter.cr", 8, 25)),
                  ],
                  span: make_span("counter.cr", 8, 16),
                ),
                span: make_span("counter.cr", 8, 7),
              ),
              CIR::Stmt.new(
                kind: "if",
                cond: CIR::Expr.new(
                  kind: "prim",
                  type_name: "Bool",
                  op: CIR::PrimOp::Lt,
                  args: [
                    CIR::Expr.new(kind: "ivar", type_name: "Int64", name: "@count", span: make_span("counter.cr", 9, 10)),
                    CIR::Expr.new(kind: "lit_int", type_name: "Int64", value: JSON::Any.new(0_i64), span: make_span("counter.cr", 9, 19)),
                  ],
                  span: make_span("counter.cr", 9, 10),
                ),
                body: [
                  CIR::Stmt.new(
                    kind: "ivar_assign",
                    target: "@count",
                    expr: CIR::Expr.new(kind: "lit_int", type_name: "Int64", value: JSON::Any.new(0_i64), span: make_span("counter.cr", 10, 18)),
                    span: make_span("counter.cr", 10, 9),
                  ),
                  CIR::Stmt.new(
                    kind: "return",
                    expr: CIR::Expr.new(kind: "ivar", type_name: "Int64", name: "@count", span: make_span("counter.cr", 11, 16)),
                    span: make_span("counter.cr", 11, 9),
                  ),
                ],
                span: make_span("counter.cr", 9, 7),
              ),
              CIR::Stmt.new(
                kind: "try_ensure",
                body: [
                  CIR::Stmt.new(
                    kind: "ivar_assign",
                    target: "@count",
                    expr: CIR::Expr.new(kind: "lit_int", type_name: "Int64", value: JSON::Any.new(-5_i64), span: make_span("counter.cr", 15, 18)),
                    span: make_span("counter.cr", 15, 9),
                  ),
                ],
                ensure_body: [
                  CIR::Stmt.new(
                    kind: "ivar_assign",
                    target: "@count",
                    expr: CIR::Expr.new(kind: "lit_int", type_name: "Int64", value: JSON::Any.new(0_i64), span: make_span("counter.cr", 17, 18)),
                    span: make_span("counter.cr", 17, 9),
                  ),
                ],
                span: make_span("counter.cr", 14, 7),
              ),
            ],
            span: make_span("counter.cr", 7, 5),
          ),
        ],
        span: make_span("counter.cr", 6),
      )

      mod = CIR::Module.new(
        entrypoint: "counter.cr",
        drift_hash: "h6",
        types: [counter_td],
        functions: [good_fn],
      )

      analyzer = CrystalVerifier::Analysis::MonitorAnalyzer.new(mod)
      lean_src = analyzer.emit_monitor_invariant_vcs

      lean_src.should contain("structure BoundedCounter where")
      lean_src.should contain("def BoundedCounter_invariant")
      lean_src.should contain("early_return")
      lean_src.should contain("try_ensure_unwind")
      lean_src.should contain("normal")

      exit_kinds = analyzer.unlock_obligations.map(&.exit_kind)
      exit_kinds.should contain(CrystalVerifier::Analysis::MonitorUnlockKind::EarlyReturn)
      exit_kinds.should contain(CrystalVerifier::Analysis::MonitorUnlockKind::TryEnsureUnwind)
      exit_kinds.should contain(CrystalVerifier::Analysis::MonitorUnlockKind::Normal)

      code, output = run_lean_check(lean_src)
      code.should eq(0), "Expected Lean 4 to verify restored monitor invariants, got:\n#{output}"
    end

    it "rejects in Lean 4 when an early return or try_ensure leaves a monitor invariant broken" do
      counter_td = CIR::TypeDef.new(
        name: "BoundedCounter",
        kind: CIR::TypeKind::Class,
        span: make_span("bad_counter.cr", 1),
        fields: [
          CIR::Field.new(name: "@lock", type_name: "Mutex", span: make_span("bad_counter.cr", 2)),
          CIR::Field.new(name: "@count", type_name: "Int64", guarded_by: "@lock", span: make_span("bad_counter.cr", 3)),
        ],
      )

      broken_fn = CIR::Function.new(
        id: "BoundedCounter#break_on_return",
        owner: "BoundedCounter",
        name: "break_on_return",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@lock",
            body: [
              CIR::Stmt.new(
                kind: "ivar_assign",
                target: "@count",
                expr: CIR::Expr.new(kind: "lit_int", type_name: "Int64", value: JSON::Any.new(-1_i64), span: make_span("bad_counter.cr", 8, 16)),
                span: make_span("bad_counter.cr", 8, 7),
              ),
              CIR::Stmt.new(
                kind: "return",
                span: make_span("bad_counter.cr", 9, 7),
              ),
            ],
            span: make_span("bad_counter.cr", 7, 5),
          ),
        ],
        span: make_span("bad_counter.cr", 6),
      )

      mod = CIR::Module.new(
        entrypoint: "bad_counter.cr",
        drift_hash: "h7",
        types: [counter_td],
        functions: [broken_fn],
      )

      # Test manifest overlay invariant dict
      lean_src = CrystalVerifier::Analysis::MonitorAnalyzer.emit_monitor_invariant_vcs(
        mod,
        invariants: {"BoundedCounter" => ["@count >= 0"]},
      )
      lean_src.should contain("early_return")

      code, output = run_lean_check(lean_src)
      code.should_not eq(0)
      output.should contain("omega")
    end
  end
end

describe CrystalVerifier::Analysis::LockGraph do
  it "flags Queue_A#@msg_store_lock -> Queue_B#@msg_store_lock instance-to-instance AB-BA cycle" do
    queue_td = CIR::TypeDef.new(
      name: "Queue",
      kind: CIR::TypeKind::Class,
      span: make_span("queue.cr", 1),
      fields: [
        CIR::Field.new(name: "@msg_store_lock", type_name: "Mutex", span: make_span("queue.cr", 2)),
      ],
    )

    transfer_fn = CIR::Function.new(
      id: "Queue#transfer",
      owner: "Queue",
      name: "transfer",
      params: [CIR::Param.new("other", "Queue")],
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "@msg_store_lock",
          body: [
            CIR::Stmt.new(
              kind: "sync",
              lock_name: "other.@msg_store_lock",
              body: [] of CIR::Stmt,
              span: make_span("queue.cr", 8, 7),
            ),
          ],
          span: make_span("queue.cr", 7, 5),
        ),
      ],
      span: make_span("queue.cr", 6),
    )

    mod = CIR::Module.new(
      entrypoint: "queue.cr",
      drift_hash: "lg1",
      types: [queue_td],
      functions: [transfer_fn],
    )

    graph = CrystalVerifier::Analysis::LockGraph.new(mod)
    diags = graph.analyze
    diags.size.should eq(1)
    diag = diags.first
    diag.code.should eq("MT006_LOCK_ORDER_CYCLE")
    diag.severity.should eq("error")
    diag.span.should eq(make_span("queue.cr", 8, 7))
    diag.message.should contain("Queue_A#@msg_store_lock -> Queue_B#@msg_store_lock -> Queue_A#@msg_store_lock")

    graph.cycles.first.is_cross_instance.should be_true
    graph.nodes.any? { |n| n.scope_kind == CrystalVerifier::Analysis::ScopeKind::Self }.should be_true
    graph.nodes.any? { |n| n.scope_kind == CrystalVerifier::Analysis::ScopeKind::OtherInstance }.should be_true
  end

  it "flags explicit Queue_A -> Queue_B -> Queue_A named-instance cycles" do
    fn1 = CIR::Function.new(
      id: "Broker#ab",
      owner: "Broker",
      name: "ab",
      params: [CIR::Param.new("queue_a", "Queue"), CIR::Param.new("queue_b", "Queue")],
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "queue_a.@msg_store_lock",
          body: [
            CIR::Stmt.new(
              kind: "sync",
              lock_name: "queue_b.@msg_store_lock",
              body: [] of CIR::Stmt,
              span: make_span("broker.cr", 5, 7),
            ),
          ],
          span: make_span("broker.cr", 4, 5),
        ),
      ],
      span: make_span("broker.cr", 3),
    )

    fn2 = CIR::Function.new(
      id: "Broker#ba",
      owner: "Broker",
      name: "ba",
      params: [CIR::Param.new("queue_a", "Queue"), CIR::Param.new("queue_b", "Queue")],
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "queue_b.@msg_store_lock",
          body: [
            CIR::Stmt.new(
              kind: "sync",
              lock_name: "queue_a.@msg_store_lock",
              body: [] of CIR::Stmt,
              span: make_span("broker.cr", 13, 7),
            ),
          ],
          span: make_span("broker.cr", 12, 5),
        ),
      ],
      span: make_span("broker.cr", 11),
    )

    mod = CIR::Module.new(entrypoint: "broker.cr", drift_hash: "lg2", functions: [fn1, fn2])
    diags = CrystalVerifier::Analysis::LockGraph.analyze(mod)
    diags.size.should eq(1)
    diags.first.code.should eq("MT006_LOCK_ORDER_CYCLE")
    diags.first.message.should contain("queue_a")
    diags.first.message.should contain("queue_b")
  end

  it "flags interprocedural Queue_A#@msg_store_lock -> DeadLetterer#@lock -> Queue_B#@msg_store_lock cycles" do
    queue_td = CIR::TypeDef.new(
      name: "Queue",
      kind: CIR::TypeKind::Class,
      span: make_span("dlx.cr", 1),
      fields: [
        CIR::Field.new(name: "@msg_store_lock", type_name: "Mutex", span: make_span("dlx.cr", 2)),
        CIR::Field.new(name: "@dead_letter", type_name: "DeadLetterer", span: make_span("dlx.cr", 3)),
      ],
    )
    dl_td = CIR::TypeDef.new(
      name: "DeadLetterer",
      kind: CIR::TypeKind::Class,
      span: make_span("dlx.cr", 6),
      fields: [
        CIR::Field.new(name: "@lock", type_name: "Mutex", span: make_span("dlx.cr", 7)),
      ],
    )

    expire_msg = CIR::Function.new(
      id: "Queue#expire_msg",
      owner: "Queue",
      name: "expire_msg",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "@msg_store_lock",
          body: [
            CIR::Stmt.new(
              kind: "expr",
              expr: CIR::Expr.new(
                kind: "call",
                type_name: "Nil",
                name: "route",
                target: CIR::Expr.new(kind: "ivar", type_name: "DeadLetterer", name: "@dead_letter", span: make_span("dlx.cr", 13, 7)),
                span: make_span("dlx.cr", 13, 7),
              ),
              span: make_span("dlx.cr", 13, 7),
            ),
          ],
          span: make_span("dlx.cr", 12, 5),
        ),
      ],
      span: make_span("dlx.cr", 11),
    )

    route_fn = CIR::Function.new(
      id: "DeadLetterer#route",
      owner: "DeadLetterer",
      name: "route",
      params: [CIR::Param.new("target_q", "Queue")],
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "@lock",
          body: [
            CIR::Stmt.new(
              kind: "expr",
              expr: CIR::Expr.new(
                kind: "call",
                type_name: "Nil",
                name: "enqueue",
                target: CIR::Expr.new(kind: "var", type_name: "Queue", name: "target_q", span: make_span("dlx.cr", 21, 7)),
                span: make_span("dlx.cr", 21, 7),
              ),
              span: make_span("dlx.cr", 21, 7),
            ),
          ],
          span: make_span("dlx.cr", 20, 5),
        ),
      ],
      span: make_span("dlx.cr", 19),
    )

    enqueue_fn = CIR::Function.new(
      id: "Queue#enqueue",
      owner: "Queue",
      name: "enqueue",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "@msg_store_lock",
          body: [] of CIR::Stmt,
          span: make_span("dlx.cr", 27, 5),
        ),
      ],
      span: make_span("dlx.cr", 26),
    )

    mod = CIR::Module.new(
      entrypoint: "dlx.cr",
      drift_hash: "lg3",
      types: [queue_td, dl_td],
      functions: [expire_msg, route_fn, enqueue_fn],
    )

    diags = CrystalVerifier::Analysis::LockGraph.analyze(mod)
    diags.size.should eq(1)
    diags.first.code.should eq("MT006_LOCK_ORDER_CYCLE")
    diags.first.message.should contain("Queue_A#@msg_store_lock")
    diags.first.message.should contain("DeadLetterer")
    diags.first.message.should contain("Queue_B#@msg_store_lock")
  end

  it "passes cleanly for strictly ordered Self#@lock1 -> Self#@lock2 and benign reentrant self-locks" do
    td = CIR::TypeDef.new(
      name: "Store",
      kind: CIR::TypeKind::Class,
      span: make_span("store.cr", 1),
      fields: [
        CIR::Field.new(name: "@lock1", type_name: "Mutex", span: make_span("store.cr", 2)),
        CIR::Field.new(name: "@lock2", type_name: "Mutex", span: make_span("store.cr", 3)),
      ],
    )

    ordered1 = CIR::Function.new(
      id: "Store#write",
      owner: "Store",
      name: "write",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "@lock1",
          body: [
            CIR::Stmt.new(
              kind: "sync",
              lock_name: "@lock2",
              body: [] of CIR::Stmt,
              span: make_span("store.cr", 8, 7),
            ),
          ],
          span: make_span("store.cr", 7, 5),
        ),
      ],
      span: make_span("store.cr", 6),
    )

    ordered2 = CIR::Function.new(
      id: "Store#reentrant_self",
      owner: "Store",
      name: "reentrant_self",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "@lock1",
          lock_is_reentrant: true,
          body: [
            CIR::Stmt.new(
              kind: "sync",
              lock_name: "@lock1",
              lock_is_reentrant: true,
              body: [
                CIR::Stmt.new(
                  kind: "sync",
                  lock_name: "@lock2",
                  body: [] of CIR::Stmt,
                  span: make_span("store.cr", 19, 9),
                ),
              ],
              span: make_span("store.cr", 18, 7),
            ),
          ],
          span: make_span("store.cr", 17, 5),
        ),
      ],
      span: make_span("store.cr", 16),
    )

    mod = CIR::Module.new(
      entrypoint: "store.cr",
      drift_hash: "lg4",
      types: [td],
      functions: [ordered1, ordered2],
    )

    CrystalVerifier::Analysis::LockGraph.analyze(mod).should be_empty
  end

  it "MT005 suppresses pure/read-only/enum/atomic/logger/container calls while still flagging external callbacks" do
    sp = make_span("svc.cr", 1)
    svc_td = CIR::TypeDef.new(
      name: "Service",
      kind: CIR::TypeKind::Class,
      span: sp,
      fields: [
        CIR::Field.new(name: "@lock", type_name: "Mutex", span: sp),
        CIR::Field.new(name: "@counter", type_name: "Atomic(Int32)", span: sp),
        CIR::Field.new(name: "@items", type_name: "Hash(String, Int32)", span: sp),
        CIR::Field.new(name: "@sink", type_name: "EventSink", span: sp),
        CIR::Field.new(name: "@reader", type_name: "StateReader", span: sp),
      ],
    )
    enum_td = CIR::TypeDef.new(name: "Mode", kind: CIR::TypeKind::Enum, span: sp)
    reader_td = CIR::TypeDef.new(
      name: "StateReader",
      kind: CIR::TypeKind::Class,
      span: sp,
      fields: [CIR::Field.new(name: "@flag", type_name: "Bool", span: sp)],
    )
    reader_fn = CIR::Function.new(
      id: "StateReader#flag?",
      owner: "StateReader",
      name: "flag?",
      params: [] of CIR::Param,
      return_type: "Bool",
      effects: [CIR::Effect::SharedRead],
      body: [CIR::Stmt.new(kind: "return", expr: CIR::Expr.new(kind: "ivar", type_name: "Bool", name: "@flag", span: sp), span: sp)],
      span: sp,
    )
    outer_fn = CIR::Function.new(
      id: "Service#outer",
      owner: "Service",
      name: "outer",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "@lock",
          lock_is_reentrant: true,
          body: [
            CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "inner", span: make_span("svc.cr", 12)), span: make_span("svc.cr", 12)),
          ],
          span: make_span("svc.cr", 11),
        ),
      ],
      span: make_span("svc.cr", 10),
    )
    inner_fn = CIR::Function.new(
      id: "Service#inner",
      owner: "Service",
      name: "inner",
      params: [CIR::Param.new("data", "String"), CIR::Param.new("mode", "Mode")],
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(kind: "sync", lock_name: "@lock", lock_is_reentrant: true, body: [] of CIR::Stmt, span: make_span("svc.cr", 20)),
        # Benign calls after inner reentrant sync exits:
        CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Int32", name: "bytesize", target: CIR::Expr.new(kind: "var", type_name: "String", name: "data", span: make_span("svc.cr", 21)), span: make_span("svc.cr", 21)), span: make_span("svc.cr", 21)),
        CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Int32", name: "add", target: CIR::Expr.new(kind: "ivar", type_name: "Atomic(Int32)", name: "@counter", span: make_span("svc.cr", 22)), span: make_span("svc.cr", 22)), span: make_span("svc.cr", 22)),
        CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Bool", name: "===", target: CIR::Expr.new(kind: "var", type_name: "Mode", name: "mode", span: make_span("svc.cr", 23)), span: make_span("svc.cr", 23)), span: make_span("svc.cr", 23)),
        CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "info", target: CIR::Expr.new(kind: "const", type_name: "Log.class", name: "Log", span: make_span("svc.cr", 24)), span: make_span("svc.cr", 24)), span: make_span("svc.cr", 24)),
        CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Int32?", name: "delete", target: CIR::Expr.new(kind: "ivar", type_name: "Hash(String, Int32)", name: "@items", span: make_span("svc.cr", 25)), span: make_span("svc.cr", 25)), span: make_span("svc.cr", 25)),
        CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Bool", name: "flag?", target: CIR::Expr.new(kind: "ivar", type_name: "StateReader", name: "@reader", span: make_span("svc.cr", 26)), span: make_span("svc.cr", 26)), span: make_span("svc.cr", 26)),
        # Genuine external call that must still trigger MT005:
        CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "notify", target: CIR::Expr.new(kind: "ivar", type_name: "EventSink", name: "@sink", span: make_span("svc.cr", 27)), span: make_span("svc.cr", 27)), span: make_span("svc.cr", 27)),
      ],
      span: make_span("svc.cr", 19),
    )

    mod = CIR::Module.new(
      entrypoint: "svc.cr",
      drift_hash: "mt5f",
      types: [svc_td, enum_td, reader_td],
      functions: [reader_fn, outer_fn, inner_fn],
    )
    diags = CrystalVerifier::Analysis::MonitorAnalyzer.new(mod).check_reentrant_holds
    diags.size.should eq(1)
    diags.first.message.should contain("@sink.notify")
  end
end
