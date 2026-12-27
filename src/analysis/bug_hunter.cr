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

  # General CIR static bug hunter covering BUG001-BUG005 and BUG010-BUG013 with
  # dominating path-guard tracking and Tricorder-style state-root clustering.
  class BugHunter
    RULE_DIV_BY_ZERO       = "BUG001"
    RULE_NOT_NIL           = "BUG002"
    RULE_NARROWING_CAST    = "BUG003"
    RULE_BLOCKING_IN_LOCK  = "BUG004"
    RULE_LOCK_NO_ENSURE    = "BUG005"
    RULE_RESOURCE_LEAK     = "BUG010"
    RULE_TOCTOU            = "BUG011"
    RULE_COLLECTION_SAFETY = "BUG012"
    RULE_LOCK_ESCAPE       = "BUG013"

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
      property upper_bounds : Hash(String, Int64)
      property yielded_since_check : Set(String)

      def initialize(
        @nonzero = Set(String).new,
        @non_nil = Set(String).new,
        @bounded = Set(String).new,
        @non_negative = Set(String).new,
        @upper_bounds = {} of String => Int64,
        @yielded_since_check = Set(String).new,
      )
      end

      def dup : PathFacts
        PathFacts.new(
          @nonzero.dup,
          @non_nil.dup,
          @bounded.dup,
          @non_negative.dup,
          @upper_bounds.dup,
          @yielded_since_check.dup,
        )
      end

      def copy_from(other : PathFacts) : Nil
        @nonzero = other.nonzero
        @non_nil = other.non_nil
        @bounded = other.bounded
        @non_negative = other.non_negative
        @upper_bounds = other.upper_bounds
        @yielded_since_check = other.yielded_since_check
      end

      def intersect_with(other : PathFacts) : Nil
        @nonzero = @nonzero & other.nonzero
        @non_nil = @non_nil & other.non_nil
        @bounded = @bounded & other.bounded
        @non_negative = @non_negative & other.non_negative
        merged_ub = {} of String => Int64
        @upper_bounds.each do |k, v|
          if ov = other.upper_bounds[k]?
            merged_ub[k] = v >= ov ? v : ov
          end
        end
        @upper_bounds = merged_ub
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
                       rule_enabled?(RULE_LOCK_NO_ENSURE)

      if run_core_rules
        build_no_return_fns
        build_blocking_summaries

        @mod.functions.each do |fn|
          next if fn.id == "<main>" && fn.body.empty?
          next if skip_file?(fn.span.file)
          if !@library_mode && exec_ctx.has_closed_world_main && !exec_ctx.live_fns.includes?(fn.id)
            next
          end

          vt = collect_var_types(fn)
          facts = PathFacts.new
          # Parameters typed without Nil are already non-nil.
          fn.params.each do |p|
            facts.non_nil << p.name unless nilable_type?(p.type_name)
            if info = INT_INFO[p.type_name]?
              facts.non_negative << p.name unless info[1]
            end
          end
          walk_stmts(fn, fn.body, vt, facts, active_lock: nil, exec_ctx: exec_ctx)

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
    ) : Bool
      stmts.each do |s|
        case s.kind
        when "sync"
          lock = s.lock_name || "@lock"
          walk_stmts(fn, s.body, vt, facts.dup, active_lock: lock, exec_ctx: exec_ctx)
          next
        when "spawn"
          walk_expr(fn, s.expr.not_nil!, vt, facts, active_lock: nil, exec_ctx: exec_ctx) if s.expr
          walk_stmts(fn, s.body, vt, facts.dup, active_lock: nil, exec_ctx: exec_ctx)
          next
        when "if"
          if cond = s.cond
            walk_expr(fn, cond, vt, facts, active_lock, exec_ctx)
            then_facts = facts.dup
            else_facts = facts.dup
            apply_cond_facts(cond, then_facts, positive: true)
            apply_cond_facts(cond, else_facts, positive: false)
            then_exits = walk_stmts(fn, s.body, vt, then_facts, active_lock, exec_ctx)
            else_exits = walk_stmts(fn, s.else_body, vt, else_facts, active_lock, exec_ctx)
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
        when "return", "raise", "break"
          walk_expr(fn, s.expr.not_nil!, vt, facts, active_lock, exec_ctx) if s.expr
          return true
        when "expr"
          if e = s.expr
            walk_expr(fn, e, vt, facts, active_lock, exec_ctx)
            return true if expr_no_return?(fn, e, vt)
            next
          end
        when "assign", "ivar_assign"
          if e = s.expr
            walk_expr(fn, e, vt, facts, active_lock, exec_ctx)
            if t = s.target
              facts.non_negative.delete(t)
              facts.upper_bounds.delete(t)
              if e.kind.in?("lit_int", "lit_string", "lit_bool") || (e.kind == "call" && e.name == "new")
                facts.non_nil << t
                facts.yielded_since_check.delete(t)
                if v = parse_int_lit(e)
                  facts.nonzero << t if v != 0
                  if v >= 0
                    facts.non_negative << t
                    facts.upper_bounds[t] = v
                  end
                end
              elsif e.kind == "lit_nil"
                facts.non_nil.delete(t)
              elsif !nilable_type?(e.type_name) && !e.type_name.empty? && e.type_name != "Unknown"
                facts.non_nil << t
                facts.yielded_since_check.delete(t)
              end
              if non_negative_expr?(e, vt, facts)
                facts.non_negative << t
              end
              if ub = expr_nonneg_upper_bound(e, vt, facts)
                facts.non_negative << t
                facts.upper_bounds[t] = ub
              end
            end
          end
          next
        when "yield"
          facts.yielded_since_check.concat(facts.non_nil.select(&.starts_with?('@')))
          next
        end

        walk_expr(fn, s.cond.not_nil!, vt, facts, active_lock, exec_ctx) if s.cond
        walk_expr(fn, s.expr.not_nil!, vt, facts, active_lock, exec_ctx) if s.expr
        walk_stmts(fn, s.body, vt, facts.dup, active_lock, exec_ctx)
        walk_stmts(fn, s.else_body, vt, facts.dup, active_lock, exec_ctx)
        walk_stmts(fn, s.ensure_body, vt, facts.dup, active_lock, exec_ctx)
      end
      false
    end

    private def walk_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      facts : PathFacts,
      active_lock : String?,
      exec_ctx : ExecutionContextResult,
    ) : Nil
      if expr.kind == "if"
        if cond = expr.target
          walk_expr(fn, cond, vt, facts, active_lock, exec_ctx)
          then_facts = facts.dup
          else_facts = facts.dup
          apply_cond_facts(cond, then_facts, positive: true)
          apply_cond_facts(cond, else_facts, positive: false)
          if then_expr = expr.args[0]?
            walk_expr(fn, then_expr, vt, then_facts, active_lock, exec_ctx)
          end
          if else_expr = expr.args[1]?
            walk_expr(fn, else_expr, vt, else_facts, active_lock, exec_ctx)
          end
          return
        end
      end

      if expr.kind == "prim" && expr.op == CIR::PrimOp::BoolOr && expr.args.size == 2
        walk_expr(fn, expr.args[0], vt, facts, active_lock, exec_ctx)
        rhs_facts = facts.dup
        apply_cond_facts(expr.args[0], rhs_facts, positive: false)
        walk_expr(fn, expr.args[1], vt, rhs_facts, active_lock, exec_ctx)
        return
      end

      if expr.kind == "prim" && expr.op == CIR::PrimOp::BoolAnd && expr.args.size == 2
        walk_expr(fn, expr.args[0], vt, facts, active_lock, exec_ctx)
        rhs_facts = facts.dup
        apply_cond_facts(expr.args[0], rhs_facts, positive: true)
        walk_expr(fn, expr.args[1], vt, rhs_facts, active_lock, exec_ctx)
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
          end
        end
      elsif expr.kind == "call"
        mname = expr.name || ""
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
      end

      is_spawn = expr.kind == "call" && expr.name == "spawn"
      walk_expr(fn, expr.target.not_nil!, vt, facts, active_lock, exec_ctx) if expr.target
      expr.args.each { |a| walk_expr(fn, a, vt, facts, is_spawn ? nil : active_lock, exec_ctx) }
      walk_stmts(fn, expr.inlined_block.not_nil!, vt, facts.dup, is_spawn ? nil : active_lock, exec_ctx) if expr.inlined_block
    end

    CAST_TARGET_TYPES = {
      "to_i8"   => "Int8",
      "to_i16"  => "Int16",
      "to_i32"  => "Int32",
      "to_i64"  => "Int64",
      "to_i128" => "Int128",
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
      src_info = INT_INFO[src_t]?
      dst_info = INT_INFO[dst_t]?
      return unless src_info && dst_info
      src_w, src_s = src_info
      dst_w, dst_s = dst_info
      narrowing = src_w > dst_w || (src_s && !dst_s)
      return unless narrowing
      name = src.name
      return if name && facts.bounded.includes?(name)
      # Pure signed-to-unsigned cast (same or wider bit width) is safe when guaranteed >= 0.
      if src_w <= dst_w && src_s && !dst_s && non_negative_expr?(src, vt, facts)
        return
      end
      # Skip casts whose operand is provably masked, shifted, clamped, or tracked within dst_t bounds.
      return if expr_fits_int_type?(src, src_t, dst_t, vt, facts)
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
        if lo = parse_int_bound(expr.args[0], is_max: false)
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

    private def expr_nonneg_upper_bound(expr : CIR::Expr, vt : Hash(String, String), facts : PathFacts) : Int64?
      if v = parse_int_lit(expr)
        return v >= 0 ? v : nil
      end
      if expr.kind == "prim" && expr.op == CIR::PrimOp::BitAnd
        lhs = expr.target || expr.args[0]?
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        if lv = lhs.try { |e| parse_int_lit(e) }
          return lv if lv >= 0
        end
        if rv = rhs.try { |e| parse_int_lit(e) }
          return rv if rv >= 0
        end
      end
      if expr.kind == "prim" && expr.op == CIR::PrimOp::CrystalShr
        lhs = expr.target || expr.args[0]?
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        if lhs && rhs && (sh = parse_int_lit(rhs)) && sh >= 0
          lt = lhs.type_name.empty? || lhs.type_name == "Unknown" ? (lhs.name ? vt[lhs.name]? || "" : "") : lhs.type_name
          if info = INT_INFO[lt]?
            src_w, src_s = info
            if !src_s && src_w <= 64 && sh < src_w
              rem = src_w - sh.to_i32
              if rem < 63
                return (1_i64 << rem) - 1_i64
              end
            end
          end
        end
      end
      if expr.kind == "call" && expr.name == "clamp" && expr.args.size == 2
        lo = parse_int_bound(expr.args[0], is_max: false)
        hi = parse_int_bound(expr.args[1], is_max: true)
        if lo && hi && lo >= 0 && hi >= lo
          return hi.to_i64 if hi <= Int64::MAX
        end
      end
      if (n = expr.name) && facts.non_negative.includes?(n)
        return facts.upper_bounds[n]?
      end
      nil
    end

    private def expr_fits_int_type?(src : CIR::Expr, src_t : String, dst_t : String, vt : Hash(String, String), facts : PathFacts) : Bool
      dst_info = INT_INFO[dst_t]?
      return false unless dst_info
      dst_w, dst_s = dst_info

      if src.kind == "call" && src.name == "clamp" && src.args.size == 2
        lo = parse_int_bound(src.args[0], is_max: false)
        hi = parse_int_bound(src.args[1], is_max: true)
        if lo && hi
          return true if int_bounds_fit?(lo, hi, dst_w, dst_s)
        end
        return false
      end

      if ub = expr_nonneg_upper_bound(src, vt, facts)
        return true if int_bounds_fit?(0_i128, ub.to_i128, dst_w, dst_s)
      end

      if src.kind == "prim" && src.op == CIR::PrimOp::BitAnd
        lhs = src.target || src.args[0]?
        rhs = src.target ? src.args[0]? : src.args[1]?
        if (lv = lhs.try { |e| parse_int_lit(e) }) && lv >= 0
          return true if int_bounds_fit?(0_i128, lv.to_i128, dst_w, dst_s)
        end
        if (rv = rhs.try { |e| parse_int_lit(e) }) && rv >= 0
          return true if int_bounds_fit?(0_i128, rv.to_i128, dst_w, dst_s)
        end
      end

      if src.kind == "prim" && src.op == CIR::PrimOp::CrystalShr
        lhs = src.target || src.args[0]?
        rhs = src.target ? src.args[0]? : src.args[1]?
        if lhs && rhs && (sh = parse_int_lit(rhs)) && sh >= 0
          if info = INT_INFO[src_t]?
            src_w, src_s = info
            if !src_s && sh < src_w
              rem = src_w - sh.to_i32
              return true if (!dst_s && rem <= dst_w) || (dst_s && rem < dst_w)
            end
          end
        end
      end

      false
    end

    private def int_bounds_fit?(lo : Int128, hi : Int128, dst_w : Int32, dst_s : Bool) : Bool
      return false if lo > hi
      if dst_s
        return true if dst_w >= 128
        dmin = -(1_i128 << (dst_w - 1))
        dmax = (1_i128 << (dst_w - 1)) - 1_i128
        lo >= dmin && hi <= dmax
      else
        return false if lo < 0
        return true if dst_w >= 128
        dmax = (1_i128 << dst_w) - 1_i128
        hi <= dmax
      end
    end

    private def parse_int_bound(expr : CIR::Expr, is_max : Bool) : Int128?
      if v = parse_int_lit(expr)
        return v.to_i128
      end
      if expr.kind == "const" && (name = expr.name)
        if is_max && name.ends_with?("::MAX")
          tname = name.rchop("::MAX").lstrip(':')
          if info = INT_INFO[tname]?
            w, s = info
            return nil if w >= 128
            return s ? ((1_i128 << (w - 1)) - 1_i128) : ((1_i128 << w) - 1_i128)
          end
        elsif !is_max && name.ends_with?("::MIN")
          tname = name.rchop("::MIN").lstrip(':')
          if info = INT_INFO[tname]?
            w, s = info
            return 0_i128 unless s
            return nil if w >= 128
            return -(1_i128 << (w - 1))
          end
        end
      end
      nil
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

    private def apply_cond_facts(cond : CIR::Expr, facts : PathFacts, positive : Bool) : Nil
      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolNot && (inner = cond.args.first?)
        apply_cond_facts(inner, facts, positive: !positive)
        return
      end

      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolAnd && positive && cond.args.size == 2
        apply_cond_facts(cond.args[0], facts, positive: true)
        apply_cond_facts(cond.args[1], facts, positive: true)
        return
      end

      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolOr && !positive && cond.args.size == 2
        apply_cond_facts(cond.args[0], facts, positive: false)
        apply_cond_facts(cond.args[1], facts, positive: false)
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
        elsif cond.args.empty? && !m.in?("nil?", "zero?", "empty?") && positive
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
        rhs_val = parse_int_lit(rhs)
        lhs_val = parse_int_lit(lhs)
        if lhs.name.nil? && lhs_val && rhs.name
          # Handle flipped comparisons like `0 <= x`, `0 < x`, `65535 >= x`.
          flipped_op = case op
                       when CIR::PrimOp::Lt  then CIR::PrimOp::Gt
                       when CIR::PrimOp::Lte then CIR::PrimOp::Gte
                       when CIR::PrimOp::Gt  then CIR::PrimOp::Lt
                       when CIR::PrimOp::Gte then CIR::PrimOp::Lte
                       else                       op
                       end
          apply_cmp_facts(rhs.name.not_nil!, flipped_op, lhs_val, rhs_is_const_bound: false, facts: facts, positive: positive)
        elsif ln = lhs.name
          rhs_is_const_bound = rhs.kind == "const" && (rhs.name.try { |rn| rn.ends_with?("::MAX") || rn.ends_with?("::MIN") } || false)
          apply_cmp_facts(ln, op, rhs_val, rhs_is_const_bound: rhs_is_const_bound, facts: facts, positive: positive)
        end
      end
    end

    private def apply_cmp_facts(
      var_name : String,
      op : CIR::PrimOp,
      rhs_val : Int64?,
      rhs_is_const_bound : Bool,
      facts : PathFacts,
      positive : Bool,
    ) : Nil
      if op == CIR::PrimOp::Neq && positive && rhs_val == 0
        facts.nonzero << var_name
      elsif op == CIR::PrimOp::Eq && !positive && rhs_val == 0
        facts.nonzero << var_name
      elsif op.in?(CIR::PrimOp::Gt, CIR::PrimOp::Gte) && positive && (rhs_val || rhs_is_const_bound)
        if rhs_val
          facts.nonzero << var_name if rhs_val > 0 || (op == CIR::PrimOp::Gt && rhs_val == 0)
          facts.non_negative << var_name if rhs_val >= 0
        end
        facts.bounded << var_name
      elsif op.in?(CIR::PrimOp::Lt, CIR::PrimOp::Lte) && !positive && (rhs_val || rhs_is_const_bound)
        if rhs_val
          facts.nonzero << var_name if rhs_val > 0 || (op == CIR::PrimOp::Lte && rhs_val == 0)
          facts.non_negative << var_name if rhs_val >= 0
        end
        facts.bounded << var_name
      elsif op.in?(CIR::PrimOp::Lt, CIR::PrimOp::Lte) && positive
        if rhs_val && rhs_val < 0
          facts.nonzero << var_name
        end
        facts.bounded << var_name
      end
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
