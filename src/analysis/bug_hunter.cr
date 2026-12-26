require "digest/sha256"
require "json"
require "../cir"
require "./execution_context_analyzer"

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

  # General CIR static bug hunter covering BUG001-BUG006 with dominating
  # path-guard tracking and Tricorder-style state-root clustering.
  class BugHunter
    RULE_DIV_BY_ZERO      = "BUG001"
    RULE_NOT_NIL          = "BUG002"
    RULE_NARROWING_CAST   = "BUG003"
    RULE_BLOCKING_IN_LOCK = "BUG004"
    RULE_LOCK_NO_ENSURE   = "BUG005"
    RULE_FS_TOCTOU        = "BUG006"

    BLOCKING_CALL_NAMES = Set{
      "sleep", "receive", "receive?", "gets", "read_line", "connect",
    }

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

    private struct PathFacts
      property nonzero : Set(String)
      property non_nil : Set(String)
      property bounded : Set(String)
      property yielded_since_check : Set(String)
      property non_negative : Set(String)
      property float_not_nan : Set(String)
      property float_lower_bounded : Set(String)
      property float_upper_bounded : Set(String)
      property checked_file_exists : Set(String)

      def initialize(
        @nonzero = Set(String).new,
        @non_nil = Set(String).new,
        @bounded = Set(String).new,
        @yielded_since_check = Set(String).new,
        @non_negative = Set(String).new,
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
          @yielded_since_check.dup,
          @non_negative.dup,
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
        @yielded_since_check = other.yielded_since_check
        @non_negative = other.non_negative
        @float_not_nan = other.float_not_nan
        @float_lower_bounded = other.float_lower_bounded
        @float_upper_bounded = other.float_upper_bounded
        @checked_file_exists = other.checked_file_exists
      end

      def intersect_from(a : PathFacts, b : PathFacts) : Nil
        @nonzero = a.nonzero & b.nonzero
        @non_nil = a.non_nil & b.non_nil
        @bounded = a.bounded & b.bounded
        @non_negative = a.non_negative & b.non_negative
        @float_not_nan = a.float_not_nan & b.float_not_nan
        @float_lower_bounded = a.float_lower_bounded & b.float_lower_bounded
        @float_upper_bounded = a.float_upper_bounded & b.float_upper_bounded
        @checked_file_exists = a.checked_file_exists & b.checked_file_exists
      end

      def invalidate(target : String) : Nil
        prefix = "#{target}."
        {@non_negative, @float_not_nan, @float_lower_bounded, @float_upper_bounded, @checked_file_exists}.each do |set|
          set.reject! { |k| k == target || k.starts_with?(prefix) }
        end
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
      @mod.types.each { |td| @types_by_name[td.name] = td }
      @mod.functions.each do |fn|
        (@funcs_by_owner_name[{fn.owner, fn.name}] ||= [] of CIR::Function) << fn
      end
    end

    def hunt : Array(BugFinding)
      @raw.clear
      exec_ctx = ExecutionContextAnalyzer.new(@mod).analyze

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
        end
        walk_stmts(fn, fn.body, vt, facts, active_lock: nil, exec_ctx: exec_ctx)

        if rule_enabled?(RULE_LOCK_NO_ENSURE)
          check_lock_without_ensure(fn)
        end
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
        sorted = group.sort_by { |f| {f.file, f.line, f.method} }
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
              facts.intersect_from(then_facts, else_facts)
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
            return true if e.kind == "call" && e.name.try(&.in?("exit", "abort", "raise"))
            next
          end
        when "assign", "ivar_assign"
          if e = s.expr
            walk_expr(fn, e, vt, facts, active_lock, exec_ctx)
            if t = s.target
              facts.invalidate(t)
              if !t.starts_with?('@') && !t.starts_with?('$') && non_negative_stdlib_call?(e)
                facts.non_negative << t
              end
              if e.kind.in?("lit_int", "lit_string", "lit_bool") || (e.kind == "call" && e.name == "new")
                facts.non_nil << t
                facts.yielded_since_check.delete(t)
                if (v = parse_int_lit(e)) && v != 0
                  facts.nonzero << t
                end
              elsif e.kind == "lit_nil"
                facts.non_nil.delete(t)
              elsif !nilable_type?(e.type_name) && !e.type_name.empty? && e.type_name != "Unknown"
                facts.non_nil << t
                facts.yielded_since_check.delete(t)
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
        recv_name = expr.target.try(&.name) || ""
        recv_type = expr.target.try(&.type_name) || ""
        unless LOG_RECEIVERS.includes?(recv_name)
          is_blocking = BLOCKING_CALL_NAMES.includes?(mname) ||
                        (mname == "yield" && recv_name == "Fiber") ||
                        (mname == "send" && recv_type.includes?("Channel")) ||
                        (mname == "wait" && recv_type.includes?("WaitGroup")) ||
                        (mname.in?("read", "write") && (recv_type.includes?("Socket") || recv_type.includes?("HTTP::Client")))
          if is_blocking
            facts.yielded_since_check.concat(facts.non_nil.select(&.starts_with?('@')))
            if active_lock
              emit(
                RULE_BLOCKING_IN_LOCK,
                "high",
                "BLOCKING_CALL_UNDER_LOCK",
                "#{fn.owner}##{active_lock}",
                fn,
                expr.span,
                "Blocking/yielding call `#{mname}` executed while holding lock `#{active_lock}`.",
                "Move `#{mname}` outside `#{active_lock}.synchronize` (snapshot state under the lock, do I/O/channel ops after unlocking).",
              )
            end
          end
        end
      end

      walk_expr(fn, expr.target.not_nil!, vt, facts, active_lock, exec_ctx) if expr.target
      expr.args.each { |a| walk_expr(fn, a, vt, facts, active_lock, exec_ctx) }
      walk_stmts(fn, expr.inlined_block.not_nil!, vt, facts.dup, active_lock, exec_ctx) if expr.inlined_block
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
      name = src.name
      # Mirror PathEnv's IO.copy(...) >= 0 contract: non-narrowing signed->unsigned casts are safe.
      if src_w <= dst_w && src_s && !dst_s
        return if non_negative_stdlib_call?(src)
        return if name && facts.non_negative.includes?(name)
      end
      return if name && facts.bounded.includes?(name)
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

    private def apply_cond_facts(cond : CIR::Expr, facts : PathFacts, positive : Bool) : Nil
      if cond.kind == "block" && (blk = cond.inlined_block) && blk.size == 2
        first, last = blk[0], blk[1]
        if first.kind == "assign" && (t = first.target) && (rhs = first.expr) &&
           last.kind == "expr" && (le = last.expr) && le.kind == "var" && le.name == t
          apply_cond_facts(rhs, facts, positive: positive)
          return
        end
      end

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
        rhs_val = parse_int_lit(rhs)
        if op == CIR::PrimOp::Neq && positive && lhs.name && rhs_val == 0
          facts.nonzero << lhs.name.not_nil!
        elsif op == CIR::PrimOp::Eq && !positive && lhs.name && rhs_val == 0
          facts.nonzero << lhs.name.not_nil!
        elsif op.in?(CIR::PrimOp::Gt, CIR::PrimOp::Gte) && positive && lhs.name && rhs_val
          facts.nonzero << lhs.name.not_nil! if rhs_val > 0 || (op == CIR::PrimOp::Gt && rhs_val == 0)
          facts.bounded << lhs.name.not_nil!
        elsif op.in?(CIR::PrimOp::Lt, CIR::PrimOp::Lte) && !positive && lhs.name && rhs_val
          facts.nonzero << lhs.name.not_nil! if rhs_val > 0 || (op == CIR::PrimOp::Lte && rhs_val == 0)
          facts.bounded << lhs.name.not_nil!
        elsif op.in?(CIR::PrimOp::Lt, CIR::PrimOp::Lte) && positive && lhs.name
          if rhs_val && rhs_val < 0
            facts.nonzero << lhs.name.not_nil!
          end
          facts.bounded << lhs.name.not_nil!
        end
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
