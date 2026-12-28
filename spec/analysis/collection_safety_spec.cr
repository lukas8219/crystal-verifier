require "../spec_helper"
require "file_utils"
require "../../src/frontend"
require "../../src/analysis/collection_safety_analyzer"

private def analyze_collections(
  source : String,
  library_mode : Bool = true,
  cluster : Bool = false,
) : Array(CrystalVerifier::Analysis::BugFinding)
  dir = File.tempname("cv_cs_")
  FileUtils.mkdir_p(dir)
  path = File.join(dir, "app.cr")
  File.write(path, source)
  begin
    analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
    CrystalVerifier::Analysis::CollectionSafetyAnalyzer.new(
      mod,
      repo: "cs_spec",
      commit: "0",
      root_dir: dir,
      library_mode: library_mode,
      cluster: cluster,
    ).analyze
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe CrystalVerifier::Analysis::CollectionSafetyAnalyzer do
  it "flags unchecked Hash#[] while allowing []?, fetch, and indexed sequences" do
    source = <<-CR
      def unsafe_hash(h : Hash(String, Int32), k : String) : Int32
        h[k]
      end

      def safe_nilable(h : Hash(String, Int32), k : String) : Int32?
        h[k]?
      end

      def safe_fetch(h : Hash(String, Int32), k : String) : Int32
        h.fetch(k, 0)
      end

      def safe_array_index(a : Array(Int32), i : Int32) : Int32
        a[i]
      end

      def safe_slice_index(s : Slice(UInt8), i : Int32) : UInt8
        s[i]
      end

      h = {"a" => 1}
      a = [1, 2, 3]
      s = Slice(UInt8).new(4)
      puts unsafe_hash(h, "b")
      puts safe_nilable(h, "b")
      puts safe_fetch(h, "b")
      puts safe_array_index(a, 0)
      puts safe_slice_index(s, 0)
      CR

    findings = analyze_collections(source)
    findings.all? { |f| f.rule_id == "BUG012" }.should be_true
    findings.any? { |f| f.method == "unsafe_hash" && f.category == "UNCHECKED_KEY_LOOKUP" && f.severity == "high" }.should be_true
    findings.any? { |f| f.method == "safe_nilable" }.should be_false
    findings.any? { |f| f.method == "safe_fetch" }.should be_false
    findings.any? { |f| f.method == "safe_array_index" }.should be_false
    findings.any? { |f| f.method == "safe_slice_index" }.should be_false
  end

  it "suppresses Hash#[] under dominating key guards and invalidates after branch exit, delete, or clear" do
    source = <<-CR
      def guarded_has_key(h : Hash(String, Int32), k : String) : Int32
        if h.has_key?(k)
          h[k]
        else
          0
        end
      end

      def leaks_after_if(h : Hash(String, Int32), k : String) : Int32
        if h.has_key?(k)
          puts h[k]
        end
        h[k]
      end

      def guarded_includes(h : Hash(String, Int32), k : String) : Int32
        h.includes?(k) ? h[k] : 0
      end

      def guarded_nilable_cond(h : Hash(String, Int32), k : String) : Int32
        h[k]? ? h[k] : 0
      end

      def guarded_assign_cond(h : Hash(String, Int32), k : String) : Int32
        if v = h[k]?
          h[k]
        else
          0
        end
      end

      def guarded_early_return(h : Hash(String, Int32), k : String) : Int32
        return 0 unless h.has_key?(k)
        h[k]
      end

      def guarded_bool_and(h : Hash(String, Int32), k : String) : Bool
        h.has_key?(k) && h[k] > 0
      end

      def guarded_bool_or(h : Hash(String, Int32), k : String) : Bool
        !h.has_key?(k) || h[k] > 0
      end

      def guarded_after_write(h : Hash(String, Int32), k : String) : Int32
        h[k] = 42
        h[k]
      end

      def unsafe_after_delete(h : Hash(String, Int32), k : String) : Int32
        h[k] = 42
        h.delete(k)
        h[k]
      end

      def unsafe_after_clear(h : Hash(String, Int32), k : String) : Int32
        h[k] = 42
        h.clear
        h[k]
      end

      def unsafe_self_assign_rhs(h : Hash(String, Int32), k : String) : Int32
        h[k] = h[k] + 1
      end

      h = {"a" => 1}
      puts guarded_has_key(h, "a")
      puts leaks_after_if(h, "a")
      puts guarded_includes(h, "a")
      puts guarded_nilable_cond(h, "a")
      puts guarded_assign_cond(h, "a")
      puts guarded_early_return(h, "a")
      puts guarded_bool_and(h, "a")
      puts guarded_bool_or(h, "a")
      puts guarded_after_write(h, "a")
      puts unsafe_after_delete(h, "a")
      puts unsafe_after_clear(h, "a")
      puts unsafe_self_assign_rhs(h, "a")
      CR

    findings = analyze_collections(source)
    methods = findings.map(&.method)

    methods.includes?("guarded_has_key").should be_false
    methods.includes?("guarded_includes").should be_false
    methods.includes?("guarded_nilable_cond").should be_false
    methods.includes?("guarded_assign_cond").should be_false
    methods.includes?("guarded_early_return").should be_false
    methods.includes?("guarded_bool_and").should be_false
    methods.includes?("guarded_bool_or").should be_false
    methods.includes?("guarded_after_write").should be_false

    methods.includes?("leaks_after_if").should be_true
    methods.includes?("unsafe_after_delete").should be_true
    methods.includes?("unsafe_after_clear").should be_true
    methods.includes?("unsafe_self_assign_rhs").should be_true
  end

  it "suppresses loop key variables in each_key and keys.each while flagging other keys or deleted keys" do
    source = <<-CR
      def safe_each_key(h : Hash(String, Int32))
        h.each_key do |k|
          puts h[k]
        end
      end

      def safe_keys_each(h : Hash(String, Int32))
        h.keys.each do |k|
          puts h[k]
        end
      end

      def unsafe_each_key_other(h : Hash(String, Int32), other : String)
        h.each_key do |k|
          puts h[other]
        end
      end

      def unsafe_each_key_after_delete(h : Hash(String, Int32))
        h.each_key do |k|
          h.delete(k)
          puts h[k]
        end
      end

      h = {"a" => 1}
      safe_each_key(h)
      safe_keys_each(h)
      unsafe_each_key_other(h, "b")
      unsafe_each_key_after_delete(h)
      CR

    findings = analyze_collections(source)
    methods = findings.map(&.method)

    methods.includes?("safe_each_key").should be_false
    methods.includes?("safe_keys_each").should be_false
    methods.includes?("unsafe_each_key_other").should be_true
    methods.includes?("unsafe_each_key_after_delete").should be_true
  end

  it "handles HTTP::Headers, JSON::Any, and YAML::Any key lookups" do
    source = <<-CR
      require "http/headers"
      require "json"
      require "yaml"

      def unsafe_headers(hdr : HTTP::Headers) : String
        hdr["X-Request-Id"]
      end

      def safe_headers_nilable(hdr : HTTP::Headers) : String?
        hdr["X-Request-Id"]?
      end

      def safe_headers_guarded(hdr : HTTP::Headers) : String
        return "" unless hdr.has_key?("X-Request-Id")
        hdr["X-Request-Id"]
      end

      def unsafe_json(j : JSON::Any) : String
        j["name"].as_s
      end

      def safe_json_try_has_key(j : JSON::Any) : String
        return "" unless j.as_h?.try(&.has_key?("name"))
        j["name"].as_s
      end

      def safe_json_as_h(j : JSON::Any) : String
        return "" unless j.as_h?
        j["name"].as_s
      end

      def safe_json_nilable(j : JSON::Any) : JSON::Any?
        j["name"]?
      end

      def unsafe_yaml(y : YAML::Any) : String
        y["name"].as_s
      end

      def safe_yaml_as_h(y : YAML::Any) : String
        return "" unless y.as_h?
        y["name"].as_s
      end

      hdr = HTTP::Headers.new
      j = JSON.parse("{}")
      y = YAML.parse("{}")
      puts unsafe_headers(hdr)
      puts safe_headers_nilable(hdr)
      puts safe_headers_guarded(hdr)
      puts unsafe_json(j)
      puts safe_json_try_has_key(j)
      puts safe_json_as_h(j)
      puts safe_json_nilable(j)
      puts unsafe_yaml(y)
      puts safe_yaml_as_h(y)
      CR

    findings = analyze_collections(source)
    methods = findings.map(&.method)

    findings.any? { |f| f.method == "unsafe_headers" && f.severity == "high" }.should be_true
    findings.any? { |f| f.method == "unsafe_json" && f.severity == "medium" }.should be_true
    findings.any? { |f| f.method == "unsafe_yaml" && f.severity == "medium" }.should be_true

    methods.includes?("safe_headers_nilable").should be_false
    methods.includes?("safe_headers_guarded").should be_false
    methods.includes?("safe_json_try_has_key").should be_false
    methods.includes?("safe_json_as_h").should be_false
    methods.includes?("safe_json_nilable").should be_false
    methods.includes?("safe_yaml_as_h").should be_false
  end

  it "flags unchecked .first, .last, .shift, .pop on collections including try(&.first) and ignores custom types" do
    source = <<-CR
      require "deque"

      class CustomStream
        def first : Int32
          1
        end

        def pop : Int32
          2
        end
      end

      def unsafe_first(a : Array(Int32)) : Int32
        a.first
      end

      def unsafe_last(a : Array(Int32)) : Int32
        a.last
      end

      def unsafe_shift(a : Array(Int32)) : Int32
        a.shift
      end

      def unsafe_pop(a : Array(Int32)) : Int32
        a.pop
      end

      def unsafe_deque_shift(d : Deque(Int32)) : Int32
        d.shift
      end

      def unsafe_set_first(s : Set(Int32)) : Int32
        s.first
      end

      def unsafe_hash_first(h : Hash(String, Int32))
        h.first
      end

      def unsafe_try_first(a : Array(Int32)?) : Int32?
        a.try(&.first)
      end

      def safe_try_first(a : Array(Int32)?) : Int32?
        if a && !a.empty?
          a.try(&.first)
        else
          nil
        end
      end

      def safe_variants(a : Array(Int32))
        a.first?
        a.last?
        a.shift?
        a.pop?
      end

      def safe_custom(c : CustomStream) : Int32
        c.first + c.pop
      end

      a = [1, 2]
      d = Deque(Int32).new
      s = Set(Int32).new
      h = {"k" => 1}
      c = CustomStream.new
      puts unsafe_first(a)
      puts unsafe_last(a)
      puts unsafe_shift(a)
      puts unsafe_pop(a)
      puts unsafe_deque_shift(d)
      puts unsafe_set_first(s)
      puts unsafe_hash_first(h)
      puts unsafe_try_first(a)
      puts safe_try_first(a)
      safe_variants(a)
      puts safe_custom(c)
      CR

    findings = analyze_collections(source)
    methods = findings.map(&.method)

    %w[unsafe_first unsafe_last unsafe_shift unsafe_pop unsafe_deque_shift unsafe_set_first unsafe_hash_first unsafe_try_first].each do |m|
      findings.any? { |f| f.method == m && f.category == "UNCHECKED_EMPTY_COLLECTION" }.should be_true
    end

    methods.includes?("safe_try_first").should be_false
    methods.includes?("safe_variants").should be_false
    methods.includes?("safe_custom").should be_false
  end

  it "distinguishes literal positive size guards from dynamic size >= cap / @cap guards" do
    source = <<-CR
      class Buffer
        def initialize(@cap : Int32)
          @store = [] of Int32
        end

        def unsafe_ivar_cap_shift : Int32?
          @store.shift if @store.size >= @cap
        end

        def unsafe_var_cap_shift(cap : Int32) : Int32?
          @store.shift if @store.size >= cap
        end

        def unsafe_zero_gte_shift : Int32?
          @store.shift if @store.size >= 0
        end

        def safe_lit_gte_shift : Int32?
          @store.shift if @store.size >= 1
        end

        def safe_gt_zero_shift : Int32?
          @store.shift if @store.size > 0
        end

        def safe_neq_zero_shift : Int32?
          @store.shift if @store.size != 0
        end

        def safe_not_empty(a : Array(Int32)) : Int32
          return 0 if a.empty?
          a.first
        end

        def safe_any(a : Array(Int32)) : Int32
          a.any? ? a.last : 0
        end

        def safe_raise_empty(a : Array(Int32)) : Int32
          raise "empty" if a.empty?
          a.first
        end

        def safe_next_empty(batches : Array(Array(Int32)))
          batches.each do |b|
            next if b.empty?
            puts b.first
          end
        end

        def safe_while_drain(a : Array(Int32))
          while !a.empty?
            puts a.shift
          end
        end

        def unsafe_while_double_shift(a : Array(Int32))
          while !a.empty?
            puts a.shift
            puts a.shift
          end
        end

        def safe_push_pop
          a = [] of Int32
          a << 1
          a.pop
        end

        def unsafe_push_double_pop
          a = [] of Int32
          a << 1
          a.pop
          a.pop
        end

        def unsafe_push_clear_pop
          a = [] of Int32
          a << 1
          a.clear
          a.pop
        end

        def safe_non_empty_literal : Int32
          a = [1, 2, 3]
          a.first
        end

        def unsafe_capacity_array_new : String
          a = Array(String).new(10)
          a.first
        end
      end

      buf = Buffer.new(2)
      buf.unsafe_ivar_cap_shift
      buf.unsafe_var_cap_shift(2)
      buf.unsafe_zero_gte_shift
      buf.safe_lit_gte_shift
      buf.safe_gt_zero_shift
      buf.safe_neq_zero_shift
      a = [1]
      puts buf.safe_not_empty(a)
      puts buf.safe_any(a)
      puts buf.safe_raise_empty(a)
      buf.safe_next_empty([a])
      buf.safe_while_drain(a)
      buf.unsafe_while_double_shift(a)
      buf.safe_push_pop
      buf.unsafe_push_double_pop
      buf.unsafe_push_clear_pop
      puts buf.safe_non_empty_literal
      puts buf.unsafe_capacity_array_new
      CR

    findings = analyze_collections(source)
    methods = findings.map(&.method)

    methods.includes?("unsafe_ivar_cap_shift").should be_true
    methods.includes?("unsafe_var_cap_shift").should be_true
    methods.includes?("unsafe_zero_gte_shift").should be_true
    methods.includes?("unsafe_while_double_shift").should be_true
    methods.includes?("unsafe_push_double_pop").should be_true
    methods.includes?("unsafe_push_clear_pop").should be_true
    methods.includes?("unsafe_capacity_array_new").should be_true

    methods.includes?("safe_lit_gte_shift").should be_false
    methods.includes?("safe_gt_zero_shift").should be_false
    methods.includes?("safe_neq_zero_shift").should be_false
    methods.includes?("safe_not_empty").should be_false
    methods.includes?("safe_any").should be_false
    methods.includes?("safe_raise_empty").should be_false
    methods.includes?("safe_next_empty").should be_false
    methods.includes?("safe_while_drain").should be_false
    methods.includes?("safe_push_pop").should be_false
    methods.includes?("safe_non_empty_literal").should be_false
  end

  it "skips try_ensure body only when rescue/else handler is present" do
    source = <<-CR
      def rescued_lookup(h : Hash(String, Int32), k : String) : Int32
        begin
          h[k]
        rescue
          0
        end
      end

      def ensure_only_lookup(h : Hash(String, Int32), k : String) : Int32
        begin
          h[k]
        ensure
          puts "done"
        end
      end

      h = {"a" => 1}
      puts rescued_lookup(h, "b")
      puts ensure_only_lookup(h, "b")
      CR

    findings = analyze_collections(source)
    methods = findings.map(&.method)

    methods.includes?("rescued_lookup").should be_false
    methods.includes?("ensure_only_lookup").should be_true
  end

  it "supports Table-suffixed aliases, unknown non-sequence string keys, clustering, and live filtering" do
    sp1 = CIR::Span.new("/proj/src/app.cr", 10, 1)
    sp2 = CIR::Span.new("/proj/src/app.cr", 14, 1)
    sp_spec = CIR::Span.new("/proj/spec/app_spec.cr", 5, 1)

    table_alias = CIR::TypeDef.new(
      name: "EntryTable",
      kind: CIR::TypeKind::Alias,
      span: sp1,
      variants: ["Hash(String, Int32)"],
    )

    lookup1 = CIR::Expr.new(
      kind: "call",
      type_name: "Int32",
      name: "[]",
      target: CIR::Expr.new(kind: "var", type_name: "EntryTable", name: "tbl", span: sp1),
      args: [CIR::Expr.new(kind: "lit_string", type_name: "String", value: JSON::Any.new("a"), span: sp1)],
      span: sp1,
    )
    lookup2 = CIR::Expr.new(
      kind: "call",
      type_name: "Int32",
      name: "[]",
      target: CIR::Expr.new(kind: "var", type_name: "EntryTable", name: "tbl", span: sp2),
      args: [CIR::Expr.new(kind: "lit_string", type_name: "String", value: JSON::Any.new("b"), span: sp2)],
      span: sp2,
    )
    unknown_map_lookup = CIR::Expr.new(
      kind: "call",
      type_name: "String",
      name: "[]",
      target: CIR::Expr.new(kind: "var", type_name: "CustomMap", name: "m", span: sp1),
      args: [CIR::Expr.new(kind: "lit_symbol", type_name: "Symbol", value: JSON::Any.new("k"), span: sp1)],
      span: sp1,
    )

    fn_live = CIR::Function.new(
      id: "Svc#run",
      owner: "Svc",
      name: "run",
      params: [CIR::Param.new("tbl", "EntryTable"), CIR::Param.new("m", "CustomMap")],
      return_type: "Nil",
      effects: [] of CIR::Effect,
      body: [
        CIR::Stmt.new(kind: "expr", expr: lookup1, span: sp1),
        CIR::Stmt.new(kind: "expr", expr: lookup2, span: sp2),
        CIR::Stmt.new(kind: "expr", expr: unknown_map_lookup, span: sp1),
      ],
      span: sp1,
    )
    fn_dead = CIR::Function.new(
      id: "Svc#dead",
      owner: "Svc",
      name: "dead",
      params: [CIR::Param.new("tbl", "EntryTable")],
      return_type: "Nil",
      effects: [] of CIR::Effect,
      body: [CIR::Stmt.new(kind: "expr", expr: lookup1, span: sp1)],
      span: sp1,
    )
    fn_spec = CIR::Function.new(
      id: "Svc#in_spec",
      owner: "Svc",
      name: "in_spec",
      params: [CIR::Param.new("tbl", "EntryTable")],
      return_type: "Nil",
      effects: [] of CIR::Effect,
      body: [CIR::Stmt.new(kind: "expr", expr: lookup1, span: sp_spec)],
      span: sp_spec,
    )

    mod = CIR::Module.new(
      entrypoint: "/proj/src/app.cr",
      drift_hash: "0",
      types: [table_alias],
      functions: [fn_live, fn_dead, fn_spec],
    )

    exec_ctx = CrystalVerifier::Analysis::ExecutionContextResult.new(
      has_closed_world_main: true,
      live_fns: Set{"Svc#run", "Svc#in_spec"},
    )

    raw = CrystalVerifier::Analysis::CollectionSafetyAnalyzer.new(
      mod,
      exec_ctx: exec_ctx,
      repo: "r",
      commit: "c",
      root_dir: "/proj",
      library_mode: false,
      cluster: false,
    ).analyze

    raw.size.should eq(3)
    raw.all? { |f| f.file == "src/app.cr" }.should be_true
    raw.any? { |f| f.method == "dead" }.should be_false
    raw.any? { |f| f.method == "in_spec" }.should be_false
    raw.any? { |f| f.state_root == "Svc#m[]" && f.severity == "medium" }.should be_true

    clustered = CrystalVerifier::Analysis::CollectionSafetyAnalyzer.new(
      mod,
      exec_ctx: exec_ctx,
      repo: "r",
      commit: "c",
      root_dir: "/proj",
      library_mode: false,
      cluster: true,
    ).analyze

    clustered.size.should eq(2)
    tbl_finding = clustered.find { |f| f.state_root == "Svc#tbl[]" }.not_nil!
    tbl_finding.suppressed_sites_count.should eq(1)
    tbl_finding.fingerprint.should eq(Digest::SHA256.hexdigest("BUG012|Svc#tbl[]|run"))
  end

  it "suppresses key lookups on Hash ivars always initialized with a default block" do
    source = <<-CR
      class TableHolder
        def initialize
          @with_default = Hash(String, Array(Int32)).new { |h, k| h[k] = [] of Int32 }
          @plain = Hash(String, Int32).new
          @reassigned = Hash(String, Array(Int32)).new { |h, k| h[k] = [] of Int32 }
        end

        def read_default(k : String) : Int32
          @with_default[k].size
        end

        def read_plain(k : String) : Int32
          @plain[k]
        end

        def reset_reassigned : Nil
          @reassigned = Hash(String, Array(Int32)).new
        end

        def read_reassigned(k : String) : Int32
          @reassigned[k].size
        end
      end

      t = TableHolder.new
      puts t.read_default("a")
      puts t.read_plain("a")
      t.reset_reassigned
      puts t.read_reassigned("a")
      CR

    findings = analyze_collections(source)
    findings.any? { |f| f.method == "read_default" }.should be_false
    findings.any? { |f| f.method == "read_plain" }.should be_true
    findings.any? { |f| f.method == "read_reassigned" }.should be_true
  end
end
