require "../cir"
require "../backend/value_lowering"
require "../frontend/manifest"
require "./escape_analyzer"
require "./lock_graph"
require "./lock_propagation"

module CrystalVerifier::Analysis
  enum MonitorUnlockKind
    Normal
    EarlyReturn
    TryEnsureUnwind
    RaiseUnwind
  end

  record MonitorUnlockObligation,
    id : String,
    owner : String,
    function_id : String,
    lock_name : String,
    exit_kind : MonitorUnlockKind,
    span : CIR::Span,
    invariants : Array(String),
    lean_theorem : String

  # Formal monitor analyzer for Mutex/RWLock synchronization contracts on CIR::Module.
  #
  # Supports both inline annotations (`@[GuardedBy("@lock")]`, `@[Invariant("...")]`)
  # stored in `CIR::TypeDef`/`CIR::Field` and external manifest overlay dictionaries.
  #
  # Checks:
  # - `MT007_UNGUARDED_FIELD_ACCESS`: rejects reads/writes to any `guarded_by` ivar
  #   outside a `sync` block holding that lock's capability token on `self`.
  # - `MT005_REENTRANT_HOLD_ACROSS_CALL`: tracks static reentrancy depth of
  #   `:reentrant` `Mutex` (`lock_is_reentrant == true`) across the interprocedural
  #   call graph and flags when an inner `sync` exits and an external call/callback
  #   runs while an ancestor caller still holds the same reentrant lock.
  # - `emit_monitor_invariant_vcs`: generates Lean 4 proof obligations requiring
  #   each monitor's `@[Invariant]` to be restored prior to every `unlock`
  #   (normal exit, early `return`, `try_ensure` unwinding, and `raise` unwinding).
  class MonitorAnalyzer
    CODE_REENTRANT_HOLD  = "MT005_REENTRANT_HOLD_ACROSS_CALL"
    CODE_UNGUARDED_FIELD = "MT007_UNGUARDED_FIELD_ACCESS"

    private record ReentrantFrame,
      owner : String,
      lock_name : String,
      function_id : String,
      span : CIR::Span

    private record ExitedReentrant,
      owner : String,
      lock_name : String,
      inner_fn_id : String,
      inner_exit_span : CIR::Span

    getter unlock_obligations : Array(MonitorUnlockObligation)
    @reentrant_locks : Set(Tuple(String, String))

    def initialize(
      @mod : CIR::Module,
      guarded_by : Hash(String, String) = {} of String => String,
      invariants : Hash(String, Array(String)) = {} of String => Array(String),
      manifest : Frontend::Manifest? = nil,
    )
      @guarded_overlay = {} of String => String
      @invariants_overlay = {} of String => Array(String)

      if m = manifest
        m.guarded_by.each { |k, v| @guarded_overlay[k] = v }
        m.invariants.each { |k, v| @invariants_overlay[k] = v.dup }
      end
      guarded_by.each { |k, v| @guarded_overlay[k] = v }
      invariants.each do |k, v|
        existing = (@invariants_overlay[k] ||= [] of String)
        v.each { |inv| existing << inv unless existing.includes?(inv) }
      end

      @types_by_name = {} of String => CIR::TypeDef
      @funcs_by_id = {} of String => CIR::Function
      @funcs_by_base_id = {} of String => Array(CIR::Function)
      @funcs_by_owner_and_name = {} of Tuple(String, String) => Array(CIR::Function)

      @mod.types.each { |td| @types_by_name[td.name] = td }
      @mod.functions.each do |fn|
        @funcs_by_id[fn.id] = fn
        base_id = fn.id.split('@', 2).first
        (@funcs_by_base_id[base_id] ||= [] of CIR::Function) << fn
        (@funcs_by_owner_and_name[{fn.owner, fn.name}] ||= [] of CIR::Function) << fn
      end

      @reentrant_locks = Set(Tuple(String, String)).new
      @reentrant_locks = collect_reentrant_locks
      @unlock_obligations = [] of MonitorUnlockObligation
    end

    def self.audit(
      mod : CIR::Module,
      guarded_by : Hash(String, String) = {} of String => String,
      invariants : Hash(String, Array(String)) = {} of String => Array(String),
      manifest : Frontend::Manifest? = nil,
    ) : Array(CIR::Diagnostic)
      new(mod, guarded_by: guarded_by, invariants: invariants, manifest: manifest).audit
    end

    def self.emit_monitor_invariant_vcs(
      mod : CIR::Module,
      guarded_by : Hash(String, String) = {} of String => String,
      invariants : Hash(String, Array(String)) = {} of String => Array(String),
      manifest : Frontend::Manifest? = nil,
    ) : String
      new(mod, guarded_by: guarded_by, invariants: invariants, manifest: manifest).emit_monitor_invariant_vcs
    end

    def audit : Array(CIR::Diagnostic)
      diags = check_guarded_fields + check_reentrant_holds
      diags.sort_by! { |d| {d.span.file, d.span.line, d.span.column, d.code, d.message} }
      diags
    end

    # -----------------------------------------------------------------------
    # MT007: @[GuardedBy("@lock")] field access enforcement
    # -----------------------------------------------------------------------

    def check_guarded_fields : Array(CIR::Diagnostic)
      diagnostics = [] of CIR::Diagnostic
      seen = Set(Tuple(String, Int32, Int32, String)).new
      lp = LockPropagation.new(@mod)
      inherited = lp.compute
      yield_locks = lp.compute_yield_locks

      @mod.functions.each do |fn|
        next if fn.name == "initialize"
        guarded_map = guarded_fields_for(fn.owner)
        next if guarded_map.empty?

        var_types, local_vars = collect_fn_var_types_and_locals(fn)
        init_locks = inherited[fn.id]?.try(&.to_a) || [] of String
        scan_guarded_stmts(fn, fn.body, guarded_map, init_locks, yield_locks, var_types, local_vars, diagnostics, seen)
      end

      diagnostics.sort_by! { |d| {d.span.file, d.span.line, d.span.column, d.code, d.message} }
      diagnostics
    end

    private def scan_guarded_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      guarded_map : Hash(String, String),
      held_self_locks : Array(String),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      var_types : Hash(String, String),
      local_vars : Set(String),
      diagnostics : Array(CIR::Diagnostic),
      seen : Set(Tuple(String, Int32, Int32, String)),
    ) : Nil
      stmts.each do |stmt|
        if stmt.kind == "sync"
          if cond = stmt.cond
            scan_guarded_expr(fn, cond, guarded_map, held_self_locks, yield_locks, var_types, local_vars, diagnostics, seen)
          end
          if expr = stmt.expr
            scan_guarded_expr(fn, expr, guarded_map, held_self_locks, yield_locks, var_types, local_vars, diagnostics, seen)
          end

          raw_lock = stmt.lock_name || "@lock"
          next_locks = if self_lock_ref?(raw_lock)
                         held_self_locks + [LockGraph.normalize_lock_name(raw_lock)]
                       else
                         held_self_locks
                       end
          scan_guarded_stmts(fn, stmt.body, guarded_map, next_locks, yield_locks, var_types, local_vars, diagnostics, seen)
          next
        end

        if stmt.kind == "spawn"
          if cond = stmt.cond
            scan_guarded_expr(fn, cond, guarded_map, held_self_locks, yield_locks, var_types, local_vars, diagnostics, seen)
          end
          empty_locks = [] of String
          if expr = stmt.expr
            scan_guarded_expr(fn, expr, guarded_map, empty_locks, yield_locks, var_types, local_vars, diagnostics, seen)
          end
          scan_guarded_stmts(fn, stmt.body, guarded_map, empty_locks, yield_locks, var_types, local_vars, diagnostics, seen)
          scan_guarded_stmts(fn, stmt.else_body, guarded_map, held_self_locks, yield_locks, var_types, local_vars, diagnostics, seen)
          scan_guarded_stmts(fn, stmt.ensure_body, guarded_map, held_self_locks, yield_locks, var_types, local_vars, diagnostics, seen)
          next
        end

        if cond = stmt.cond
          scan_guarded_expr(fn, cond, guarded_map, held_self_locks, yield_locks, var_types, local_vars, diagnostics, seen)
        end
        if expr = stmt.expr
          scan_guarded_expr(fn, expr, guarded_map, held_self_locks, yield_locks, var_types, local_vars, diagnostics, seen)
        end

        if stmt.kind == "ivar_assign" || (stmt.kind == "assign" && stmt.target.try(&.starts_with?('@')))
          if target = stmt.target
            verify_field_access(
              fn: fn,
              raw_field: target,
              access_kind: "write",
              span: stmt.span,
              guarded_map: guarded_map,
              held_self_locks: held_self_locks,
              diagnostics: diagnostics,
              seen: seen,
            )
          end
        end

        scan_guarded_stmts(fn, stmt.body, guarded_map, held_self_locks, yield_locks, var_types, local_vars, diagnostics, seen)
        scan_guarded_stmts(fn, stmt.else_body, guarded_map, held_self_locks, yield_locks, var_types, local_vars, diagnostics, seen)
        scan_guarded_stmts(fn, stmt.ensure_body, guarded_map, held_self_locks, yield_locks, var_types, local_vars, diagnostics, seen)
      end
    end

    private def scan_guarded_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      guarded_map : Hash(String, String),
      held_self_locks : Array(String),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      var_types : Hash(String, String),
      local_vars : Set(String),
      diagnostics : Array(CIR::Diagnostic),
      seen : Set(Tuple(String, Int32, Int32, String)),
    ) : Nil
      if expr.kind == "ivar"
        if name = expr.name
          verify_field_access(
            fn: fn,
            raw_field: name,
            access_kind: "read",
            span: expr.span,
            guarded_map: guarded_map,
            held_self_locks: held_self_locks,
            diagnostics: diagnostics,
            seen: seen,
          )
        end
      end

      if target = expr.target
        scan_guarded_expr(fn, target, guarded_map, held_self_locks, yield_locks, var_types, local_vars, diagnostics, seen)
      end
      is_spawn = expr.kind == "call" && expr.name == "spawn"
      arg_locks = is_spawn ? [] of String : held_self_locks
      expr.args.each do |arg|
        scan_guarded_expr(fn, arg, guarded_map, arg_locks, yield_locks, var_types, local_vars, diagnostics, seen)
      end
      if block = expr.inlined_block
        block_locks = if is_spawn
                        [] of String
                      else
                        extra = LockPropagation.resolve_block_locks(yield_locks, fn, expr, var_types, local_vars)
                        extra.empty? ? held_self_locks : held_self_locks + extra
                      end
        scan_guarded_stmts(fn, block, guarded_map, block_locks, yield_locks, var_types, local_vars, diagnostics, seen)
      end
    end

    private def verify_field_access(
      fn : CIR::Function,
      raw_field : String,
      access_kind : String,
      span : CIR::Span,
      guarded_map : Hash(String, String),
      held_self_locks : Array(String),
      diagnostics : Array(CIR::Diagnostic),
      seen : Set(Tuple(String, Int32, Int32, String)),
    ) : Nil
      norm_field = EscapeAnalyzer.normalize_ivar(raw_field)
      required_lock = guarded_map[norm_field]?
      return unless required_lock

      norm_lock = LockGraph.normalize_lock_name(required_lock)
      return if held_self_locks.includes?(norm_lock)

      held_desc = held_self_locks.empty? ? "none" : held_self_locks.uniq.join(", ")
      msg = "#{CODE_UNGUARDED_FIELD}: unguarded #{access_kind} of #{fn.owner}##{norm_field} in #{fn.id} at #{span}; requires capability #{norm_lock} (held: #{held_desc})"
      dedup = {span.file, span.line, span.column, msg}
      return if seen.includes?(dedup)
      seen << dedup

      diagnostics << CIR::Diagnostic.new(
        code: CODE_UNGUARDED_FIELD,
        severity: "error",
        message: msg,
        span: span,
      )
    end

    private def guarded_fields_for(owner : String) : Hash(String, String)
      map = {} of String => String
      if td = @types_by_name[owner]?
        td.fields.each do |field|
          norm = EscapeAnalyzer.normalize_ivar(field.name)
          if g = field.guarded_by
            map[norm] = g
          end
        end
      end

      td = @types_by_name[owner]?
      prefix = "#{owner}#"
      @guarded_overlay.each do |key, lock|
        if key.starts_with?(prefix)
          norm_field = EscapeAnalyzer.normalize_ivar(key[prefix.size..])
          if td
            if f = td.fields.find { |fld| EscapeAnalyzer.normalize_ivar(fld.name) == norm_field }
              ft = f.type_name.strip
              base = EscapeAnalyzer.base_type_name(ft)
              next if base.in?("Atomic", "BoolChannel", "Channel", "Sync::Exclusive", "Sync::Shared") ||
                      ft.starts_with?("Atomic(") || ft.starts_with?("Channel(") ||
                      ft.starts_with?("Sync::Exclusive(") || ft.starts_with?("Sync::Shared(")
            end
          end
          map[norm_field] = lock
        end
      end

      map
    end

    private def self_lock_ref?(raw_lock : String) : Bool
      trimmed = raw_lock.strip
      return true unless trimmed.includes?('.')
      trimmed.starts_with?("self.")
    end

    # -----------------------------------------------------------------------
    # MT005: Reentrant Mutex hold-across-external-call trap detector
    # -----------------------------------------------------------------------

    def check_reentrant_holds : Array(CIR::Diagnostic)
      diagnostics = [] of CIR::Diagnostic
      return diagnostics if @reentrant_locks.empty?

      seen = Set(Tuple(String, Int32, Int32, String)).new
      entry_fns = compute_reentrant_entry_fns

      @mod.functions.each do |fn|
        next unless entry_fns.includes?(fn.id)
        stacks = {} of Tuple(String, String) => Array(ReentrantFrame)
        exited = {} of Tuple(String, String) => ExitedReentrant
        active_fns = Set{fn.id}
        visited_states = Set(String).new
        var_types = collect_fn_var_types(fn)
        walk_reentrant_stmts(
          fn: fn,
          stmts: fn.body,
          var_types: var_types,
          stacks: stacks,
          exited: exited,
          active_fns: active_fns,
          visited_states: visited_states,
          diagnostics: diagnostics,
          seen: seen,
        )
      end

      diagnostics.sort_by! { |d| {d.span.file, d.span.line, d.span.column, d.code, d.message} }
      diagnostics
    end

    private def compute_reentrant_entry_fns : Set(String)
      direct = Set(String).new
      reverse_callers = {} of String => Array(String)

      @mod.functions.each do |fn|
        direct << fn.id if stmts_contain_reentrant_sync?(fn.owner, fn.body)
        var_types = collect_fn_var_types(fn)
        callees = Set(String).new
        collect_reentrant_callees_from_stmts(fn, fn.body, var_types, callees)
        callees.each do |cid|
          (reverse_callers[cid] ||= [] of String) << fn.id
        end
      end

      reachable = direct.dup
      queue = direct.to_a
      while cur = queue.pop?
        if callers = reverse_callers[cur]?
          callers.each do |caller_id|
            unless reachable.includes?(caller_id)
              reachable << caller_id
              queue << caller_id
            end
          end
        end
      end
      reachable
    end

    private def stmts_contain_reentrant_sync?(owner : String, stmts : Array(CIR::Stmt)) : Bool
      stmts.any? do |stmt|
        if stmt.kind == "sync"
          raw_lock = stmt.lock_name || "@lock"
          norm_lock = LockGraph.normalize_lock_name(raw_lock)
          return true if stmt.lock_is_reentrant || @reentrant_locks.includes?({owner, norm_lock})
        end
        stmts_contain_reentrant_sync?(owner, stmt.body) ||
          stmts_contain_reentrant_sync?(owner, stmt.else_body) ||
          stmts_contain_reentrant_sync?(owner, stmt.ensure_body) ||
          (stmt.cond.try { |e| expr_contains_reentrant_sync?(owner, e) } || false) ||
          (stmt.expr.try { |e| expr_contains_reentrant_sync?(owner, e) } || false)
      end
    end

    private def expr_contains_reentrant_sync?(owner : String, expr : CIR::Expr) : Bool
      (expr.target.try { |e| expr_contains_reentrant_sync?(owner, e) } || false) ||
        expr.args.any? { |a| expr_contains_reentrant_sync?(owner, a) } ||
        (expr.inlined_block.try { |b| stmts_contain_reentrant_sync?(owner, b) } || false)
    end

    private def collect_reentrant_callees_from_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      out_set : Set(String),
    ) : Nil
      stmts.each do |stmt|
        collect_reentrant_callees_from_expr(fn, stmt.cond.not_nil!, var_types, out_set) if stmt.cond
        collect_reentrant_callees_from_expr(fn, stmt.expr.not_nil!, var_types, out_set) if stmt.expr
        collect_reentrant_callees_from_stmts(fn, stmt.body, var_types, out_set)
        collect_reentrant_callees_from_stmts(fn, stmt.else_body, var_types, out_set)
        collect_reentrant_callees_from_stmts(fn, stmt.ensure_body, var_types, out_set)
      end
    end

    private def collect_reentrant_callees_from_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      out_set : Set(String),
    ) : Nil
      collect_reentrant_callees_from_expr(fn, expr.target.not_nil!, var_types, out_set) if expr.target
      expr.args.each { |a| collect_reentrant_callees_from_expr(fn, a, var_types, out_set) }
      if expr.kind == "call"
        resolve_callees(fn, expr, var_types).each { |c| out_set << c.id }
      end
      collect_reentrant_callees_from_stmts(fn, expr.inlined_block.not_nil!, var_types, out_set) if expr.inlined_block
    end

    private def reentrant_state_key(
      fn_id : String,
      stacks : Hash(Tuple(String, String), Array(ReentrantFrame)),
      exited : Hash(Tuple(String, String), ExitedReentrant),
    ) : String
      stack_parts = [] of String
      stacks.each do |k, frames|
        next if frames.empty?
        depth = frames.size >= 2 ? 2 : 1
        stack_parts << "#{k[0]}##{k[1]}:#{depth}"
      end
      stack_parts.sort!
      exited_parts = exited.keys.map { |k| "#{k[0]}##{k[1]}" }.sort!
      "#{fn_id}|#{stack_parts.join(",")}|#{exited_parts.join(",")}"
    end

    private def collect_reentrant_locks : Set(Tuple(String, String))
      locks = Set(Tuple(String, String)).new
      @mod.functions.each do |fn|
        scan_reentrant_locks_in_stmts(fn.owner, fn.body, locks)
      end
      locks
    end

    private def scan_reentrant_locks_in_stmts(
      owner : String,
      stmts : Array(CIR::Stmt),
      locks : Set(Tuple(String, String)),
    ) : Nil
      stmts.each do |stmt|
        if stmt.kind == "sync" && stmt.lock_is_reentrant
          raw_lock = stmt.lock_name || "@lock"
          locks << {owner, LockGraph.normalize_lock_name(raw_lock)}
        end
        scan_reentrant_locks_in_stmts(owner, stmt.body, locks)
        scan_reentrant_locks_in_stmts(owner, stmt.else_body, locks)
        scan_reentrant_locks_in_stmts(owner, stmt.ensure_body, locks)
        if cond = stmt.cond
          scan_reentrant_locks_in_expr(owner, cond, locks)
        end
        if expr = stmt.expr
          scan_reentrant_locks_in_expr(owner, expr, locks)
        end
      end
    end

    private def scan_reentrant_locks_in_expr(
      owner : String,
      expr : CIR::Expr,
      locks : Set(Tuple(String, String)),
    ) : Nil
      if target = expr.target
        scan_reentrant_locks_in_expr(owner, target, locks)
      end
      expr.args.each { |a| scan_reentrant_locks_in_expr(owner, a, locks) }
      if block = expr.inlined_block
        scan_reentrant_locks_in_stmts(owner, block, locks)
      end
    end

    private def walk_reentrant_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      stacks : Hash(Tuple(String, String), Array(ReentrantFrame)),
      exited : Hash(Tuple(String, String), ExitedReentrant),
      active_fns : Set(String),
      visited_states : Set(String),
      diagnostics : Array(CIR::Diagnostic),
      seen : Set(Tuple(String, Int32, Int32, String)),
    ) : Nil
      stmts.each do |stmt|
        case stmt.kind
        when "sync"
          raw_lock = stmt.lock_name || "@lock"
          norm_lock = LockGraph.normalize_lock_name(raw_lock)
          key = {fn.owner, norm_lock}
          is_reentrant = stmt.lock_is_reentrant || @reentrant_locks.includes?(key)

          if is_reentrant
            stack = (stacks[key] ||= [] of ReentrantFrame)
            stack << ReentrantFrame.new(fn.owner, norm_lock, fn.id, stmt.span)
            walk_reentrant_stmts(fn, stmt.body, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
            stack.pop

            # If an ancestor caller or enclosing sync STILL holds this reentrant
            # lock after the inner `sync` exits, record it so any subsequent
            # external call/callback is flagged as a reentrancy trap.
            if stack.size >= 1
              exited[key] = ExitedReentrant.new(
                owner: fn.owner,
                lock_name: norm_lock,
                inner_fn_id: fn.id,
                inner_exit_span: stmt.span,
              )
            else
              exited.delete(key)
            end
          else
            walk_reentrant_stmts(fn, stmt.body, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
          end
        when "if"
          if cond = stmt.cond
            walk_reentrant_expr(fn, cond, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
          end
          then_exited = exited.dup
          else_exited = exited.dup
          walk_reentrant_stmts(fn, stmt.body, var_types, stacks, then_exited, active_fns, visited_states, diagnostics, seen)
          walk_reentrant_stmts(fn, stmt.else_body, var_types, stacks, else_exited, active_fns, visited_states, diagnostics, seen)
          then_exited.each { |k, v| exited[k] ||= v }
          else_exited.each { |k, v| exited[k] ||= v }
        when "while"
          if cond = stmt.cond
            walk_reentrant_expr(fn, cond, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
          end
          loop_exited = exited.dup
          walk_reentrant_stmts(fn, stmt.body, var_types, stacks, loop_exited, active_fns, visited_states, diagnostics, seen)
          loop_exited.each { |k, v| exited[k] ||= v }
        when "try_ensure"
          walk_reentrant_stmts(fn, stmt.body, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
          walk_reentrant_stmts(fn, stmt.else_body, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
          walk_reentrant_stmts(fn, stmt.ensure_body, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
        else
          if cond = stmt.cond
            walk_reentrant_expr(fn, cond, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
          end
          if expr = stmt.expr
            walk_reentrant_expr(fn, expr, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
          end
          walk_reentrant_stmts(fn, stmt.body, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
          walk_reentrant_stmts(fn, stmt.else_body, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
          walk_reentrant_stmts(fn, stmt.ensure_body, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
        end
      end
    end

    private def walk_reentrant_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      stacks : Hash(Tuple(String, String), Array(ReentrantFrame)),
      exited : Hash(Tuple(String, String), ExitedReentrant),
      active_fns : Set(String),
      visited_states : Set(String),
      diagnostics : Array(CIR::Diagnostic),
      seen : Set(Tuple(String, Int32, Int32, String)),
    ) : Nil
      if target = expr.target
        walk_reentrant_expr(fn, target, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
      end
      expr.args.each do |arg|
        walk_reentrant_expr(fn, arg, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
      end

      if expr.kind == "call"
        if external_call_or_callback?(fn, expr, var_types)
          emit_reentrant_hold_diagnostics(fn, expr, stacks, exited, diagnostics, seen)
        end

        callees = resolve_callees(fn, expr, var_types)
        callees.each do |callee_fn|
          next if active_fns.includes?(callee_fn.id)
          state_key = reentrant_state_key(callee_fn.id, stacks, exited)
          next if visited_states.includes?(state_key)
          visited_states << state_key

          active_fns << callee_fn.id
          callee_var_types = collect_fn_var_types(callee_fn)
          walk_reentrant_stmts(
            fn: callee_fn,
            stmts: callee_fn.body,
            var_types: callee_var_types,
            stacks: stacks,
            exited: exited,
            active_fns: active_fns,
            visited_states: visited_states,
            diagnostics: diagnostics,
            seen: seen,
          )
          active_fns.delete(callee_fn.id)
        end
      end

      if block = expr.inlined_block
        walk_reentrant_stmts(fn, block, var_types, stacks, exited, active_fns, visited_states, diagnostics, seen)
      end
    end

    LOG_RECEIVERS = Set{"Log", "LOG", "@log", "logger", "Logger"}

    PURE_QUERY_METHODS = Set{
      "===", "==", "!=", "<=>", "<", "<=", ">", ">=",
      "+", "-", "*", "/", "//", "%", "&", "|", "^", "~",
      "size", "bytesize", "length", "empty?", "nil?", "zero?", "closed?",
      "object_id", "hash", "to_s", "to_slice", "to_i", "to_i8", "to_i16",
      "to_i32", "to_i64", "to_i128", "to_u8", "to_u16", "to_u32", "to_u64",
      "to_u128", "to_f", "to_f32", "to_f64", "chr", "ord", "inspect",
      "starts_with?", "ends_with?", "includes?", "has_key?", "key?",
      "keys", "values", "dup", "clone", "strip", "chomp", "downcase",
      "upcase", "interpolation", "split", "join", "source",
    }

    PURE_CONTAINER_BASES = Set{"Hash", "Array", "Set", "Deque"}

    PURE_CONTAINER_METHODS = Set{
      "new", "delete", "delete_at", "clear", "add", "push", "<<", "pop",
      "shift", "unshift", "[]", "[]=", "[]?", "each", "each_key",
      "each_value", "select", "reject", "map", "any?", "all?", "none?",
      "count", "first", "first?", "last", "last?", "empty?", "size",
    }

    PURE_FILE_METHODS = Set{"join", "basename", "dirname", "extname", "expand_path"}

    private def external_call_or_callback?(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
    ) : Bool
      method_name = expr.name || ""
      return true if method_name == "yield" || method_name == "call"

      if target = expr.target
        tname = (target.name || "").lstrip(':')
        return false if tname == "self"
        return false if LOG_RECEIVERS.includes?(tname)

        recv_type = resolve_expr_type(target, fn.owner, var_types)
        base = if !recv_type.empty? && recv_type != "Unknown"
                 EscapeAnalyzer.base_type_name(recv_type)
               else
                 ""
               end

        return false if base == fn.owner && !base.empty?
        return false if base.starts_with?("Log")
        return false if EscapeAnalyzer::PRIMITIVE_VALUE_TYPES.includes?(base)
        return false if EscapeAnalyzer::BUILTIN_IMMUTABLE_TYPES.includes?(base)
        return false if base.in?("Atomic", "Range", "Path", "Regex", "Symbol", "Char", "IO::Memory")
        return false if recv_type.starts_with?("Atomic(")
        return false if !base.empty? && @types_by_name[base]?.try(&.kind) == CIR::TypeKind::Enum
        return false if (base == "File" || tname == "File") && PURE_FILE_METHODS.includes?(method_name)
        return false if method_name == "new" && (PURE_CONTAINER_BASES.includes?(base) || base.in?("Range", "String"))
        return false if PURE_CONTAINER_BASES.includes?(base) && PURE_CONTAINER_METHODS.includes?(method_name)
        return false if PURE_QUERY_METHODS.includes?(method_name) && expr.inlined_block.nil?

        # Leaf pure/read-only callees on known receiver types cannot re-enter the monitor.
        callees = resolve_callees(fn, expr, var_types)
        if !callees.empty? && callees.all? { |c| pure_readonly_callee?(c) }
          return false
        end

        return true
      end

      false
    end

    private def pure_readonly_callee?(callee : CIR::Function) : Bool
      return false unless callee.body.size <= 3
      callee.effects.each do |eff|
        return false if eff.in?(CIR::Effect::SharedMut, CIR::Effect::LocalMut, CIR::Effect::CanYield, CIR::Effect::UnsafePtr)
      end
      callee.body.all? { |s| pure_readonly_stmt?(s) }
    end

    private def pure_readonly_stmt?(stmt : CIR::Stmt) : Bool
      return false unless stmt.kind.in?("expr", "return", "if")
      return false if stmt.cond.try { |e| !pure_readonly_expr?(e) }
      return false if stmt.expr.try { |e| !pure_readonly_expr?(e) }
      stmt.body.all? { |s| pure_readonly_stmt?(s) } && stmt.else_body.all? { |s| pure_readonly_stmt?(s) }
    end

    private def pure_readonly_expr?(expr : CIR::Expr) : Bool
      case expr.kind
      when "ivar", "var", "self", "lit_int", "lit_bool", "lit_nil", "lit_string", "lit_float", "const"
        true
      when "call"
        m = expr.name || ""
        return false unless PURE_QUERY_METHODS.includes?(m) && expr.inlined_block.nil?
        (expr.target.nil? || pure_readonly_expr?(expr.target.not_nil!)) && expr.args.all? { |a| pure_readonly_expr?(a) }
      when "prim"
        (expr.target.nil? || pure_readonly_expr?(expr.target.not_nil!)) && expr.args.all? { |a| pure_readonly_expr?(a) }
      else
        false
      end
    end

    private def emit_reentrant_hold_diagnostics(
      fn : CIR::Function,
      call_expr : CIR::Expr,
      stacks : Hash(Tuple(String, String), Array(ReentrantFrame)),
      exited : Hash(Tuple(String, String), ExitedReentrant),
      diagnostics : Array(CIR::Diagnostic),
      seen : Set(Tuple(String, Int32, Int32, String)),
    ) : Nil
      call_desc = if target = call_expr.target
                    tlabel = target.name || EscapeAnalyzer.base_type_name(target.type_name)
                    "#{tlabel}.#{call_expr.name}"
                  else
                    call_expr.name || "<callback>"
                  end

      exited.each do |key, info|
        stack = stacks[key]?
        next unless stack && stack.size >= 1

        holder = stack.first
        msg = "#{CODE_REENTRANT_HOLD}: external call `#{call_desc}` in #{fn.id} at #{call_expr.span} runs after inner sync on reentrant #{key[0]}##{key[1]} exited (in #{info.inner_fn_id} at #{info.inner_exit_span}), while ancestor caller #{holder.function_id} (at #{holder.span}) still holds #{key[1]} at depth #{stack.size}"
        dedup = {call_expr.span.file, call_expr.span.line, call_expr.span.column, msg}
        next if seen.includes?(dedup)
        seen << dedup

        diagnostics << CIR::Diagnostic.new(
          code: CODE_REENTRANT_HOLD,
          severity: "error",
          message: msg,
          span: call_expr.span,
        )
      end
    end

    # -----------------------------------------------------------------------
    # Lean 4 monitor invariant VC emission
    # -----------------------------------------------------------------------

    def emit_monitor_invariant_vcs(mod : CIR::Module = @mod) : String
      if mod.same?(@mod)
        @unlock_obligations = [] of MonitorUnlockObligation
        return emit_vcs_for_module(@mod, @unlock_obligations)
      end
      obligations = [] of MonitorUnlockObligation
      emit_vcs_for_module(mod, obligations)
    end

    private def emit_vcs_for_module(
      mod : CIR::Module,
      obligations : Array(MonitorUnlockObligation),
    ) : String
      types_by_name = {} of String => CIR::TypeDef
      mod.types.each { |td| types_by_name[td.name] = td }

      sections = [] of String
      sections << String.build do |io|
        io << "-- Generated by CrystalVerifier::Analysis::MonitorAnalyzer\n"
        io << "-- Entrypoint: #{mod.entrypoint}\n"
        io << "set_option linter.unusedVariables false\n"
        io << "\nnamespace CrystalVerifier.Monitors\n"
      end

      emitted_any = false

      mod.types.each do |td|
        invs = invariants_for(td)
        next if invs.empty?

        emitted_any = true
        struct_name = Backend::ValueLowering.sanitize_ident(td.name)
        inv_name = "#{struct_name}_invariant"

        sections << emit_monitor_structure(td, struct_name, inv_name, invs)

        fns = mod.functions.select { |fn| fn.owner == td.name && fn.name != "initialize" }
        fns.each do |fn|
          counter = 0
          collect_unlock_obligations_in_stmts(
            td: td,
            struct_name: struct_name,
            inv_name: inv_name,
            invs: invs,
            fn: fn,
            stmts: fn.body,
            obligations: obligations,
          ) do
            counter += 1
            counter - 1
          end
        end
      end

      obligations.each do |ob|
        sections << ob.lean_theorem
      end

      unless emitted_any
        sections << "-- No monitors with @[Invariant] declarations found."
      end

      sections << "end CrystalVerifier.Monitors\n"
      sections.join("\n\n")
    end

    private def invariants_for(td : CIR::TypeDef) : Array(String)
      result = [] of String
      td.invariants.each { |inv| result << inv unless inv.strip.empty? }
      td.annotations.each do |ann|
        if m = ann.match(/\AInvariant\((.+)\)\z/)
          val = m[1].strip.strip('"')
          result << val unless val.empty?
        end
      end
      if extra = @invariants_overlay[td.name]?
        extra.each { |inv| result << inv unless inv.strip.empty? }
      end
      result.uniq
    end

    private def emit_monitor_structure(
      td : CIR::TypeDef,
      struct_name : String,
      inv_name : String,
      invs : Array(String),
    ) : String
      field_lines = td.fields.compact_map do |f|
        bare = f.name.lstrip('@')
        lean_t = monitor_field_lean_type(f.type_name)
        next nil unless lean_t
        "  #{Backend::ValueLowering.sanitize_ident(bare)} : #{lean_t}"
      end
      if field_lines.empty?
        field_lines << "  _state : Int"
      end

      conj = invs.map { |inv| "(#{translate_invariant_expr(inv, td.fields, "s")})" }.join(" ∧ ")
      String.build do |io|
        io << "structure #{struct_name} where\n"
        io << field_lines.join("\n") << "\n"
        io << "  deriving Repr\n\n"
        io << "def #{inv_name} (s : #{struct_name}) : Prop :=\n"
        io << "  #{conj}"
      end
    end

    private def monitor_field_lean_type(type_name : String) : String?
      base = EscapeAnalyzer.base_type_name(type_name)
      return nil if base == "Mutex" || base == "RWLock"
      case base
      when "Int8", "Int16", "Int32", "Int64", "Int128",
           "UInt8", "UInt16", "UInt32", "UInt64", "UInt128"
        "Int"
      when "Bool"
        "Bool"
      when "String"
        "String"
      else
        "Int"
      end
    end

    private def collect_unlock_obligations_in_stmts(
      td : CIR::TypeDef,
      struct_name : String,
      inv_name : String,
      invs : Array(String),
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      obligations : Array(MonitorUnlockObligation),
      &next_idx : -> Int32
    ) : Nil
      stmts.each do |stmt|
        if stmt.kind == "sync"
          raw_lock = stmt.lock_name || "@lock"
          norm_lock = LockGraph.normalize_lock_name(raw_lock)
          sync_idx = next_idx.call

          state = initial_field_state(td.fields)
          extra_params = {} of String => String
          path_conds = [] of String
          exit_counter = 0
          next_exit = -> { exit_counter += 1; exit_counter - 1 }

          normal_reachable = walk_sync_exit_paths(
            td: td,
            struct_name: struct_name,
            inv_name: inv_name,
            invs: invs,
            fn: fn,
            lock_name: norm_lock,
            sync_idx: sync_idx,
            stmts: stmt.body,
            state: state,
            path_conds: path_conds,
            extra_params: extra_params,
            enclosing_ensures: [] of Array(CIR::Stmt),
            obligations: obligations,
            next_exit: next_exit,
          )

          if normal_reachable
            emit_single_unlock_vc(
              td: td,
              struct_name: struct_name,
              inv_name: inv_name,
              invs: invs,
              fn: fn,
              lock_name: norm_lock,
              sync_idx: sync_idx,
              exit_idx: next_exit.call,
              exit_kind: MonitorUnlockKind::Normal,
              span: stmt.span,
              state: state,
              path_conds: path_conds,
              extra_params: extra_params,
              obligations: obligations,
            )
          end
        else
          if cond = stmt.cond
            collect_unlock_obligations_in_expr(
              td, struct_name, inv_name, invs, fn, cond, obligations, &next_idx
            )
          end
          if expr = stmt.expr
            collect_unlock_obligations_in_expr(
              td, struct_name, inv_name, invs, fn, expr, obligations, &next_idx
            )
          end
          collect_unlock_obligations_in_stmts(
            td, struct_name, inv_name, invs, fn, stmt.body, obligations, &next_idx
          )
          collect_unlock_obligations_in_stmts(
            td, struct_name, inv_name, invs, fn, stmt.else_body, obligations, &next_idx
          )
          collect_unlock_obligations_in_stmts(
            td, struct_name, inv_name, invs, fn, stmt.ensure_body, obligations, &next_idx
          )
        end
      end
    end

    private def collect_unlock_obligations_in_expr(
      td : CIR::TypeDef,
      struct_name : String,
      inv_name : String,
      invs : Array(String),
      fn : CIR::Function,
      expr : CIR::Expr,
      obligations : Array(MonitorUnlockObligation),
      &next_idx : -> Int32
    ) : Nil
      if target = expr.target
        collect_unlock_obligations_in_expr(
          td, struct_name, inv_name, invs, fn, target, obligations, &next_idx
        )
      end
      expr.args.each do |arg|
        collect_unlock_obligations_in_expr(
          td, struct_name, inv_name, invs, fn, arg, obligations, &next_idx
        )
      end
      if block = expr.inlined_block
        collect_unlock_obligations_in_stmts(
          td, struct_name, inv_name, invs, fn, block, obligations, &next_idx
        )
      end
    end

    # Returns `true` if normal control flow can fall through past `stmts`.
    private def walk_sync_exit_paths(
      td : CIR::TypeDef,
      struct_name : String,
      inv_name : String,
      invs : Array(String),
      fn : CIR::Function,
      lock_name : String,
      sync_idx : Int32,
      stmts : Array(CIR::Stmt),
      state : Hash(String, String),
      path_conds : Array(String),
      extra_params : Hash(String, String),
      enclosing_ensures : Array(Array(CIR::Stmt)),
      obligations : Array(MonitorUnlockObligation),
      next_exit : -> Int32,
    ) : Bool
      stmts.each do |stmt|
        case stmt.kind
        when "assign", "ivar_assign"
          if (target = stmt.target) && (expr = stmt.expr)
            if target.starts_with?('@')
              bare = Backend::ValueLowering.sanitize_ident(target.lstrip('@'))
              if state.has_key?(bare)
                state[bare] = translate_expr_to_lean(expr, state, extra_params, bare)
              end
            end
          end
        when "return"
          exit_state = state.dup
          exit_params = extra_params.dup
          enclosing_ensures.reverse_each do |ens|
            apply_ensure_updates(ens, exit_state, exit_params)
          end
          emit_single_unlock_vc(
            td: td,
            struct_name: struct_name,
            inv_name: inv_name,
            invs: invs,
            fn: fn,
            lock_name: lock_name,
            sync_idx: sync_idx,
            exit_idx: next_exit.call,
            exit_kind: MonitorUnlockKind::EarlyReturn,
            span: stmt.span,
            state: exit_state,
            path_conds: path_conds,
            extra_params: exit_params,
            obligations: obligations,
          )
          return false
        when "raise"
          exit_state = state.dup
          exit_params = extra_params.dup
          enclosing_ensures.reverse_each do |ens|
            apply_ensure_updates(ens, exit_state, exit_params)
          end
          emit_single_unlock_vc(
            td: td,
            struct_name: struct_name,
            inv_name: inv_name,
            invs: invs,
            fn: fn,
            lock_name: lock_name,
            sync_idx: sync_idx,
            exit_idx: next_exit.call,
            exit_kind: MonitorUnlockKind::RaiseUnwind,
            span: stmt.span,
            state: exit_state,
            path_conds: path_conds,
            extra_params: exit_params,
            obligations: obligations,
          )
          return false
        when "try_ensure"
          body_state = state.dup
          body_conds = path_conds.dup
          body_params = extra_params.dup
          nested_ensures = enclosing_ensures + [stmt.ensure_body]
          body_falls_through = walk_sync_exit_paths(
            td: td,
            struct_name: struct_name,
            inv_name: inv_name,
            invs: invs,
            fn: fn,
            lock_name: lock_name,
            sync_idx: sync_idx,
            stmts: stmt.body,
            state: body_state,
            path_conds: body_conds,
            extra_params: body_params,
            enclosing_ensures: nested_ensures,
            obligations: obligations,
            next_exit: next_exit,
          )

          # Apply ensure_body on the unwinding path and emit a dedicated VC.
          unwind_state = body_state.dup
          unwind_params = body_params.dup
          apply_ensure_updates(stmt.ensure_body, unwind_state, unwind_params)
          emit_single_unlock_vc(
            td: td,
            struct_name: struct_name,
            inv_name: inv_name,
            invs: invs,
            fn: fn,
            lock_name: lock_name,
            sync_idx: sync_idx,
            exit_idx: next_exit.call,
            exit_kind: MonitorUnlockKind::TryEnsureUnwind,
            span: stmt.span,
            state: unwind_state,
            path_conds: body_conds,
            extra_params: unwind_params,
            obligations: obligations,
          )

          else_falls_through = false
          else_unwind_state = state.dup
          else_unwind_params = extra_params.dup
          unless stmt.else_body.empty?
            else_state = state.dup
            else_conds = path_conds.dup
            else_params = extra_params.dup
            else_falls_through = walk_sync_exit_paths(
              td: td,
              struct_name: struct_name,
              inv_name: inv_name,
              invs: invs,
              fn: fn,
              lock_name: lock_name,
              sync_idx: sync_idx,
              stmts: stmt.else_body,
              state: else_state,
              path_conds: else_conds,
              extra_params: else_params,
              enclosing_ensures: nested_ensures,
              obligations: obligations,
              next_exit: next_exit,
            )

            else_unwind_state = else_state.dup
            else_unwind_params = else_params.dup
            apply_ensure_updates(stmt.ensure_body, else_unwind_state, else_unwind_params)
            emit_single_unlock_vc(
              td: td,
              struct_name: struct_name,
              inv_name: inv_name,
              invs: invs,
              fn: fn,
              lock_name: lock_name,
              sync_idx: sync_idx,
              exit_idx: next_exit.call,
              exit_kind: MonitorUnlockKind::TryEnsureUnwind,
              span: stmt.span,
              state: else_unwind_state,
              path_conds: else_conds,
              extra_params: else_unwind_params,
              obligations: obligations,
            )
          end

          if body_falls_through && !else_falls_through
            unwind_state.each { |k, v| state[k] = v }
            unwind_params.each { |k, v| extra_params[k] = v }
          elsif else_falls_through && !body_falls_through
            else_unwind_state.each { |k, v| state[k] = v }
            else_unwind_params.each { |k, v| extra_params[k] = v }
          elsif body_falls_through && else_falls_through
            unwind_state.each { |k, v| state[k] = v }
            unwind_params.each { |k, v| extra_params[k] = v }
            else_unwind_params.each { |k, v| extra_params[k] = v }
          else
            unwind_state.each { |k, v| state[k] = v }
            unwind_params.each { |k, v| extra_params[k] = v }
            return false
          end
        when "if"
          cond_lean = stmt.cond.try { |c| translate_expr_to_lean(c, state, extra_params, "cond") }

          then_state = state.dup
          then_conds = path_conds.dup
          then_conds << cond_lean if cond_lean
          then_params = extra_params.dup
          then_falls = walk_sync_exit_paths(
            td, struct_name, inv_name, invs, fn, lock_name, sync_idx,
            stmt.body, then_state, then_conds, then_params, enclosing_ensures, obligations, next_exit,
          )

          else_state = state.dup
          else_conds = path_conds.dup
          else_conds << "¬(#{cond_lean})" if cond_lean
          else_params = extra_params.dup
          else_falls = walk_sync_exit_paths(
            td, struct_name, inv_name, invs, fn, lock_name, sync_idx,
            stmt.else_body, else_state, else_conds, else_params, enclosing_ensures, obligations, next_exit,
          )

          if then_falls && !else_falls
            then_state.each { |k, v| state[k] = v }
            then_params.each { |k, v| extra_params[k] = v }
          elsif else_falls && !then_falls
            else_state.each { |k, v| state[k] = v }
            else_params.each { |k, v| extra_params[k] = v }
          elsif !then_falls && !else_falls
            return false
          else
            # Both branches fall through: keep post-branch updates conservatively
            then_params.each { |k, v| extra_params[k] = v }
            else_params.each { |k, v| extra_params[k] = v }
          end
        when "while"
          body_state = state.dup
          body_conds = path_conds.dup
          body_params = extra_params.dup
          walk_sync_exit_paths(
            td, struct_name, inv_name, invs, fn, lock_name, sync_idx,
            stmt.body, body_state, body_conds, body_params, enclosing_ensures, obligations, next_exit,
          )
        end
      end
      true
    end

    private def apply_ensure_updates(
      ensure_stmts : Array(CIR::Stmt),
      state : Hash(String, String),
      extra_params : Hash(String, String),
    ) : Nil
      ensure_stmts.each do |stmt|
        if (stmt.kind == "assign" || stmt.kind == "ivar_assign") && (target = stmt.target) && (expr = stmt.expr)
          if target.starts_with?('@')
            bare = Backend::ValueLowering.sanitize_ident(target.lstrip('@'))
            if state.has_key?(bare)
              state[bare] = translate_expr_to_lean(expr, state, extra_params, bare)
            end
          end
        end
        apply_ensure_updates(stmt.body, state, extra_params)
        apply_ensure_updates(stmt.else_body, state, extra_params)
      end
    end

    private def emit_single_unlock_vc(
      td : CIR::TypeDef,
      struct_name : String,
      inv_name : String,
      invs : Array(String),
      fn : CIR::Function,
      lock_name : String,
      sync_idx : Int32,
      exit_idx : Int32,
      exit_kind : MonitorUnlockKind,
      span : CIR::Span,
      state : Hash(String, String),
      path_conds : Array(String),
      extra_params : Hash(String, String),
      obligations : Array(MonitorUnlockObligation),
    ) : Nil
      fn_slug = Backend::ValueLowering.sanitize_ident(fn.id)
      lock_slug = Backend::ValueLowering.sanitize_ident(lock_name.lstrip('@'))
      kind_slug = exit_kind.to_s.underscore
      vc_id = "vc_mon_#{fn_slug}_#{lock_slug}_#{sync_idx}_#{exit_idx}_#{kind_slug}"

      changed = state.compact_map do |field, expr|
        next nil if expr == "s_pre.#{field}"
        "#{field} := #{expr}"
      end
      post_expr = if changed.empty?
                    "s_pre"
                  else
                    "{ s_pre with #{changed.join(", ")} }"
                  end

      param_lines = ["(s_pre : #{struct_name})"]
      extra_params.keys.sort.each do |pname|
        param_lines << "(#{pname} : #{extra_params[pname]})"
      end
      param_lines << "(h_entry : #{inv_name} s_pre)"
      path_conds.each_with_index do |cond, ci|
        param_lines << "(h_cond_#{ci} : #{cond})"
      end

      theorem = String.build do |io|
        io << "/-- Monitor invariant VC for `#{fn.id}` unlock (`#{kind_slug}`) via #{lock_name} at #{span} -/\n"
        io << "theorem #{vc_id}\n"
        param_lines.each do |pl|
          io << "    #{pl}\n"
        end
        io << "    :\n"
        io << "    let s_post := #{post_expr}\n"
        io << "    #{inv_name} s_post := by\n"
        io << "  unfold #{inv_name} at h_entry ⊢\n"
        io << "  simp only []\n"
        io << "  omega"
      end

      obligations << MonitorUnlockObligation.new(
        id: vc_id,
        owner: td.name,
        function_id: fn.id,
        lock_name: lock_name,
        exit_kind: exit_kind,
        span: span,
        invariants: invs,
        lean_theorem: theorem,
      )
    end

    private def initial_field_state(fields : Array(CIR::Field)) : Hash(String, String)
      state = {} of String => String
      fields.each do |f|
        next unless monitor_field_lean_type(f.type_name)
        bare = Backend::ValueLowering.sanitize_ident(f.name.lstrip('@'))
        state[bare] = "s_pre.#{bare}"
      end
      state
    end

    private def translate_invariant_expr(
      raw : String,
      fields : Array(CIR::Field),
      state_var : String,
    ) : String
      expr = raw.strip
      expr = expr.gsub(/&&/, " ∧ ")
      expr = expr.gsub(/\|\|/, " ∨ ")
      expr = expr.gsub(/!=/, " ≠ ")
      expr = expr.gsub(/==/, " = ")
      expr = expr.gsub(/>=/, " ≥ ")
      expr = expr.gsub(/<=/, " ≤ ")

      # Replace explicit `@field` references first.
      expr = expr.gsub(/@([A-Za-z_][A-Za-z0-9_]*)/) do |_match, m|
        "#{state_var}.#{Backend::ValueLowering.sanitize_ident(m[1])}"
      end

      # Also qualify bare field names when not already qualified with `state_var.`.
      fields.each do |f|
        next unless monitor_field_lean_type(f.type_name)
        bare = Backend::ValueLowering.sanitize_ident(f.name.lstrip('@'))
        expr = expr.gsub(/(?<!\.)\b#{Regex.escape(bare)}\b/, "#{state_var}.#{bare}")
      end

      expr.gsub(/\s+/, " ").strip
    end

    private def translate_expr_to_lean(
      expr : CIR::Expr,
      state : Hash(String, String),
      extra_params : Hash(String, String),
      hint : String,
    ) : String
      case expr.kind
      when "lit_int"
        if val = expr.value
          str = val.as_i64?.try(&.to_s) || val.to_s
          if str.starts_with?('-')
            "(#{str})"
          else
            str
          end
        else
          "0"
        end
      when "lit_bool"
        expr.value.try(&.as_bool?) ? "true" : "false"
      when "ivar"
        if name = expr.name
          bare = Backend::ValueLowering.sanitize_ident(name.lstrip('@'))
          state[bare]? || "s_pre.#{bare}"
        else
          "0"
        end
      when "var"
        if name = expr.name
          ident = Backend::ValueLowering.sanitize_ident(name)
          extra_params[ident] ||= monitor_field_lean_type(expr.type_name) || "Int"
          ident
        else
          "0"
        end
      when "prim"
        if op = expr.op
          args = expr.args.map { |a| translate_expr_to_lean(a, state, extra_params, hint) }
          case op
          when CIR::PrimOp::AddChecked, CIR::PrimOp::AddWrap
            return "(#{args[0]} + #{args[1]})" if args.size >= 2
          when CIR::PrimOp::SubChecked, CIR::PrimOp::SubWrap
            return "(#{args[0]} - #{args[1]})" if args.size >= 2
          when CIR::PrimOp::MulChecked, CIR::PrimOp::MulWrap
            return "(#{args[0]} * #{args[1]})" if args.size >= 2
          when CIR::PrimOp::Eq
            return "(#{args[0]} = #{args[1]})" if args.size >= 2
          when CIR::PrimOp::Neq
            return "(#{args[0]} ≠ #{args[1]})" if args.size >= 2
          when CIR::PrimOp::Lt
            return "(#{args[0]} < #{args[1]})" if args.size >= 2
          when CIR::PrimOp::Lte
            return "(#{args[0]} ≤ #{args[1]})" if args.size >= 2
          when CIR::PrimOp::Gt
            return "(#{args[0]} > #{args[1]})" if args.size >= 2
          when CIR::PrimOp::Gte
            return "(#{args[0]} ≥ #{args[1]})" if args.size >= 2
          when CIR::PrimOp::BoolAnd
            return "(#{args[0]} ∧ #{args[1]})" if args.size >= 2
          when CIR::PrimOp::BoolOr
            return "(#{args[0]} ∨ #{args[1]})" if args.size >= 2
          when CIR::PrimOp::BoolNot
            return "(¬#{args[0]})" if args.size >= 1
          end
        end
        fresh = "v_#{Backend::ValueLowering.sanitize_ident(hint)}_#{extra_params.size}"
        extra_params[fresh] = "Int"
        fresh
      else
        fresh = "v_#{Backend::ValueLowering.sanitize_ident(hint)}_#{extra_params.size}"
        extra_params[fresh] = "Int"
        fresh
      end
    end

    # -----------------------------------------------------------------------
    # Shared helper utilities
    # -----------------------------------------------------------------------

    private def resolve_callees(
      caller_fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
    ) : Array(CIR::Function)
      method_name = expr.name
      return [] of CIR::Function unless method_name && !method_name.empty?

      target = expr.target
      if target.nil? || target.name == "self"
        if list = @funcs_by_owner_and_name[{caller_fn.owner, method_name}]?
          return list
        end
        return @funcs_by_base_id[method_name]? || [] of CIR::Function
      end

      recv_type = resolve_expr_type(target, caller_fn.owner, var_types)
      if !recv_type.empty? && recv_type != "Unknown"
        base_type = EscapeAnalyzer.base_type_name(recv_type)
        if list = @funcs_by_owner_and_name[{base_type, method_name}]?
          return list
        end
        if list = @funcs_by_owner_and_name[{recv_type, method_name}]?
          return list
        end
      end

      if tname = target.name
        if list = @funcs_by_owner_and_name[{tname, method_name}]?
          return list
        end
      end

      [] of CIR::Function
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

    private def collect_fn_var_types(fn : CIR::Function) : Hash(String, String)
      collect_fn_var_types_and_locals(fn)[0]
    end
  end
end
