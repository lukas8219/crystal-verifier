require "./spec_helper"
require "../src/frontend/subset_gate"

private def make_module(functions : Array(CIR::Function)) : CIR::Module
  CIR::Module.new(
    entrypoint: "test.cr",
    drift_hash: "0" * 64,
    functions: functions,
  )
end

private def make_fn(id : String, body : Array(CIR::Stmt)) : CIR::Function
  CIR::Function.new(
    id: id,
    owner: id.split('#').first,
    name: id.split('#').last,
    params: [] of CIR::Param,
    return_type: "Nil",
    effects: [CIR::Effect::Pure],
    body: body,
    span: CIR::Span.new("app.cr", 1, 1),
  )
end

describe CrystalVerifier::Frontend::SubsetGate do
  it "rejects mutating Hash.new default block using []= with exact file:line:column" do
    call_span = CIR::Span.new("src/cache.cr", 42, 13)
    block = [
      CIR::Stmt.new(
        kind: "expr",
        expr: CIR::Expr.new(
          kind: "call",
          type_name: "Array(Int32)",
          name: "[]=",
          target: CIR::Expr.new(kind: "var", type_name: "Hash(String, Array(Int32))", name: "h", span: call_span),
          args: [
            CIR::Expr.new(kind: "var", type_name: "String", name: "k", span: call_span),
            CIR::Expr.new(kind: "call", type_name: "Array(Int32)", name: "new", span: call_span),
          ],
          span: CIR::Span.new("src/cache.cr", 42, 31),
        ),
        span: CIR::Span.new("src/cache.cr", 42, 31),
      ),
    ]
    hash_new = CIR::Expr.new(
      kind: "call",
      type_name: "Hash(String, Array(Int32))",
      name: "new",
      target: CIR::Expr.new(kind: "var", type_name: "Class", name: "Hash(String, Array(Int32))", span: call_span),
      inlined_block: block,
      span: call_span,
    )
    mod = make_module([make_fn("Cache#initialize", [CIR::Stmt.new(kind: "expr", expr: hash_new, span: call_span)])])

    diags = CrystalVerifier::Frontend::SubsetGate.check(mod)
    diags.size.should eq(1)
    d = diags.first
    d.code.should eq("SG001_MUTATING_HASH_DEFAULT")
    d.severity.should eq("error")
    d.span.should eq(call_span)
    d.message.should contain("src/cache.cr:42:13")
    d.message.should contain("Cache#initialize")
    CrystalVerifier::Frontend::SubsetGate.valid?(mod).should be_false
  end

  it "rejects nested mutating ::Hash.new default block inside an if branch" do
    call_span = CIR::Span.new("src/broker.cr", 18, 9)
    mut_stmt = CIR::Stmt.new(
      kind: "expr",
      expr: CIR::Expr.new(
        kind: "call",
        type_name: "Bool",
        name: "merge!",
        target: CIR::Expr.new(kind: "var", type_name: "Hash(String, Int32)", name: "h", span: call_span),
        span: call_span,
      ),
      span: call_span,
    )
    hash_new = CIR::Expr.new(
      kind: "call",
      type_name: "::Hash(String, Int32)",
      name: "new",
      target: CIR::Expr.new(kind: "var", type_name: "Class", name: "::Hash(String, Int32)", span: call_span),
      inlined_block: [mut_stmt],
      span: call_span,
    )
    if_stmt = CIR::Stmt.new(
      kind: "if",
      cond: CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(true), span: call_span),
      else_body: [CIR::Stmt.new(kind: "expr", expr: hash_new, span: call_span)],
      span: CIR::Span.new("src/broker.cr", 17, 5),
    )
    mod = make_module([make_fn("Broker#setup", [if_stmt])])

    diags = CrystalVerifier::Frontend::SubsetGate.check(mod)
    diags.size.should eq(1)
    diags.first.code.should eq("SG001_MUTATING_HASH_DEFAULT")
    diags.first.message.should contain("src/broker.cr:18:9")
  end

  it "allows index assignment inside block modeled as assign stmt" do
    call_span = CIR::Span.new("src/idx.cr", 9, 5)
    hash_new = CIR::Expr.new(
      kind: "call",
      type_name: "Hash(String, Int32)",
      name: "new",
      target: CIR::Expr.new(kind: "var", type_name: "Class", name: "Hash", span: call_span),
      inlined_block: [
        CIR::Stmt.new(
          kind: "assign",
          target: "h[k]",
          expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new("0"), span: call_span),
          span: call_span,
        ),
      ],
      span: call_span,
    )
    mod = make_module([make_fn("Idx#build", [CIR::Stmt.new(kind: "expr", expr: hash_new, span: call_span)])])

    diags = CrystalVerifier::Frontend::SubsetGate.check(mod)
    diags.size.should eq(1)
    diags.first.message.should contain("src/idx.cr:9:5")
  end

  it "allows pure non-mutating Hash.new default block and default value constructors" do
    span = CIR::Span.new("src/pure.cr", 10, 7)
    pure_block = [
      CIR::Stmt.new(
        kind: "expr",
        expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new("0"), span: span),
        span: span,
      ),
    ]
    pure_hash_new = CIR::Expr.new(
      kind: "call",
      type_name: "Hash(String, Int32)",
      name: "new",
      target: CIR::Expr.new(kind: "var", type_name: "Class", name: "Hash(String, Int32)", span: span),
      inlined_block: pure_block,
      span: span,
    )
    plain_hash_new = CIR::Expr.new(
      kind: "call",
      type_name: "Hash(String, Int32)",
      name: "new",
      target: CIR::Expr.new(kind: "var", type_name: "Class", name: "Hash(String, Int32)", span: span),
      args: [CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new("0"), span: span)],
      span: span,
    )
    mod = make_module([
      make_fn("Pure#ok", [
        CIR::Stmt.new(kind: "expr", expr: pure_hash_new, span: span),
        CIR::Stmt.new(kind: "expr", expr: plain_hash_new, span: span),
      ]),
    ])

    CrystalVerifier::Frontend::SubsetGate.check(mod).should be_empty
    CrystalVerifier::Frontend::SubsetGate.valid?(mod).should be_true
  end

  it "does not false-positive on non-Hash types whose name starts with Hash" do
    span = CIR::Span.new("src/hasher.cr", 5, 3)
    hasher_new = CIR::Expr.new(
      kind: "call",
      type_name: "Hasher",
      name: "new",
      target: CIR::Expr.new(kind: "var", type_name: "Class", name: "Hasher", span: span),
      inlined_block: [
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "push", span: span),
          span: span,
        ),
      ],
      span: span,
    )
    mod = make_module([make_fn("Hasher#make", [CIR::Stmt.new(kind: "expr", expr: hasher_new, span: span)])])

    CrystalVerifier::Frontend::SubsetGate.check(mod).should be_empty
  end

  it "suppresses local non-escaping mutating Hash.new only when escaping_only is true" do
    sp = CIR::Span.new("src/memo.cr", 10, 5)
    mut_block = [
      CIR::Stmt.new(
        kind: "expr",
        expr: CIR::Expr.new(
          kind: "call",
          type_name: "Int32",
          name: "[]=",
          target: CIR::Expr.new(kind: "var", type_name: "Hash(String, Int32)", name: "h", span: sp),
          args: [
            CIR::Expr.new(kind: "var", type_name: "String", name: "k", span: sp),
            CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new("1"), span: sp),
          ],
          span: sp,
        ),
        span: sp,
      ),
    ]
    hash_new = CIR::Expr.new(
      kind: "call",
      type_name: "Hash(String, Int32)",
      name: "new",
      target: CIR::Expr.new(kind: "const", type_name: "Hash(String, Int32).class", name: "Hash(String, Int32)", span: sp),
      inlined_block: mut_block,
      span: sp,
    )
    assign_local = CIR::Stmt.new(kind: "assign", target: "memo", expr: hash_new, span: sp)
    lookup_in_each = CIR::Stmt.new(
      kind: "expr",
      expr: CIR::Expr.new(
        kind: "call",
        type_name: "Nil",
        name: "each",
        target: CIR::Expr.new(kind: "var", type_name: "Array(String)", name: "items", span: sp),
        inlined_block: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "consume",
              args: [
                CIR::Expr.new(
                  kind: "call",
                  type_name: "Int32",
                  name: "[]",
                  target: CIR::Expr.new(kind: "var", type_name: "Hash(String, Int32)", name: "memo", span: sp),
                  args: [CIR::Expr.new(kind: "var", type_name: "String", name: "item", span: sp)],
                  span: sp,
                ),
              ],
              span: sp,
            ),
            span: sp,
          ),
        ],
        span: sp,
      ),
      span: sp,
    )
    local_mod = make_module([make_fn("Worker#run", [assign_local, lookup_in_each])])
    CrystalVerifier::Frontend::SubsetGate.check(local_mod).size.should eq(1)
    CrystalVerifier::Frontend::SubsetGate.check(local_mod, escaping_only: true).should be_empty

    # Returned via alias must still be flagged in escaping_only mode.
    alias_stmt = CIR::Stmt.new(kind: "assign", target: "out", expr: CIR::Expr.new(kind: "var", type_name: "Hash(String, Int32)", name: "memo", span: sp), span: sp)
    ret_stmt = CIR::Stmt.new(kind: "return", expr: CIR::Expr.new(kind: "var", type_name: "Hash(String, Int32)", name: "out", span: sp), span: sp)
    ret_mod = make_module([make_fn("Worker#build", [assign_local, alias_stmt, ret_stmt])])
    CrystalVerifier::Frontend::SubsetGate.check(ret_mod, escaping_only: true).size.should eq(1)

    # Passed as call argument must still be flagged.
    pass_stmt = CIR::Stmt.new(
      kind: "expr",
      expr: CIR::Expr.new(
        kind: "call",
        type_name: "Nil",
        name: "store",
        args: [CIR::Expr.new(kind: "var", type_name: "Hash(String, Int32)", name: "memo", span: sp)],
        span: sp,
      ),
      span: sp,
    )
    pass_mod = make_module([make_fn("Worker#share", [assign_local, pass_stmt])])
    CrystalVerifier::Frontend::SubsetGate.check(pass_mod, escaping_only: true).size.should eq(1)

    # Captured inside spawn must still be flagged.
    spawn_stmt = CIR::Stmt.new(
      kind: "spawn",
      body: [
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "call",
            type_name: "Int32",
            name: "[]",
            target: CIR::Expr.new(kind: "var", type_name: "Hash(String, Int32)", name: "memo", span: sp),
            args: [CIR::Expr.new(kind: "lit_string", type_name: "String", value: JSON::Any.new("k"), span: sp)],
            span: sp,
          ),
          span: sp,
        ),
      ],
      span: sp,
    )
    spawn_mod = make_module([make_fn("Worker#async", [assign_local, spawn_stmt])])
    CrystalVerifier::Frontend::SubsetGate.check(spawn_mod, escaping_only: true).size.should eq(1)

    # Assigned directly to an ivar must still be flagged.
    ivar_mod = make_module([make_fn("Worker#init_field", [CIR::Stmt.new(kind: "ivar_assign", target: "@cache", expr: hash_new, span: sp)])])
    CrystalVerifier::Frontend::SubsetGate.check(ivar_mod, escaping_only: true).size.should eq(1)
  end
end
