require "../cir"
require "./escape_analyzer"
require "./lock_graph"

module CrystalVerifier::Analysis
  # Summary of locks guaranteed to be held at EVERY `yield` site of a method
  # `{owner, method_name}` (must-intersection across all yield sites and all
  # yielding overloads).
  struct YieldLockSummary
    property self_locks : Set(String)
    property param_lock_indices : Set(Int32)

    def initialize(
      @self_locks : Set(String) = Set(String).new,
      @param_lock_indices : Set(Int32) = Set(Int32).new,
    )
    end

    def empty? : Bool
      @self_locks.empty? && @param_lock_indices.empty?
    end
  end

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
      @parents_map = {} of String => Array(String)
      @descendants = {} of String => Array(String)

      @incoming = {} of String => Array(CallEdge)
      @externally_callable = Set(String).new
      @yield_locks = {} of Tuple(String, String) => YieldLockSummary

      @mod.types.each do |td|
        @types_by_name[td.name] = td
        if parents = td.parents
          @parents_map[td.name] = parents
          parents.each do |p|
            (@descendants[p] ||= [] of String) << td.name
          end
        end
      end
      @mod.functions.each do |fn|
        @funcs_by_id[fn.id] = fn
        (@funcs_by_owner_and_name[{fn.owner, fn.name}] ||= [] of CIR::Function) << fn
      end
    end

    def self.compute(mod : CIR::Module, skip_callers : Set(String) = Set(String).new) : Hash(String, Set(String))
      new(mod).compute(skip_callers: skip_callers)
    end

    def self.compute_yield_locks(mod : CIR::Module) : Hash(Tuple(String, String), YieldLockSummary)
      new(mod).compute_yield_locks
    end

    def self.resolve_block_locks(
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      local_vars : Set(String),
    ) : Array(String)
      extra_self, _ = resolve_block_locks_and_params(yield_locks, fn, expr, var_types, local_vars, nil)
      extra_self
    end

    protected def self.resolve_block_locks_and_params(
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      local_vars : Set(String),
      param_indices : Hash(String, Int32)?,
    ) : Tuple(Array(String), Array(Int32))
      extra_self = [] of String
      extra_params = [] of Int32

      return {extra_self, extra_params} unless expr.kind == "call" && expr.inlined_block
      method_name = expr.name
      return {extra_self, extra_params} unless method_name && !method_name.empty?

      is_self = self_call_target?(expr.target)
      recv_owner = resolve_receiver_owner(fn, expr.target, var_types)
      summary = lookup_yield_lock_summary(yield_locks, recv_owner, method_name)
      return {extra_self, extra_params} unless summary

      if is_self
        summary.self_locks.each do |lock_name|
          extra_self << lock_name unless extra_self.includes?(lock_name)
        end
      end

      summary.param_lock_indices.each do |idx|
        arg = expr.args[idx]?
        next unless arg

        if arg.kind == "ivar" && (arg_name = arg.name) && !arg_name.empty?
          norm = LockGraph.normalize_lock_name(arg_name)
          extra_self << norm unless extra_self.includes?(norm)
        elsif param_indices && arg.kind == "var" && (arg_name = arg.name)
          if p_idx = param_indices[arg_name]?
            extra_params << p_idx unless extra_params.includes?(p_idx)
          end
        end
      end

      {extra_self, extra_params}
    end

    private def self.lookup_yield_lock_summary(
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      owner : String,
      method_name : String,
    ) : YieldLockSummary?
      return nil if owner.empty?
      if summary = yield_locks[{owner, method_name}]?
        return summary
      end
      base_owner = EscapeAnalyzer.base_type_name(owner)
      if base_owner != owner
        yield_locks[{base_owner, method_name}]?
      end
    end

    private def self.resolve_receiver_owner(
      fn : CIR::Function,
      target : CIR::Expr?,
      var_types : Hash(String, String),
    ) : String
      return fn.owner if self_call_target?(target)
      return "" unless target

      if !target.type_name.empty? && target.type_name != "Unknown"
        return target.type_name
      end
      if tname = target.name
        if t = var_types[tname]?
          return t
        end
        if tname.starts_with?('@')
          if t = var_types[EscapeAnalyzer.normalize_ivar(tname)]?
            return t
          end
        end
      end
      ""
    end

    # Computes a mapping `{owner, method_name} => YieldLockSummary` of locks
    # guaranteed to be held at EVERY `yield` site in the method (and across all
    # yielding overloads). Fixed-point handles nested yield wrappers.
    def compute_yield_locks : Hash(Tuple(String, String), YieldLockSummary)
      fn_contexts = @mod.functions.map do |fn|
        var_types, local_vars = collect_fn_var_types_and_locals(fn)
        reassigned = collect_reassigned_locals(fn.body)
        param_indices = {} of String => Int32
        fn.params.each_with_index do |p, idx|
          next if p.name.empty? || p.name.starts_with?('@') || reassigned.includes?(p.name)
          param_indices[p.name] = idx
        end
        {fn, var_types, local_vars, param_indices}
      end

      current = {} of Tuple(String, String) => YieldLockSummary
      changed = true
      while changed
        changed = false
        next_map = {} of Tuple(String, String) => YieldLockSummary

        fn_contexts.each do |fn, var_types, local_vars, param_indices|
          sites = [] of Tuple(Set(String), Set(Int32))
          walk_yield_stmts(
            fn,
            fn.body,
            var_types,
            local_vars,
            param_indices,
            Set(String).new,
            Set(Int32).new,
            current,
            sites,
          )
          next if sites.empty?

          fn_self = sites[0][0].dup
          fn_params = sites[0][1].dup
          sites[1..].each do |(s_locks, p_idxs)|
            fn_self = fn_self & s_locks
            fn_params = fn_params & p_idxs
            break if fn_self.empty? && fn_params.empty?
          end

          key = {fn.owner, fn.name}
          if existing = next_map[key]?
            existing.self_locks = existing.self_locks & fn_self
            existing.param_lock_indices = existing.param_lock_indices & fn_params
          else
            next_map[key] = YieldLockSummary.new(fn_self, fn_params)
          end
        end

        next_map.reject! { |_, summary| summary.empty? }
        if next_map != current
          current = next_map
          changed = true
        end
      end

      current
    end

    def compute(skip_callers : Set(String) = Set(String).new) : Hash(String, Set(String))
      @incoming.clear
      @externally_callable.clear
      @yield_locks = compute_yield_locks

      @mod.functions.each do |caller_fn|
        next if caller_fn.name == "initialize" || skip_callers.includes?(caller_fn.id)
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

        if fn.name == "initialize" || skip_callers.includes?(fn.id) || @externally_callable.includes?(fn.id) || !has_non_self_edge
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

    private def same_hierarchy?(owner_a : String, owner_b : String) : Bool
      return true if owner_a == owner_b
      base_a = EscapeAnalyzer.base_type_name(owner_a)
      base_b = EscapeAnalyzer.base_type_name(owner_b)
      return true if base_a == base_b
      return true if @parents_map[owner_a]?.try(&.includes?(base_b)) || @parents_map[base_a]?.try(&.includes?(base_b))
      return true if @descendants[owner_a]?.try(&.includes?(base_b)) || @descendants[base_a]?.try(&.includes?(base_b))
      false
    end

    private def collect_external_from_calls_list(caller_fn : CIR::Function) : Nil
      caller_fn.calls.each do |call_str|
        if fn = @funcs_by_id[call_str]?
          @externally_callable << fn.id unless same_hierarchy?(caller_fn.owner, fn.owner)
          next
        end

        if idx = call_str.rindex('#')
          call_owner = call_str[0...idx]
          call_mname = call_str[(idx + 1)..]
          next if call_owner.empty? || call_mname.empty?
          next if call_owner == "self" || same_hierarchy?(caller_fn.owner, call_owner)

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
        block_locks = if is_spawn
                        Set(String).new
                      else
                        extra = self.class.resolve_block_locks(@yield_locks, fn, expr, var_types, local_vars)
                        if extra.empty?
                          held_self_locks
                        else
                          merged = held_self_locks.dup
                          extra.each { |l| merged << l }
                          merged
                        end
                      end
        walk_stmts(fn, block, var_types, local_vars, block_locks)
      end
    end

    private def walk_yield_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      local_vars : Set(String),
      param_indices : Hash(String, Int32),
      held_self_locks : Set(String),
      held_param_indices : Set(Int32),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      sites : Array(Tuple(Set(String), Set(Int32))),
    ) : Nil
      stmts.each do |stmt|
        if stmt.kind == "sync"
          if cond = stmt.cond
            walk_yield_expr(fn, cond, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
          end
          if expr = stmt.expr
            walk_yield_expr(fn, expr, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
          end

          raw_lock = stmt.lock_name || "@lock"
          next_self = if self.class.self_lock_ref?(raw_lock, local_vars)
                        held_self_locks | Set{LockGraph.normalize_lock_name(raw_lock)}
                      else
                        held_self_locks
                      end
          trimmed = raw_lock.strip
          next_params = if p_idx = param_indices[trimmed]?
                          held_param_indices | Set{p_idx}
                        else
                          held_param_indices
                        end
          walk_yield_stmts(fn, stmt.body, var_types, local_vars, param_indices, next_self, next_params, yield_locks, sites)
          next
        end

        if stmt.kind == "spawn"
          if cond = stmt.cond
            walk_yield_expr(fn, cond, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
          end
          empty_self = Set(String).new
          empty_params = Set(Int32).new
          if expr = stmt.expr
            walk_yield_expr(fn, expr, var_types, local_vars, param_indices, empty_self, empty_params, yield_locks, sites)
          end
          walk_yield_stmts(fn, stmt.body, var_types, local_vars, param_indices, empty_self, empty_params, yield_locks, sites)
          walk_yield_stmts(fn, stmt.else_body, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
          walk_yield_stmts(fn, stmt.ensure_body, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
          next
        end

        if stmt.kind == "yield"
          sites << {held_self_locks.dup, held_param_indices.dup}
          if expr = stmt.expr
            if yield_expr?(expr)
              walk_yield_expr_children(fn, expr, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
            else
              walk_yield_expr(fn, expr, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
            end
          end
          walk_yield_stmts(fn, stmt.body, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
          walk_yield_stmts(fn, stmt.else_body, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
          walk_yield_stmts(fn, stmt.ensure_body, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
          next
        end

        if cond = stmt.cond
          walk_yield_expr(fn, cond, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
        end
        if expr = stmt.expr
          walk_yield_expr(fn, expr, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
        end

        walk_yield_stmts(fn, stmt.body, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
        walk_yield_stmts(fn, stmt.else_body, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
        walk_yield_stmts(fn, stmt.ensure_body, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
      end
    end

    private def yield_expr?(expr : CIR::Expr) : Bool
      expr.kind == "yield" || (expr.kind == "unsupported" && expr.name == "Crystal::Yield")
    end

    private def walk_yield_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      local_vars : Set(String),
      param_indices : Hash(String, Int32),
      held_self_locks : Set(String),
      held_param_indices : Set(Int32),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      sites : Array(Tuple(Set(String), Set(Int32))),
    ) : Nil
      if yield_expr?(expr)
        sites << {held_self_locks.dup, held_param_indices.dup}
      end
      walk_yield_expr_children(fn, expr, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
    end

    private def walk_yield_expr_children(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      local_vars : Set(String),
      param_indices : Hash(String, Int32),
      held_self_locks : Set(String),
      held_param_indices : Set(Int32),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      sites : Array(Tuple(Set(String), Set(Int32))),
    ) : Nil
      is_spawn = expr.kind == "call" && expr.name == "spawn"

      if target = expr.target
        walk_yield_expr(fn, target, var_types, local_vars, param_indices, held_self_locks, held_param_indices, yield_locks, sites)
      end

      arg_self = is_spawn ? Set(String).new : held_self_locks
      arg_params = is_spawn ? Set(Int32).new : held_param_indices
      expr.args.each do |arg|
        walk_yield_expr(fn, arg, var_types, local_vars, param_indices, arg_self, arg_params, yield_locks, sites)
      end

      if block = expr.inlined_block
        if is_spawn
          walk_yield_stmts(fn, block, var_types, local_vars, param_indices, Set(String).new, Set(Int32).new, yield_locks, sites)
        else
          extra_self, extra_params = self.class.resolve_block_locks_and_params(
            yield_locks,
            fn,
            expr,
            var_types,
            local_vars,
            param_indices,
          )
          block_self = if extra_self.empty?
                         held_self_locks
                       else
                         merged = held_self_locks.dup
                         extra_self.each { |l| merged << l }
                         merged
                       end
          block_params = if extra_params.empty?
                           held_param_indices
                         else
                           merged = held_param_indices.dup
                           extra_params.each { |idx| merged << idx }
                           merged
                         end
          walk_yield_stmts(fn, block, var_types, local_vars, param_indices, block_self, block_params, yield_locks, sites)
        end
      end
    end

    private def collect_reassigned_locals(stmts : Array(CIR::Stmt), acc : Set(String) = Set(String).new) : Set(String)
      stmts.each do |stmt|
        if stmt.kind == "assign" && (target = stmt.target)
          if !target.starts_with?('@') && !target.starts_with?('$')
            acc << target
          end
        end
        if cond = stmt.cond
          collect_reassigned_locals_expr(cond, acc)
        end
        if expr = stmt.expr
          collect_reassigned_locals_expr(expr, acc)
        end
        collect_reassigned_locals(stmt.body, acc)
        collect_reassigned_locals(stmt.else_body, acc)
        collect_reassigned_locals(stmt.ensure_body, acc)
      end
      acc
    end

    private def collect_reassigned_locals_expr(expr : CIR::Expr, acc : Set(String)) : Nil
      if target = expr.target
        collect_reassigned_locals_expr(target, acc)
      end
      expr.args.each do |arg|
        collect_reassigned_locals_expr(arg, acc)
      end
      if block = expr.inlined_block
        collect_reassigned_locals(block, acc)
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
        owners = [caller_fn.owner]
        if descs = @descendants[caller_fn.owner]?
          owners.concat(descs)
        end
        if parents = @parents_map[caller_fn.owner]?
          owners.concat(parents)
        end
        owners.uniq.each do |own|
          resolve_overloads(own, method_name, expr.args.size).each do |callee_fn|
            next if callee_fn.name == "initialize"
            (@incoming[callee_fn.id] ||= [] of CallEdge) << CallEdge.new(caller_fn.id, held_self_locks.dup)
          end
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

    protected def self.self_call_target?(target : CIR::Expr?) : Bool
      return true if target.nil?
      target.kind == "var" && target.name == "self"
    end

    protected def self.self_lock_ref?(raw_lock : String, local_vars : Set(String)) : Bool
      trimmed = raw_lock.strip
      return true if trimmed.starts_with?('@') || trimmed.starts_with?("self.")
      return false if trimmed.includes?('.')
      !local_vars.includes?(trimmed)
    end

    private def self_call_target?(target : CIR::Expr?) : Bool
      self.class.self_call_target?(target)
    end

    private def self_lock_ref?(raw_lock : String, local_vars : Set(String)) : Bool
      self.class.self_lock_ref?(raw_lock, local_vars)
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
