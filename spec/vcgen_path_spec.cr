require "./spec_helper"
require "../src/frontend"
require "../src/backend/vcgen"
require "../src/backend/lean_emitter"
require "../src/backend/report_formatter"
require "../src/backend/counterexample_decoder"

private def check_crystal_source(source : String) : CrystalVerifier::Backend::VCGen::GapReport
  tmp_cr = File.tempname("cv_f1_", ".cr")
  tmp_lean = File.tempname("cv_f1_", ".lean")
  begin
    File.write(tmp_cr, source)
    analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp_cr)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
    obs = CrystalVerifier::Backend::VCGen.generate(mod)
    emitted = CrystalVerifier::Backend::LeanEmitter.emit(mod, obs)
    File.write(tmp_lean, emitted.source)
    CrystalVerifier::Backend::VCGen.run_and_report(tmp_lean, obs)
  ensure
    File.delete(tmp_cr) if File.exists?(tmp_cr)
    File.delete(tmp_lean) if File.exists?(tmp_lean)
  end
end

describe "F1 path-sensitive VCGen, decoder, and formatting" do
  it "decodes signed, unsigned, and boundary BitVec counterexamples into Crystal literals" do
    param_types = {
      "count"     => {"count", "Int64"},
      "port"      => {"port", "UInt32"},
      "offset"    => {"offset", "Int32"},
      "maybe_val" => {"maybe_val", "Int32?"},
    }
    raw = "count = 0x7fffffffffffffff#64, port = 0x00010000#32, offset = 0x80000000#32, maybe_val = none"
    decoded = CrystalVerifier::Backend::CounterexampleDecoder.decode(raw, param_types)
    decoded.size.should eq(4)

    decoded[0].name.should eq("count")
    decoded[0].crystal_literal.should eq("9223372036854775807_i64")
    decoded[0].label.should eq("Int64::MAX")

    decoded[1].name.should eq("port")
    decoded[1].crystal_literal.should eq("65536_u32")
    decoded[1].label.should be_nil

    decoded[2].name.should eq("offset")
    decoded[2].crystal_literal.should eq("-2147483648_i32")
    decoded[2].label.should eq("Int32::MIN")

    decoded[3].name.should eq("maybe_val")
    decoded[3].crystal_literal.should eq("nil")
  end

  it "does not emit integer PrimOps for String#+, Float64#*, or String#to_i32" do
    src = <<-CR
      def non_int_ops(a : String, b : String, x : Float64, y : Float64) : Float64
        c = a + b
        _n = c.to_i32
        x * y
      end
      puts non_int_ops("1", "2", 3.0, 4.0)
      CR
    tmp_cr = File.tempname("cv_nonint_", ".cr")
    begin
      File.write(tmp_cr, src)
      analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp_cr)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
      fn = mod.functions.find { |f| f.name == "non_int_ops" }.not_nil!
      obs = CrystalVerifier::Backend::VCGen.generate_for_function(fn)
      obs.should be_empty
    ensure
      File.delete(tmp_cr) if File.exists?(tmp_cr)
    end
  end

  it "detects signed <-> unsigned IntCastChecked bugs and discharges guarded casts" do
    src = <<-CR
      def bad_i32_to_u16(ch : Int32) : UInt16
        ch.to_u16
      end

      def good_i32_to_u16(ch : Int32) : UInt16
        return 0_u16 if ch < 0 || ch > 65535
        ch.to_u16
      end

      def bad_i32_to_u32(x : Int32) : UInt32
        x.to_u32
      end

      puts bad_i32_to_u16(1)
      puts good_i32_to_u16(1)
      puts bad_i32_to_u32(1)
      CR
    report = check_crystal_source(src)
    bad1 = report.gaps.select { |g| g.fn_id.includes?("bad_i32_to_u16") }
    good1 = report.gaps.select { |g| g.fn_id.includes?("good_i32_to_u16") }
    bad2 = report.gaps.select { |g| g.fn_id.includes?("bad_i32_to_u32") }

    bad1.size.should eq(1)
    bad1.first.op.should eq("IntCastChecked")
    bad1.first.decoded_counterexample.should_not be_empty
    good1.should be_empty
    bad2.size.should eq(1)
  end

  it "flags LavinMQ-style pre-fix bugs and discharges post-fix versions" do
    src = <<-CR
      # LavinMQ #5: count + 1 overflow vs guarded ternary
      def bad_inc(count : Int64) : Int64
        count + 1_i64
      end

      def good_inc(count : Int64) : Int64
        count < Int64::MAX ? count + 1_i64 : Int64::MAX
      end

      # LavinMQ #10: match_index + 1 overflow vs clamped/guarded
      def bad_raft_next(match_index : Int64, last : Int64) : Int64
        match_index + 1_i64
      end

      def good_raft_next(match_index : Int64, last : Int64) : Int64
        return 0_i64 if match_index < 0_i64 || match_index > last
        match_index < Int64::MAX ? match_index + 1_i64 : Int64::MAX
      end

      # LavinMQ C1: heartbeat * 2 overflow vs widened Int64
      def bad_heartbeat(hb : Int32) : Int32
        hb * 2
      end

      def good_heartbeat(hb : Int32) : Int64
        hb.to_i64 * 2_i64
      end

      # LavinMQ H6: div by zero vs early return
      def bad_pages(total : Int32, page_size : Int32) : Int32
        total // page_size
      end

      def good_pages(total : Int32, page_size : Int32) : Int32
        return 0 if page_size <= 0
        total // page_size
      end

      # LavinMQ CS3: short-circuit || negation before subtraction
      def bad_write_span(pos : Int64, size : Int64) : Int64
        size - pos
      end

      def good_write_span(pos : Int64, size : Int64) : Bool
        return false if pos < 0_i64 || pos > size || 4_i64 > size - pos
        true
      end

      # Unary negation overflow on Int32::MIN
      def bad_neg(x : Int32) : Int32
        -x
      end

      def good_neg(x : Int32) : Int32
        return 0 if x == Int32::MIN
        -x
      end

      # Clamp bounds discharge IntCastChecked
      def good_clamp_cast(x : Int32) : UInt8
        y = x.clamp(0, 255)
        y.to_u8
      end

      puts bad_inc(1_i64)
      puts good_inc(1_i64)
      puts bad_raft_next(1_i64, 10_i64)
      puts good_raft_next(1_i64, 10_i64)
      puts bad_heartbeat(10)
      puts good_heartbeat(10)
      puts bad_pages(10, 2)
      puts good_pages(10, 2)
      puts bad_write_span(1_i64, 10_i64)
      puts good_write_span(1_i64, 10_i64)
      puts bad_neg(5)
      puts good_neg(5)
      puts good_clamp_cast(12)
      CR

    report = check_crystal_source(src)
    failed_fns = report.gaps.map(&.fn_id)

    failed_fns.any?(&.includes?("bad_inc")).should be_true
    failed_fns.any?(&.includes?("good_inc")).should be_false

    failed_fns.any?(&.includes?("bad_raft_next")).should be_true
    failed_fns.any?(&.includes?("good_raft_next")).should be_false

    failed_fns.any?(&.includes?("bad_heartbeat")).should be_true
    failed_fns.any?(&.includes?("good_heartbeat")).should be_false

    failed_fns.any?(&.includes?("bad_pages")).should be_true
    failed_fns.any?(&.includes?("good_pages")).should be_false

    failed_fns.any?(&.includes?("bad_write_span")).should be_true
    failed_fns.any?(&.includes?("good_write_span")).should be_false

    failed_fns.any?(&.includes?("bad_neg")).should be_true
    failed_fns.any?(&.includes?("good_neg")).should be_false

    failed_fns.any?(&.includes?("good_clamp_cast")).should be_false

    # Verify agent & SARIF formatting
    agent_json = CrystalVerifier::Backend::ReportFormatter.format(report, report.gaps, mode: "agent")
    parsed_agent = JSON.parse(agent_json)
    parsed_agent["summary"]["gaps"].as_i.should eq(report.gaps.size)
    parsed_agent.as_h.has_key?("raw_output").should be_false

    sarif_json = CrystalVerifier::Backend::ReportFormatter.format(report, report.gaps, mode: "sarif")
    parsed_sarif = JSON.parse(sarif_json)
    parsed_sarif["version"].as_s.should eq("2.1.0")
    parsed_sarif["runs"][0]["results"].as_a.size.should eq(report.gaps.size)
  end
end
