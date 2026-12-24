require "./spec_helper"
require "../src/analysis/lock_propagation"
require "../src/analysis/monitor_analyzer"

private def p2_span(line : Int32 = 1) : CIR::Span
  CIR::Span.new("queue.cr", line, 1)
end

private def p2_fn(
  id : String,
  owner : String,
  name : String,
  body : Array(CIR::Stmt) = [] of CIR::Stmt,
  params : Array(CIR::Param) = [] of CIR::Param,
  calls : Array(String) = [] of String,
) : CIR::Function
  CIR::Function.new(
    id: id,
    owner: owner,
    name: name,
    params: params,
    return_type: "Nil",
    effects: [] of CIR::Effect,
    body: body,
    span: p2_span,
    calls: calls,
  )
end

private def p2_call_stmt(
  name : String,
  target : CIR::Expr? = nil,
  args : Array(CIR::Expr) = [] of CIR::Expr,
  inlined_block : Array(CIR::Stmt)? = nil,
  line : Int32 = 1,
) : CIR::Stmt
  CIR::Stmt.new(
    kind: "expr",
    expr: CIR::Expr.new(
      kind: "call",
      type_name: "Nil",
      name: name,
      target: target,
      args: args,
      inlined_block: inlined_block,
      span: p2_span(line),
    ),
    span: p2_span(line),
  )
end

private def p2_sync_stmt(lock_name : String, body : Array(CIR::Stmt), line : Int32 = 1) : CIR::Stmt
  CIR::Stmt.new(
    kind: "sync",
    lock_name: lock_name,
    body: body,
    span: p2_span(line),
  )
end

private def p2_module(functions : Array(CIR::Function), types : Array(CIR::TypeDef) = [] of CIR::TypeDef) : CIR::Module
  CIR::Module.new(
    entrypoint: "queue.cr",
    drift_hash: "p2-test",
    types: types,
    functions: functions,
  )
end

