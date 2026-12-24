require "../cir"
require "./escape_analyzer"

module CrystalVerifier::Analysis
  # Closed-world write-once-in-initialize and read-only-after-init precision
  # analysis over CIR::Module.
  #
  # Identifies:
  # - Effectively-immutable instance variables (MT001 precision): fields on
  #   Class/Struct types with at least one `initialize` method (and no `spawn`
  #   or `Channel#send` inside any `initialize`) that are never written outside
  #   `initialize`.
  # - Read-only-after-init collections (MT002 precision): `Hash`, `Deque`, or
  #   `Set` fields on eligible types that are never reassigned or mutated
  #   outside `initialize`, including via local aliases or returned getters.
  class ImmutabilityAnalyzer
    UNSAFE_COLLECTIONS = Set{"Hash", "Deque", "Set"}

    COLLECTION_MUTATING_METHODS = Set{
      "[]=", "push", "unshift", "pop", "pop?", "shift", "shift?",
      "delete", "delete_if", "delete_at", "clear", "add", "add?", "concat",
      "insert", "merge!", "reject!", "select!", "keep_if", "map!",
      "replace", "swap", "rotate!", "reverse!", "sort!", "uniq!",
      "compact!", "fill", "truncate", "<<", "put", "put_if_absent",
      "fetch_or_put", "update", "rehash", "transform_keys!",
      "transform_values!", "default=", "default_proc=",
      "compare_by_identity", "subtract",
    }

    class Result
      getter effectively_immutable_ivars : Set(String)
      getter readonly_collections : Set(String)

      def initialize(
        @effectively_immutable_ivars = Set(String).new,
        @readonly_collections = Set(String).new,
      )
      end

      def effectively_immutable?(owner : String, ivar : String) : Bool
        @effectively_immutable_ivars.includes?(EscapeAnalyzer.ivar_key(owner, ivar))
      end

      def readonly_collection?(owner : String, ivar : String) : Bool
        @readonly_collections.includes?(EscapeAnalyzer.ivar_key(owner, ivar))
      end
    end

    def initialize(@mod : CIR::Module)
      @types_by_name = {} of String => CIR::TypeDef
      @funcs_by_owner = {} of String => Array(CIR::Function)

      @mod.types.each do |td|
        @types_by_name[td.name] = td
      end

      @mod.functions.each do |fn|
        (@funcs_by_owner[fn.owner] ||= [] of CIR::Function) << fn
      end
    end

    def analyze : Result
      immutable_ivars = Set(String).new
      readonly_cols = Set(String).new

      @mod.types.each do |td|
        next unless eligible_type?(td)

        mutated_ivars = collect_mutated_ivars(td.name)

        td.fields.each do |field|
          norm = EscapeAnalyzer.normalize_ivar(field.name)
          key = EscapeAnalyzer.ivar_key(td.name, norm)

          unless mutated_ivars.includes?(norm)
            immutable_ivars << key

            base = EscapeAnalyzer.base_type_name(field.type_name)
            if UNSAFE_COLLECTIONS.includes?(base)
              getters = collect_collection_getters(td.name, norm)
              unless collection_mutated_after_init?(td.name, norm, getters)
                readonly_cols << key
              end
            end
          end
        end
      end

      Result.new(
        effectively_immutable_ivars: immutable_ivars,
        readonly_collections: readonly_cols,
      )
    end

    private def eligible_type?(td : CIR::TypeDef) : Bool
      return false unless td.kind == CIR::TypeKind::Class || td.kind == CIR::TypeKind::Struct

      funcs = @funcs_by_owner[td.name]?
      return false unless funcs

      inits = funcs.select { |fn| fn.name == "initialize" }
      return false if inits.empty?

      inits.none? { |fn| fn_spawns_or_sends?(fn) }
    end

    private def fn_spawns_or_sends?(fn : CIR::Function) : Bool
      fn.calls.each do |callee|
        return true if spawn_callee_name?(callee) || execution_context_name?(callee) || channel_send_callee_name?(callee)
      end
      var_types = collect_var_types(fn)
      stmts_spawn_or_send?(fn.body, var_types)
    end

    private def stmts_spawn_or_send?(stmts : Array(CIR::Stmt), var_types : Hash(String, String)) : Bool
      stmts.each do |stmt|
        return true if stmt.kind == "spawn" || stmt.kind == "channel_send"
        if cond = stmt.cond
          return true if expr_spawns_or_sends?(cond, var_types)
        end
        if expr = stmt.expr
          return true if expr_spawns_or_sends?(expr, var_types)
        end
        return true if stmts_spawn_or_send?(stmt.body, var_types)
        return true if stmts_spawn_or_send?(stmt.else_body, var_types)
        return true if stmts_spawn_or_send?(stmt.ensure_body, var_types)
      end
      false
    end

    private def expr_spawns_or_sends?(expr : CIR::Expr, var_types : Hash(String, String)) : Bool
      return true if spawn_expr?(expr) || execution_context_expr?(expr) || channel_send_expr?(expr, var_types)
      if target = expr.target
        return true if expr_spawns_or_sends?(target, var_types)
      end
      expr.args.each do |arg|
        return true if expr_spawns_or_sends?(arg, var_types)
      end
      if block = expr.inlined_block
        return true if stmts_spawn_or_send?(block, var_types)
      end
      false
    end

    private def collect_mutated_ivars(owner : String) : Set(String)
      mutated = Set(String).new
      funcs = @funcs_by_owner[owner]?
      return mutated unless funcs

      funcs.each do |fn|
        next if fn.name == "initialize"
        collect_ivar_writes_stmts(fn.body, mutated)
      end
      mutated
    end

    private def collect_ivar_writes_stmts(stmts : Array(CIR::Stmt), mutated : Set(String)) : Nil
      stmts.each do |stmt|
        if norm = ivar_write_target(stmt)
          mutated << norm
        end
        if cond = stmt.cond
          collect_ivar_writes_expr(cond, mutated)
        end
        if expr = stmt.expr
          collect_ivar_writes_expr(expr, mutated)
        end
        collect_ivar_writes_stmts(stmt.body, mutated)
        collect_ivar_writes_stmts(stmt.else_body, mutated)
        collect_ivar_writes_stmts(stmt.ensure_body, mutated)
      end
    end

    private def collect_ivar_writes_expr(expr : CIR::Expr, mutated : Set(String)) : Nil
      if target = expr.target
        collect_ivar_writes_expr(target, mutated)
      end
      expr.args.each do |arg|
        collect_ivar_writes_expr(arg, mutated)
      end
      if block = expr.inlined_block
        collect_ivar_writes_stmts(block, mutated)
      end
    end

    private def ivar_write_target(stmt : CIR::Stmt) : String?
      target = stmt.target
      return nil unless target
      if stmt.kind == "ivar_assign" || (stmt.kind == "assign" && target.starts_with?('@'))
        return nil if target.starts_with?("@@")
        EscapeAnalyzer.normalize_ivar(target)
      end
    end

    # Fixed-point discovery of non-initialize methods on `owner` that may return
    # `norm_col` directly, through a local alias, or by forwarding another getter.
    private def collect_collection_getters(owner : String, norm_col : String) : Set(String)
      getters = Set(String).new
      funcs = @funcs_by_owner[owner]?
      return getters unless funcs

      non_inits = funcs.reject { |fn| fn.name == "initialize" }
      changed = true
      while changed
        changed = false
        non_inits.each do |fn|
          next if getters.includes?(fn.name)
          var_types = collect_var_types(fn)
          aliases = collect_col_aliases(fn, owner, norm_col, getters, var_types)
          if fn_returns_col?(fn, owner, norm_col, getters, aliases, var_types)
            getters << fn.name
            changed = true
          end
        end
      end
      getters
    end

    private def fn_returns_col?(
      fn : CIR::Function,
      owner : String,
      norm_col : String,
      getters : Set(String),
      aliases : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      return true if has_explicit_col_return?(fn, fn.body, owner, norm_col, getters, aliases, var_types)
      tail_returns_col?(fn, fn.body, owner, norm_col, getters, aliases, var_types)
    end

    private def has_explicit_col_return?(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      owner : String,
      norm_col : String,
      getters : Set(String),
      aliases : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      stmts.each do |stmt|
        if stmt.kind == "return"
          if expr = stmt.expr
            return true if expr_aliases_col?(fn, expr, owner, norm_col, getters, aliases, var_types)
          end
        end
        if cond = stmt.cond
          return true if expr_has_explicit_col_return?(fn, cond, owner, norm_col, getters, aliases, var_types)
        end
        if expr = stmt.expr
          return true if expr_has_explicit_col_return?(fn, expr, owner, norm_col, getters, aliases, var_types)
        end
        return true if has_explicit_col_return?(fn, stmt.body, owner, norm_col, getters, aliases, var_types)
        return true if has_explicit_col_return?(fn, stmt.else_body, owner, norm_col, getters, aliases, var_types)
        return true if has_explicit_col_return?(fn, stmt.ensure_body, owner, norm_col, getters, aliases, var_types)
      end
      false
    end

    private def expr_has_explicit_col_return?(
      fn : CIR::Function,
      expr : CIR::Expr,
      owner : String,
      norm_col : String,
      getters : Set(String),
      aliases : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      if target = expr.target
        return true if expr_has_explicit_col_return?(fn, target, owner, norm_col, getters, aliases, var_types)
      end
      expr.args.each do |arg|
        return true if expr_has_explicit_col_return?(fn, arg, owner, norm_col, getters, aliases, var_types)
      end
      if block = expr.inlined_block
        return true if has_explicit_col_return?(fn, block, owner, norm_col, getters, aliases, var_types)
      end
      false
    end

    private def tail_returns_col?(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      owner : String,
      norm_col : String,
      getters : Set(String),
      aliases : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      last = stmts.last?
      return false unless last

      case last.kind
      when "expr", "return"
        if expr = last.expr
          return expr_aliases_col?(fn, expr, owner, norm_col, getters, aliases, var_types)
        end
        false
      when "assign"
        if expr = last.expr
          return expr_aliases_col?(fn, expr, owner, norm_col, getters, aliases, var_types)
        end
        false
      when "if"
        tail_returns_col?(fn, last.body, owner, norm_col, getters, aliases, var_types) ||
          tail_returns_col?(fn, last.else_body, owner, norm_col, getters, aliases, var_types)
      when "try_ensure"
        tail_returns_col?(fn, last.body, owner, norm_col, getters, aliases, var_types) ||
          tail_returns_col?(fn, last.else_body, owner, norm_col, getters, aliases, var_types)
      when "sync"
        tail_returns_col?(fn, last.body, owner, norm_col, getters, aliases, var_types)
      else
        false
      end
    end

    private def collection_mutated_after_init?(
      owner : String,
      norm_col : String,
      getters : Set(String),
    ) : Bool
      # Check every non-initialize method of `owner`, and when getters expose
      # `@col`, also check every function outside `owner` (including other
      # types' `initialize` methods) for mutations through those getters.
      @mod.functions.each do |fn|
        if fn.owner == owner
          next if fn.name == "initialize"
        else
          next if getters.empty?
        end

        var_types = collect_var_types(fn)
        aliases = collect_col_aliases(fn, owner, norm_col, getters, var_types)
        if stmts_mutate_col?(fn, fn.body, owner, norm_col, getters, aliases, var_types)
          return true
        end
      end
      false
    end

    private def collect_col_aliases(
      fn : CIR::Function,
      owner : String,
      norm_col : String,
      getters : Set(String),
      var_types : Hash(String, String),
    ) : Set(String)
      aliases = Set(String).new
      changed = true
      while changed
        changed = scan_col_aliases_stmts(fn, fn.body, owner, norm_col, getters, aliases, var_types)
      end
      aliases
    end

    private def scan_col_aliases_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      owner : String,
      norm_col : String,
      getters : Set(String),
      aliases : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      changed = false
      stmts.each do |stmt|
        if stmt.kind == "assign" && (target = stmt.target) && (expr = stmt.expr)
          if local_var_name?(target) && !aliases.includes?(target)
            if expr_aliases_col?(fn, expr, owner, norm_col, getters, aliases, var_types)
              aliases << target
              changed = true
            end
          end
        end

        if cond = stmt.cond
          changed = true if scan_col_aliases_expr(fn, cond, owner, norm_col, getters, aliases, var_types)
        end
        if expr = stmt.expr
          changed = true if scan_col_aliases_expr(fn, expr, owner, norm_col, getters, aliases, var_types)
        end
        changed = true if scan_col_aliases_stmts(fn, stmt.body, owner, norm_col, getters, aliases, var_types)
        changed = true if scan_col_aliases_stmts(fn, stmt.else_body, owner, norm_col, getters, aliases, var_types)
        changed = true if scan_col_aliases_stmts(fn, stmt.ensure_body, owner, norm_col, getters, aliases, var_types)
      end
      changed
    end

    private def scan_col_aliases_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      owner : String,
      norm_col : String,
      getters : Set(String),
      aliases : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      changed = false
      if target = expr.target
        changed = true if scan_col_aliases_expr(fn, target, owner, norm_col, getters, aliases, var_types)
      end
      expr.args.each do |arg|
        changed = true if scan_col_aliases_expr(fn, arg, owner, norm_col, getters, aliases, var_types)
      end
      if block = expr.inlined_block
        changed = true if scan_col_aliases_stmts(fn, block, owner, norm_col, getters, aliases, var_types)
      end
      changed
    end

    private def stmts_mutate_col?(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      owner : String,
      norm_col : String,
      getters : Set(String),
      aliases : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      stmts.each do |stmt|
        if fn.owner == owner
          if written = ivar_write_target(stmt)
            return true if written == norm_col
          end
        end

        if cond = stmt.cond
          return true if expr_mutates_col?(fn, cond, owner, norm_col, getters, aliases, var_types)
        end
        if expr = stmt.expr
          return true if expr_mutates_col?(fn, expr, owner, norm_col, getters, aliases, var_types)
        end
        return true if stmts_mutate_col?(fn, stmt.body, owner, norm_col, getters, aliases, var_types)
        return true if stmts_mutate_col?(fn, stmt.else_body, owner, norm_col, getters, aliases, var_types)
        return true if stmts_mutate_col?(fn, stmt.ensure_body, owner, norm_col, getters, aliases, var_types)
      end
      false
    end

    private def expr_mutates_col?(
      fn : CIR::Function,
      expr : CIR::Expr,
      owner : String,
      norm_col : String,
      getters : Set(String),
      aliases : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      if (expr.kind == "call" || expr.kind == "prim") && (name = expr.name)
        if COLLECTION_MUTATING_METHODS.includes?(name)
          recv = expr.target || (expr.kind == "prim" ? expr.args.first? : nil)
          if recv && expr_aliases_col?(fn, recv, owner, norm_col, getters, aliases, var_types)
            return true
          end
        end
      end

      if target = expr.target
        return true if expr_mutates_col?(fn, target, owner, norm_col, getters, aliases, var_types)
      end
      expr.args.each do |arg|
        return true if expr_mutates_col?(fn, arg, owner, norm_col, getters, aliases, var_types)
      end
      if block = expr.inlined_block
        return true if stmts_mutate_col?(fn, block, owner, norm_col, getters, aliases, var_types)
      end
      false
    end

    private def expr_aliases_col?(
      fn : CIR::Function,
      expr : CIR::Expr,
      owner : String,
      norm_col : String,
      getters : Set(String),
      aliases : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      case expr.kind
      when "ivar"
        return false unless fn.owner == owner
        if name = expr.name
          EscapeAnalyzer.normalize_ivar(name) == norm_col
        else
          false
        end
      when "var"
        if name = expr.name
          aliases.includes?(name)
        else
          false
        end
      when "prim"
        case expr.op
        when CIR::PrimOp::NotNilChecked,
             CIR::PrimOp::UnionDowncastChecked,
             CIR::PrimOp::UnionDowncastNilable
          if inner = expr.target || expr.args.first?
            expr_aliases_col?(fn, inner, owner, norm_col, getters, aliases, var_types)
          else
            false
          end
        else
          false
        end
      when "call"
        name = expr.name || return false
        if name == "not_nil!" || name == "as"
          if target = expr.target
            return expr_aliases_col?(fn, target, owner, norm_col, getters, aliases, var_types)
          end
          return false
        end

        return false unless getters.includes?(name)
        if target = expr.target
          type_matches_owner?(fn, target, owner, var_types)
        else
          fn.owner == owner
        end
      when "if"
        expr.args.any? { |branch| expr_aliases_col?(fn, branch, owner, norm_col, getters, aliases, var_types) }
      when "block"
        if block = expr.inlined_block
          tail_returns_col?(fn, block, owner, norm_col, getters, aliases, var_types)
        else
          false
        end
      else
        false
      end
    end

    private def type_matches_owner?(
      fn : CIR::Function,
      target : CIR::Expr,
      owner : String,
      var_types : Hash(String, String),
    ) : Bool
      if target.kind == "self" || (target.kind == "var" && target.name == "self")
        raw = target.type_name
        return fn.owner == owner if raw.empty? || raw == "Unknown"
      end

      tname = resolve_expr_type(target, var_types)
      if tname.nil? || tname.empty? || tname == "Unknown"
        if name = target.name
          if @types_by_name.has_key?(name) && name != owner
            return false
          end
        end
        return true
      end

      EscapeAnalyzer.unwrap_union_members(tname).any? do |member|
        next false if member == "Nil"
        EscapeAnalyzer.base_type_name(member) == owner
      end
    end

    private def resolve_expr_type(expr : CIR::Expr, var_types : Hash(String, String)) : String?
      if !expr.type_name.empty? && expr.type_name != "Unknown"
        return expr.type_name
      end
      case expr.kind
      when "var"
        expr.name.try { |n| var_types[n]? }
      when "ivar"
        expr.name.try { |n| var_types[EscapeAnalyzer.normalize_ivar(n)]? }
      else
        nil
      end
    end

    private def collect_var_types(fn : CIR::Function) : Hash(String, String)
      types = {} of String => String
      fn.params.each do |p|
        record_var_type(types, p.name, p.type_name)
      end
      if td = @types_by_name[fn.owner]?
        td.fields.each do |f|
          record_var_type(types, EscapeAnalyzer.normalize_ivar(f.name), f.type_name)
        end
      end
      scan_var_types(fn.body, types)
      types
    end

    private def scan_var_types(stmts : Array(CIR::Stmt), types : Hash(String, String)) : Nil
      stmts.each do |stmt|
        if (target = stmt.target) && (expr = stmt.expr)
          record_var_type(types, target, expr.type_name)
        end
        if cond = stmt.cond
          scan_var_types_expr(cond, types)
        end
        if expr = stmt.expr
          scan_var_types_expr(expr, types)
        end
        scan_var_types(stmt.body, types)
        scan_var_types(stmt.else_body, types)
        scan_var_types(stmt.ensure_body, types)
      end
    end

    private def scan_var_types_expr(expr : CIR::Expr, types : Hash(String, String)) : Nil
      if target = expr.target
        scan_var_types_expr(target, types)
      end
      expr.args.each do |arg|
        scan_var_types_expr(arg, types)
      end
      if block = expr.inlined_block
        scan_var_types(block, types)
      end
    end

    private def record_var_type(types : Hash(String, String), name : String, type_name : String) : Nil
      return if type_name.empty? || type_name == "Unknown"
      types[name] ||= type_name
    end

    private def local_var_name?(name : String) : Bool
      !name.starts_with?('@') && !name.starts_with?('$')
    end

    private def spawn_callee_name?(callee : String) : Bool
      callee == "spawn" || callee.ends_with?("#spawn") || callee.ends_with?(".spawn")
    end

    private def execution_context_name?(name : String) : Bool
      name.includes?("Fiber::ExecutionContext")
    end

    private def channel_send_callee_name?(callee : String) : Bool
      return false unless callee.ends_with?("#send")
      recv = callee[0...(callee.size - 5)]
      base = EscapeAnalyzer.base_type_name(recv)
      base == "Channel" || base.ends_with?("::Channel")
    end

    private def spawn_expr?(expr : CIR::Expr) : Bool
      return false unless expr.kind == "call"
      expr.name == "spawn"
    end

    private def execution_context_expr?(expr : CIR::Expr) : Bool
      return false unless expr.kind == "call"
      target_type = expr.target.try(&.type_name) || ""
      target_name = expr.target.try(&.name) || ""
      execution_context_name?(target_type) || execution_context_name?(target_name)
    end

    private def channel_send_expr?(expr : CIR::Expr, var_types : Hash(String, String)) : Bool
      return false unless expr.kind == "call" && expr.name == "send"
      target = expr.target
      return false unless target
      if resolved = resolve_expr_type(target, var_types)
        base = EscapeAnalyzer.base_type_name(resolved)
        return true if base == "Channel" || base.ends_with?("::Channel")
      end
      tname = target.name || ""
      base_name = EscapeAnalyzer.base_type_name(tname)
      base_name == "Channel" || base_name.ends_with?("::Channel")
    end
  end
end
