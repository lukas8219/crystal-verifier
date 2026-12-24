require "../cir"
require "./escape_analyzer"
require "./lock_graph"

module CrystalVerifier::Analysis
  # Interprocedural caller lock-set propagation (conservative greatest fixed-point
  # must-analysis).
  #
  # Computes a mapping `fn.id => Set(normalized self lock names)` containing only
  # non-empty sets of `self` locks guaranteed to be held on EVERY call path into
  # `fn`.
  class LockPropagation
    private record CallEdge, caller_id : String, callsite_locks : Set(String)

    def initialize(@mod : CIR::Module)
      @types_by_name = {} of String => CIR::TypeDef
      @funcs_by_id = {} of String => CIR::Function
      @funcs_by_owner_and_name = {} of Tuple(String, String) => Array(CIR::Function)

      @incoming = {} of String => Array(CallEdge)
      @externally_callable = Set(String).new

      @mod.types.each { |td| @types_by_name[td.name] = td }
      @mod.functions.each do |fn|
        @funcs_by_id[fn.id] = fn
        (@funcs_by_owner_and_name[{fn.owner, fn.name}] ||= [] of CIR::Function) << fn
      end
    end

    def self.compute(mod : CIR::Module) : Hash(String, Set(String))
      new(mod).compute
    end

    def compute : Hash(String, Set(String))
      @incoming.clear
      @externally_callable.clear

      @mod.functions.each do |caller_fn|
        collect_external_from_calls_list(caller_fn)
        var_types, local_vars = collect_fn_var_types_and_locals(caller_fn)
        walk_stmts(caller_fn, caller_fn.body, var_types, local_vars, Set(String).new)
      end

      # Greatest fixed-point must-intersection:
      # `nil` denotes Top (unconstrained); `Set(String)` denotes concrete held locks.
      in_locks = {} of String => Set(String)?
      eligible = [] of CIR::Function

      @mod.functions.each do |fn|
        edges = @incoming[fn.id]?
        has_non_self_edge = edges ? edges.any? { |e| e.caller_id != fn.id } : false

        if fn.name == "initialize" || @externally_callable.includes?(fn.id) || !has_non_self_edge
          in_locks[fn.id] = Set(String).new
        else
          in_locks[fn.id] = nil # Top
          eligible << fn
        end
      end

      changed = true
      while changed
        changed = false
        eligible.each do |fn|
          edges = @incoming[fn.id]
          non_self_edges = edges.select { |e| e.caller_id != fn.id }
          active_edges = non_self_edges.empty? ? edges : non_self_edges

          next_set : Set(String)? = nil
          active_edges.each do |edge|
            caller_locks = in_locks[edge.caller_id]?
            next if caller_locks.nil?

            edge_locks = caller_locks | edge.callsite_locks
            if ns = next_set
              next_set = ns & edge_locks
            else
              next_set = edge_locks
            end
            break if next_set.try(&.empty?)
          end

          current = in_locks[fn.id]
          if next_set != current
            in_locks[fn.id] = next_set
            changed = true
          end
        end
      end

      # Nodes remaining at Top (nil) belong to unreachable cycles with no pinned
      # entry point. Never claim locks for them, and conservatively intersect
      # any reached node with the callsite locks from edges exiting such cycles.
      unresolved = Set(String).new
      in_locks.each do |id, locks|
        unresolved << id if locks.nil?
      end

      unless unresolved.empty?
        eligible.each do |fn|
          next if unresolved.includes?(fn.id)
          cur = in_locks[fn.id]
          next unless cur && !cur.empty?

          @incoming[fn.id].each do |edge|
            next unless unresolved.includes?(edge.caller_id)
            cur = cur & edge.callsite_locks
            break if cur.empty?
          end
          in_locks[fn.id] = cur
        end
      end

      result = {} of String => Set(String)
      in_locks.each do |id, locks|
        if locks && !locks.empty?
          result[id] = locks
        end
      end
      result
    end

    private def collect_external_from_calls_list(caller_fn : CIR::Function) : Nil
      caller_fn.calls.each do |call_str|
        if fn = @funcs_by_id[call_str]?
          @externally_callable << fn.id if fn.owner != caller_fn.owner
          next
        end

        if idx = call_str.rindex('#')
          call_owner = call_str[0...idx]
          call_mname = call_str[(idx + 1)..]
          next if call_owner.empty? || call_mname.empty?
          next if call_owner == "self" || call_owner == caller_fn.owner

          mark_external_by_owner_name(call_owner, call_mname)
          base_owner = EscapeAnalyzer.base_type_name(call_owner)
          mark_external_by_owner_name(base_owner, call_mname) if base_owner != call_owner
        end
      end
    end

    private def mark_external_by_owner_name(owner : String, method_name : String) : Nil
      if candidates = @funcs_by_owner_and_name[{owner, method_name}]?
        candidates.each { |fn| @externally_callable << fn.id }
      end
    end

    private def mark_external_matching(owner : String, method_name : String, arg_count : Int32) : Nil
      resolve_overloads(owner, method_name, arg_count).each do |fn|
        @externally_callable << fn.id
      end
    end

    private def resolve_overloads(owner : String, method_name : String, arg_count : Int32) : Array(CIR::Function)
      candidates = @funcs_by_owner_and_name[{owner, method_name}]?
      return [] of CIR::Function unless candidates && !candidates.empty?

      exact = candidates.select { |f| f.params.size == arg_count }
      exact.empty? ? candidates : exact
    end

    private def walk_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      local_vars : Set(String),
      held_self_locks : Set(String),
    ) : Nil
      stmts.each do |stmt|
        if stmt.kind == "sync"
          if cond = stmt.cond
            walk_expr(fn, cond, var_types, local_vars, held_self_locks)
          end
          if expr = stmt.expr
            walk_expr(fn, expr, var_types, local_vars, held_self_locks)
          end

          raw_lock = stmt.lock_name || "@lock"
          next_locks = if self_lock_ref?(raw_lock, local_vars)
                         held_self_locks | Set{LockGraph.normalize_lock_name(raw_lock)}
                       else
                         held_self_locks
                       end
          walk_stmts(fn, stmt.body, var_types, local_vars, next_locks)
          next
        end

        if stmt.kind == "spawn"
          if cond = stmt.cond
            walk_expr(fn, cond, var_types, local_vars, held_self_locks)
          end
          empty_locks = Set(String).new
          if expr = stmt.expr
            walk_expr(fn, expr, var_types, local_vars, empty_locks)
          end
          walk_stmts(fn, stmt.body, var_types, local_vars, empty_locks)
          walk_stmts(fn, stmt.else_body, var_types, local_vars, held_self_locks)
          walk_stmts(fn, stmt.ensure_body, var_types, local_vars, held_self_locks)
          next
        end

        if cond = stmt.cond
          walk_expr(fn, cond, var_types, local_vars, held_self_locks)
        end
        if expr = stmt.expr
          walk_expr(fn, expr, var_types, local_vars, held_self_locks)
        end

        walk_stmts(fn, stmt.body, var_types, local_vars, held_self_locks)
        walk_stmts(fn, stmt.else_body, var_types, local_vars, held_self_locks)
        walk_stmts(fn, stmt.ensure_body, var_types, local_vars, held_self_locks)
      end
    end

    private def walk_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      local_vars : Set(String),
      held_self_locks : Set(String),
    ) : Nil
      is_spawn = expr.kind == "call" && expr.name == "spawn"

      if expr.kind == "call"
        handle_call(fn, expr, var_types, held_self_locks)
      end

      if target = expr.target
        walk_expr(fn, target, var_types, local_vars, held_self_locks)
      end

      arg_locks = is_spawn ? Set(String).new : held_self_locks
      expr.args.each do |arg|
        walk_expr(fn, arg, var_types, local_vars, arg_locks)
      end

      if block = expr.inlined_block
        block_locks = is_spawn ? Set(String).new : held_self_locks
        walk_stmts(fn, block, var_types, local_vars, block_locks)
      end
    end

    private def handle_call(
      caller_fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      held_self_locks : Set(String),
    ) : Nil
      method_name = expr.name
      return unless method_name && !method_name.empty?

      target = expr.target
      if self_call_target?(target)
        callees = resolve_overloads(caller_fn.owner, method_name, expr.args.size)
        callees.each do |callee_fn|
          next if callee_fn.name == "initialize"
          (@incoming[callee_fn.id] ||= [] of CallEdge) << CallEdge.new(caller_fn.id, held_self_locks.dup)
        end
        return
      end

      return unless target

      recv_type = resolve_expr_type(target, caller_fn.owner, var_types)
      if !recv_type.empty? && recv_type != "Unknown"
        base_type = EscapeAnalyzer.base_type_name(recv_type)
        mark_external_matching(base_type, method_name, expr.args.size)
        mark_external_matching(recv_type, method_name, expr.args.size) if recv_type != base_type
      end

      if tname = target.name
        if !tname.empty? && tname != "self"
          mark_external_matching(tname, method_name, expr.args.size)
        end
      end
    end

    private def self_call_target?(target : CIR::Expr?) : Bool
      return true if target.nil?
      target.kind == "var" && target.name == "self"
    end

    private def self_lock_ref?(raw_lock : String, local_vars : Set(String)) : Bool
      trimmed = raw_lock.strip
      return true if trimmed.starts_with?('@') || trimmed.starts_with?("self.")
      return false if trimmed.includes?('.')
      !local_vars.includes?(trimmed)
    end

    private def resolve_expr_type(
      expr : CIR::Expr,
      owner : String,
      var_types : Hash(String, String),
    ) : String
      if !expr.type_name.empty? && expr.type_name != "Unknown"
        return expr.type_name
      end
      if name = expr.name
        if t = var_types[name]?
          return t
        end
        if name.starts_with?('@')
          if td = @types_by_name[owner]?
            norm = EscapeAnalyzer.normalize_ivar(name)
            if field = td.fields.find { |f| EscapeAnalyzer.normalize_ivar(f.name) == norm }
              return field.type_name
            end
          end
        end
      end
      ""
    end

    private def collect_fn_var_types_and_locals(fn : CIR::Function) : Tuple(Hash(String, String), Set(String))
      types = {} of String => String
      locals = Set(String).new
      fn.params.each do |p|
        locals << p.name unless p.name.starts_with?('@')
        if !p.type_name.empty? && p.type_name != "Unknown"
          types[p.name] = p.type_name
        end
      end
      if td = @types_by_name[fn.owner]?
        td.fields.each do |f|
          if !f.type_name.empty? && f.type_name != "Unknown"
            types[EscapeAnalyzer.normalize_ivar(f.name)] = f.type_name
          end
        end
      end
      scan_var_types_and_locals(fn.body, types, locals)
      {types, locals}
    end

    private def scan_var_types_and_locals(stmts : Array(CIR::Stmt), types : Hash(String, String), locals : Set(String)) : Nil
      stmts.each do |stmt|
        if target = stmt.target
          if stmt.kind == "assign" && !target.starts_with?('@') && !target.starts_with?('$')
            locals << target
          end
          if expr = stmt.expr
            if !expr.type_name.empty? && expr.type_name != "Unknown"
              types[target] ||= expr.type_name
            end
          end
        end
        if cond = stmt.cond
          scan_expr_var_types_and_locals(cond, types, locals)
        end
        if expr = stmt.expr
          scan_expr_var_types_and_locals(expr, types, locals)
        end
        scan_var_types_and_locals(stmt.body, types, locals)
        scan_var_types_and_locals(stmt.else_body, types, locals)
        scan_var_types_and_locals(stmt.ensure_body, types, locals)
      end
    end

    private def scan_expr_var_types_and_locals(expr : CIR::Expr, types : Hash(String, String), locals : Set(String)) : Nil
      if target = expr.target
        scan_expr_var_types_and_locals(target, types, locals)
      end
      expr.args.each do |arg|
        scan_expr_var_types_and_locals(arg, types, locals)
      end
      if block = expr.inlined_block
        scan_var_types_and_locals(block, types, locals)
      end
    end
  end
end
