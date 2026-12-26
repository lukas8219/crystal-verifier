require "../cir"
require "./escape_analyzer"
require "./lock_graph"

module CrystalVerifier::Analysis
  enum RegionStatus
    Disconnected
    EscapedGlobal
    Transferred
    RacyAfterTransfer
  end

  record RegionStateInfo,
    status : RegionStatus,
    origin_var : String,
    type_name : String,
    transfer_site : CIR::Span? = nil,
    transfer_kind : String = "",
    guard_locks : Set(String)? = nil do
    def join(other : RegionStateInfo) : RegionStateInfo
      return self if self == other
      case {status, other.status}
      when {RegionStatus::RacyAfterTransfer, _}
        self
      when {_, RegionStatus::RacyAfterTransfer}
        other
      when {RegionStatus::EscapedGlobal, RegionStatus::Transferred},
           {RegionStatus::Transferred, RegionStatus::EscapedGlobal}
        RegionStateInfo.new(
          RegionStatus::RacyAfterTransfer,
          origin_var,
          type_name.empty? ? other.type_name : type_name,
          transfer_site || other.transfer_site,
          transfer_kind.empty? ? other.transfer_kind : transfer_kind,
        )
      when {RegionStatus::EscapedGlobal, _}
        self
      when {_, RegionStatus::EscapedGlobal}
        other
      when {RegionStatus::Transferred, RegionStatus::Transferred}
        if transfer_kind == "spawn" && other.transfer_kind == "spawn"
          merged_locks = if (la = guard_locks) && (lb = other.guard_locks)
                           inter = la & lb
                           inter.empty? ? nil : inter
                         else
                           nil
                         end
          RegionStateInfo.new(
            RegionStatus::Transferred,
            origin_var,
            type_name.empty? ? other.type_name : type_name,
            transfer_site || other.transfer_site,
            transfer_kind,
            merged_locks,
          )
        else
          self
        end
      when {RegionStatus::Transferred, _}
        self
      when {_, RegionStatus::Transferred}
        other
      else
        self
      end
    end
  end

  record RegionViolation,
    function_id : String,
    owner : String,
    method_name : String,
    var_name : String,
    type_name : String,
    state_root : String,
    transfer_site : CIR::Span,
    transfer_kind : String,
    use_site : CIR::Span,
    use_kind : String,
    message : String

  class RegionIsolationResult
    getter violations : Array(RegionViolation)
    getter raw_transfers : Array(RegionViolation)
    getter safely_transferred : Hash(String, Set(String))
    getter racy_transferred : Hash(String, Set(String))

    def initialize(
      @violations = [] of RegionViolation,
      @raw_transfers = [] of RegionViolation,
      @safely_transferred = {} of String => Set(String),
      @racy_transferred = {} of String => Set(String),
    )
    end
  end

  # Swift 6 Region-Based Isolation (SE-0414) intra-procedural forward dataflow
  # pass using a Union-Find over RegionIds and a lattice join at CFG merges and
  # loop back-edges.
  class RegionIsolation
    MUTABLE_CONTAINER_BASES = Set{
      "Array", "Hash", "Deque", "Set", "Bytes", "Slice", "IO::Memory",
    }

    SYNC_HANDLE_BASES = Set{
      "Channel", "Mutex", "RWLock", "WaitGroup", "Fiber", "Atomic",
      "Sync::Mutex", "Sync::RWLock", "Sync::Exclusive", "Sync::Shared",
      "Sync::ConditionVariable", "IO::FileDescriptor", "TCPSocket",
      "UDPSocket", "UNIXSocket", "Socket",
    }

    SINGLE_SHOT_BLOCK_METHODS = Set{
      "synchronize", "read", "write", "lock", "shared", "replace",
      "spawn", "tap", "try", "measure", "open",
    }

    MULTI_ITER_BLOCK_METHODS = Set{
      "times", "each", "each_with_index", "each_key", "each_value",
      "each_char", "each_byte", "each_line", "map", "map_with_index",
      "compact_map", "flat_map", "select", "reject", "upto", "downto",
      "step", "loop", "cycle", "each_slice", "each_cons",
    }

    CONTAINER_STORE_METHODS = Set{
      "<<", "push", "unshift", "concat", "[]=", "store", "put",
      "put_if_absent", "add", "add?", "insert", "append",
    }

    private class RegionEnv
      property next_id : Int32
      property parent : Hash(Int32, Int32)
      property var_region : Hash(String, Int32)
      property region_state : Hash(Int32, RegionStateInfo)
      property allocated_vars : Hash(String, Tuple(Int32, String))

      def initialize(
        @next_id : Int32 = 0,
        @parent : Hash(Int32, Int32) = {} of Int32 => Int32,
        @var_region : Hash(String, Int32) = {} of String => Int32,
        @region_state : Hash(Int32, RegionStateInfo) = {} of Int32 => RegionStateInfo,
        @allocated_vars : Hash(String, Tuple(Int32, String)) = {} of String => Tuple(Int32, String),
      )
      end

      def dup : RegionEnv
        RegionEnv.new(
          next_id: @next_id,
          parent: @parent.dup,
          var_region: @var_region.dup,
          region_state: @region_state.dup,
          allocated_vars: @allocated_vars.dup,
        )
      end

      def new_region(origin_var : String, type_name : String, status : RegionStatus = RegionStatus::Disconnected) : Int32
        id = @next_id
        @next_id += 1
        @parent[id] = id
        @region_state[id] = RegionStateInfo.new(status, origin_var, type_name)
        id
      end

      def ensure_var_region(var_name : String, type_name : String, status : RegionStatus = RegionStatus::Disconnected) : Int32
        if existing = @var_region[var_name]?
          return find(existing)
        end
        id = new_region(var_name, type_name, status)
        @var_region[var_name] = id
        id
      end

      def find(id : Int32) : Int32
        @parent[id] ||= id
        root = id
        while (p = @parent[root]?) && p != root
          root = p
        end
        cur = id
        while (p = @parent[cur]?) && p != root
          @parent[cur] = root
          cur = p
        end
        root
      end

      def union(a : Int32, b : Int32) : Int32
        ra = find(a)
        rb = find(b)
        return ra if ra == rb
        sa = @region_state[ra]?
        sb = @region_state[rb]?
        # Prefer the lower region id as canonical representative for determinism.
        root, child = ra < rb ? {ra, rb} : {rb, ra}
        @parent[child] = root
        if sa && sb
          @region_state[root] = sa.join(sb)
        elsif sb
          @region_state[root] = sb
        elsif sa
          @region_state[root] = sa
        end
        root
      end

      def state_of(id : Int32) : RegionStateInfo?
        @region_state[find(id)]?
      end

      def set_state(id : Int32, info : RegionStateInfo) : Nil
        @region_state[find(id)] = info
      end

      def join_from(other : RegionEnv) : Bool
        changed = false
        if other.next_id > @next_id
          @next_id = other.next_id
        end
        other.parent.each do |k, v|
          unless @parent.has_key?(k)
            @parent[k] = v
            changed = true
          end
        end
        other.region_state.each do |id, other_info|
          r = find(id)
          if cur = @region_state[r]?
            joined = cur.join(other_info)
            if joined != cur
              @region_state[r] = joined
              changed = true
            end
          else
            @region_state[r] = other_info
            changed = true
          end
        end
        other.var_region.each do |var, oid|
          other_root = other.find(oid)
          if cur_id = @var_region[var]?
            cur_root = find(cur_id)
            if cur_root != other_root
              other_state = other.state_of(other_root)
              cur_state = state_of(cur_root)
              if other_state && cur_state
                joined = cur_state.join(other_state)
                if joined != cur_state
                  set_state(cur_root, joined)
                  changed = true
                end
              end
            end
          else
            @var_region[var] = other_root
            changed = true
          end
        end
        other.allocated_vars.each do |var, info|
          unless @allocated_vars.has_key?(var)
            @allocated_vars[var] = info
          end
        end
        changed
      end

      def replace_from(other : RegionEnv) : Nil
        @next_id = other.next_id
        @parent = other.parent.dup
        @var_region = other.var_region.dup
        @region_state = other.region_state.dup
        @allocated_vars = other.allocated_vars.dup
      end
    end

    def initialize(@mod : CIR::Module)
      @types_by_name = {} of String => CIR::TypeDef
      @mod.types.each { |td| @types_by_name[td.name] = td }
    end

    def self.analyze(mod : CIR::Module) : RegionIsolationResult
      new(mod).analyze
    end

    def analyze : RegionIsolationResult
      result = RegionIsolationResult.new
      @mod.functions.each do |fn|
        next if fn.name == "initialize"
        analyze_function(fn, result)
      end
      result
    end

    private def analyze_function(fn : CIR::Function, result : RegionIsolationResult) : Nil
      env = RegionEnv.new
      var_types = collect_var_types(fn)
      reported_regions = Set(Int32).new
      reported_raw = Set(Tuple(String, Int32, Int32)).new

      # Parameters start as unknown/external disconnected regions so passing
      # a parameter over Channel#send and then mutating it is also caught.
      fn.params.each do |p|
        next if p.name.starts_with?('@')
        next if sendable_or_sync_type?(p.type_name)
        env.ensure_var_region(p.name, p.type_name, RegionStatus::Disconnected)
      end

      walk_stmts(fn, fn.body, env, var_types, active_locks: [] of String, in_loop: false, emit_violations: true, reported_regions: reported_regions, reported_raw: reported_raw, result: result)

      safe_set = Set(String).new
      racy_set = Set(String).new
      env.allocated_vars.each do |var_name, (rid, _)|
        st = env.state_of(rid)
        next unless st
        case st.status
        when RegionStatus::Transferred
          safe_set << var_name
        when RegionStatus::RacyAfterTransfer
          racy_set << var_name
        end
      end
      result.safely_transferred[fn.id] = safe_set unless safe_set.empty?
      result.racy_transferred[fn.id] = racy_set unless racy_set.empty?
    end

    # Returns true if all paths in `stmts` exit abruptly (return / raise / break).
    private def walk_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      env : RegionEnv,
      var_types : Hash(String, String),
      active_locks : Array(String),
      in_loop : Bool,
      emit_violations : Bool,
      reported_regions : Set(Int32),
      reported_raw : Set(Tuple(String, Int32, Int32)),
      result : RegionIsolationResult,
    ) : Bool
      stmts.each do |stmt|
        case stmt.kind
        when "return", "raise", "break"
          if expr = stmt.expr
            if stmt.kind == "return"
              mark_expr_escaped(fn, expr, env, var_types, active_locks, emit_violations, reported_regions, result)
            end
            walk_expr(fn, expr, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          end
          return true
        when "sync"
          lock = stmt.lock_name || "@lock"
          exits = walk_stmts(fn, stmt.body, env, var_types, active_locks + [lock], in_loop, emit_violations, reported_regions, reported_raw, result)
          return true if exits
        when "if"
          if cond = stmt.cond
            walk_expr(fn, cond, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          end
          then_env = env.dup
          else_env = env.dup
          then_exits = walk_stmts(fn, stmt.body, then_env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          else_exits = walk_stmts(fn, stmt.else_body, else_env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          if then_exits && else_exits
            return true
          elsif then_exits
            env.replace_from(else_env)
          elsif else_exits
            env.replace_from(then_env)
          else
            then_env.join_from(else_env)
            env.replace_from(then_env)
          end
        when "while"
          if cond = stmt.cond
            walk_expr(fn, cond, env, var_types, active_locks, in_loop: true, emit_violations: emit_violations, reported_regions: reported_regions, reported_raw: reported_raw, result: result)
          end
          walk_loop_body(fn, stmt.body, env, var_types, active_locks, emit_violations, reported_regions, reported_raw, result)
        when "try_ensure"
          body_env = env.dup
          body_exits = walk_stmts(fn, stmt.body, body_env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          else_env = env.dup
          else_exits = stmt.else_body.empty? ? true : walk_stmts(fn, stmt.else_body, else_env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          merged = env.dup
          merged.join_from(body_env)
          merged.join_from(else_env) unless stmt.else_body.empty?
          ensure_exits = walk_stmts(fn, stmt.ensure_body, merged, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          env.replace_from(merged)
          return true if ensure_exits || (body_exits && else_exits)
        when "spawn"
          handle_spawn_transfer(fn, stmt.expr, stmt.body, stmt.span, env, var_types, active_locks, emit_violations, reported_regions, reported_raw, result)
        when "channel_send"
          if expr = stmt.expr
            handle_channel_send_arg(fn, expr, stmt.span, env, var_types, active_locks, emit_violations, reported_regions, reported_raw, result)
          end
        when "assign", "ivar_assign"
          target = stmt.target
          expr = stmt.expr
          if expr && target
            if target.starts_with?('@') || target.starts_with?('$')
              mark_expr_escaped(fn, expr, env, var_types, active_locks, emit_violations, reported_regions, result)
              walk_expr(fn, expr, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
            else
              handle_local_assign(fn, target, expr, stmt.span, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
            end
          elsif expr
            walk_expr(fn, expr, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          end
        else
          if cond = stmt.cond
            walk_expr(fn, cond, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          end
          if expr = stmt.expr
            walk_expr(fn, expr, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          end
          walk_stmts(fn, stmt.body, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          walk_stmts(fn, stmt.else_body, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          walk_stmts(fn, stmt.ensure_body, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
        end
      end
      false
    end

    private def walk_loop_body(
      fn : CIR::Function,
      body : Array(CIR::Stmt),
      env : RegionEnv,
      var_types : Hash(String, String),
      active_locks : Array(String),
      emit_violations : Bool,
      reported_regions : Set(Int32),
      reported_raw : Set(Tuple(String, Int32, Int32)),
      result : RegionIsolationResult,
    ) : Nil
      # Pass 1: discover transfers and mutations inside the loop without emitting
      # premature warnings; then join end-of-iteration state back into the loop
      # header so Pass 2 catches outer-variable reuse across iterations (Example B3).
      header_env = env.dup
      iter1_env = header_env.dup
      iter1_exits = walk_stmts(fn, body, iter1_env, var_types, active_locks, in_loop: true, emit_violations: false, reported_regions: Set(Int32).new, reported_raw: Set(Tuple(String, Int32, Int32)).new, result: result)
      unless iter1_exits
        header_env.join_from(iter1_env)
      end

      iter2_env = header_env.dup
      iter2_exits = walk_stmts(fn, body, iter2_env, var_types, active_locks, in_loop: true, emit_violations: emit_violations, reported_regions: reported_regions, reported_raw: reported_raw, result: result)
      if !iter2_exits
        header_env.join_from(iter2_env)
      end
      env.replace_from(header_env)
    end

    private def walk_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      env : RegionEnv,
      var_types : Hash(String, String),
      active_locks : Array(String),
      in_loop : Bool,
      emit_violations : Bool,
      reported_regions : Set(Int32),
      reported_raw : Set(Tuple(String, Int32, Int32)),
      result : RegionIsolationResult,
    ) : Nil
      if expr.kind == "call" && expr.name == "spawn"
        if target = expr.target
          walk_expr(fn, target, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
        end
        # Unwrap nested `spawn` stmt inside `inlined_block` produced by CirDumper.
        inner_stmts = if blk = expr.inlined_block
                        if blk.size == 1 && blk.first.kind == "spawn"
                          blk.first.body
                        else
                          blk
                        end
                      else
                        [] of CIR::Stmt
                      end
        handle_spawn_transfer(fn, nil, inner_stmts, expr.span, env, var_types, active_locks, emit_violations, reported_regions, reported_raw, result)
        return
      end

      if channel_send_expr?(expr, var_types)
        if target = expr.target
          walk_expr(fn, target, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
        end
        expr.args.each do |arg|
          handle_channel_send_arg(fn, arg, expr.span, env, var_types, active_locks, emit_violations, reported_regions, reported_raw, result)
        end
        return
      end

      if expr.kind == "prim" && expr.op == CIR::PrimOp::CrystalShl
        recv = expr.target || expr.args.first?
        start_idx = expr.target.nil? ? 1 : 0
        if recv
          walk_expr(fn, recv, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
        end
        expr.args[start_idx..]?.try &.each do |arg|
          walk_expr(fn, arg, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          if recv
            merge_container_store(recv, arg, env, var_types)
          end
        end
        return
      end

      if expr.kind == "call" && (mname = expr.name) && CONTAINER_STORE_METHODS.includes?(mname)
        if recv = expr.target
          walk_expr(fn, recv, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          expr.args.each do |arg|
            walk_expr(fn, arg, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
            merge_container_store(recv, arg, env, var_types)
          end
          return
        end
      end

      if expr.kind == "call" && (mname = expr.name) && mname.ends_with?('=') && expr.args.size == 1
        if recv = expr.target
          walk_expr(fn, recv, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          arg = expr.args.first
          walk_expr(fn, arg, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          merge_container_store(recv, arg, env, var_types)
          return
        end
      end

      case expr.kind
      when "var"
        if name = expr.name
          check_var_use(fn, name, expr.span, "use", env, active_locks, emit_violations, reported_regions, result)
        end
      when "block"
        if block = expr.inlined_block
          walk_stmts(fn, block, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
        end
      else
        if target = expr.target
          walk_expr(fn, target, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
        end
        expr.args.each do |arg|
          walk_expr(fn, arg, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
        end
        if block = expr.inlined_block
          mname = expr.name || ""
          is_multi = MULTI_ITER_BLOCK_METHODS.includes?(mname) ||
                     (!mname.empty? && !SINGLE_SHOT_BLOCK_METHODS.includes?(mname))
          if is_multi && mname != "synchronize"
            walk_loop_body(fn, block, env, var_types, active_locks, emit_violations, reported_regions, reported_raw, result)
          else
            walk_stmts(fn, block, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
          end
        end
      end
    end

    private def handle_local_assign(
      fn : CIR::Function,
      target : String,
      expr : CIR::Expr,
      span : CIR::Span,
      env : RegionEnv,
      var_types : Hash(String, String),
      active_locks : Array(String),
      in_loop : Bool,
      emit_violations : Bool,
      reported_regions : Set(Int32),
      reported_raw : Set(Tuple(String, Int32, Int32)),
      result : RegionIsolationResult,
    ) : Nil
      if fresh_allocation?(expr)
        tname = resolve_expr_type(expr, var_types)
        unless sendable_or_sync_type?(tname)
          rid = env.new_region(target, tname, RegionStatus::Disconnected)
          env.var_region[target] = rid
          env.allocated_vars[target] = {rid, tname}
        else
          env.var_region.delete(target)
        end
        # Walk constructor arguments in case an existing transferred var is passed into `.new(...)`.
        expr.args.each do |arg|
          walk_expr(fn, arg, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
        end
        return
      end

      if expr.kind == "var" && (src = expr.name)
        check_var_use(fn, src, expr.span, "alias", env, active_locks, emit_violations, reported_regions, result)
        if src_rid = env.var_region[src]?
          env.var_region[target] = env.find(src_rid)
        else
          env.var_region.delete(target)
        end
        return
      end

      if expr.kind == "ivar" || expr.kind == "cvar" || expr.kind == "global"
        tname = resolve_expr_type(expr, var_types)
        unless sendable_or_sync_type?(tname)
          rid = env.new_region(target, tname, RegionStatus::EscapedGlobal)
          env.var_region[target] = rid
        else
          env.var_region.delete(target)
        end
        return
      end

      walk_expr(fn, expr, env, var_types, active_locks, in_loop, emit_violations, reported_regions, reported_raw, result)
      env.var_region.delete(target)
    end

    private def merge_container_store(
      recv : CIR::Expr,
      arg : CIR::Expr,
      env : RegionEnv,
      var_types : Hash(String, String),
    ) : Nil
      arg_name = arg.kind == "var" ? arg.name : nil
      if recv.kind == "ivar" || recv.kind == "cvar" || recv.kind == "global"
        if arg_name && (arid = env.var_region[arg_name]?)
          if st = env.state_of(arid)
            if st.status == RegionStatus::Disconnected
              env.set_state(arid, RegionStateInfo.new(RegionStatus::EscapedGlobal, st.origin_var, st.type_name))
            end
          end
        end
        return
      end
      recv_name = recv.kind == "var" ? recv.name : nil
      return unless recv_name && arg_name
      return unless (rrid = env.var_region[recv_name]?) && (arid = env.var_region[arg_name]?)
      env.union(rrid, arid)
    end

    private def mark_expr_escaped(
      fn : CIR::Function,
      expr : CIR::Expr,
      env : RegionEnv,
      var_types : Hash(String, String),
      active_locks : Array(String),
      emit_violations : Bool,
      reported_regions : Set(Int32),
      result : RegionIsolationResult,
    ) : Nil
      if expr.kind == "var" && (name = expr.name)
        if rid = env.var_region[name]?
          r = env.find(rid)
          if st = env.state_of(r)
            if st.status == RegionStatus::Transferred
              check_var_use(fn, name, expr.span, "escape", env, active_locks, emit_violations, reported_regions, result)
            else
              env.set_state(r, RegionStateInfo.new(RegionStatus::EscapedGlobal, st.origin_var, st.type_name))
            end
          end
        end
      end
    end

    private def handle_channel_send_arg(
      fn : CIR::Function,
      arg : CIR::Expr,
      send_span : CIR::Span,
      env : RegionEnv,
      var_types : Hash(String, String),
      active_locks : Array(String),
      emit_violations : Bool,
      reported_regions : Set(Int32),
      reported_raw : Set(Tuple(String, Int32, Int32)),
      result : RegionIsolationResult,
    ) : Nil
      vars = [] of Tuple(String, String, CIR::Span)
      collect_vars(arg, var_types, vars)
      vars.each do |vname, tname, vspan|
        next if sendable_or_sync_type?(tname)
        record_raw_transfer(fn, vname, tname, send_span, "channel_send", reported_raw, result)
        transfer_var(fn, vname, tname, send_span, "channel_send", env, active_locks, emit_violations, reported_regions, result)
      end
    end

    private def handle_spawn_transfer(
      fn : CIR::Function,
      expr : CIR::Expr?,
      body : Array(CIR::Stmt),
      spawn_span : CIR::Span,
      env : RegionEnv,
      var_types : Hash(String, String),
      active_locks : Array(String),
      emit_violations : Bool,
      reported_regions : Set(Int32),
      reported_raw : Set(Tuple(String, Int32, Int32)),
      result : RegionIsolationResult,
    ) : Nil
      spawn_locals = Set(String).new
      captured = [] of Tuple(String, String, CIR::Span)
      if e = expr
        collect_spawn_captures_expr(e, var_types, spawn_locals, captured)
      end
      collect_spawn_captures_stmts(body, var_types, spawn_locals, captured)

      capture_locks = collect_spawn_capture_locks(expr, body)

      seen = Set(String).new
      captured.each do |vname, tname, _|
        next if seen.includes?(vname)
        seen << vname
        # For `spawn` captures, only track mutable containers/buffers as linear
        # region payloads; user classes shared across spawn fibers are audited at
        # the field level by RacerD with full lock / ExecutionContext precision.
        next unless mutable_container_or_buffer?(tname)
        record_raw_transfer(fn, vname, tname, spawn_span, "spawn", reported_raw, result)
        guard_locks = capture_locks[vname]? || Set(String).new
        transfer_var(fn, vname, tname, spawn_span, "spawn", env, active_locks, emit_violations, reported_regions, result, spawn_guard_locks: guard_locks)
      end
    end

    private def collect_spawn_capture_locks(expr : CIR::Expr?, body : Array(CIR::Stmt)) : Hash(String, Set(String))
      lock_map = {} of String => Set(String)
      spawn_locals = Set(String).new
      if e = expr
        walk_spawn_locks_expr(e, [] of String, spawn_locals, lock_map)
      end
      walk_spawn_locks_stmts(body, [] of String, spawn_locals, lock_map)
      lock_map
    end

    private def walk_spawn_locks_stmts(
      stmts : Array(CIR::Stmt),
      held_locks : Array(String),
      spawn_locals : Set(String),
      lock_map : Hash(String, Set(String)),
    ) : Nil
      stmts.each do |stmt|
        if stmt.kind == "sync"
          raw = (stmt.lock_name || "@lock").strip
          next_locks = if !spawn_locals.includes?(raw)
                         held_locks + [LockGraph.normalize_lock_name(raw)]
                       else
                         held_locks
                       end
          walk_spawn_locks_stmts(stmt.body, next_locks, spawn_locals, lock_map)
          next
        end
        if stmt.kind == "assign" && (target = stmt.target) && !target.starts_with?('@') && !target.starts_with?('$')
          if expr = stmt.expr
            walk_spawn_locks_expr(expr, held_locks, spawn_locals, lock_map)
          end
          spawn_locals << target
          next
        end
        walk_spawn_locks_expr(stmt.cond.not_nil!, held_locks, spawn_locals, lock_map) if stmt.cond
        walk_spawn_locks_expr(stmt.expr.not_nil!, held_locks, spawn_locals, lock_map) if stmt.expr
        walk_spawn_locks_stmts(stmt.body, held_locks, spawn_locals, lock_map)
        walk_spawn_locks_stmts(stmt.else_body, held_locks, spawn_locals, lock_map)
        walk_spawn_locks_stmts(stmt.ensure_body, held_locks, spawn_locals, lock_map)
      end
    end

    private def walk_spawn_locks_expr(
      expr : CIR::Expr,
      held_locks : Array(String),
      spawn_locals : Set(String),
      lock_map : Hash(String, Set(String)),
    ) : Nil
      if expr.kind == "var" && (name = expr.name)
        unless spawn_locals.includes?(name)
          cur = held_locks.to_set
          if existing = lock_map[name]?
            lock_map[name] = existing & cur
          else
            lock_map[name] = cur
          end
        end
        return
      end
      if expr.kind == "call" && (blk = expr.inlined_block) && blk.size == 1 && blk.first.kind == "sync"
        walk_spawn_locks_stmts(blk, held_locks, spawn_locals, lock_map)
        return
      end
      walk_spawn_locks_expr(expr.target.not_nil!, held_locks, spawn_locals, lock_map) if expr.target
      expr.args.each { |a| walk_spawn_locks_expr(a, held_locks, spawn_locals, lock_map) }
      if blk = expr.inlined_block
        walk_spawn_locks_stmts(blk, held_locks, spawn_locals, lock_map)
      end
    end

    private def transfer_var(
      fn : CIR::Function,
      var_name : String,
      type_name : String,
      site : CIR::Span,
      kind : String,
      env : RegionEnv,
      active_locks : Array(String),
      emit_violations : Bool,
      reported_regions : Set(Int32),
      result : RegionIsolationResult,
      spawn_guard_locks : Set(String) = Set(String).new,
    ) : Nil
      if kind != "spawn"
        return unless active_locks.empty?
      end
      rid = env.var_region[var_name]? || env.ensure_var_region(var_name, type_name, RegionStatus::Disconnected)
      r = env.find(rid)
      st = env.state_of(r) || RegionStateInfo.new(RegionStatus::Disconnected, var_name, type_name)
      norm_guards : Set(String)? = (kind == "spawn" && !spawn_guard_locks.empty?) ? spawn_guard_locks : nil

      case st.status
      when RegionStatus::Disconnected
        env.set_state(r, RegionStateInfo.new(RegionStatus::Transferred, st.origin_var, st.type_name.empty? ? type_name : st.type_name, site, kind, norm_guards))
      when RegionStatus::Transferred
        if kind == "spawn" && st.transfer_kind == "spawn"
          if (prev_locks = st.guard_locks) && !spawn_guard_locks.empty?
            shared = prev_locks & spawn_guard_locks
            unless shared.empty?
              env.set_state(r, RegionStateInfo.new(RegionStatus::Transferred, st.origin_var, st.type_name.empty? ? type_name : st.type_name, st.transfer_site || site, kind, shared))
              return
            end
          end
        end
        prev = st.transfer_site || site
        env.set_state(r, RegionStateInfo.new(RegionStatus::RacyAfterTransfer, st.origin_var, st.type_name, prev, st.transfer_kind))
        if emit_violations && !reported_regions.includes?(r)
          reported_regions << r
          result.violations << build_violation(fn, st.origin_var, st.type_name.empty? ? type_name : st.type_name, prev, st.transfer_kind, site, "re-transfer")
        end
      when RegionStatus::RacyAfterTransfer
        if emit_violations && !reported_regions.includes?(r)
          reported_regions << r
          prev = st.transfer_site || site
          result.violations << build_violation(fn, st.origin_var, st.type_name.empty? ? type_name : st.type_name, prev, st.transfer_kind, site, "re-transfer")
        end
      end
    end

    private def check_var_use(
      fn : CIR::Function,
      var_name : String,
      use_span : CIR::Span,
      use_kind : String,
      env : RegionEnv,
      active_locks : Array(String),
      emit_violations : Bool,
      reported_regions : Set(Int32),
      result : RegionIsolationResult,
    ) : Nil
      rid = env.var_region[var_name]?
      return unless rid
      r = env.find(rid)
      st = env.state_of(r)
      return unless st
      return unless st.status == RegionStatus::Transferred

      if st.transfer_kind == "spawn" && (prev_locks = st.guard_locks) && !active_locks.empty?
        held = active_locks.map { |l| LockGraph.normalize_lock_name(l) }.to_set
        return unless (prev_locks & held).empty?
      end
      return unless active_locks.empty?

      prev = st.transfer_site || use_span
      env.set_state(r, RegionStateInfo.new(RegionStatus::RacyAfterTransfer, st.origin_var, st.type_name, prev, st.transfer_kind))
      if emit_violations && !reported_regions.includes?(r)
        reported_regions << r
        result.violations << build_violation(fn, st.origin_var, st.type_name, prev, st.transfer_kind, use_span, use_kind)
      end
    end

    private def record_raw_transfer(
      fn : CIR::Function,
      var_name : String,
      type_name : String,
      site : CIR::Span,
      kind : String,
      reported_raw : Set(Tuple(String, Int32, Int32)),
      result : RegionIsolationResult,
    ) : Nil
      key = {var_name, site.line, site.column}
      return if reported_raw.includes?(key)
      reported_raw << key
      result.raw_transfers << build_violation(
        fn,
        var_name,
        type_name,
        site,
        kind,
        site,
        "raw_transfer",
      )
    end

    private def build_violation(
      fn : CIR::Function,
      origin_var : String,
      type_name : String,
      transfer_site : CIR::Span,
      transfer_kind : String,
      use_site : CIR::Span,
      use_kind : String,
    ) : RegionViolation
      root = fn.owner.empty? || fn.owner == "<main>" || fn.owner == "Program" ? "#{fn.name}:#{origin_var}" : "#{fn.owner}##{fn.name}:#{origin_var}"
      label = transfer_kind == "spawn" ? "captured by spawn" : "sent via Channel#send"
      msg = if use_kind == "raw_transfer"
              "Mutable local `#{origin_var}` (#{type_name}) #{label} at #{transfer_site} (raw ablation mode)"
            else
              "Region-isolated `#{origin_var}` (#{type_name}) used (#{use_kind}) at #{use_site} after being #{label} at #{transfer_site}"
            end
      RegionViolation.new(
        function_id: fn.id,
        owner: fn.owner,
        method_name: fn.name,
        var_name: origin_var,
        type_name: type_name,
        state_root: root,
        transfer_site: transfer_site,
        transfer_kind: transfer_kind,
        use_site: use_site,
        use_kind: use_kind,
        message: msg,
      )
    end

    private def fresh_allocation?(expr : CIR::Expr) : Bool
      expr.kind == "call" && expr.name == "new"
    end

    private def mutable_container_or_buffer?(type_name : String) : Bool
      base = EscapeAnalyzer.base_type_name(type_name.strip)
      MUTABLE_CONTAINER_BASES.includes?(base)
    end

    private def sendable_or_sync_type?(type_name : String) : Bool
      t = type_name.strip
      return true if t.empty? || t == "Unknown"
      base = EscapeAnalyzer.base_type_name(t)
      return true if SYNC_HANDLE_BASES.includes?(t) || SYNC_HANDLE_BASES.includes?(base)
      return true if base.starts_with?("Fiber::ExecutionContext") || base.starts_with?("Sync::")
      return true if EscapeAnalyzer::PRIMITIVE_VALUE_TYPES.includes?(t) || EscapeAnalyzer::PRIMITIVE_VALUE_TYPES.includes?(base)
      return true if EscapeAnalyzer::BUILTIN_IMMUTABLE_TYPES.includes?(t) || EscapeAnalyzer::BUILTIN_IMMUTABLE_TYPES.includes?(base)
      if td = @types_by_name[t]? || @types_by_name[base]?
        return true if td.immutable || td.annotations.includes?("Immutable") || td.kind == CIR::TypeKind::Enum
      end
      false
    end

    private def channel_send_expr?(expr : CIR::Expr, var_types : Hash(String, String)) : Bool
      return false unless expr.kind == "call" && expr.name == "send"
      target = expr.target
      return false unless target
      tname = resolve_expr_type(target, var_types)
      base = EscapeAnalyzer.base_type_name(tname)
      return true if base == "Channel" || base.ends_with?("::Channel")
      raw = target.name || ""
      raw_base = EscapeAnalyzer.base_type_name(raw)
      raw_base == "Channel" || raw_base.ends_with?("::Channel")
    end

    private def collect_vars(expr : CIR::Expr, var_types : Hash(String, String), out_vars : Array(Tuple(String, String, CIR::Span))) : Nil
      if expr.kind == "var" && (name = expr.name)
        out_vars << {name, resolve_expr_type(expr, var_types), expr.span}
        return
      end
      if target = expr.target
        collect_vars(target, var_types, out_vars)
      end
      expr.args.each { |a| collect_vars(a, var_types, out_vars) }
      if blk = expr.inlined_block
        blk.each do |s|
          collect_vars(s.cond.not_nil!, var_types, out_vars) if s.cond
          collect_vars(s.expr.not_nil!, var_types, out_vars) if s.expr
        end
      end
    end

    private def collect_spawn_captures_stmts(
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      spawn_locals : Set(String),
      captured : Array(Tuple(String, String, CIR::Span)),
    ) : Nil
      stmts.each do |stmt|
        if stmt.kind == "assign" && (target = stmt.target) && !target.starts_with?('@') && !target.starts_with?('$')
          if expr = stmt.expr
            collect_spawn_captures_expr(expr, var_types, spawn_locals, captured)
          end
          spawn_locals << target
          next
        end
        if cond = stmt.cond
          collect_spawn_captures_expr(cond, var_types, spawn_locals, captured)
        end
        if expr = stmt.expr
          collect_spawn_captures_expr(expr, var_types, spawn_locals, captured)
        end
        collect_spawn_captures_stmts(stmt.body, var_types, spawn_locals, captured)
        collect_spawn_captures_stmts(stmt.else_body, var_types, spawn_locals, captured)
        collect_spawn_captures_stmts(stmt.ensure_body, var_types, spawn_locals, captured)
      end
    end

    private def collect_spawn_captures_expr(
      expr : CIR::Expr,
      var_types : Hash(String, String),
      spawn_locals : Set(String),
      captured : Array(Tuple(String, String, CIR::Span)),
    ) : Nil
      if expr.kind == "var" && (name = expr.name)
        captured << {name, resolve_expr_type(expr, var_types), expr.span} unless spawn_locals.includes?(name)
        return
      end
      if target = expr.target
        collect_spawn_captures_expr(target, var_types, spawn_locals, captured)
      end
      expr.args.each { |a| collect_spawn_captures_expr(a, var_types, spawn_locals, captured) }
      if blk = expr.inlined_block
        collect_spawn_captures_stmts(blk, var_types, spawn_locals, captured)
      end
    end

    private def resolve_expr_type(expr : CIR::Expr, var_types : Hash(String, String)) : String
      t = expr.type_name.strip
      return t if !t.empty? && t != "Unknown"
      if name = expr.name
        return var_types[name]? || t
      end
      t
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
