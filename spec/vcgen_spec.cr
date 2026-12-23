require "./spec_helper"
require "../src/backend/vcgen"
require "../src/backend/lean_emitter"

private def make_bugs_module : CIR::Module
  slice_span = CIR::Span.new("fixtures/vcgen/bugs.cr", 7, 7)
  slice_expr = CIR::Expr.new(
    kind: "prim",
    type_name: "UInt8",
    op: CIR::PrimOp::SliceIndexChecked,
    name: "[]",
    args: [
      CIR::Expr.new(kind: "var", type_name: "Int32", name: "i", span: slice_span),
      CIR::Expr.new(kind: "var", type_name: "Int32", name: "s_len", span: slice_span),
    ],
    span: slice_span,
  )
  fn_slice = CIR::Function.new(
    id: "VCGenBugs.off_by_one_read",
    owner: "VCGenBugs",
    name: "off_by_one_read",
    params: [
      CIR::Param.new("s", "Bytes"),
      CIR::Param.new("i", "Int32"),
    ],
    return_type: "UInt8",
    effects: [CIR::Effect::MayRaise],
    body: [
      CIR::Stmt.new(
        kind: "if",
        cond: CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(true), span: CIR::Span.new("fixtures/vcgen/bugs.cr", 6, 8)),
        body: [CIR::Stmt.new(kind: "return", expr: slice_expr, span: slice_span)],
        else_body: [CIR::Stmt.new(kind: "return", expr: CIR::Expr.new(kind: "lit_int", type_name: "UInt8", value: JSON::Any.new(0_i64), span: CIR::Span.new("fixtures/vcgen/bugs.cr", 9, 7)), span: CIR::Span.new("fixtures/vcgen/bugs.cr", 9, 7))],
        span: CIR::Span.new("fixtures/vcgen/bugs.cr", 6, 5),
      ),
    ],
    span: CIR::Span.new("fixtures/vcgen/bugs.cr", 5, 3),
  )

  add_span = CIR::Span.new("fixtures/vcgen/bugs.cr", 15, 5)
  add_expr = CIR::Expr.new(
    kind: "prim",
    type_name: "Int32",
    op: CIR::PrimOp::AddChecked,
    name: "+",
    args: [
      CIR::Expr.new(kind: "var", type_name: "Int32", name: "a", span: add_span),
      CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(1_i64), span: add_span),
    ],
    span: add_span,
  )
  fn_add = CIR::Function.new(
    id: "VCGenBugs.checked_inc",
    owner: "VCGenBugs",
    name: "checked_inc",
    params: [CIR::Param.new("a", "Int32")],
    return_type: "Int32",
    effects: [CIR::Effect::MayRaise],
    body: [CIR::Stmt.new(kind: "return", expr: add_expr, span: add_span)],
    span: CIR::Span.new("fixtures/vcgen/bugs.cr", 14, 3),
  )

  CIR::Module.new(
    entrypoint: "fixtures/vcgen/bugs.cr",
    drift_hash: "0000000000000000000000000000000000000000000000000000000000000006",
    functions: [fn_slice, fn_add],
  )
end

