require "./spec_helper"
require "../src/frontend/yield_inliner"
require "../src/backend/control_flow"

describe "ControlFlow and YieldInliner" do
  it "inlines non-escaping yield blocks at CIR level" do
    block_stmt = CIR::Stmt.new(kind: "assign", target: "acc", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(1_i64), span: CIR::Span.zero), span: CIR::Span.zero)
    call_expr = CIR::Expr.new(
      kind: "call",
      type_name: "Nil",
      name: "each",
      target: CIR::Expr.new(kind: "var", type_name: "Bytes", name: "buf", span: CIR::Span.zero),
      inlined_block: [block_stmt],
      span: CIR::Span.zero,
    )
    fn = CIR::Function.new(
      id: "Parser#scan",
      owner: "Parser",
      name: "scan",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::LocalMut],
      body: [CIR::Stmt.new(kind: "expr", expr: call_expr, span: CIR::Span.zero)],
      span: CIR::Span.zero,
    )
    inlined = CrystalVerifier::Frontend::YieldInliner.inline_function(fn)
    inlined.body.first.kind.should eq("yield_inline")
    inlined.body.first.body.size.should eq(1)
  end

  it "desugars while/break/next/early-return into whileFuel and LoopSignal" do
    w = CIR::Stmt.new(
      kind: "while",
      cond: CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(true), span: CIR::Span.zero),
      body: [
        CIR::Stmt.new(kind: "return", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(7_i64), span: CIR::Span.zero), span: CIR::Span.zero),
        CIR::Stmt.new(kind: "break", span: CIR::Span.zero),
        CIR::Stmt.new(kind: "next", span: CIR::Span.zero),
      ],
      span: CIR::Span.zero,
    )
    lean = CrystalVerifier::Backend::ControlFlow.lower_stmt(w, 64)
    lean.should contain("CrystalVerifier.whileFuel 64")
    lean.should contain("pure (.ret state (7))")
    lean.should contain("pure (.brk state)")
    lean.should contain("pure (.cont state)")
  end
end
