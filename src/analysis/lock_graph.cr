require "../cir"
require "./escape_analyzer"

module CrystalVerifier::Analysis
  enum ScopeKind
    Self
    OtherInstance
  end

  # Node in the instance-sensitive lock-order graph.
  #
  # Distinguishes `(Self, @lock)` from `(OtherInstance(Class), @lock)` (and
  # distinct named receivers such as `queue_a` vs `queue_b`) so that AB-BA
  # deadlocks between two distinct instances of the same class are detected
  # instead of being collapsed into benign self-edges.
  record LockNode,
    scope_kind : ScopeKind,
    class_name : String,
    instance_label : String,
    lock_name : String do
    def scope_key : String
      if @scope_kind == ScopeKind::Self
        "Self(#{@class_name})"
      elsif @instance_label.empty? || @instance_label == @class_name
        "OtherInstance(#{@class_name})"
      else
        "OtherInstance(#{@class_name}[#{@instance_label}])"
      end
    end

    def to_s(io : IO) : Nil
      io << scope_key << '#' << @lock_name
    end

    # True when `self` and `other` denote the same lock field on the same class
    # but across distinct instance scopes (`Self(C)#@lock` vs `OtherInstance(C)#@lock`).
    def cross_instance_partner?(other : LockNode) : Bool
      return false if @lock_name != other.lock_name
      return false if @class_name.empty? || other.class_name.empty?
      return false if @class_name != other.class_name
      @scope_kind == ScopeKind::Self && other.scope_kind == ScopeKind::OtherInstance
    end
  end

  record LockEdge,
    from : LockNode,
    to : LockNode,
    function_id : String,
    span : CIR::Span,
    via_call : String? = nil

  record LockCycle,
    nodes : Array(LockNode),
    edges : Array(LockEdge),
    span : CIR::Span,
    is_cross_instance : Bool,
    trace : String

  # Instance-sensitive interprocedural lock-order graph analyzer.
  #
  # Builds directed edges `held_lock -> acquired_lock` over `LockNode`s and
  # emits `MT006_LOCK_ORDER_CYCLE` diagnostics with exact `file:line:column`
  # and cycle traces for both:
  # 1. Explicit cycles in the graph (including `queue_a#@lock -> queue_b#@lock -> queue_a#@lock`).
  # 2. Symmetric cross-instance paths `Self(C)#@lock ~> OtherInstance(C)#@lock`,
  #    which induce `C_A#@lock -> ... -> C_B#@lock -> ... -> C_A#@lock` when two
  #    fibers/threads invoke the path with swapped instance arguments.
  class LockGraph
    CODE_LOCK_ORDER_CYCLE = "MT006_LOCK_ORDER_CYCLE"

    getter nodes : Set(LockNode)
    getter edges : Array(LockEdge)
    getter cycles : Array(LockCycle)

    def initialize(@mod : CIR::Module)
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

      @nodes = Set(LockNode).new
      @edges = [] of LockEdge
      @edge_keys = Set(Tuple(LockNode, LockNode, String, Int32, Int32)).new
      @adjacency = {} of LockNode => Array(LockEdge)
      @cycles = [] of LockCycle
      @built = false
    end

    def self.analyze(mod : CIR::Module) : Array(CIR::Diagnostic)
      new(mod).analyze
    end

    def self.normalize_lock_name(raw : String) : String
      name = raw.strip
      name = name.sub(/\Aself\./, "")
      name.starts_with?('@') ? name : "@#{name}"
    end

    def build : LockGraph
      @nodes.clear
      @edges.clear
      @edge_keys.clear
      @adjacency.clear
      @cycles.clear

      @mod.functions.each do |fn|
        var_types = collect_fn_var_types(fn)
        held = [] of LockNode
        active_fns = Set{fn.id}
        walk_stmts(
          fn: fn,
          stmts: fn.body,
          var_types: var_types,
          held: held,
          scope_ctx: nil,
          active_fns: active_fns,
          caller_fn_id: fn.id,
        )
      end

      detect_cycles
      @built = true
      self
    end

    def analyze : Array(CIR::Diagnostic)
      build unless @built

      diagnostics = @cycles.map do |cycle|
        kind_label = cycle.is_cross_instance ? "instance-to-instance" : "lock-order"
        CIR::Diagnostic.new(
          code: CODE_LOCK_ORDER_CYCLE,
          severity: "error",
          message: "#{CODE_LOCK_ORDER_CYCLE}: #{kind_label} AB-BA deadlock cycle detected at #{cycle.span}: #{cycle.trace}",
          span: cycle.span,
        )
      end

      diagnostics.sort_by! { |d| {d.span.file, d.span.line, d.span.column, d.code, d.message} }
      diagnostics
    end

    private record ScopeContext,
      scope_kind : ScopeKind,
      class_name : String,
      instance_label : String

    private def walk_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      held : Array(LockNode),
      scope_ctx : ScopeContext?,
      active_fns : Set(String),
      caller_fn_id : String,
    ) : Nil
      stmts.each do |stmt|
        if stmt.kind == "sync"
          raw_lock = stmt.lock_name || "@lock"
          node = resolve_lock_node(fn.owner, raw_lock, var_types, scope_ctx)
          @nodes << node

          if prev = held.last?
            add_edge(prev, node, caller_fn_id, stmt.span, via_call: scope_ctx ? fn.id : nil)
          end

          held.push(node)
          walk_stmts(
            fn: fn,
            stmts: stmt.body,
            var_types: var_types,
            held: held,
            scope_ctx: scope_ctx,
            active_fns: active_fns,
            caller_fn_id: caller_fn_id,
          )
          held.pop
          next
        end

        if stmt.kind == "spawn"
          if cond = stmt.cond
            walk_expr(fn, cond, var_types, held, scope_ctx, active_fns, caller_fn_id)
          end
          empty_held = [] of LockNode
          if expr = stmt.expr
            walk_expr(fn, expr, var_types, empty_held, scope_ctx, active_fns, caller_fn_id)
          end
          walk_stmts(fn, stmt.body, var_types, empty_held, scope_ctx, active_fns, caller_fn_id)
          walk_stmts(fn, stmt.else_body, var_types, held, scope_ctx, active_fns, caller_fn_id)
          walk_stmts(fn, stmt.ensure_body, var_types, held, scope_ctx, active_fns, caller_fn_id)
          next
        end

        if cond = stmt.cond
          walk_expr(fn, cond, var_types, held, scope_ctx, active_fns, caller_fn_id)
        end
        if expr = stmt.expr
          walk_expr(fn, expr, var_types, held, scope_ctx, active_fns, caller_fn_id)
        end
        walk_stmts(fn, stmt.body, var_types, held, scope_ctx, active_fns, caller_fn_id)
        walk_stmts(fn, stmt.else_body, var_types, held, scope_ctx, active_fns, caller_fn_id)
        walk_stmts(fn, stmt.ensure_body, var_types, held, scope_ctx, active_fns, caller_fn_id)
      end
    end

    private def walk_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      held : Array(LockNode),
      scope_ctx : ScopeContext?,
      active_fns : Set(String),
      caller_fn_id : String,
    ) : Nil
      is_spawn_call = expr.kind == "call" && (
        expr.name == "spawn" ||
        (expr.name == "new" && (
          (expr.target.try(&.type_name) || "").includes?("Fiber::ExecutionContext::Isolated") ||
          (expr.target.try(&.name) || "").includes?("Fiber::ExecutionContext::Isolated")
        ))
      )
      if is_spawn_call
        if target = expr.target
          walk_expr(fn, target, var_types, held, scope_ctx, active_fns, caller_fn_id)
        end
        empty_held = [] of LockNode
        expr.args.each do |arg|
          walk_expr(fn, arg, var_types, empty_held, scope_ctx, active_fns, caller_fn_id)
        end
        if block = expr.inlined_block
          walk_stmts(fn, block, var_types, empty_held, scope_ctx, active_fns, caller_fn_id)
        end
        return
      end

      if expr.kind == "call" && !held.empty?
        follow_call(fn, expr, var_types, held, scope_ctx, active_fns, caller_fn_id)
      end

      if target = expr.target
        walk_expr(fn, target, var_types, held, scope_ctx, active_fns, caller_fn_id)
      end
      expr.args.each do |arg|
        walk_expr(fn, arg, var_types, held, scope_ctx, active_fns, caller_fn_id)
      end
      if block = expr.inlined_block
        walk_stmts(fn, block, var_types, held, scope_ctx, active_fns, caller_fn_id)
      end
    end

    private def follow_call(
      caller_fn : CIR::Function,
      expr : CIR::Expr,
      caller_var_types : Hash(String, String),
      held : Array(LockNode),
      scope_ctx : ScopeContext?,
      active_fns : Set(String),
      caller_fn_id : String,
    ) : Nil
      method_name = expr.name
      return unless method_name && !method_name.empty?

      callees = resolve_callees(caller_fn, expr, method_name, caller_var_types)
      return if callees.empty?

      recv_label, recv_is_self = extract_receiver_info(expr.target)

      callees.each do |callee_fn|
        next if active_fns.includes?(callee_fn.id)

        next_ctx = compute_callee_scope(
          caller_fn: caller_fn,
          callee_fn: callee_fn,
          current_ctx: scope_ctx,
          recv_label: recv_label,
          recv_is_self: recv_is_self,
        )

        active_fns << callee_fn.id
        callee_var_types = collect_fn_var_types(callee_fn)
        walk_stmts(
          fn: callee_fn,
          stmts: callee_fn.body,
          var_types: callee_var_types,
          held: held,
          scope_ctx: next_ctx,
          active_fns: active_fns,
          caller_fn_id: caller_fn_id,
        )
        active_fns.delete(callee_fn.id)
      end
    end

    private def compute_callee_scope(
      caller_fn : CIR::Function,
      callee_fn : CIR::Function,
      current_ctx : ScopeContext?,
      recv_label : String,
      recv_is_self : Bool,
    ) : ScopeContext?
      if recv_is_self && callee_fn.owner == caller_fn.owner
        # Same instance receiver stays in the caller's current scope context.
        return current_ctx
      end

      if !recv_is_self && !recv_label.empty?
        # Explicitly called on another receiver (e.g. `other`, `@dead_letter`, `queue_b`).
        return ScopeContext.new(
          scope_kind: ScopeKind::OtherInstance,
          class_name: callee_fn.owner,
          instance_label: recv_label,
        )
      end

      # Unqualified call targeting a different owner class.
      if callee_fn.owner != caller_fn.owner
        return ScopeContext.new(
          scope_kind: ScopeKind::OtherInstance,
          class_name: callee_fn.owner,
          instance_label: callee_fn.owner,
        )
      end

      current_ctx
    end

    private def resolve_lock_node(
      owner : String,
      raw_lock : String,
      var_types : Hash(String, String),
      scope_ctx : ScopeContext?,
    ) : LockNode
      trimmed = raw_lock.strip
      if dot_idx = trimmed.rindex('.')
        recv = trimmed[0...dot_idx].strip
        lock_part = trimmed[(dot_idx + 1)..].strip
        norm_lock = LockGraph.normalize_lock_name(lock_part)

        if recv == "self"
          if ctx = scope_ctx
            return LockNode.new(ctx.scope_kind, ctx.class_name, ctx.instance_label, norm_lock)
          end
          return LockNode.new(ScopeKind::Self, owner, owner, norm_lock)
        end

        recv_class = resolve_receiver_class(recv, owner, var_types)
        return LockNode.new(ScopeKind::OtherInstance, recv_class, recv, norm_lock)
      end

      norm_lock = LockGraph.normalize_lock_name(trimmed)
      if ctx = scope_ctx
        return LockNode.new(ctx.scope_kind, ctx.class_name, ctx.instance_label, norm_lock)
      end
      LockNode.new(ScopeKind::Self, owner, owner, norm_lock)
    end

    private def resolve_receiver_class(
      recv : String,
      owner : String,
      var_types : Hash(String, String),
    ) : String
      if t = var_types[recv]?
        return EscapeAnalyzer.base_type_name(t) if !t.empty? && t != "Unknown"
      end
      if @types_by_name.has_key?(recv)
        return recv
      end
      if recv.starts_with?('@')
        if td = @types_by_name[owner]?
          norm = EscapeAnalyzer.normalize_ivar(recv)
          if field = td.fields.find { |f| EscapeAnalyzer.normalize_ivar(f.name) == norm }
            return EscapeAnalyzer.base_type_name(field.type_name) if !field.type_name.empty? && field.type_name != "Unknown"
          end
        end
      end
      ""
    end

    private def extract_receiver_info(target : CIR::Expr?) : Tuple(String, Bool)
      return {"", true} unless target
      name = target.name || ""
      if name == "self"
        return {"self", true}
      end
      label = name.empty? ? EscapeAnalyzer.base_type_name(target.type_name) : name
      {label, false}
    end

    private def resolve_callees(
      caller_fn : CIR::Function,
      expr : CIR::Expr,
      method_name : String,
      var_types : Hash(String, String),
    ) : Array(CIR::Function)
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
        full_id = "#{base_type}##{method_name}"
        if fn = @funcs_by_id[full_id]?
          return [fn]
        end
        if list = @funcs_by_base_id[full_id]?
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

    private def add_edge(
      from : LockNode,
      to : LockNode,
      function_id : String,
      span : CIR::Span,
      via_call : String? = nil,
    ) : Nil
      # Record nodes even for same-instance self-edges, but do NOT treat
      # `Self(C)#@lock -> Self(C)#@lock` as a lock-order conflict edge.
      return if from == to

      key = {from, to, span.file, span.line, span.column}
      return if @edge_keys.includes?(key)
      @edge_keys << key

      edge = LockEdge.new(
        from: from,
        to: to,
        function_id: function_id,
        span: span,
        via_call: via_call,
      )
      @edges << edge
      (@adjacency[from] ||= [] of LockEdge) << edge
    end

    private def detect_cycles : Nil
      seen_traces = Set(String).new

      # 1. Explicit directed cycles of length >= 2 (e.g. A -> B -> A, queue_a -> queue_b -> queue_a)
      sorted_nodes = @nodes.to_a.sort_by(&.to_s)
      sorted_nodes.each do |start|
        find_explicit_cycles_from(start, [start], [] of LockEdge, Set{start}, seen_traces)
      end

      # 2. Symmetric cross-instance paths `Self(C)#@lock ~> OtherInstance(C)#@lock`
      #    (e.g. `Queue_A#@msg_store_lock -> Queue_B#@msg_store_lock` or
      #    `Queue_A#@msg_store_lock -> DeadLetterer#@lock -> Queue_B#@msg_store_lock`).
      sorted_nodes.each do |start|
        next unless start.scope_kind == ScopeKind::Self
        find_cross_instance_cycles_from(start, [start], [] of LockEdge, Set{start}, seen_traces)
      end
    end

    private def find_explicit_cycles_from(
      start : LockNode,
      path_nodes : Array(LockNode),
      path_edges : Array(LockEdge),
      on_path : Set(LockNode),
      seen_traces : Set(String),
    ) : Nil
      current = path_nodes.last
      out_edges = @adjacency[current]?
      return unless out_edges

      out_edges.each do |edge|
        nxt = edge.to
        if nxt == start && path_edges.size >= 1
          cycle_nodes = path_nodes + [start]
          cycle_edges = path_edges + [edge]
          canonical = canonical_cycle_key(path_nodes)
          next if seen_traces.includes?(canonical)
          seen_traces << canonical

          is_cross = path_nodes.any? { |a| path_nodes.any? { |b| a != b && a.lock_name == b.lock_name && !a.class_name.empty? && a.class_name == b.class_name } }
          trace = cycle_nodes.map(&.to_s).join(" -> ")
          @cycles << LockCycle.new(
            nodes: cycle_nodes,
            edges: cycle_edges,
            span: edge.span,
            is_cross_instance: is_cross,
            trace: trace,
          )
        elsif !on_path.includes?(nxt) && path_nodes.size < 16
          on_path << nxt
          path_nodes << nxt
          path_edges << edge
          find_explicit_cycles_from(start, path_nodes, path_edges, on_path, seen_traces)
          path_edges.pop
          path_nodes.pop
          on_path.delete(nxt)
        end
      end
    end

    private def find_cross_instance_cycles_from(
      start : LockNode,
      path_nodes : Array(LockNode),
      path_edges : Array(LockEdge),
      on_path : Set(LockNode),
      seen_traces : Set(String),
    ) : Nil
      current = path_nodes.last
      out_edges = @adjacency[current]?
      return unless out_edges

      out_edges.each do |edge|
        nxt = edge.to
        next if on_path.includes?(nxt)

        if start.cross_instance_partner?(nxt)
          cycle_nodes = path_nodes + [nxt, start]
          cycle_edges = path_edges + [edge]
          canonical = "XINST:" + cycle_nodes.map(&.to_s).join("->")
          next if seen_traces.includes?(canonical)
          seen_traces << canonical

          display_nodes = format_cross_instance_trace(path_nodes, nxt)
          trace = display_nodes.join(" -> ")
          @cycles << LockCycle.new(
            nodes: cycle_nodes,
            edges: cycle_edges,
            span: edge.span,
            is_cross_instance: true,
            trace: trace,
          )
        elsif path_nodes.size < 16
          on_path << nxt
          path_nodes << nxt
          path_edges << edge
          find_cross_instance_cycles_from(start, path_nodes, path_edges, on_path, seen_traces)
          path_edges.pop
          path_nodes.pop
          on_path.delete(nxt)
        end
      end
    end

    private def format_cross_instance_trace(path_nodes : Array(LockNode), target : LockNode) : Array(String)
      start = path_nodes.first
      labels = [] of String
      labels << "#{start.class_name}_A##{start.lock_name}"
      path_nodes[1..].each do |node|
        labels << node.to_s
      end
      labels << "#{target.class_name}_B##{target.lock_name}"
      labels << "#{start.class_name}_A##{start.lock_name}"
      labels
    end

    private def canonical_cycle_key(nodes : Array(LockNode)) : String
      strs = nodes.map(&.to_s)
      return "" if strs.empty?
      min_idx = 0
      strs.each_with_index do |s, i|
        min_idx = i if s < strs[min_idx]
      end
      rotated = strs[min_idx..] + strs[0...min_idx]
      rotated.join("->")
    end

    private def collect_fn_var_types(fn : CIR::Function) : Hash(String, String)
      types = {} of String => String
      fn.params.each do |p|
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
        if cond = stmt.cond
          scan_expr_var_types(cond, types)
        end
        if expr = stmt.expr
          scan_expr_var_types(expr, types)
        end
        scan_var_types(stmt.body, types)
        scan_var_types(stmt.else_body, types)
        scan_var_types(stmt.ensure_body, types)
      end
    end

    private def scan_expr_var_types(expr : CIR::Expr, types : Hash(String, String)) : Nil
      if target = expr.target
        scan_expr_var_types(target, types)
      end
      expr.args.each do |arg|
        scan_expr_var_types(arg, types)
      end
      if block = expr.inlined_block
        scan_var_types(block, types)
      end
    end
  end
end
