require "../cir"

module CrystalVerifier::Analysis
  enum EscapeState
    FiberLocal
    Shared
  end

  record AliasAfterSendFinding,
    var_name : String,
    type_name : String,
    send_kind : String,
    send_span : CIR::Span,
    use_span : CIR::Span,
    function_id : String,
    message : String

  class EscapeResult
    getter type_states : Hash(String, EscapeState)
    getter ivar_states : Hash(String, EscapeState)
    getter call_states : Hash(String, EscapeState)
    getter escape_roots : Set(String)
    getter escape_reasons : Hash(String, String)
    getter escaped_locals : Hash(String, Set(String))
    getter shared_var_aliases : Hash(String, Hash(String, String))
    getter alias_after_send : Array(AliasAfterSendFinding)

    def initialize(
      @type_states = {} of String => EscapeState,
      @ivar_states = {} of String => EscapeState,
      @call_states = {} of String => EscapeState,
      @escape_roots = Set(String).new,
      @escape_reasons = {} of String => String,
      @escaped_locals = {} of String => Set(String),
      @shared_var_aliases = {} of String => Hash(String, String),
      @alias_after_send = [] of AliasAfterSendFinding,
    )
    end

    def type_state(type_name : String) : EscapeState
      @type_states[type_name]? || EscapeState::FiberLocal
    end

    def ivar_state(owner : String, ivar_name : String) : EscapeState
      key = EscapeAnalyzer.ivar_key(owner, ivar_name)
      @ivar_states[key]? || EscapeState::FiberLocal
    end

    def call_state(fn_id : String) : EscapeState
      @call_states[fn_id]? || EscapeState::FiberLocal
    end

    def shared_type?(type_name : String) : Bool
      type_state(type_name) == EscapeState::Shared
    end

    def shared_ivar?(owner : String, ivar_name : String) : Bool
      ivar_state(owner, ivar_name) == EscapeState::Shared
    end

    def shared_call?(fn_id : String) : Bool
      call_state(fn_id) == EscapeState::Shared
    end

    def escaped_local?(fn_id : String, var_name : String) : Bool
      @escaped_locals[fn_id]?.try(&.includes?(var_name)) || false
    end

    def shared_ivar_alias?(fn_id : String, var_name : String) : String?
      @shared_var_aliases[fn_id]?.try(&.[var_name]?)
    end
  end

  # Interprocedural escape analyzer for Crystal -Dpreview_mt auditing.
  #
  # Seeds escape roots from:
  # - `spawn` / `Fiber::ExecutionContext`
  # - `Channel#send`
  # - Known singleton/shared roots (`Server`, `VHost`, `DefinitionsStore`,
  #   `MQTT::Broker`), class variables (`@@...`), and globals (`$...`)
  #
  # Propagates reachability interprocedurally through `fn.calls` and field
  # types, and enforces linear move / `@[Immutable]` semantics across `spawn`
  # and `Channel#send`.
  class EscapeAnalyzer
    DEFAULT_SHARED_ROOTS = Set{
      "Server",
      "VHost",
      "DefinitionsStore",
      "MQTT::Broker",
    }

    PRIMITIVE_VALUE_TYPES = Set{
      "Nil", "Void", "NoReturn", "Bool",
      "Int8", "Int16", "Int32", "Int64", "Int128",
      "UInt8", "UInt16", "UInt32", "UInt64", "UInt128",
      "Float32", "Float64", "Char", "Symbol",
      "SizeT", "SSizeT",
    }

    # Generic container base names whose parameterization should NOT mark the
    # bare container name globally Shared (specific ivars/vars are tracked
    # individually to avoid false positives on unrelated FiberLocal buffers).
    GENERIC_CONTAINER_BASES = Set{
      "Hash", "Array", "Deque", "Set", "Slice", "Channel",
      "Tuple", "NamedTuple", "StaticArray", "Range", "Pointer", "Proc",
      "Bytes", "String",
    }

    # Built-in immutable types safe to alias across Channel#send / spawn
    # without MT000 diagnostics (String hidden @length cache is checked
    # separately by MT003; multi-word struct tearing is checked by MT001).
    BUILTIN_IMMUTABLE_TYPES = Set{
      "String", "Time::Span", "Time::Instant", "Time", "UUID",
    }

    private record MoveRecord,
      var_name : String,
      type_name : String,
      send_kind : String,
      send_span : CIR::Span

    @shared_roots : Set(String)

    def initialize(
      @mod : CIR::Module,
      extra_shared_roots : Enumerable(String) = [] of String,
      use_default_shared_roots : Bool = true,
    )
      @shared_roots = use_default_shared_roots ? Set(String).new(DEFAULT_SHARED_ROOTS) : Set(String).new
      extra_shared_roots.each { |r| @shared_roots << r }

      @types_by_name = {} of String => CIR::TypeDef
      @funcs_by_id = {} of String => CIR::Function
      @funcs_by_base_id = {} of String => Array(CIR::Function)
      @funcs_by_owner = {} of String => Array(CIR::Function)

      @mod.types.each do |td|
        @types_by_name[td.name] = td
      end

      @mod.functions.each do |fn|
        @funcs_by_id[fn.id] = fn
        base_id = fn.id.split('@', 2).first
        (@funcs_by_base_id[base_id] ||= [] of CIR::Function) << fn
        (@funcs_by_owner[fn.owner] ||= [] of CIR::Function) << fn
      end

      @result = EscapeResult.new
    end

    def analyze : EscapeResult
      seed_defaults
      seed_shared_root_types
      seed_from_functions
      propagate_fixed_point
      check_linear_moves
      @result
    end

    def self.ivar_key(owner : String, ivar_name : String) : String
      "#{owner}##{normalize_ivar(ivar_name)}"
    end

    def self.normalize_ivar(name : String) : String
      name.starts_with?('@') ? name : "@#{name}"
    end

    def self.base_type_name(type_name : String) : String
      t = type_name.strip.rstrip('?').strip
      if t.starts_with?('(') && t.ends_with?(')')
        parts = split_top_level(t[1...-1], '|').map(&.strip).reject { |p| p == "Nil" }
        return base_type_name(parts.first) if parts.size == 1
      end
      if idx = t.index('(')
        t[0...idx]
      else
        t
      end
    end

    def self.split_top_level(str : String, sep : Char) : Array(String)
      parts = [] of String
      depth = 0
      start = 0
      str.each_char_with_index do |ch, i|
        case ch
        when '(', '[', '{'
          depth += 1
        when ')', ']', '}'
          depth -= 1 if depth > 0
        when sep
          if depth == 0
            token = str[start...i].strip
            parts << token unless token.empty?
            start = i + 1
          end
        end
      end
      tail = str[start..].strip
      parts << tail unless tail.empty?
      parts
    end

    def self.unwrap_union_members(type_name : String) : Array(String)
      t = type_name.strip
      if t.ends_with?('?')
        inner = t[0...-1].strip
        return unwrap_union_members(inner) + ["Nil"]
      end
      if t.starts_with?('(') && t.ends_with?(')')
        parts = split_top_level(t[1...-1], '|').map(&.strip)
        return parts.flat_map { |p| unwrap_union_members(p) } if parts.size > 1
      end
      parts = split_top_level(t, '|').map(&.strip)
      if parts.size > 1
        return parts.flat_map { |p| unwrap_union_members(p) }
      end
      [t]
    end

    def immutable_type?(type_name : String) : Bool
      t = type_name.strip
      return true if t.empty? || t == "Unknown"

      members = EscapeAnalyzer.unwrap_union_members(t)
      if members.size > 1
        return members.all? { |m| immutable_type?(m) }
      end
      single = members.first
      return true if PRIMITIVE_VALUE_TYPES.includes?(single)
      return true if BUILTIN_IMMUTABLE_TYPES.includes?(single)

      base = EscapeAnalyzer.base_type_name(single)
      return true if PRIMITIVE_VALUE_TYPES.includes?(base)

      # Bytes / Slice / Hash / Array / Deque / Set are mutable buffers/collections
      return false if base.in?("Bytes", "Slice", "Hash", "Array", "Deque", "Set", "IO::Memory")

      if td = lookup_typedef(single)
        return true if td.immutable || td.annotations.includes?("Immutable")
        return true if td.kind == CIR::TypeKind::Enum
        return false
      end

      # Tuple/NamedTuple are immutable iff all member types are immutable
      if (base == "Tuple" || base == "NamedTuple") && single.includes?('(') && single.ends_with?(')')
        inner = single[(base.size + 1)...-1]
        elems = EscapeAnalyzer.split_top_level(inner, ',')
        return false if elems.empty?
        return elems.all? do |elem|
          elem_type = base == "NamedTuple" ? elem.split(':', 2).last.strip : elem.strip
          immutable_type?(elem_type)
        end
      end

      false
    end

    private def seed_defaults : Nil
      @mod.types.each do |td|
        @result.type_states[td.name] ||= EscapeState::FiberLocal
        td.fields.each do |f|
          @result.ivar_states[EscapeAnalyzer.ivar_key(td.name, f.name)] ||= EscapeState::FiberLocal
        end
      end
      @mod.functions.each do |fn|
        @result.call_states[fn.id] ||= EscapeState::FiberLocal
      end
    end

    private def seed_shared_root_types : Nil
      @mod.types.each do |td|
        if shared_root_name?(td.name) || td.annotations.includes?("Shared") || td.annotations.includes?("Singleton")
          mark_type_shared(td.name, "shared root type", is_root: true)
          (@funcs_by_owner[td.name]? || [] of CIR::Function).each do |fn|
            mark_call_shared(fn.id, "method on shared root #{td.name}")
          end
        end
      end
    end

    private def seed_from_functions : Nil
      @mod.functions.each do |fn|
        # Functions directly calling spawn / Fiber::ExecutionContext escape
        fn.calls.each do |callee|
          if spawn_callee_name?(callee) || execution_context_name?(callee)
            mark_call_shared(fn.id, "calls #{callee}")
          end
        end

        var_types = collect_var_types(fn)
        scan_stmts_for_roots(fn, fn.body, var_types, in_spawn: false, spawn_locals: Set(String).new)
      end
    end

    private def scan_stmts_for_roots(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      in_spawn : Bool,
      spawn_locals : Set(String),
    ) : Nil
      stmts.each do |stmt|
        if target = stmt.target
          if class_var_or_global?(target)
            mark_call_shared(fn.id, "writes #{target}")
            if expr = stmt.expr
              escape_expr_roots(fn, expr, var_types, "assigned to #{target}")
            end
          elsif target.starts_with?('@') && in_spawn
            mark_ivar_shared(fn.owner, target, "written inside spawn in #{fn.id}")
            if expr = stmt.expr
              escape_expr_roots(fn, expr, var_types, "assigned to #{target} inside spawn")
            end
          elsif stmt.kind == "assign" && !target.starts_with?('@')
            if expr = stmt.expr
              record_var_type(var_types, target, expr.type_name)
              if in_spawn
                scan_expr_for_roots(fn, expr, var_types, in_spawn: true, spawn_locals: spawn_locals)
                spawn_locals << target
                track_alias_if_shared_ivar(fn, target, expr)
                next
              end
              track_alias_if_shared_ivar(fn, target, expr)
            end
          end
        end

        case stmt.kind
        when "spawn"
          mark_call_shared(fn.id, "spawns fiber")
          if expr = stmt.expr
            escape_expr_roots(fn, expr, var_types, "captured by spawn in #{fn.id}")
          end
          scan_stmts_for_roots(fn, stmt.body, var_types, in_spawn: true, spawn_locals: Set(String).new)
          next
        when "channel_send"
          if expr = stmt.expr
            escape_expr_roots(fn, expr, var_types, "sent over Channel in #{fn.id}")
          end
        end

        if cond = stmt.cond
          scan_expr_for_roots(fn, cond, var_types, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        if expr = stmt.expr
          scan_expr_for_roots(fn, expr, var_types, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        scan_stmts_for_roots(fn, stmt.body, var_types, in_spawn: in_spawn, spawn_locals: spawn_locals)
        scan_stmts_for_roots(fn, stmt.else_body, var_types, in_spawn: in_spawn, spawn_locals: spawn_locals)
        scan_stmts_for_roots(fn, stmt.ensure_body, var_types, in_spawn: in_spawn, spawn_locals: spawn_locals)
      end
    end

    private def scan_expr_for_roots(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      in_spawn : Bool,
      spawn_locals : Set(String),
    ) : Nil
      if expr_class_var_or_global?(expr)
        mark_call_shared(fn.id, "references #{expr.name}")
        mark_referenced_types_shared(expr.type_name, "referenced via #{expr.name} in #{fn.id}")
      elsif in_spawn && expr.kind == "ivar"
        if name = expr.name
          mark_ivar_shared(fn.owner, name, "captured in spawn in #{fn.id}")
          mark_referenced_types_shared(expr.type_name, "field #{name} captured in spawn in #{fn.id}")
        end
      elsif in_spawn && expr.kind == "var"
        if name = expr.name
          unless spawn_locals.includes?(name)
            mark_local_escaped(fn.id, name)
            mark_referenced_types_shared(var_types[name]? || expr.type_name, "local #{name} captured in spawn in #{fn.id}")
          end
        end
      end

      if spawn_expr?(expr) || execution_context_expr?(expr)
        mark_call_shared(fn.id, "calls #{expr.name || "spawn"}")
        expr.args.each do |arg|
          escape_expr_roots(fn, arg, var_types, "captured by #{expr.name || "spawn"} in #{fn.id}")
        end
        if block = expr.inlined_block
          scan_stmts_for_roots(fn, block, var_types, in_spawn: true, spawn_locals: Set(String).new)
        end
        if target = expr.target
          scan_expr_for_roots(fn, target, var_types, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        return
      end

      if channel_send_expr?(expr)
        expr.args.each do |arg|
          escape_expr_roots(fn, arg, var_types, "sent via Channel#send in #{fn.id}")
        end
        if target = expr.target
          scan_expr_for_roots(fn, target, var_types, in_spawn: in_spawn, spawn_locals: spawn_locals)
        end
        return
      end

      if target = expr.target
        scan_expr_for_roots(fn, target, var_types, in_spawn: in_spawn, spawn_locals: spawn_locals)
      end
      expr.args.each do |arg|
        scan_expr_for_roots(fn, arg, var_types, in_spawn: in_spawn, spawn_locals: spawn_locals)
      end
      if block = expr.inlined_block
        scan_stmts_for_roots(fn, block, var_types, in_spawn: in_spawn, spawn_locals: spawn_locals)
      end
    end

    private def escape_expr_roots(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      reason : String,
    ) : Nil
      case expr.kind
      when "ivar"
        if name = expr.name
          mark_ivar_shared(fn.owner, name, reason)
        end
        mark_referenced_types_shared(expr.type_name, reason)
      when "var"
        if name = expr.name
          mark_local_escaped(fn.id, name)
          tname = resolve_var_type(var_types, name, expr.type_name)
          mark_referenced_types_shared(tname, reason)
        end
      else
        if expr_class_var_or_global?(expr)
          mark_referenced_types_shared(expr.type_name, reason)
        end
        if target = expr.target
          escape_expr_roots(fn, target, var_types, reason)
        end
        expr.args.each do |arg|
          escape_expr_roots(fn, arg, var_types, reason)
        end
        if block = expr.inlined_block
          scan_stmts_for_roots(fn, block, var_types, in_spawn: true, spawn_locals: Set(String).new)
        end
      end
    end

    private def propagate_fixed_point : Nil
      processed_types = Set(String).new
      processed_ivars = Set(String).new
      processed_calls = Set(String).new
      owner_shared_ivars = Hash(String, Int32).new(0)
      last_alias_pass_count = {} of String => Int32

      type_queue = Deque(String).new
      ivar_queue = Deque(String).new
      call_queue = Deque(String).new

      @result.type_states.each { |k, v| type_queue << k if v == EscapeState::Shared }
      @result.ivar_states.each { |k, v| ivar_queue << k if v == EscapeState::Shared }
      @result.call_states.each { |k, v| call_queue << k if v == EscapeState::Shared }

      while !type_queue.empty? || !ivar_queue.empty? || !call_queue.empty?
        while tname = type_queue.shift?
          next if processed_types.includes?(tname)
          processed_types << tname
          if td = lookup_typedef(tname)
            td.fields.each do |f|
              if mark_ivar_shared(td.name, f.name, "field of shared type #{td.name}")
                ikey = EscapeAnalyzer.ivar_key(td.name, f.name)
                ivar_queue << ikey
              end
              extract_referenced_types(f.type_name).each do |ref_t|
                next unless shareable_type?(ref_t)
                if mark_type_shared(ref_t, "reachable from field #{td.name}##{f.name}")
                  type_queue << ref_t
                end
              end
            end
          end
          (@funcs_by_owner[tname]? || [] of CIR::Function).each do |fn|
            if mark_call_shared(fn.id, "method on shared type #{tname}")
              call_queue << fn.id
            end
          end
        end

        while ikey = ivar_queue.shift?
          next if processed_ivars.includes?(ikey)
          processed_ivars << ikey
          owner, ivar_name = split_ivar_key(ikey)
          owner_shared_ivars[owner] += 1
          if f = find_field(owner, ivar_name)
            extract_referenced_types(f.type_name).each do |ref_t|
              next unless shareable_type?(ref_t)
              if mark_type_shared(ref_t, "reachable from shared ivar #{ikey}")
                type_queue << ref_t
              end
            end
          end
          (@funcs_by_owner[owner]? || [] of CIR::Function).each do |owner_fn|
            if @result.call_states[owner_fn.id]? == EscapeState::Shared
              call_queue << owner_fn.id
            end
          end
        end

        while fn_id = call_queue.shift?
          fn = @funcs_by_id[fn_id]?
          next unless fn
          first_visit = !processed_calls.includes?(fn_id)
          cur_ivar_cnt = owner_shared_ivars[fn.owner]? || 0
          needs_alias = first_visit || (last_alias_pass_count[fn_id]? != cur_ivar_cnt)
          next unless first_visit || needs_alias

          if first_visit
            processed_calls << fn_id
            fn.calls.each do |callee|
              resolve_callees(callee).each do |target_fn|
                if mark_call_shared(target_fn.id, "called by shared function #{fn.id}")
                  call_queue << target_fn.id
                end
                if !target_fn.owner.empty? && shareable_type?(target_fn.owner)
                  if mark_type_shared(target_fn.owner, "receiver of call #{callee} from shared function #{fn.id}")
                    type_queue << target_fn.owner
                  end
                end
              end
              if owner = extract_callee_owner(callee)
                if @types_by_name.has_key?(owner) && shareable_type?(owner)
                  if mark_type_shared(owner, "called via #{callee} from shared function #{fn.id}")
                    type_queue << owner
                  end
                end
              end
            end
          end

          if needs_alias
            last_alias_pass_count[fn_id] = cur_ivar_cnt
            if propagate_function_aliases(fn)
              @result.type_states.each { |k, v| type_queue << k if v == EscapeState::Shared && !processed_types.includes?(k) }
            end
          end
        end
      end
    end

    private def propagate_function_aliases(fn : CIR::Function) : Bool
      var_types = collect_var_types(fn)
      propagate_stmt_aliases(fn, fn.body, var_types)
    end

    private def propagate_stmt_aliases(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
    ) : Bool
      changed = false
      stmts.each do |stmt|
        if (target = stmt.target) && (expr = stmt.expr)
          if target.starts_with?('@') && @result.shared_ivar?(fn.owner, target)
            if expr.kind == "var" && (vname = expr.name)
              changed = true if mark_local_escaped(fn.id, vname)
              tname = resolve_var_type(var_types, vname, expr.type_name)
              changed = true if mark_referenced_types_shared(tname, "assigned to shared ivar #{fn.owner}##{target}")
            end
          elsif !target.starts_with?('@') && !class_var_or_global?(target)
            changed = true if track_alias_if_shared_ivar(fn, target, expr)
            if expr.kind == "var" && (src = expr.name)
              if src_ivar = @result.shared_ivar_alias?(fn.id, src)
                map = (@result.shared_var_aliases[fn.id] ||= {} of String => String)
                if map[target]? != src_ivar
                  map[target] = src_ivar
                  changed = true
                end
              end
            end
          end
        end

        changed = true if propagate_stmt_aliases(fn, stmt.body, var_types)
        changed = true if propagate_stmt_aliases(fn, stmt.else_body, var_types)
        changed = true if propagate_stmt_aliases(fn, stmt.ensure_body, var_types)
      end
      changed
    end

    private def track_alias_if_shared_ivar(fn : CIR::Function, local_name : String, expr : CIR::Expr) : Bool
      if expr.kind == "ivar" && (iname = expr.name)
        if @result.shared_ivar?(fn.owner, iname)
          map = (@result.shared_var_aliases[fn.id] ||= {} of String => String)
          key = EscapeAnalyzer.ivar_key(fn.owner, iname)
          if map[local_name]? != key
            map[local_name] = key
            return true
          end
        end
      end
      false
    end

    private class BreakState
      property hit : Bool = false
      getter moved : Hash(String, MoveRecord) = {} of String => MoveRecord

      def record(src : Hash(String, MoveRecord)) : Nil
        @hit = true
        src.each { |k, v| @moved[k] ||= v }
      end
    end

    # Linear move / @[Immutable] check across Channel#send and spawn.
    private def check_linear_moves : Nil
      @mod.functions.each do |fn|
        var_types = collect_var_types(fn)
        moved = {} of String => MoveRecord
        reported = Set(Tuple(String, String, Int32, Int32)).new
        walk_moves_stmts(fn, fn.body, var_types, moved, [] of String, reported)
      end
    end

    private def walk_moves_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      moved : Hash(String, MoveRecord),
      active_locks : Array(String),
      reported : Set(Tuple(String, String, Int32, Int32)),
      exiting_moved : Hash(String, MoveRecord)? = nil,
      break_state : BreakState? = nil,
    ) : Bool
      stmts.each do |stmt|
        case stmt.kind
        when "return", "raise"
          if expr = stmt.expr
            walk_moves_expr(fn, expr, var_types, moved, active_locks, reported, exiting_moved, break_state)
          end
          if em = exiting_moved
            moved.each { |k, v| em[k] ||= v }
          end
          return true
        when "break"
          if expr = stmt.expr
            walk_moves_expr(fn, expr, var_types, moved, active_locks, reported, exiting_moved, break_state)
          end
          if em = exiting_moved
            moved.each { |k, v| em[k] ||= v }
          end
          if bs = break_state
            bs.record(moved)
          end
          return true
        when "sync"
          lock = stmt.lock_name || "@lock"
          next_locks = active_locks + [lock]
          return true if walk_moves_stmts(fn, stmt.body, var_types, moved, next_locks, reported, exiting_moved, break_state)
          next
        when "if"
          if cond = stmt.cond
            return true if walk_moves_expr(fn, cond, var_types, moved, active_locks, reported, exiting_moved, break_state)
          end
          then_moved = moved.dup
          else_moved = moved.dup
          then_exits = walk_moves_stmts(fn, stmt.body, var_types, then_moved, active_locks, reported, exiting_moved, break_state)
          else_exits = walk_moves_stmts(fn, stmt.else_body, var_types, else_moved, active_locks, reported, exiting_moved, break_state)
          if then_exits && else_exits
            if em = exiting_moved
              then_moved.each { |k, v| em[k] ||= v }
              else_moved.each { |k, v| em[k] ||= v }
            end
            return true
          elsif then_exits
            if em = exiting_moved
              then_moved.each { |k, v| em[k] ||= v }
            end
            moved.clear
            else_moved.each { |k, v| moved[k] = v }
          elsif else_exits
            if em = exiting_moved
              else_moved.each { |k, v| em[k] ||= v }
            end
            moved.clear
            then_moved.each { |k, v| moved[k] = v }
          else
            then_moved.each { |k, v| moved[k] ||= v }
            else_moved.each { |k, v| moved[k] ||= v }
          end
          next
        when "while"
          if cond = stmt.cond
            return true if walk_moves_expr(fn, cond, var_types, moved, active_locks, reported, exiting_moved, break_state)
          end
          loop_moved = moved.dup
          loop_breaks = BreakState.new
          body_exits = walk_moves_stmts(fn, stmt.body, var_types, loop_moved, active_locks, reported, exiting_moved, loop_breaks)
          # Second pass over loop body catches reuse on subsequent iteration after move
          unless body_exits
            walk_moves_stmts(fn, stmt.body, var_types, loop_moved, active_locks, reported, exiting_moved, loop_breaks)
            loop_moved.each { |k, v| moved[k] ||= v }
          end
          if loop_breaks.hit
            loop_breaks.moved.each { |k, v| moved[k] ||= v }
          end
          next
        when "try_ensure"
          body_exiting = {} of String => MoveRecord
          body_moved = moved.dup
          body_exits = walk_moves_stmts(fn, stmt.body, var_types, body_moved, active_locks, reported, body_exiting, break_state)

          rescue_exiting = {} of String => MoveRecord
          rescue_moved = moved.dup
          rescue_exits = false
          unless stmt.else_body.empty?
            rescue_exits = walk_moves_stmts(fn, stmt.else_body, var_types, rescue_moved, active_locks, reported, rescue_exiting, break_state)
          end

          # ensure always runs, even if body or rescue returned/raised/broke.
          ensure_moved = moved.dup
          body_moved.each { |k, v| ensure_moved[k] ||= v }
          body_exiting.each { |k, v| ensure_moved[k] ||= v }
          rescue_moved.each { |k, v| ensure_moved[k] ||= v }
          rescue_exiting.each { |k, v| ensure_moved[k] ||= v }
          ensure_before = ensure_moved.dup
          ensure_exits = walk_moves_stmts(fn, stmt.ensure_body, var_types, ensure_moved, active_locks, reported, exiting_moved, break_state)

          if em = exiting_moved
            body_exiting.each { |k, v| em[k] ||= v }
            rescue_exiting.each { |k, v| em[k] ||= v }
            ensure_moved.each do |k, v|
              em[k] ||= v unless ensure_before.has_key?(k)
            end
          end

          return true if ensure_exits
          return true if body_exits && (stmt.else_body.empty? || rescue_exits)

          next_moved = {} of String => MoveRecord
          if !body_exits && (stmt.else_body.empty? || rescue_exits)
            body_moved.each { |k, v| next_moved[k] ||= v }
          elsif body_exits && !stmt.else_body.empty? && !rescue_exits
            rescue_moved.each { |k, v| next_moved[k] ||= v }
          else
            body_moved.each { |k, v| next_moved[k] ||= v }
            rescue_moved.each { |k, v| next_moved[k] ||= v }
          end
          ensure_moved.each do |k, v|
            next_moved[k] ||= v unless ensure_before.has_key?(k)
          end
          ensure_before.each_key do |k|
            next_moved.delete(k) unless ensure_moved.has_key?(k)
          end

          moved.clear
          next_moved.each { |k, v| moved[k] = v }
          next
        when "spawn"
          captured = [] of Tuple(String, String, CIR::Span)
          if expr = stmt.expr
            collect_moved_vars_from_expr(fn, expr, var_types, captured)
          end
          collect_moved_vars_from_stmts(fn, stmt.body, var_types, captured)
          record_moves(fn, captured, "spawn", stmt.span, var_types, moved, active_locks, reported)
          next
        when "channel_send"
          if expr = stmt.expr
            captured = [] of Tuple(String, String, CIR::Span)
            collect_moved_vars_from_expr(fn, expr, var_types, captured)
            record_moves(fn, captured, "channel_send", stmt.span, var_types, moved, active_locks, reported)
          end
          next
        when "assign"
          if expr = stmt.expr
            return true if walk_moves_expr(fn, expr, var_types, moved, active_locks, reported, exiting_moved, break_state)
          end
          if target = stmt.target
            if !target.starts_with?('@') && !class_var_or_global?(target)
              # Full reassignment replaces the local binding with a fresh value.
              moved.delete(target)
              if expr = stmt.expr
                record_var_type(var_types, target, expr.type_name)
              end
            elsif target.starts_with?('@')
              check_use_after_move(fn, target, stmt.span, moved, active_locks, reported)
            end
          end
          next
        when "ivar_assign"
          if expr = stmt.expr
            return true if walk_moves_expr(fn, expr, var_types, moved, active_locks, reported, exiting_moved, break_state)
          end
          if target = stmt.target
            check_use_after_move(fn, target, stmt.span, moved, active_locks, reported)
          end
          next
        end

        if cond = stmt.cond
          return true if walk_moves_expr(fn, cond, var_types, moved, active_locks, reported, exiting_moved, break_state)
        end
        if expr = stmt.expr
          return true if walk_moves_expr(fn, expr, var_types, moved, active_locks, reported, exiting_moved, break_state)
        end
        return true if walk_moves_stmts(fn, stmt.body, var_types, moved, active_locks, reported, exiting_moved, break_state)
        return true if walk_moves_stmts(fn, stmt.else_body, var_types, moved, active_locks, reported, exiting_moved, break_state)
        return true if walk_moves_stmts(fn, stmt.ensure_body, var_types, moved, active_locks, reported, exiting_moved, break_state)
      end
      false
    end

    private def walk_moves_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      moved : Hash(String, MoveRecord),
      active_locks : Array(String),
      reported : Set(Tuple(String, String, Int32, Int32)),
      exiting_moved : Hash(String, MoveRecord)? = nil,
      break_state : BreakState? = nil,
    ) : Bool
      if spawn_expr?(expr) || execution_context_spawn_expr?(expr)
        if target = expr.target
          return true if walk_moves_expr(fn, target, var_types, moved, active_locks, reported, exiting_moved, break_state)
        end
        captured = [] of Tuple(String, String, CIR::Span)
        expr.args.each do |arg|
          collect_moved_vars_from_expr(fn, arg, var_types, captured)
        end
        if block = expr.inlined_block
          collect_moved_vars_from_stmts(fn, block, var_types, captured)
        end
        record_moves(fn, captured, "spawn", expr.span, var_types, moved, active_locks, reported)
        return false
      end

      if channel_send_expr?(expr)
        if target = expr.target
          return true if walk_moves_expr(fn, target, var_types, moved, active_locks, reported, exiting_moved, break_state)
        end
        captured = [] of Tuple(String, String, CIR::Span)
        expr.args.each do |arg|
          collect_moved_vars_from_expr(fn, arg, var_types, captured)
        end
        record_moves(fn, captured, "channel_send", expr.span, var_types, moved, active_locks, reported)
        return false
      end

      case expr.kind
      when "var", "ivar"
        if name = expr.name
          check_use_after_move(fn, name, expr.span, moved, active_locks, reported)
        end
        false
      else
        if target = expr.target
          return true if walk_moves_expr(fn, target, var_types, moved, active_locks, reported, exiting_moved, break_state)
        end
        expr.args.each do |arg|
          return true if walk_moves_expr(fn, arg, var_types, moved, active_locks, reported, exiting_moved, break_state)
        end
        if block = expr.inlined_block
          return walk_moves_stmts(fn, block, var_types, moved, active_locks, reported, exiting_moved, break_state)
        end
        false
      end
    end

    THREAD_SAFE_SYNC_BASES = Set{
      "Channel", "Mutex", "Sync::Mutex", "RWLock", "Sync::RWLock",
      "Atomic", "WaitGroup", "Sync::WaitGroup",
    }

    private def sync_safe_transfer_type?(type_name : String) : Bool
      t = type_name.strip
      return false if t.empty? || t == "Unknown"
      EscapeAnalyzer.unwrap_union_members(t).all? do |member|
        next true if member == "Nil" || immutable_type?(member)
        base = EscapeAnalyzer.base_type_name(member)
        THREAD_SAFE_SYNC_BASES.includes?(base) ||
          base.ends_with?("::Channel") ||
          base.ends_with?("::Mutex") ||
          base.ends_with?("::RWLock") ||
          base.ends_with?("::Atomic") ||
          base.ends_with?("::WaitGroup")
      end
    end

    private def record_moves(
      fn : CIR::Function,
      captured : Array(Tuple(String, String, CIR::Span)),
      send_kind : String,
      send_span : CIR::Span,
      var_types : Hash(String, String),
      moved : Hash(String, MoveRecord),
      active_locks : Array(String),
      reported : Set(Tuple(String, String, Int32, Int32)),
    ) : Nil
      seen_in_site = Set(String).new
      captured.each do |name, raw_type, cap_span|
        next if seen_in_site.includes?(name)
        seen_in_site << name

        tname = resolve_var_type(var_types, name, raw_type)
        next if immutable_type?(tname) || sync_safe_transfer_type?(tname)

        # If a previous send/spawn already moved this mutable value, capturing it
        # in a second send/spawn without a lock is also an alias-after-send bug.
        if moved.has_key?(name)
          check_use_after_move(fn, name, cap_span, moved, active_locks, reported)
        else
          moved[name] = MoveRecord.new(
            var_name: name,
            type_name: tname,
            send_kind: send_kind,
            send_span: send_span,
          )
        end
      end
    end

    private def check_use_after_move(
      fn : CIR::Function,
      var_name : String,
      use_span : CIR::Span,
      moved : Hash(String, MoveRecord),
      active_locks : Array(String),
      reported : Set(Tuple(String, String, Int32, Int32)),
    ) : Nil
      rec = moved[var_name]?
      return unless rec
      return if synchronized_for?(fn.owner, var_name, active_locks)

      dedup_key = {var_name, use_span.file, use_span.line, use_span.column}
      return if reported.includes?(dedup_key)
      reported << dedup_key

      origin = rec.send_kind == "spawn" ? "captured in spawn" : "sent via Channel#send"
      msg = "unsynchronized alias of mutable '#{var_name}' (#{rec.type_name}) after #{origin} at #{rec.send_span}; mark type @[Immutable] or guard with a mutex"
      @result.alias_after_send << AliasAfterSendFinding.new(
        var_name: var_name,
        type_name: rec.type_name,
        send_kind: rec.send_kind,
        send_span: rec.send_span,
        use_span: use_span,
        function_id: fn.id,
        message: msg,
      )
    end

    private def synchronized_for?(owner : String, name : String, active_locks : Array(String)) : Bool
      return false if active_locks.empty?
      if name.starts_with?('@')
        if f = find_field(owner, name)
          if guard = f.guarded_by
            return active_locks.includes?(guard)
          end
        end
      end
      true
    end

    private def collect_moved_vars_from_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      captured : Array(Tuple(String, String, CIR::Span)),
    ) : Nil
      stmts.each do |stmt|
        if target = stmt.target
          if target.starts_with?('@')
            tname = find_field(fn.owner, target).try(&.type_name) || stmt.expr.try(&.type_name) || "Unknown"
            captured << {target, tname, stmt.span}
          end
        end
        if cond = stmt.cond
          collect_moved_vars_from_expr(fn, cond, var_types, captured)
        end
        if expr = stmt.expr
          collect_moved_vars_from_expr(fn, expr, var_types, captured)
        end
        collect_moved_vars_from_stmts(fn, stmt.body, var_types, captured)
        collect_moved_vars_from_stmts(fn, stmt.else_body, var_types, captured)
        collect_moved_vars_from_stmts(fn, stmt.ensure_body, var_types, captured)
      end
    end

    private def collect_moved_vars_from_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      captured : Array(Tuple(String, String, CIR::Span)),
    ) : Nil
      case expr.kind
      when "var"
        if name = expr.name
          captured << {name, resolve_var_type(var_types, name, expr.type_name), expr.span}
        end
      when "ivar"
        if name = expr.name
          tname = find_field(fn.owner, name).try(&.type_name) || expr.type_name
          captured << {name, tname, expr.span}
        end
      else
        if target = expr.target
          collect_moved_vars_from_expr(fn, target, var_types, captured)
        end
        expr.args.each do |arg|
          collect_moved_vars_from_expr(fn, arg, var_types, captured)
        end
        if block = expr.inlined_block
          collect_moved_vars_from_stmts(fn, block, var_types, captured)
        end
      end
    end

    private def collect_var_types(fn : CIR::Function) : Hash(String, String)
      types = {} of String => String
      fn.params.each do |p|
        record_var_type(types, p.name, p.type_name)
      end
      if td = lookup_typedef(fn.owner)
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

    private def record_var_type(types : Hash(String, String), name : String, type_name : String) : Nil
      return if type_name.empty? || type_name == "Unknown"
      types[name] ||= type_name
    end

    private def resolve_var_type(var_types : Hash(String, String), name : String, fallback : String) : String
      return fallback if !fallback.empty? && fallback != "Unknown"
      var_types[name]? || fallback
    end

    private def shared_root_name?(name : String) : Bool
      base = EscapeAnalyzer.base_type_name(name)
      @shared_roots.any? do |root|
        base == root || base.ends_with?("::#{root}")
      end
    end

    private def spawn_callee_name?(callee : String) : Bool
      callee == "spawn" || callee.ends_with?("#spawn") || callee.ends_with?(".spawn")
    end

    private def execution_context_name?(name : String) : Bool
      name.includes?("Fiber::ExecutionContext")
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

    private def execution_context_spawn_expr?(expr : CIR::Expr) : Bool
      execution_context_expr?(expr) && expr.name == "spawn"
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

    private def class_var_or_global?(name : String) : Bool
      name.starts_with?("@@") || name.starts_with?('$')
    end

    private def expr_class_var_or_global?(expr : CIR::Expr) : Bool
      return true if expr.kind.in?("cvar", "global")
      if name = expr.name
        return class_var_or_global?(name)
      end
      false
    end

    private def shareable_type?(type_name : String) : Bool
      t = type_name.strip
      return false if t.empty? || t == "Unknown"
      return false if PRIMITIVE_VALUE_TYPES.includes?(t)
      base = EscapeAnalyzer.base_type_name(t)
      return false if PRIMITIVE_VALUE_TYPES.includes?(base)
      return false if GENERIC_CONTAINER_BASES.includes?(base)
      true
    end

    private def mark_referenced_types_shared(type_name : String, reason : String) : Bool
      changed = false
      extract_referenced_types(type_name).each do |ref_t|
        next unless shareable_type?(ref_t)
        if mark_type_shared(ref_t, reason)
          changed = true
        end
      end
      changed
    end

    private def extract_referenced_types(type_name : String) : Array(String)
      results = [] of String
      EscapeAnalyzer.unwrap_union_members(type_name).each do |member|
        next if member.empty? || member == "Unknown" || member == "Nil"
        base = EscapeAnalyzer.base_type_name(member)
        if member.includes?('(') && member.ends_with?(')')
          inner = member[(base.size + 1)...-1]
          EscapeAnalyzer.split_top_level(inner, ',').each do |arg|
            arg_type = base == "NamedTuple" ? arg.split(':', 2).last.strip : arg.strip
            # Skip integer literals in StaticArray(T, N)
            next if arg_type.to_i?
            results.concat(extract_referenced_types(arg_type))
          end
        end
        results << member unless GENERIC_CONTAINER_BASES.includes?(base)
        results << base if @types_by_name.has_key?(base) && base != member
      end
      results.uniq
    end

    private def mark_type_shared(type_name : String, reason : String, is_root : Bool = false) : Bool
      already = @result.type_states[type_name]? == EscapeState::Shared
      @result.type_states[type_name] = EscapeState::Shared
      @result.escape_roots << type_name if is_root
      @result.escape_reasons[type_name] ||= reason
      !already
    end

    private def mark_ivar_shared(owner : String, ivar_name : String, reason : String) : Bool
      key = EscapeAnalyzer.ivar_key(owner, ivar_name)
      already = @result.ivar_states[key]? == EscapeState::Shared
      @result.ivar_states[key] = EscapeState::Shared
      @result.escape_reasons[key] ||= reason
      !already
    end

    private def mark_call_shared(fn_id : String, reason : String) : Bool
      already = @result.call_states[fn_id]? == EscapeState::Shared
      @result.call_states[fn_id] = EscapeState::Shared
      @result.escape_reasons[fn_id] ||= reason
      !already
    end

    private def mark_local_escaped(fn_id : String, var_name : String) : Bool
      set = (@result.escaped_locals[fn_id] ||= Set(String).new)
      if set.includes?(var_name)
        false
      else
        set << var_name
        true
      end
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

    private def extract_callee_owner(callee : String) : String?
      base = callee.split('@', 2).first
      if idx = base.index('#')
        base[0...idx]
      elsif idx = base.rindex('.')
        base[0...idx]
      else
        nil
      end
    end

    private def split_ivar_key(key : String) : Tuple(String, String)
      if idx = key.index('#')
        {key[0...idx], key[(idx + 1)..]}
      else
        {"", key}
      end
    end

    private def lookup_typedef(type_name : String) : CIR::TypeDef?
      @types_by_name[type_name]? || @types_by_name[EscapeAnalyzer.base_type_name(type_name)]?
    end

    private def find_field(owner : String, ivar_name : String) : CIR::Field?
      td = lookup_typedef(owner)
      return nil unless td
      norm = EscapeAnalyzer.normalize_ivar(ivar_name)
      td.fields.find { |f| EscapeAnalyzer.normalize_ivar(f.name) == norm }
    end
  end
end
