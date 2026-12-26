require "../spec_helper"
require "file_utils"
require "../../src/frontend"
require "../../src/analysis/bug_hunter"

private def hunt_source(source : String, library_mode : Bool = true) : Array(CrystalVerifier::Analysis::BugFinding)
  dir = File.tempname("cv_bh_")
  FileUtils.mkdir_p(dir)
  path = File.join(dir, "app.cr")
  File.write(path, source)
  begin
    analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
    CrystalVerifier::Analysis::BugHunter.new(mod, repo: "bh_spec", commit: "0", root_dir: dir, library_mode: library_mode).hunt
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe CrystalVerifier::Analysis::BugHunter do
  it "BUG001: flags unchecked division by zero and stays quiet when guarded" do
    source = <<-CR
      def unsafe_div(a : Int32, b : Int32) : Int32
        a // b
      end

      def safe_div(a : Int32, b : Int32) : Int32
        return 0 if b == 0
        a // b
      end

      def safe_const_div(a : Int32) : Int32
        a // 2
      end

      PAGE_SIZE = 4096

      def safe_const_ref_div(a : Int32) : Int32
        a // PAGE_SIZE
      end

      def safe_ternary_div(total : UInt64, count : UInt64) : UInt64
        count.zero? ? 0_u64 : total // count
      end

      def safe_negated_lte_div(cap : Int32, delay : Int32) : Int32
        return 0 if delay <= 0
        cap // delay
      end

      def safe_string_format(name : String) : String
        "hello %s" % name
      end

      puts unsafe_div(10, 2)
      puts safe_div(10, 2)
      puts safe_const_div(10)
      puts safe_const_ref_div(8192)
      puts safe_ternary_div(100_u64, 0_u64)
      puts safe_negated_lte_div(100, 0)
      puts safe_string_format("world")
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG001" }
    bugs.any? { |f| f.method == "unsafe_div" }.should be_true
    bugs.any? { |f| f.method == "safe_div" }.should be_false
    bugs.any? { |f| f.method == "safe_const_div" }.should be_false
    bugs.any? { |f| f.method == "safe_const_ref_div" }.should be_false
    bugs.any? { |f| f.method == "safe_ternary_div" }.should be_false
    bugs.any? { |f| f.method == "safe_negated_lte_div" }.should be_false
    bugs.any? { |f| f.method == "safe_string_format" }.should be_false
  end

  it "BUG002: flags unguarded .not_nil! and TOCTOU yield-between-check-and-not_nil!" do
    source = <<-CR
      class Holder
        @val : String? = nil

        def unsafe_read : String
          @val.not_nil!
        end

        def safe_local(x : String?) : String
          return "" if x.nil?
          x.not_nil!
        end

        def toctou_read : String
          return "" if @val.nil?
          Fiber.yield
          @val.not_nil!
        end
      end

      h = Holder.new
      puts h.unsafe_read
      puts h.safe_local("ok")
      puts h.toctou_read
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG002" }
    bugs.any? { |f| f.method == "unsafe_read" || f.method == "toctou_read" }.should be_true
    bugs.any? { |f| f.method == "safe_local" }.should be_false
  end

  it "BUG003: flags unguarded narrowing cast and stays quiet when range-checked" do
    source = <<-CR
      def unsafe_cast(x : Int64) : UInt16
        x.to_u16
      end

      def safe_cast(x : Int64) : UInt16
        return 0_u16 if x < 0
        if x <= 65535
          x.to_u16
        else
          0_u16
        end
      end

      puts unsafe_cast(100_i64)
      puts safe_cast(100_i64)
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG003" }
    bugs.any? { |f| f.method == "unsafe_cast" }.should be_true
    bugs.any? { |f| f.method == "safe_cast" }.should be_false
  end

  it "BUG004: flags blocking/yielding call under Sync::Mutex#synchronize" do
    source = <<-CR
      require "sync/mutex"

      class Service
        def initialize
          @mu = Sync::Mutex.new
          @mu2 = Sync::Mutex.new
          @ch = Channel(Int32).new(1)
        end

        def bad_wait
          @mu.synchronize do
            sleep 1.millisecond
          end
        end

        def bad_fiber_yield
          @mu2.synchronize do
            Fiber.yield
          end
        end

        def with_lock(&)
          @mu.synchronize do
            yield
          end
        end

        def good_work : Int32
          @mu.synchronize do
            1 + 2
          end
        end
      end

      s = Service.new
      s.bad_wait
      s.bad_fiber_yield
      puts s.with_lock { 42 }
      puts s.good_work
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG004" }
    bugs.any? { |f| f.method == "bad_wait" }.should be_true
    bugs.any? { |f| f.method == "bad_fiber_yield" }.should be_true
    bugs.any? { |f| f.method == "with_lock" }.should be_false
    bugs.any? { |f| f.method == "good_work" }.should be_false
  end

  it "BUG005: flags explicit mutex.lock without ensure unlock" do
    source = <<-CR
      require "sync/mutex"

      class Locker
        def initialize
          @mu = Sync::Mutex.new
        end

        def bad_lock
          @mu.lock
          puts "work"
          @mu.unlock
        end

        def good_lock
          @mu.lock
          begin
            puts "work"
          ensure
            @mu.unlock
          end
        end
      end

      l = Locker.new
      l.bad_lock
      l.good_lock
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG005" }
    bugs.any? { |f| f.method == "bad_lock" }.should be_true
    bugs.any? { |f| f.method == "good_lock" }.should be_false
  end

  it "P13: silences const array .size divisors, BoolOr/getter/exit nil guards, and non-nilable .not_nil!" do
    source = <<-CR
      FRAMES = ["a", "b", "c"]

      def safe_const_size_mod(idx : Int32) : Int32
        idx % FRAMES.size
      end

      class EndpointBox
        property host : String?
        property query : String?
        property label : String

        def initialize
          @host = nil
          @query = nil
          @label = "ok"
        end
      end

      def safe_short_circuit(url : EndpointBox) : String
        return "" if url.host.nil? || url.host.not_nil!.empty?
        "ok"
      end

      def safe_getter_if(referer : EndpointBox) : String
        if referer.query
          referer.query.not_nil!
        else
          ""
        end
      end

      def safe_exit_guard(x : String?) : String
        if x.nil?
          exit 1
        end
        x.not_nil!
      end

      def safe_non_nilable(b : EndpointBox) : String
        b.label.not_nil!
      end

      puts safe_const_size_mod(5)
      b = EndpointBox.new
      puts safe_short_circuit(b)
      puts safe_getter_if(b)
      puts safe_exit_guard("ok")
      puts safe_non_nilable(b)
      CR

    findings = hunt_source(source)
    findings.select { |f| f.rule_id == "BUG001" && f.method == "safe_const_size_mod" }.should be_empty
    findings.select { |f| f.rule_id == "BUG002" && f.method == "safe_short_circuit" }.should be_empty
    findings.select { |f| f.rule_id == "BUG002" && f.method == "safe_getter_if" }.should be_empty
    findings.select { |f| f.rule_id == "BUG002" && f.method == "safe_exit_guard" }.should be_empty
    findings.select { |f| f.rule_id == "BUG002" && f.method == "safe_non_nilable" }.should be_empty
  end

  it "P14: skips third-party lib/ files by default unless include_deps is true" do
    sp = CIR::Span.new("lib/dep/src/dep.cr", 10, 1)
    fn_dep = CIR::Function.new(
      id: "Dep#boom",
      owner: "Dep",
      name: "boom",
      params: [CIR::Param.new("x", "Int32")],
      return_type: "Int32",
      effects: [CIR::Effect::MayRaise],
      body: [
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "prim",
            type_name: "Int32",
            op: CIR::PrimOp::FloorDiv,
            name: "//",
            args: [
              CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(10_i64), span: sp),
              CIR::Expr.new(kind: "var", type_name: "Int32", name: "x", span: sp),
            ],
            span: sp,
          ),
          span: sp,
        ),
      ],
      span: sp,
    )
    mod = CIR::Module.new(entrypoint: "app.cr", drift_hash: "0" * 64, types: [] of CIR::TypeDef, functions: [fn_dep])
    CrystalVerifier::Analysis::BugHunter.new(mod, library_mode: true).hunt.should be_empty
    CrystalVerifier::Analysis::BugHunter.new(mod, library_mode: true, include_deps: true).hunt.size.should eq(1)
  end

  it "P15: resolves self.prop non-nilability and clarifies signed-to-unsigned casts" do
    source = <<-CR
      struct ProfileLike
        property avatar : String

        def initialize(@avatar : String)
        end

        def render : String
          self.avatar.not_nil!
        end
      end

      def signed_to_unsigned(x : Int64) : UInt64
        x.to_u64
      end

      puts ProfileLike.new("x").render
      puts signed_to_unsigned(5_i64)
      CR

    findings = hunt_source(source)
    findings.select { |f| f.rule_id == "BUG002" && f.method == "render" }.should be_empty
    cast_finding = findings.find { |f| f.rule_id == "BUG003" && f.method == "signed_to_unsigned" }.not_nil!
    cast_finding.message.should contain("Signed-to-unsigned cast")
    cast_finding.suggested_fix.should contain(">= 0")
  end

  it "BUG003: honors IO.copy non-negativity for equal/wider unsigned casts while flagging narrowing" do
    source = <<-CR
      def copy_to_u64(src : IO, dst : IO) : UInt64
        IO.copy(src, dst).to_u64
      end

      def copy_local_to_u64(src : IO, dst : IO) : UInt64
        bytes = IO.copy(src, dst)
        bytes.to_u64
      end

      def copy_to_u32_narrow(src : IO, dst : IO) : UInt32
        IO.copy(src, dst).to_u32
      end

      a = IO::Memory.new("hello")
      b = IO::Memory.new
      puts copy_to_u64(a, b)
      a.rewind
      puts copy_local_to_u64(a, b)
      a.rewind
      puts copy_to_u32_narrow(a, b)
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG003" }
    bugs.any? { |f| f.method == "copy_to_u64" }.should be_false
    bugs.any? { |f| f.method == "copy_local_to_u64" }.should be_false
    bugs.any? { |f| f.method == "copy_to_u32_narrow" }.should be_true
  end

  it "BUG003: flags unguarded Float32/Float64 to integer casts and stays quiet when finite and range-checked" do
    source = <<-CR
      def bad_f64_to_i(x : Float64) : Int32
        x.to_i
      end

      def bad_f32_to_u64(x : Float32) : UInt64
        x.to_u64
      end

      def bad_span_cast(span : Time::Span) : UInt64
        if span && !span.negative?
          span.total_milliseconds.to_u64
        else
          0_u64
        end
      end

      def bad_finite_only(x : Float64) : Int32
        return 0 unless x.finite?
        x.to_i32
      end

      def bad_no_nan_guard(x : Float64) : UInt64
        return 0_u64 if x < 0 || x > 100
        x.to_u64
      end

      def safe_float_lit : Int32
        1.5.to_i
      end

      def safe_range_and_if(x : Float64) : UInt64
        if x >= 0 && x <= 100
          x.to_u64
        else
          0_u64
        end
      end

      def safe_finite_and_bounds(x : Float64) : Int32
        return 0 if !x.finite? || x < 0 || x > 1000
        x.to_i32
      end

      puts bad_f64_to_i(3.5)
      puts bad_f32_to_u64(3.5_f32)
      puts bad_span_cast(1.second)
      puts bad_finite_only(3.5)
      puts bad_no_nan_guard(3.5)
      puts safe_float_lit
      puts safe_range_and_if(3.5)
      puts safe_finite_and_bounds(3.5)
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG003" }
    bugs.any? { |f| f.method == "bad_f64_to_i" }.should be_true
    bugs.any? { |f| f.method == "bad_f32_to_u64" }.should be_true
    bugs.any? { |f| f.method == "bad_span_cast" }.should be_true
    bugs.any? { |f| f.method == "bad_finite_only" }.should be_true
    bugs.any? { |f| f.method == "bad_no_nan_guard" }.should be_true
    bugs.any? { |f| f.method == "safe_float_lit" }.should be_false
    bugs.any? { |f| f.method == "safe_range_and_if" }.should be_false
    bugs.any? { |f| f.method == "safe_finite_and_bounds" }.should be_false
  end

  it "BUG006: flags File.exists?/File.file? followed by File.delete/File.unlink TOCTOU and allows File.delete?" do
    source = <<-CR
      class TempEntry
        def initialize(@path : String)
        end

        def bad_exists_delete
          ::File.delete(@path) if ::File.exists?(@path)
        end
      end

      def bad_file_delete(p : String)
        File.delete(p) if File.file?(p)
      end

      def bad_guard_delete(p : String)
        return unless File.exists?(p)
        File.delete(p)
      end

      def bad_short_circuit(p : String)
        File.exists?(p) && File.delete(p)
      end

      def safe_atomic_delete(p : String)
        File.delete?(p)
      end

      def safe_different_paths(a : String, b : String)
        File.delete(b) if File.exists?(a)
      end

      def safe_unchecked_delete(p : String)
        File.delete(p)
      end

      def safe_reassigned_path(p : String, q : String)
        return unless File.exists?(p)
        p = q
        File.delete(p)
      end

      e = TempEntry.new("/tmp/x")
      e.bad_exists_delete
      bad_file_delete("/tmp/x")
      bad_guard_delete("/tmp/x")
      bad_short_circuit("/tmp/x")
      safe_atomic_delete("/tmp/x")
      safe_different_paths("/tmp/a", "/tmp/b")
      safe_unchecked_delete("/tmp/x")
      safe_reassigned_path("/tmp/a", "/tmp/b")
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG006" }
    bugs.any? { |f| f.method == "bad_exists_delete" }.should be_true
    bugs.any? { |f| f.method == "bad_file_delete" }.should be_true
    bugs.any? { |f| f.method == "bad_guard_delete" }.should be_true
    bugs.any? { |f| f.method == "bad_short_circuit" }.should be_true
    bugs.any? { |f| f.method == "safe_atomic_delete" }.should be_false
    bugs.any? { |f| f.method == "safe_different_paths" }.should be_false
    bugs.any? { |f| f.method == "safe_unchecked_delete" }.should be_false
    bugs.any? { |f| f.method == "safe_reassigned_path" }.should be_false
  end
end
