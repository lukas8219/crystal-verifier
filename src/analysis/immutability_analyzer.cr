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
  # - Atomic-published copy-on-write snapshots (MT001 precision): eligible
  #   Class/Struct types held in `Atomic(T)` / `Atomic(T?)` / `Atomic((T | Nil))`
  #   whose ivar writes occur only inside property setter methods and whose
  #   published snapshots are never mutated (nor mutated inside `spawn`, after
  #   `Atomic#set`/`swap`/`compare_and_set`, or after `spawn`/`Channel#send`).
  class ImmutabilityAnalyzer
    UNSAFE_COLLECTIONS = Set{"Hash", "Deque", "Set", "Radix::Tree"}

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

    private class CowFlowState
      property seen_spawn_or_send : Bool
      property published_vars : Set(String)
      property alias_edges : Hash(String, Set(String))

      def initialize(
        @seen_spawn_or_send = false,
        @published_vars = Set(String).new,
        @alias_edges = {} of String => Set(String),
      )
      end

      def dup : CowFlowState
        edges = {} of String => Set(String)
        @alias_edges.each { |k, v| edges[k] = v.dup }
        CowFlowState.new(
          seen_spawn_or_send: @seen_spawn_or_send,
          published_vars: @published_vars.dup,
          alias_edges: edges,
        )
      end

      def merge_from(other : CowFlowState) : Nil
        @seen_spawn_or_send ||= other.seen_spawn_or_send
        @published_vars.concat(other.published_vars)
        other.alias_edges.each do |k, vs|
          (@alias_edges[k] ||= Set(String).new).concat(vs)
        end
      end

      def add_alias(a : String, b : String) : Nil
        return if a == b
        (@alias_edges[a] ||= Set(String).new) << b
        (@alias_edges[b] ||= Set(String).new) << a
        if @published_vars.includes?(a)
          mark_published(b)
        elsif @published_vars.includes?(b)
          mark_published(a)
        end
      end

      def mark_published(root : String) : Nil
        stack = [root]
        while cur = stack.pop?
          next if @published_vars.includes?(cur)
          @published_vars << cur
          @alias_edges[cur]?.try &.each do |nbr|
            stack << nbr unless @published_vars.includes?(nbr)
          end
        end
      end

      def kill_var_on_fresh_alloc(var : String) : Nil
        @published_vars.delete(var)
        if nbrs = @alias_edges.delete(var)
          nbrs.each do |nbr|
            @alias_edges[nbr]?.try &.delete(var)
          end
        end
      end
    end

    class Result
      getter effectively_immutable_ivars : Set(String)
      getter readonly_collections : Set(String)
      getter atomic_cow_types : Set(String)
      getter init_only_helpers : Set(String)

      def initialize(
        @effectively_immutable_ivars = Set(String).new,
        @readonly_collections = Set(String).new,
        @atomic_cow_types = Set(String).new,
        @init_only_helpers = Set(String).new,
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
      atomic_cow = Set(String).new
      all_init_helpers = Set(String).new
      atomic_holders = collect_atomic_holders

      @mod.types.each do |td|
        next unless eligible_type?(td)

        init_helpers = collect_init_only_helpers(td.name)
        init_helpers.each { |hid| all_init_helpers << hid }
        mutated_ivars = collect_mutated_ivars(td.name, init_helpers)

        td.fields.each do |field|
          norm = EscapeAnalyzer.normalize_ivar(field.name)
          key = EscapeAnalyzer.ivar_key(td.name, norm)

          unless mutated_ivars.includes?(norm)
            immutable_ivars << key

            base = EscapeAnalyzer.base_type_name(field.type_name)
            if UNSAFE_COLLECTIONS.includes?(base)
              getters = collect_collection_getters(td.name, norm, init_helpers)
              unless collection_mutated_after_init?(td.name, norm, getters, init_helpers)
                readonly_cols << key
              end
            end
          end
        end

        if (holders = atomic_holders[td.name]?) && !holders.empty?
          target_setters = collect_setter_names(td.name)
          if atomic_cow_type?(td, holders, target_setters)
            atomic_cow << td.name
            td.fields.each do |field|
              norm = EscapeAnalyzer.normalize_ivar(field.name)
              immutable_ivars << EscapeAnalyzer.ivar_key(td.name, norm)
            end
          end
        end
      end

      Result.new(
        effectively_immutable_ivars: immutable_ivars,
        readonly_collections: readonly_cols,
        atomic_cow_types: atomic_cow,
        init_only_helpers: all_init_helpers,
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

    private def collect_init_only_helpers(owner : String) : Set(String)
      helpers = Set(String).new
      funcs = @funcs_by_owner[owner]?
      return helpers unless funcs

      inits = funcs.select { |fn| fn.name == "initialize" }
      return helpers if inits.empty?
      init_ids = inits.map(&.id).to_set

      by_name = {} of String => Array(CIR::Function)
      funcs.each do |fn|
        (by_name[fn.name] ||= [] of CIR::Function) << fn
      end

      # Step 1: BFS self-call-reachable candidates from `initialize`.
      candidates = Set(String).new
      queue = inits.dup
      while cur = queue.pop?
        calls = collect_self_call_names(cur)
        calls.each do |mname|
          next unless targets = by_name[mname]?
          targets.each do |t|
            next if t.name == "initialize" || candidates.includes?(t.id)
            next unless t.visibility.nil? || t.visibility == "private" || t.visibility == "protected"
            next if fn_spawns_or_sends?(t)
            candidates << t.id
            queue << t
          end
        end
      end
      return helpers if candidates.empty?

      # Step 2: Iteratively prune any candidate called from outside (inits | candidates).
      changed = true
      while changed
        changed = false
        allowed_callers = init_ids | candidates
        removed = Set(String).new

        @mod.functions.each do |caller_fn|
          next if allowed_callers.includes?(caller_fn.id)
          if caller_fn.owner == owner
            collect_self_call_names(caller_fn).each do |mname|
              next unless targets = by_name[mname]?
              targets.each do |t|
                removed << t.id if candidates.includes?(t.id)
              end
            end
          end
          collect_explicit_owner_calls(caller_fn, owner).each do |mname|
            next unless targets = by_name[mname]?
            targets.each do |t|
              removed << t.id if candidates.includes?(t.id)
            end
          end
        end

        unless removed.empty?
          removed.each { |rid| candidates.delete(rid) }
          changed = true
        end
      end

      candidates
    end

    private def collect_self_call_names(fn : CIR::Function) : Set(String)
      names = Set(String).new
      fn.body.each { |s| scan_self_calls_stmt(s, names) }
      fn.calls.each do |c|
        base = c.split('@', 2).first
        if idx = base.rindex('#')
          recv = base[0...idx]
          names << base[(idx + 1)..] if recv == "self" || recv == fn.owner
        elsif !base.includes?('.')
          names << base
        end
      end
      names
    end

    private def scan_self_calls_stmt(stmt : CIR::Stmt, names : Set(String)) : Nil
      scan_self_calls_expr(stmt.cond.not_nil!, names) if stmt.cond
      scan_self_calls_expr(stmt.expr.not_nil!, names) if stmt.expr
      stmt.body.each { |s| scan_self_calls_stmt(s, names) }
      stmt.else_body.each { |s| scan_self_calls_stmt(s, names) }
      stmt.ensure_body.each { |s| scan_self_calls_stmt(s, names) }
    end

    private def scan_self_calls_expr(expr : CIR::Expr, names : Set(String)) : Nil
      if expr.kind == "call" && (mname = expr.name) && !mname.empty?
        tgt = expr.target
        if tgt.nil? || (tgt.kind == "var" && tgt.name == "self")
          names << mname
        end
      end
      scan_self_calls_expr(expr.target.not_nil!, names) if expr.target
      expr.args.each { |a| scan_self_calls_expr(a, names) }
      if blk = expr.inlined_block
        blk.each { |s| scan_self_calls_stmt(s, names) }
      end
    end

    private def collect_explicit_owner_calls(fn : CIR::Function, owner : String) : Set(String)
      names = Set(String).new
      var_types = collect_var_types(fn)
      fn.body.each { |s| scan_owner_calls_stmt(s, owner, var_types, names) }
      fn.calls.each do |c|
        base = c.split('@', 2).first
        if idx = base.rindex('#')
          recv = EscapeAnalyzer.base_type_name(base[0...idx].sub(/\.class\z/, ""))
          names << base[(idx + 1)..] if recv == owner
        elsif idx = base.rindex('.')
          recv = EscapeAnalyzer.base_type_name(base[0...idx].sub(/\.class\z/, ""))
          names << base[(idx + 1)..] if recv == owner
        end
      end
      names
    end

    private def scan_owner_calls_stmt(stmt : CIR::Stmt, owner : String, var_types : Hash(String, String), names : Set(String)) : Nil
      scan_owner_calls_expr(stmt.cond.not_nil!, owner, var_types, names) if stmt.cond
      scan_owner_calls_expr(stmt.expr.not_nil!, owner, var_types, names) if stmt.expr
      stmt.body.each { |s| scan_owner_calls_stmt(s, owner, var_types, names) }
      stmt.else_body.each { |s| scan_owner_calls_stmt(s, owner, var_types, names) }
      stmt.ensure_body.each { |s| scan_owner_calls_stmt(s, owner, var_types, names) }
    end

    private def scan_owner_calls_expr(expr : CIR::Expr, owner : String, var_types : Hash(String, String), names : Set(String)) : Nil
      if expr.kind == "call" && (mname = expr.name) && !mname.empty?
        if tgt = expr.target
          tname = tgt.type_name.empty? || tgt.type_name == "Unknown" ? (tgt.name ? (var_types[tgt.name.not_nil!]? || tgt.name.not_nil!) : "") : tgt.type_name
          base = EscapeAnalyzer.base_type_name(tname).sub(/\.class\z/, "")
          names << mname if base == owner
        end
      end
      scan_owner_calls_expr(expr.target.not_nil!, owner, var_types, names) if expr.target
      expr.args.each { |a| scan_owner_calls_expr(a, owner, var_types, names) }
      if blk = expr.inlined_block
        blk.each { |s| scan_owner_calls_stmt(s, owner, var_types, names) }
      end
    end

    private def collect_mutated_ivars(owner : String, init_helpers : Set(String) = Set(String).new) : Set(String)
      mutated = Set(String).new
      funcs = @funcs_by_owner[owner]?
      return mutated unless funcs

      funcs.each do |fn|
        next if fn.name == "initialize" || init_helpers.includes?(fn.id)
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
    private def collect_collection_getters(owner : String, norm_col : String, init_helpers : Set(String) = Set(String).new) : Set(String)
      getters = Set(String).new
      funcs = @funcs_by_owner[owner]?
      return getters unless funcs

      non_inits = funcs.reject { |fn| fn.name == "initialize" || init_helpers.includes?(fn.id) }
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
      init_helpers : Set(String) = Set(String).new,
    ) : Bool
      # Check every non-initialize method of `owner`, and when getters expose
      # `@col`, also check every function outside `owner` (including other
      # types' `initialize` methods) for mutations through those getters.
      @mod.functions.each do |fn|
        if fn.owner == owner
          next if fn.name == "initialize" || init_helpers.includes?(fn.id)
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

    # Maps resolved snapshot type name `T` -> owner -> set of normalized
    # `Atomic(T)` / `Atomic(T?)` / `Atomic((T | Nil))` ivar names.
    private def collect_atomic_holders : Hash(String, Hash(String, Set(String)))
      holders = {} of String => Hash(String, Set(String))

      @mod.types.each do |td|
        td.fields.each do |field|
          extract_atomic_inner_types(field.type_name).each do |inner|
            if target_type = resolve_atomic_target(inner)
              norm = EscapeAnalyzer.normalize_ivar(field.name)
              by_owner = (holders[target_type] ||= {} of String => Set(String))
              (by_owner[td.name] ||= Set(String).new) << norm
            end
          end
        end
      end

      holders
    end

    private def extract_atomic_inner_types(type_name : String) : Array(String)
      inners = [] of String
      EscapeAnalyzer.unwrap_union_members(type_name).each do |member|
        cleaned = member.strip.lstrip(':')
        next unless cleaned.starts_with?("Atomic(") && cleaned.ends_with?(')')
        next unless balanced_outer_call?(cleaned, "Atomic(".size - 1)

        arg = cleaned["Atomic(".size...-1].strip
        non_nil = EscapeAnalyzer.unwrap_union_members(arg)
          .map { |m| m.strip.lstrip(':') }
          .reject { |m| m.empty? || m == "Nil" }
        if non_nil.size == 1
          elem = non_nil.first
          if elem.starts_with?("Array(") && elem.ends_with?(')') && balanced_outer_call?(elem, "Array(".size - 1)
            arr_arg = elem["Array(".size...-1].strip
            arr_non_nil = EscapeAnalyzer.unwrap_union_members(arr_arg)
              .map { |m| m.strip.lstrip(':') }
              .reject { |m| m.empty? || m == "Nil" }
            inners << arr_non_nil.first if arr_non_nil.size == 1
          else
            inners << elem
          end
        end
      end
      inners
    end

    private def balanced_outer_call?(str : String, open_idx : Int32) : Bool
      depth = 0
      str.each_char_with_index do |ch, i|
        next if i < open_idx
        case ch
        when '(', '[', '{'
          depth += 1
        when ')', ']', '}'
          depth -= 1
          return i == str.size - 1 if depth == 0
        end
      end
      false
    end

    private def resolve_atomic_target(inner : String) : String?
      return inner if @types_by_name.has_key?(inner)

      suffix = "::#{inner}"
      matches = @types_by_name.keys.select { |name| name.ends_with?(suffix) }
      matches.size == 1 ? matches.first : nil
    end

    private def resolved_matches_type?(member : String, target_type : String) : Bool
      base = EscapeAnalyzer.base_type_name(member).lstrip(':')
      return true if base == target_type
      resolve_atomic_target(base) == target_type
    end

    private def setter_call_name?(name : String) : Bool
      return false unless name.ends_with?('=')
      !name.in?("==", "!=", "===", "<=", ">=")
    end

    private def property_setter_method_name?(name : String) : Bool
      setter_call_name?(name) && name != "[]="
    end

    private def mutating_call_on_snapshot?(name : String) : Bool
      return true if setter_call_name?(name)
      return true if name.ends_with?('!') && name != "not_nil!"
      COLLECTION_MUTATING_METHODS.includes?(name)
    end

    private def collect_setter_names(owner : String) : Set(String)
      setters = Set(String).new
      if funcs = @funcs_by_owner[owner]?
        funcs.each do |fn|
          setters << fn.name if setter_call_name?(fn.name)
        end
      end
      setters
    end

    private def only_setter_ivar_writes?(owner : String) : Bool
      funcs = @funcs_by_owner[owner]?
      return true unless funcs

      funcs.each do |fn|
        next if fn.name == "initialize"
        next if property_setter_method_name?(fn.name)

        writes = Set(String).new
        collect_ivar_writes_stmts(fn.body, writes)
        return false unless writes.empty?
        self_aliases = collect_self_aliases(fn.body)
        return false if stmts_call_setter_on_self?(fn.body, self_aliases)
      end

      true
    end

    private def collect_self_aliases(stmts : Array(CIR::Stmt)) : Set(String)
      aliases = Set{"self"}
      changed = true
      while changed
        changed = scan_self_aliases_stmts(stmts, aliases)
      end
      aliases
    end

    private def scan_self_aliases_stmts(stmts : Array(CIR::Stmt), aliases : Set(String)) : Bool
      changed = false
      stmts.each do |stmt|
        if stmt.kind == "assign" && (target = stmt.target) && (expr = stmt.expr)
          if local_var_name?(target) && !aliases.includes?(target)
            if expr_aliases_self?(expr, aliases)
              aliases << target
              changed = true
            end
          end
        end
        if cond = stmt.cond
          changed = true if scan_self_aliases_expr(cond, aliases)
        end
        if expr = stmt.expr
          changed = true if scan_self_aliases_expr(expr, aliases)
        end
        changed = true if scan_self_aliases_stmts(stmt.body, aliases)
        changed = true if scan_self_aliases_stmts(stmt.else_body, aliases)
        changed = true if scan_self_aliases_stmts(stmt.ensure_body, aliases)
      end
      changed
    end

    private def scan_self_aliases_expr(expr : CIR::Expr, aliases : Set(String)) : Bool
      changed = false
      if target = expr.target
        changed = true if scan_self_aliases_expr(target, aliases)
      end
      expr.args.each do |arg|
        changed = true if scan_self_aliases_expr(arg, aliases)
      end
      if block = expr.inlined_block
        changed = true if scan_self_aliases_stmts(block, aliases)
      end
      changed
    end

    private def expr_aliases_self?(expr : CIR::Expr, aliases : Set(String)) : Bool
      case expr.kind
      when "self"
        true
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
          inner = expr.target || expr.args.first?
          inner ? expr_aliases_self?(inner, aliases) : false
        else
          false
        end
      when "call"
        if expr.name == "not_nil!" || expr.name == "as"
          expr.target.try { |t| expr_aliases_self?(t, aliases) } || false
        else
          false
        end
      when "if"
        expr.args.any? { |b| expr_aliases_self?(b, aliases) }
      else
        false
      end
    end

    private def stmts_call_setter_on_self?(stmts : Array(CIR::Stmt), self_aliases : Set(String)) : Bool
      stmts.each do |stmt|
        if cond = stmt.cond
          return true if expr_calls_setter_on_self?(cond, self_aliases)
        end
        if expr = stmt.expr
          return true if expr_calls_setter_on_self?(expr, self_aliases)
        end
        return true if stmts_call_setter_on_self?(stmt.body, self_aliases)
        return true if stmts_call_setter_on_self?(stmt.else_body, self_aliases)
        return true if stmts_call_setter_on_self?(stmt.ensure_body, self_aliases)
      end
      false
    end

    private def expr_calls_setter_on_self?(expr : CIR::Expr, self_aliases : Set(String)) : Bool
      if expr.kind == "call" && (name = expr.name) && setter_call_name?(name)
        target = expr.target
        if target.nil? || target.kind == "self" || (target.kind == "var" && (tname = target.name) && self_aliases.includes?(tname))
          return true
        end
      end
      if target = expr.target
        return true if expr_calls_setter_on_self?(target, self_aliases)
      end
      expr.args.each do |arg|
        return true if expr_calls_setter_on_self?(arg, self_aliases)
      end
      if block = expr.inlined_block
        return true if stmts_call_setter_on_self?(block, self_aliases)
      end
      false
    end

    private def atomic_cow_type?(
      td : CIR::TypeDef,
      atomic_ivars : Hash(String, Set(String)),
      target_setters : Set(String),
    ) : Bool
      return false if atomic_ivars.empty?
      return false unless only_setter_ivar_writes?(td.name)

      snapshot_getters = collect_snapshot_getters(td.name, atomic_ivars)
      published_ivars = collect_published_ivars(td.name, atomic_ivars)
      mutated_params, published_params = collect_cow_param_summaries(td.name, atomic_ivars, target_setters)
      @mod.functions.none? do |fn|
        fn_has_unsafe_atomic_cow_use?(
          fn, td.name, atomic_ivars, snapshot_getters, target_setters,
          published_ivars, mutated_params, published_params
        )
      end
    end

    # Fixed-point discovery of methods returning a published snapshot from
    # `Atomic(T)#get`, `Atomic(T)#swap`, or another snapshot getter.
    private def collect_snapshot_getters(
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
    ) : Hash(String, Set(String))
      getters = {} of String => Set(String)

      changed = true
      while changed
        changed = false
        @mod.functions.each do |fn|
          next if fn.name == "initialize"
          next if getters[fn.owner]?.try(&.includes?(fn.name))

          var_types = collect_var_types(fn)
          atomic_locals = collect_atomic_locals(fn, target_type, atomic_ivars, var_types)
          published_locals = collect_published_snapshot_locals(
            fn, target_type, atomic_ivars, atomic_locals, getters, var_types
          )

          if fn_returns_snapshot?(
               fn, target_type, atomic_ivars, atomic_locals, getters, published_locals, var_types
             )
            (getters[fn.owner] ||= Set(String).new) << fn.name
            changed = true
          end
        end
      end

      getters
    end

    private def collect_atomic_locals(
      fn : CIR::Function,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      var_types : Hash(String, String),
    ) : Set(String)
      locals = Set(String).new
      var_types.each do |name, tname|
        next unless local_var_name?(name)
        if expr_type_matches_atomic?(tname, target_type)
          locals << name
        end
      end

      changed = true
      while changed
        changed = scan_atomic_locals_stmts(fn, fn.body, target_type, atomic_ivars, locals, var_types)
      end
      locals
    end

    private def scan_atomic_locals_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      locals : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      changed = false
      stmts.each do |stmt|
        if stmt.kind == "assign" && (target = stmt.target) && (expr = stmt.expr)
          if local_var_name?(target) && !locals.includes?(target)
            if atomic_holder_expr?(fn, expr, target_type, atomic_ivars, locals, var_types)
              locals << target
              changed = true
            end
          end
        end
        if cond = stmt.cond
          changed = true if scan_atomic_locals_expr(fn, cond, target_type, atomic_ivars, locals, var_types)
        end
        if expr = stmt.expr
          changed = true if scan_atomic_locals_expr(fn, expr, target_type, atomic_ivars, locals, var_types)
        end
        changed = true if scan_atomic_locals_stmts(fn, stmt.body, target_type, atomic_ivars, locals, var_types)
        changed = true if scan_atomic_locals_stmts(fn, stmt.else_body, target_type, atomic_ivars, locals, var_types)
        changed = true if scan_atomic_locals_stmts(fn, stmt.ensure_body, target_type, atomic_ivars, locals, var_types)
      end
      changed
    end

    private def scan_atomic_locals_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      locals : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      changed = false
      if target = expr.target
        changed = true if scan_atomic_locals_expr(fn, target, target_type, atomic_ivars, locals, var_types)
      end
      expr.args.each do |arg|
        changed = true if scan_atomic_locals_expr(fn, arg, target_type, atomic_ivars, locals, var_types)
      end
      if block = expr.inlined_block
        changed = true if scan_atomic_locals_stmts(fn, block, target_type, atomic_ivars, locals, var_types)
      end
      changed
    end

    private def expr_type_matches_atomic?(type_name : String, target_type : String) : Bool
      extract_atomic_inner_types(type_name).any? do |inner|
        resolve_atomic_target(inner) == target_type
      end
    end

    private def atomic_holder_expr?(
      fn : CIR::Function,
      expr : CIR::Expr,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      case expr.kind
      when "ivar"
        if name = expr.name
          norm = EscapeAnalyzer.normalize_ivar(name)
          return true if atomic_ivars[fn.owner]?.try(&.includes?(norm))
        end
        if resolved = resolve_expr_type(expr, var_types)
          return expr_type_matches_atomic?(resolved, target_type)
        end
        false
      when "var"
        if name = expr.name
          return true if atomic_locals.includes?(name)
        end
        if resolved = resolve_expr_type(expr, var_types)
          return expr_type_matches_atomic?(resolved, target_type)
        end
        false
      when "prim"
        case expr.op
        when CIR::PrimOp::NotNilChecked,
             CIR::PrimOp::UnionDowncastChecked,
             CIR::PrimOp::UnionDowncastNilable
          if inner = expr.target || expr.args.first?
            atomic_holder_expr?(fn, inner, target_type, atomic_ivars, atomic_locals, var_types)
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
            return atomic_holder_expr?(fn, target, target_type, atomic_ivars, atomic_locals, var_types)
          end
          return false
        end
        if resolved = resolve_expr_type(expr, var_types)
          return true if expr_type_matches_atomic?(resolved, target_type)
        end
        false
      else
        if resolved = resolve_expr_type(expr, var_types)
          expr_type_matches_atomic?(resolved, target_type)
        else
          false
        end
      end
    end

    private def collect_published_snapshot_locals(
      fn : CIR::Function,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      snapshot_getters : Hash(String, Set(String)),
      var_types : Hash(String, String),
    ) : Set(String)
      locals = Set(String).new
      changed = true
      while changed
        changed = scan_published_locals_stmts(
          fn, fn.body, target_type, atomic_ivars, atomic_locals, snapshot_getters, locals, var_types
        )
      end
      locals
    end

    private def scan_published_locals_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      snapshot_getters : Hash(String, Set(String)),
      published_locals : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      changed = false
      stmts.each do |stmt|
        if stmt.kind == "assign" && (target = stmt.target) && (expr = stmt.expr)
          if local_var_name?(target) && !published_locals.includes?(target)
            if expr_is_published_snapshot?(
                 fn, expr, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
               )
              published_locals << target
              changed = true
            end
          end
        end
        if cond = stmt.cond
          changed = true if scan_published_locals_expr(
                              fn, cond, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                            )
        end
        if expr = stmt.expr
          changed = true if scan_published_locals_expr(
                              fn, expr, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                            )
        end
        changed = true if scan_published_locals_stmts(
                            fn, stmt.body, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                          )
        changed = true if scan_published_locals_stmts(
                            fn, stmt.else_body, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                          )
        changed = true if scan_published_locals_stmts(
                            fn, stmt.ensure_body, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                          )
      end
      changed
    end

    private def scan_published_locals_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      snapshot_getters : Hash(String, Set(String)),
      published_locals : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      changed = false
      if target = expr.target
        changed = true if scan_published_locals_expr(
                            fn, target, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                          )
      end
      expr.args.each do |arg|
        changed = true if scan_published_locals_expr(
                            fn, arg, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                          )
      end
      if block = expr.inlined_block
        changed = true if scan_published_locals_stmts(
                            fn, block, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                          )
      end
      changed
    end

    private def expr_is_published_snapshot?(
      fn : CIR::Function,
      expr : CIR::Expr,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      snapshot_getters : Hash(String, Set(String)),
      published_locals : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      case expr.kind
      when "var"
        if name = expr.name
          published_locals.includes?(name)
        else
          false
        end
      when "prim"
        case expr.op
        when CIR::PrimOp::NotNilChecked,
             CIR::PrimOp::UnionDowncastChecked,
             CIR::PrimOp::UnionDowncastNilable
          if inner = expr.target || expr.args.first?
            expr_is_published_snapshot?(
              fn, inner, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
            )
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
            return expr_is_published_snapshot?(
              fn, target, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
            )
          end
          return false
        end

        if name == "get" || name == "swap" || name == "set" || name == "lazy_set"
          if target = expr.target
            if atomic_holder_expr?(fn, target, target_type, atomic_ivars, atomic_locals, var_types)
              return true
            end
          end
        end

        snapshot_getters.each do |getter_owner, method_names|
          next unless method_names.includes?(name)
          if target = expr.target
            return true if type_matches_owner?(fn, target, getter_owner, var_types)
          else
            return true if fn.owner == getter_owner
          end
        end

        if (block = expr.inlined_block) && !spawn_expr?(expr) && !execution_context_expr?(expr)
          return true if tail_returns_snapshot?(
                           fn, block, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                         )
        end

        false
      when "if"
        expr.args.any? do |branch|
          expr_is_published_snapshot?(
            fn, branch, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
          )
        end
      when "block"
        if block = expr.inlined_block
          tail_returns_snapshot?(
            fn, block, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
          )
        else
          false
        end
      else
        false
      end
    end

    private def fn_returns_snapshot?(
      fn : CIR::Function,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      snapshot_getters : Hash(String, Set(String)),
      published_locals : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      return true if has_explicit_snapshot_return?(
                       fn, fn.body, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                     )
      tail_returns_snapshot?(
        fn, fn.body, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
      )
    end

    private def has_explicit_snapshot_return?(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      snapshot_getters : Hash(String, Set(String)),
      published_locals : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      stmts.each do |stmt|
        if stmt.kind == "return"
          if expr = stmt.expr
            return true if expr_is_published_snapshot?(
                             fn, expr, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                           )
          end
        end
        if cond = stmt.cond
          return true if expr_has_explicit_snapshot_return?(
                           fn, cond, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                         )
        end
        if expr = stmt.expr
          return true if expr_has_explicit_snapshot_return?(
                           fn, expr, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                         )
        end
        return true if has_explicit_snapshot_return?(
                         fn, stmt.body, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                       )
        return true if has_explicit_snapshot_return?(
                         fn, stmt.else_body, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                       )
        return true if has_explicit_snapshot_return?(
                         fn, stmt.ensure_body, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                       )
      end
      false
    end

    private def expr_has_explicit_snapshot_return?(
      fn : CIR::Function,
      expr : CIR::Expr,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      snapshot_getters : Hash(String, Set(String)),
      published_locals : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      if target = expr.target
        return true if expr_has_explicit_snapshot_return?(
                         fn, target, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                       )
      end
      expr.args.each do |arg|
        return true if expr_has_explicit_snapshot_return?(
                         fn, arg, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                       )
      end
      if block = expr.inlined_block
        return true if has_explicit_snapshot_return?(
                         fn, block, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
                       )
      end
      false
    end

    private def tail_returns_snapshot?(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      snapshot_getters : Hash(String, Set(String)),
      published_locals : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      last = stmts.last?
      return false unless last

      case last.kind
      when "expr", "return", "assign"
        if expr = last.expr
          return expr_is_published_snapshot?(
            fn, expr, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
          )
        end
        false
      when "if", "try_ensure"
        tail_returns_snapshot?(
          fn, last.body, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
        ) || tail_returns_snapshot?(
          fn, last.else_body, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
        )
      when "sync"
        tail_returns_snapshot?(
          fn, last.body, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
        )
      else
        false
      end
    end

    private def collect_published_ivars(
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
    ) : Hash(String, Set(String))
      result = {} of String => Set(String)
      @mod.functions.each do |fn|
        var_types = collect_var_types(fn)
        atomic_locals = collect_atomic_locals(fn, target_type, atomic_ivars, var_types)
        scan_published_ivars_stmts(fn, fn.body, target_type, atomic_ivars, atomic_locals, var_types, result)
      end
      result
    end

    private def scan_published_ivars_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      var_types : Hash(String, String),
      result : Hash(String, Set(String)),
    ) : Nil
      stmts.each do |stmt|
        if cond = stmt.cond
          scan_published_ivars_expr(fn, cond, target_type, atomic_ivars, atomic_locals, var_types, result)
        end
        if expr = stmt.expr
          scan_published_ivars_expr(fn, expr, target_type, atomic_ivars, atomic_locals, var_types, result)
        end
        scan_published_ivars_stmts(fn, stmt.body, target_type, atomic_ivars, atomic_locals, var_types, result)
        scan_published_ivars_stmts(fn, stmt.else_body, target_type, atomic_ivars, atomic_locals, var_types, result)
        scan_published_ivars_stmts(fn, stmt.ensure_body, target_type, atomic_ivars, atomic_locals, var_types, result)
      end
    end

    private def scan_published_ivars_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      var_types : Hash(String, String),
      result : Hash(String, Set(String)),
    ) : Nil
      if target = expr.target
        scan_published_ivars_expr(fn, target, target_type, atomic_ivars, atomic_locals, var_types, result)
      end
      expr.args.each do |arg|
        scan_published_ivars_expr(fn, arg, target_type, atomic_ivars, atomic_locals, var_types, result)
      end
      if published_arg = atomic_publish_arg(fn, expr, target_type, atomic_ivars, atomic_locals, var_types)
        keys = collect_var_or_ivar_keys(published_arg)
        keys.each do |key|
          if key.starts_with?('@')
            (result[fn.owner] ||= Set(String).new) << key
          end
        end
      end
      if block = expr.inlined_block
        scan_published_ivars_stmts(fn, block, target_type, atomic_ivars, atomic_locals, var_types, result)
      end
    end

    private def collect_cow_param_summaries(
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      target_setters : Set(String),
    ) : Tuple(Hash(Tuple(String, String), Set(Int32)), Hash(Tuple(String, String), Set(Int32)))
      mutated = {} of Tuple(String, String) => Set(Int32)
      published = {} of Tuple(String, String) => Set(Int32)

      contexts = @mod.functions.map do |fn|
        var_types = collect_var_types(fn)
        atomic_locals = collect_atomic_locals(fn, target_type, atomic_ivars, var_types)
        aliases = {} of String => Set(Int32)
        fn.params.each_with_index do |p, idx|
          next if p.name.empty? || p.name.starts_with?('@')
          (aliases[p.name] ||= Set(Int32).new) << idx
        end
        collect_param_aliases_fixed_point(fn.body, aliases)
        {fn, var_types, atomic_locals, aliases}
      end

      changed = true
      while changed
        changed = false
        contexts.each do |fn, var_types, atomic_locals, aliases|
          key = {fn.owner, fn.name}
          mut_set = (mutated[key] ||= Set(Int32).new)
          pub_set = (published[key] ||= Set(Int32).new)
          before_mut = mut_set.size
          before_pub = pub_set.size

          scan_param_effects_stmts(
            fn, fn.body, target_type, atomic_ivars, atomic_locals, target_setters,
            var_types, aliases, mutated, published, mut_set, pub_set
          )

          changed = true if mut_set.size != before_mut || pub_set.size != before_pub
        end
      end

      mutated.reject! { |_, s| s.empty? }
      published.reject! { |_, s| s.empty? }
      {mutated, published}
    end

    private def collect_param_aliases_fixed_point(
      stmts : Array(CIR::Stmt),
      aliases : Hash(String, Set(Int32)),
    ) : Nil
      changed = true
      while changed
        changed = scan_param_aliases_stmts(stmts, aliases)
      end
    end

    private def scan_param_aliases_stmts(
      stmts : Array(CIR::Stmt),
      aliases : Hash(String, Set(Int32)),
    ) : Bool
      changed = false
      stmts.each do |stmt|
        if stmt.kind == "assign" && (target = stmt.target) && (expr = stmt.expr)
          if local_var_name?(target)
            rhs_keys = collect_var_or_ivar_keys(expr)
            rhs_keys.each do |rk|
              if idxs = aliases[rk]?
                dst = (aliases[target] ||= Set(Int32).new)
                before = dst.size
                dst.concat(idxs)
                changed = true if dst.size != before
              end
            end
          end
        end
        if cond = stmt.cond
          changed = true if scan_param_aliases_expr(cond, aliases)
        end
        if expr = stmt.expr
          changed = true if scan_param_aliases_expr(expr, aliases)
        end
        changed = true if scan_param_aliases_stmts(stmt.body, aliases)
        changed = true if scan_param_aliases_stmts(stmt.else_body, aliases)
        changed = true if scan_param_aliases_stmts(stmt.ensure_body, aliases)
      end
      changed
    end

    private def scan_param_aliases_expr(
      expr : CIR::Expr,
      aliases : Hash(String, Set(Int32)),
    ) : Bool
      changed = false
      if target = expr.target
        changed = true if scan_param_aliases_expr(target, aliases)
      end
      expr.args.each do |arg|
        changed = true if scan_param_aliases_expr(arg, aliases)
      end
      if block = expr.inlined_block
        changed = true if scan_param_aliases_stmts(block, aliases)
      end
      changed
    end

    private def scan_param_effects_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      target_setters : Set(String),
      var_types : Hash(String, String),
      aliases : Hash(String, Set(Int32)),
      all_mutated : Hash(Tuple(String, String), Set(Int32)),
      all_published : Hash(Tuple(String, String), Set(Int32)),
      cur_mut : Set(Int32),
      cur_pub : Set(Int32),
    ) : Nil
      stmts.each do |stmt|
        if cond = stmt.cond
          scan_param_effects_expr(
            fn, cond, target_type, atomic_ivars, atomic_locals, target_setters,
            var_types, aliases, all_mutated, all_published, cur_mut, cur_pub
          )
        end
        if expr = stmt.expr
          scan_param_effects_expr(
            fn, expr, target_type, atomic_ivars, atomic_locals, target_setters,
            var_types, aliases, all_mutated, all_published, cur_mut, cur_pub
          )
        end
        scan_param_effects_stmts(
          fn, stmt.body, target_type, atomic_ivars, atomic_locals, target_setters,
          var_types, aliases, all_mutated, all_published, cur_mut, cur_pub
        )
        scan_param_effects_stmts(
          fn, stmt.else_body, target_type, atomic_ivars, atomic_locals, target_setters,
          var_types, aliases, all_mutated, all_published, cur_mut, cur_pub
        )
        scan_param_effects_stmts(
          fn, stmt.ensure_body, target_type, atomic_ivars, atomic_locals, target_setters,
          var_types, aliases, all_mutated, all_published, cur_mut, cur_pub
        )
      end
    end

    private def scan_param_effects_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      target_setters : Set(String),
      var_types : Hash(String, String),
      aliases : Hash(String, Set(Int32)),
      all_mutated : Hash(Tuple(String, String), Set(Int32)),
      all_published : Hash(Tuple(String, String), Set(Int32)),
      cur_mut : Set(Int32),
      cur_pub : Set(Int32),
    ) : Nil
      if target = expr.target
        scan_param_effects_expr(
          fn, target, target_type, atomic_ivars, atomic_locals, target_setters,
          var_types, aliases, all_mutated, all_published, cur_mut, cur_pub
        )
      end
      expr.args.each do |arg|
        scan_param_effects_expr(
          fn, arg, target_type, atomic_ivars, atomic_locals, target_setters,
          var_types, aliases, all_mutated, all_published, cur_mut, cur_pub
        )
      end

      if expr.kind == "call" && (name = expr.name)
        if setter_call_name?(name) &&
           call_targets_type?(fn, expr, target_type, target_setters, var_types)
          if recv = expr.target
            collect_var_or_ivar_keys(recv).each do |rk|
              if idxs = aliases[rk]?
                cur_mut.concat(idxs)
              end
            end
          end
        end

        if published_arg = atomic_publish_arg(fn, expr, target_type, atomic_ivars, atomic_locals, var_types)
          collect_var_or_ivar_keys(published_arg).each do |ak|
            if idxs = aliases[ak]?
              cur_pub.concat(idxs)
            end
          end
        end

        expr.args.each_with_index do |arg, idx|
          if callee_mutates_param?(fn, expr, name, idx, var_types, all_mutated)
            collect_var_or_ivar_keys(arg).each do |ak|
              if p_idxs = aliases[ak]?
                cur_mut.concat(p_idxs)
              end
            end
          end
          if callee_publishes_param?(fn, expr, name, idx, var_types, all_published)
            collect_var_or_ivar_keys(arg).each do |ak|
              if p_idxs = aliases[ak]?
                cur_pub.concat(p_idxs)
              end
            end
          end
        end
      end

      if block = expr.inlined_block
        scan_param_effects_stmts(
          fn, block, target_type, atomic_ivars, atomic_locals, target_setters,
          var_types, aliases, all_mutated, all_published, cur_mut, cur_pub
        )
      end
    end

    private def callee_mutates_param?(
      fn : CIR::Function,
      expr : CIR::Expr,
      method_name : String,
      arg_idx : Int32,
      var_types : Hash(String, String),
      mutated_params : Hash(Tuple(String, String), Set(Int32)),
    ) : Bool
      return false if mutated_params.empty?
      target = expr.target
      if target.nil? || target.kind == "self" || (target.kind == "var" && target.name == "self")
        return true if mutated_params[{fn.owner, method_name}]?.try(&.includes?(arg_idx))
        if target.nil?
          return true if mutated_params[{"Program", method_name}]?.try(&.includes?(arg_idx))
          return true if mutated_params[{"", method_name}]?.try(&.includes?(arg_idx))
          mutated_params.each do |(owner, mname), idxs|
            return true if mname == method_name && idxs.includes?(arg_idx)
          end
        end
        return false
      end

      recv_type = resolve_expr_type(target, var_types)
      if recv_type && !recv_type.empty? && recv_type != "Unknown"
        EscapeAnalyzer.unwrap_union_members(recv_type).each do |member|
          next if member == "Nil"
          base = EscapeAnalyzer.base_type_name(member).lstrip(':')
          return true if mutated_params[{base, method_name}]?.try(&.includes?(arg_idx))
          return true if mutated_params[{member, method_name}]?.try(&.includes?(arg_idx))
          if resolved = resolve_atomic_target(base)
            return true if mutated_params[{resolved, method_name}]?.try(&.includes?(arg_idx))
          end
        end
        return false
      end

      if tname = target.name
        return true if mutated_params[{tname, method_name}]?.try(&.includes?(arg_idx))
        if resolved = resolve_atomic_target(tname)
          return true if mutated_params[{resolved, method_name}]?.try(&.includes?(arg_idx))
        end
      end

      mutated_params.any? do |(_, mname), idxs|
        mname == method_name && idxs.includes?(arg_idx)
      end
    end

    private def callee_publishes_param?(
      fn : CIR::Function,
      expr : CIR::Expr,
      method_name : String,
      arg_idx : Int32,
      var_types : Hash(String, String),
      published_params : Hash(Tuple(String, String), Set(Int32)),
    ) : Bool
      return false if published_params.empty?
      target = expr.target
      if target.nil? || target.kind == "self" || (target.kind == "var" && target.name == "self")
        return true if published_params[{fn.owner, method_name}]?.try(&.includes?(arg_idx))
        if target.nil?
          return true if published_params[{"Program", method_name}]?.try(&.includes?(arg_idx))
          return true if published_params[{"", method_name}]?.try(&.includes?(arg_idx))
        end
        return false
      end

      recv_type = resolve_expr_type(target, var_types)
      if recv_type && !recv_type.empty? && recv_type != "Unknown"
        EscapeAnalyzer.unwrap_union_members(recv_type).each do |member|
          next if member == "Nil"
          base = EscapeAnalyzer.base_type_name(member).lstrip(':')
          return true if published_params[{base, method_name}]?.try(&.includes?(arg_idx))
          return true if published_params[{member, method_name}]?.try(&.includes?(arg_idx))
          if resolved = resolve_atomic_target(base)
            return true if published_params[{resolved, method_name}]?.try(&.includes?(arg_idx))
          end
        end
        return false
      end

      if tname = target.name
        return true if published_params[{tname, method_name}]?.try(&.includes?(arg_idx))
        if resolved = resolve_atomic_target(tname)
          return true if published_params[{resolved, method_name}]?.try(&.includes?(arg_idx))
        end
      end

      false
    end

    private def fn_has_unsafe_atomic_cow_use?(
      fn : CIR::Function,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      snapshot_getters : Hash(String, Set(String)),
      target_setters : Set(String),
      published_ivars : Hash(String, Set(String)),
      mutated_params : Hash(Tuple(String, String), Set(Int32)),
      published_params : Hash(Tuple(String, String), Set(Int32)),
    ) : Bool
      var_types = collect_var_types(fn)
      atomic_locals = collect_atomic_locals(fn, target_type, atomic_ivars, var_types)
      published_locals = collect_published_snapshot_locals(
        fn, target_type, atomic_ivars, atomic_locals, snapshot_getters, var_types
      )
      owner_published_ivars = published_ivars[fn.owner]? || Set(String).new
      state = CowFlowState.new(published_vars: owner_published_ivars.dup)

      scan_cow_stmts_unsafe?(
        fn, fn.body, target_type, atomic_ivars, atomic_locals, snapshot_getters,
        published_locals, target_setters, var_types, state, in_spawn: false,
        owner_published_ivars: owner_published_ivars,
        mutated_params: mutated_params,
        published_params: published_params,
      )
    end

    private def scan_cow_stmts_unsafe?(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      snapshot_getters : Hash(String, Set(String)),
      published_locals : Set(String),
      target_setters : Set(String),
      var_types : Hash(String, String),
      state : CowFlowState,
      in_spawn : Bool,
      owner_published_ivars : Set(String),
      mutated_params : Hash(Tuple(String, String), Set(Int32)),
      published_params : Hash(Tuple(String, String), Set(Int32)),
    ) : Bool
      stmts.each do |stmt|
        case stmt.kind
        when "spawn"
          if cond = stmt.cond
            return true if scan_cow_expr_unsafe?(
                             fn, cond, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                             published_locals, target_setters, var_types, state, in_spawn,
                             owner_published_ivars, mutated_params, published_params
                           )
          end
          spawn_state = state.dup
          if expr = stmt.expr
            return true if scan_cow_expr_unsafe?(
                             fn, expr, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                             published_locals, target_setters, var_types, spawn_state, in_spawn: true,
                             owner_published_ivars: owner_published_ivars,
                             mutated_params: mutated_params,
                             published_params: published_params,
                           )
          end
          return true if scan_cow_stmts_unsafe?(
                           fn, stmt.body, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                           published_locals, target_setters, var_types, spawn_state, in_spawn: true,
                           owner_published_ivars: owner_published_ivars,
                           mutated_params: mutated_params,
                           published_params: published_params,
                         )
          state.seen_spawn_or_send = true
        when "channel_send"
          if cond = stmt.cond
            return true if scan_cow_expr_unsafe?(
                             fn, cond, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                             published_locals, target_setters, var_types, state, in_spawn,
                             owner_published_ivars, mutated_params, published_params
                           )
          end
          if expr = stmt.expr
            return true if scan_cow_expr_unsafe?(
                             fn, expr, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                             published_locals, target_setters, var_types, state, in_spawn,
                             owner_published_ivars, mutated_params, published_params
                           )
          end
          state.seen_spawn_or_send = true
        when "if"
          if cond = stmt.cond
            return true if scan_cow_expr_unsafe?(
                             fn, cond, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                             published_locals, target_setters, var_types, state, in_spawn,
                             owner_published_ivars, mutated_params, published_params
                           )
          end
          then_state = state.dup
          return true if scan_cow_stmts_unsafe?(
                           fn, stmt.body, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                           published_locals, target_setters, var_types, then_state, in_spawn,
                           owner_published_ivars, mutated_params, published_params
                         )
          else_state = state.dup
          return true if scan_cow_stmts_unsafe?(
                           fn, stmt.else_body, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                           published_locals, target_setters, var_types, else_state, in_spawn,
                           owner_published_ivars, mutated_params, published_params
                         )
          state.merge_from(then_state)
          state.merge_from(else_state)
        when "try_ensure"
          body_state = state.dup
          return true if scan_cow_stmts_unsafe?(
                           fn, stmt.body, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                           published_locals, target_setters, var_types, body_state, in_spawn,
                           owner_published_ivars, mutated_params, published_params
                         )
          else_state = state.dup
          return true if scan_cow_stmts_unsafe?(
                           fn, stmt.else_body, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                           published_locals, target_setters, var_types, else_state, in_spawn,
                           owner_published_ivars, mutated_params, published_params
                         )
          state.merge_from(body_state)
          state.merge_from(else_state)
          return true if scan_cow_stmts_unsafe?(
                           fn, stmt.ensure_body, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                           published_locals, target_setters, var_types, state, in_spawn,
                           owner_published_ivars, mutated_params, published_params
                         )
        when "while"
          # Run two iterations to catch loop-carried publish/send before mutate.
          2.times do
            if cond = stmt.cond
              return true if scan_cow_expr_unsafe?(
                               fn, cond, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                               published_locals, target_setters, var_types, state, in_spawn,
                               owner_published_ivars, mutated_params, published_params
                             )
            end
            body_state = state.dup
            return true if scan_cow_stmts_unsafe?(
                             fn, stmt.body, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                             published_locals, target_setters, var_types, body_state, in_spawn,
                             owner_published_ivars, mutated_params, published_params
                           )
            state.merge_from(body_state)
          end
        else
          if cond = stmt.cond
            return true if scan_cow_expr_unsafe?(
                             fn, cond, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                             published_locals, target_setters, var_types, state, in_spawn,
                             owner_published_ivars, mutated_params, published_params
                           )
          end
          if expr = stmt.expr
            return true if scan_cow_expr_unsafe?(
                             fn, expr, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                             published_locals, target_setters, var_types, state, in_spawn,
                             owner_published_ivars, mutated_params, published_params
                           )
          end
          if (stmt.kind == "assign" || stmt.kind == "ivar_assign") &&
             (target = stmt.target) && (expr = stmt.expr)
            record_cow_assign_alias(
              fn, target, expr, state, target_type, atomic_ivars, atomic_locals, var_types, owner_published_ivars
            )
          end
          return true if scan_cow_stmts_unsafe?(
                           fn, stmt.body, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                           published_locals, target_setters, var_types, state, in_spawn,
                           owner_published_ivars, mutated_params, published_params
                         )
          return true if scan_cow_stmts_unsafe?(
                           fn, stmt.else_body, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                           published_locals, target_setters, var_types, state, in_spawn,
                           owner_published_ivars, mutated_params, published_params
                         )
          return true if scan_cow_stmts_unsafe?(
                           fn, stmt.ensure_body, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                           published_locals, target_setters, var_types, state, in_spawn,
                           owner_published_ivars, mutated_params, published_params
                         )
        end
      end

      false
    end

    private def scan_cow_expr_unsafe?(
      fn : CIR::Function,
      expr : CIR::Expr,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      snapshot_getters : Hash(String, Set(String)),
      published_locals : Set(String),
      target_setters : Set(String),
      var_types : Hash(String, String),
      state : CowFlowState,
      in_spawn : Bool,
      owner_published_ivars : Set(String),
      mutated_params : Hash(Tuple(String, String), Set(Int32)),
      published_params : Hash(Tuple(String, String), Set(Int32)),
    ) : Bool
      is_spawn = spawn_expr?(expr) || execution_context_expr?(expr)
      is_send = channel_send_expr?(expr, var_types)

      if target = expr.target
        return true if scan_cow_expr_unsafe?(
                         fn, target, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                         published_locals, target_setters, var_types, state, in_spawn,
                         owner_published_ivars, mutated_params, published_params
                       )
      end

      expr.args.each do |arg|
        return true if scan_cow_expr_unsafe?(
                         fn, arg, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                         published_locals, target_setters, var_types, state, in_spawn,
                         owner_published_ivars, mutated_params, published_params
                       )
      end

      if expr.kind == "call" && (name = expr.name)
        if mutating_call_on_snapshot?(name)
          if (recv = expr.target) &&
             expr_is_published_snapshot?(
               fn, recv, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
             )
            return true
          end
        end

        if setter_call_name?(name) &&
           call_targets_type?(fn, expr, target_type, target_setters, var_types)
          return true if in_spawn || state.seen_spawn_or_send
          if recv = expr.target
            if collect_var_or_ivar_keys(recv).any? { |k| state.published_vars.includes?(k) }
              return true
            end
          end
        end

        expr.args.each_with_index do |arg, idx|
          arg_keys = collect_var_or_ivar_keys(arg)
          arg_is_published = expr_is_published_snapshot?(
            fn, arg, target_type, atomic_ivars, atomic_locals, snapshot_getters, published_locals, var_types
          ) || arg_keys.any? { |k| state.published_vars.includes?(k) }

          if arg_is_published && callee_mutates_param?(fn, expr, name, idx, var_types, mutated_params)
            return true
          end
          if callee_publishes_param?(fn, expr, name, idx, var_types, published_params)
            arg_keys.each { |k| state.mark_published(k) }
          end
        end

        if published_arg = atomic_publish_arg(fn, expr, target_type, atomic_ivars, atomic_locals, var_types)
          collect_var_or_ivar_keys(published_arg).each do |arg_key|
            state.mark_published(arg_key)
          end
        end
      end

      if block = expr.inlined_block
        if is_spawn
          block_state = state.dup
          return true if scan_cow_stmts_unsafe?(
                           fn, block, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                           published_locals, target_setters, var_types, block_state, in_spawn: true,
                           owner_published_ivars: owner_published_ivars,
                           mutated_params: mutated_params,
                           published_params: published_params,
                         )
        else
          return true if scan_cow_stmts_unsafe?(
                           fn, block, target_type, atomic_ivars, atomic_locals, snapshot_getters,
                           published_locals, target_setters, var_types, state, in_spawn,
                           owner_published_ivars, mutated_params, published_params
                         )
        end
      end

      state.seen_spawn_or_send = true if is_spawn || is_send
      false
    end

    private def atomic_publish_arg(
      fn : CIR::Function,
      expr : CIR::Expr,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      var_types : Hash(String, String),
    ) : CIR::Expr?
      return nil unless expr.kind == "call"
      name = expr.name || return nil
      target = expr.target

      case name
      when "set", "swap", "lazy_set"
        return nil unless target
        return expr.args.first? if atomic_holder_expr?(fn, target, target_type, atomic_ivars, atomic_locals, var_types)
      when "compare_and_set"
        return nil unless target
        return expr.args[1]? if atomic_holder_expr?(fn, target, target_type, atomic_ivars, atomic_locals, var_types)
      when "new"
        if expr_type_matches_atomic?(expr.type_name, target_type)
          return expr.args.first?
        end
        if target && (tname = target.name) && expr_type_matches_atomic?(tname, target_type)
          return expr.args.first?
        end
      end

      nil
    end

    private def call_targets_type?(
      fn : CIR::Function,
      expr : CIR::Expr,
      target_type : String,
      target_setters : Set(String),
      var_types : Hash(String, String),
    ) : Bool
      name = expr.name || return false
      if target = expr.target
        tname = resolve_expr_type(target, var_types)
        if tname.nil? || tname.empty? || tname == "Unknown"
          if rname = target.name
            return false if @types_by_name.has_key?(rname) && rname != target_type
          end
          return target_setters.includes?(name)
        end
        EscapeAnalyzer.unwrap_union_members(tname).any? do |member|
          next false if member == "Nil"
          resolved_matches_type?(member, target_type)
        end
      else
        fn.owner == target_type
      end
    end

    private def collect_var_or_ivar_keys(expr : CIR::Expr, acc : Set(String) = Set(String).new) : Set(String)
      case expr.kind
      when "var"
        if name = expr.name
          acc << name
        end
      when "ivar"
        if name = expr.name
          acc << EscapeAnalyzer.normalize_ivar(name)
        end
      when "prim"
        case expr.op
        when CIR::PrimOp::NotNilChecked,
             CIR::PrimOp::UnionDowncastChecked,
             CIR::PrimOp::UnionDowncastNilable
          if inner = expr.target || expr.args.first?
            collect_var_or_ivar_keys(inner, acc)
          end
        end
      when "call"
        if expr.name == "not_nil!" || expr.name == "as"
          if target = expr.target
            collect_var_or_ivar_keys(target, acc)
          end
        elsif expr.name.in?("set", "lazy_set")
          if arg = expr.args.first?
            collect_var_or_ivar_keys(arg, acc)
          end
        end
      when "if"
        expr.args.each do |branch|
          collect_var_or_ivar_keys(branch, acc)
        end
      end
      acc
    end

    private def record_cow_assign_alias(
      fn : CIR::Function,
      target : String,
      expr : CIR::Expr,
      state : CowFlowState,
      target_type : String,
      atomic_ivars : Hash(String, Set(String)),
      atomic_locals : Set(String),
      var_types : Hash(String, String),
      owner_published_ivars : Set(String),
    ) : Nil
      return if target.starts_with?("@@") || target.starts_with?('$')
      is_ivar = target.starts_with?('@')
      lhs_key = is_ivar ? EscapeAnalyzer.normalize_ivar(target) : target

      if expr.kind == "call" && expr.name == "new"
        state.kill_var_on_fresh_alloc(lhs_key)
        return
      end

      if expr.kind == "call" && expr.name.in?("set", "lazy_set") && (recv = expr.target) &&
         atomic_holder_expr?(fn, recv, target_type, atomic_ivars, atomic_locals, var_types)
        state.mark_published(lhs_key)
      end

      collect_var_or_ivar_keys(expr).each do |rhs_key|
        state.add_alias(lhs_key, rhs_key)
      end
    end
  end
end
