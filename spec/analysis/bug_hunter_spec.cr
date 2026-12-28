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

  it "BUG014: flags File.exists?/File.file? followed by File.delete/File.unlink TOCTOU and allows File.delete?" do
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
    bugs = findings.select { |f| f.rule_id == "BUG014" }
    bugs.any? { |f| f.method == "bad_exists_delete" }.should be_true
    bugs.any? { |f| f.method == "bad_file_delete" }.should be_true
    bugs.any? { |f| f.method == "bad_guard_delete" }.should be_true
    bugs.any? { |f| f.method == "bad_short_circuit" }.should be_true
    bugs.any? { |f| f.method == "safe_atomic_delete" }.should be_false
    bugs.any? { |f| f.method == "safe_different_paths" }.should be_false
    bugs.any? { |f| f.method == "safe_unchecked_delete" }.should be_false
    bugs.any? { |f| f.method == "safe_reassigned_path" }.should be_false
  end

  it "BUG006: flags unanchored ^/$ regexes and unanchored host regexes in guards while skipping /m and \\A...\\z" do
    source = <<-CR
      def bad_line_anchors(token : String) : Bool
        token.matches?(/^[a-z0-9-]+$/)
      end

      def good_string_anchors(token : String) : Bool
        token.matches?(/\\A[a-z0-9-]+\\z/)
      end

      def good_multiline(body : String) : Bool
        body.matches?(/^header:/m)
      end

      def good_char_class_caret(s : String) : Bool
        s.matches?(/\\A[^\\/]+\\z/)
      end

      def bad_start_before_to_i(raw : String) : Int32
        if raw.match(/^\\d{4}/)
          return raw.to_i
        end
        0
      end

      def bad_host_regex(host : String) : Bool
        if host.matches?(/example\\.org/)
          return true
        end
        false
      end

      def good_host_regex(host : String) : Bool
        if host.matches?(/\\Aexample\\.org\\z/)
          return true
        end
        false
      end

      def bad_guard_if(code : String) : Bool
        return false unless code =~ /^\\w+$/
        true
      end

      def good_non_guard_replace(s : String) : String
        s.gsub(/^prefix/, "")
      end

      puts bad_line_anchors("abc")
      puts good_string_anchors("abc")
      puts good_multiline("header: ok")
      puts good_char_class_caret("abc")
      puts bad_start_before_to_i("2026-01")
      puts bad_host_regex("example.org")
      puts good_host_regex("example.org")
      puts bad_guard_if("abc")
      puts good_non_guard_replace("prefix_x")
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG006" }
    bugs.any? { |f| f.method == "bad_start_before_to_i" }.should be_true
    bugs.any? { |f| f.method == "bad_host_regex" }.should be_true
    bugs.any? { |f| f.method == "bad_guard_if" }.should be_true
    bugs.any? { |f| f.method == "good_string_anchors" }.should be_false
    bugs.any? { |f| f.method == "good_multiline" }.should be_false
    bugs.any? { |f| f.method == "good_char_class_caret" }.should be_false
    bugs.any? { |f| f.method == "good_host_regex" }.should be_false
    bugs.any? { |f| f.method == "good_non_guard_replace" }.should be_false
  end

  it "BUG007: flags host ends_with? without leading dot while skipping leading dot or equality-guarded checks" do
    source = <<-CR
      require "uri"

      def bad_suffix(uri : URI) : Bool
        h = uri.host
        return false unless h
        h.ends_with?("example.org")
      end

      def bad_try_suffix(uri : URI) : Bool
        uri.host.try(&.ends_with?("example.net")) || false
      end

      def good_dot_suffix(uri : URI) : Bool
        h = uri.host
        return false unless h
        h == "example.org" || h.ends_with?(".example.org")
      end

      def good_eq_guarded(host : String) : Bool
        host == "example.org" || host.ends_with?("example.org")
      end

      def good_non_host_suffix(filename : String) : Bool
        filename.ends_with?("archive.tar")
      end

      u = URI.parse("https://example.org")
      puts bad_suffix(u)
      puts bad_try_suffix(u)
      puts good_dot_suffix(u)
      puts good_eq_guarded("example.org")
      puts good_non_host_suffix("a.tar")
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG007" }
    bugs.any? { |f| f.method == "bad_suffix" }.should be_true
    bugs.any? { |f| f.method == "bad_try_suffix" }.should be_true
    bugs.any? { |f| f.method == "good_dot_suffix" }.should be_false
    bugs.any? { |f| f.method == "good_eq_guarded" }.should be_false
    bugs.any? { |f| f.method == "good_non_host_suffix" }.should be_false
  end

  it "BUG008: flags hash/== field mismatch and non-numeric == 0 while ignoring consistent types and enums" do
    source = <<-CR
      require "xml"

      struct BadKey
        property a : String
        property b : String

        def initialize(@a : String, @b : String)
        end

        def_hash @a, @b

        def ==(other : self) : Bool
          @a == other.@a
        end
      end

      struct GoodKey
        property a : String
        property b : String

        def initialize(@a : String, @b : String)
        end

        def_hash @a, @b

        def ==(other : self) : Bool
          @a == other.@a && @b == other.@b
        end
      end

      enum Mode
        Fast = 0
        Slow = 1
      end

      struct CustomNum
        def initialize(@v : Int32)
        end

        def ==(n : Int32) : Bool
          @v == n
        end
      end

      def bad_nodeset_zero(ns : XML::NodeSet) : Bool
        ns == 0
      end

      def good_nodeset_empty(ns : XML::NodeSet) : Bool
        ns.size == 0
      end

      def good_enum_zero(m : Mode) : Bool
        m == 0
      end

      def good_custom_eq(c : CustomNum) : Bool
        c == 0
      end

      bk = BadKey.new("a", "b")
      gk = GoodKey.new("a", "b")
      doc = XML.parse("<r/>")
      puts bk == bk
      puts gk == gk
      puts bad_nodeset_zero(doc.xpath_nodes("/r"))
      puts good_nodeset_empty(doc.xpath_nodes("/r"))
      puts good_enum_zero(Mode::Fast)
      puts good_custom_eq(CustomNum.new(0))
      CR

    findings = hunt_source(source)
    hash_bugs = findings.select { |f| f.rule_id == "BUG008" && f.category == "HASH_EQ_MISMATCH" }
    eq_bugs = findings.select { |f| f.rule_id == "BUG008" && f.category == "NON_NUMERIC_ZERO_EQ" }
    hash_bugs.any? { |f| f.state_root == "BadKey#hash/==" }.should be_true
    hash_bugs.any? { |f| f.state_root == "GoodKey#hash/==" }.should be_false
    eq_bugs.any? { |f| f.method == "bad_nodeset_zero" }.should be_true
    eq_bugs.any? { |f| f.method == "good_nodeset_empty" }.should be_false
    eq_bugs.any? { |f| f.method == "good_enum_zero" }.should be_false
    eq_bugs.any? { |f| f.method == "good_custom_eq" }.should be_false
  end

  it "BUG009: flags empty bare/Exception rescues while ignoring narrow typed rescues and non-empty handlers" do
    source = <<-CR
      def bad_bare_rescue
        begin
          puts "work"
        rescue
        end
      end

      def bad_exception_rescue
        begin
          puts "work"
        rescue ex : Exception
        end
      end

      def good_narrow_rescue
        begin
          puts "work"
        rescue KeyError
        end
      end

      def good_handled_rescue
        begin
          puts "work"
        rescue ex
          puts ex.message
        end
      end

      bad_bare_rescue
      bad_exception_rescue
      good_narrow_rescue
      good_handled_rescue
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG009" }
    bugs.any? { |f| f.method == "bad_bare_rescue" }.should be_true
    bugs.any? { |f| f.method == "bad_exception_rescue" }.should be_true
    bugs.any? { |f| f.method == "good_narrow_rescue" }.should be_false
    bugs.any? { |f| f.method == "good_handled_rescue" }.should be_false
  end

  it "FP5: suppresses provably in-range BUG003 casts (rand, literal size, bitmask, shift, dominating bytesize > 255)" do
    source = <<-CR
      require "random/secure"

      def safe_rand_range : UInt64
        x = Random::Secure.rand(0_i64..Int64::MAX)
        x.to_u64
      end

      def safe_rand_int : UInt8
        x = rand(256)
        x.to_u8
      end

      def safe_bitmask(v : UInt16) : UInt8
        (v & 0xFF_u16).to_u8
      end

      def safe_bitshift(v : UInt16) : UInt8
        (v >> 8).to_u8
      end

      def safe_bytesize_guard(user : String, pass : String) : Tuple(UInt8, UInt8)
        raise "too long" if user.bytesize > 255 || pass.bytesize > 255
        {user.bytesize.to_u8, pass.bytesize.to_u8}
      end

      def safe_literal_size(flag : Bool) : UInt8
        methods = flag ? Bytes[0x00_u8, 0x02_u8] : Bytes[0x00_u8]
        methods.size.to_u8
      end

      def still_unsafe_partial_guard(version : Int32) : UInt8
        raise "invalid" if version > 4 || version == 0
        version.to_u8
      end

      puts safe_rand_range
      puts safe_rand_int
      puts safe_bitmask(0x1234_u16)
      puts safe_bitshift(0x1234_u16)
      puts safe_bytesize_guard("a", "b")
      puts safe_literal_size(true)
      puts still_unsafe_partial_guard(3)
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG003" }
    bugs.any? { |f| f.method == "safe_rand_range" }.should be_false
    bugs.any? { |f| f.method == "safe_rand_int" }.should be_false
    bugs.any? { |f| f.method == "safe_bitmask" }.should be_false
    bugs.any? { |f| f.method == "safe_bitshift" }.should be_false
    bugs.any? { |f| f.method == "safe_bytesize_guard" }.should be_false
    bugs.any? { |f| f.method == "safe_literal_size" }.should be_false
    bugs.any? { |f| f.method == "still_unsafe_partial_guard" }.should be_true
  end

  it "BUG004: flags direct File.write and transitive blocking/IO calls under lock while ignoring spawn, Log, and IO::Memory" do
    source = <<-CR
      require "sync/mutex"
      require "socket"

      class Downstream
        def initialize(@sock : TCPSocket)
        end

        def flush_frame(bytes : Bytes)
          @sock.write(bytes)
          @sock.flush
        end
      end

      class Worker
        def initialize(@ds : Downstream)
          @mu = Sync::Mutex.new
          @mem = IO::Memory.new
        end

        def send_via_helper(bytes : Bytes)
          @ds.flush_frame(bytes)
        end

        def bad_transitive_io(bytes : Bytes)
          @mu.synchronize do
            send_via_helper(bytes)
          end
        end

        def bad_direct_file_write
          @mu.synchronize do
            File.write("/tmp/test_flag", "1")
          end
        end

        def bad_cycle(n : Int32)
          return if n <= 0
          bad_cycle_b(n - 1)
        end

        def bad_cycle_b(n : Int32)
          @mu.synchronize do
            bad_cycle(n)
          end
        end

        def good_spawn_sleep
          @mu.synchronize do
            spawn { sleep 1.millisecond }
          end
        end

        def good_memory_io(bytes : Bytes)
          @mu.synchronize do
            @mem.write(bytes)
          end
        end
      end

      w = Worker.new(Downstream.new(TCPSocket.new("127.0.0.1", 1)))
      w.bad_transitive_io("x".to_slice)
      w.bad_direct_file_write
      w.bad_cycle(1)
      w.good_spawn_sleep
      w.good_memory_io("x".to_slice)
      CR

    findings = hunt_source(source, library_mode: true)
    # Cluster is enabled by default on @mu, so also run unclustered to verify per-method precision.
    dir = File.tempname("cv_bh_uncl_")
    FileUtils.mkdir_p(dir)
    path = File.join(dir, "app.cr")
    File.write(path, source)
    unclustered = begin
      analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
      CrystalVerifier::Analysis::BugHunter.new(mod, repo: "bh_spec", commit: "0", root_dir: dir, library_mode: true, cluster: false).hunt
    ensure
      FileUtils.rm_rf(dir)
    end

    bugs = unclustered.select { |f| f.rule_id == "BUG004" }
    bugs.any? { |f| f.method == "bad_transitive_io" && f.message.includes?("transitively invokes") }.should be_true
    bugs.any? { |f| f.method == "bad_direct_file_write" && f.message.includes?("File.write") }.should be_true
    bugs.any? { |f| f.method == "bad_cycle_b" }.should be_false
    bugs.any? { |f| f.method == "good_spawn_sleep" }.should be_false
    bugs.any? { |f| f.method == "good_memory_io" }.should be_false
    findings.select { |f| f.rule_id == "BUG004" }.should_not be_empty
  end

  it "BUG003: guards .size/.bytesize, & 0xFF, >> shift, .clamp, and NoReturn range guards while catching narrowing, **, and JSON::Any#as_i?" do
    source = <<-CR
      require "json"

      def fail_fast(msg : String) : NoReturn
        raise msg
      end

      def safe_bytesize_u32(s : String) : UInt32
        s.bytesize.to_u32
      end

      def safe_size_u64(arr : Array(Int32)) : UInt64
        arr.size.to_u64
      end

      def unsafe_bytesize_u8(s : String) : UInt8
        s.bytesize.to_u8
      end

      def safe_bitmask_u8(x : Int32) : UInt8
        (x & 0xFF).to_u8
      end

      def safe_shift_u8(x : UInt16) : UInt8
        (x >> 8).to_u8
      end

      def safe_clamp_u32(x : Int64) : UInt32
        x.clamp(0_i64, UInt32::MAX).to_u32
      end

      def safe_noreturn_guard(x : Int32) : UInt16
        unless 0 <= x <= UInt16::MAX
          fail_fast("out of range")
        end
        x.to_u16
      end

      def unsafe_int_pow(base : Int32, exp : Int32) : Int32
        base ** exp
      end

      def safe_float_pow(base : Int32, exp : Int32) : Float64
        base.to_f64 ** exp
      end

      def safe_pow_one(base : Int32) : Int32
        base ** 1
      end

      def unsafe_json_as_i(any : JSON::Any) : Int32?
        any.as_i?
      end

      def unsafe_json_as_i_bang(any : JSON::Any) : Int32
        any.as_i
      end

      def safe_json_as_i64(any : JSON::Any) : Int64?
        any.as_i64?
      end

      puts safe_bytesize_u32("hi")
      puts safe_size_u64([1, 2])
      puts unsafe_bytesize_u8("hi")
      puts safe_bitmask_u8(513)
      puts safe_shift_u8(0x1234_u16)
      puts safe_clamp_u32(99_i64)
      puts safe_noreturn_guard(42)
      puts unsafe_int_pow(5, 3)
      puts safe_float_pow(5, 3)
      puts safe_pow_one(5)
      any = JSON.parse("42")
      puts unsafe_json_as_i(any)
      puts unsafe_json_as_i_bang(any)
      puts safe_json_as_i64(any)
      CR

    findings = hunt_source(source)
    bugs = findings.select { |f| f.rule_id == "BUG003" }
    bugs.any? { |f| f.method == "safe_bytesize_u32" }.should be_false
    bugs.any? { |f| f.method == "safe_size_u64" }.should be_false
    bugs.any? { |f| f.method == "unsafe_bytesize_u8" }.should be_true
    bugs.any? { |f| f.method == "safe_bitmask_u8" }.should be_false
    bugs.any? { |f| f.method == "safe_shift_u8" }.should be_false
    bugs.any? { |f| f.method == "safe_clamp_u32" }.should be_false
    bugs.any? { |f| f.method == "safe_noreturn_guard" }.should be_false
    bugs.any? { |f| f.method == "unsafe_int_pow" && f.category == "UNCHECKED_INT_POW_OVERFLOW" }.should be_true
    bugs.any? { |f| f.method == "safe_float_pow" }.should be_false
    bugs.any? { |f| f.method == "safe_pow_one" }.should be_false
    bugs.any? { |f| f.method == "unsafe_json_as_i" }.should be_true
    bugs.any? { |f| f.method == "unsafe_json_as_i_bang" }.should be_true
    bugs.any? { |f| f.method == "safe_json_as_i64" }.should be_false
  end

  it "dispatches BUG010-BUG013 and respects enabled_rules filtering" do
    source = <<-CR
      require "sync/mutex"

      def leaked_file(path : String) : Int64
        f = File.open(path, "r")
        f.size
      end

      class GuardedBox
        def initialize
          @mu = Sync::Mutex.new
          @ready = false
          @items = [1, 2, 3]
        end

        def mark_ready
          @mu.synchronize { @ready = true }
        end

        def check_outside_lock
          if @ready
            @mu.synchronize { @items << 4 }
          end
        end

        def pop_item : Int32
          @items.pop
        end

        def escape_items : Array(Int32)
          @mu.synchronize { @items }
        end

        def clear_items : Nil
          @mu.synchronize { @items.clear }
        end
      end

      def lookup_unchecked(tbl : Hash(String, Int32), key : String) : Int32
        tbl[key]
      end

      puts leaked_file("/tmp/demo.txt")
      b = GuardedBox.new
      b.mark_ready
      b.check_outside_lock
      puts b.pop_item
      puts b.escape_items.size
      b.clear_items
      puts lookup_unchecked({"a" => 1}, "b")
      CR

    dir = File.tempname("cv_bh_cat_a_")
    FileUtils.mkdir_p(dir)
    path = File.join(dir, "app.cr")
    File.write(path, source)
    begin
      analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump

      all_findings = CrystalVerifier::Analysis::BugHunter.new(
        mod,
        repo: "bh_spec",
        commit: "0",
        root_dir: dir,
        library_mode: true,
      ).hunt

      all_rules = all_findings.map(&.rule_id).to_set
      all_rules.includes?("BUG010").should be_true
      all_rules.includes?("BUG011").should be_true
      all_rules.includes?("BUG012").should be_true
      all_rules.includes?("BUG013").should be_true

      only_12 = CrystalVerifier::Analysis::BugHunter.new(
        mod,
        repo: "bh_spec",
        commit: "0",
        root_dir: dir,
        library_mode: true,
        enabled_rules: Set{"BUG012"},
      ).hunt
      only_12.empty?.should be_false
      only_12.all? { |f| f.rule_id == "BUG012" }.should be_true

      only_10_13 = CrystalVerifier::Analysis::BugHunter.new(
        mod,
        repo: "bh_spec",
        commit: "0",
        root_dir: dir,
        library_mode: true,
        enabled_rules: Set{"BUG010", "BUG013"},
      ).hunt
      only_10_13.map(&.rule_id).to_set.should eq(Set{"BUG010", "BUG013"})
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "coexists across BUG006-BUG009 and BUG014 with unified BUG003 guards" do
    source = <<-CR
      require "uri"
      require "xml"
      require "random/secure"

      def fail_now(msg : String) : NoReturn
        raise msg
      end

      struct MismatchedKey
        def initialize(@a : String, @b : String)
        end

        def_hash @a, @b

        def ==(other : self) : Bool
          @a == other.@a
        end
      end

      def combined_checks(token : String, uri : URI, ns : XML::NodeSet, path : String, src : IO, dst : IO, x : Int32, f : Float64, v : Int32)
        if token.matches?(/^[a-z]+$/)
          puts "regex"
        end
        if h = uri.host
          puts h.ends_with?("example.org")
        end
        puts ns == 0
        begin
          puts "op"
        rescue
        end
        File.delete(path) if File.exists?(path)
        _ = IO.copy(src, dst).to_u64
        _ = x.clamp(0, UInt16::MAX).to_u16
        unless 0 <= x <= UInt16::MAX
          fail_now("range")
        end
        _ = x.to_u16
        _ = Random::Secure.rand(0_i64..Int64::MAX).to_u64
        _ = f.to_i32
        raise "bad" if v > 4 || v == 0
        _ = v.to_u8
      end

      mk = MismatchedKey.new("a", "b")
      puts mk == mk
      doc = XML.parse("<r/>")
      combined_checks("abc", URI.parse("https://example.org"), doc.xpath_nodes("/r"), "/tmp/p", IO::Memory.new, IO::Memory.new, 1, 1.5, 2)
      CR

    dir = File.tempname("cv_bh_coexist_")
    FileUtils.mkdir_p(dir)
    path = File.join(dir, "app.cr")
    File.write(path, source)
    begin
      analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
      mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
      findings = CrystalVerifier::Analysis::BugHunter.new(mod, repo: "bh_spec", commit: "0", root_dir: dir, library_mode: true).hunt
      rules = findings.map(&.rule_id).to_set
      rules.should contain("BUG006")
      rules.should contain("BUG007")
      rules.should contain("BUG008")
      rules.should contain("BUG009")
      rules.should contain("BUG014")
      bug3 = findings.select { |f| f.rule_id == "BUG003" }
      bug3.any? { |f| f.message.includes?("float-to-integer") }.should be_true
      bug3.any? { |f| f.message.includes?("`v`") || f.state_root.ends_with?(":v") }.should be_true
      bug3.any? { |f| f.state_root.ends_with?(":x") }.should be_false

      only_06 = CrystalVerifier::Analysis::BugHunter.new(mod, repo: "bh_spec", commit: "0", root_dir: dir, library_mode: true, enabled_rules: Set{"BUG006"}).hunt
      only_06.map(&.rule_id).to_set.should eq(Set{"BUG006"})

      only_14 = CrystalVerifier::Analysis::BugHunter.new(mod, repo: "bh_spec", commit: "0", root_dir: dir, library_mode: true, enabled_rules: Set{"BUG014"}).hunt
      only_14.map(&.rule_id).to_set.should eq(Set{"BUG014"})
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