describe CrystalVerifier::Analysis::LockPropagation do
  it "propagates a lock when all call sites hold it" do
    mod = p2_module([
      p2_fn("Queue#publish", "Queue", "publish", [
        p2_sync_stmt("@msg_store_lock", [p2_call_stmt("helper")]),
      ]),
      p2_fn("Queue#deliver", "Queue", "deliver", [
        p2_sync_stmt("self.msg_store_lock", [
          p2_call_stmt("helper", target: CIR::Expr.new(kind: "var", type_name: "Queue", name: "self", span: p2_span)),
        ]),
      ]),
      p2_fn("Queue#helper", "Queue", "helper"),
    ])

    result = CrystalVerifier::Analysis::LockPropagation.new(mod).compute
    result["Queue#helper"]?.should eq(Set{"@msg_store_lock"})
    result["Queue#publish"]?.should be_nil
    result["Queue#deliver"]?.should be_nil
  end

  it "propagates locks transitively across multiple hops" do
    mod = p2_module([
      p2_fn("Queue#publish", "Queue", "publish", [
        p2_sync_stmt("@lock", [p2_call_stmt("helper1")]),
      ]),
      p2_fn("Queue#helper1", "Queue", "helper1", [
        p2_call_stmt("helper2"),
      ]),
      p2_fn("Queue#helper2", "Queue", "helper2"),
    ])

    result = CrystalVerifier::Analysis::LockPropagation.new(mod).compute
    result["Queue#helper1"]?.should eq(Set{"@lock"})
    result["Queue#helper2"]?.should eq(Set{"@lock"})
  end

  it "returns empty when called once with a lock and once without" do
    mod = p2_module([
      p2_fn("Queue#locked_caller", "Queue", "locked_caller", [
        p2_sync_stmt("@lock", [p2_call_stmt("helper")]),
      ]),
      p2_fn("Queue#unlocked_caller", "Queue", "unlocked_caller", [
        p2_call_stmt("helper"),
      ]),
      p2_fn("Queue#helper", "Queue", "helper"),
    ])

    result = CrystalVerifier::Analysis::LockPropagation.new(mod).compute
    result["Queue#helper"]?.should be_nil
  end

  it "returns empty when called by an external owner via call expr or calls list" do
    mod_expr = p2_module([
      p2_fn("Queue#publish", "Queue", "publish", [
        p2_sync_stmt("@lock", [p2_call_stmt("helper")]),
      ]),
      p2_fn("Other#foo", "Other", "foo", [
        p2_call_stmt("helper", target: CIR::Expr.new(kind: "var", type_name: "Queue", name: "q", span: p2_span)),
      ]),
      p2_fn("Queue#helper", "Queue", "helper"),
    ])

    result_expr = CrystalVerifier::Analysis::LockPropagation.new(mod_expr).compute
    result_expr["Queue#helper"]?.should be_nil

    mod_calls = p2_module([
      p2_fn("Queue#publish", "Queue", "publish", [
        p2_sync_stmt("@lock", [p2_call_stmt("helper")]),
      ]),
      p2_fn("Other#foo", "Other", "foo", calls: ["Queue#helper"]),
      p2_fn("Queue#helper", "Queue", "helper"),
    ])

    result_calls = CrystalVerifier::Analysis::LockPropagation.new(mod_calls).compute
    result_calls["Queue#helper"]?.should be_nil
  end

  it "returns empty when called on a non-self receiver of the same type" do
    mod = p2_module([
      p2_fn("Queue#publish", "Queue", "publish", [
        p2_sync_stmt("@lock", [
          p2_call_stmt("helper"),
          p2_call_stmt("helper", target: CIR::Expr.new(kind: "var", type_name: "Queue", name: "other_q", span: p2_span)),
        ]),
      ]),
      p2_fn("Queue#helper", "Queue", "helper"),
    ])

    result = CrystalVerifier::Analysis::LockPropagation.new(mod).compute
    result["Queue#helper"]?.should be_nil
  end

  it "does not propagate locks into spawn statements or spawn calls inside sync" do
    mod_stmt = p2_module([
      p2_fn("Queue#publish", "Queue", "publish", [
        p2_sync_stmt("@lock", [
          CIR::Stmt.new(
            kind: "spawn",
            body: [p2_call_stmt("helper")],
            span: p2_span,
          ),
        ]),
      ]),
      p2_fn("Queue#helper", "Queue", "helper"),
    ])

    result_stmt = CrystalVerifier::Analysis::LockPropagation.new(mod_stmt).compute
    result_stmt["Queue#helper"]?.should be_nil

    mod_call = p2_module([
      p2_fn("Queue#publish", "Queue", "publish", [
        p2_sync_stmt("@lock", [
          p2_call_stmt("spawn", inlined_block: [p2_call_stmt("helper")]),
        ]),
      ]),
      p2_fn("Queue#helper", "Queue", "helper"),
    ])

    result_call = CrystalVerifier::Analysis::LockPropagation.new(mod_call).compute
    result_call["Queue#helper"]?.should be_nil
  end

  it "returns empty for methods with no callers" do
    mod = p2_module([
      p2_fn("Queue#orphan", "Queue", "orphan"),
    ])

    result = CrystalVerifier::Analysis::LockPropagation.new(mod).compute
    result["Queue#orphan"]?.should be_nil
  end

  it "matches overloaded methods by arity" do
    arg = CIR::Expr.new(kind: "lit", type_name: "Int32", span: p2_span)
    mod = p2_module([
      p2_fn("Queue#publish", "Queue", "publish", [
        p2_sync_stmt("@lock", [p2_call_stmt("drop_overflow", args: [arg])]),
        p2_call_stmt("drop_overflow"),
      ]),
      p2_fn("Queue#drop_overflow", "Queue", "drop_overflow", params: [] of CIR::Param),
      p2_fn("Queue#drop_overflow@1", "Queue", "drop_overflow", params: [CIR::Param.new("n", "Int32")]),
    ])

    result = CrystalVerifier::Analysis::LockPropagation.new(mod).compute
    result["Queue#drop_overflow@1"]?.should eq(Set{"@lock"})
    result["Queue#drop_overflow"]?.should be_nil
  end

  it "returns empty for purely recursive cycles with no external entry" do
    mod_self = p2_module([
      p2_fn("Queue#loop_fn", "Queue", "loop_fn", [
        p2_sync_stmt("@lock", [p2_call_stmt("loop_fn")]),
      ]),
    ])

    result_self = CrystalVerifier::Analysis::LockPropagation.new(mod_self).compute
    result_self["Queue#loop_fn"]?.should be_nil

    mod_mutual = p2_module([
      p2_fn("Queue#a", "Queue", "a", [
        p2_sync_stmt("@lock", [p2_call_stmt("b")]),
      ]),
      p2_fn("Queue#b", "Queue", "b", [
        p2_call_stmt("a"),
      ]),
    ])

    result_mutual = CrystalVerifier::Analysis::LockPropagation.new(mod_mutual).compute
    result_mutual["Queue#a"]?.should be_nil
    result_mutual["Queue#b"]?.should be_nil
  end

  it "never propagates locks into initialize and ignores non-self sync locks" do
    mod = p2_module([
      p2_fn("Queue#publish", "Queue", "publish", [
        p2_sync_stmt("@lock", [p2_call_stmt("initialize")]),
        p2_sync_stmt("other.@lock", [p2_call_stmt("other_locked_helper")]),
      ]),
      p2_fn("Queue#initialize", "Queue", "initialize"),
      p2_fn("Queue#other_locked_helper", "Queue", "other_locked_helper"),
    ])

    result = CrystalVerifier::Analysis::LockPropagation.new(mod).compute
    result["Queue#initialize"]?.should be_nil
    result["Queue#other_locked_helper"]?.should be_nil
  end

  it "does not treat local mutex variables as self locks while preserving getter locks" do
    mod = p2_module([
      p2_fn(
        "Queue#publish",
        "Queue",
        "publish",
        [
          CIR::Stmt.new(
            kind: "assign",
            target: "local_m",
            expr: CIR::Expr.new(kind: "call", type_name: "Mutex", name: "new", span: p2_span(1)),
            span: p2_span(1),
          ),
          p2_sync_stmt("local_m", [p2_call_stmt("local_helper", line: 2)], line: 2),
          p2_sync_stmt("param_m", [p2_call_stmt("param_helper", line: 3)], line: 3),
          p2_sync_stmt("msg_store_lock", [p2_call_stmt("getter_helper", line: 4)], line: 4),
        ],
        params: [CIR::Param.new("param_m", "Mutex")],
      ),
      p2_fn("Queue#local_helper", "Queue", "local_helper"),
      p2_fn("Queue#param_helper", "Queue", "param_helper"),
      p2_fn("Queue#getter_helper", "Queue", "getter_helper"),
    ])

    result = CrystalVerifier::Analysis::LockPropagation.new(mod).compute
    result["Queue#local_helper"]?.should be_nil
    result["Queue#param_helper"]?.should be_nil
    result["Queue#getter_helper"]?.should eq(Set{"@msg_store_lock"})
  end

  it "resets inherited locks on spawn in MonitorAnalyzer so MT007 still fires" do
    td = CIR::TypeDef.new(
      name: "Queue",
      kind: CIR::TypeKind::Class,
      span: p2_span(1),
      fields: [CIR::Field.new("@count", "Int32", guarded_by: "@lock")],
    )
    ivar_read = CIR::Stmt.new(
      kind: "expr",
      expr: CIR::Expr.new(kind: "ivar", type_name: "Int32", name: "@count", span: p2_span(10)),
      span: p2_span(10),
    )
    spawn_stmt_read = CIR::Stmt.new(
      kind: "spawn",
      body: [
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(kind: "ivar", type_name: "Int32", name: "@count", span: p2_span(11)),
          span: p2_span(11),
        ),
      ],
      span: p2_span(11),
    )
    spawn_call_read = p2_call_stmt(
      "spawn",
      inlined_block: [
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(kind: "ivar", type_name: "Int32", name: "@count", span: p2_span(12)),
          span: p2_span(12),
        ),
      ],
      line: 12,
    )
    mod = p2_module(
      [
        p2_fn("Queue#publish", "Queue", "publish", [
          p2_sync_stmt("@lock", [p2_call_stmt("helper", line: 5)], line: 4),
        ]),
        p2_fn("Queue#helper", "Queue", "helper", [ivar_read, spawn_stmt_read, spawn_call_read]),
      ],
      types: [td],
    )

    diags = CrystalVerifier::Analysis::MonitorAnalyzer.new(mod).check_guarded_fields
    diags.map(&.span.line).should eq([11, 12])
    diags.each do |d|
      d.code.should eq(CrystalVerifier::Analysis::MonitorAnalyzer::CODE_UNGUARDED_FIELD)
    end
  end
end
