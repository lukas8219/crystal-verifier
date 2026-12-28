require "digest/sha256"
require "../cir"
require "./bug_hunter"
require "./execution_context_analyzer"

module CrystalVerifier::Analysis
  # Detects non-primitive references, mutable containers, and Slice/Bytes/Pointer
  # views extracted from lock-guarded instance variables that escape the lock
  # scope (either via post-lock local dereference or via return) while the
  # owning type defines lifecycle-invalidating mutators on that variable.
  class LockEscapeAnalyzer
    RULE_ID = "BUG013"

    INVALIDATING_MUTATORS = Set{
      "close", "delete", "delete_at", "clear", "purge", "truncate",
      "unmap", "release", "shift", "shift?", "pop", "pop?",
      "free", "reset", "destroy", "close_mapping", "unlink",
      "[]=", "delete_if", "reject!", "compact!", "replace",
    }

    # Mutators whose return value is typically `self` or an invalidated handle
    # rather than a borrowed reference into remaining guarded state.
    SELF_RETURNING_MUTATORS = Set{
      "clear", "push", "<<", "unshift", "concat", "replace",
      "delete_if", "reject!", "select!", "compact!", "insert",
      "update", "merge!", "reverse!", "sort!", "uniq!", "map!",
      "[]=", "close", "purge", "truncate", "unmap", "release",
      "free", "reset", "destroy", "close_mapping", "unlink",
    }

    # Mutators that remove and transfer ownership of an element out of a
    # collection; still flagged if returning a raw Slice/Bytes/Pointer view.
    OWNERSHIP_TRANSFER_MUTATORS = Set{
      "shift", "shift?", "pop", "pop?", "delete", "delete_at",
    }

    SYNC_CALL_NAMES = Set{
      "synchronize", "read", "write", "lock", "replace", "shared",
    }

    ITER_MUTATOR_METHODS = Set{
      "each", "each_value", "each_key", "reverse_each", "each_with_index",
    }

    COPY_METHODS = Set{
      "dup", "clone", "to_a", "to_h", "to_s",
      "to_i", "to_i8", "to_i16", "to_i32", "to_i64", "to_i128",
      "to_i!", "to_i8!", "to_i16!", "to_i32!", "to_i64!", "to_i128!",
      "to_u", "to_u8", "to_u16", "to_u32", "to_u64", "to_u128",
      "to_u!", "to_u8!", "to_u16!", "to_u32!", "to_u64!", "to_u128!",
      "to_f", "to_f32", "to_f64",
      "to_f!", "to_f32!", "to_f64!",
    }

    SAFE_CHECK_METHODS = Set{
      "nil?", "is_a?", "responds_to?", "object_id", "same?",
    }

    TRIVIAL_ARG_CONSUMERS = Set{
      "nil?", "is_a?", "responds_to?", "object_id", "same?", "==", "!=", "===",
    }

    IMMUTABLE_TYPES = Set{
      "Int8", "Int16", "Int32", "Int64", "Int128",
      "UInt8", "UInt16", "UInt32", "UInt64", "UInt128",
      "Float32", "Float64", "Bool", "Char", "Symbol",
      "Nil", "Void", "String",
      "Time", "Time::Span", "Time::Instant", "Time::Location",
      "UUID", "URI", "Path", "Regex", "NoReturn", "Unknown",
    }

    SYNC_PRIMITIVE_BASES = Set{
      "Mutex", "Sync::Mutex", "Sync::RWLock", "RWLock",
      "Channel", "Atomic", "WaitGroup", "ConditionVariable",
      "Sync::Exclusive", "Sync::Shared",
    }

    VIEW_TYPE_BASES = Set{
      "Slice", "Bytes", "Pointer",
    }

    private record SourceInfo,
      ivar_name : String,
      lock_name : String,
      type_name : String,
      span : CIR::Span

    private record EscapedLocal,
      var_name : String,
      source : SourceInfo

    def initialize(
      @mod : CIR::Module,
      @exec_ctx : ExecutionContextResult? = nil,
      @repo : String = "",
      @commit : String = "",
      @root_dir : String? = nil,
      @library_mode : Bool = false,
      @include_deps : Bool = false,
      @cluster : Bool = false,
    )
      @types_by_name = {} of String => CIR::TypeDef
      @enum_types = Set(String).new
      @invalidated_ivars = Set(Tuple(String, String)).new
      @invalidated_lock_ivars = Set(Tuple(String, String, String)).new
      @lock_mutator_names = {} of Tuple(String, String) => Set(String)
      @emitted_keys = Set(Tuple(String, String, String)).new
      @raw = [] of BugFinding

      @mod.types.each do |td|
        @types_by_name[td.name] = td
        @enum_types << td.name if td.kind == CIR::TypeKind::Enum
      end
    end

    def analyze : Array(BugFinding)
      @raw.clear
      @invalidated_ivars.clear
      @invalidated_lock_ivars.clear
      @lock_mutator_names.clear
      @emitted_keys.clear

      exec_ctx = @exec_ctx || ExecutionContextAnalyzer.new(@mod).analyze
      collect_invalidating_mutators

      @mod.functions.each do |fn|
        next if fn.owner.empty?
        next if fn.id == "<main>" || fn.is_main == true
        next if fn.name == "initialize"
        next if skip_file?(fn.span.file)
        if !@library_mode && exec_ctx.has_closed_world_main && !exec_ctx.live_fns.includes?(fn.id)
          next
        end

        outer_locals = Set(String).new
        fn.params.each { |p| outer_locals << p.name }
        escaped_locals = {} of String => EscapedLocal
        can_return_value = fn.return_type != "Nil" && fn.return_type != "Void"

        scan_stmts(
          fn: fn,
          stmts: fn.body,
          outer_locals: outer_locals,
          escaped_locals: escaped_locals,
          active_lock: nil,
          is_tail: can_return_value,
        )
      end

      findings = @cluster ? cluster(@raw) : @raw.dup
      findings.sort_by! { |f| {severity_rank(f.severity), f.rule_id, f.file, f.line, f.state_root} }
      findings
    end

    # Pass 1: discover per-class `{lock_name, ivar_name}` and `{owner, ivar_name}`
    # pairs that have at least one lifecycle-invalidating mutator.
    private def collect_invalidating_mutators : Nil
      @mod.functions.each do |fn|
        next if fn.owner.empty?
        next if fn.id == "<main>" || fn.is_main == true
        next if fn.name == "initialize"
        next if skip_file?(fn.span.file)
        scan_mutators_stmts(fn.owner, fn.body, active_lock: nil)
      end
    end

    private def scan_mutators_stmts(owner : String, stmts : Array(CIR::Stmt), active_lock : String?) : Nil
      stmts.each do |s|
        case s.kind
        when "sync"
          lock = normalize_lock_name(s.lock_name || "@lock")
          scan_mutators_stmts(owner, s.body, lock)
        when "spawn"
          scan_mutators_expr(owner, s.expr.not_nil!, active_lock) if s.expr
          scan_mutators_stmts(owner, s.body, active_lock: nil)
        when "if"
          scan_mutators_expr(owner, s.cond.not_nil!, active_lock) if s.cond
          scan_mutators_stmts(owner, s.body, active_lock)
          scan_mutators_stmts(owner, s.else_body, active_lock)
        when "while"
          scan_mutators_expr(owner, s.cond.not_nil!, active_lock) if s.cond
          scan_mutators_stmts(owner, s.body, active_lock)
        when "try_ensure"
          scan_mutators_stmts(owner, s.body, active_lock)
          scan_mutators_stmts(owner, s.else_body, active_lock)
          scan_mutators_stmts(owner, s.ensure_body, active_lock)
        else
          scan_mutators_expr(owner, s.expr.not_nil!, active_lock) if s.expr
        end
      end
    end

    private def scan_mutators_expr(owner : String, expr : CIR::Expr, active_lock : String?) : Nil
      if sync_stmt = extract_sync_stmt(expr)
        lock = normalize_lock_name(sync_stmt.lock_name || expr.target.try(&.name) || "@lock")
        scan_mutators_expr(owner, expr.target.not_nil!, active_lock) if expr.target
        expr.args.each { |a| scan_mutators_expr(owner, a, active_lock) }
        scan_mutators_stmts(owner, sync_stmt.body, lock)
        return
      end

      if expr.kind == "call"
        call_name = expr.name || ""
        if INVALIDATING_MUTATORS.includes?(call_name)
          if ivar = extract_root_ivar(expr.target)
            record_mutator(owner, active_lock, ivar, call_name)
          end
        elsif call_name == "try"
          if (ivar = extract_root_ivar(expr.target)) && (blk = expr.inlined_block)
            scan_try_mutators(owner, active_lock, ivar, blk)
          end
        elsif ITER_MUTATOR_METHODS.includes?(call_name)
          if (ivar = extract_root_ivar(expr.target)) && (blk = expr.inlined_block)
            scan_try_mutators(owner, active_lock, ivar, blk)
          end
        end
      end

      scan_mutators_expr(owner, expr.target.not_nil!, active_lock) if expr.target
      expr.args.each { |a| scan_mutators_expr(owner, a, active_lock) }
      if blk = expr.inlined_block
        scan_mutators_stmts(owner, blk, active_lock)
      end
    end

    private def scan_try_mutators(owner : String, active_lock : String?, ivar : String, stmts : Array(CIR::Stmt)) : Nil
      stmts.each do |s|
        if e = s.expr
          scan_try_mutators_expr(owner, active_lock, ivar, e)
        end
        scan_try_mutators(owner, active_lock, ivar, s.body) unless s.body.empty?
        scan_try_mutators(owner, active_lock, ivar, s.else_body) unless s.else_body.empty?
        scan_try_mutators(owner, active_lock, ivar, s.ensure_body) unless s.ensure_body.empty?
      end
    end

    private def scan_try_mutators_expr(owner : String, active_lock : String?, ivar : String, expr : CIR::Expr) : Nil
      if expr.kind == "call"
        call_name = expr.name || ""
        if INVALIDATING_MUTATORS.includes?(call_name)
          if blk_arg_target?(expr.target)
            record_mutator(owner, active_lock, ivar, call_name)
          end
        end
      end
      scan_try_mutators_expr(owner, active_lock, ivar, expr.target.not_nil!) if expr.target
      expr.args.each { |a| scan_try_mutators_expr(owner, active_lock, ivar, a) }
    end

    private def record_mutator(owner : String, active_lock : String?, ivar : String, call_name : String) : Nil
      @invalidated_ivars << {owner, ivar}
      if lock = active_lock
        @invalidated_lock_ivars << {owner, lock, ivar}
      end
      (@lock_mutator_names[{owner, ivar}] ||= Set(String).new) << call_name
    end

    private def has_invalidating_mutator?(owner : String, ivar : String) : Bool
      @invalidated_ivars.includes?({owner, ivar})
    end

    # Pass 2: walk method bodies tracking outer locals, sync extractions,
    # post-lock dereferences (Case A), and direct return escapes (Case B).
    private def scan_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      outer_locals : Set(String),
      escaped_locals : Hash(String, EscapedLocal),
      active_lock : String?,
      is_tail : Bool,
    ) : Nil
      stmts.each_with_index do |s, idx|
        stmt_is_tail = is_tail && (idx == stmts.size - 1)
        case s.kind
        when "sync"
          lock = normalize_lock_name(s.lock_name || "@lock")
          pending_outer = {} of String => SourceInfo
          local_sources = {} of String => SourceInfo
          sync_tail_is_return = stmt_is_tail && active_lock.nil?
          sync_returns = scan_sync_body(
            fn: fn,
            stmts: s.body,
            lock: lock,
            outer_locals: outer_locals,
            local_sources: local_sources,
            pending_outer: pending_outer,
            collect_tail: sync_tail_is_return,
            in_nested_sync: !active_lock.nil?,
          )
          if active_lock.nil?
            pending_outer.each do |var_name, src|
              escaped_locals[var_name] = EscapedLocal.new(var_name, src)
            end
            if stmt_is_tail
              sync_returns.each do |src|
                emit_return_escape(fn, src)
              end
            end
          end
        when "assign"
          target = s.target
          if rhs = s.expr
            if sync_stmt = extract_sync_stmt(rhs)
              lock = normalize_lock_name(sync_stmt.lock_name || rhs.target.try(&.name) || "@lock")
              pending_outer = {} of String => SourceInfo
              local_sources = {} of String => SourceInfo
              sync_sources = scan_sync_body(
                fn: fn,
                stmts: sync_stmt.body,
                lock: lock,
                outer_locals: outer_locals,
                local_sources: local_sources,
                pending_outer: pending_outer,
                collect_tail: active_lock.nil?,
                in_nested_sync: !active_lock.nil?,
              )
              if active_lock.nil?
                pending_outer.each do |var_name, src|
                  escaped_locals[var_name] = EscapedLocal.new(var_name, src)
                end
                if target
                  outer_locals << target
                  if src = sync_sources.first?
                    escaped_locals[target] = EscapedLocal.new(target, src)
                    if stmt_is_tail
                      emit_return_escape(fn, src)
                    end
                  else
                    escaped_locals.delete(target)
                  end
                end
              end
            else
              check_expr_uses(fn, rhs, escaped_locals)
              if target
                outer_locals << target
                if rhs.kind == "var" && (aliased = escaped_locals[rhs.name || ""]?)
                  escaped_locals[target] = EscapedLocal.new(target, aliased.source)
                else
                  escaped_locals.delete(target)
                end
                if stmt_is_tail && (esc = escaped_locals[target]?)
                  emit_return_escape(fn, esc.source)
                end
              end
            end
          elsif target
            outer_locals << target
            escaped_locals.delete(target)
          end
        when "ivar_assign"
          if rhs = s.expr
            if sync_stmt = extract_sync_stmt(rhs)
              lock = normalize_lock_name(sync_stmt.lock_name || rhs.target.try(&.name) || "@lock")
              pending_outer = {} of String => SourceInfo
              local_sources = {} of String => SourceInfo
              sync_sources = scan_sync_body(
                fn: fn,
                stmts: sync_stmt.body,
                lock: lock,
                outer_locals: outer_locals,
                local_sources: local_sources,
                pending_outer: pending_outer,
                collect_tail: active_lock.nil?,
                in_nested_sync: !active_lock.nil?,
              )
              if active_lock.nil?
                pending_outer.each do |var_name, src|
                  escaped_locals[var_name] = EscapedLocal.new(var_name, src)
                end
                if stmt_is_tail
                  sync_sources.each { |src| emit_return_escape(fn, src) }
                end
              end
            else
              check_expr_uses(fn, rhs, escaped_locals)
            end
          end
        when "return"
          if ret_expr = s.expr
            if sync_stmt = extract_sync_stmt(ret_expr)
              lock = normalize_lock_name(sync_stmt.lock_name || ret_expr.target.try(&.name) || "@lock")
              pending_outer = {} of String => SourceInfo
              local_sources = {} of String => SourceInfo
              sync_sources = scan_sync_body(
                fn: fn,
                stmts: sync_stmt.body,
                lock: lock,
                outer_locals: outer_locals,
                local_sources: local_sources,
                pending_outer: pending_outer,
                collect_tail: true,
                in_nested_sync: !active_lock.nil?,
              )
              sync_sources.each do |src|
                emit_return_escape(fn, src)
              end
            else
              check_expr_uses(fn, ret_expr, escaped_locals)
              if esc = escaped_local_for_return(ret_expr, escaped_locals)
                emit_return_escape(fn, esc.source)
              end
            end
          end
        when "if"
          then_escaped = escaped_locals.dup
          else_escaped = escaped_locals.dup
          if cond = s.cond
            if bind = check_cond_sync_binding(fn, cond, outer_locals, escaped_locals, active_lock)
              then_escaped[bind.var_name] = bind
            else
              check_expr_uses(fn, cond, escaped_locals)
            end
          end
          scan_stmts(fn, s.body, outer_locals.dup, then_escaped, active_lock, stmt_is_tail)
          scan_stmts(fn, s.else_body, outer_locals.dup, else_escaped, active_lock, stmt_is_tail)
          # Propagate any newly assigned escaped locals from branches conservatively.
          then_escaped.each { |k, v| escaped_locals[k] ||= v }
          else_escaped.each { |k, v| escaped_locals[k] ||= v }
        when "while"
          if cond = s.cond
            check_expr_uses(fn, cond, escaped_locals)
          end
          scan_stmts(fn, s.body, outer_locals.dup, escaped_locals.dup, active_lock, is_tail: false)
        when "spawn"
          if e = s.expr
            check_expr_uses(fn, e, escaped_locals)
          end
          scan_stmts(fn, s.body, outer_locals.dup, escaped_locals.dup, active_lock: nil, is_tail: false)
        when "try_ensure"
          scan_stmts(fn, s.body, outer_locals.dup, escaped_locals, active_lock, stmt_is_tail)
          scan_stmts(fn, s.else_body, outer_locals.dup, escaped_locals.dup, active_lock, stmt_is_tail)
          scan_stmts(fn, s.ensure_body, outer_locals.dup, escaped_locals.dup, active_lock, is_tail: false)
        when "expr"
          if e = s.expr
            if sync_stmt = extract_sync_stmt(e)
              lock = normalize_lock_name(sync_stmt.lock_name || e.target.try(&.name) || "@lock")
              pending_outer = {} of String => SourceInfo
              local_sources = {} of String => SourceInfo
              sync_sources = scan_sync_body(
                fn: fn,
                stmts: sync_stmt.body,
                lock: lock,
                outer_locals: outer_locals,
                local_sources: local_sources,
                pending_outer: pending_outer,
                collect_tail: stmt_is_tail && active_lock.nil?,
                in_nested_sync: !active_lock.nil?,
              )
              if active_lock.nil?
                pending_outer.each do |var_name, src|
                  escaped_locals[var_name] = EscapedLocal.new(var_name, src)
                end
                if stmt_is_tail
                  sync_sources.each { |src| emit_return_escape(fn, src) }
                end
              end
            else
              check_expr_uses(fn, e, escaped_locals)
              if stmt_is_tail && (esc = escaped_local_for_return(e, escaped_locals))
                emit_return_escape(fn, esc.source)
              end
            end
          end
        else
          if e = s.expr
            check_expr_uses(fn, e, escaped_locals)
          end
        end
      end
    end

    # Walks the body of a `sync` block, collecting:
    # - `pending_outer`: outer locals assigned a guarded, uncopied, non-primitive source
    # - returned `Array(SourceInfo)`: tail expressions (when `collect_tail` is true)
    # Also emits Case B findings immediately for explicit `return` statements inside `sync`.
    private def scan_sync_body(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      lock : String,
      outer_locals : Set(String),
      local_sources : Hash(String, SourceInfo),
      pending_outer : Hash(String, SourceInfo),
      collect_tail : Bool,
      in_nested_sync : Bool,
    ) : Array(SourceInfo)
      tail_sources = [] of SourceInfo
      stmts.each_with_index do |s, idx|
        is_last = idx == stmts.size - 1
        case s.kind
        when "assign"
          target = s.target
          if target && (rhs = s.expr)
            if src = extract_guarded_source(fn.owner, rhs, lock, local_sources)
              local_sources[target] = src
              if outer_locals.includes?(target)
                pending_outer[target] = src
              end
              tail_sources << src if collect_tail && is_last
            else
              local_sources.delete(target)
              pending_outer.delete(target) if outer_locals.includes?(target)
            end
          elsif target
            local_sources.delete(target)
            pending_outer.delete(target) if outer_locals.includes?(target)
          end
        when "return"
          if !in_nested_sync && (ret_expr = s.expr)
            sources = collect_expr_sources(fn.owner, ret_expr, lock, local_sources)
            sources.each { |src| emit_return_escape(fn, src) }
          end
        when "if"
          then_locals = local_sources.dup
          else_locals = local_sources.dup
          then_tail = scan_sync_body(fn, s.body, lock, outer_locals, then_locals, pending_outer, collect_tail && is_last, in_nested_sync)
          else_tail = scan_sync_body(fn, s.else_body, lock, outer_locals, else_locals, pending_outer, collect_tail && is_last, in_nested_sync)
          then_locals.each { |k, v| local_sources[k] ||= v }
          else_locals.each { |k, v| local_sources[k] ||= v }
          if collect_tail && is_last
            tail_sources.concat(then_tail)
            tail_sources.concat(else_tail)
          end
        when "while"
          scan_sync_body(fn, s.body, lock, outer_locals, local_sources.dup, pending_outer, collect_tail: false, in_nested_sync: in_nested_sync)
        when "try_ensure"
          body_tail = scan_sync_body(fn, s.body, lock, outer_locals, local_sources, pending_outer, collect_tail && is_last, in_nested_sync)
          else_tail = scan_sync_body(fn, s.else_body, lock, outer_locals, local_sources.dup, pending_outer, collect_tail && is_last, in_nested_sync)
          scan_sync_body(fn, s.ensure_body, lock, outer_locals, local_sources.dup, pending_outer, collect_tail: false, in_nested_sync: in_nested_sync)
          if collect_tail && is_last
            tail_sources.concat(body_tail)
            tail_sources.concat(else_tail)
          end
        when "sync"
          nested_lock = normalize_lock_name(s.lock_name || lock)
          nested_tail = scan_sync_body(fn, s.body, nested_lock, outer_locals, local_sources, pending_outer, collect_tail && is_last, in_nested_sync: true)
          tail_sources.concat(nested_tail) if collect_tail && is_last
        when "expr"
          if e = s.expr
            if collect_tail && is_last
              tail_sources.concat(collect_expr_sources(fn.owner, e, lock, local_sources))
            end
          end
        end
      end
      tail_sources
    end

    private def check_cond_sync_binding(
      fn : CIR::Function,
      cond : CIR::Expr,
      outer_locals : Set(String),
      escaped_locals : Hash(String, EscapedLocal),
      active_lock : String?,
    ) : EscapedLocal?
      if cond.kind == "assign_expr" && (var_name = cond.name) && (rhs = cond.args[0]?)
        if sync_stmt = extract_sync_stmt(rhs)
          lock = normalize_lock_name(sync_stmt.lock_name || rhs.target.try(&.name) || "@lock")
          pending_outer = {} of String => SourceInfo
          local_sources = {} of String => SourceInfo
          sync_sources = scan_sync_body(
            fn: fn,
            stmts: sync_stmt.body,
            lock: lock,
            outer_locals: outer_locals,
            local_sources: local_sources,
            pending_outer: pending_outer,
            collect_tail: active_lock.nil?,
            in_nested_sync: !active_lock.nil?,
          )
          if active_lock.nil?
            outer_locals << var_name
            pending_outer.each { |k, v| escaped_locals[k] = EscapedLocal.new(k, v) }
            if src = sync_sources.first?
              return EscapedLocal.new(var_name, src)
            end
          end
        end
      elsif cond.kind == "block" && (blk = cond.inlined_block) && !blk.empty?
        first = blk.first
        if first.kind == "assign" && (var_name = first.target) && (rhs = first.expr)
          if sync_stmt = extract_sync_stmt(rhs)
            lock = normalize_lock_name(sync_stmt.lock_name || rhs.target.try(&.name) || "@lock")
            pending_outer = {} of String => SourceInfo
            local_sources = {} of String => SourceInfo
            sync_sources = scan_sync_body(
              fn: fn,
              stmts: sync_stmt.body,
              lock: lock,
              outer_locals: outer_locals,
              local_sources: local_sources,
              pending_outer: pending_outer,
              collect_tail: active_lock.nil?,
              in_nested_sync: !active_lock.nil?,
            )
            if active_lock.nil?
              outer_locals << var_name
              pending_outer.each { |k, v| escaped_locals[k] = EscapedLocal.new(k, v) }
              if src = sync_sources.first?
                return EscapedLocal.new(var_name, src)
              end
            end
          end
        end
      end
      nil
    end

    private def collect_expr_sources(
      owner : String,
      expr : CIR::Expr,
      lock : String,
      local_sources : Hash(String, SourceInfo),
    ) : Array(SourceInfo)
      if expr.kind == "if"
        result = [] of SourceInfo
        expr.args.each_with_index do |arg, idx|
          next if idx == 0 # condition
          result.concat(collect_expr_sources(owner, arg, lock, local_sources))
        end
        return result
      end
      if expr.kind == "block" && (blk = expr.inlined_block)
        dummy_outer = Set(String).new
        dummy_pending = {} of String => SourceInfo
        dummy_fn_owner = owner
        return collect_block_tail_sources(dummy_fn_owner, blk, lock, local_sources, dummy_outer, dummy_pending)
      end
      if src = extract_guarded_source(owner, expr, lock, local_sources)
        return [src]
      end
      [] of SourceInfo
    end

    private def collect_block_tail_sources(
      owner : String,
      stmts : Array(CIR::Stmt),
      lock : String,
      local_sources : Hash(String, SourceInfo),
      outer_locals : Set(String),
      pending_outer : Hash(String, SourceInfo),
    ) : Array(SourceInfo)
      return [] of SourceInfo if stmts.empty?
      last = stmts.last
      case last.kind
      when "expr", "return"
        if e = last.expr
          return collect_expr_sources(owner, e, lock, local_sources)
        end
      when "if"
        result = [] of SourceInfo
        result.concat(collect_block_tail_sources(owner, last.body, lock, local_sources, outer_locals, pending_outer))
        result.concat(collect_block_tail_sources(owner, last.else_body, lock, local_sources, outer_locals, pending_outer))
        return result
      end
      [] of SourceInfo
    end

    private def extract_guarded_source(
      owner : String,
      expr : CIR::Expr,
      lock : String,
      local_sources : Hash(String, SourceInfo),
    ) : SourceInfo?
      return nil if excluded_type?(expr.type_name)

      case expr.kind
      when "var"
        if name = expr.name
          return local_sources[name]?
        end
        nil
      when "ivar"
        if ivar = expr.name
          return nil unless has_invalidating_mutator?(owner, ivar)
          return SourceInfo.new(ivar_name: ivar, lock_name: lock, type_name: expr.type_name, span: expr.span)
        end
        nil
      when "assign_expr"
        if rhs = expr.args[0]?
          return extract_guarded_source(owner, rhs, lock, local_sources)
        end
        nil
      when "prim"
        case expr.op
        when CIR::PrimOp::ArrayIndexSignedChecked,
             CIR::PrimOp::SliceIndexChecked,
             CIR::PrimOp::NotNilChecked,
             CIR::PrimOp::UnionDowncastChecked,
             CIR::PrimOp::UnionDowncastNilable
          if base = expr.args[0]?
            if src = extract_guarded_source_base(owner, base, lock, local_sources)
              return SourceInfo.new(ivar_name: src.ivar_name, lock_name: lock, type_name: expr.type_name, span: expr.span)
            end
          end
        end
        nil
      when "call"
        call_name = expr.name || ""
        return nil if COPY_METHODS.includes?(call_name)
        if call_name.in?("keys", "values") && (t = expr.target)
          tname = t.type_name.lstrip(':')
          return nil if tname.starts_with?("Hash(")
        end
        return nil if SAFE_CHECK_METHODS.includes?(call_name)
        return nil if SELF_RETURNING_MUTATORS.includes?(call_name)
        if OWNERSHIP_TRANSFER_MUTATORS.includes?(call_name) && !view_type?(expr.type_name)
          return nil
        end

        if call_name == "try"
          if blk = expr.inlined_block
            return nil if try_block_copies_arg?(blk)
          end
          if target = expr.target
            if src = extract_guarded_source_base(owner, target, lock, local_sources)
              return SourceInfo.new(ivar_name: src.ivar_name, lock_name: lock, type_name: expr.type_name, span: expr.span)
            end
          end
          return nil
        end

        if target = expr.target
          if src = extract_guarded_source_base(owner, target, lock, local_sources)
            return SourceInfo.new(ivar_name: src.ivar_name, lock_name: lock, type_name: expr.type_name, span: expr.span)
          end
        end
        nil
      else
        nil
      end
    end

    # Resolves the root guarded `@ivar` or in-lock local without requiring
    # intermediate containers (e.g. `@store` in `@store.first?`) to be tested
    # against the leaf expression's copy/return rules.
    private def extract_guarded_source_base(
      owner : String,
      expr : CIR::Expr,
      lock : String,
      local_sources : Hash(String, SourceInfo),
    ) : SourceInfo?
      case expr.kind
      when "ivar"
        if ivar = expr.name
          return nil unless has_invalidating_mutator?(owner, ivar)
          return SourceInfo.new(ivar_name: ivar, lock_name: lock, type_name: expr.type_name, span: expr.span)
        end
        nil
      when "var"
        if name = expr.name
          return local_sources[name]?
        end
        nil
      when "prim"
        case expr.op
        when CIR::PrimOp::ArrayIndexSignedChecked,
             CIR::PrimOp::SliceIndexChecked,
             CIR::PrimOp::NotNilChecked,
             CIR::PrimOp::UnionDowncastChecked,
             CIR::PrimOp::UnionDowncastNilable
          if base = expr.args[0]?
            return extract_guarded_source_base(owner, base, lock, local_sources)
          end
        end
        nil
      when "call"
        call_name = expr.name || ""
        return nil if COPY_METHODS.includes?(call_name)
        if target = expr.target
          return extract_guarded_source_base(owner, target, lock, local_sources)
        end
        nil
      else
        nil
      end
    end

    private def try_block_copies_arg?(stmts : Array(CIR::Stmt)) : Bool
      return false if stmts.empty?
      last = stmts.last
      if e = last.expr
        if e.kind == "call" && COPY_METHODS.includes?(e.name || "") && blk_arg_target?(e.target)
          return true
        end
      end
      false
    end

    # Scans an expression executed after a `sync` block exits for dereferences
    # or non-trivial calls involving any escaped local variable.
    private def check_expr_uses(
      fn : CIR::Function,
      expr : CIR::Expr,
      escaped_locals : Hash(String, EscapedLocal),
    ) : Nil
      return if escaped_locals.empty?

      case expr.kind
      when "call"
        call_name = expr.name || ""
        if target = expr.target
          if target_var = unwrapped_var_name(target)
            if esc = escaped_locals[target_var]?
              if call_name == "try"
                if blk = expr.inlined_block
                  unless try_block_only_safe_checks?(blk)
                    emit_local_escape(fn, esc, expr.span, "try(&.#{try_block_call_label(blk)})")
                  end
                end
              elsif !SAFE_CHECK_METHODS.includes?(call_name) && !safe_nil_comparison_call?(expr)
                emit_local_escape(fn, esc, expr.span, "#{target_var}.#{call_name}")
              end
            end
          else
            check_expr_uses(fn, target, escaped_locals)
          end
        end

        unless TRIVIAL_ARG_CONSUMERS.includes?(call_name)
          expr.args.each do |arg|
            if arg_var = unwrapped_var_name(arg)
              if esc = escaped_locals[arg_var]?
                emit_local_escape(fn, esc, expr.span, "#{call_name}(#{arg_var})")
              end
            else
              check_expr_uses(fn, arg, escaped_locals)
            end
          end
        end

        if blk = expr.inlined_block
          blk.each do |s|
            check_expr_uses(fn, s.expr.not_nil!, escaped_locals) if s.expr
          end
        end
      when "prim"
        case expr.op
        when CIR::PrimOp::ArrayIndexSignedChecked, CIR::PrimOp::SliceIndexChecked
          if (base = expr.args[0]?) && (var_name = unwrapped_var_name(base))
            if esc = escaped_locals[var_name]?
              emit_local_escape(fn, esc, expr.span, "#{var_name}[]")
            end
          end
          expr.args.each { |a| check_expr_uses(fn, a, escaped_locals) }
        when CIR::PrimOp::Eq, CIR::PrimOp::Neq, CIR::PrimOp::BoolNot
          # Pure equality/nil/truthiness checks do not dereference the value.
          expr.args.each do |a|
            next if a.kind == "var" || a.kind == "lit_nil"
            check_expr_uses(fn, a, escaped_locals)
          end
        else
          expr.args.each { |a| check_expr_uses(fn, a, escaped_locals) }
        end
      else
        check_expr_uses(fn, expr.target.not_nil!, escaped_locals) if expr.target
        expr.args.each { |a| check_expr_uses(fn, a, escaped_locals) }
        if blk = expr.inlined_block
          blk.each do |s|
            check_expr_uses(fn, s.expr.not_nil!, escaped_locals) if s.expr
          end
        end
      end
    end

    private def unwrapped_var_name(expr : CIR::Expr) : String?
      case expr.kind
      when "var"
        expr.name
      when "prim"
        case expr.op
        when CIR::PrimOp::NotNilChecked,
             CIR::PrimOp::UnionDowncastChecked,
             CIR::PrimOp::UnionDowncastNilable
          expr.args[0]?.try { |a| unwrapped_var_name(a) }
        else
          nil
        end
      when "call"
        if expr.name == "not_nil!" && (t = expr.target)
          unwrapped_var_name(t)
        else
          nil
        end
      else
        nil
      end
    end

    private def escaped_local_for_return(expr : CIR::Expr, escaped_locals : Hash(String, EscapedLocal)) : EscapedLocal?
      if var_name = unwrapped_var_name(expr)
        return escaped_locals[var_name]?
      end
      nil
    end

    private def safe_nil_comparison_call?(expr : CIR::Expr) : Bool
      name = expr.name || ""
      return false unless name == "==" || name == "!=" || name == "==="
      return true if expr.args.size == 1 && expr.args[0].kind == "lit_nil"
      false
    end

    private def try_block_only_safe_checks?(stmts : Array(CIR::Stmt)) : Bool
      return true if stmts.empty?
      stmts.all? do |s|
        if e = s.expr
          if e.kind == "call" && blk_arg_target?(e.target)
            SAFE_CHECK_METHODS.includes?(e.name || "")
          else
            true
          end
        else
          true
        end
      end
    end

    private def try_block_call_label(stmts : Array(CIR::Stmt)) : String
      stmts.each do |s|
        if (e = s.expr) && e.kind == "call" && (name = e.name)
          return name
        end
      end
      "call"
    end

    private def extract_sync_stmt(expr : CIR::Expr) : CIR::Stmt?
      return nil unless expr.kind == "call"
      return nil unless SYNC_CALL_NAMES.includes?(expr.name || "")
      if blk = expr.inlined_block
        return blk.first if blk.size == 1 && blk.first.kind == "sync"
      end
      nil
    end

    private def extract_root_ivar(expr : CIR::Expr?) : String?
      return nil unless expr
      case expr.kind
      when "ivar"
        expr.name
      when "prim"
        case expr.op
        when CIR::PrimOp::ArrayIndexSignedChecked,
             CIR::PrimOp::SliceIndexChecked,
             CIR::PrimOp::NotNilChecked,
             CIR::PrimOp::UnionDowncastChecked,
             CIR::PrimOp::UnionDowncastNilable
          extract_root_ivar(expr.args[0]?)
        else
          nil
        end
      when "call"
        extract_root_ivar(expr.target)
      else
        nil
      end
    end

    private def blk_arg_target?(expr : CIR::Expr?) : Bool
      return false unless expr
      expr.kind == "var" && (expr.name || "").starts_with?("__arg")
    end

    private def normalize_lock_name(name : String) : String
      name.starts_with?("self.") ? name[5..] : name
    end

    private def emit_local_escape(
      fn : CIR::Function,
      esc : EscapedLocal,
      use_span : CIR::Span,
      use_desc : String,
    ) : Nil
      src = esc.source
      key = {fn.id, esc.var_name, src.ivar_name}
      return if @emitted_keys.includes?(key)
      @emitted_keys << key

      severity = view_type?(src.type_name) ? "high" : "medium"
      state_root = "#{fn.owner}##{src.ivar_name}"
      mutators = (@lock_mutator_names[{fn.owner, src.ivar_name}]? || Set(String).new).to_a.sort.join(", ")
      kind_label = severity == "high" ? "slice/pointer view" : "reference"
      file = normalize_file(src.span.file.empty? ? fn.span.file : src.span.file)
      fp = Digest::SHA256.hexdigest("#{RULE_ID}|#{state_root}|#{fn.name}")

      @raw << BugFinding.new(
        repo: @repo,
        commit: @commit,
        fingerprint: fp,
        rule_id: RULE_ID,
        severity: severity,
        category: "lock_escape",
        state_root: state_root,
        file: file,
        line: src.span.line,
        method: fn.name,
        message: "Non-primitive #{kind_label} `#{src.type_name}` extracted from `#{src.ivar_name}` under `#{src.lock_name}` escapes into local `#{esc.var_name}` and is used after the lock exits (`#{use_desc}` at line #{use_span.line}); `#{fn.owner}` mutates `#{src.ivar_name}` via #{mutators}.",
        suggested_fix: "Copy the needed value inside `#{src.lock_name}` (e.g. `.dup`, `.clone`, or extract immutable fields), or perform `#{use_desc}` while holding `#{src.lock_name}`.",
      )
    end

    private def emit_return_escape(fn : CIR::Function, src : SourceInfo) : Nil
      key = {fn.id, "<return>", src.ivar_name}
      return if @emitted_keys.includes?(key)
      @emitted_keys << key

      severity = view_type?(src.type_name) ? "high" : "medium"
      state_root = "#{fn.owner}##{src.ivar_name}"
      mutators = (@lock_mutator_names[{fn.owner, src.ivar_name}]? || Set(String).new).to_a.sort.join(", ")
      kind_label = severity == "high" ? "slice/pointer view" : "reference"
      file = normalize_file(src.span.file.empty? ? fn.span.file : src.span.file)
      fp = Digest::SHA256.hexdigest("#{RULE_ID}|#{state_root}|#{fn.name}")

      @raw << BugFinding.new(
        repo: @repo,
        commit: @commit,
        fingerprint: fp,
        rule_id: RULE_ID,
        severity: severity,
        category: "lock_escape",
        state_root: state_root,
        file: file,
        line: src.span.line,
        method: fn.name,
        message: "Method returns #{kind_label} `#{src.type_name}` extracted from `#{src.ivar_name}` inside `#{src.lock_name}`; callers can access invalidated state because `#{fn.owner}` mutates `#{src.ivar_name}` via #{mutators}.",
        suggested_fix: "Return a copy (`.dup` / `.clone` / `.to_a` / `.to_h`), return immutable/primitive fields, or yield the reference to a block while holding `#{src.lock_name}`.",
      )
    end

    private def excluded_type?(type_name : String) : Bool
      members = split_non_nil_union(type_name)
      return true if members.empty?
      members.all? { |m| excluded_single_type?(m) }
    end

    private def excluded_single_type?(type_name : String) : Bool
      t = type_name.strip.rstrip('?')
      return true if t.empty?
      return true if IMMUTABLE_TYPES.includes?(t)
      base = base_type_name(t)
      return true if SYNC_PRIMITIVE_BASES.includes?(base)
      return true if @enum_types.includes?(t) || @enum_types.includes?(base)
      if td = @types_by_name[t]? || @types_by_name[base]?
        return true if td.kind == CIR::TypeKind::Enum
      end
      false
    end

    private def view_type?(type_name : String) : Bool
      members = split_non_nil_union(type_name)
      members.any? do |m|
        t = m.strip.rstrip('?')
        VIEW_TYPE_BASES.includes?(base_type_name(t))
      end
    end

    private def base_type_name(type_name : String) : String
      if idx = type_name.index('(')
        type_name[0...idx].strip
      else
        type_name.strip
      end
    end

    private def split_non_nil_union(type_name : String) : Array(String)
      t = strip_outer_parens(type_name.strip).rstrip('?').strip
      return [] of String if t.empty?

      parts = [] of String
      depth = 0
      start_idx = 0
      t.each_char_with_index do |ch, idx|
        case ch
        when '(', '{', '['
          depth += 1
        when ')', '}', ']'
          depth -= 1 if depth > 0
        when '|'
          if depth == 0
            part = t[start_idx...idx].strip.rstrip('?').strip
            parts << part unless part.empty? || part == "Nil"
            start_idx = idx + 1
          end
        end
      end
      last = t[start_idx..].strip.rstrip('?').strip
      parts << last unless last.empty? || last == "Nil"
      parts
    end

    private def strip_outer_parens(s : String) : String
      cur = s
      while cur.size >= 2 && cur[0] == '(' && cur[-1] == ')'
        depth = 0
        balanced = true
        cur.each_char_with_index do |ch, idx|
          case ch
          when '('
            depth += 1
          when ')'
            depth -= 1
            if depth == 0 && idx < cur.size - 1
              balanced = false
              break
            end
          end
        end
        break unless balanced && depth == 0
        cur = cur[1...-1].strip
      end
      cur
    end

    private def skip_file?(path : String) : Bool
      return true if path.includes?("/spec/") || path.starts_with?("spec/")
      return false if @include_deps
      path.includes?("/lib/") || path.starts_with?("lib/")
    end

    private def normalize_file(path : String) : String
      if rd = @root_dir
        prefix = rd.ends_with?('/') ? rd : "#{rd}/"
        return path[prefix.size..] if path.starts_with?(prefix)
      end
      path
    end

    private def severity_rank(sev : String) : Int32
      sev == "high" ? 0 : 1
    end

    private def cluster(raw : Array(BugFinding)) : Array(BugFinding)
      grouped = {} of Tuple(String, String) => Array(BugFinding)
      raw.each do |f|
        (grouped[{f.rule_id, f.state_root}] ||= [] of BugFinding) << f
      end
      clustered = [] of BugFinding
      grouped.each_value do |group|
        sorted = group.sort_by { |f| {severity_rank(f.severity), f.file, f.line, f.method} }
        best = sorted.first
        clustered << BugFinding.new(
          repo: best.repo,
          commit: best.commit,
          fingerprint: best.fingerprint,
          rule_id: best.rule_id,
          severity: best.severity,
          category: best.category,
          state_root: best.state_root,
          file: best.file,
          line: best.line,
          method: best.method,
          message: best.message,
          suggested_fix: best.suggested_fix,
          suppressed_sites_count: group.size - 1,
        )
      end
      clustered
    end
  end
end
