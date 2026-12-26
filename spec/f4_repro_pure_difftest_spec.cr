require "./spec_helper"
require "../src/frontend"
require "../src/backend/vcgen"
require "../src/backend/lean_emitter"
require "../src/backend/repro_generator"
require "../src/backend/pure_function_emitter"
require "../src/conformance/diff_tester"

describe "F4 repro generator, expanded pure emitter, and differential trace replay" do
  it "confirms a real overflow bug via ReproGenerator.evaluate(run: true)" do
    src = <<-CR
      def will_overflow(x : Int32) : Int32
        x + 1
      end
      puts will_overflow(1)
      CR
    tmp_cr = File.tempname("cv_f4_repro_", ".cr")
    tmp_lean = File.tempname("cv_f4_repro_", ".lean")
    begin
      File.write(tmp_cr, src)
      analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp_cr)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
      obs = CrystalVerifier::Backend::VCGen.generate(mod)
      emitted = CrystalVerifier::Backend::LeanEmitter.emit(mod, obs)
      File.write(tmp_lean, emitted.source)
      report = CrystalVerifier::Backend::VCGen.run_and_report(tmp_lean, obs)
      report.gaps.should_not be_empty

      outcome = CrystalVerifier::Backend::ReproGenerator.evaluate(
        tmp_cr,
        report.gaps.first,
        mod,
        run: true,
      )
      outcome.status.should eq("CONFIRMED_RUNTIME")
      outcome.exception_class.should eq("OverflowError")
    ensure
      File.delete(tmp_cr) if File.exists?(tmp_cr)
      File.delete(tmp_lean) if File.exists?(tmp_lean)
    end
  end

  it "emits compilable pure Lean 4 functions for Array(Int32) and Hash(Int32, Int32)" do
    src = <<-CR
      struct Bag
        def initialize(@items : Array(Int32), @map : Hash(Int32, Int32))
        end

        def empty_items? : Bool
          @items.empty?
        end

        def first_item? : Int32?
          @items.first?
        end

        def lookup(k : Int32) : Int32?
          @map[k]?
        end

        def has_entry?(k : Int32) : Bool
          @map.has_key?(k)
        end
      end

      b = Bag.new([1, 2], {1 => 10})
      puts b.empty_items?
      puts b.first_item?
      puts b.lookup(1)
      puts b.has_entry?(1)
      CR
    tmp_cr = File.tempname("cv_f4_pure_", ".cr")
    tmp_lean = File.tempname("cv_f4_pure_", ".lean")
    begin
      File.write(tmp_cr, src)
      analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp_cr)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
      res = CrystalVerifier::Backend::LeanEmitter.emit_pure_module(mod, namespace: "BagTest")
      res.source.should contain("List (BitVec 32)")
      res.source.should contain("List (BitVec 32 × BitVec 32)")
      res.source.should_not contain("partial def")
      res.source.should_not contain("sorry")

      File.write(tmp_lean, res.source)
      home = ENV["HOME"]? || ""
      st = Process.run(
        "lake",
        ["env", "lean", File.expand_path(tmp_lean)],
        env: {"PATH" => "#{home}/.elan/bin:#{ENV["PATH"]?}"},
        chdir: File.expand_path("../lean", __DIR__),
        output: IO::Memory.new,
        error: IO::Memory.new,
      )
      st.success?.should be_true
    ensure
      File.delete(tmp_cr) if File.exists?(tmp_cr)
      File.delete(tmp_lean) if File.exists?(tmp_lean)
    end
  end

  it "detects divergence on a buggy prefetch model and passes on the fixed one" do
    traces = CrystalVerifier::Conformance::DiffTester.generate_prefetch_traces(prefetch: 2, steps: 60, seed: 7_u64)

    # Fixed implementation matches 100%
    p = 2
    u = 0
    cap = true
    good_report = CrystalVerifier::Conformance::DiffTester.compare(traces) do |st|
      case st.op
      when "deliver"
        if cap && u < p
          u += 1
          cap = u < p
        end
      when "ack"
        if u > 0
          u -= 1
          cap = u < p
        end
      when "set_prefetch"
        p = st.args[0].as_i
        cap = p == 0 ? true : (u < p)
      end
      JSON::Any.new({"unacked" => JSON::Any.new(u.to_i64), "prefetch" => JSON::Any.new(p.to_i64), "has_capacity" => JSON::Any.new(cap)})
    end
    good_report.pass?.should be_true
    good_report.matched_steps.should eq(60)

    # Buggy implementation (mirrors LavinMQ AMQP-ST-01: prefetch 0 sets has_capacity = false)
    p2 = 2
    u2 = 0
    cap2 = true
    bad_report = CrystalVerifier::Conformance::DiffTester.compare(traces) do |st|
      case st.op
      when "deliver"
        if cap2 && u2 < p2
          u2 += 1
          cap2 = u2 < p2
        end
      when "ack"
        if u2 > 0
          u2 -= 1
          cap2 = u2 < p2
        end
      when "set_prefetch"
        p2 = st.args[0].as_i
        cap2 = u2 < p2 # BUG: fails when p2 == 0!
      end
      JSON::Any.new({"unacked" => JSON::Any.new(u2.to_i64), "prefetch" => JSON::Any.new(p2.to_i64), "has_capacity" => JSON::Any.new(cap2)})
    end
    bad_report.pass?.should be_false
    bad_report.divergences.should_not be_empty
  end
end
