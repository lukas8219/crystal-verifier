require "big"
require "digest/sha256"
require "json"
require "../cir"
require "./execution_context_analyzer"
require "./resource_leak_analyzer"
require "./toctou_analyzer"
require "./collection_safety_analyzer"
require "./lock_escape_analyzer"

module CrystalVerifier::Analysis
  struct BugFinding
    include JSON::Serializable

    property repo : String
    property commit : String
    property fingerprint : String
    property rule_id : String
    property severity : String
    property category : String
    property state_root : String
    property file : String
    property line : Int32
    property method : String
    property message : String
    property suggested_fix : String
    property suppressed_sites_count : Int32

    def initialize(
      @repo : String,
      @commit : String,
      @fingerprint : String,
      @rule_id : String,
      @severity : String,
      @category : String,
      @state_root : String,
      @file : String,
      @line : Int32,
      @method : String,
      @message : String,
      @suggested_fix : String,
      @suppressed_sites_count : Int32 = 0,
    )
    end

    def to_human_text : String
      String.build do |io|
        io << "[#{@rule_id}][#{@severity.upcase}] #{@category} at #{@file}:#{@line} in `#{@method}`\n"
        io << "  #{@message}\n"
        if @suppressed_sites_count > 0
          io << "  (+#{@suppressed_sites_count} additional sites on `#{@state_root}` hidden)\n"
        end
        io << "  Suggested fix: #{@suggested_fix}"
      end
    end
  end

  # General CIR static bug hunter covering BUG001-BUG014 with dominating
  # path-guard tracking and Tricorder-style state-root clustering.
  class BugHunter
    RULE_DIV_BY_ZERO        = "BUG001"
    RULE_NOT_NIL            = "BUG002"
    RULE_NARROWING_CAST     = "BUG003"
    RULE_BLOCKING_IN_LOCK   = "BUG004"
    RULE_LOCK_NO_ENSURE     = "BUG005"
    RULE_UNANCHORED_REGEX   = "BUG006"
    RULE_HOST_SUFFIX_NO_DOT = "BUG007"
    RULE_SEMANTIC_CONTRACT  = "BUG008"
    RULE_EMPTY_RESCUE       = "BUG009"
    RULE_RESOURCE_LEAK      = "BUG010"
    RULE_TOCTOU             = "BUG011"
    RULE_COLLECTION_SAFETY  = "BUG012"
    RULE_LOCK_ESCAPE        = "BUG013"
    RULE_FS_TOCTOU          = "BUG014"

    BLOCKING_CALL_NAMES = Set{
      "sleep", "receive", "receive?", "gets", "read_line", "connect",
    }

    BLOCKING_FILE_METHODS = Set{
      "write", "read", "open", "fsync", "fdatasync", "rename", "delete",
      "copy", "append", "touch", "truncate", "mkdir", "mkdir_p",
    }

    BLOCKING_IO_METHODS = Set{
      "read", "write", "flush", "fsync", "fdatasync", "read_fully",
      "read_bytes", "write_bytes", "copy", "gets", "read_line",
    }

    MAX_BLOCKING_DEPTH = 3

    LOG_RECEIVERS = Set{"Log", "LOG", "@log", "logger", "Logger"}

    INT_INFO = {
      "Int8"    => {8, true},
      "Int16"   => {16, true},
      "Int32"   => {32, true},
      "Int64"   => {64, true},
      "Int128"  => {128, true},
      "UInt8"   => {8, false},
      "UInt16"  => {16, false},
      "UInt32"  => {32, false},
      "UInt64"  => {64, false},
      "UInt128" => {128, false},
    }

    FLOAT_TYPES = Set{"Float32", "Float64"}

    NON_NUMERIC_STDLIB_TYPES = Set{
      "String", "Bool", "Symbol", "Regex", "Time", "URI", "Path",
      "Array", "Hash", "Set", "Deque", "Slice", "StaticArray",
      "Tuple", "NamedTuple", "Range", "Proc",
      "XML::Node", "XML::NodeSet", "HTTP::Headers", "HTTP::Params",
    }

    HOSTNAME_SUFFIX_RE = /\A[a-z0-9-]+(?:\.[a-z0-9-]+)+\z/i
    HOST_DOT_PATTERN   = /\.[a-zA-Z]/
    TO_INT_METHODS     = Set{"to_i", "to_i32", "to_i64", "to_i16", "to_i8", "to_i128", "to_u", "to_u32", "to_u64"}

    alias IntRange = Tuple(BigInt, BigInt)

    def self.type_bounds(type_name : String) : IntRange?
      info = INT_INFO[type_name]?
      return nil unless info
      bits, signed = info
      if signed
        half = BigInt.new(1) << (bits - 1)
        {-half, half - 1}
      else
        {BigInt.new(0), (BigInt.new(1) << bits) - 1}
      end
    end

    private record BlockingSummary,
      label : String,
      severity : String,
      depth : Int32,
      via : String

    private class PathFacts
      property nonzero : Set(String)
      property non_nil : Set(String)
      property bounded : Set(String)
      property non_negative : Set(String)
      property yielded_since_check : Set(String)
      property ranges : Hash(String, IntRange)
      property const_sizes : Hash(String, BigInt)
      property host_vars : Set(String)
      property eq_guarded_hosts : Set(String)
      property float_not_nan : Set(String)
      property float_lower_bounded : Set(String)
      property float_upper_bounded : Set(String)
      property checked_file_exists : Set(String)

      def initialize(
        @nonzero = Set(String).new,
        @non_nil = Set(String).new,
        @bounded = Set(String).new,
        @non_negative = Set(String).new,
        @yielded_since_check = Set(String).new,
        @ranges = {} of String => IntRange,
        @const_sizes = {} of String => BigInt,
        @host_vars = Set(String).new,
        @eq_guarded_hosts = Set(String).new,
        @float_not_nan = Set(String).new,
        @float_lower_bounded = Set(String).new,
        @float_upper_bounded = Set(String).new,
        @checked_file_exists = Set(String).new,
      )
      end

      def dup : PathFacts
        PathFacts.new(
          @nonzero.dup,
          @non_nil.dup,
          @bounded.dup,
          @non_negative.dup,
          @yielded_since_check.dup,
          @ranges.dup,
          @const_sizes.dup,
          @host_vars.dup,
          @eq_guarded_hosts.dup,
          @float_not_nan.dup,
          @float_lower_bounded.dup,
          @float_upper_bounded.dup,
          @checked_file_exists.dup,
        )
      end

      def copy_from(other : PathFacts) : Nil
        @nonzero = other.nonzero
        @non_nil = other.non_nil
        @bounded = other.bounded
        @non_negative = other.non_negative
        @yielded_since_check = other.yielded_since_check
        @ranges = other.ranges
        @const_sizes = other.const_sizes
        @host_vars = other.host_vars
        @eq_guarded_hosts = other.eq_guarded_hosts
        @float_not_nan = other.float_not_nan
        @float_lower_bounded = other.float_lower_bounded
        @float_upper_bounded = other.float_upper_bounded
        @checked_file_exists = other.checked_file_exists
      end

      def intersect_with(other : PathFacts) : Nil
        @nonzero = @nonzero & other.nonzero
        @non_nil = @non_nil & other.non_nil
        @bounded = @bounded & other.bounded
        @non_negative = @non_negative & other.non_negative
        @host_vars = @host_vars & other.host_vars
        @eq_guarded_hosts = @eq_guarded_hosts & other.eq_guarded_hosts
        @float_not_nan = @float_not_nan & other.float_not_nan
        @float_lower_bounded = @float_lower_bounded & other.float_lower_bounded
        @float_upper_bounded = @float_upper_bounded & other.float_upper_bounded
        @checked_file_exists = @checked_file_exists & other.checked_file_exists
        merged_ranges = {} of String => IntRange
        @ranges.each do |k, tr|
          if er = other.ranges[k]?
            merged_ranges[k] = {tr[0] < er[0] ? tr[0] : er[0], tr[1] > er[1] ? tr[1] : er[1]}
          end
        end
        @ranges = merged_ranges
        merged_sizes = {} of String => BigInt
        @const_sizes.each do |k, ts|
          if es = other.const_sizes[k]?
            merged_sizes[k] = ts > es ? ts : es
          end
        end
        @const_sizes = merged_sizes
      end

      def invalidate(target : String) : Nil
        prefix = "#{target}."
        {@non_negative, @float_not_nan, @float_lower_bounded, @float_upper_bounded, @checked_file_exists, @host_vars, @bounded, @nonzero}.each do |set|
          set.reject! { |k| k == target || k.starts_with?(prefix) }
        end
        @ranges.reject! { |k, _| k == target || k.starts_with?(prefix) }
        @const_sizes.reject! { |k, _| k == target || k.starts_with?(prefix) }
      end
    end

    @enabled_rules : Set(String)?

    def initialize(
      @mod : CIR::Module,
      @repo : String = "",
      @commit : String = "",
      @root_dir : String? = nil,
      @library_mode : Bool = false,
      @cluster : Bool = true,
      enabled_rules : Set(String)? = nil,
      @include_deps : Bool = false,
    )
      @enabled_rules = enabled_rules
      @raw = [] of BugFinding
      @types_by_name = {} of String => CIR::TypeDef
      @funcs_by_owner_name = {} of Tuple(String, String) => Array(CIR::Function)
      @no_return_fns = Set(String).new
      @blocking_summaries = {} of String => BlockingSummary
      @mod.types.each { |td| @types_by_name[td.name] = td }
      @mod.functions.each do |fn|
        (@funcs_by_owner_name[{fn.owner, fn.name}] ||= [] of CIR::Function) << fn
      end
    end

    def hunt : Array(BugFinding)
      @raw.clear
      exec_ctx = ExecutionContextAnalyzer.new(@mod).analyze
      run_core_rules = rule_enabled?(RULE_DIV_BY_ZERO) ||
                       rule_enabled?(RULE_NOT_NIL) ||
                       rule_enabled?(RULE_NARROWING_CAST) ||
                       rule_enabled?(RULE_BLOCKING_IN_LOCK) ||
                       rule_enabled?(RULE_LOCK_NO_ENSURE) ||
                       rule_enabled?(RULE_UNANCHORED_REGEX) ||
                       rule_enabled?(RULE_HOST_SUFFIX_NO_DOT) ||
                       rule_enabled?(RULE_SEMANTIC_CONTRACT) ||
                       rule_enabled?(RULE_EMPTY_RESCUE) ||
                       rule_enabled?(RULE_FS_TOCTOU)

      if run_core_rules
        build_no_return_fns
        build_blocking_summaries

        if rule_enabled?(RULE_SEMANTIC_CONTRACT)
          check_hash_eq_contracts
        end

        @mod.functions.each do |fn|
          next if fn.id == "<main>" && fn.body.empty?
          next if skip_file?(fn.span.file)
          if !@library_mode && exec_ctx.has_closed_world_main && !exec_ctx.live_fns.includes?(fn.id)
            next
          end

          vt = collect_var_types(fn)
          to_int_targets = collect_to_int_targets(fn.body)
          facts = PathFacts.new
          # Parameters typed without Nil are already non-nil.
          fn.params.each do |p|
            facts.non_nil << p.name unless nilable_type?(p.type_name)
            if info = INT_INFO[p.type_name]?
              facts.non_negative << p.name unless info[1]
            end
          end
          walk_stmts(fn, fn.body, vt, facts, active_lock: nil, exec_ctx: exec_ctx, in_guard: false, to_int_targets: to_int_targets)

          if rule_enabled?(RULE_LOCK_NO_ENSURE)
            check_lock_without_ensure(fn)
          end
        end
      end

      if rule_enabled?(RULE_RESOURCE_LEAK)
        @raw.concat(
          ResourceLeakAnalyzer.new(
            @mod,
            exec_ctx: exec_ctx,
            repo: @repo,
            commit: @commit,
            root_dir: @root_dir,
            library_mode: @library_mode,
            include_deps: @include_deps,
            cluster: false,
          ).analyze
        )
      end

      if rule_enabled?(RULE_TOCTOU)
        @raw.concat(
          ToctouAnalyzer.new(
            @mod,
            exec_ctx: exec_ctx,
            repo: @repo,
            commit: @commit,
            root_dir: @root_dir,
            library_mode: @library_mode,
            include_deps: @include_deps,
            cluster: false,
          ).analyze
        )
      end

      if rule_enabled?(RULE_COLLECTION_SAFETY)
        @raw.concat(
          CollectionSafetyAnalyzer.new(
            @mod,
            exec_ctx: exec_ctx,
            repo: @repo,
            commit: @commit,
            root_dir: @root_dir,
            library_mode: @library_mode,
            include_deps: @include_deps,
            cluster: false,
          ).analyze
        )
      end

      if rule_enabled?(RULE_LOCK_ESCAPE)
        @raw.concat(
          LockEscapeAnalyzer.new(
            @mod,
            exec_ctx: exec_ctx,
            repo: @repo,
            commit: @commit,
            root_dir: @root_dir,
            library_mode: @library_mode,
            include_deps: @include_deps,
            cluster: false,
          ).analyze
        )
      end

      findings = @cluster ? cluster(@raw) : @raw.dup
      findings.sort_by! { |f| {severity_rank(f.severity), f.rule_id, f.file, f.line, f.state_root} }
      findings
    end

    private def rule_enabled?(rule_id : String) : Bool
      if er = @enabled_rules
        er.includes?(rule_id)
      else
        true
      end
    end

    private def severity_rank(sev : String) : Int32
      sev == "high" ? 0 : 1
    end

    private def skip_file?(path : String) : Bool
      return true if path.includes?("/spec/") || path.starts_with?("spec/")
      return false if @include_deps
      path.includes?("/lib/") || path.starts_with?("lib/")
    end

    private def normalize_file(path : String) : String
      if rd = @root_dir
        prefix = rd.ends_with?('/') ? rd : "#{rd}/"
        return path[prefix.size..] if path.starts_with?(prefix)
      end
      path
    end

    private def emit(
      rule_id : String,
      severity : String,
      category : String,
      state_root : String,
      fn : CIR::Function,
      span : CIR::Span,
      message : String,
      suggested_fix : String,
    ) : Nil
      return unless rule_enabled?(rule_id)
      file = normalize_file(span.file)
      fp = Digest::SHA256.hexdigest("#{rule_id}|#{state_root}|#{fn.name}")
      @raw << BugFinding.new(
        repo: @repo,
        commit: @commit,
        fingerprint: fp,
        rule_id: rule_id,
        severity: severity,
        category: category,
        state_root: state_root,
        file: file,
        line: span.line,
        method: fn.name,
        message: message,
        suggested_fix: suggested_fix,
      )
    end

    private def emit_type(
      rule_id : String,
      severity : String,
      category : String,
      state_root : String,
      owner_name : String,
      method_name : String,
      span : CIR::Span,
      message : String,
      suggested_fix : String,
    ) : Nil
      return unless rule_enabled?(rule_id)
      file = normalize_file(span.file)
      fp = Digest::SHA256.hexdigest("#{rule_id}|#{state_root}|#{method_name}")
      @raw << BugFinding.new(
        repo: @repo,
        commit: @commit,
        fingerprint: fp,
        rule_id: rule_id,
        severity: severity,
        category: category,
        state_root: state_root,
        file: file,
        line: span.line,
        method: method_name,
        message: message,
        suggested_fix: suggested_fix,
      )
    end

    private def cluster(raw : Array(BugFinding)) : Array(BugFinding)
      grouped = {} of Tuple(String, String) => Array(BugFinding)
      raw.each do |f|
        (grouped[{f.rule_id, f.state_root}] ||= [] of BugFinding) << f
      end
      out = [] of BugFinding
      grouped.each_value do |group|
        sorted = group.sort_by { |f| {severity_rank(f.severity), f.file, f.line, f.method} }
        best = sorted.first
        out << BugFinding.new(
          repo: best.repo,
          commit: best.commit,
          fingerprint: best.fingerprint,
          rule_id: best.rule_id,
          severity: best.severity,
          category: best.category,
          state_root: best.state_root,
          file: best.file,
          line: best.line,
          method: best.method,
          message: best.message,
          suggested_fix: best.suggested_fix,
          suppressed_sites_count: group.size - 1,
        )
      end
      out
    end

    private def walk_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      vt : Hash(String, String),
      facts : PathFacts,
      active_lock : String?,
      exec_ctx : ExecutionContextResult,
      in_guard : Bool = false,
      to_int_targets : Set(String) = Set(String).new,
    ) : Bool
      stmts.each do |s|
        case s.kind
        when "sync"
          lock = s.lock_name || "@lock"
          walk_stmts(fn, s.body, vt, facts.dup, active_lock: lock, exec_ctx: exec_ctx, in_guard: false, to_int_targets: to_int_targets)
          next
        when "spawn"
          walk_expr(fn, s.expr.not_nil!, vt, facts, active_lock: nil, exec_ctx: exec_ctx, in_guard: false, to_int_targets: to_int_targets) if s.expr
          walk_stmts(fn, s.body, vt, facts.dup, active_lock: nil, exec_ctx: exec_ctx, in_guard: false, to_int_targets: to_int_targets)
          next
        when "if"
          if cond = s.cond
            walk_expr(fn, cond, vt, facts, active_lock, exec_ctx, in_guard: true, to_int_targets: to_int_targets)
            then_facts = facts.dup
            else_facts = facts.dup
            apply_cond_facts(cond, then_facts, positive: true, vt: vt)
            apply_cond_facts(cond, else_facts, positive: false, vt: vt)
            then_exits = walk_stmts(fn, s.body, vt, then_facts, active_lock, exec_ctx, in_guard: false, to_int_targets: to_int_targets)
            else_exits = walk_stmts(fn, s.else_body, vt, else_facts, active_lock, exec_ctx, in_guard: false, to_int_targets: to_int_targets)
            if then_exits && !else_exits
              facts.copy_from(else_facts)
            elsif else_exits && !then_exits
              facts.copy_from(then_facts)
            elsif !then_exits && !else_exits
              facts.copy_from(then_facts)
              facts.intersect_with(else_facts)
            end
            return true if then_exits && else_exits
            next
          end
        when "while"
          if cond = s.cond
            walk_expr(fn, cond, vt, facts, active_lock, exec_ctx, in_guard: true, to_int_targets: to_int_targets)
          end
          walk_stmts(fn, s.body, vt, facts.dup, active_lock, exec_ctx, in_guard: false, to_int_targets: to_int_targets)
          next
        when "return", "raise", "break"
          walk_expr(fn, s.expr.not_nil!, vt, facts, active_lock, exec_ctx, in_guard: true, to_int_targets: to_int_targets) if s.expr
          return true
        when "empty_rescue"
          check_empty_rescue(fn, s)
          next
        when "expr"
          if e = s.expr
            walk_expr(fn, e, vt, facts, active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets)
            return true if expr_no_return?(fn, e, vt)
            next
          end
        when "assign", "ivar_assign"
          if e = s.expr
            walk_expr(fn, e, vt, facts, active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets)
            if t = s.target
              update_assign_facts(t, e, vt, facts)
            end
          end
          next
        when "yield"
          facts.yielded_since_check.concat(facts.non_nil.select(&.starts_with?('@')))
          next
        end

        walk_expr(fn, s.cond.not_nil!, vt, facts, active_lock, exec_ctx, in_guard: true, to_int_targets: to_int_targets) if s.cond
        walk_expr(fn, s.expr.not_nil!, vt, facts, active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets) if s.expr
        walk_stmts(fn, s.body, vt, facts.dup, active_lock, exec_ctx, in_guard: false, to_int_targets: to_int_targets)
        walk_stmts(fn, s.else_body, vt, facts.dup, active_lock, exec_ctx, in_guard: false, to_int_targets: to_int_targets)
        walk_stmts(fn, s.ensure_body, vt, facts.dup, active_lock, exec_ctx, in_guard: false, to_int_targets: to_int_targets)
      end
      false
    end

    private def update_assign_facts(t : String, e : CIR::Expr, vt : Hash(String, String), facts : PathFacts) : Nil
      facts.invalidate(t)
      if !t.starts_with?('@') && !t.starts_with?('$') && non_negative_stdlib_call?(e)
        facts.non_negative << t
      end
      if e.kind.in?("lit_int", "lit_string", "lit_bool") || (e.kind == "call" && e.name == "new")
        facts.non_nil << t
        facts.yielded_since_check.delete(t)
        if v = parse_int_lit(e)
          facts.nonzero << t if v != 0
          facts.non_negative << t if v >= 0
        end
      elsif e.kind == "lit_nil"
        facts.non_nil.delete(t)
      elsif !nilable_type?(e.type_name) && !e.type_name.empty? && e.type_name != "Unknown"
        facts.non_nil << t
        facts.yielded_since_check.delete(t)
      end

      if r = infer_int_range(e, vt, facts)
        facts.ranges[t] = r
        facts.non_negative << t if r[0] >= 0
      else
        facts.ranges.delete(t)
      end

      if non_negative_expr?(e, vt, facts)
        facts.non_negative << t
      end

      if sz = infer_max_literal_size(e, facts)
        facts.const_sizes[t] = sz
      else
        facts.const_sizes.delete(t)
      end

      if host_expr?(e, vt, facts)
        facts.host_vars << t
      end
    end

    private def walk_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      facts : PathFacts,
      active_lock : String?,
      exec_ctx : ExecutionContextResult,
      in_guard : Bool = false,
      to_int_targets : Set(String) = Set(String).new,
    ) : Nil
      if expr.kind == "if"
        if cond = expr.target
          walk_expr(fn, cond, vt, facts, active_lock, exec_ctx, in_guard: true, to_int_targets: to_int_targets)
          then_facts = facts.dup
          else_facts = facts.dup
          apply_cond_facts(cond, then_facts, positive: true, vt: vt)
          apply_cond_facts(cond, else_facts, positive: false, vt: vt)
          if then_expr = expr.args[0]?
            walk_expr(fn, then_expr, vt, then_facts, active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets)
          end
          if else_expr = expr.args[1]?
            walk_expr(fn, else_expr, vt, else_facts, active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets)
          end
          return
        end
      end

      if expr.kind == "prim" && expr.op == CIR::PrimOp::BoolOr && expr.args.size == 2
        walk_expr(fn, expr.args[0], vt, facts, active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets)
        rhs_facts = facts.dup
        apply_cond_facts(expr.args[0], rhs_facts, positive: false, vt: vt)
        walk_expr(fn, expr.args[1], vt, rhs_facts, active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets)
        return
      end

      if expr.kind == "prim" && expr.op == CIR::PrimOp::BoolAnd && expr.args.size == 2
        walk_expr(fn, expr.args[0], vt, facts, active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets)
        rhs_facts = facts.dup
        apply_cond_facts(expr.args[0], rhs_facts, positive: true, vt: vt)
        walk_expr(fn, expr.args[1], vt, rhs_facts, active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets)
        return
      end

      if expr.kind == "prim"
        if op = expr.op
          case op
          when CIR::PrimOp::FloorDiv, CIR::PrimOp::TruncDiv, CIR::PrimOp::FloorMod, CIR::PrimOp::TruncMod
            check_div_by_zero(fn, expr, vt, facts)
          when CIR::PrimOp::NotNilChecked
            check_not_nil(fn, expr, vt, facts)
          when CIR::PrimOp::IntCastChecked
            check_narrowing_cast(fn, expr, vt, facts)
          when CIR::PrimOp::Eq, CIR::PrimOp::Neq
            check_unanchored_regex(fn, expr, vt, facts, in_guard, to_int_targets) if op == CIR::PrimOp::Eq
            check_non_numeric_zero_eq(fn, expr, vt)
          end
        end
      elsif expr.kind == "call"
        if (del_key = file_delete_target_key(expr)) && facts.checked_file_exists.includes?(del_key)
          emit(
            RULE_FS_TOCTOU,
            "medium",
            "FILESYSTEM_TOCTOU",
            "#{fn.owner}##{fn.name}:#{del_key}",
            fn,
            expr.span,
            "Check-then-delete TOCTOU race: `File.#{expr.name}(#{del_key})` guarded by `File.exists?`/`File.file?`; the file may change between check and delete.",
            "Replace with `File.delete?(#{del_key})` directly (handles missing files atomically without a prior stat check).",
          )
        end
        mname = expr.name || ""
        if expr.args.empty? && CAST_TARGET_TYPES.has_key?(mname)
          if (src = expr.target) && FLOAT_TYPES.includes?(resolve_operand_type(fn, src, vt))
            check_narrowing_cast(fn, expr, vt, facts)
          end
        end

        check_unanchored_regex(fn, expr, vt, facts, in_guard, to_int_targets)
        check_host_suffix_no_dot(fn, expr, vt, facts)

        # Track property setter assignments (e.g. `obj.index = Random::Secure.rand(0_i64..Int64::MAX)`).
        if mname.ends_with?('=') && expr.args.size == 1 && (tgt = expr.target) && (tkey = expr_fact_key(tgt))
          prop_key = "#{tkey}.#{mname.rchop('=')}"
          val_expr = expr.args[0]
          if r = infer_int_range(val_expr, vt, facts)
            facts.ranges[prop_key] = r
          else
            facts.ranges.delete(prop_key)
          end
        end

        if mname == "**" && expr.args.size == 1
          check_int_pow_overflow(fn, expr, vt)
        elsif mname.in?("as_i", "as_i?") && expr.args.empty?
          check_dynamic_as_i_overflow(fn, expr, vt)
        end

        if direct = classify_blocking_call(fn, expr, vt)
          label, sev = direct
          if sev == "high"
            facts.yielded_since_check.concat(facts.non_nil.select(&.starts_with?('@')))
          end
          if active_lock
            emit(
              RULE_BLOCKING_IN_LOCK,
              sev,
              "BLOCKING_CALL_UNDER_LOCK",
              "#{fn.owner}##{active_lock}",
              fn,
              expr.span,
              "Blocking/yielding/I/O call `#{label}` executed while holding lock `#{active_lock}`.",
              "Move `#{label}` outside `#{active_lock}.synchronize` (snapshot state under the lock, do I/O/channel ops after unlocking).",
            )
          end
        elsif active_lock && !log_receiver?(expr) && mname != "spawn"
          if sum = best_transitive_blocking_summary(fn, expr, vt)
            emit(
              RULE_BLOCKING_IN_LOCK,
              sum.severity,
              "BLOCKING_CALL_UNDER_LOCK",
              "#{fn.owner}##{active_lock}",
              fn,
              expr.span,
              "Blocking/yielding/I/O call `#{mname}` (transitively invokes `#{sum.label}` via `#{sum.via}`, depth #{sum.depth}) executed while holding lock `#{active_lock}`.",
              "Move `#{mname}` outside `#{active_lock}.synchronize` (snapshot state under the lock, do I/O/channel ops after unlocking).",
            )
          end
        end

        # Propagate host taint through `host.try { |h| ... }`.
        if mname == "try" && (tgt = expr.target) && host_expr?(tgt, vt, facts) && (blk = expr.inlined_block)
          walk_expr(fn, tgt, vt, facts, active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets)
          blk_facts = facts.dup
          if bps = expr.block_params
            blk_facts.host_vars << bps.first unless bps.empty?
          end
          walk_stmts(fn, blk, vt, blk_facts, active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets)
          return
        end
      end

      is_spawn = expr.kind == "call" && expr.name == "spawn"
      child_guard = in_guard && expr.kind.in?("prim", "block", "call")
      walk_expr(fn, expr.target.not_nil!, vt, facts, active_lock, exec_ctx, in_guard: child_guard, to_int_targets: to_int_targets) if expr.target
      expr.args.each { |a| walk_expr(fn, a, vt, facts, is_spawn ? nil : active_lock, exec_ctx, in_guard: child_guard, to_int_targets: to_int_targets) }
      if blk = expr.inlined_block
        if expr.kind == "block"
          walk_stmts(fn, blk, vt, facts, is_spawn ? nil : active_lock, exec_ctx, in_guard: in_guard, to_int_targets: to_int_targets)
        else
          walk_stmts(fn, blk, vt, facts.dup, is_spawn ? nil : active_lock, exec_ctx, in_guard: false, to_int_targets: to_int_targets)
        end
      end
    end

    CAST_TARGET_TYPES = {
      "to_i"    => "Int32",
      "to_i8"   => "Int8",
      "to_i16"  => "Int16",
      "to_i32"  => "Int32",
      "to_i64"  => "Int64",
      "to_i128" => "Int128",
      "to_u"    => "UInt32",
      "to_u8"   => "UInt8",
      "to_u16"  => "UInt16",
      "to_u32"  => "UInt32",
      "to_u64"  => "UInt64",
      "to_u128" => "UInt128",
    }

    private def parse_int_lit(expr : CIR::Expr) : Int64?
      return nil unless expr.kind == "lit_int"
      if v = expr.value
        v.as_i64? || v.as_s?.try(&.gsub('_', "").to_i64?)
      end
    end

    private def parse_bigint_lit(expr : CIR::Expr) : BigInt?
      return nil unless expr.kind == "lit_int"
      if v = expr.value
        if i = v.as_i64?
          return BigInt.new(i)
        elsif s = v.as_s?
          clean = s.gsub('_', "")
          return BigInt.new(clean) if clean.matches?(/\A-?\d+\z/)
        end
      end
      nil
    rescue
      nil
    end

    private def parse_bigint_bound(expr : CIR::Expr) : BigInt?
      if v = parse_bigint_lit(expr)
        return v
      end
      if expr.kind == "const" && (name = expr.name)
        if name.ends_with?("::MAX")
          tname = name.rchop("::MAX").lstrip(':')
          return BugHunter.type_bounds(tname).try(&.[1])
        elsif name.ends_with?("::MIN")
          tname = name.rchop("::MIN").lstrip(':')
          return BugHunter.type_bounds(tname).try(&.[0])
        end
      end
      nil
    end

    private def range_fits?(r : IntRange, bounds : IntRange) : Bool
      r[0] >= bounds[0] && r[1] <= bounds[1]
    end

    private def intersect_range(a : IntRange?, b : IntRange) : IntRange
      return b unless a
      lo = a[0] > b[0] ? a[0] : b[0]
      hi = a[1] < b[1] ? a[1] : b[1]
      {lo, hi}
    end

    private def infer_max_literal_size(expr : CIR::Expr, facts : PathFacts) : BigInt?
      case expr.kind
      when "lit_string"
        if s = expr.value.try(&.as_s?)
          return BigInt.new(s.bytesize)
        end
      when "call"
        if expr.name == "new" && (tgt = expr.target)
          base = EscapeAnalyzer.base_type_name((tgt.name || tgt.type_name).lstrip(':'))
          if base == "Slice" && (first = expr.args.first?) && (n = parse_bigint_lit(first)) && n >= 0
            return n
          elsif base.in?("Array", "Slice", "StaticArray")
            return BigInt.new(expr.args.size)
          end
        elsif expr.name == "to_slice" && expr.args.empty? && (tgt = expr.target)
          return infer_max_literal_size(tgt, facts)
        elsif expr.name == "[]" && (tgt = expr.target)
          base = EscapeAnalyzer.base_type_name((tgt.name || tgt.type_name).lstrip(':'))
          return BigInt.new(expr.args.size) if base.in?("Slice", "Bytes", "Array", "StaticArray")
        end
      when "block"
        if (blk = expr.inlined_block) && !blk.empty?
          temp_facts = facts.dup
          blk.each do |s|
            if s.kind == "assign" && (t = s.target) && (e = s.expr)
              if sz = infer_max_literal_size(e, temp_facts)
                temp_facts.const_sizes[t] = sz
              end
            end
          end
          if (last = blk.last) && last.kind == "expr" && (le = last.expr)
            return infer_max_literal_size(le, temp_facts)
          end
        end
      when "if"
        if expr.args.size >= 2
          s1 = infer_max_literal_size(expr.args[0], facts)
          s2 = infer_max_literal_size(expr.args[1], facts)
          if s1 && s2
            return s1 > s2 ? s1 : s2
          end
        end
      when "var", "ivar", "cvar"
        if key = expr_fact_key(expr)
          return facts.const_sizes[key]?
        end
      end
      nil
    end

    private def infer_int_range(expr : CIR::Expr, vt : Hash(String, String), facts : PathFacts) : IntRange?
      if v = parse_bigint_lit(expr)
        return {v, v}
      end

      if expr.kind == "prim" && (op = expr.op)
        lhs = expr.target || expr.args[0]?
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        case op
        when CIR::PrimOp::BitAnd
          if rhs && (mask = parse_bigint_lit(rhs)) && mask >= 0
            return {BigInt.new(0), mask}
          elsif lhs && (mask = parse_bigint_lit(lhs)) && mask >= 0
            return {BigInt.new(0), mask}
          end
        when CIR::PrimOp::CrystalShr
          if lhs && rhs && (k = parse_bigint_lit(rhs)) && k >= 0 && k < 256
            if lr = infer_int_range(lhs, vt, facts)
              shift = k.to_i32
              return {lr[0] >> shift, lr[1] >> shift}
            end
          end
        end
      end

      if non_negative_stdlib_call?(expr)
        t = resolve_operand_type_simple(expr, vt)
        hi = BugHunter.type_bounds(t).try(&.[1]) || BigInt.new(Int64::MAX)
        return {BigInt.new(0), hi}
      end

      if expr.kind == "call" && expr.name == "clamp" && expr.args.size == 2
        lo = parse_bigint_bound(expr.args[0])
        hi = parse_bigint_bound(expr.args[1])
        return {lo, hi} if lo && hi && lo <= hi
      end

      if expr.kind == "call" && expr.name == "rand" && expr.args.size == 1
        arg = expr.args[0]
        if n = parse_bigint_lit(arg)
          return {BigInt.new(0), n - 1} if n > 0
        elsif arg.kind == "call" && arg.name == "new" && arg.args.size >= 2
          tname = (arg.target.try(&.name) || "").lstrip(':')
          if tname == "Range"
            lo = parse_bigint_bound(arg.args[0])
            hi = parse_bigint_bound(arg.args[1])
            exclusive = arg.args[2]?.try { |b| b.kind == "lit_bool" && b.value.try(&.as_bool?) == true } || false
            if lo && hi
              hi_adj = exclusive ? hi - 1 : hi
              return {lo, hi_adj} if lo <= hi_adj
            end
          end
        end
      end

      if expr.kind == "call" && expr.name.try(&.in?("size", "bytesize")) && expr.args.empty?
        key = expr_fact_key(expr)
        base_range = if (tgt = expr.target) && (sz = infer_max_literal_size(tgt, facts))
                       {BigInt.new(0), sz}
                     else
                       t = expr.type_name.empty? || expr.type_name == "Unknown" ? "Int32" : expr.type_name
                       tb = BugHunter.type_bounds(t)
                       hi = tb ? tb[1] : BigInt.new(Int32::MAX)
                       {BigInt.new(0), hi}
                     end
        if key && (fr = facts.ranges[key]?)
          return intersect_range(base_range, fr)
        end
        return base_range
      end

      if key = expr_fact_key(expr)
        t = resolve_operand_type_simple(expr, vt)
        tb = BugHunter.type_bounds(t)
        if fr = facts.ranges[key]?
          return tb ? intersect_range(tb, fr) : fr
        end
        return tb
      end

      t = resolve_operand_type_simple(expr, vt)
      BugHunter.type_bounds(t)
    end

    private def resolve_operand_type_simple(expr : CIR::Expr, vt : Hash(String, String)) : String
      return expr.type_name if !expr.type_name.empty? && expr.type_name != "Unknown"
      if expr.kind.in?("var", "ivar", "cvar") && (n = expr.name)
        return vt[n]? || ""
      end
      ""
    end

    private def check_div_by_zero(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String), facts : PathFacts) : Nil
      lhs = expr.target || expr.args[0]?
      rhs = expr.target ? expr.args[0]? : expr.args[1]?
      return unless rhs

      if expr.op.in?(CIR::PrimOp::FloorMod, CIR::PrimOp::TruncMod)
        return if expr.type_name == "String"
        lhs_t = lhs ? (lhs.type_name.empty? || lhs.type_name == "Unknown" ? (lhs.name ? vt[lhs.name]? || "" : "") : lhs.type_name) : ""
        rhs_t = rhs.type_name.empty? || rhs.type_name == "Unknown" ? (rhs.name ? vt[rhs.name]? || "" : "") : rhs.type_name
        return if lhs && (lhs.kind == "lit_string" || lhs_t == "String")
        return if !lhs_t.empty? && lhs_t != "Unknown" && !INT_INFO.has_key?(lhs_t)
        return if !rhs_t.empty? && rhs_t != "Unknown" && !INT_INFO.has_key?(rhs_t)
        return if (expr.type_name.empty? || expr.type_name == "Unknown") && (lhs_t.empty? || lhs_t == "Unknown") && (rhs_t.empty? || rhs_t == "Unknown") && (fn.return_type == "String" || fn.return_type == "::String")
      end

      if v = parse_int_lit(rhs)
        return if v != 0
      end
      if rhs.kind == "const"
        raw_val = rhs.value.try(&.to_s)
        return unless raw_val == "0"
      end
      if rhs.kind == "call" && rhs.name.try(&.in?("size", "bytesize")) && rhs.args.empty?
        if tgt = rhs.target
          is_const_recv = tgt.kind == "const" || ((tn = tgt.name) && !tn.empty? && tn[0].uppercase? && tn == tn.upcase)
          return if is_const_recv
        end
      end
      if rhs.name.try(&.includes?("SizeOf"))
        return
      end
      name = rhs.name
      if name && facts.nonzero.includes?(name)
        return
      end
      state = name ? "#{fn.owner}##{fn.name}:#{name}" : "#{fn.owner}##{fn.name}:div"
      emit(
        RULE_DIV_BY_ZERO,
        "high",
        "UNCHECKED_DIV_BY_ZERO",
        state,
        fn,
        expr.span,
        "Division/modulo with potentially zero divisor `#{name || rhs.kind}` and no dominating non-zero guard.",
        "Guard with `return if #{name || "denom"} == 0` (or `raise ArgumentError`) before dividing.",
      )
    end

    private def expr_fact_key(expr : CIR::Expr) : String?
      case expr.kind
      when "var", "ivar", "cvar", "const"
        return expr.name
      when "call"
        if expr.args.empty? && (m = expr.name) && m.matches?(/\A[A-Za-z_][A-Za-z0-9_?!]*\z/)
          if recv = expr.target
            if rn = expr_fact_key(recv)
              return "#{rn}.#{m}"
            end
          else
            return m
          end
        end
      end
      nil
    end

    private def resolve_operand_type(fn : CIR::Function, operand : CIR::Expr, vt : Hash(String, String)) : String
      return fn.owner if operand.kind == "self" || operand.name == "self"
      return operand.type_name if !operand.type_name.empty? && operand.type_name != "Unknown"
      if operand.kind.in?("var", "ivar", "cvar") && (n = operand.name)
        return vt[n]? || ""
      end
      if operand.kind == "call" && (m = operand.name)
        recv_owner = if tgt = operand.target
                       rt = resolve_operand_type(fn, tgt, vt)
                       rt = tgt.name || "" if rt.empty? && tgt.kind == "const"
                       EscapeAnalyzer.base_type_name(rt).sub(/\.class\z/, "")
                     else
                       fn.owner
                     end
        unless recv_owner.empty?
          if fns = @funcs_by_owner_name[{recv_owner, m}]?
            rtypes = fns.map(&.return_type).reject { |rt| rt.empty? || rt == "Unknown" }
            if !rtypes.empty? && rtypes.none? { |rt| nilable_type?(rt) }
              return rtypes.first
            end
          end
          if td = @types_by_name[recv_owner]?
            if f = td.fields.find { |fld| fld.name.lstrip('@') == m }
              return f.type_name if !f.type_name.empty? && f.type_name != "Unknown"
            end
          end
        end
      end
      ""
    end

    private def check_not_nil(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String), facts : PathFacts) : Nil
      operand = expr.target || expr.args[0]?
      return unless operand
      return if operand.kind == "unsupported"
      name = operand.name
      return unless name && name.matches?(/\A[@$]?[A-Za-z_][A-Za-z0-9_?!]*\z/)
      op_type = resolve_operand_type(fn, operand, vt)
      return if !op_type.empty? && op_type != "Unknown" && !nilable_type?(op_type)

      key = expr_fact_key(operand) || name
      if operand.kind.in?("var", "call") && facts.non_nil.includes?(key)
        return
      end
      if operand.kind.in?("ivar", "cvar") && facts.non_nil.includes?(key) && !facts.yielded_since_check.includes?(key)
        return
      end
      reason = facts.yielded_since_check.includes?(key) ? "a yield occurred after nil-check on shared `#{name}`" : "no dominating non-nil guard on `#{name}`"
      emit(
        RULE_NOT_NIL,
        facts.yielded_since_check.includes?(key) ? "high" : "medium",
        "UNCHECKED_NOT_NIL",
        "#{fn.owner}##{name}",
        fn,
        expr.span,
        "`.not_nil!` assertion may panic because #{reason}.",
        "Bind `if val = #{name}` (local immutable snapshot) instead of calling `.not_nil!`.",
      )
    end

    private def check_narrowing_cast(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String), facts : PathFacts) : Nil
      src = expr.target || expr.args[0]?
      return unless src
      return if src.kind == "lit_int"
      src_t = resolve_operand_type(fn, src, vt)
      dst_t = if !expr.type_name.empty? && expr.type_name != "Unknown"
                expr.type_name
              elsif m = expr.name
                CAST_TARGET_TYPES[m]? || ""
              else
                ""
              end
      dst_info = INT_INFO[dst_t]?
      return unless dst_info
      dst_w, dst_s = dst_info

      if FLOAT_TYPES.includes?(src_t)
        return if src.kind == "lit_float"
        key = expr_fact_key(src) || src.name
        if key && facts.float_not_nan.includes?(key) && facts.float_lower_bounded.includes?(key) && facts.float_upper_bounded.includes?(key)
          return
        end
        label = key || src.kind
        min_bound = dst_s ? "#{dst_t}::MIN" : "0"
        emit(
          RULE_NARROWING_CAST,
          "medium",
          "UNGUARDED_NARROWING_CAST",
          "#{fn.owner}##{fn.name}:#{key || dst_t}",
          fn,
          expr.span,
          "Unchecked float-to-integer cast from `#{src_t}` to `#{dst_t}` on `#{label}` without a dominating finite/range check (raises on NaN, Infinity, or out-of-range values).",
          "Guard with `#{key || "val"}.finite? && #{key || "val"} >= #{min_bound} && #{key || "val"} <= #{dst_t}::MAX` before converting to `#{dst_t}`.",
        )
        return
      end

      src_info = INT_INFO[src_t]?
      return unless src_info
      src_w, src_s = src_info
      narrowing = src_w > dst_w || (src_s && !dst_s)
      return unless narrowing

      # FP5: suppress casts provably in range via literals, rand(a..b), bitmasks, right shifts, or dominating guards.
      if dst_bounds = BugHunter.type_bounds(dst_t)
        if inferred = infer_int_range(src, vt, facts)
          return if range_fits?(inferred, dst_bounds)
        end
      end

      name = src.name
      key = expr_fact_key(src) || name
      return if key && facts.bounded.includes?(key)
      # Mirror PathEnv's IO.copy(...) >= 0 contract and pure signed->unsigned non-negative checks.
      if src_w <= dst_w && src_s && !dst_s
        return if non_negative_stdlib_call?(src)
        return if non_negative_expr?(src, vt, facts)
      end
      msg, fix = if src_w <= dst_w && src_s && !dst_s
                   {
                     "Signed-to-unsigned cast from `#{src_t}` to `#{dst_t}` on `#{name || src.kind}` without a dominating `>= 0` check.",
                     "Ensure `#{name || "val"} >= 0` before converting to `#{dst_t}`.",
                   }
                 else
                   {
                     "Narrowing cast from `#{src_t}` to `#{dst_t}` on `#{name || src.kind}` without a dominating range check.",
                     "Validate bounds (or clamp to `#{dst_t}::MIN..#{dst_t}::MAX`) before converting to `#{dst_t}`.",
                   }
                 end
      emit(
        RULE_NARROWING_CAST,
        "medium",
        "UNGUARDED_NARROWING_CAST",
        "#{fn.owner}##{fn.name}:#{name || dst_t}",
        fn,
        expr.span,
        msg,
        fix,
      )
    end

    private def host_expr?(expr : CIR::Expr, vt : Hash(String, String), facts : PathFacts) : Bool
      case expr.kind
      when "call"
        return true if expr.name.try(&.in?("host", "hostname")) && expr.args.empty?
      when "var", "ivar", "cvar"
        if n = expr.name
          return true if facts.host_vars.includes?(n)
          low = n.lstrip('@').downcase
          return true if low == "host" || low == "hostname" || low.ends_with?("_host") || low.ends_with?("_hostname")
        end
      end
      false
    end

    private def check_int_pow_overflow(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String)) : Nil
      base_expr = expr.target
      exp_expr = expr.args.first?
      return unless base_expr && exp_expr
      base_t = resolve_operand_type(fn, base_expr, vt)
      exp_t = resolve_operand_type(fn, exp_expr, vt)
      return unless INT_INFO.has_key?(base_t) && INT_INFO.has_key?(exp_t)
      if bv = parse_int_lit(base_expr)
        return if bv == 0 || bv == 1 || bv == -1
      end
      if ev = parse_int_lit(exp_expr)
        return if ev == 0 || ev == 1
        return if base_expr.kind == "lit_int" && (bv2 = parse_int_lit(base_expr)) && ev >= 0 && ev <= 62 && safe_int_pow?(bv2, ev, base_t)
      end
      emit(
        RULE_NARROWING_CAST,
        "medium",
        "UNCHECKED_INT_POW_OVERFLOW",
        "#{fn.owner}##{fn.name}:pow",
        fn,
        expr.span,
        "Integer exponentiation `**` on `#{base_t}` may raise `OverflowError` for large exponents.",
        "Use floating-point math (`to_f64 ** exp`) with an upper cap, or validate the exponent before calling `**`.",
      )
    end

    private def safe_int_pow?(base : Int64, exp : Int64, int_type : String) : Bool
      info = INT_INFO[int_type]?
      return false unless info
      bits, signed = info
      limit = signed ? (bits >= 64 ? Int64::MAX.to_u64 : ((1_u64 << (bits - 1)) - 1_u64)) : (bits >= 64 ? UInt64::MAX : ((1_u64 << bits) - 1_u64))
      acc = 1_u128
      b = base < 0 ? (-base).to_u128 : base.to_u128
      exp.times do
        return false if b != 0_u128 && acc > limit.to_u128 // b
        acc *= b
      end
      true
    end

    private def check_dynamic_as_i_overflow(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String)) : Nil
      recv = expr.target
      return unless recv
      recv_t = resolve_operand_type(fn, recv, vt)
      return unless recv_t.includes?("JSON::Any") || recv_t.includes?("YAML::Any")
      mname = expr.name || "as_i"
      emit(
        RULE_NARROWING_CAST,
        "medium",
        "UNGUARDED_NARROWING_CAST",
        "#{fn.owner}##{fn.name}:#{mname}_int32",
        fn,
        expr.span,
        "`#{recv_t}##{mname}` narrows `Int64` to `Int32` and raises `OverflowError` for integers outside `Int32::MIN..Int32::MAX`.",
        "Use `as_i64` / `as_i64?` and validate range bounds before converting to `Int32`.",
      )
    end

    private def non_negative_expr?(expr : CIR::Expr, vt : Hash(String, String), facts : PathFacts) : Bool
      if v = parse_int_lit(expr)
        return v >= 0
      end
      if expr.kind == "call" && expr.args.empty? && expr.name.try(&.in?("size", "bytesize"))
        return true
      end
      if expr.kind == "call" && expr.name == "clamp" && expr.args.size == 2
        if lo = parse_bigint_bound(expr.args[0])
          return lo >= 0
        end
      end
      if expr.kind == "prim" && expr.op == CIR::PrimOp::BitAnd
        lhs = expr.target || expr.args[0]?
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        return true if (lhs && (lv = parse_int_lit(lhs)) && lv >= 0) || (rhs && (rv = parse_int_lit(rhs)) && rv >= 0)
      end
      if expr.kind == "prim" && expr.op == CIR::PrimOp::CrystalShr
        lhs = expr.target || expr.args[0]?
        if lhs
          lt = lhs.type_name.empty? || lhs.type_name == "Unknown" ? (lhs.name ? vt[lhs.name]? || "" : "") : lhs.type_name
          if info = INT_INFO[lt]?
            return true unless info[1]
          end
        end
      end
      if n = expr.name
        return true if facts.non_negative.includes?(n)
        t = expr.type_name.empty? || expr.type_name == "Unknown" ? (vt[n]? || "") : expr.type_name
        if info = INT_INFO[t]?
          return true unless info[1]
        end
      end
      false
    end

    private def check_unanchored_regex(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      facts : PathFacts,
      in_guard : Bool,
      to_int_targets : Set(String),
    ) : Nil
      is_regex_op = if expr.kind == "call"
                      expr.name.try(&.in?("matches?", "=~", "match", "===")) || false
                    elsif expr.kind == "prim" && expr.op == CIR::PrimOp::Eq
                      true
                    else
                      false
                    end
      return unless is_regex_op

      lhs = expr.target || expr.args[0]?
      rhs = expr.target ? expr.args[0]? : expr.args[1]?
      return unless lhs && rhs

      regex_expr, recv_expr = if rhs.kind == "lit_regex"
                                {rhs, lhs}
                              elsif lhs.kind == "lit_regex"
                                {lhs, rhs}
                              else
                                return
                              end

      pattern = regex_expr.value.try(&.as_s?) || return
      opts = regex_expr.name || ""
      return if opts.includes?('m') || pattern.includes?("(?m")

      recv_key = expr_fact_key(recv_expr)
      gated_to_int = recv_key ? to_int_targets.includes?(recv_key) : false
      return unless in_guard || gated_to_int

      has_caret, has_dollar = scan_regex_line_anchors(pattern)
      if has_caret || has_dollar
        emit(
          RULE_UNANCHORED_REGEX,
          "medium",
          "UNANCHORED_REGEX",
          "#{fn.owner}##{fn.name}:#{expr.span.line}",
          fn,
          expr.span,
          "Regex `/#{pattern}/` uses line boundary anchor (`^`/`$`) instead of string anchor (`\\A`/`\\z`), which accepts trailing/embedded newlines.",
          "Replace `^` with `\\A` and `$` with `\\z` (or pass `/m` only when multiline line-matching is intended).",
        )
      elsif host_expr?(recv_expr, vt, facts) && pattern.matches?(HOST_DOT_PATTERN) && !pattern.includes?("\\A") && !pattern.includes?("\\z")
        emit(
          RULE_UNANCHORED_REGEX,
          "high",
          "UNANCHORED_REGEX",
          "#{fn.owner}##{fn.name}:host_re:#{expr.span.line}",
          fn,
          expr.span,
          "Host validation regex `/#{pattern}/` lacks both `\\A` and `\\z` anchors, allowing prefix/suffix spoofing.",
          "Anchor the full hostname pattern with `\\A...\\z` (and check exact equality or leading `.` boundary).",
        )
      end
    end

    private def scan_regex_line_anchors(pattern : String) : Tuple(Bool, Bool)
      has_caret = false
      has_dollar = false
      escaped = false
      in_class = false
      class_start = false

      pattern.each_char do |ch|
        if escaped
          escaped = false
          class_start = false
          next
        end
        if ch == '\\'
          escaped = true
          class_start = false
          next
        end
        if in_class
          if ch == ']' && !class_start
            in_class = false
          end
          class_start = false
          next
        end
        case ch
        when '['
          in_class = true
          class_start = true
        when '^'
          has_caret = true
        when '$'
          has_dollar = true
        end
      end

      {has_caret, has_dollar}
    end

    private def check_host_suffix_no_dot(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String), facts : PathFacts) : Nil
      return unless expr.name == "ends_with?" && expr.args.size == 1
      recv = expr.target || return
      return unless host_expr?(recv, vt, facts)
      arg = expr.args[0]
      return unless arg.kind == "lit_string"
      suffix = arg.value.try(&.as_s?) || return
      return unless suffix.matches?(HOSTNAME_SUFFIX_RE)
      return if facts.eq_guarded_hosts.includes?(suffix.downcase)

      emit(
        RULE_HOST_SUFFIX_NO_DOT,
        "medium",
        "HOST_SUFFIX_NO_DOT",
        "#{fn.owner}##{fn.name}:#{suffix.downcase}",
        fn,
        expr.span,
        "`ends_with?(\"#{suffix}\")` on host value omits a leading `.`, matching spoofed domains such as `evil#{suffix}`.",
        "Check `host == \"#{suffix}\" || host.ends_with?(\".#{suffix}\")` instead.",
      )
    end

    private def check_hash_eq_contracts : Nil
      @mod.types.each do |td|
        next if skip_file?(td.span.file)
        hash_fns = @funcs_by_owner_name[{td.name, "hash"}]?.try(&.select { |f| f.params.size == 1 })
        eq_fns = @funcs_by_owner_name[{td.name, "=="}]?.try(&.select { |f| f.params.size == 1 })
        next unless hash_fns && !hash_fns.empty? && eq_fns && !eq_fns.empty?

        eq_candidates = eq_fns.select do |f|
          pt = f.params[0].type_name.strip.lstrip(':')
          pt.empty? || pt == "Unknown" || pt == "self" || pt == td.name || pt == "Object"
        end
        next if eq_candidates.empty?

        field_names = td.fields.map { |f| f.name.lstrip('@') }.to_set
        hash_fn = hash_fns.first
        hash_ivars = collect_referenced_ivars(hash_fn.body, field_names)
        next if hash_ivars.empty?

        eq_ivars = Set(String).new
        eq_candidates.each do |ef|
          eq_ivars.concat(collect_referenced_ivars(ef.body, field_names))
        end
        next if eq_ivars.empty?

        missing_in_eq = (hash_ivars - eq_ivars).to_a.sort
        next if missing_in_eq.empty?

        emit_type(
          RULE_SEMANTIC_CONTRACT,
          "medium",
          "HASH_EQ_MISMATCH",
          "#{td.name}#hash/==",
          td.name,
          "hash",
          hash_fn.span,
          "`#{td.name}#hash` mixes instance variable(s) #{missing_in_eq.join(", ")} that `#{td.name}#==` does not compare, violating `a == b => a.hash == b.hash`.",
          "Include the same set of fields in both `hash` and `==`.",
        )
      end
    end

    private def collect_referenced_ivars(stmts : Array(CIR::Stmt), field_names : Set(String)) : Set(String)
      ivars = Set(String).new
      scan_ivars_stmts(stmts, field_names, ivars)
      ivars
    end

    private def scan_ivars_stmts(stmts : Array(CIR::Stmt), field_names : Set(String), ivars : Set(String)) : Nil
      stmts.each do |s|
        scan_ivars_expr(s.cond.not_nil!, field_names, ivars) if s.cond
        scan_ivars_expr(s.expr.not_nil!, field_names, ivars) if s.expr
        scan_ivars_stmts(s.body, field_names, ivars)
        scan_ivars_stmts(s.else_body, field_names, ivars)
        scan_ivars_stmts(s.ensure_body, field_names, ivars)
      end
    end

    private def scan_ivars_expr(expr : CIR::Expr, field_names : Set(String), ivars : Set(String)) : Nil
      if expr.kind == "ivar" && (name = expr.name) && !name.starts_with?("@_")
        ivars << name
      elsif expr.kind == "call" && expr.args.empty? && (m = expr.name) && field_names.includes?(m)
        if expr.target.nil? || expr.target.try(&.name) == "self"
          ivars << "@#{m}"
        end
      end
      scan_ivars_expr(expr.target.not_nil!, field_names, ivars) if expr.target
      expr.args.each { |a| scan_ivars_expr(a, field_names, ivars) }
      scan_ivars_stmts(expr.inlined_block.not_nil!, field_names, ivars) if expr.inlined_block
    end

    private def check_non_numeric_zero_eq(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String)) : Nil
      return if expr.name == "==="
      lhs = expr.target || expr.args[0]?
      rhs = expr.target ? expr.args[0]? : expr.args[1]?
      return unless lhs && rhs

      other = if parse_int_lit(rhs) == 0_i64
                lhs
              elsif parse_int_lit(lhs) == 0_i64
                rhs
              else
                return
              end
      return if other.kind.in?("lit_int", "lit_float", "lit_nil", "lit_regex", "lit_bool", "lit_char")

      raw_t = resolve_operand_type(fn, other, vt).strip.lstrip(':')
      return if raw_t.empty? || raw_t == "Unknown"
      return if raw_t.includes?('|') || raw_t.ends_with?('?')
      return if INT_INFO.has_key?(raw_t)
      return if raw_t.in?("Float32", "Float64", "BigInt", "BigDecimal", "BigFloat", "BigRational", "Number", "Int", "Float", "Char")
      return if raw_t.starts_with?("Pointer(")

      base = EscapeAnalyzer.base_type_name(raw_t)
      is_non_numeric = if td = @types_by_name[base]?
                         next_skip = td.kind.in?(CIR::TypeKind::Enum, CIR::TypeKind::Alias, CIR::TypeKind::Union, CIR::TypeKind::Primitive)
                         return if next_skip
                         if eq_fns = @funcs_by_owner_name[{base, "=="}]?
                           return if eq_fns.any? do |ef|
                                       ef.params.size == 1 && (pt = ef.params[0].type_name.strip.lstrip(':')) &&
                                       (INT_INFO.has_key?(pt) || pt.in?("Int", "Number", "Float", "Float32", "Float64"))
                                     end
                         end
                         true
                       else
                         NON_NUMERIC_STDLIB_TYPES.includes?(base)
                       end
      return unless is_non_numeric

      op_str = expr.op == CIR::PrimOp::Neq ? "!=" : "=="
      emit(
        RULE_SEMANTIC_CONTRACT,
        "medium",
        "NON_NUMERIC_ZERO_EQ",
        "#{fn.owner}##{fn.name}:zero_eq:#{expr.span.line}",
        fn,
        expr.span,
        "Comparison `#{op_str} 0` on non-numeric type `#{raw_t}` is always #{op_str == "!=" ? "true" : "false"}.",
        "Use `#{other.name || "expr"}.empty?` or `.size #{op_str} 0` if checking collection length.",
      )
    end

    private def check_empty_rescue(fn : CIR::Function, stmt : CIR::Stmt) : Nil
      rescued = (stmt.target || "").strip
      is_broad = rescued.empty? || rescued.split(',').any? { |t| t.strip.lstrip(':').in?("Exception", "StandardError") }
      return unless is_broad
      label = rescued.empty? ? "bare `rescue`" : "`rescue #{rescued}`"
      emit(
        RULE_EMPTY_RESCUE,
        "medium",
        "EMPTY_RESCUE",
        "#{fn.owner}##{fn.name}:empty_rescue:#{stmt.span.line}",
        fn,
        stmt.span,
        "Empty #{label} silently swallows exceptions without logging, re-raising, or returning a fallback.",
        "Rescue specific exception types and handle, log, or re-raise instead of swallowing all errors.",
      )
    end

    private def build_no_return_fns : Nil
      @no_return_fns.clear
      @mod.functions.each do |fn|
        if fn.return_type.in?("NoReturn", "::NoReturn")
          @no_return_fns << fn.id
        end
      end
    end

    private def expr_no_return?(fn : CIR::Function, e : CIR::Expr, vt : Hash(String, String)) : Bool
      return true if e.type_name.in?("NoReturn", "::NoReturn")
      return false unless e.kind == "call"
      return true if e.name.try(&.in?("exit", "abort", "raise"))
      callees = resolve_simple_callees(fn, e, vt)
      !callees.empty? && callees.all? { |c| @no_return_fns.includes?(c.id) }
    end

    private def log_receiver?(expr : CIR::Expr) : Bool
      rn = (expr.target.try(&.name) || "").lstrip(':')
      rt = expr.target.try(&.type_name) || ""
      LOG_RECEIVERS.includes?(rn) || rt.starts_with?("Log")
    end

    private def classify_blocking_call(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String)) : Tuple(String, String)?
      return nil if log_receiver?(expr)
      mname = expr.name || ""
      recv = expr.target
      recv_name = (recv.try(&.name) || "").lstrip(':')
      recv_type = recv ? resolve_operand_type(fn, recv, vt) : ""
      recv_base = recv_type.empty? || recv_type == "Unknown" ? "" : EscapeAnalyzer.base_type_name(recv_type)

      if recv_name == "File" || recv_type == "File.class" || recv_type == "::File.class"
        if BLOCKING_FILE_METHODS.includes?(mname)
          return {"File.#{mname}", "medium"}
        end
      end

      if mname == "yield" && recv_name == "Fiber"
        return {"Fiber.yield", "high"}
      end
      if mname == "send" && recv_type.includes?("Channel")
        return {"Channel#send", "high"}
      end
      if mname == "wait" && recv_type.includes?("WaitGroup")
        return {"WaitGroup#wait", "high"}
      end

      if BLOCKING_CALL_NAMES.includes?(mname)
        return nil if recv_base.in?("Hash", "Array", "Set", "Deque", "String")
        return {mname, "high"}
      end

      if BLOCKING_IO_METHODS.includes?(mname) && !recv_type.empty? && recv_type != "Unknown"
        return nil if recv_type.includes?("IO::Memory")
        if recv_type.includes?("Socket") || recv_type.includes?("HTTP::Client") || recv_type.includes?("OpenSSL::SSL")
          return {"#{recv_base}##{mname}", "high"}
        elsif recv_base.in?("File", "IO", "IO::FileDescriptor", "IO::Buffered") || recv_type.starts_with?("IO::")
          return {"#{recv_base}##{mname}", "medium"}
        end
      end

      nil
    end

    private def build_blocking_summaries : Nil
      @blocking_summaries.clear

      # Seed direct blocking/I/O calls at depth 0 (never crossing spawn).
      @mod.functions.each do |fn|
        vt = collect_var_types(fn)
        if direct = find_direct_blocking_in_stmts(fn, fn.body, vt)
          label, sev = direct
          @blocking_summaries[fn.id] = BlockingSummary.new(label, sev, 0, fn.id)
        end
      end

      # Propagate boundedly up to MAX_BLOCKING_DEPTH (cycle-safe by strict depth improvement).
      MAX_BLOCKING_DEPTH.times do
        changed = false
        @mod.functions.each do |fn|
          vt = collect_var_types(fn)
          if cand = find_transitive_blocking_in_stmts(fn, fn.body, vt)
            existing = @blocking_summaries[fn.id]?
            better = if ex = existing
                       cand.depth < ex.depth || (cand.depth == ex.depth && severity_rank(cand.severity) < severity_rank(ex.severity))
                     else
                       true
                     end
            if better && cand.depth <= MAX_BLOCKING_DEPTH
              @blocking_summaries[fn.id] = cand
              changed = true
            end
          end
        end
        break unless changed
      end
    end

    private def find_direct_blocking_in_stmts(fn : CIR::Function, stmts : Array(CIR::Stmt), vt : Hash(String, String)) : Tuple(String, String)?
      best : Tuple(String, String)? = nil
      stmts.each do |s|
        next if s.kind == "spawn"
        [s.cond, s.expr].each do |opt_e|
          if e = opt_e
            if found = find_direct_blocking_in_expr(fn, e, vt)
              return found if found[1] == "high"
              best ||= found
            end
          end
        end
        [s.body, s.else_body, s.ensure_body].each do |sub|
          if found = find_direct_blocking_in_stmts(fn, sub, vt)
            return found if found[1] == "high"
            best ||= found
          end
        end
      end
      best
    end

    private def find_direct_blocking_in_expr(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String)) : Tuple(String, String)?
      best : Tuple(String, String)? = nil
      if expr.kind == "call"
        return nil if expr.name == "spawn"
        if direct = classify_blocking_call(fn, expr, vt)
          return direct if direct[1] == "high"
          best = direct
        end
      end
      if tgt = expr.target
        if found = find_direct_blocking_in_expr(fn, tgt, vt)
          return found if found[1] == "high"
          best ||= found
        end
      end
      expr.args.each do |a|
        if found = find_direct_blocking_in_expr(fn, a, vt)
          return found if found[1] == "high"
          best ||= found
        end
      end
      if blk = expr.inlined_block
        if found = find_direct_blocking_in_stmts(fn, blk, vt)
          return found if found[1] == "high"
          best ||= found
        end
      end
      best
    end

    private def find_transitive_blocking_in_stmts(fn : CIR::Function, stmts : Array(CIR::Stmt), vt : Hash(String, String)) : BlockingSummary?
      best : BlockingSummary? = nil
      stmts.each do |s|
        next if s.kind == "spawn"
        [s.cond, s.expr].each do |opt_e|
          if e = opt_e
            if found = find_transitive_blocking_in_expr(fn, e, vt)
              best = pick_better_summary(best, found)
            end
          end
        end
        [s.body, s.else_body, s.ensure_body].each do |sub|
          if found = find_transitive_blocking_in_stmts(fn, sub, vt)
            best = pick_better_summary(best, found)
          end
        end
      end
      best
    end

    private def find_transitive_blocking_in_expr(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String)) : BlockingSummary?
      best : BlockingSummary? = nil
      if expr.kind == "call"
        return nil if expr.name == "spawn"
        unless log_receiver?(expr)
          if found = best_transitive_blocking_summary(fn, expr, vt)
            best = pick_better_summary(best, found)
          end
        end
      end
      if tgt = expr.target
        if found = find_transitive_blocking_in_expr(fn, tgt, vt)
          best = pick_better_summary(best, found)
        end
      end
      expr.args.each do |a|
        if found = find_transitive_blocking_in_expr(fn, a, vt)
          best = pick_better_summary(best, found)
        end
      end
      if blk = expr.inlined_block
        if found = find_transitive_blocking_in_stmts(fn, blk, vt)
          best = pick_better_summary(best, found)
        end
      end
      best
    end

    private def best_transitive_blocking_summary(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String)) : BlockingSummary?
      best : BlockingSummary? = nil
      resolve_simple_callees(fn, expr, vt).each do |callee|
        next if callee.id == fn.id
        if sum = @blocking_summaries[callee.id]?
          next_depth = sum.depth + 1
          next if next_depth > MAX_BLOCKING_DEPTH
          cand = BlockingSummary.new(sum.label, sum.severity, next_depth, callee.id)
          best = pick_better_summary(best, cand)
        end
      end
      best
    end

    private def pick_better_summary(current : BlockingSummary?, cand : BlockingSummary) : BlockingSummary
      return cand unless current
      if cand.depth < current.depth
        cand
      elsif cand.depth == current.depth && severity_rank(cand.severity) < severity_rank(current.severity)
        cand
      else
        current
      end
    end

    private def resolve_simple_callees(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String)) : Array(CIR::Function)
      mname = expr.name
      return [] of CIR::Function unless mname
      owners = [] of String
      if tgt = expr.target
        if tgt.name == "self"
          owners << fn.owner
        elsif tgt.kind == "const" && (cn = tgt.name)
          owners << cn.lstrip(':')
        else
          rt = resolve_operand_type(fn, tgt, vt)
          rt.split('|').each do |part|
            cleaned = part.strip.lstrip(':').rstrip('+')
            cleaned = cleaned.rchop(".class") if cleaned.ends_with?(".class")
            next if cleaned.empty? || cleaned == "Nil" || cleaned == "Unknown"
            owners << cleaned
          end
        end
      else
        owners << fn.owner
      end

      found = [] of CIR::Function
      seen = Set(String).new
      owners.uniq.each do |owner|
        candidates = @funcs_by_owner_name[{owner, mname}]?
        unless candidates
          if parents = @types_by_name[owner]?.try(&.parents)
            parents.each do |par|
              if pcands = @funcs_by_owner_name[{par, mname}]?
                candidates = pcands
                break
              end
            end
          end
        end
        next unless candidates
        narrowed = if candidates.size > 1
                     by_arity = candidates.select { |c| c.params.size == expr.args.size }
                     by_arity.empty? ? candidates : by_arity
                   else
                     candidates
                   end
        narrowed.each do |c|
          next if seen.includes?(c.id)
          seen << c.id
          found << c
        end
      end
      found
    end

    private def check_lock_without_ensure(fn : CIR::Function) : Nil
      lock_span : CIR::Span? = nil
      lock_name : String? = nil
      has_ensure_unlock = false

      scan_explicit_locks(fn.body, in_ensure: false) do |name, is_lock, span, in_ensure|
        if is_lock && lock_span.nil?
          lock_span = span
          lock_name = name
        elsif !is_lock && in_ensure
          has_ensure_unlock = true
        end
      end

      if (sp = lock_span) && (ln = lock_name) && !has_ensure_unlock
        emit(
          RULE_LOCK_NO_ENSURE,
          "high",
          "LOCK_WITHOUT_ENSURE_UNLOCK",
          "#{fn.owner}##{ln}",
          fn,
          sp,
          "Explicit `#{ln}.lock` has no matching `unlock` inside an `ensure` block; an exception will deadlock subsequent callers.",
          "Prefer `#{ln}.synchronize { ... }` (auto-unlocks on exception) or pair `lock` with `ensure #{ln}.unlock`.",
        )
      end
    end

    private def scan_explicit_locks(stmts : Array(CIR::Stmt), in_ensure : Bool, &blk : String, Bool, CIR::Span, Bool -> Nil) : Nil
      stmts.each do |s|
        if e = s.expr
          scan_expr_explicit_locks(e, in_ensure, &blk)
        end
        scan_explicit_locks(s.body, in_ensure, &blk)
        scan_explicit_locks(s.else_body, in_ensure, &blk)
        scan_explicit_locks(s.ensure_body, true, &blk)
      end
    end

    private def scan_expr_explicit_locks(expr : CIR::Expr, in_ensure : Bool, &blk : String, Bool, CIR::Span, Bool -> Nil) : Nil
      if expr.kind == "call" && expr.inlined_block.nil? && expr.args.empty? && (m = expr.name) && m.in?("lock", "unlock")
        if tgt = expr.target
          t = "#{tgt.type_name} #{tgt.name}"
          if t.includes?("Mutex") || t.includes?("RWLock") || t.includes?("lock")
            blk.call(tgt.name || "@lock", m == "lock", expr.span, in_ensure)
          end
        end
      end
      scan_expr_explicit_locks(expr.target.not_nil!, in_ensure, &blk) if expr.target
      expr.args.each { |a| scan_expr_explicit_locks(a, in_ensure, &blk) }
      scan_explicit_locks(expr.inlined_block.not_nil!, in_ensure, &blk) if expr.inlined_block
    end

    private def non_negative_stdlib_call?(expr : CIR::Expr) : Bool
      return false unless expr.kind == "call" && expr.name == "copy"
      obj = expr.target || return false
      tname = obj.type_name
      tlabel = (obj.name || "").lstrip(':')
      tname == "IO" || tname.starts_with?("IO::") || tname == "IO.class" || tlabel == "IO"
    end

    private def file_receiver?(expr : CIR::Expr) : Bool
      tname = expr.type_name
      tlabel = (expr.name || "").lstrip(':')
      tname == "File.class" || (expr.kind == "const" && tlabel == "File")
    end

    private def file_exists_predicate_key(expr : CIR::Expr) : String?
      return nil unless expr.kind == "call" && expr.name.try(&.in?("exists?", "file?")) && expr.args.size == 1
      tgt = expr.target || return nil
      return nil unless file_receiver?(tgt)
      expr_fact_key(expr.args[0])
    end

    private def file_delete_target_key(expr : CIR::Expr) : String?
      return nil unless expr.kind == "call" && expr.name.try(&.in?("delete", "unlink")) && expr.args.size == 1
      tgt = expr.target || return nil
      return nil unless file_receiver?(tgt)
      expr_fact_key(expr.args[0])
    end

    private def finite_numeric_bound?(expr : CIR::Expr) : Bool
      case expr.kind
      when "lit_int"
        true
      when "lit_float"
        raw = expr.value.try(&.to_s) || ""
        !raw.includes?("Infinity") && !raw.includes?("NaN")
      when "const"
        n = expr.name || ""
        (n.ends_with?("::MAX") || n.ends_with?("::MIN")) && !n.includes?("Float")
      else
        false
      end
    end

    private def apply_cond_facts(cond : CIR::Expr, facts : PathFacts, positive : Bool, vt : Hash(String, String) = {} of String => String) : Nil
      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolNot && (inner = cond.args.first?)
        apply_cond_facts(inner, facts, positive: !positive, vt: vt)
        return
      end

      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolAnd && cond.args.size == 2 && positive
        apply_cond_facts(cond.args[0], facts, positive: true, vt: vt)
        apply_cond_facts(cond.args[1], facts, positive: true, vt: vt)
        return
      end

      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolOr && cond.args.size == 2 && !positive
        apply_cond_facts(cond.args[0], facts, positive: false, vt: vt)
        apply_cond_facts(cond.args[1], facts, positive: false, vt: vt)
        return
      end

      if cond.kind == "block" && (blk = cond.inlined_block) && !blk.empty?
        blk.each do |s|
          if s.kind.in?("assign", "ivar_assign") && (t = s.target) && (e = s.expr)
            if host_expr?(e, vt, facts)
              facts.host_vars << t
            end
          end
        end
        if blk.size == 2
          first, last = blk[0], blk[1]
          if first.kind == "assign" && (t = first.target) && (rhs = first.expr) &&
             last.kind == "expr" && (le = last.expr) && le.kind == "var" && le.name == t
            apply_cond_facts(rhs, facts, positive: positive, vt: vt)
            return
          end
        end
        if last = blk.last
          if last.kind == "expr" && (le = last.expr)
            apply_cond_facts(le, facts, positive: positive, vt: vt)
          end
        end
        return
      end

      if cond.kind.in?("var", "ivar", "cvar") && (n = cond.name)
        facts.non_nil << n if positive
        facts.yielded_since_check.delete(n) if positive
        return
      end

      if cond.kind == "call" && (m = cond.name)
        if m == "nil?" && !positive
          if (tgt = cond.target) && (key = expr_fact_key(tgt))
            facts.non_nil << key
            facts.yielded_since_check.delete(key)
          end
        elsif m == "zero?" && !positive
          if recv_name = cond.target.try(&.name)
            facts.nonzero << recv_name
          end
        elsif m == "finite?" && positive
          if (tgt = cond.target) && (key = expr_fact_key(tgt))
            facts.float_not_nan << key
          end
        elsif m == "negative?" && !positive
          if (tgt = cond.target) && (key = expr_fact_key(tgt))
            facts.float_lower_bounded << key
          end
        elsif positive && (file_key = file_exists_predicate_key(cond))
          facts.checked_file_exists << file_key
        elsif cond.args.empty? && !m.in?("nil?", "zero?", "empty?", "finite?", "negative?") && positive
          if key = expr_fact_key(cond)
            facts.non_nil << key
            facts.yielded_since_check.delete(key)
          end
        end
        return
      end

      if cond.kind == "prim" && (op = cond.op)
        lhs = cond.target || cond.args[0]?
        rhs = cond.target ? cond.args[0]? : cond.args[1]?
        return unless lhs && rhs
        if op == CIR::PrimOp::UnionTagCheck
          if lhs_key = expr_fact_key(lhs) || lhs.name
            tag = rhs.value.try(&.as_s?) || ""
            if ((tag == "Nil" || tag == "::Nil") && !positive) || (!tag.empty? && tag != "Nil" && tag != "::Nil" && positive)
              facts.non_nil << lhs_key
              facts.yielded_since_check.delete(lhs_key)
            end
          end
          return
        end
        if (lhs_key = expr_fact_key(lhs)) && finite_numeric_bound?(rhs)
          if op.in?(CIR::PrimOp::Lt, CIR::PrimOp::Lte)
            if positive
              facts.float_not_nan << lhs_key
              facts.float_upper_bounded << lhs_key
            else
              facts.float_lower_bounded << lhs_key
            end
          elsif op.in?(CIR::PrimOp::Gt, CIR::PrimOp::Gte)
            if positive
              facts.float_not_nan << lhs_key
              facts.float_lower_bounded << lhs_key
            else
              facts.float_upper_bounded << lhs_key
            end
          end
        elsif (rhs_key = expr_fact_key(rhs)) && finite_numeric_bound?(lhs)
          if op.in?(CIR::PrimOp::Gt, CIR::PrimOp::Gte)
            if positive
              facts.float_not_nan << rhs_key
              facts.float_upper_bounded << rhs_key
            else
              facts.float_lower_bounded << rhs_key
            end
          elsif op.in?(CIR::PrimOp::Lt, CIR::PrimOp::Lte)
            if positive
              facts.float_not_nan << rhs_key
              facts.float_lower_bounded << rhs_key
            else
              facts.float_upper_bounded << rhs_key
            end
          end
        end
        if op == CIR::PrimOp::Eq && !positive && host_expr?(lhs, vt, facts) && rhs.kind == "lit_string"
          if lit = rhs.value.try(&.as_s?)
            facts.eq_guarded_hosts << lit.downcase
          end
        end
        lhs_val = parse_bigint_bound(lhs)
        rhs_val = parse_bigint_bound(rhs)
        if lhs_val && !rhs_val
          flipped_op = case op
                       when CIR::PrimOp::Lt  then CIR::PrimOp::Gt
                       when CIR::PrimOp::Lte then CIR::PrimOp::Gte
                       when CIR::PrimOp::Gt  then CIR::PrimOp::Lt
                       when CIR::PrimOp::Gte then CIR::PrimOp::Lte
                       else                       op
                       end
          apply_range_cmp_facts(rhs, flipped_op, lhs_val, vt, facts, positive)
        elsif rhs_val
          apply_range_cmp_facts(lhs, op, rhs_val, vt, facts, positive)
        end
      end
    end

    private def apply_range_cmp_facts(
      target : CIR::Expr,
      op : CIR::PrimOp,
      bound : BigInt,
      vt : Hash(String, String),
      facts : PathFacts,
      positive : Bool,
    ) : Nil
      key = expr_fact_key(target) || target.name
      return unless key

      if op == CIR::PrimOp::Neq && positive && target.name && bound == 0
        facts.nonzero << target.name.not_nil!
      elsif op == CIR::PrimOp::Eq && !positive && target.name && bound == 0
        facts.nonzero << target.name.not_nil!
      end

      target_bounds = BugHunter.type_bounds(resolve_operand_type_simple(target, vt))
      is_size_call = target.kind == "call" && target.name.try(&.in?("size", "bytesize")) && target.args.empty?
      cur_lo = facts.ranges[key]?.try(&.[0]) || target_bounds.try(&.[0]) || (is_size_call ? BigInt.new(0) : BigInt.new(Int128::MIN))
      cur_hi = facts.ranges[key]?.try(&.[1]) || target_bounds.try(&.[1]) || BigInt.new(Int128::MAX)

      case {op, positive}
      when {CIR::PrimOp::Gt, true}, {CIR::PrimOp::Lte, false}
        facts.nonzero << target.name.not_nil! if target.name && bound >= 0
        facts.non_negative << target.name.not_nil! if target.name && bound >= -1
        new_lo = bound + 1
        facts.ranges[key] = {new_lo > cur_lo ? new_lo : cur_lo, cur_hi}
      when {CIR::PrimOp::Gte, true}, {CIR::PrimOp::Lt, false}
        facts.nonzero << target.name.not_nil! if target.name && bound > 0
        facts.non_negative << target.name.not_nil! if target.name && bound >= 0
        facts.ranges[key] = {bound > cur_lo ? bound : cur_lo, cur_hi}
      when {CIR::PrimOp::Lt, true}, {CIR::PrimOp::Gte, false}
        facts.nonzero << target.name.not_nil! if target.name && bound <= 0
        new_hi = bound - 1
        facts.ranges[key] = {cur_lo, new_hi < cur_hi ? new_hi : cur_hi}
      when {CIR::PrimOp::Lte, true}, {CIR::PrimOp::Gt, false}
        facts.nonzero << target.name.not_nil! if target.name && bound < 0
        facts.ranges[key] = {cur_lo, bound < cur_hi ? bound : cur_hi}
      when {CIR::PrimOp::Eq, true}
        facts.nonzero << target.name.not_nil! if target.name && bound != 0
        facts.non_negative << target.name.not_nil! if target.name && bound >= 0
        facts.ranges[key] = {bound, bound}
      end
    end

    private def collect_to_int_targets(stmts : Array(CIR::Stmt)) : Set(String)
      targets = Set(String).new
      scan_to_int_stmts(stmts, targets)
      targets
    end

    private def scan_to_int_stmts(stmts : Array(CIR::Stmt), targets : Set(String)) : Nil
      stmts.each do |s|
        scan_to_int_expr(s.cond.not_nil!, targets) if s.cond
        scan_to_int_expr(s.expr.not_nil!, targets) if s.expr
        scan_to_int_stmts(s.body, targets)
        scan_to_int_stmts(s.else_body, targets)
        scan_to_int_stmts(s.ensure_body, targets)
      end
    end

    private def scan_to_int_expr(expr : CIR::Expr, targets : Set(String)) : Nil
      if (expr.kind == "call" || expr.kind == "prim") && (m = expr.name) && TO_INT_METHODS.includes?(m)
        if recv = expr.target || (expr.kind == "prim" ? expr.args.first? : nil)
          if key = expr_fact_key(recv)
            targets << key
          end
        end
      end
      scan_to_int_expr(expr.target.not_nil!, targets) if expr.target
      expr.args.each { |a| scan_to_int_expr(a, targets) }
      scan_to_int_stmts(expr.inlined_block.not_nil!, targets) if expr.inlined_block
    end

    private def nilable_type?(t : String) : Bool
      t.ends_with?('?') || t.includes?("Nil")
    end

    private def collect_var_types(fn : CIR::Function) : Hash(String, String)
      vt = {} of String => String
      if td = @types_by_name[fn.owner]?
        td.fields.each do |f|
          next if f.type_name.empty? || f.type_name == "Unknown"
          vt["@#{f.name.lstrip('@')}"] = f.type_name
        end
        td.class_fields.try &.each do |f|
          next if f.type_name.empty? || f.type_name == "Unknown"
          vt[f.name] = f.type_name
        end
      end
      fn.params.each { |p| vt[p.name] = p.type_name unless p.type_name.empty? || p.type_name == "Unknown" }
      scan_vt(fn.body, vt)
      vt
    end

    private def scan_vt(stmts : Array(CIR::Stmt), vt : Hash(String, String)) : Nil
      stmts.each do |s|
        if (t = s.target) && (e = s.expr) && !e.type_name.empty? && e.type_name != "Unknown"
          vt[t] ||= e.type_name
        end
        scan_vt_expr(s.cond.not_nil!, vt) if s.cond
        scan_vt_expr(s.expr.not_nil!, vt) if s.expr
        scan_vt(s.body, vt)
        scan_vt(s.else_body, vt)
        scan_vt(s.ensure_body, vt)
      end
    end

    private def scan_vt_expr(e : CIR::Expr, vt : Hash(String, String)) : Nil
      scan_vt_expr(e.target.not_nil!, vt) if e.target
      e.args.each { |a| scan_vt_expr(a, vt) }
      scan_vt(e.inlined_block.not_nil!, vt) if e.inlined_block
    end
  end
end
