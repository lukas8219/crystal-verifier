require "./spec_helper"
require "../src/backend/vcgen"
require "../src/backend/lean_emitter"
require "../src/frontend"
require "../src/verification/auto_formal_verifier"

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

  it "escapes Lean 4 keywords (from, prefix) in binders and compiles cleanly" do
    sp = CIR::Span.new("kw.cr", 10, 1)
    expr = CIR::Expr.new(
      kind: "prim",
      type_name: "Int32",
      op: CIR::PrimOp::AddChecked,
      args: [
        CIR::Expr.new(kind: "var", type_name: "Int32", name: "from", span: sp),
        CIR::Expr.new(kind: "var", type_name: "Int32", name: "prefix", span: sp),
      ],
      span: sp,
    )
    fn = CIR::Function.new(
      id: "Kw.add",
      owner: "Kw",
      name: "add",
      params: [CIR::Param.new("from", "Int32"), CIR::Param.new("prefix", "Int32")],
      return_type: "Int32",
      effects: [CIR::Effect::MayRaise],
      body: [CIR::Stmt.new(kind: "return", expr: expr, span: sp)],
      span: sp,
    )
    obs = CrystalVerifier::Backend::VCGen.generate_for_function(fn)
    obs.size.should eq(1)
    obs.first.lean_theorem.should contain("(v_from : BitVec 32)")
    obs.first.lean_theorem.should contain("(v_prefix : BitVec 32)")

    lean_source = <<-LEAN
      import Std.Tactic.BVDecide
      import CrystalPrelude
      import CrystalVC

      open CrystalVerifier

      #{obs.first.lean_theorem}
      LEAN
    tmp = File.tempfile("vcgen_kw", ".lean") { |f| f.print(lean_source) }
    begin
      report = CrystalVerifier::Backend::VCGen.run_and_report(tmp.path, obs)
      report.gaps.size.should eq(1)
      report.gaps.first.kind.should eq("counterexample")
      report.gaps.first.counterexample.should_not be_nil
    ensure
      tmp.delete
    end
  end

  it "drops loop-carried variable guards in while and iterator blocks" do
    sp = CIR::Span.new("loop.cr", 1, 1)
    count_var = CIR::Expr.new(kind: "var", type_name: "Int32", name: "count", span: sp)
    inc_expr = CIR::Expr.new(
      kind: "prim",
      type_name: "Int32",
      op: CIR::PrimOp::AddChecked,
      args: [count_var, CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(1_i64), span: sp)],
      span: sp,
    )
    loop_call = CIR::Expr.new(
      kind: "call",
      type_name: "Nil",
      name: "times",
      target: CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(3_i64), span: sp),
      inlined_block: [CIR::Stmt.new(kind: "assign", target: "count", expr: inc_expr, span: sp)],
      span: sp,
    )
    fn_iter = CIR::Function.new(
      id: "Loop.iter",
      owner: "Loop",
      name: "iter",
      params: [] of CIR::Param,
      return_type: "Int32",
      effects: [CIR::Effect::LocalMut],
      body: [
        CIR::Stmt.new(kind: "assign", target: "count", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(0_i64), span: sp), span: sp),
        CIR::Stmt.new(kind: "expr", expr: loop_call, span: sp),
      ],
      span: sp,
    )
    obs_iter = CrystalVerifier::Backend::VCGen.generate_for_function(fn_iter)
    obs_iter.size.should eq(1)
    obs_iter.first.lean_theorem.should_not contain("count = 0#32")

    fn_while = CIR::Function.new(
      id: "Loop.wh",
      owner: "Loop",
      name: "wh",
      params: [CIR::Param.new("n", "Int32")],
      return_type: "Int32",
      effects: [CIR::Effect::LocalMut],
      body: [
        CIR::Stmt.new(kind: "assign", target: "count", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(0_i64), span: sp), span: sp),
        CIR::Stmt.new(
          kind: "while",
          cond: CIR::Expr.new(kind: "prim", type_name: "Bool", op: CIR::PrimOp::Lt, args: [count_var, CIR::Expr.new(kind: "var", type_name: "Int32", name: "n", span: sp)], span: sp),
          body: [CIR::Stmt.new(kind: "assign", target: "count", expr: inc_expr, span: sp)],
          span: sp,
        ),
      ],
      span: sp,
    )
    obs_while = CrystalVerifier::Backend::VCGen.generate_for_function(fn_while)
    obs_while.size.should eq(1)
    obs_while.first.lean_theorem.should_not contain("count = 0#32")
  end

  it "skips non-integer ops and widening casts, folds constants, and discharges is_a? downcasts" do
    sp = CIR::Span.new("types.cr", 1, 1)
    stmts = [
      # String + String -> skip
      CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "prim", type_name: "Unknown", op: CIR::PrimOp::AddChecked, args: [CIR::Expr.new(kind: "lit_string", type_name: "String", value: JSON::Any.new("a"), span: sp), CIR::Expr.new(kind: "var", type_name: "String", name: "s", span: sp)], span: sp), span: sp),
      # Time::Span - Time::Span -> skip
      CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "prim", type_name: "Unknown", op: CIR::PrimOp::SubChecked, args: [CIR::Expr.new(kind: "var", type_name: "Time::Span", name: "t1", span: sp), CIR::Expr.new(kind: "var", type_name: "Time::Span", name: "t2", span: sp)], span: sp), span: sp),
      # Float64 * Float64 -> skip
      CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "prim", type_name: "Unknown", op: CIR::PrimOp::MulChecked, args: [CIR::Expr.new(kind: "var", type_name: "Float64", name: "f1", span: sp), CIR::Expr.new(kind: "var", type_name: "Float64", name: "f2", span: sp)], span: sp), span: sp),
      # String#to_u16 -> skip
      CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "prim", type_name: "UInt16", op: CIR::PrimOp::IntCastChecked, target: CIR::Expr.new(kind: "var", type_name: "String", name: "s", span: sp), span: sp), span: sp),
      # Widening Int32 -> Int64 -> skip
      CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "prim", type_name: "Int64", op: CIR::PrimOp::IntCastChecked, target: CIR::Expr.new(kind: "var", type_name: "Int32", name: "i32", span: sp), span: sp), span: sp),
    ]
    fn_skip = CIR::Function.new(
      id: "Types.skips",
      owner: "Types",
      name: "skips",
      params: [CIR::Param.new("s", "String"), CIR::Param.new("t1", "Time::Span"), CIR::Param.new("t2", "Time::Span"), CIR::Param.new("f1", "Float64"), CIR::Param.new("f2", "Float64"), CIR::Param.new("i32", "Int32")],
      return_type: "Nil",
      effects: [] of CIR::Effect,
      body: stmts,
      span: sp,
    )
    CrystalVerifier::Backend::VCGen.generate_for_function(fn_skip).should be_empty

    # Constant folding 8 * 1024 * 1024 and is_a?(Int32) downcast
    inner_mul = CIR::Expr.new(
      kind: "prim",
      type_name: "Int32",
      op: CIR::PrimOp::MulChecked,
      args: [
        CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(8_i64), span: sp),
        CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(1024_i64), span: sp),
      ],
      span: sp,
    )
    outer_mul = CIR::Expr.new(
      kind: "prim",
      type_name: "Int32",
      op: CIR::PrimOp::MulChecked,
      args: [inner_mul, CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(1024_i64), span: sp)],
      span: sp,
    )
    is_a_cond = CIR::Expr.new(
      kind: "prim",
      type_name: "Bool",
      op: CIR::PrimOp::UnionTagCheck,
      args: [
        CIR::Expr.new(kind: "var", type_name: "Int32 | String", name: "u", span: sp),
        CIR::Expr.new(kind: "lit_string", type_name: "String", value: JSON::Any.new("Int32"), span: sp),
      ],
      span: sp,
    )
    downcast = CIR::Expr.new(
      kind: "prim",
      type_name: "Int32",
      op: CIR::PrimOp::UnionDowncastChecked,
      target: CIR::Expr.new(kind: "var", type_name: "Int32 | String", name: "u", span: sp),
      span: sp,
    )
    fn_ok = CIR::Function.new(
      id: "Types.ok",
      owner: "Types",
      name: "ok",
      params: [CIR::Param.new("u", "Int32 | String")],
      return_type: "Int32",
      effects: [] of CIR::Effect,
      body: [
        CIR::Stmt.new(kind: "expr", expr: outer_mul, span: sp),
        CIR::Stmt.new(kind: "if", cond: is_a_cond, body: [CIR::Stmt.new(kind: "expr", expr: downcast, span: sp)], span: sp),
      ],
      span: sp,
    )
    obs_ok = CrystalVerifier::Backend::VCGen.generate_for_function(fn_ok)
    obs_ok.size.should eq(1)
    lean_source = "import Std.Tactic.BVDecide\nimport CrystalPrelude\nimport CrystalVC\n\nopen CrystalVerifier\n\n" + obs_ok.map(&.lean_theorem).join("\n\n")
    tmp = File.tempfile("vcgen_fold", ".lean") { |f| f.print(lean_source) }
    begin
      report = CrystalVerifier::Backend::VCGen.run_and_report(tmp.path, obs_ok)
      report.failed_vcs.should eq(0)
      report.discharged_vcs.should eq(1)
    ensure
      tmp.delete
    end
  end

  it "classifies counterexample vs opaque_abstraction vs tool_error and deduplicates per vc_id" do
    sp = CIR::Span.new("g.cr", 1, 1)
    ob_add = CrystalVerifier::Backend::VCGen::VCObligation.new("vc_add", "G.add", CIR::PrimOp::AddChecked, sp, "theorem vc_add := by crystal_vc")
    ob_nn = CrystalVerifier::Backend::VCGen::VCObligation.new("vc_nn", "G.nn", CIR::PrimOp::NotNilChecked, sp, "theorem vc_nn := by crystal_vc")
    ob_err = CrystalVerifier::Backend::VCGen::VCObligation.new("vc_err", "G.err", CIR::PrimOp::SubChecked, sp, "theorem vc_err := by crystal_vc")

    lean_src = <<-LEAN
      theorem vc_add : True := by
        trivial
      theorem vc_nn : True := by
        trivial
      theorem vc_err : True := by
        trivial
      LEAN
    output = <<-OUT
      test.lean:1:2: error: The prover found a counterexample, consider the following assignment:
      a = 0x7fffffff#32
      test.lean:1:4: error: tactic 'bv_decide' failed
      test.lean:3:2: error: The prover found a counterexample, consider the following assignment:
      opt_val.isSome = false
      test.lean:5:2: error: unexpected token 'from'; expected identifier
      OUT
    report = CrystalVerifier::Backend::VCGen.parse_lean_output("test.lean", lean_src, output, [ob_add, ob_nn, ob_err], 1)
    report.gaps.size.should eq(2)
    report.failed_vcs.should eq(2)
    report.lean_errors.size.should eq(1)
    report.lean_errors.any? { |e| e.vc_id == "vc_err" }.should be_true
    report.discharged_vcs.should eq(0)
    report.gaps.find { |g| g.vc_id == "vc_add" }.not_nil!.kind.should eq("counterexample")
    report.gaps.find { |g| g.vc_id == "vc_nn" }.not_nil!.kind.should eq("opaque_abstraction")
  end

  it "P14: infers literal/call types, skips non-int/const-size/tautologies, preserves widths, bounds rand/IO.copy/Int32::MAX, and filters unit-step counters and lib/" do
    src = <<-CR
      require "time"

      FRAMES = ["a", "b", "c"]

      def str_and_char(method : String, path : String) : String
        '/' + method + "\#{path}"
      end

      def time_and_float(t : Time, s : Time::Span) : Float64
        _t2 = t + s
        15.0 * rand
      end

      def int64_and_u64(a : Int64, b : Int64, u : UInt64, d : UInt32)
        _sum = a + b
        _q = u // d
      end

      def guarded_max(v : Int64) : Bool
        return false if v > Int32::MAX
        _w = v + 1_i64
        true
      end

      def rand_and_const_mod(i : Int32) : Int32
        _r = rand(30) + 5
        i % FRAMES.size
      end

      def counter_vs_param(limit : Int32) : Int32
        count = 0
        count += 1
        _x = limit + 1
        count
      end

      def io_copy_cast(src : IO, dst : IO) : UInt32
        n = IO.copy(src, dst)
        n.to_u32
      end

      puts str_and_char("GET", "/")
      puts time_and_float(Time.utc, 1.seconds)
      int64_and_u64(1_i64, 2_i64, 10_u64, 2_u32)
      puts guarded_max(5_i64)
      puts rand_and_const_mod(4)
      puts counter_vs_param(10)
      io_copy_cast(IO::Memory.new, IO::Memory.new)
      CR
    tmp = File.tempfile("cv_p14_vc", ".cr") { |f| f.print(src) }
    begin
      analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp.path)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
      obs = CrystalVerifier::Backend::VCGen.generate(mod)

      obs.select { |o| o.fn_id == "Program#str_and_char" }.should be_empty
      obs.select { |o| o.fn_id == "Program#time_and_float" }.should be_empty
      obs.select { |o| o.fn_id == "Program#rand_and_const_mod" && o.op == CIR::PrimOp::FloorMod }.should be_empty

      i64_ob = obs.find { |o| o.fn_id == "Program#int64_and_u64" && o.op == CIR::PrimOp::AddChecked }.not_nil!
      i64_ob.lean_theorem.should contain("BitVec 64")
      u64_ob = obs.find { |o| o.fn_id == "Program#int64_and_u64" && o.op == CIR::PrimOp::FloorDiv }.not_nil!
      u64_ob.lean_theorem.should contain("BitVec 64")
      u64_ob.lean_theorem.should_not contain("0x80000000")

      max_ob = obs.find { |o| o.fn_id == "Program#guarded_max" && o.op == CIR::PrimOp::AddChecked }.not_nil!
      max_ob.lean_theorem.should contain("2147483647")

      rand_ob = obs.find { |o| o.fn_id == "Program#rand_and_const_mod" && o.op == CIR::PrimOp::AddChecked }.not_nil!
      rand_ob.lean_theorem.should contain("rand_val")
      rand_ob.lean_theorem.should contain("30#32")

      cp_obs = obs.select { |o| o.fn_id == "Program#counter_vs_param" && o.op == CIR::PrimOp::AddChecked }
      cp_obs.any?(&.is_unit_step_counter).should be_true
      cp_obs.any? { |o| !o.is_unit_step_counter && o.lean_theorem.includes?("limit") }.should be_true

      io_ob = obs.find { |o| o.fn_id == "Program#io_copy_cast" && o.op == CIR::PrimOp::IntCastChecked }.not_nil!
      io_ob.lean_theorem.should contain("BitVec.sle (BitVec.ofInt 64 0)")

      # Verify no reflexive tautology `x = x` was emitted anywhere
      obs.each do |o|
        o.lean_theorem.should_not match(/:\n\s+([^=\s]+)\s*=\s*\1\s*:=\s*by/)
      end

      # Verify AutoFormalVerifier drops unit-step counters and skips lib/ unless include_deps: true
      sp_lib = CIR::Span.new("lib/foo/src/foo.cr", 5, 1)
      fn_lib = CIR::Function.new(
        id: "LibFoo#add", owner: "LibFoo", name: "add",
        params: [CIR::Param.new("x", "Int32")], return_type: "Int32", effects: [CIR::Effect::MayRaise],
        body: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "prim", type_name: "Int32", op: CIR::PrimOp::AddChecked, args: [CIR::Expr.new(kind: "var", type_name: "Int32", name: "x", span: sp_lib), CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(1_i64), span: sp_lib)], span: sp_lib), span: sp_lib)],
        span: sp_lib,
      )
      combined_mod = CIR::Module.new(entrypoint: mod.entrypoint, drift_hash: mod.drift_hash, types: mod.types, functions: mod.functions + [fn_lib])
      av_default = CrystalVerifier::Verification::AutoFormalVerifier.new(combined_mod, library_mode: true, verify_lean: false).verify
      av_default.functions.any? { |f| f.fn_id == "LibFoo#add" }.should be_false
      cp_status = av_default.functions.find { |f| f.fn_id == "Program#counter_vs_param" }.not_nil!
      cp_status.vcs_total.should eq(1)

      av_deps = CrystalVerifier::Verification::AutoFormalVerifier.new(combined_mod, library_mode: true, verify_lean: false, include_deps: true).verify
      av_deps.functions.any? { |f| f.fn_id == "LibFoo#add" }.should be_true
    ensure
      tmp.delete
    end
  end

  it "P15: skips Float64 total_milliseconds, Float64|Int32 unions, String#to_u* parsing, preserves UInt16 shifts, bounds inline IO.copy, and marks opaque fallback operands" do
    src = <<-CR
      require "time"

      def elapsed_text(elapsed : Time::Span) : String
        millis = elapsed.total_milliseconds
        millis < 1 ? "\#{(millis * 1000).round(2)}us" : "\#{millis.round(2)}ms"
      end

      def decode_time_like(s : String?)
        hours = s.try &.to_f
        hours ||= 0
        hours * 3600 + 1
      end

      def parse_addr_parts(addr : String, group : String) : UInt16
        addr.split('.').each { |octet| _ = octet.to_u8 }
        val = group.to_u16(16)
        _hi = (val >> 8).to_u8
        val
      end

      def inline_io_copy_cast(src : IO, dst : IO) : UInt64
        IO.copy(src, dst).to_u64
      end

      def opaque_pow_add(count : Int32) : Int32
        (count ** 4) + 15
      end

      puts elapsed_text(1.milliseconds)
      puts decode_time_like("1")
      puts parse_addr_parts("1.2.3.4", "ff")
      puts inline_io_copy_cast(IO::Memory.new, IO::Memory.new)
      puts opaque_pow_add(2)
      CR
    tmp = File.tempfile("cv_p15_vc", ".cr") { |f| f.print(src) }
    begin
      analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp.path)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
      obs = CrystalVerifier::Backend::VCGen.generate(mod)

      obs.select { |o| o.fn_id == "Program#elapsed_text" }.should be_empty
      obs.select { |o| o.fn_id == "Program#decode_time_like" }.should be_empty
      parse_obs = obs.select { |o| o.fn_id == "Program#parse_addr_parts" && o.op == CIR::PrimOp::IntCastChecked }
      parse_obs.size.should eq(1)
      parse_obs[0].lean_theorem.should contain("BitVec 16")
      parse_obs[0].lean_theorem.should match(/val(_v\d+)? >>> 8#16/)
      shift_lean = "import Std.Tactic.BVDecide\nimport CrystalPrelude\nimport CrystalVC\nopen CrystalVerifier\n#{parse_obs[0].lean_theorem}\n"
      shift_tmp = File.tempfile("cv_p15_shift", ".lean") { |f| f.print(shift_lean) }
      begin
        shift_rep = CrystalVerifier::Backend::VCGen.run_and_report(shift_tmp.path, parse_obs)
        shift_rep.discharged_vcs.should eq(1)
        shift_rep.failed_vcs.should eq(0)
      ensure
        shift_tmp.delete
      end

      io_ob = obs.find { |o| o.fn_id == "Program#inline_io_copy_cast" && o.op == CIR::PrimOp::IntCastChecked }.not_nil!
      io_ob.has_opaque_operand.should be_false
      io_ob.lean_theorem.should contain("io_copy_bytes")
      io_ob.lean_theorem.should contain("BitVec.sle (BitVec.ofInt 64 0) io_copy_bytes")

      pow_ob = obs.find { |o| o.fn_id == "Program#opaque_pow_add" && o.op == CIR::PrimOp::AddChecked }.not_nil!
      pow_ob.has_opaque_operand.should be_true

      fake_out = "AutoVCs.lean:3:3: error: The prover found a counterexample, consider the following assignment:\na = 0x7fffffff#32\n"
      lean_src = "theorem #{pow_ob.id} (a : BitVec 32) : True := by\n  sorry\n"
      report = CrystalVerifier::Backend::VCGen.parse_lean_output("AutoVCs.lean", lean_src, fake_out, [pow_ob], 1)
      report.gaps.size.should eq(1)
      report.gaps[0].kind.should eq("opaque_abstraction")
    ensure
      tmp.delete
    end
  end

  it "A6: emits CrystalStd.String import and autoImplicit false, and type-checks CrystalString/BytesView deriving DecidableEq, Repr" do
    sp = CIR::Span.new("app.cr", 1, 1)
    td = CIR::TypeDef.new(
      name: "Packet",
      kind: CIR::TypeKind::Struct,
      fields: [
        CIR::Field.new("@label", "String"),
        CIR::Field.new("@payload", "Bytes"),
      ],
      span: sp,
    )
    mod = CIR::Module.new(entrypoint: "app.cr", drift_hash: "0" * 64, types: [td], functions: [] of CIR::Function)
    emitted = CrystalVerifier::Backend::LeanEmitter.emit_source(mod, obligations: [] of CrystalVerifier::Backend::VCGen::VCObligation)
    emitted.should contain("import CrystalStd.String")
    emitted.should contain("set_option autoImplicit false")

    struct_src = "#{emitted}\n#check (inferInstance : DecidableEq Packet)\n#check (inferInstance : Repr Packet)\n"
    lean_tmp = File.tempfile("cv_a6_struct", ".lean") { |f| f.print(struct_src) }
    begin
      stdout_buf = IO::Memory.new
      stderr_buf = IO::Memory.new
      status = Process.run("lake", ["env", "lean", lean_tmp.path], chdir: CrystalVerifier::Backend::VCGen.default_lean_dir, output: stdout_buf, error: stderr_buf)
      status.success?.should be_true, "Lean failed:\n#{stdout_buf}\n#{stderr_buf}"
    ensure
      lean_tmp.delete
    end
  end
end
