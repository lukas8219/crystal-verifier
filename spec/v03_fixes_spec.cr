require "./spec_helper"
require "../src/frontend"
require "../src/frontend/cir_cache"
require "../src/frontend/manifest"
require "../src/backend/vcgen"
require "../src/backend/lean_emitter"
require "../src/backend/value_lowering"
require "../src/backend/counterexample_decoder"
require "../src/backend/report_formatter"
require "../src/backend/repro_generator"
require "../src/analysis/escape_analyzer"
require "../src/analysis/mhp_analyzer"
require "../src/analysis/mt_auditor"

private def v03_check_source(source : String) : CrystalVerifier::Backend::VCGen::GapReport
  tmp_cr = File.tempname("cv_v03_", ".cr")
  tmp_lean = File.tempname("cv_v03_", ".lean")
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

describe "v0.3 fixes" do
  it "isolates CirCache keys across slices/targets/flags and round-trips deep JSON (>150 nesting)" do
    tmp_dir = File.tempname("cv_v03_cache_", "")
    Dir.mkdir_p(tmp_dir)
    begin
      ep = File.join(tmp_dir, "app.cr")
      File.write(ep, "puts 1\n")

      k_a = CrystalVerifier::Frontend::CirCache.compute_key(ep, tmp_dir, "m", [] of String, ["A"], "slice_a", false)
      k_b = CrystalVerifier::Frontend::CirCache.compute_key(ep, tmp_dir, "m", [] of String, ["B"], "slice_b", false)
      k_flag = CrystalVerifier::Frontend::CirCache.compute_key(ep, tmp_dir, "m", ["skip_videojs_download"], ["A"], "slice_a", false)
      k_all = CrystalVerifier::Frontend::CirCache.compute_key(ep, tmp_dir, "m", [] of String, ["A"], "slice_a", true)

      k_a.should_not eq(k_b)
      k_a.should_not eq(k_flag)
      k_a.should_not eq(k_all)

      # Build >150 nested CIR expressions to exceed Crystal's default nesting limit of 99.
      deep = CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new("1"), span: CIR::Span.zero)
      160.times do
        deep = CIR::Expr.new(kind: "prim", type_name: "Int32", op: CIR::PrimOp::NegChecked, name: "-", args: [deep], span: CIR::Span.zero)
      end
      fn = CIR::Function.new(
        id: "deep_fn",
        owner: "Program",
        name: "deep_fn",
        params: [] of CIR::Param,
        return_type: "Int32",
        effects: [CIR::Effect::Pure],
        body: [CIR::Stmt.new(kind: "return", expr: deep, span: CIR::Span.zero)],
        span: CIR::Span.zero,
        drift_hash: "deep",
      )
      mod = CIR::Module.new(entrypoint: ep, drift_hash: "deep", functions: [fn])
      CrystalVerifier::Frontend::CirCache.save(tmp_dir, k_a, mod)
      loaded = CrystalVerifier::Frontend::CirCache.load(tmp_dir, k_a)
      loaded.should_not be_nil
      loaded.not_nil!.functions.size.should eq(1)
    ensure
      FileUtils.rm_rf(tmp_dir)
    end
  end

  it "separates Lean elaboration errors from VC gaps, enforces gaps <= total_vcs, and decodes spurious Option/Union counterexamples" do
    sp = CIR::Span.new("a.cr", 10, 5)
    ob1 = CrystalVerifier::Backend::VCGen::VCObligation.new(
      id: "vc_fn_0_not_nil",
      fn_id: "fn",
      op: CIR::PrimOp::NotNilChecked,
      span: sp,
      lean_theorem: "theorem vc_fn_0_not_nil (x : Option Unit) : x.isSome = true := by\n  crystal_vc",
      param_types: {"x" => {"x", "String?"}},
    )
    ob2 = CrystalVerifier::Backend::VCGen::VCObligation.new(
      id: "vc_fn_1_add",
      fn_id: "fn",
      op: CIR::PrimOp::AddChecked,
      span: sp,
      lean_theorem: "theorem vc_fn_1_add (a : BitVec 32) : a = a := by\n  crystal_vc",
    )
    lean_src = <<-LEAN
    structure Bad where
      x : UnknownType
    #{ob1.lean_theorem}
    #{ob2.lean_theorem}
    LEAN
    lean_out = <<-OUT
    tmp.lean:2:4: error: failed to synthesize DecidableEq UnknownType
    tmp.lean:4:2: error: The prover found a potentially spurious counterexample:
    - It abstracted the following unsupported expressions as opaque variables: [BitVec.ofBool x.isSome]
    Consider the following assignment:
    BitVec.ofBool x.isSome = 0x0#1
    tmp.lean:6:2: error: typeclass instance problem is stuck
      Repr ?m.123
    OUT

    report = CrystalVerifier::Backend::VCGen.parse_lean_output("tmp.lean", lean_src, lean_out, [ob1, ob2], 1)
    report.total_vcs.should eq(2)
    report.gaps.size.should eq(1)
    report.gaps.size.should be <= report.total_vcs
    report.lean_errors.size.should eq(2)
    report.discharged_vcs.should eq(0)
    report.gaps.any? { |g| g.vc_id == "unknown" }.should be_false

    ce = report.gaps.first.decoded_counterexample
    ce.size.should eq(1)
    ce.first.name.should eq("x")
    ce.first.crystal_literal.should eq("nil")
    ce.first.crystal_type.should eq("String?")

    agent_json = CrystalVerifier::Backend::ReportFormatter.format(report, report.gaps, mode: "agent")
    parsed = JSON.parse(agent_json)
    parsed["summary"]["lean_errors"].as_i.should eq(2)
    parsed["lean_errors"].as_a.size.should eq(2)

    # Non-primitive struct containing Proc/keyword field emits safely without DecidableEq/Repr
    unsafe_td = CIR::TypeDef.new(
      name: "Router",
      kind: CIR::TypeKind::Struct,
      span: CIR::Span.zero,
      fields: [
        CIR::Field.new(name: "@instance", type_name: "Proc(Int32, Int32)"),
        CIR::Field.new(name: "@prec", type_name: "Router"),
      ],
    )
    vl = CrystalVerifier::Backend::ValueLowering
    vl.typedef_lean_safe?(unsafe_td).should be_false
    vl.lower_typedef(unsafe_td).should_not contain("deriving")
    vl.lower_typedef(unsafe_td).should contain("instance_")
    vl.lower_typedef(unsafe_td).should contain("prec_")

    emitted = CrystalVerifier::Backend::LeanEmitter.emit(CIR::Module.new(entrypoint: "a.cr", drift_hash: "h", types: [unsafe_td]))
    emitted.source.should contain("-- skipped non-primitive typedef Router")
    emitted.source.should_not contain("deriving DecidableEq")
  end

  it "loads both --format=json and --format=agent in ReproGenerator and confirms a 1-arg static class method" do
    tmp_dir = File.tempname("cv_v03_repro_", "")
    Dir.mkdir_p(tmp_dir)
    begin
      ep = File.join(tmp_dir, "util.cr")
      File.write(ep, <<-CR)
        module MyMod
          module Util
            def self.retry_delay(attempts : Int32) : Int32
              attempts - 1
            end
          end
        end
        CR
      agent_json = {
        "summary" => {"total_vcs" => 1, "discharged" => 0, "gaps" => 1, "tier_a" => 1, "tier_b" => 0, "lean_errors" => 0},
        "gaps"    => [
          {
            "vc_id"          => "vc_retry_0_sub",
            "fn_id"          => "MyMod::Util.retry_delay",
            "op"             => "SubChecked",
            "tier"           => "A_external",
            "priority_hint"  => "P0-P2",
            "location"       => "#{ep}:4:15",
            "snippet"        => "attempts - 1",
            "active_guards"  => [] of String,
            "counterexample" => [
              {"name" => "attempts", "type" => "Int32", "crystal" => "-2147483648_i32", "label" => "Int32::MIN"},
            ],
            "hint" => "guard bounds",
          },
        ],
        "lean_errors" => [] of String,
      }.to_json

      gaps = CrystalVerifier::Backend::ReproGenerator.load_gaps_from_report(agent_json)
      gaps.size.should eq(1)
      gaps.first.file.should eq(ep)
      gaps.first.line.should eq(4)
      gaps.first.decoded_counterexample.first.crystal_literal.should eq("-2147483648_i32")

      outcome = CrystalVerifier::Backend::ReproGenerator.evaluate(ep, gaps.first, nil, run: true)
      outcome.status.should eq("CONFIRMED_RUNTIME")
      outcome.exception_class.should eq("OverflowError")

      # Invalid JSON schema raises ArgumentError
      expect_raises(ArgumentError) do
        CrystalVerifier::Backend::ReproGenerator.load_gaps_from_report(%({"foo": 123}))
      end
    ensure
      FileUtils.rm_rf(tmp_dir)
    end
  end

  it "scales MhpAnalyzer to a 500-function cyclic call graph in under 1 second" do
    funcs = [] of CIR::Function
    500.times do |i|
      next_i = (i + 1) % 500
      body = [] of CIR::Stmt
      if i == 0
        body << CIR::Stmt.new(
          kind: "spawn",
          body: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "f1", span: CIR::Span.new("g.cr", 1, 1)), span: CIR::Span.new("g.cr", 1, 1))],
          span: CIR::Span.new("g.cr", 1, 1),
        )
      elsif i == 250
        body << CIR::Stmt.new(
          kind: "spawn",
          body: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "f251", span: CIR::Span.new("g.cr", 2, 1)), span: CIR::Span.new("g.cr", 2, 1))],
          span: CIR::Span.new("g.cr", 2, 1),
        )
      end
      calls = i == 251 ? ["f#{next_i}", "f100"] : ["f#{next_i}"]
      funcs << CIR::Function.new(
        id: "f#{i}",
        owner: "",
        name: "f#{i}",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::Pure],
        calls: calls,
        body: body,
        span: CIR::Span.new("g.cr", i + 1, 1),
        drift_hash: "h#{i}",
      )
    end
    mod = CIR::Module.new(entrypoint: "g.cr", drift_hash: "g", functions: funcs)
    t0 = Time.instant
    esc = CrystalVerifier::Analysis::EscapeAnalyzer.new(mod).analyze
    mhp = CrystalVerifier::Analysis::MhpAnalyzer.new(mod, esc).analyze
    elapsed = Time.instant - t0
    elapsed.should be < 1.second
    mhp.fn_fibers["f100"].any?(&.multi_instance).should be_true
  end

  it "detects mutated global/cvar/const collections and Radix::Tree while sparing read-only constants, and exempts Channel from MT000" do
    src = <<-CR
      module Radix
        class Tree(T)
          def initialize
            @v = [] of T
          end
          def add(path : String, payload : T)
            @v << payload
          end
          def find(path : String)
            @v.first?
          end
        end
      end

      module App
        MUT_HASH = {} of String => Int32
        RO_HASH  = {"a" => 1}
        @@cv_map = {} of String => Int32

        def self.cv_map
          @@cv_map
        end

        def self.write_mut(k : String, v : Int32)
          MUT_HASH[k] = v
          self.cv_map[k] = v
        end

        def self.read_ro(k : String)
          RO_HASH[k]?
        end
      end

      class Router
        def initialize
          @tree = Radix::Tree(Int32).new
        end
        def add(p : String, v : Int32)
          @tree.add(p, v)
        end
        def find(p : String)
          @tree.find(p)
        end
      end

      class Worker
        def run_channel_ok
          ch = Channel(Int32).new
          spawn { ch.send(1) }
          ch.receive
        end

        def run_mutable_bad
          ch = Channel(Array(Int32)).new
          buf = [1, 2]
          spawn { ch.send(buf) }
          buf << 3
        end
      end

      def run_router
        r = Router.new
        spawn { r.add("/a", 1) }
        spawn { puts r.find("/a") }
      end

      App.write_mut("k", 1)
      puts App.read_ro("a")
      run_router
      w = Worker.new
      w.run_channel_ok
      w.run_mutable_bad
      CR

    tmp_cr = File.tempname("cv_v03_mt_", ".cr")
    begin
      File.write(tmp_cr, src)
      analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp_cr)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
      diags = CrystalVerifier::Analysis::MTAuditor.new(mod).audit

      mt002 = diags.select { |d| d.code == "MT002_COLLECTION_RACE" }
      mt002.any?(&.message.includes?("const:MUT_HASH")).should be_true
      mt002.any?(&.message.includes?("@@cv_map")).should be_true
      mt002.any?(&.message.includes?("Radix::Tree")).should be_true
      mt002.any?(&.message.includes?("RO_HASH")).should be_false

      mt000 = diags.select { |d| d.code == "MT000_CHANNEL_ALIAS_AFTER_SEND" }
      mt000.any?(&.message.includes?("'ch'")).should be_false
      mt000.any?(&.message.includes?("'buf'")).should be_true
    ensure
      File.delete(tmp_cr) if File.exists?(tmp_cr)
    end
  end

  it "sanitizes :: to . in emit-lean --namespace and parses flags in Manifest" do
    toml = <<-TOML
      name = "invidious"
      entrypoint = "src/invidious.cr"
      targets = ["Invidious*"]
      flags = ["skip_videojs_download"]

      [slices]
      core = ["Invidious::Core"]
      TOML
    manifest = CrystalVerifier::Frontend::Manifest.parse_toml(toml)
    manifest.flags.should eq(["skip_videojs_download"])
    manifest.for_slice("core").flags.should eq(["skip_videojs_download"])

    tmp_cr = File.tempname("cv_v03_ns_", ".cr")
    tmp_lean = File.tempname("cv_v03_ns_", ".lean")
    begin
      File.write(tmp_cr, <<-CR)
        struct Pt
          def initialize(@x : Int32)
          end
          def x : Int32
            @x
          end
        end
        puts Pt.new(1).x
        CR
      analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp_cr)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
      res = CrystalVerifier::Backend::LeanEmitter.emit_pure_module(mod, namespace: "Foo::Bar::Baz")
      res.source.should contain("namespace Foo.Bar.Baz")
      res.source.should contain("end Foo.Bar.Baz")
      res.source.should_not contain("::")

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

  it "folds safe constants, models IO.copy >= 0 and size >= 0, and handles String#split soundness" do
    src = <<-CR
      LIMIT = 8 * 1024 * 1024

      def good_limit_check(n : Int64) : Int64
        return 0_i64 if n > LIMIT
        n + 1_i64
      end

      def good_io_copy(src : IO::Memory, dst : IO::Memory) : Int64
        n = IO.copy(src, dst)
        return 0_i64 if n > 1024_i64
        n + 1_i64
      end

      def good_split_first(s : String) : String
        s.split(" ")[0]
      end

      def bad_split_second(s : String) : String
        s.split(" ")[1]
      end

      def bad_split_no_args(s : String) : String
        s.split[0]
      end

      def bad_split_remove_empty(s : String) : String
        s.split(",", remove_empty: true)[0]
      end

      def good_size_minus_one(arr : Array(Int32)) : Int32
        return 0 if arr.empty?
        arr.size - 1
      end

      puts good_limit_check(1_i64)
      puts good_io_copy(IO::Memory.new("a"), IO::Memory.new)
      puts good_split_first("a b")
      puts bad_split_second("a b")
      puts bad_split_no_args("a")
      puts bad_split_remove_empty("a,b")
      puts good_size_minus_one([1, 2])
      CR

    report = v03_check_source(src)
    failed_fns = report.gaps.map(&.fn_id)

    failed_fns.any?(&.includes?("good_limit_check")).should be_false
    failed_fns.any?(&.includes?("good_io_copy")).should be_false
    failed_fns.any?(&.includes?("good_split_first")).should be_false
    failed_fns.any?(&.includes?("good_size_minus_one")).should be_false

    failed_fns.any?(&.includes?("bad_split_second")).should be_true
    failed_fns.any?(&.includes?("bad_split_no_args")).should be_true
    failed_fns.any?(&.includes?("bad_split_remove_empty")).should be_true
  end
end
