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

  # General CIR static bug hunter covering BUG001-BUG005 with dominating
  # path-guard tracking and Tricorder-style state-root clustering.
  class BugHunter
    RULE_DIV_BY_ZERO      = "BUG001"
    RULE_NOT_NIL          = "BUG002"
    RULE_NARROWING_CAST   = "BUG003"
    RULE_BLOCKING_IN_LOCK = "BUG004"
    RULE_LOCK_NO_ENSURE   = "BUG005"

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

    private struct PathFacts
      property nonzero : Set(String)
      property non_nil : Set(String)
      property bounded : Set(String)
      property yielded_since_check : Set(String)

      def initialize(
        @nonzero = Set(String).new,
        @non_nil = Set(String).new,
        @bounded = Set(String).new,
        @yielded_since_check = Set(String).new,
      )
      end

      def dup : PathFacts
        PathFacts.new(@nonzero.dup, @non_nil.dup, @bounded.dup, @yielded_since_check.dup)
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
              facts.nonzero = else_facts.nonzero
              facts.non_nil = else_facts.non_nil
              facts.bounded = else_facts.bounded
              facts.yielded_since_check = else_facts.yielded_since_check
            elsif else_exits && !then_exits
              facts.nonzero = then_facts.nonzero
              facts.non_nil = then_facts.non_nil
              facts.bounded = then_facts.bounded
              facts.yielded_since_check = then_facts.yielded_since_check
            elsif !then_exits && !else_exits
              facts.nonzero = then_facts.nonzero & else_facts.nonzero
              facts.non_nil = then_facts.non_nil & else_facts.non_nil
              facts.bounded = then_facts.bounded & else_facts.bounded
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
        mname = expr.name || ""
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
      src_t = src.type_name.empty? || src.type_name == "Unknown" ? (src.name ? vt[src.name]? || "" : "") : src.type_name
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

    private def apply_cond_facts(cond : CIR::Expr, facts : PathFacts, positive : Bool) : Nil
      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolNot && (inner = cond.args.first?)
        apply_cond_facts(inner, facts, positive: !positive)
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