describe CrystalVerifier::Backend::VCGen do
  it "emits individual obligations for off-by-one slice read and checked Int32 overflow" do
    mod = make_bugs_module
    obs = CrystalVerifier::Backend::VCGen.generate(mod)
    obs.size.should eq(2)

    slice_ob = obs[0]
    slice_ob.op.should eq(CIR::PrimOp::SliceIndexChecked)
    slice_ob.fn_id.should eq("VCGenBugs.off_by_one_read")
    slice_ob.span.file.should eq("fixtures/vcgen/bugs.cr")
    slice_ob.span.line.should eq(7)
    slice_ob.span.column.should eq(7)
    slice_ob.lean_theorem.should contain("theorem #{slice_ob.id}")
    slice_ob.lean_theorem.should contain("BitVec.ult i s_len")

    add_ob = obs[1]
    add_ob.op.should eq(CIR::PrimOp::AddChecked)
    add_ob.fn_id.should eq("VCGenBugs.checked_inc")
    add_ob.span.file.should eq("fixtures/vcgen/bugs.cr")
    add_ob.span.line.should eq(15)
    add_ob.span.column.should eq(5)
    add_ob.lean_theorem.should contain("theorem #{add_ob.id}")
    add_ob.lean_theorem.should contain("1#32")
  end

  it "covers all 12 panic-producing PrimOps and skips wrapping arithmetic" do
    all_ops = [
      CIR::PrimOp::AddChecked,
      CIR::PrimOp::SubChecked,
      CIR::PrimOp::MulChecked,
      CIR::PrimOp::FloorDiv,
      CIR::PrimOp::FloorMod,
      CIR::PrimOp::TruncDiv,
      CIR::PrimOp::TruncMod,
      CIR::PrimOp::SliceIndexChecked,
      CIR::PrimOp::ArrayIndexSignedChecked,
      CIR::PrimOp::IntCastChecked,
      CIR::PrimOp::NotNilChecked,
      CIR::PrimOp::UnionDowncastChecked,
    ]
    stmts = all_ops.map_with_index do |op, i|
      span = CIR::Span.new("synthetic.cr", i + 1, 1)
      expr = CIR::Expr.new(
        kind: "prim",
        type_name: op == CIR::PrimOp::IntCastChecked ? "Int16" : "Int32",
        op: op,
        args: [
          CIR::Expr.new(kind: "var", type_name: "Int64", name: "a", span: span),
          CIR::Expr.new(kind: "var", type_name: "Int32", name: "b", span: span),
        ],
        span: span,
      )
      CIR::Stmt.new(kind: "expr", expr: expr, span: span)
    end
    # Wrapping op must NOT emit a VC obligation.
    wrap_span = CIR::Span.new("synthetic.cr", 99, 1)
    stmts << CIR::Stmt.new(
      kind: "expr",
      expr: CIR::Expr.new(kind: "prim", type_name: "Int32", op: CIR::PrimOp::AddWrap, span: wrap_span),
      span: wrap_span,
    )

    mod = CIR::Module.new(
      entrypoint: "synthetic.cr",
      drift_hash: "0000000000000000000000000000000000000000000000000000000000000007",
      functions: [
        CIR::Function.new(
          id: "AllOps.run",
          owner: "AllOps",
          name: "run",
          params: [] of CIR::Param,
          return_type: "Nil",
          effects: [] of CIR::Effect,
          body: stmts,
          span: CIR::Span.new("synthetic.cr", 1, 1),
        ),
      ],
    )
    obs = CrystalVerifier::Backend::VCGen.generate(mod)
    obs.map(&.op).should eq(all_ops)
  end

  it "emits Lean source with proof/code line ratio <= 15:1" do
    mod = make_bugs_module
    obs = CrystalVerifier::Backend::VCGen.generate(mod)
    result = CrystalVerifier::Backend::LeanEmitter.emit(mod, obs)

    result.source.should contain("import CrystalPrelude")
    result.source.should contain("import CrystalVC")
    result.source.should contain("theorem #{obs[0].id}")
    result.source.should contain("theorem #{obs[1].id}")
    result.ratio.should be <= 15.0
    result.within_ratio_limit?.should be_true
  end

  it "catches both off-by-one and Int32 overflow via Lean bv_decide with counterexamples and file:line" do
    mod = make_bugs_module
    obs = CrystalVerifier::Backend::VCGen.generate(mod)

    # Also test exact off-by-one precondition (i <= s_len -> i < s_len) and overflow via crystal_vc/bv_decide.
    lean_source = <<-LEAN
    import Std.Tactic.BVDecide
    import CrystalPrelude
    import CrystalVC

    open CrystalVerifier

    -- Source: fixtures/vcgen/bugs.cr:7:7 (SliceIndexChecked)
    theorem #{obs[0].id} (s_len i : BitVec 32) :
        BitVec.ule i s_len → BitVec.ult i s_len := by
      crystal_vc

    -- Source: fixtures/vcgen/bugs.cr:15:5 (AddChecked)
    theorem #{obs[1].id} (a : BitVec 32) :
        ¬ (a.msb = false ∧ (a + 1#32).msb = true) := by
      crystal_vc
    LEAN

    tmp = File.tempfile("vcgen_bugs", ".lean") do |file|
      file.print(lean_source)
    end
    begin
      report = CrystalVerifier::Backend::VCGen.run_and_report(tmp.path, obs)
      report.total_vcs.should eq(2)
      report.discharged_vcs.should eq(0)
      report.failed_vcs.should eq(2)
      report.exit_code.should_not eq(0)
      report.gaps.size.should eq(2)

      slice_gap = report.gaps.find { |g| g.op == "SliceIndexChecked" }
      slice_gap.should_not be_nil
      sg = slice_gap.not_nil!
      sg.location.should eq("fixtures/vcgen/bugs.cr:7:7")
      sg.lean_line.should be > 0
      sg.counterexample.should_not be_nil
      sg.counterexample.not_nil!.should contain("s_len =")
      sg.counterexample.not_nil!.should contain("i =")

      add_gap = report.gaps.find { |g| g.op == "AddChecked" }
      add_gap.should_not be_nil
      ag = add_gap.not_nil!
      ag.location.should eq("fixtures/vcgen/bugs.cr:15:5")
      ag.lean_line.should be > 0
      ag.counterexample.should_not be_nil
      ag.counterexample.not_nil!.should contain("0x7fffffff#32")

      # Confirm GapReport JSON serialization round-trip.
      roundtripped = CrystalVerifier::Backend::VCGen::GapReport.from_json(report.to_json)
      roundtripped.gaps.size.should eq(2)
      roundtripped.gaps[0].location.should eq(report.gaps[0].location)
      roundtripped.gaps[1].counterexample.should eq(report.gaps[1].counterexample)
    ensure
      tmp.delete
    end
  end

  it "runs Lean directly on LeanEmitter output for the generated bugs module" do
    mod = make_bugs_module
    obs = CrystalVerifier::Backend::VCGen.generate(mod)
    emitted = CrystalVerifier::Backend::LeanEmitter.emit(mod, obs)
    emitted.ratio.should be <= 15.0

    tmp = File.tempfile("vcgen_emitted", ".lean") do |file|
      file.print(emitted.source)
    end
    begin
      report = CrystalVerifier::Backend::VCGen.run_and_report(tmp.path, obs)
      report.total_vcs.should eq(2)
      report.failed_vcs.should eq(2)
      report.gaps.each do |gap|
        gap.counterexample.should_not be_nil
        gap.file.should eq("fixtures/vcgen/bugs.cr")
      end
      add_gap = report.gaps.find { |g| g.op == "AddChecked" }.not_nil!
      add_gap.counterexample.not_nil!.should contain("0x7fffffff#32")
    ensure
      tmp.delete
    end
  end
end
