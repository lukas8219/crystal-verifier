require "./spec_helper"
require "../src/frontend"
require "../src/analysis/boundary_taint"
require "../src/backend/contract_parser"
require "../src/backend/vcgen"
require "../src/backend/lean_emitter"
require "../src/lifecycle"

describe "F2 trust-boundary taint, contracts, and VC ratchet" do
  it "classifies external boundary functions and 2-hop callees as Tier A_external" do
    src = <<-CR
      def inner_parse(n : Int32) : Int32
        n + 1
      end

      def mid_handler(n : Int32) : Int32
        inner_parse(n)
      end

      def external_entry(buf : Bytes) : Int32
        mid_handler(buf.size)
      end

      def pure_internal(x : Int32) : Int32
        x + 1
      end

      puts external_entry(Bytes.empty)
      puts pure_internal(1)
      CR
    tmp_cr = File.tempname("cv_f2_taint_", ".cr")
    begin
      File.write(tmp_cr, src)
      analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp_cr)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
      taint = CrystalVerifier::Analysis::BoundaryTaint.analyze(mod, hops: 2)

      taint.external?("Program#external_entry").should be_true
      taint.external?("Program#mid_handler").should be_true
      taint.external?("Program#inner_parse").should be_true
      taint.external?("Program#pure_internal").should be_false

      obs = CrystalVerifier::Backend::VCGen.generate(mod)
      CrystalVerifier::Analysis::BoundaryTaint.annotate!(obs, taint)
      obs.find { |o| o.fn_id == "Program#inner_parse" }.not_nil!.tier.should eq("A_external")
      obs.find { |o| o.fn_id == "Program#pure_internal" }.not_nil!.tier.should eq("B_internal")
    ensure
      File.delete(tmp_cr) if File.exists?(tmp_cr)
    end
  end

  it "uses @[Requires] to discharge callee VCs and emit caller-side obligations + overlay" do
    src = <<-CR
      annotation Requires
      end

      annotation Ensures
      end

      class MathBox
        @[Requires("d != 0")]
        @[Ensures("result >= 0")]
        def safe_div(a : Int32, d : Int32) : Int32
          a // d
        end

        def bad_caller(a : Int32, d : Int32) : Int32
          safe_div(a, d)
        end

        def good_caller(a : Int32, d : Int32) : Int32
          return 0 if d == 0
          safe_div(a, d)
        end
      end

      mb = MathBox.new
      puts mb.bad_caller(10, 2)
      puts mb.good_caller(10, 2)
      CR
    tmp_cr = File.tempname("cv_f2_contract_", ".cr")
    tmp_lean = File.tempname("cv_f2_contract_", ".lean")
    begin
      File.write(tmp_cr, src)
      analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp_cr)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump

      extra_facts = CrystalVerifier::Backend::ContractParser.build_extra_facts(mod)
      obs = CrystalVerifier::Backend::VCGen.generate(mod, extra_facts_by_fn: extra_facts)
      call_obs = CrystalVerifier::Backend::ContractParser.generate_callsite_obligations(mod)
      call_obs.size.should eq(2)

      all_obs = obs + call_obs
      emitted = CrystalVerifier::Backend::LeanEmitter.emit(mod, all_obs)
      File.write(tmp_lean, emitted.source)
      report = CrystalVerifier::Backend::VCGen.run_and_report(tmp_lean, all_obs)

      # bad_caller fails the caller-side requires VC; good_caller passes it
      report.gaps.any? { |g| g.fn_id == "MathBox#bad_caller" }.should be_true
      report.gaps.any? { |g| g.fn_id == "MathBox#good_caller" }.should be_false

      overlay = CrystalVerifier::Backend::ContractParser.generate_overlay(mod)
      overlay.should contain("verify_contracts")
      overlay.should contain("ContractViolation")
      overlay.should contain("d != 0")
    ensure
      File.delete(tmp_cr) if File.exists?(tmp_cr)
      File.delete(tmp_lean) if File.exists?(tmp_lean)
    end
  end

  it "tracks line-number-resilient VC baseline ratchets" do
    tmp_base = File.tempname("cv_vc_base_", ".json")
    begin
      CrystalVerifier::Lifecycle::VCBaselineDiff.save(
        tmp_base,
        [{"AddChecked", "/repo/src/a.cr", "A#f|AddChecked|prop1"}],
        root_dir: "/repo",
      )
      # Same gap on a shifted line -> PASS
      dr_pass = CrystalVerifier::Lifecycle::VCBaselineDiff.diff(
        [{"AddChecked", "/repo/src/a.cr", "A#f|AddChecked|prop1", 99, 5}],
        tmp_base,
        root_dir: "/repo",
      )
      dr_pass.clean?.should be_true
      dr_pass.unchanged_count.should eq(1)

      # New gap -> FAIL
      dr_fail = CrystalVerifier::Lifecycle::VCBaselineDiff.diff(
        [
          {"AddChecked", "/repo/src/a.cr", "A#f|AddChecked|prop1", 99, 5},
          {"MulChecked", "/repo/src/a.cr", "A#g|MulChecked|prop2", 12, 3},
        ],
        tmp_base,
        root_dir: "/repo",
      )
      dr_fail.clean?.should be_false
      dr_fail.new_findings.size.should eq(1)
    ensure
      File.delete(tmp_base) if File.exists?(tmp_base)
    end
  end
end
