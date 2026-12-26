require "../cir"
require "./escape_analyzer"

module CrystalVerifier::Analysis
  enum ExecContextKind
    Isolated
    Concurrent
    Parallel
  end

  enum BootPhase
    PreConcurrencyBoot
    ConcurrentSteadyState
  end

  record ContextInstance, kind : ExecContextKind, id : String

  class ExecutionContextResult
    getter has_closed_world_main : Bool
    getter has_barrier : Bool
    getter default_resized : Bool
    getter fn_contexts : Hash(String, Set(ContextInstance))
    getter fn_multi_instance : Set(String)
    getter concurrent_reachable_fns : Set(String)
    getter boot_only_fns : Set(String)
    getter fn_can_yield : Set(String)
    getter getter_roots : Hash(Tuple(String, String), Tuple(String, String))
    getter pre_boot_stmt_indices : Set(Int32)
    getter called_fns : Set(String)
    getter called_method_names : Set(String)

    def initialize(
      @has_closed_world_main : Bool = false,
      @has_barrier : Bool = false,
      @default_resized : Bool = false,
      @fn_contexts : Hash(String, Set(ContextInstance)) = {} of String => Set(ContextInstance),
      @fn_multi_instance : Set(String) = Set(String).new,
      @concurrent_reachable_fns : Set(String) = Set(String).new,
      @boot_only_fns : Set(String) = Set(String).new,
      @fn_can_yield : Set(String) = Set(String).new,
      @getter_roots : Hash(Tuple(String, String), Tuple(String, String)) = {} of Tuple(String, String) => Tuple(String, String),
      @pre_boot_stmt_indices : Set(Int32) = Set(Int32).new,
      @called_fns : Set(String) = Set(String).new,
      @called_method_names : Set(String) = Set(String).new,
    )
    end

    def effective_context_for(contexts : Set(ContextInstance), assume_parallel_default : Bool = true) : ExecContextKind
      if contexts.empty?
        return (assume_parallel_default || @default_resized) ? ExecContextKind::Parallel : ExecContextKind::Concurrent
      end
      return ExecContextKind::Parallel if contexts.any? { |c| c.kind == ExecContextKind::Parallel }
      # Two distinct contexts (e.g., two Concurrent contexts or Isolated + Concurrent)
      # execute on separate OS threads and therefore run in parallel with each other.
      return ExecContextKind::Parallel if contexts.size >= 2
      contexts.first.kind
    end

    def fn_yields?(fn_id : String) : Bool
      @fn_can_yield.includes?(fn_id)
    end
  end

  # Meta RacerD boot-phase dominator filter, Crystal 1.22.3 ExecutionContext
  # scoping analyzer, interprocedural CanYield propagator, and simple getter
  # resolver.
  class ExecutionContextAnalyzer
    MULTI_ITER_METHODS = Set{
      "times", "each", "each_with_index", "each_key", "each_value",
      "map", "upto", "downto", "step", "loop",
    }

    def initialize(
      @mod : CIR::Module,
      @assume_parallel_default : Bool = true,
      @shared_roots : Set(String) = Set(String).new,
    )
      @types_by_name = {} of String => CIR::TypeDef
      @funcs_by_id = {} of String => CIR::Function
      @funcs_by_owner_and_name = {} of Tuple(String, String) => Array(CIR::Function)
      @funcs_by_name = {} of String => Array(CIR::Function)

      @mod.types.each { |td| @types_by_name[td.name] = td }
      @mod.functions.each do |fn|
        @funcs_by_id[fn.id] = fn
        (@funcs_by_owner_and_name[{fn.owner, fn.name}] ||= [] of CIR::Function) << fn
        (@funcs_by_name[fn.name] ||= [] of CIR::Function) << fn
      end
    end

    def analyze : ExecutionContextResult
      default_resized = detect_default_resize
      getter_roots = detect_getter_roots
      fn_callees = build_fn_callees
      fn_can_yield = compute_can_yield(fn_callees)
      main_fn = @mod.functions.find { |f| f.id == "<main>" || f.is_main == true }

      fn_contexts = {} of String => Set(ContextInstance)
      fn_multi = Set(String).new
      concurrent_reachable = Set(String).new
      boot_reachable = Set(String).new
      pre_boot_indices = Set(Int32).new
      has_barrier = false

      default_ctx = ContextInstance.new(
        (@assume_parallel_default || default_resized) ? ExecContextKind::Parallel : ExecContextKind::Concurrent,
        "default",
      )

      if main_fn
        # Compute which functions transitively contain a concurrency barrier.
        fn_has_barrier = compute_fn_has_barrier(fn_callees)

        first_barrier_idx : Int32? = nil
        main_fn.body.each_with_index do |stmt, idx|
          if stmt_is_barrier?(stmt, fn_has_barrier, main_fn)
            first_barrier_idx = idx
            break
          end
        end

        has_barrier = !first_barrier_idx.nil? || fn_has_barrier.any? { |id| id != main_fn.id }
        var_types = collect_var_types(main_fn)

        if bidx = first_barrier_idx
          main_fn.body.each_with_index do |stmt, idx|
            if idx < bidx
              pre_boot_indices << idx
              collect_callees_from_stmt(main_fn, stmt, var_types, boot_reachable)
            else
              collect_callees_from_stmt(main_fn, stmt, var_types, concurrent_reachable)
              walk_context_stmt(main_fn, stmt, var_types, current_ctx: default_ctx, in_loop: false, default_ctx: default_ctx, fn_contexts: fn_contexts, fn_multi: fn_multi, spawned_callees: concurrent_reachable)
            end
          end
        else
          # No barrier in <main>; still inspect every function for spawns.
          @mod.functions.each do |fn|
            next if fn.name == "initialize"
            vt = collect_var_types(fn)
            fn.body.each do |stmt|
              walk_context_stmt(fn, stmt, vt, current_ctx: default_ctx, in_loop: false, default_ctx: default_ctx, fn_contexts: fn_contexts, fn_multi: fn_multi, spawned_callees: concurrent_reachable)
            end
          end
        end

        # Also inspect non-main functions for nested spawns so barriers inside helpers propagate.
        @mod.functions.each do |fn|
          next if fn.id == main_fn.id || fn.name == "initialize"
          vt = collect_var_types(fn)
          fn.body.each do |stmt|
            walk_context_stmt(fn, stmt, vt, current_ctx: nil, in_loop: false, default_ctx: default_ctx, fn_contexts: fn_contexts, fn_multi: fn_multi, spawned_callees: concurrent_reachable)
          end
        end
      else
        # Library / synthetic module without <main>
        @mod.functions.each do |fn|
          next if fn.name == "initialize"
          concurrent_reachable << fn.id
          vt = collect_var_types(fn)
          fn.body.each do |stmt|
            walk_context_stmt(fn, stmt, vt, current_ctx: default_ctx, in_loop: false, default_ctx: default_ctx, fn_contexts: fn_contexts, fn_multi: fn_multi, spawned_callees: concurrent_reachable)
          end
        end
      end

      # Transitive closure for concurrent_reachable and boot_reachable.
      close_reachable(concurrent_reachable, fn_callees)
      close_reachable(boot_reachable, fn_callees)
      boot_only = boot_reachable - concurrent_reachable

      # Interprocedural context propagation along call graph.
      propagate_contexts(fn_contexts, fn_multi, default_ctx, fn_callees)

      called_fns = Set(String).new
      fn_callees.each_value do |callees|
        callees.each { |cid| called_fns << cid }
      end
      called_method_names = collect_all_called_method_names

      ExecutionContextResult.new(
        has_closed_world_main: !main_fn.nil?,
        has_barrier: has_barrier,
        default_resized: default_resized,
        fn_contexts: fn_contexts,
        fn_multi_instance: fn_multi,
        concurrent_reachable_fns: concurrent_reachable,
        boot_only_fns: boot_only,
        fn_can_yield: fn_can_yield,
        getter_roots: getter_roots,
        pre_boot_stmt_indices: pre_boot_indices,
        called_fns: called_fns,
        called_method_names: called_method_names,
      )
    end

    private def collect_all_called_method_names : Set(String)
      names = Set(String).new
      @mod.functions.each do |fn|
        fn.body.each { |s| collect_call_names_from_stmt(s, names) }
        fn.calls.each do |c|
          base = c.split('@', 2).first
          mname = if idx = base.rindex('#')
                    base[(idx + 1)..]
                  elsif idx = base.rindex('.')
                    base[(idx + 1)..]
                  else
                    base
                  end
          names << mname unless mname.empty?
        end
      end
      names
    end

    private def collect_call_names_from_stmt(stmt : CIR::Stmt, names : Set(String)) : Nil
      collect_call_names_from_expr(stmt.cond.not_nil!, names) if stmt.cond
      collect_call_names_from_expr(stmt.expr.not_nil!, names) if stmt.expr
      stmt.body.each { |s| collect_call_names_from_stmt(s, names) }
      stmt.else_body.each { |s| collect_call_names_from_stmt(s, names) }
      stmt.ensure_body.each { |s| collect_call_names_from_stmt(s, names) }
    end

    private def collect_call_names_from_expr(expr : CIR::Expr, names : Set(String)) : Nil
      if expr.kind == "call" && (mname = expr.name) && !mname.empty?
        names << mname
      end
      collect_call_names_from_expr(expr.target.not_nil!, names) if expr.target
      expr.args.each { |a| collect_call_names_from_expr(a, names) }
      if blk = expr.inlined_block
        blk.each { |s| collect_call_names_from_stmt(s, names) }
      end
    end

    private def build_fn_callees : Hash(String, Set(String))
      callees_map = {} of String => Set(String)
      @mod.functions.each do |fn|
        vt = collect_var_types(fn)
        direct = Set(String).new
        fn.body.each { |s| collect_callees_from_stmt(fn, s, vt, direct) }
        fn.calls.each do |c|
          resolve_call_string(c).each { |target| direct << target.id }
        end
        callees_map[fn.id] = direct
      end
      callees_map
    end

    private def detect_default_resize : Bool
      @mod.functions.any? do |fn|
        fn.calls.any? { |c| c.includes?("ExecutionContext") && c.ends_with?("#resize") } ||
          stmts_contain_resize?(fn.body)
      end
    end

    private def stmts_contain_resize?(stmts : Array(CIR::Stmt)) : Bool
      stmts.any? do |s|
        (s.cond && expr_contains_resize?(s.cond.not_nil!)) ||
          (s.expr && expr_contains_resize?(s.expr.not_nil!)) ||
          stmts_contain_resize?(s.body) ||
          stmts_contain_resize?(s.else_body) ||
          stmts_contain_resize?(s.ensure_body)
      end
    end

    private def expr_contains_resize?(expr : CIR::Expr) : Bool
      if expr.kind == "call" && expr.name == "resize"
        t = "#{expr.target.try(&.type_name)} #{expr.target.try(&.name)}"
        return true if t.includes?("ExecutionContext") || t.includes?("Parallel")
      end
      (expr.target && expr_contains_resize?(expr.target.not_nil!)) ||
        expr.args.any? { |a| expr_contains_resize?(a) } ||
        (expr.inlined_block && stmts_contain_resize?(expr.inlined_block.not_nil!)) ||
        false
    end

    private def detect_getter_roots : Hash(Tuple(String, String), Tuple(String, String))
      # Maps {owner, method_name} => {canonical_state_root, field_type_name}
      map = {} of Tuple(String, String) => Tuple(String, String)
      @mod.functions.each do |fn|
        next if fn.owner.empty? || fn.owner == "<main>" || !fn.params.empty?
        next unless fn.body.size == 1
        stmt = fn.body.first
        expr = case stmt.kind
               when "expr", "return" then stmt.expr
               else                       nil
               end
        next unless expr
        if expr.kind == "cvar" && (cname = expr.name)
          tname = lookup_class_field_type(fn.owner, cname) || expr.type_name
          map[{fn.owner, fn.name}] = {"#{fn.owner}::#{cname}", tname}
        elsif expr.kind == "ivar" && (iname = expr.name)
          norm = EscapeAnalyzer.normalize_ivar(iname)
          tname = lookup_field_type(fn.owner, norm) || expr.type_name
          map[{fn.owner, fn.name}] = {"#{fn.owner}##{norm}", tname}
        end
      end
      map
    end

    private def compute_can_yield(fn_callees : Hash(String, Set(String))) : Set(String)
      yielding = Set(String).new
      @mod.functions.each do |fn|
        if fn.effects.includes?(CIR::Effect::CanYield) || stmts_yield?(fn.body)
          yielding << fn.id
        end
      end

      changed = true
      while changed
        changed = false
        @mod.functions.each do |fn|
          next if yielding.includes?(fn.id)
          if (callees = fn_callees[fn.id]?) && callees.any? { |cid| yielding.includes?(cid) }
            yielding << fn.id
            changed = true
          end
        end
      end
      yielding
    end

    private def stmts_yield?(stmts : Array(CIR::Stmt)) : Bool
      stmts.any? do |s|
        next true if s.kind == "yield" || s.kind == "spawn" || s.kind == "channel_send"
        next true if s.cond && expr_yields?(s.cond.not_nil!)
        next true if s.expr && expr_yields?(s.expr.not_nil!)
        stmts_yield?(s.body) || stmts_yield?(s.else_body) || stmts_yield?(s.ensure_body)
      end
    end

    private def expr_yields?(expr : CIR::Expr) : Bool
      return true if expr.kind == "yield"
      if expr.kind == "call"
        name = expr.name || ""
        return true if name.in?("yield", "spawn", "sleep", "receive", "receive?")
        t = "#{expr.target.try(&.type_name)} #{expr.target.try(&.name)}"
        return true if name == "send" && t.includes?("Channel")
        return true if name == "wait" && (t.includes?("WaitGroup") || t.includes?("Isolated"))
      end
      (expr.target && expr_yields?(expr.target.not_nil!)) ||
        expr.args.any? { |a| expr_yields?(a) } ||
        (expr.inlined_block && stmts_yield?(expr.inlined_block.not_nil!)) ||
        false
    end

    private def compute_fn_has_barrier(fn_callees : Hash(String, Set(String))) : Set(String)
      barriers = Set(String).new
      @mod.functions.each do |fn|
        if fn.body.any? { |s| stmt_has_direct_barrier?(s) }
          barriers << fn.id
        end
      end
      changed = true
      while changed
        changed = false
        @mod.functions.each do |fn|
          next if barriers.includes?(fn.id)
          if (callees = fn_callees[fn.id]?) && callees.any? { |cid| barriers.includes?(cid) }
            barriers << fn.id
            changed = true
          end
        end
      end
      barriers
    end

    private def stmt_is_barrier?(stmt : CIR::Stmt, fn_has_barrier : Set(String), fn : CIR::Function) : Bool
      return true if stmt_has_direct_barrier?(stmt)
      vt = collect_var_types(fn)
      callees = Set(String).new
      collect_callees_from_stmt(fn, stmt, vt, callees)
      callees.any? { |cid| fn_has_barrier.includes?(cid) }
    end

    private def stmt_has_direct_barrier?(stmt : CIR::Stmt) : Bool
      return true if stmt.kind == "spawn"
      return true if stmt.cond && expr_has_direct_barrier?(stmt.cond.not_nil!)
      return true if stmt.expr && expr_has_direct_barrier?(stmt.expr.not_nil!)
      stmt.body.any? { |s| stmt_has_direct_barrier?(s) } ||
        stmt.else_body.any? { |s| stmt_has_direct_barrier?(s) } ||
        stmt.ensure_body.any? { |s| stmt_has_direct_barrier?(s) }
    end

    private def expr_has_direct_barrier?(expr : CIR::Expr) : Bool
      if expr.kind == "call"
        name = expr.name || ""
        t = "#{expr.target.try(&.type_name)} #{expr.target.try(&.name)}"
        return true if name == "spawn"
        return true if name == "listen" && t.includes?("HTTP::Server")
        return true if name == "resize" && (t.includes?("ExecutionContext") || t.includes?("Parallel"))
        if name == "new" && (t.includes?("Fiber::ExecutionContext::Parallel") || t.includes?("Fiber::ExecutionContext::Isolated") || t.includes?("Fiber::ExecutionContext::Concurrent"))
          return true
        end
      end
      (expr.target && expr_has_direct_barrier?(expr.target.not_nil!)) ||
        expr.args.any? { |a| expr_has_direct_barrier?(a) } ||
        (expr.inlined_block && expr.inlined_block.not_nil!.any? { |s| stmt_has_direct_barrier?(s) }) ||
        false
    end

    private def walk_context_stmt(
      fn : CIR::Function,
      stmt : CIR::Stmt,
      var_types : Hash(String, String),
      current_ctx : ContextInstance?,
      in_loop : Bool,
      default_ctx : ContextInstance,
      fn_contexts : Hash(String, Set(ContextInstance)),
      fn_multi : Set(String),
      spawned_callees : Set(String),
    ) : Nil
      if stmt.kind == "spawn"
        ctx = resolve_spawn_context(stmt, current_ctx, default_ctx)
        callees = Set(String).new
        stmt.body.each { |s| collect_callees_from_stmt(fn, s, var_types, callees) }
        callees.each do |cid|
          (fn_contexts[cid] ||= Set(ContextInstance).new) << ctx
          fn_multi << cid if in_loop
          spawned_callees << cid
        end
        stmt.body.each do |s|
          walk_context_stmt(fn, s, var_types, ctx, false, default_ctx, fn_contexts, fn_multi, spawned_callees)
        end
        return
      end

      next_loop = in_loop || stmt.kind == "while"
      if cond = stmt.cond
        walk_context_expr(fn, cond, var_types, current_ctx, next_loop, default_ctx, fn_contexts, fn_multi, spawned_callees)
      end
      if expr = stmt.expr
        walk_context_expr(fn, expr, var_types, current_ctx, next_loop, default_ctx, fn_contexts, fn_multi, spawned_callees)
      end
      stmt.body.each { |s| walk_context_stmt(fn, s, var_types, current_ctx, next_loop, default_ctx, fn_contexts, fn_multi, spawned_callees) }
      stmt.else_body.each { |s| walk_context_stmt(fn, s, var_types, current_ctx, next_loop, default_ctx, fn_contexts, fn_multi, spawned_callees) }
      stmt.ensure_body.each { |s| walk_context_stmt(fn, s, var_types, current_ctx, next_loop, default_ctx, fn_contexts, fn_multi, spawned_callees) }
    end

    private def walk_context_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      current_ctx : ContextInstance?,
      in_loop : Bool,
      default_ctx : ContextInstance,
      fn_contexts : Hash(String, Set(ContextInstance)),
      fn_multi : Set(String),
      spawned_callees : Set(String),
    ) : Nil
      if expr.kind == "call" && (expr.name == "spawn" || (expr.inlined_block.try { |b| b.size == 1 && b.first.kind == "spawn" } || false))
        if target = expr.target
          walk_context_expr(fn, target, var_types, current_ctx, in_loop, default_ctx, fn_contexts, fn_multi, spawned_callees)
        end
        if blk = expr.inlined_block
          blk.each do |s|
            if s.kind == "spawn"
              walk_context_stmt(fn, s, var_types, current_ctx, in_loop, default_ctx, fn_contexts, fn_multi, spawned_callees)
            else
              ctx = infer_expr_spawn_context(expr, current_ctx, default_ctx)
              callees = Set(String).new
              collect_callees_from_stmt(fn, s, var_types, callees)
              callees.each do |cid|
                (fn_contexts[cid] ||= Set(ContextInstance).new) << ctx
                fn_multi << cid if in_loop
                spawned_callees << cid
              end
              walk_context_stmt(fn, s, var_types, ctx, false, default_ctx, fn_contexts, fn_multi, spawned_callees)
            end
          end
        end
        return
      end

      if target = expr.target
        walk_context_expr(fn, target, var_types, current_ctx, in_loop, default_ctx, fn_contexts, fn_multi, spawned_callees)
      end
      expr.args.each do |arg|
        walk_context_expr(fn, arg, var_types, current_ctx, in_loop, default_ctx, fn_contexts, fn_multi, spawned_callees)
      end
      if blk = expr.inlined_block
        block_loop = in_loop || (expr.kind == "call" && MULTI_ITER_METHODS.includes?(expr.name || ""))
        blk.each { |s| walk_context_stmt(fn, s, var_types, current_ctx, block_loop, default_ctx, fn_contexts, fn_multi, spawned_callees) }
      end
    end

    private def resolve_spawn_context(stmt : CIR::Stmt, current_ctx : ContextInstance?, default_ctx : ContextInstance) : ContextInstance
      case stmt.execution_context
      when "Isolated"
        ContextInstance.new(ExecContextKind::Isolated, stmt.context_id || "iso@#{stmt.span}")
      when "Concurrent"
        ContextInstance.new(ExecContextKind::Concurrent, stmt.context_id || "concurrent@#{stmt.span}")
      when "Parallel"
        ContextInstance.new(ExecContextKind::Parallel, stmt.context_id || "parallel")
      else
        if cur = current_ctx
          # Calling `::spawn` inside `Isolated` spawns into default_ctx.
          cur.kind == ExecContextKind::Isolated ? default_ctx : cur
        else
          default_ctx
        end
      end
    end

    private def infer_expr_spawn_context(expr : CIR::Expr, current_ctx : ContextInstance?, default_ctx : ContextInstance) : ContextInstance
      t = "#{expr.target.try(&.type_name)} #{expr.target.try(&.name)}"
      if t.includes?("Fiber::ExecutionContext::Isolated")
        ContextInstance.new(ExecContextKind::Isolated, expr.target.try(&.name) || "iso@#{expr.span}")
      elsif t.includes?("Fiber::ExecutionContext::Concurrent") || t.includes?("SingleThreaded")
        ContextInstance.new(ExecContextKind::Concurrent, expr.target.try(&.name) || "concurrent@#{expr.span}")
      elsif t.includes?("Fiber::ExecutionContext::Parallel") && !t.includes?("default")
        ContextInstance.new(ExecContextKind::Parallel, expr.target.try(&.name) || "parallel")
      else
        current_ctx && current_ctx.kind != ExecContextKind::Isolated ? current_ctx : default_ctx
      end
    end

    private def propagate_contexts(
      fn_contexts : Hash(String, Set(ContextInstance)),
      fn_multi : Set(String),
      default_ctx : ContextInstance,
      fn_callees : Hash(String, Set(String)),
    ) : Nil
      changed = true
      while changed
        changed = false
        fn_contexts.keys.each do |fn_id|
          next unless callees = fn_callees[fn_id]?
          ctxs = fn_contexts[fn_id]
          callees.each do |cid|
            dst = (fn_contexts[cid] ||= Set(ContextInstance).new)
            ctxs.each do |c|
              unless dst.includes?(c)
                dst << c
                changed = true
              end
            end
            if fn_multi.includes?(fn_id) && !fn_multi.includes?(cid)
              fn_multi << cid
              changed = true
            end
          end
        end
      end
    end

    private def close_reachable(set : Set(String), fn_callees : Hash(String, Set(String))) : Nil
      queue = set.to_a
      while fn_id = queue.pop?
        next unless direct = fn_callees[fn_id]?
        direct.each do |cid|
          unless set.includes?(cid)
            set << cid
            queue << cid
          end
        end
      end
    end

    private def collect_callees_from_stmt(fn : CIR::Function, stmt : CIR::Stmt, var_types : Hash(String, String), out_set : Set(String)) : Nil
      collect_callees_from_expr(fn, stmt.cond.not_nil!, var_types, out_set) if stmt.cond
      collect_callees_from_expr(fn, stmt.expr.not_nil!, var_types, out_set) if stmt.expr
      stmt.body.each { |s| collect_callees_from_stmt(fn, s, var_types, out_set) }
      stmt.else_body.each { |s| collect_callees_from_stmt(fn, s, var_types, out_set) }
      stmt.ensure_body.each { |s| collect_callees_from_stmt(fn, s, var_types, out_set) }
    end

    private def collect_callees_from_expr(fn : CIR::Function, expr : CIR::Expr, var_types : Hash(String, String), out_set : Set(String)) : Nil
      if expr.kind == "call" && (mname = expr.name) && mname != "spawn"
        resolve_expr_targets(fn, expr, mname, var_types).each { |f| out_set << f.id }
      end
      collect_callees_from_expr(fn, expr.target.not_nil!, var_types, out_set) if expr.target
      expr.args.each { |a| collect_callees_from_expr(fn, a, var_types, out_set) }
      if blk = expr.inlined_block
        blk.each { |s| collect_callees_from_stmt(fn, s, var_types, out_set) }
      end
    end

    private def resolve_expr_targets(fn : CIR::Function, expr : CIR::Expr, mname : String, var_types : Hash(String, String)) : Array(CIR::Function)
      res = [] of CIR::Function
      if target = expr.target
        tname = resolve_expr_type(target, var_types)
        if !tname.empty? && tname != "Unknown"
          base = EscapeAnalyzer.base_type_name(tname).sub(/\.class\z/, "")
          if list = @funcs_by_owner_and_name[{base, mname}]?
            res.concat(list)
          end
        end
        if raw = target.name
          raw_clean = raw.sub(/\.class\z/, "")
          if raw_clean == "self" && !fn.owner.empty?
            if list = @funcs_by_owner_and_name[{fn.owner, mname}]?
              res.concat(list)
            end
          elsif list = @funcs_by_owner_and_name[{raw_clean, mname}]?
            res.concat(list)
          end
        end
      else
        if !fn.owner.empty? && (list = @funcs_by_owner_and_name[{fn.owner, mname}]?)
          res.concat(list)
        end
        if list = @funcs_by_owner_and_name[{"", mname}]?
          res.concat(list)
        end
      end
      res.uniq(&.id)
    end

    private def resolve_call_string(callee : String) : Array(CIR::Function)
      if fn = @funcs_by_id[callee]?
        return [fn]
      end
      base = callee.split('@', 2).first
      if idx = base.rindex('#')
        owner = base[0...idx].sub(/\.class\z/, "")
        mname = base[(idx + 1)..]
        if list = @funcs_by_owner_and_name[{EscapeAnalyzer.base_type_name(owner), mname}]?
          return list
        end
      elsif list = @funcs_by_owner_and_name[{"", base}]?
        return list
      end
      [] of CIR::Function
    end

    private def resolve_expr_type(expr : CIR::Expr, var_types : Hash(String, String)) : String
      t = expr.type_name.strip
      return t if !t.empty? && t != "Unknown"
      if name = expr.name
        return var_types[name]? || t
      end
      t
    end

    private def lookup_field_type(owner : String, norm_ivar : String) : String?
      td = @types_by_name[owner]?
      return nil unless td
      td.fields.find { |f| EscapeAnalyzer.normalize_ivar(f.name) == norm_ivar }.try(&.type_name)
    end

    private def lookup_class_field_type(owner : String, cvar_name : String) : String?
      td = @types_by_name[owner]?
      return nil unless td
      td.class_fields.try &.find { |f| f.name == cvar_name }.try(&.type_name)
    end

    private def collect_var_types(fn : CIR::Function) : Hash(String, String)
      types = {} of String => String
      fn.params.each do |p|
        types[p.name] = p.type_name unless p.type_name.empty? || p.type_name == "Unknown"
      end
      if td = @types_by_name[fn.owner]?
        td.fields.each do |f|
          types[EscapeAnalyzer.normalize_ivar(f.name)] = f.type_name unless f.type_name.empty? || f.type_name == "Unknown"
        end
        td.class_fields.try &.each do |f|
          types[f.name] = f.type_name unless f.type_name.empty? || f.type_name == "Unknown"
        end
      end
      scan_var_types(fn.body, types)
      types
    end

    private def scan_var_types(stmts : Array(CIR::Stmt), types : Hash(String, String)) : Nil
      stmts.each do |stmt|
        if (target = stmt.target) && (expr = stmt.expr)
          if !expr.type_name.empty? && expr.type_name != "Unknown"
            types[target] ||= expr.type_name
          end
        end
        scan_expr_var_types(stmt.cond.not_nil!, types) if stmt.cond
        scan_expr_var_types(stmt.expr.not_nil!, types) if stmt.expr
        scan_var_types(stmt.body, types)
        scan_var_types(stmt.else_body, types)
        scan_var_types(stmt.ensure_body, types)
      end
    end

    private def scan_expr_var_types(expr : CIR::Expr, types : Hash(String, String)) : Nil
      scan_expr_var_types(expr.target.not_nil!, types) if expr.target
      expr.args.each { |a| scan_expr_var_types(a, types) }
      scan_var_types(expr.inlined_block.not_nil!, types) if expr.inlined_block
    end
  end
end
