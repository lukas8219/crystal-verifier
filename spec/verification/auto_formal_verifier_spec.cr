require "../spec_helper"
require "file_utils"
require "../../src/frontend"
require "../../src/verification/auto_formal_verifier"

private def auto_verify_source(
  source : String,
  emit_dir : String? = nil,
  verify_lean : Bool = true,
  library_mode : Bool = true,
) : CrystalVerifier::Verification::FormalCoverageSummary
  dir = File.tempname("cv_av_")
  FileUtils.mkdir_p(dir)
  path = File.join(dir, "app.cr")
  File.write(path, source)
  begin
    analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
    CrystalVerifier::Verification::AutoFormalVerifier.new(
      mod,
      repo: "av_spec",
      commit: "0",
      root_dir: dir,
      library_mode: library_mode,
      emit_dir: emit_dir,
      verify_lean: verify_lean,
    ).verify
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe CrystalVerifier::Verification::AutoFormalVerifier do
  it "discharges guarded div/cast/not_nil VCs automatically via Lean 4 without manual Lean" do
    source = <<-CR
      def safe_div(a : Int32, b : Int32) : Int32
        return 0 if b <= 0
        a // b
      end

      def safe_cast(x : Int64) : UInt16
        return 0_u16 if x < 0
        if x <= 65535
          x.to_u16
        else
          0_u16
        end
      end

      def safe_not_nil(s : String?) : String
        return "" if s.nil?
        s.not_nil!
      end

      puts safe_div(10, 2)
      puts safe_cast(42_i64)
      puts safe_not_nil("ok")
      CR

    emit_dir = File.tempname("cv_av_out_")
    begin
      summary = auto_verify_source(source, emit_dir: emit_dir, verify_lean: true)
      summary.vc_lean_kernel_checked.should be_true
      summary.vcs_total.should be >= 3
      summary.vcs_failed.should eq(0)
      summary.vcs_discharged.should eq(summary.vcs_total)
      summary.emitted_vc_file.should_not be_nil
      File.exists?(summary.emitted_vc_file.not_nil!).should be_true
    ensure
      FileUtils.rm_rf(emit_dir)
    end
  end

  it "refutes unguarded port.to_u16 and a // b via Lean bv_decide with concrete counterexamples" do
    source = <<-CR
      def unsafe_div(a : Int32, b : Int32) : Int32
        a // b
      end

      def unsafe_port(port : Int32) : UInt16
        port.to_u16
      end

      puts unsafe_div(10, 2)
      puts unsafe_port(80)
      CR

    summary = auto_verify_source(source, verify_lean: true)
    summary.vc_lean_kernel_checked.should be_true
    summary.vcs_failed.should be >= 2
    summary.auto_vc_failed.should be >= 2

    div_fn = summary.functions.find { |f| f.name == "unsafe_div" }
    div_fn.should_not be_nil
    div_fn.not_nil!.status.should eq("auto_vc_failed")
    div_fn.not_nil!.counterexamples.should_not be_empty

    port_fn = summary.functions.find { |f| f.name == "unsafe_port" }
    port_fn.should_not be_nil
    port_fn.not_nil!.status.should eq("auto_vc_failed")
    port_fn.not_nil!.counterexamples.should_not be_empty
  end

  it "emits and kernel-checks pure Crystal helpers with zero manual Lean" do
    source = <<-CR
      def clamp_positive(x : Int32) : Int32
        x < 0 ? 0 : x
      end

      def is_even(n : UInt32) : Bool
        (n & 1_u32) == 0_u32
      end

      puts clamp_positive(-5)
      puts is_even(4_u32)
      CR

    summary = auto_verify_source(source, verify_lean: true)
    summary.pure_lean_emitted_count.should be >= 1
    summary.pure_lean_kernel_checked.should be_true
    summary.pure_lean_kernel_ok.should be_true
    summary.auto_pure_lean.should be >= 1
  end

  it "classifies unsafe/yielding functions as needs_manual_lean with rationale" do
    source = <<-CR
      def touch_ptr(p : Pointer(UInt8)) : UInt8
        p.value
      end

      def yield_worker : Nil
        Fiber.yield
      end

      buf = Slice(UInt8).new(4, 0_u8)
      puts touch_ptr(buf.to_unsafe)
      yield_worker
      CR

    summary = auto_verify_source(source, verify_lean: true)
    manual = summary.functions.select { |f| f.status == "needs_manual_lean" }
    manual.any? { |f| f.name == "touch_ptr" }.should be_true
    manual.any? { |f| f.name == "yield_worker" }.should be_true
    ptr_fn = manual.find { |f| f.name == "touch_ptr" }.not_nil!
    ptr_fn.rationale.should_not be_empty
  end

  it "refuses to emit generated Lean files into the protected lean/ directory" do
    source = <<-CR
      def id_val(x : Int32) : Int32
        x
      end
      puts id_val(1)
      CR

    protected_dir = File.expand_path("lean", Dir.current)
    expect_raises(Exception, /protected lean\//) do
      auto_verify_source(source, emit_dir: protected_dir, verify_lean: false)
    end
  end

  it "filters compiler-synthesized .allocate functions and normalizes GapEntry file paths" do
    sp_zero = CIR::Span.new("", 0, 0)
    sp_real = CIR::Span.new("/tmp/fake_repo/src/math.cr", 12, 5)
    fn_alloc = CIR::Function.new(
      id: "Box.allocate",
      owner: "Box",
      name: "allocate",
      params: [] of CIR::Param,
      return_type: "Box",
      effects: [] of CIR::Effect,
      body: [] of CIR::Stmt,
      span: sp_zero,
    )
    fn_div = CIR::Function.new(
      id: "Math.unsafe_div",
      owner: "Math",
      name: "unsafe_div",
      params: [CIR::Param.new("a", "Int32"), CIR::Param.new("b", "Int32")],
      return_type: "Int32",
      effects: [CIR::Effect::MayRaise],
      body: [
        CIR::Stmt.new(
          kind: "return",
          expr: CIR::Expr.new(
            kind: "prim",
            type_name: "Int32",
            op: CIR::PrimOp::FloorDiv,
            args: [
              CIR::Expr.new(kind: "var", type_name: "Int32", name: "a", span: sp_real),
              CIR::Expr.new(kind: "var", type_name: "Int32", name: "b", span: sp_real),
            ],
            span: sp_real,
          ),
          span: sp_real,
        ),
      ],
      span: sp_real,
    )
    mod = CIR::Module.new(
      entrypoint: "/tmp/fake_repo/src/math.cr",
      drift_hash: "0" * 64,
      functions: [fn_alloc, fn_div],
    )
    summary = CrystalVerifier::Verification::AutoFormalVerifier.new(
      mod,
      repo: "norm_spec",
      commit: "0",
      root_dir: "/tmp/fake_repo",
      library_mode: true,
      verify_lean: true,
    ).verify
    summary.total_live_fns.should eq(1)
    summary.functions.any? { |f| f.name == "allocate" }.should be_false
    summary.gaps.should_not be_empty
    summary.gaps.first.file.should eq("src/math.cr")
    summary.gaps.first.file.should_not start_with("/tmp/fake_repo")
  end

  it "A2: skips closed-world dead-method pruning when manifest selects explicit targets" do
    sp = CIR::Span.new("/tmp/fake_repo/src/target.cr", 10, 1)
    fn_main = CIR::Function.new(
      id: "<main>", owner: "", name: "<main>", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect, is_main: true,
      body: [] of CIR::Stmt, span: sp,
    )
    fn_target = CIR::Function.new(
      id: "Mod::Helper#calc", owner: "Mod::Helper", name: "calc", params: [CIR::Param.new("x", "Int32")], return_type: "Int32", effects: [] of CIR::Effect,
      body: [CIR::Stmt.new(kind: "return", expr: CIR::Expr.new(kind: "var", type_name: "Int32", name: "x", span: sp), span: sp)],
      span: sp,
    )
    mod = CIR::Module.new(entrypoint: "/tmp/fake_repo/src/app.cr", drift_hash: "0" * 64, functions: [fn_main, fn_target])
    manifest = CrystalVerifier::Frontend::Manifest.new(name: "slice_test", entrypoint: "/tmp/fake_repo/src/app.cr", targets: ["Mod::Helper"])

    summary_untargeted = CrystalVerifier::Verification::AutoFormalVerifier.new(
      mod, repo: "slice", commit: "0", root_dir: "/tmp/fake_repo", library_mode: false, verify_lean: false).verify
    summary_untargeted.total_selected_fns.should eq(0)

    summary_targeted = CrystalVerifier::Verification::AutoFormalVerifier.new(
      mod, repo: "slice", commit: "0", root_dir: "/tmp/fake_repo", library_mode: false, verify_lean: false, manifest: manifest).verify
    summary_targeted.total_selected_fns.should eq(1)
    summary_targeted.functions.first.fn_id.should eq("Mod::Helper#calc")
  end
end
