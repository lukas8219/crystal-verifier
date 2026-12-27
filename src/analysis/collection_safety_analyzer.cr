require "digest/sha256"
require "../cir"
require "./bug_hunter"
require "./execution_context_analyzer"

module CrystalVerifier::Analysis
  # General CIR collection-safety analyzer implementing BUG012:
  # 1. Unchecked Hash / HTTP::Headers / JSON::Any / YAML::Any / map `[]` lookup (KeyError).
  # 2. Unchecked empty-collection `.first`, `.last`, `.shift`, `.pop` (Enumerable::EmptyError / IndexError).
  class CollectionSafetyAnalyzer
    RULE_ID = "BUG012"

    CATEGORY_KEY_LOOKUP       = "UNCHECKED_KEY_LOOKUP"
    CATEGORY_EMPTY_COLLECTION = "UNCHECKED_EMPTY_COLLECTION"

    NON_MAP_BASES = Set{
      "Array", "Slice", "Bytes", "String", "StaticArray", "Deque", "Tuple", "NamedTuple",
    }

    COLLECTION_BASES = Set{
      "Array", "Deque", "Hash", "Set", "Enumerable",
    }

    EMPTY_CHECKED_OPS = Set{"first", "last", "shift", "pop"}
    KEY_GUARD_OPS     = Set{"has_key?", "includes?", "[]?"}
    PUSH_OPS          = Set{"<<", "push", "unshift"}
    SHRINK_OPS        = Set{"shift", "pop", "clear", "delete", "delete_at", "reject!", "select!", "keep_if", "compact!", "truncate"}
    INT_TYPES         = Set{"Int8", "Int16", "Int32", "Int64", "Int128", "UInt8", "UInt16", "UInt32", "UInt64", "UInt128"}

    private class PathFacts
      property present_keys : Set(Tuple(String, String))
      property deleted_keys : Set(Tuple(String, String))
      property as_h_checked : Set(String)
      property non_empty : Set(String)
      property bound_vars : Set(String)
      property each_key_recvs : Set(String)

      def initialize(
        @present_keys = Set(Tuple(String, String)).new,
        @deleted_keys = Set(Tuple(String, String)).new,
        @as_h_checked = Set(String).new,
        @non_empty = Set(String).new,
        @bound_vars = Set(String).new,
        @each_key_recvs = Set(String).new,
      )
      end

      def dup : PathFacts
        PathFacts.new(
          @present_keys.dup,
          @deleted_keys.dup,
          @as_h_checked.dup,
          @non_empty.dup,
          @bound_vars.dup,
          @each_key_recvs.dup,
        )
      end

      def copy_from(other : PathFacts) : Nil
        @present_keys = other.present_keys
        @deleted_keys = other.deleted_keys
        @as_h_checked = other.as_h_checked
        @non_empty = other.non_empty
        @bound_vars = other.bound_vars
        @each_key_recvs = other.each_key_recvs
      end

      def intersect_with(other : PathFacts) : Nil
        @present_keys = @present_keys & other.present_keys
        @deleted_keys = @deleted_keys | other.deleted_keys
        @as_h_checked = @as_h_checked & other.as_h_checked
        @non_empty = @non_empty & other.non_empty
        @bound_vars = @bound_vars | other.bound_vars
        @each_key_recvs = @each_key_recvs & other.each_key_recvs
      end

      def invalidate_receiver(recv_key : String) : Nil
        @non_empty.delete(recv_key)
        @as_h_checked.delete(recv_key)
        @each_key_recvs.delete(recv_key)
        @present_keys.reject! { |pair| pair[0] == recv_key }
        @deleted_keys.reject! { |pair| pair[0] == recv_key }
      end

      def mark_present(recv_key : String, key_key : String) : Nil
        pair = {recv_key, key_key}
        @present_keys << pair
        @deleted_keys.delete(pair)
      end

      def mark_deleted(recv_key : String, key_key : String) : Nil
        pair = {recv_key, key_key}
        @present_keys.delete(pair)
        @deleted_keys << pair
      end
    end

    @types_by_name : Hash(String, CIR::TypeDef)
    @funcs_by_owner_name : Hash(Tuple(String, String), Array(CIR::Function))
    @no_return_fns : Set(String)
    @defaulted_hash_ivars : Set(Tuple(String, String))
    @raw : Array(BugFinding)

    def initialize(
      @mod : CIR::Module,
      @exec_ctx : ExecutionContextResult? = nil,
      @repo : String = "",
      @commit : String = "",
      @root_dir : String? = nil,
      @library_mode : Bool = false,
      @include_deps : Bool = false,
      @cluster : Bool = false,
    )
      @raw = [] of BugFinding
      @types_by_name = {} of String => CIR::TypeDef
      @funcs_by_owner_name = {} of Tuple(String, String) => Array(CIR::Function)
      @no_return_fns = Set(String).new
      @defaulted_hash_ivars = Set(Tuple(String, String)).new
      @mod.types.each do |td|
        @types_by_name[td.name] = td
        @types_by_name[td.name.lstrip(':')] = td
      end
      @mod.functions.each do |fn|
        (@funcs_by_owner_name[{fn.owner, fn.name}] ||= [] of CIR::Function) << fn
        if fn.return_type.in?("NoReturn", "::NoReturn")
          @no_return_fns << fn.id
        end
      end
      index_defaulted_hash_ivars
    end

    def analyze : Array(BugFinding)
      @raw.clear
      exec_ctx = @exec_ctx || ExecutionContextAnalyzer.new(@mod).analyze

      @mod.functions.each do |fn|
        next if fn.id == "<main>" && fn.body.empty?
        next if skip_file?(fn.span.file)
        if !@library_mode && exec_ctx.has_closed_world_main && !exec_ctx.live_fns.includes?(fn.id)
          next
        end

        vt = collect_var_types(fn)
        facts = PathFacts.new
        fn.params.each { |p| facts.bound_vars << p.name }
        aliases = {} of String => String
        walk_stmts(fn, fn.body, vt, facts, aliases)
      end

      findings = @cluster ? cluster(@raw) : @raw.dup
      findings.sort_by! { |f| {severity_rank(f.severity), f.rule_id, f.file, f.line, f.state_root} }
      findings
    end

    private def index_defaulted_hash_ivars : Nil
      defaulted = Set(Tuple(String, String)).new
      non_defaulted = Set(Tuple(String, String)).new
      @mod.functions.each do |fn|
        next if fn.owner.empty?
        collect_hash_default_assignments(fn.owner, fn.body, defaulted, non_defaulted)
      end
      @defaulted_hash_ivars = defaulted - non_defaulted
    end

    private def collect_hash_default_assignments(
      owner : String,
      stmts : Array(CIR::Stmt),
      defaulted : Set(Tuple(String, String)),
      non_defaulted : Set(Tuple(String, String)),
    ) : Nil
      stmts.each do |s|
        if s.kind == "ivar_assign" && (t = s.target) && (e = s.expr)
          if hash_default_block_expr?(e)
            defaulted << {owner, t}
          else
            non_defaulted << {owner, t}
          end
        end
        collect_hash_default_assignments(owner, s.body, defaulted, non_defaulted)
        collect_hash_default_assignments(owner, s.else_body, defaulted, non_defaulted)
        collect_hash_default_assignments(owner, s.ensure_body, defaulted, non_defaulted)
      end
    end

    private def hash_default_block_expr?(expr : CIR::Expr) : Bool
      return false unless expr.kind == "call" && expr.name == "new"
      blk = expr.inlined_block
      return false unless blk && !blk.empty?
      target_t = (expr.target.try(&.type_name) || "").lstrip(':')
      target_n = (expr.target.try(&.name) || "").lstrip(':')
      expr_t = expr.type_name.lstrip(':')
      target_t.starts_with?("Hash(") || target_n.starts_with?("Hash(") || expr_t.starts_with?("Hash(")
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
      severity : String,
      category : String,
      state_root : String,
      fn : CIR::Function,
      span : CIR::Span,
      message : String,
      suggested_fix : String,
    ) : Nil
      file = normalize_file(span.file)
      fp = Digest::SHA256.hexdigest("#{RULE_ID}|#{state_root}|#{fn.name}")
      @raw << BugFinding.new(
        repo: @repo,
        commit: @commit,
        fingerprint: fp,
        rule_id: RULE_ID,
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
      aliases : Hash(String, String),
    ) : Bool
      stmts.each do |s|
        case s.kind
        when "if"
          if cond = s.cond
            walk_expr(fn, cond, vt, facts, aliases)
            then_facts = facts.dup
            else_facts = facts.dup
            apply_cond_facts(cond, then_facts, positive: true, aliases: aliases)
            apply_cond_facts(cond, else_facts, positive: false, aliases: aliases)
            then_exits = walk_stmts(fn, s.body, vt, then_facts, aliases)
            else_exits = walk_stmts(fn, s.else_body, vt, else_facts, aliases)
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
            walk_expr(fn, cond, vt, facts, aliases)
            body_facts = facts.dup
            apply_cond_facts(cond, body_facts, positive: true, aliases: aliases)
            walk_stmts(fn, s.body, vt, body_facts, aliases)
            next
          end
        when "try_ensure"
          # rescue and else clauses are flattened into else_body without exception types;
          # only skip body checks when else_body is non-empty (rescue/else handler present).
          if s.else_body.empty?
            walk_stmts(fn, s.body, vt, facts.dup, aliases)
          end
          walk_stmts(fn, s.else_body, vt, facts.dup, aliases)
          walk_stmts(fn, s.ensure_body, vt, facts.dup, aliases)
          next
        when "return", "raise", "break", "next"
          walk_expr(fn, s.expr.not_nil!, vt, facts, aliases) if s.expr
          return true
        when "expr"
          if e = s.expr
            walk_expr(fn, e, vt, facts, aliases)
            return true if expr_no_return?(fn, e, vt)
            next
          end
        when "assign", "ivar_assign"
          if e = s.expr
            walk_expr(fn, e, vt, facts, aliases)
            if t = s.target
              facts.bound_vars << t
              facts.invalidate_receiver(t)
              apply_assign_facts(t, e, facts, aliases)
            end
          end
          next
        when "sync"
          walk_stmts(fn, s.body, vt, facts.dup, aliases)
          next
        when "spawn"
          walk_expr(fn, s.expr.not_nil!, vt, facts, aliases) if s.expr
          walk_stmts(fn, s.body, vt, facts.dup, aliases)
          next
        end

        walk_expr(fn, s.cond.not_nil!, vt, facts, aliases) if s.cond
        walk_expr(fn, s.expr.not_nil!, vt, facts, aliases) if s.expr
        walk_stmts(fn, s.body, vt, facts.dup, aliases)
        walk_stmts(fn, s.else_body, vt, facts.dup, aliases)
        walk_stmts(fn, s.ensure_body, vt, facts.dup, aliases)
      end
      false
    end

    private def walk_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      facts : PathFacts,
      aliases : Hash(String, String),
    ) : Nil
      if expr.kind == "if"
        if cond = expr.target
          walk_expr(fn, cond, vt, facts, aliases)
          then_facts = facts.dup
          else_facts = facts.dup
          apply_cond_facts(cond, then_facts, positive: true, aliases: aliases)
          apply_cond_facts(cond, else_facts, positive: false, aliases: aliases)
          if then_expr = expr.args[0]?
            walk_expr(fn, then_expr, vt, then_facts, aliases)
          end
          if else_expr = expr.args[1]?
            walk_expr(fn, else_expr, vt, else_facts, aliases)
          end
          return
        end
      end

      if expr.kind == "block"
        if blk = expr.inlined_block
          walk_stmts(fn, blk, vt, facts, aliases)
        end
        return
      end

      if expr.kind == "prim" && expr.op == CIR::PrimOp::BoolOr && expr.args.size == 2
        walk_expr(fn, expr.args[0], vt, facts, aliases)
        rhs_facts = facts.dup
        apply_cond_facts(expr.args[0], rhs_facts, positive: false, aliases: aliases)
        walk_expr(fn, expr.args[1], vt, rhs_facts, aliases)
        return
      end

      if expr.kind == "prim" && expr.op == CIR::PrimOp::BoolAnd && expr.args.size == 2
        walk_expr(fn, expr.args[0], vt, facts, aliases)
        rhs_facts = facts.dup
        apply_cond_facts(expr.args[0], rhs_facts, positive: true, aliases: aliases)
        walk_expr(fn, expr.args[1], vt, rhs_facts, aliases)
        return
      end

      if expr.kind == "call"
        mname = expr.name || ""

        # Check target and args before recording post-call mutations so
        # expressions like `h[k] = h[k] + 1` or `arr << arr.pop` check RHS first.
        walk_expr(fn, expr.target.not_nil!, vt, facts, aliases) if expr.target
        expr.args.each { |a| walk_expr(fn, a, vt, facts, aliases) }

        if mname == "[]" && expr.args.size == 1
          check_key_lookup(fn, expr, vt, facts, aliases)
        elsif EMPTY_CHECKED_OPS.includes?(mname) && expr.args.empty?
          check_empty_collection_op(fn, expr, vt, facts, aliases)
        end

        apply_call_mutation_facts(expr, facts, aliases)

        if blk = expr.inlined_block
          blk_facts = facts.dup
          blk_aliases = aliases
          if mname == "try" && (tgt = expr.target)
            if outer_key = resolve_fact_key(tgt, aliases)
              blk_aliases = aliases.dup
              detect_try_block_arg(blk).try do |arg_name|
                blk_aliases[arg_name] = outer_key
              end
            end
          elsif each_key_recv = extract_each_key_recv(expr, aliases)
            blk_facts.each_key_recvs << each_key_recv
          end
          walk_stmts(fn, blk, vt, blk_facts, blk_aliases)
        end
        return
      end

      walk_expr(fn, expr.target.not_nil!, vt, facts, aliases) if expr.target
      expr.args.each { |a| walk_expr(fn, a, vt, facts, aliases) }
      if blk = expr.inlined_block
        walk_stmts(fn, blk, vt, facts.dup, aliases)
      end
    end

    private def check_key_lookup(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      facts : PathFacts,
      aliases : Hash(String, String),
    ) : Nil
      recv = expr.target
      return unless recv
      key_expr = expr.args[0]

      raw_type = resolve_operand_type(fn, recv, vt)
      return if raw_type.ends_with?(".class")
      resolved_type = resolve_type_alias(raw_type)
      recv_base = base_type_name(resolved_type)

      is_json_or_yaml = resolved_type.in?("JSON::Any", "YAML::Any") ||
                        raw_type.lstrip(':').in?("JSON::Any", "YAML::Any")
      is_map_type = map_type?(raw_type, resolved_type, recv_base)
      key_type = resolve_operand_type(fn, key_expr, vt).lstrip(':')
      is_string_or_sym_key = key_type.in?("String", "Symbol") || key_expr.kind.in?("lit_string", "lit_symbol")

      matches_rule = if is_map_type
                       true
                     elsif is_string_or_sym_key && !NON_MAP_BASES.includes?(recv_base)
                       true
                     else
                       false
                     end
      return unless matches_rule

      recv_key = resolve_fact_key(recv, aliases)
      key_fact = expr_key_fact(key_expr, aliases)

      if recv.kind == "ivar" && (rname = recv.name) && @defaulted_hash_ivars.includes?({fn.owner, rname})
        return
      end

      if recv_key && key_fact
        return if facts.present_keys.includes?({recv_key, key_fact})
      end

      if is_json_or_yaml && recv_key && facts.as_h_checked.includes?(recv_key)
        return
      end

      if recv_key && key_expr.kind == "var" && (kn = key_expr.name)
        if facts.each_key_recvs.includes?(recv_key) && !facts.bound_vars.includes?(kn)
          deleted = key_fact && facts.deleted_keys.includes?({recv_key, key_fact})
          return unless deleted
        end
      end

      # Suppress lookups on a non-empty hash literal whose key is literally present.
      if literal_hash_has_key?(recv, key_fact, aliases)
        return
      end

      recv_label = recv_key || recv.name || recv_base
      recv_label = "map" if recv_label.empty?
      key_label = format_key_label(key_expr)
      severity = is_json_or_yaml || !is_map_type ? "medium" : "high"
      state_root = "#{fn.owner}##{recv_label}[]"
      type_label = resolved_type.empty? ? recv_label : resolved_type

      emit(
        severity,
        CATEGORY_KEY_LOOKUP,
        state_root,
        fn,
        expr.span,
        "Unchecked `#{recv_label}[#{key_label}]` on `#{type_label}` may raise `KeyError` if key is absent.",
        "Use `#{recv_label}[#{key_label}]?`, `#{recv_label}.fetch(#{key_label}, default)`, or guard with `#{recv_label}.has_key?(#{key_label})`.",
      )
    end

    private def check_empty_collection_op(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      facts : PathFacts,
      aliases : Hash(String, String),
    ) : Nil
      recv = expr.target
      return unless recv
      mname = expr.name || ""

      raw_type = resolve_operand_type(fn, recv, vt)
      return if raw_type.empty? || raw_type == "Unknown" || raw_type.ends_with?(".class")
      resolved_type = resolve_type_alias(raw_type)
      recv_base = base_type_name(resolved_type)
      return unless COLLECTION_BASES.includes?(recv_base)

      if non_empty_literal_expr?(recv)
        return
      end

      recv_key = resolve_fact_key(recv, aliases)
      if recv_key && facts.non_empty.includes?(recv_key)
        return
      end

      recv_label = recv_key || recv.name || recv_base
      state_root = "#{fn.owner}##{recv_label}.#{mname}"
      safe_op = "#{mname}?"

      emit(
        "high",
        CATEGORY_EMPTY_COLLECTION,
        state_root,
        fn,
        expr.span,
        "Unchecked `#{recv_label}.#{mname}` on `#{resolved_type}` may raise `Enumerable::EmptyError` / `IndexError` when empty.",
        "Use `#{recv_label}.#{safe_op}` or guard with `return if #{recv_label}.empty?` / `#{recv_label}.size >= 1`.",
      )
    end

    private def apply_assign_facts(
      target : String,
      expr : CIR::Expr,
      facts : PathFacts,
      aliases : Hash(String, String),
    ) : Nil
      if non_empty_literal_expr?(expr)
        facts.non_empty << target
      end
      if hash_literal_keys = extract_hash_literal_keys(expr, aliases)
        facts.non_empty << target unless hash_literal_keys.empty?
        hash_literal_keys.each do |k|
          facts.mark_present(target, k)
        end
      end
    end

    private def apply_call_mutation_facts(
      expr : CIR::Expr,
      facts : PathFacts,
      aliases : Hash(String, String),
    ) : Nil
      mname = expr.name || ""
      recv = expr.target
      return unless recv
      recv_key = resolve_fact_key(recv, aliases)
      return unless recv_key

      if PUSH_OPS.includes?(mname) && !expr.args.empty?
        facts.non_empty << recv_key
      elsif mname == "[]=" && expr.args.size == 2
        facts.non_empty << recv_key
        if key_fact = expr_key_fact(expr.args[0], aliases)
          facts.mark_present(recv_key, key_fact)
        end
      elsif mname == "clear" && expr.args.empty?
        facts.invalidate_receiver(recv_key)
      elsif mname == "delete" && expr.args.size == 1
        facts.non_empty.delete(recv_key)
        if key_fact = expr_key_fact(expr.args[0], aliases)
          facts.mark_deleted(recv_key, key_fact)
        end
      elsif SHRINK_OPS.includes?(mname)
        facts.non_empty.delete(recv_key)
      end
    end

    private def apply_cond_facts(
      cond : CIR::Expr,
      facts : PathFacts,
      positive : Bool,
      aliases : Hash(String, String),
    ) : Nil
      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolNot && (inner = cond.args.first?)
        apply_cond_facts(inner, facts, positive: !positive, aliases: aliases)
        return
      end

      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolAnd && positive && cond.args.size == 2
        apply_cond_facts(cond.args[0], facts, positive: true, aliases: aliases)
        apply_cond_facts(cond.args[1], facts, positive: true, aliases: aliases)
        return
      end

      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolOr && !positive && cond.args.size == 2
        apply_cond_facts(cond.args[0], facts, positive: false, aliases: aliases)
        apply_cond_facts(cond.args[1], facts, positive: false, aliases: aliases)
        return
      end

      # Crystal lowers `x && y` on non-Bool `x` to `if x; y; else; x; end`
      # and `x || y` to `if x; x; else; y; end`.
      if cond.kind == "if" && (tgt = cond.target) && cond.args.size == 2
        t_key = resolve_fact_key(tgt, aliases)
        if positive && t_key && t_key == resolve_fact_key(cond.args[1], aliases)
          apply_cond_facts(tgt, facts, positive: true, aliases: aliases)
          apply_cond_facts(cond.args[0], facts, positive: true, aliases: aliases)
          return
        elsif !positive && t_key && t_key == resolve_fact_key(cond.args[0], aliases)
          apply_cond_facts(tgt, facts, positive: false, aliases: aliases)
          apply_cond_facts(cond.args[1], facts, positive: false, aliases: aliases)
          return
        end
      end

      # Unwrap assignment conditions such as `if v = h[k]?` or `if obj = json.as_h?`
      # which Crystal lowers to a block `[assign(v, call), expr(var(v))]`.
      if cond.kind == "block" && (blk = cond.inlined_block) && !blk.empty?
        if positive
          assigned_exprs = {} of String => CIR::Expr
          blk.each do |st|
            if st.kind == "assign" && (t = st.target) && (e = st.expr)
              assigned_exprs[t] = e
            end
          end
          last = blk.last
          if last.kind == "expr" && (le = last.expr)
            if le.kind == "var" && (ln = le.name) && (rhs = assigned_exprs[ln]?)
              apply_cond_facts(rhs, facts, positive: true, aliases: aliases)
            else
              apply_cond_facts(le, facts, positive: true, aliases: aliases)
            end
          end
        end
        return
      end

      if cond.kind == "call" && (m = cond.name)
        if m == "empty?" && cond.args.empty? && !positive
          if (tgt = cond.target) && (recv_key = resolve_fact_key(tgt, aliases))
            facts.non_empty << recv_key
          end
        elsif m == "any?" && cond.args.empty? && positive
          if (tgt = cond.target) && (recv_key = resolve_fact_key(tgt, aliases))
            facts.non_empty << recv_key
          end
        elsif m == "zero?" && cond.args.empty? && !positive
          if (tgt = cond.target) && (size_recv = extract_size_receiver(tgt, aliases))
            facts.non_empty << size_recv
          end
        elsif KEY_GUARD_OPS.includes?(m) && cond.args.size == 1
          if positive && (tgt = cond.target)
            recv_key = resolve_fact_key(tgt, aliases)
            key_fact = expr_key_fact(cond.args[0], aliases)
            if recv_key && key_fact
              facts.mark_present(recv_key, key_fact)
            end
          end
        elsif m == "as_h?" && cond.args.empty? && positive
          if (tgt = cond.target) && (recv_key = resolve_fact_key(tgt, aliases))
            facts.as_h_checked << recv_key
          end
        elsif m == "try" && positive && (tgt = cond.target) && (blk = cond.inlined_block)
          outer_expr = tgt
          if tgt.kind == "call" && tgt.name == "as_h?" && tgt.args.empty? && tgt.target
            outer_expr = tgt.target.not_nil!
            if outer_key = resolve_fact_key(outer_expr, aliases)
              facts.as_h_checked << outer_key
            end
          end
          if (outer_key = resolve_fact_key(outer_expr, aliases)) && blk.size == 1
            if (be = blk.first.expr) && be.kind == "call" && (bm = be.name)
              if KEY_GUARD_OPS.includes?(bm) && be.args.size == 1
                if (bt = be.target) && bt.kind == "var" && bt.name.try(&.starts_with?("__arg"))
                  if key_fact = expr_key_fact(be.args[0], aliases)
                    facts.mark_present(outer_key, key_fact)
                  end
                end
              end
            end
          end
        end
        return
      end

      if cond.kind == "prim" && (op = cond.op)
        lhs = cond.target || cond.args[0]?
        rhs = cond.target ? cond.args[0]? : cond.args[1]?
        return unless lhs && rhs

        if recv_key = extract_size_receiver(lhs, aliases)
          if rhs_val = parse_int_lit(rhs)
            apply_size_cmp_facts(recv_key, op, rhs_val, positive, facts)
          end
        elsif recv_key = extract_size_receiver(rhs, aliases)
          if lhs_val = parse_int_lit(lhs)
            flipped_op = case op
                         when CIR::PrimOp::Lt  then CIR::PrimOp::Gt
                         when CIR::PrimOp::Lte then CIR::PrimOp::Gte
                         when CIR::PrimOp::Gt  then CIR::PrimOp::Lt
                         when CIR::PrimOp::Gte then CIR::PrimOp::Lte
                         else                       op
                         end
            apply_size_cmp_facts(recv_key, flipped_op, lhs_val, positive, facts)
          end
        end
      end
    end

    # Only literal integer thresholds prove non-emptiness; `size >= cap` with a
    # variable/field RHS can still be satisfied when `cap == 0` and collection is empty.
    private def apply_size_cmp_facts(
      recv_key : String,
      op : CIR::PrimOp,
      rhs_val : Int64,
      positive : Bool,
      facts : PathFacts,
    ) : Nil
      proves_non_empty = case op
                         when CIR::PrimOp::Gt
                           positive && rhs_val >= 0
                         when CIR::PrimOp::Gte
                           positive && rhs_val >= 1
                         when CIR::PrimOp::Neq
                           positive && rhs_val == 0
                         when CIR::PrimOp::Eq
                           (!positive && rhs_val == 0) || (positive && rhs_val >= 1)
                         when CIR::PrimOp::Lt
                           !positive && rhs_val >= 1
                         when CIR::PrimOp::Lte
                           !positive && rhs_val >= 0
                         else
                           false
                         end
      facts.non_empty << recv_key if proves_non_empty
    end

    private def extract_size_receiver(expr : CIR::Expr, aliases : Hash(String, String)) : String?
      if expr.kind == "call" && expr.name == "size" && expr.args.empty?
        if tgt = expr.target
          return resolve_fact_key(tgt, aliases)
        end
      end
      nil
    end

    private def extract_each_key_recv(expr : CIR::Expr, aliases : Hash(String, String)) : String?
      return nil unless expr.kind == "call" && expr.args.empty? && expr.inlined_block
      mname = expr.name || ""
      tgt = expr.target
      return nil unless tgt
      if mname == "each_key"
        return resolve_fact_key(tgt, aliases)
      elsif mname == "each" && tgt.kind == "call" && tgt.name == "keys" && tgt.args.empty?
        if inner = tgt.target
          return resolve_fact_key(inner, aliases)
        end
      end
      nil
    end

    private def detect_try_block_arg(stmts : Array(CIR::Stmt)) : String?
      stmts.each do |s|
        if e = s.expr
          if found = find_try_arg_in_expr(e)
            return found
          end
        end
        if c = s.cond
          if found = find_try_arg_in_expr(c)
            return found
          end
        end
      end
      nil
    end

    private def find_try_arg_in_expr(expr : CIR::Expr) : String?
      if expr.kind == "var" && (n = expr.name) && n.starts_with?("__arg")
        return n
      end
      if t = expr.target
        if found = find_try_arg_in_expr(t)
          return found
        end
      end
      expr.args.each do |a|
        if found = find_try_arg_in_expr(a)
          return found
        end
      end
      nil
    end

    private def non_empty_literal_expr?(expr : CIR::Expr) : Bool
      # Crystal 1.22.3 expands `[1, 2, 3]` into a block starting with
      # `__temp = ::Array(...).unsafe_build(N)`.
      if expr.kind == "block" && (blk = expr.inlined_block) && !blk.empty?
        blk.each do |st|
          if st.kind == "assign" && (e = st.expr) && e.kind == "call" && e.name == "unsafe_build" && e.args.size == 1
            if (n = parse_int_lit(e.args[0])) && n >= 1
              base = base_type_name(resolve_type_alias(e.type_name))
              return true if COLLECTION_BASES.includes?(base)
            end
          end
        end
        return false
      end

      return false unless expr.kind == "call" && expr.name == "new" && !expr.args.empty?
      base = base_type_name(resolve_type_alias(expr.type_name))
      case base
      when "Hash"
        expr.args.size >= 2 && expr.args.size.even?
      when "Array", "Deque", "Set"
        if expr.args.size == 1
          a0 = expr.args[0]
          # cir_dumper lowers ArrayLiteral to Array.new(*elems), colliding with
          # Array.new(initial_capacity). Treat a single Int arg as capacity (may be empty).
          return !INT_TYPES.includes?(a0.type_name.lstrip(':'))
        elsif expr.args.size == 2
          a0 = expr.args[0]
          if v = parse_int_lit(a0)
            return v != 0
          end
          # Avoid confusing `Array(T).new(size, value)` with a 2-element literal when size may be 0.
          elem_type = extract_single_generic_arg(expr.type_name)
          return !INT_TYPES.includes?(a0.type_name.lstrip(':')) || (elem_type == a0.type_name.lstrip(':') && expr.args[1].type_name.lstrip(':') == elem_type)
        else
          true
        end
      else
        false
      end
    end

    private def extract_hash_literal_keys(expr : CIR::Expr, aliases : Hash(String, String)) : Array(String)?
      return nil unless expr.kind == "call" && expr.name == "new" && expr.args.size >= 2 && expr.args.size.even?
      base = base_type_name(resolve_type_alias(expr.type_name))
      return nil unless base == "Hash"
      keys = [] of String
      (0...expr.args.size).step(2) do |i|
        if kf = expr_key_fact(expr.args[i], aliases)
          keys << kf
        end
      end
      keys
    end

    private def literal_hash_has_key?(recv : CIR::Expr, key_fact : String?, aliases : Hash(String, String)) : Bool
      return false unless key_fact
      if keys = extract_hash_literal_keys(recv, aliases)
        return keys.includes?(key_fact)
      end
      false
    end

    private def map_type?(raw_type : String, resolved_type : String, recv_base : String) : Bool
      [raw_type, resolved_type].each do |t|
        cleaned = t.lstrip(':')
        return true if cleaned.starts_with?("Hash(") || cleaned == "Hash"
        return true if cleaned.in?("HTTP::Headers", "JSON::Any", "YAML::Any")
      end
      recv_base.ends_with?("Table") || base_type_name(raw_type).ends_with?("Table")
    end

    private def resolve_type_alias(t : String) : String
      current = t.lstrip(':')
      8.times do
        td = @types_by_name[current]? || @types_by_name[base_type_name(current)]?
        break unless td && td.kind == CIR::TypeKind::Alias && td.variants.size == 1
        next_t = td.variants.first.lstrip(':')
        break if next_t.empty? || next_t == current
        current = next_t
      end
      current
    end

    private def base_type_name(t : String) : String
      cleaned = t.lstrip(':').rstrip('?').sub(/\.class\z/, "")
      if idx = cleaned.index('(')
        cleaned[0...idx]
      else
        cleaned
      end
    end

    private def extract_single_generic_arg(t : String) : String?
      cleaned = t.lstrip(':')
      open = cleaned.index('(')
      close = cleaned.rindex(')')
      return nil unless open && close && close > open + 1
      cleaned[(open + 1)...close].lstrip(':')
    end

    private def resolve_fact_key(expr : CIR::Expr, aliases : Hash(String, String)) : String?
      if expr.kind == "var" && (n = expr.name)
        return aliases[n]? || n
      end
      case expr.kind
      when "ivar", "cvar", "const"
        return expr.name
      when "call"
        if expr.args.empty? && (m = expr.name) && m.matches?(/\A[A-Za-z_][A-Za-z0-9_?!]*\z/)
          if recv = expr.target
            if rn = resolve_fact_key(recv, aliases)
              return "#{rn}.#{m}"
            end
          else
            return m
          end
        end
      end
      nil
    end

    private def expr_key_fact(expr : CIR::Expr, aliases : Hash(String, String)) : String?
      case expr.kind
      when "lit_string"
        if v = expr.value.try(&.as_s?)
          return "str:#{v}"
        end
      when "lit_symbol"
        if v = expr.value.try(&.as_s?)
          return "sym:#{v}"
        end
      when "lit_int"
        if v = parse_int_lit(expr)
          return "int:#{v}"
        end
      when "lit_bool"
        if !(v = expr.value.try(&.as_bool?)).nil?
          return "bool:#{v}"
        end
      when "lit_char"
        if v = expr.value.try(&.as_s?)
          return "char:#{v}"
        end
      when "var", "ivar", "cvar", "const"
        if k = resolve_fact_key(expr, aliases)
          return "var:#{k}"
        end
      when "call"
        if k = resolve_fact_key(expr, aliases)
          return "call:#{k}"
        end
      end
      nil
    end

    private def format_key_label(expr : CIR::Expr) : String
      case expr.kind
      when "lit_string"
        %("#{expr.value.try(&.as_s?) || ""}")
      when "lit_symbol"
        ":#{expr.value.try(&.as_s?) || ""}"
      when "lit_int"
        expr.value.try(&.to_s) || "key"
      else
        expr.name || "key"
      end
    end

    private def parse_int_lit(expr : CIR::Expr) : Int64?
      return nil unless expr.kind == "lit_int"
      if v = expr.value
        v.as_i64? || v.as_s?.try(&.gsub('_', "").to_i64?)
      end
    end

    private def expr_no_return?(fn : CIR::Function, e : CIR::Expr, vt : Hash(String, String)) : Bool
      return true if e.type_name.in?("NoReturn", "::NoReturn")
      return false unless e.kind == "call"
      return true if e.name.try(&.in?("exit", "abort", "raise"))
      m = e.name || return false
      recv_owner = if tgt = e.target
                     rt = resolve_operand_type(fn, tgt, vt)
                     rt = tgt.name || "" if rt.empty? && tgt.kind == "const"
                     base_type_name(rt)
                   else
                     fn.owner
                   end
      if fns = @funcs_by_owner_name[{recv_owner, m}]?
        return !fns.empty? && fns.all? { |c| @no_return_fns.includes?(c.id) }
      end
      false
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
                       base_type_name(rt)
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
