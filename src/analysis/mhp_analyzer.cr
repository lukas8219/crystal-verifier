require "../cir"
require "./escape_analyzer"

module CrystalVerifier::Analysis
  record FiberContext, id : String, multi_instance : Bool

  # Combined per-spawn May-Happen-in-Parallel (MHP) and allocation-site
  # local escape analyzer for Crystal -Dpreview_mt auditing.
  class MhpAnalyzer
    PURE_READ_METHODS = Set{
      "[]?", "[]", "each", "size", "empty?", "has_key?", "includes?",
      "keys", "values", "fetch", "first", "first?", "last", "last?",
    }

    class Result
      getter fiber_local_allocs : Hash(String, Set(String))
      getter fn_fibers : Hash(String, Set(FiberContext))
      getter ivar_may_race : Hash(String, Bool)

      def initialize(
        @fiber_local_allocs = {} of String => Set(String),
        @fn_fibers = {} of String => Set(FiberContext),
        @ivar_may_race = {} of String => Bool,
      )
      end

      def local_alloc_fiber_local?(fn_id : String, var_name : String) : Bool
        @fiber_local_allocs[fn_id]?.try(&.includes?(var_name)) || false
      end

      def may_race_ivar?(owner : String, ivar_name : String) : Bool
        key = EscapeAnalyzer.ivar_key(owner, ivar_name)
        value = @ivar_may_race[key]?
        value.nil? ? true : value
      end
    end

    private record IvarAccess,
      owner : String,
      ivar : String,
      fn_id : String,
      spawn_id : String?,
      is_write : Bool

    private class LocalEscapeState
      property candidates : Set(String)
      property disqualified : Set(String)
      property escaped : Set(String)
      property parent : Hash(String, String)

      def initialize
        @candidates = Set(String).new
        @disqualified = Set(String).new
        @escaped = Set(String).new
        @parent = {} of String => String
      end

      def find(name : String) : String
        root = name
        while (p = @parent[root]?) && p != root
          root = p
        end
        cur = name
        while (p = @parent[cur]?) && p != root
          @parent[cur] = root
          cur = p
        end
        root
      end

      def union(a : String, b : String) : Nil
        ra = find(a)
        rb = find(b)
        return if ra == rb
        @parent[rb] = ra
      end
    end

    def initialize(
      @mod : CIR::Module,
      @escape : EscapeResult,
      @shared_roots : Set(String) = Set(String).new,
    )
      @types_by_name = {} of String => CIR::TypeDef
      @funcs_by_id = {} of String => CIR::Function
      @funcs_by_base_id = {} of String => Array(CIR::Function)
      @funcs_by_owner = {} of String => Array(CIR::Function)
      @types_with_init = Set(String).new

      @mod.types.each do |td|
        @types_by_name[td.name] = td
      end

      @mod.functions.each do |fn|
        @funcs_by_id[fn.id] = fn
        base_id = fn.id.split('@', 2).first
        (@funcs_by_base_id[base_id] ||= [] of CIR::Function) << fn
        (@funcs_by_owner[fn.owner] ||= [] of CIR::Function) << fn
        if fn.name == "initialize" && !fn.owner.empty?
          @types_with_init << fn.owner
          @types_with_init << EscapeAnalyzer.base_type_name(fn.owner)
        end
      end

      @seen_spawn_ids = Set(String).new
      @fiber_multi = {} of String => Bool
      @fn_fiber_ids = {} of String => Set(String)
      @spawn_owner_fn = {} of String => String
      @spawn_parent_fiber = {} of String => String?
      @outside_spawn_callees = {} of String => Set(String)
      @spawn_called_in_fn = {} of String => Set(String)
      @ivar_accesses = [] of IvarAccess
      @escaped_ivars = Set(String).new
    end

    def analyze : Result
      result = Result.new

      analyze_local_allocs(result)
      collect_mhp_facts
      propagate_fibers
      materialize_fn_fibers(result)
      compute_ivar_may_race(result)

      result
    end

    # =========================================================================
    # 1. Allocation-Site Local Escape Analysis
    # =========================================================================

    private def analyze_local_allocs(result : Result) : Nil
      @mod.functions.each do |fn|
        state = LocalEscapeState.new
        scan_alloc_stmts(fn, fn.body, state, in_spawn: false, spawn_locals: Set(String).new)

        unless returns_nothing?(fn.return_type)
          if last = fn.body.last?
            escape_tail_stmt(last, fn.return_type, state)
          end
        end

        escaped_roots = Set(String).new
        state.escaped.each { |v| escaped_roots << state.find(v) }

        fiber_locals = Set(String).new
        state.candidates.each do |v|
          next if state.disqualified.includes?(v)
          next if escaped_roots.includes?(state.find(v))
          fiber_locals << v
        end

        result.fiber_local_allocs[fn.id] = fiber_locals unless fiber_locals.empty?
      end
    end

    private def scan_alloc_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      state : LocalEscapeState,
      in_spawn : Bool,
      spawn_locals : Set(String),
    ) : Nil
      stmts.each do |stmt|
        case stmt.kind
        when "spawn"
          if expr = stmt.expr
            if spawn_call_expr?(expr)
              if target = expr.target
                scan_alloc_expr(fn, target, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
              end
              expr.args.each { |arg| escape_vars_in_expr(arg, state) }
              if block = expr.inlined_block
                scan_alloc_stmts(fn, block, state, in_spawn: true, spawn_locals: Set(String).new)
              end
            else
              escape_vars_in_expr(expr, state)
            end
          end
          scan_alloc_stmts(fn, stmt.body, state, in_spawn: true, spawn_locals: Set(String).new)
          next
        when "channel_send"
          if expr = stmt.expr
            escape_vars_in_expr(expr, state)
          end
          scan_alloc_stmts(fn, stmt.body, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
          next
        when "return"
          if expr = stmt.expr
            escape_vars_in_expr(expr, state)
          end
          next
        when "assign"
          target = stmt.target
          expr = stmt.expr
          if target && expr
            if target.starts_with?('@') || target.starts_with?('$')
              escape_vars_in_expr(expr, state)
            else
              scan_alloc_expr(fn, expr, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
              handle_local_assignment(target, expr, state)
              spawn_locals << target if in_spawn
            end
            next
          end
        when "ivar_assign"
          if expr = stmt.expr
            escape_vars_in_expr(expr, state)
          end
          next
        end

        if cond = stmt.cond
          scan_alloc_expr(fn, cond, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        if expr = stmt.expr
          scan_alloc_expr(fn, expr, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        scan_alloc_stmts(fn, stmt.body, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
        scan_alloc_stmts(fn, stmt.else_body, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
        scan_alloc_stmts(fn, stmt.ensure_body, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
      end
    end

    private def handle_local_assignment(
      target : String,
      expr : CIR::Expr,
      state : LocalEscapeState,
    ) : Nil
      if expr.kind == "call" && expr.name == "new"
        state.candidates << target
        state.parent[target] ||= target
      elsif expr.kind == "var" && (src = expr.name)
        return if src == target
        if state.candidates.includes?(src) && !state.disqualified.includes?(src)
          state.candidates << target unless state.disqualified.includes?(target)
          state.parent[src] ||= src
          state.parent[target] ||= target
          state.union(src, target)
        else
          state.disqualified << target
        end
      else
        state.disqualified << target
      end
    end

    private def scan_alloc_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      state : LocalEscapeState,
      in_spawn : Bool,
      spawn_locals : Set(String),
    ) : Nil
      if spawn_call_expr?(expr)
        if target = expr.target
          scan_alloc_expr(fn, target, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        expr.args.each { |arg| escape_vars_in_expr(arg, state) }
        if block = expr.inlined_block
          scan_alloc_stmts(fn, block, state, in_spawn: true, spawn_locals: Set(String).new)
        end
        return
      end

      if channel_send_expr?(expr)
        if target = expr.target
          scan_alloc_expr(fn, target, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        expr.args.each { |arg| escape_vars_in_expr(arg, state) }
        return
      end

      if expr.kind == "var" && in_spawn
        if name = expr.name
          state.escaped << name unless spawn_locals.includes?(name)
        end
        return
      end

      if expr.kind == "call"
        # Calling methods *on* a fresh local does not escape the receiver.
        if target = expr.target
          scan_alloc_expr(fn, target, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        # Passing a local as an argument to any call conservatively escapes it.
        expr.args.each do |arg|
          escape_vars_in_expr(arg, state)
        end
        if block = expr.inlined_block
          scan_alloc_stmts(fn, block, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        return
      end

      if expr.kind == "prim" && expr.op == CIR::PrimOp::CrystalShl
        if recv = expr.target || expr.args.first?
          scan_alloc_expr(fn, recv, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        start_idx = expr.target.nil? ? 1 : 0
        expr.args[start_idx..]?.try &.each do |arg|
          escape_vars_in_expr(arg, state)
        end
        if block = expr.inlined_block
          scan_alloc_stmts(fn, block, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        return
      end

      if target = expr.target
        scan_alloc_expr(fn, target, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
      end
      expr.args.each do |arg|
        scan_alloc_expr(fn, arg, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
      end
      if block = expr.inlined_block
        scan_alloc_stmts(fn, block, state, in_spawn: in_spawn, spawn_locals: spawn_locals)
      end
    end

    private def escape_vars_in_expr(expr : CIR::Expr, state : LocalEscapeState) : Nil
      if expr.kind == "var"
        if name = expr.name
          state.escaped << name
        end
        return
      end

      if target = expr.target
        escape_vars_in_expr(target, state)
      end
      expr.args.each do |arg|
        escape_vars_in_expr(arg, state)
      end
      if block = expr.inlined_block
        escape_vars_in_stmts(block, state)
      end
    end

    private def escape_vars_in_stmts(stmts : Array(CIR::Stmt), state : LocalEscapeState) : Nil
      stmts.each do |stmt|
        if cond = stmt.cond
          escape_vars_in_expr(cond, state)
        end
        if expr = stmt.expr
          escape_vars_in_expr(expr, state)
        end
        escape_vars_in_stmts(stmt.body, state)
        escape_vars_in_stmts(stmt.else_body, state)
        escape_vars_in_stmts(stmt.ensure_body, state)
      end
    end

    private def escape_tail_stmt(stmt : CIR::Stmt, return_type : String, state : LocalEscapeState) : Nil
      case stmt.kind
      when "if"
        if last = stmt.body.last?
          escape_tail_stmt(last, return_type, state)
        end
        if last = stmt.else_body.last?
          escape_tail_stmt(last, return_type, state)
        end
      when "try_ensure"
        if last = stmt.body.last?
          escape_tail_stmt(last, return_type, state)
        end
        if last = stmt.else_body.last?
          escape_tail_stmt(last, return_type, state)
        end
      when "sync"
        if last = stmt.body.last?
          escape_tail_stmt(last, return_type, state)
        end
      when "assign"
        if target = stmt.target
          if !target.starts_with?('@') && !target.starts_with?('$')
            state.escaped << target
          end
        end
        if expr = stmt.expr
          escape_vars_in_expr(expr, state) unless primitive_return_type?(return_type)
        end
      when "return"
        if expr = stmt.expr
          escape_vars_in_expr(expr, state)
        end
      when "expr"
        if expr = stmt.expr
          if expr.kind == "var"
            if name = expr.name
              state.escaped << name
            end
          elsif !primitive_return_type?(return_type)
            escape_vars_in_expr(expr, state)
          end
        end
      end
    end

    private def returns_nothing?(return_type : String) : Bool
      t = return_type.strip
      t == "Nil" || t == "Void"
    end

    private def primitive_return_type?(return_type : String) : Bool
      t = return_type.strip
      return false if t.empty? || t == "Unknown"
      base = EscapeAnalyzer.base_type_name(t)
      EscapeAnalyzer::PRIMITIVE_VALUE_TYPES.includes?(t) || EscapeAnalyzer::PRIMITIVE_VALUE_TYPES.includes?(base)
    end

    # =========================================================================
    # 2. Per-spawn MHP Analysis
    # =========================================================================

    private def collect_mhp_facts : Nil
      @mod.functions.each do |fn|
        @fn_fiber_ids[fn.id] ||= Set(String).new
        @outside_spawn_callees[fn.id] ||= Set(String).new
        @spawn_called_in_fn[fn.id] ||= Set(String).new

        if fn.id == "<main>" || fn.is_main == true
          seed_fiber_for_fn(fn.id, "main", multi_instance: false)
        elsif fn.name == "initialize" && !fn.owner.empty?
          seed_fiber_for_fn(fn.id, "init:#{fn.owner}", multi_instance: false)
        elsif shared_root_owner?(fn.owner)
          seed_fiber_for_fn(fn.id, "root:#{fn.owner}", multi_instance: true)
        end

        ivar_aliases = {} of String => String
        walk_mhp_stmts(
          fn: fn,
          stmts: fn.body,
          in_loop: false,
          current_spawn_id: nil,
          ivar_aliases: ivar_aliases,
        )

        if fn.name != "initialize" && !fn.owner.empty? && !returns_nothing?(fn.return_type) && !primitive_return_type?(fn.return_type)
          if last = fn.body.last?
            escape_tail_ivars(fn, last, ivar_aliases)
          end
        end
      end
    end

    private def walk_mhp_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      in_loop : Bool,
      current_spawn_id : String?,
      ivar_aliases : Hash(String, String),
    ) : Nil
      stmts.each do |stmt|
        case stmt.kind
        when "spawn"
          spawn_id = register_spawn(fn, stmt.span, in_loop, current_spawn_id)
          if expr = stmt.expr
            if spawn_call_expr?(expr)
              if target = expr.target
                walk_mhp_expr(fn, target, in_loop, current_spawn_id, ivar_aliases)
              end
              expr.args.each do |arg|
                walk_mhp_expr(fn, arg, in_loop: false, current_spawn_id: spawn_id, ivar_aliases: ivar_aliases.dup)
              end
              if block = expr.inlined_block
                walk_mhp_stmts(fn, block, in_loop: false, current_spawn_id: spawn_id, ivar_aliases: ivar_aliases.dup)
              end
            else
              walk_mhp_expr(fn, expr, in_loop: false, current_spawn_id: spawn_id, ivar_aliases: ivar_aliases.dup)
            end
          end
          walk_mhp_stmts(fn, stmt.body, in_loop: false, current_spawn_id: spawn_id, ivar_aliases: ivar_aliases.dup)
          next
        when "channel_send"
          if expr = stmt.expr
            escape_ivar_if_ref(fn, expr, ivar_aliases)
            walk_mhp_expr(fn, expr, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
          end
          scan_stmts_body = stmt.body
          walk_mhp_stmts(fn, scan_stmts_body, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
          next
        when "return"
          if expr = stmt.expr
            escape_ivar_if_ref(fn, expr, ivar_aliases) if fn.name != "initialize"
            walk_mhp_expr(fn, expr, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
          end
          next
        when "while"
          if cond = stmt.cond
            walk_mhp_expr(fn, cond, in_loop: true, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
          end
          walk_mhp_stmts(fn, stmt.body, in_loop: true, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases.dup)
          next
        when "if"
          if cond = stmt.cond
            walk_mhp_expr(fn, cond, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
          end
          walk_mhp_stmts(fn, stmt.body, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases.dup)
          walk_mhp_stmts(fn, stmt.else_body, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases.dup)
          next
        when "ivar_assign"
          if target = stmt.target
            record_ivar_access(fn, target, current_spawn_id, is_write: true) if single_ivar?(target)
          end
          if expr = stmt.expr
            escape_ivar_if_ref(fn, expr, ivar_aliases)
            walk_mhp_expr(fn, expr, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
          end
          next
        when "assign"
          if target = stmt.target
            if target.starts_with?('@') || target.starts_with?('$')
              record_ivar_access(fn, target, current_spawn_id, is_write: true) if single_ivar?(target)
              if expr = stmt.expr
                escape_ivar_if_ref(fn, expr, ivar_aliases)
                walk_mhp_expr(fn, expr, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
              end
              next
            else
              if expr = stmt.expr
                walk_mhp_expr(fn, expr, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
                update_ivar_alias(target, expr, ivar_aliases)
              else
                ivar_aliases.delete(target)
              end
              next
            end
          end
        end

        if cond = stmt.cond
          walk_mhp_expr(fn, cond, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
        end
        if expr = stmt.expr
          walk_mhp_expr(fn, expr, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
        end
        loop_for_body = in_loop || (stmt.expr.try { |e| loop_call_expr?(e) } || false)
        walk_mhp_stmts(fn, stmt.body, in_loop: loop_for_body, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
        walk_mhp_stmts(fn, stmt.else_body, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases.dup)
        walk_mhp_stmts(fn, stmt.ensure_body, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases.dup)
      end
    end

    private def walk_mhp_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      in_loop : Bool,
      current_spawn_id : String?,
      ivar_aliases : Hash(String, String),
    ) : Nil
      if spawn_call_expr?(expr)
        if target = expr.target
          walk_mhp_expr(fn, target, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
        end
        spawn_id = register_spawn(fn, expr.span, in_loop, current_spawn_id)
        expr.args.each do |arg|
          escape_ivar_if_ref(fn, arg, ivar_aliases)
          walk_mhp_expr(fn, arg, in_loop: false, current_spawn_id: spawn_id, ivar_aliases: ivar_aliases.dup)
        end
        if block = expr.inlined_block
          walk_mhp_stmts(fn, block, in_loop: false, current_spawn_id: spawn_id, ivar_aliases: ivar_aliases.dup)
        end
        return
      end

      if expr.kind == "ivar"
        if name = expr.name
          record_ivar_access(fn, name, current_spawn_id, is_write: false) if single_ivar?(name)
        end
        return
      end

      if expr.kind == "call"
        if call_name = expr.name
          record_call_site(fn, expr, call_name, current_spawn_id)

          if target = expr.target
            if target_ivar = resolve_ivar_target(target, ivar_aliases)
              is_write = !PURE_READ_METHODS.includes?(call_name)
              record_ivar_access(fn, target_ivar, current_spawn_id, is_write: is_write)
            else
              walk_mhp_expr(fn, target, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
            end
          end
        elsif target = expr.target
          walk_mhp_expr(fn, target, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
        end

        block_in_loop = in_loop || loop_call_expr?(expr) || !single_shot_block_call?(expr)
        expr.args.each do |arg|
          escape_ivar_if_ref(fn, arg, ivar_aliases)
          walk_mhp_expr(fn, arg, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
        end
        if block = expr.inlined_block
          walk_mhp_stmts(fn, block, in_loop: block_in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases.dup)
        end
        return
      end

      if expr.kind == "prim" && expr.op == CIR::PrimOp::CrystalShl
        if recv = expr.target || expr.args.first?
          if target_ivar = resolve_ivar_target(recv, ivar_aliases)
            record_ivar_access(fn, target_ivar, current_spawn_id, is_write: true)
          else
            walk_mhp_expr(fn, recv, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
          end
        end
        start_idx = expr.target.nil? ? 1 : 0
        expr.args[start_idx..]?.try &.each do |arg|
          escape_ivar_if_ref(fn, arg, ivar_aliases)
          walk_mhp_expr(fn, arg, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
        end
        if block = expr.inlined_block
          walk_mhp_stmts(fn, block, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases.dup)
        end
        return
      end

      if target = expr.target
        walk_mhp_expr(fn, target, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
      end
      expr.args.each do |arg|
        walk_mhp_expr(fn, arg, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases)
      end
      if block = expr.inlined_block
        walk_mhp_stmts(fn, block, in_loop: in_loop, current_spawn_id: current_spawn_id, ivar_aliases: ivar_aliases.dup)
      end
    end

    private def escape_ivar_if_ref(fn : CIR::Function, expr : CIR::Expr, ivar_aliases : Hash(String, String)) : Nil
      return if fn.owner.empty?
      case expr.kind
      when "if"
        expr.args.each { |branch| escape_ivar_if_ref(fn, branch, ivar_aliases) }
      when "block"
        if last = expr.inlined_block.try(&.last?)
          escape_tail_ivars(fn, last, ivar_aliases)
        end
      when "prim"
        case expr.op
        when CIR::PrimOp::NotNilChecked,
             CIR::PrimOp::UnionDowncastChecked,
             CIR::PrimOp::UnionDowncastNilable
          if inner = expr.target || expr.args.first?
            escape_ivar_if_ref(fn, inner, ivar_aliases)
          end
        else
          if name = resolve_ivar_target(expr, ivar_aliases)
            @escaped_ivars << EscapeAnalyzer.ivar_key(fn.owner, name)
          end
        end
      else
        if name = resolve_ivar_target(expr, ivar_aliases)
          @escaped_ivars << EscapeAnalyzer.ivar_key(fn.owner, name)
        end
      end
    end

    private def escape_tail_ivars(fn : CIR::Function, stmt : CIR::Stmt, ivar_aliases : Hash(String, String)) : Nil
      case stmt.kind
      when "if"
        if last = stmt.body.last?
          escape_tail_ivars(fn, last, ivar_aliases)
        end
        if last = stmt.else_body.last?
          escape_tail_ivars(fn, last, ivar_aliases)
        end
      when "try_ensure"
        if last = stmt.body.last?
          escape_tail_ivars(fn, last, ivar_aliases)
        end
        if last = stmt.else_body.last?
          escape_tail_ivars(fn, last, ivar_aliases)
        end
      when "sync"
        if last = stmt.body.last?
          escape_tail_ivars(fn, last, ivar_aliases)
        end
      when "expr", "return", "assign"
        if expr = stmt.expr
          escape_ivar_if_ref(fn, expr, ivar_aliases)
        end
      end
    end

    private def register_spawn(
      fn : CIR::Function,
      span : CIR::Span,
      in_loop : Bool,
      parent_spawn_id : String?,
    ) : String
      spawn_id = alloc_spawn_id(fn, span)
      @fiber_multi[spawn_id] = in_loop
      @spawn_owner_fn[spawn_id] = fn.id
      @spawn_parent_fiber[spawn_id] = parent_spawn_id
      spawn_id
    end

    private def alloc_spawn_id(fn : CIR::Function, span : CIR::Span) : String
      base = "spawn:#{fn.id}@#{span.file}:#{span.line}:#{span.column}"
      id = base
      suffix = 1
      while @seen_spawn_ids.includes?(id)
        suffix += 1
        id = "#{base}##{suffix}"
      end
      @seen_spawn_ids << id
      id
    end

    private def record_call_site(
      fn : CIR::Function,
      expr : CIR::Expr,
      call_name : String,
      current_spawn_id : String?,
    ) : Nil
      targets = resolve_call_expr_targets(fn, expr, call_name)
      targets.each do |target_fn|
        if sid = current_spawn_id
          @spawn_called_in_fn[fn.id] << target_fn.id
          (@fn_fiber_ids[target_fn.id] ||= Set(String).new) << sid
        else
          @outside_spawn_callees[fn.id] << target_fn.id
        end
      end
    end

    private def resolve_call_expr_targets(
      fn : CIR::Function,
      expr : CIR::Expr,
      call_name : String,
    ) : Array(CIR::Function)
      results = [] of CIR::Function
      seen = Set(String).new

      add_all = ->(list : Array(CIR::Function)) do
        list.each do |f|
          unless seen.includes?(f.id)
            seen << f.id
            results << f
          end
        end
      end

      if target = expr.target
        if !target.type_name.empty? && target.type_name != "Unknown"
          base = EscapeAnalyzer.base_type_name(target.type_name)
          add_all.call(resolve_callees("#{target.type_name}##{call_name}"))
          add_all.call(resolve_callees("#{base}##{call_name}")) if base != target.type_name
          add_all.call(resolve_callees("#{target.type_name}.#{call_name}"))
          add_all.call(resolve_callees("#{base}.#{call_name}")) if base != target.type_name
        end
        if tname = target.name
          if tname == "self" && !fn.owner.empty?
            add_all.call(resolve_callees("#{fn.owner}##{call_name}"))
          else
            add_all.call(resolve_callees("#{tname}.#{call_name}"))
            add_all.call(resolve_callees("#{tname}##{call_name}"))
          end
        end
      else
        add_all.call(resolve_callees("#{fn.owner}##{call_name}")) unless fn.owner.empty?
        add_all.call(resolve_callees(call_name))
      end

      if results.empty?
        fn.calls.each do |callee|
          base = callee.split('@', 2).first
          if base == call_name || base.ends_with?("##{call_name}") || base.ends_with?(".#{call_name}")
            add_all.call(resolve_callees(callee))
          end
        end
      end

      results
    end

    private def record_ivar_access(
      fn : CIR::Function,
      ivar_name : String,
      current_spawn_id : String?,
      is_write : Bool,
    ) : Nil
      return if fn.owner.empty?
      return if fn.name == "initialize" && current_spawn_id.nil?

      @ivar_accesses << IvarAccess.new(
        owner: fn.owner,
        ivar: EscapeAnalyzer.normalize_ivar(ivar_name),
        fn_id: fn.id,
        spawn_id: current_spawn_id,
        is_write: is_write,
      )
    end

    private def resolve_ivar_target(target : CIR::Expr, ivar_aliases : Hash(String, String)) : String?
      if target.kind == "ivar" && (name = target.name)
        return EscapeAnalyzer.normalize_ivar(name) if single_ivar?(name)
      elsif target.kind == "var" && (name = target.name)
        return ivar_aliases[name]?
      elsif target.kind == "prim"
        case target.op
        when CIR::PrimOp::NotNilChecked,
             CIR::PrimOp::UnionDowncastChecked,
             CIR::PrimOp::UnionDowncastNilable
          if inner = target.target || target.args.first?
            return resolve_ivar_target(inner, ivar_aliases)
          end
        end
      end
      nil
    end

    private def update_ivar_alias(
      local_name : String,
      expr : CIR::Expr,
      ivar_aliases : Hash(String, String),
    ) : Nil
      if expr.kind == "ivar" && (name = expr.name) && single_ivar?(name)
        ivar_aliases[local_name] = EscapeAnalyzer.normalize_ivar(name)
      elsif expr.kind == "var" && (src = expr.name)
        if aliased = ivar_aliases[src]?
          ivar_aliases[local_name] = aliased
        else
          ivar_aliases.delete(local_name)
        end
      else
        ivar_aliases.delete(local_name)
      end
    end

    MULTI_SATURATED = "__mhp_multi__"

    private def propagate_fibers : Nil
      # Precompute direct non-spawn edges for each function so callees invoked
      # exclusively inside a `spawn` block only receive that spawn's FiberContext.
      direct_edges = {} of String => Set(String)
      @mod.functions.each do |fn|
        edges = (@outside_spawn_callees[fn.id]? || Set(String).new).dup
        spawn_only = @spawn_called_in_fn[fn.id]? || Set(String).new
        fn.calls.each do |callee|
          resolve_callees(callee).each do |target_fn|
            edges << target_fn.id unless spawn_only.includes?(target_fn.id)
          end
        end
        direct_edges[fn.id] = edges
      end

      owner_fn_to_spawns = {} of String => Array(String)
      parent_to_child_spawns = {} of String => Array(String)
      @spawn_owner_fn.each do |spawn_id, owner_fn_id|
        (owner_fn_to_spawns[owner_fn_id] ||= [] of String) << spawn_id
        if psid = @spawn_parent_fiber[spawn_id]?
          (parent_to_child_spawns[psid] ||= [] of String) << spawn_id
        end
      end

      @fiber_multi[MULTI_SATURATED] = true

      # Saturate any initially multi-instance or >=2-fiber sets immediately.
      queue = Deque(String).new
      queued = Set(String).new
      enqueue = ->(fid : String) do
        unless queued.includes?(fid)
          queued << fid
          queue << fid
        end
      end

      @fn_fiber_ids.each do |fn_id, fids|
        next if fids.empty?
        if fids.size >= 2 || fids.any? { |fid| @fiber_multi[fid]? || false }
          fids.clear
          fids << MULTI_SATURATED
        end
        enqueue.call(fn_id)
      end

      # Promote spawns whose enclosing spawn is already multi-instance.
      spawn_queue = Deque(String).new
      @fiber_multi.each do |sid, is_multi|
        spawn_queue << sid if is_multi && sid != MULTI_SATURATED
      end
      while sid = spawn_queue.shift?
        parent_to_child_spawns[sid]?.try &.each do |child_sid|
          unless @fiber_multi[child_sid]?
            @fiber_multi[child_sid] = true
            spawn_queue << child_sid
          end
        end
      end

      while fn_id = queue.shift?
        queued.delete(fn_id)
        src_fids = @fn_fiber_ids[fn_id]?
        next if !src_fids || src_fids.empty?
        src_multi = src_fids.includes?(MULTI_SATURATED) || src_fids.any? { |fid| @fiber_multi[fid]? || false }

        if src_multi
          owner_fn_to_spawns[fn_id]?.try &.each do |spawn_id|
            next if @fiber_multi[spawn_id]?
            @fiber_multi[spawn_id] = true
            spawn_queue << spawn_id
            while s = spawn_queue.shift?
              parent_to_child_spawns[s]?.try &.each do |child_sid|
                unless @fiber_multi[child_sid]?
                  @fiber_multi[child_sid] = true
                  spawn_queue << child_sid
                end
              end
            end
          end
        end

        callees = direct_edges[fn_id]?
        next unless callees
        callees.each do |callee_id|
          dst_fids = (@fn_fiber_ids[callee_id] ||= Set(String).new)
          next if dst_fids.includes?(MULTI_SATURATED)

          if src_multi
            dst_fids.clear
            dst_fids << MULTI_SATURATED
            enqueue.call(callee_id)
          else
            added = false
            src_fids.each do |fid|
              unless dst_fids.includes?(fid)
                dst_fids << fid
                added = true
              end
            end
            if dst_fids.size >= 2 || dst_fids.any? { |fid| @fiber_multi[fid]? || false }
              dst_fids.clear
              dst_fids << MULTI_SATURATED
              added = true
            end
            enqueue.call(callee_id) if added
          end
        end
      end

      # One final sweep to saturate any fn holding a spawn_id promoted mid-worklist.
      @fn_fiber_ids.each_value do |fids|
        if fids.size >= 2 || fids.any? { |fid| @fiber_multi[fid]? || false }
          fids.clear
          fids << MULTI_SATURATED
        end
      end
    end

    private def materialize_fn_fibers(result : Result) : Nil
      @fn_fiber_ids.each do |fn_id, fids|
        set = Set(FiberContext).new
        fids.each do |fid|
          set << FiberContext.new(fid, @fiber_multi[fid]? || false)
        end
        result.fn_fibers[fn_id] = set
      end
    end

    private def compute_ivar_may_race(result : Result) : Nil
      accesses_by_key = {} of String => Array(IvarAccess)
      @ivar_accesses.each do |acc|
        key = EscapeAnalyzer.ivar_key(acc.owner, acc.ivar)
        (accesses_by_key[key] ||= [] of IvarAccess) << acc
      end

      # Only compute ivar_may_race for types that declare `initialize` in `@mod.functions`,
      # preserving conservative defaults (true) for synthetic mocks without `initialize`.
      checked_keys = Set(String).new
      @mod.types.each do |td|
        next unless type_has_init?(td.name)
        td.fields.each do |field|
          key = EscapeAnalyzer.ivar_key(td.name, field.name)
          checked_keys << key
          result.ivar_may_race[key] = @escaped_ivars.includes?(key) || evaluate_ivar_race(accesses_by_key[key]?)
        end
      end

      accesses_by_key.each do |key, accs|
        next if checked_keys.includes?(key)
        owner = accs.first.owner
        next unless type_has_init?(owner)
        result.ivar_may_race[key] = @escaped_ivars.includes?(key) || evaluate_ivar_race(accs)
      end
    end

    private def evaluate_ivar_race(accesses : Array(IvarAccess)?) : Bool
      return true if !accesses || accesses.empty?

      has_write = accesses.any?(&.is_write)
      return false unless has_write

      fiber_ids = Set(String).new
      accesses.each do |acc|
        if sid = acc.spawn_id
          fiber_ids << sid
        elsif (fids = @fn_fiber_ids[acc.fn_id]?) && !fids.empty?
          fids.each { |fid| fiber_ids << fid }
        else
          # Unmodeled/external caller whose fiber context is unknown.
          return true
        end
      end

      return true if fiber_ids.empty?
      return false if fiber_ids.size == 1 && !(@fiber_multi[fiber_ids.first]? || false)
      true
    end

    # =========================================================================
    # Helpers
    # =========================================================================

    private def seed_fiber_for_fn(fn_id : String, fiber_id : String, multi_instance : Bool) : Nil
      if multi_instance
        @fiber_multi[fiber_id] = true
      else
        @fiber_multi[fiber_id] ||= false
      end
      (@fn_fiber_ids[fn_id] ||= Set(String).new) << fiber_id
    end

    private def type_has_init?(type_name : String) : Bool
      @types_with_init.includes?(type_name) || @types_with_init.includes?(EscapeAnalyzer.base_type_name(type_name))
    end

    private def shared_root_owner?(owner : String) : Bool
      return false if owner.empty?
      @shared_roots.includes?(owner) || @shared_roots.includes?(EscapeAnalyzer.base_type_name(owner))
    end

    private def single_ivar?(name : String) : Bool
      name.starts_with?('@') && !name.starts_with?("@@")
    end

    private def spawn_call_expr?(expr : CIR::Expr) : Bool
      expr.kind == "call" && expr.name == "spawn"
    end

    private def loop_call_expr?(expr : CIR::Expr) : Bool
      expr.kind == "call" && expr.name == "loop"
    end

    private def single_shot_block_call?(expr : CIR::Expr) : Bool
      expr.kind == "call" && expr.name.in?("synchronize", "spawn")
    end

    private def channel_send_expr?(expr : CIR::Expr) : Bool
      return false unless expr.kind == "call" && expr.name == "send"
      target = expr.target
      return false unless target
      base = EscapeAnalyzer.base_type_name(target.type_name)
      return true if base == "Channel" || base.ends_with?("::Channel")
      tname = target.name || ""
      base_name = EscapeAnalyzer.base_type_name(tname)
      base_name == "Channel" || base_name.ends_with?("::Channel")
    end

    private def resolve_callees(callee : String) : Array(CIR::Function)
      if fn = @funcs_by_id[callee]?
        return [fn]
      end
      base = callee.split('@', 2).first
      if list = @funcs_by_base_id[base]?
        return list
      end
      [] of CIR::Function
    end
  end
end
