require "digest/sha256"
require "../cir"
require "./bug_hunter"
require "./execution_context_analyzer"

module CrystalVerifier::Analysis
  # Generalist CIR analyzer for BUG011: TOCTOU races and split multi-field
  # atomic updates:
  #   1. Check-outside-lock TOCTOU (guard checked before entering a lock or
  #      calling a locking helper without re-checking inside the lock).
  #   2. Check-yield-mutate TOCTOU (mutable lifecycle ivar checked/written
  #      before a yielding/spawning/blocking boundary, then mutating state,
  #      calling a state-transitioning method, or relying on the stale ivar
  #      after resuming without re-checking).
  #   3. Split multi-field atomic update (unlocked Atomic op on one ivar
  #      followed immediately or conditionally by an unlocked update to a
  #      different correlated ivar with no common lock).
  class ToctouAnalyzer
    RULE_ID = "BUG011"

    LOG_RECEIVERS = Set{"Log", "LOG", "@log", "logger", "Logger"}

    LOCK_TYPE_MARKERS = {"Mutex", "RWLock", "Sync::Exclusive", "Sync::Shared"}

    ATOMIC_WRITE_METHODS = Set{
      "add", "sub", "set", "store", "swap", "compare_and_set",
    }

    ATOMIC_COMMUTATIVE_OPS = Set{"add", "sub"}

    MUTATING_IVAR_METHODS = Set{
      "push", "pop", "shift", "unshift", "clear", "delete", "delete_at",
      "delete_if", "reject!", "select!", "compact!", "concat", "replace",
      "insert", "append", "add", "sub", "set", "store", "swap",
      "compare_and_set", "reset", "close", "stop", "shutdown", "cancel",
      "dispose", "destroy", "terminate", "increment", "decrement",
      "<<", "[]=", "update", "merge!", "transform_values!",
    }

    GUARD_QUERY_METHODS = Set{
      "nil?", "empty?", "any?", "none?", "zero?", "positive?", "negative?",
      "present?", "blank?", "closed?", "open?", "running?", "stopped?",
      "active?", "ready?", "paused?", "size", "length", "includes?",
      "has_key?", "first?", "last?",
    }

    NON_CONTAINER_BLOCKING = Set{"sleep", "receive", "receive?", "connect"}
    CONTAINER_TYPES        = Set{"Hash", "Array", "Set", "Deque", "String"}
    BLOCKING_IO_METHODS    = Set{
      "read", "write", "gets", "read_line", "accept", "flush",
    }

    LIFECYCLE_TOKENS = Set{
      "close", "closed", "closing", "stop", "stopped", "stopping",
      "shutdown", "delete", "deleted", "deleting", "cancel", "canceled",
      "cancelled", "destroy", "dispose", "terminate", "reset", "open",
      "opening", "start", "started", "starting", "pause", "paused",
      "resume", "drain", "drained", "draining", "disconnect", "disconnected",
      "detach", "finish", "finished", "complete", "completed", "abort",
      "aborted", "fail", "failed", "running", "active", "ready", "enabled",
      "disabled", "initialized", "state", "status", "phase", "mode", "flag",
      "cleanup", "teardown", "finalize", "transition", "clear",
    }

    STATE_IVAR_TOKENS = Set{
      "close", "closed", "closing", "stop", "stopped", "stopping",
      "shutdown", "delete", "deleted", "deleting", "cancel", "canceled",
      "cancelled", "destroy", "dispose", "terminate", "open", "opening",
      "start", "started", "starting", "pause", "paused", "running",
      "active", "ready", "connected", "disconnected", "drained", "draining",
      "finished", "completed", "failed", "aborted", "enabled", "disabled",
      "initialized", "state", "status", "phase", "mode", "flag",
    }

    private record GuardEvent,
      ivar : String,
      label : String,
      span : CIR::Span

    private record LifecycleEvent,
      ivar : String,
      action : String,
      span : CIR::Span

    private record YieldHit,
      label : String,
      span : CIR::Span

    private record AtomicEvent,
      ivar : String,
      result_vars : Set(String),
      stmt_index : Int32,
      span : CIR::Span,
      op_name : String = ""

    private class FlowState
      property unchecked_guards : Hash(String, GuardEvent)
      property pre_yield_events : Hash(String, LifecycleEvent)
      property post_yield_stale : Hash(String, Tuple(LifecycleEvent, String))
      property aliases : Hash(String, GuardEvent)
      property atomic_results : Hash(String, AtomicEvent)

      def initialize(
        @unchecked_guards = {} of String => GuardEvent,
        @pre_yield_events = {} of String => LifecycleEvent,
        @post_yield_stale = {} of String => Tuple(LifecycleEvent, String),
        @aliases = {} of String => GuardEvent,
        @atomic_results = {} of String => AtomicEvent,
      )
      end

      def dup : FlowState
        FlowState.new(
          @unchecked_guards.dup,
          @pre_yield_events.dup,
          @post_yield_stale.dup,
          @aliases.dup,
          @atomic_results.dup,
        )
      end

      def copy_from(other : FlowState) : Nil
        @unchecked_guards = other.unchecked_guards
        @pre_yield_events = other.pre_yield_events
        @post_yield_stale = other.post_yield_stale
        @aliases = other.aliases
        @atomic_results = other.atomic_results
      end

      def merge_from(other : FlowState) : Nil
        other.unchecked_guards.each do |k, v|
          @unchecked_guards[k] ||= v
        end
        other.pre_yield_events.each do |k, v|
          @pre_yield_events[k] ||= v
        end
        other.post_yield_stale.each do |k, v|
          @post_yield_stale[k] ||= v
        end
        other.aliases.each do |k, v|
          @aliases[k] ||= v
        end
        other.atomic_results.each do |k, v|
          @atomic_results[k] ||= v
        end
      end
    end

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
      @raw = [] of BugFinding
      @emitted_keys = Set(Tuple(String, String, String, String)).new
      @types_by_name = {} of String => CIR::TypeDef
      @ivar_types = {} of Tuple(String, String) => String
      @ivar_mutators = {} of Tuple(String, String) => Set(String)
      @ivar_mutated_under_lock = {} of Tuple(String, String) => Set(String)
      @ivar_mutated_in_lifecycle = Set(Tuple(String, String)).new
      @owner_mutator_names = {} of String => Set(String)
      @fns_by_owner_name = {} of Tuple(String, String) => Array(CIR::Function)
      @fns_by_name = {} of String => Array(CIR::Function)
      @predicates = {} of Tuple(String, String) => String
      @fn_locks = {} of String => Set(String)
      @fn_checks_in_lock = Set(Tuple(String, String, String)).new
      @fn_can_yield = Set(String).new
      @active_exec_ctx = @exec_ctx || ExecutionContextResult.new
    end

    def analyze : Array(BugFinding)
      @raw.clear
      @emitted_keys.clear
      @active_exec_ctx = @exec_ctx || ExecutionContextAnalyzer.new(@mod).analyze
      build_summaries

      @mod.functions.each do |fn|
        next if fn.id == "<main>" && fn.body.empty?
        next if skip_file?(fn.span.file)
        if !@library_mode && @active_exec_ctx.has_closed_world_main && !@active_exec_ctx.live_fns.includes?(fn.id)
          next
        end
        next if fn.name == "initialize"

        analyze_function(fn)
      end

      findings = @cluster ? cluster(@raw) : @raw.dup
      findings.sort_by! { |f| {severity_rank(f.severity), f.rule_id, f.file, f.line, f.state_root} }
      findings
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

    private def emit(
      fn : CIR::Function,
      subkind : String,
      severity : String,
      category : String,
      state_root : String,
      span : CIR::Span,
      message : String,
      suggested_fix : String,
      dedup_detail : String = "",
    ) : Nil
      dedup_key = {fn.id, subkind, state_root, dedup_detail}
      return if @emitted_keys.includes?(dedup_key)
      @emitted_keys << dedup_key

      file = normalize_file(span.file)
      fp = Digest::SHA256.hexdigest("#{RULE_ID}|#{state_root}|#{fn.name}")
      @raw << BugFinding.new(
        repo: @repo,
        commit: @commit,
        fingerprint: fp,
        rule_id: RULE_ID,
        severity: severity,
        category: category,
        state_root: state_root,
        file: file,
        line: span.line,
        method: fn.name,
        message: message,
        suggested_fix: suggested_fix,
      )
    end

    private def cluster(raw : Array(BugFinding)) : Array(BugFinding)
      grouped = {} of Tuple(String, String) => Array(BugFinding)
      raw.each do |f|
        (grouped[{f.rule_id, f.state_root}] ||= [] of BugFinding) << f
      end
      out = [] of BugFinding
      grouped.each_value do |group|
        sorted = group.sort_by { |f| {severity_rank(f.severity), f.file, f.line, f.method} }
        best = sorted.first
        out << BugFinding.new(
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
      out
    end

    # ------------------------------------------------------------------
    # Whole-module summaries
    # ------------------------------------------------------------------

    private def build_summaries : Nil
      @types_by_name.clear
      @ivar_types.clear
      @ivar_mutators.clear
      @ivar_mutated_under_lock.clear
      @ivar_mutated_in_lifecycle.clear
      @owner_mutator_names.clear
      @fns_by_owner_name.clear
      @fns_by_name.clear
      @predicates.clear
      @fn_locks.clear
      @fn_checks_in_lock.clear
      @fn_can_yield.clear

      @mod.types.each do |td|
        @types_by_name[td.name] = td
        td.fields.each do |field|
          fname = field.name.starts_with?('@') ? field.name : "@#{field.name}"
          @ivar_types[{td.name, fname}] = field.type_name unless field.type_name.empty?
        end
      end

      @mod.functions.each do |fn|
        next if skip_file?(fn.span.file)
        (@fns_by_owner_name[{fn.owner, fn.name}] ||= [] of CIR::Function) << fn
        (@fns_by_name[fn.name] ||= [] of CIR::Function) << fn

        if fn.effects.includes?(CIR::Effect::CanYield) || @active_exec_ctx.fn_can_yield.includes?(fn.id)
          @fn_can_yield << fn.id
        end
      end

      # Pass 1: discover single-ivar zero-arg predicate/getter helpers.
      @mod.functions.each do |fn|
        next if skip_file?(fn.span.file)
        next if fn.owner.empty? || fn.name == "initialize" || !fn.params.empty?
        if ivar = single_ivar_predicate_target(fn)
          @predicates[{fn.owner, fn.name}] = ivar
        end
      end

      # Allow one level of predicate delegation (e.g., def open?; !closed?; end).
      @mod.functions.each do |fn|
        next if skip_file?(fn.span.file)
        next if fn.owner.empty? || fn.name == "initialize" || !fn.params.empty?
        next if @predicates.has_key?({fn.owner, fn.name})
        if ivar = single_ivar_predicate_target(fn)
          @predicates[{fn.owner, fn.name}] = ivar
        end
      end

      # Pass 2: collect mutations, lock acquisitions, and in-lock checks.
      @mod.functions.each do |fn|
        next if skip_file?(fn.span.file)
        record_fn_types_from_body(fn, fn.body)
        next if fn.name == "initialize"

        locks = Set(String).new
        scan_fn_summary(fn, fn.body, active_lock: nil, locks: locks)
        @fn_locks[fn.id] = locks unless locks.empty?
      end
    end

    private def record_fn_types_from_body(fn : CIR::Function, stmts : Array(CIR::Stmt)) : Nil
      return if fn.owner.empty?
      stmts.each do |s|
        if s.kind == "ivar_assign" && (t = s.target) && (e = s.expr)
          if is_instance_var?(t) && !@ivar_types.has_key?({fn.owner, t}) && !e.type_name.empty? && e.type_name != "Unknown"
            @ivar_types[{fn.owner, t}] = e.type_name
          end
        end
        if e = s.cond
          record_expr_ivar_types(fn.owner, e)
        end
        if e = s.expr
          record_expr_ivar_types(fn.owner, e)
        end
        record_fn_types_from_body(fn, s.body)
        record_fn_types_from_body(fn, s.else_body)
        record_fn_types_from_body(fn, s.ensure_body)
      end
    end

    private def record_expr_ivar_types(owner : String, expr : CIR::Expr) : Nil
      if expr.kind == "ivar" && (n = expr.name) && is_instance_var?(n)
        if !@ivar_types.has_key?({owner, n}) && !expr.type_name.empty? && expr.type_name != "Unknown"
          @ivar_types[{owner, n}] = expr.type_name
        end
      end
      record_expr_ivar_types(owner, expr.target.not_nil!) if expr.target
      expr.args.each { |a| record_expr_ivar_types(owner, a) }
      if blk = expr.inlined_block
        blk.each do |bs|
          record_expr_ivar_types(owner, bs.cond.not_nil!) if bs.cond
          record_expr_ivar_types(owner, bs.expr.not_nil!) if bs.expr
          bs.body.each do |sub|
            record_expr_ivar_types(owner, sub.cond.not_nil!) if sub.cond
            record_expr_ivar_types(owner, sub.expr.not_nil!) if sub.expr
          end
        end
      end
    end

    private def scan_fn_summary(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      active_lock : String?,
      locks : Set(String),
    ) : Nil
      stmts.each do |s|
        case s.kind
        when "sync"
          lock = normalize_lock_name(s.lock_name || "@lock")
          locks << lock
          scan_fn_summary(fn, s.body, lock, locks)
          next
        when "spawn"
          scan_expr_summary(fn, s.expr.not_nil!, active_lock, locks) if s.expr
          scan_fn_summary(fn, s.body, nil, locks)
          next
        when "ivar_assign"
          if t = s.target
            if is_instance_var?(t)
              record_mutation(fn, t, active_lock)
            end
          end
          scan_expr_summary(fn, s.expr.not_nil!, active_lock, locks) if s.expr
          next
        when "if", "while"
          if cond = s.cond
            scan_expr_summary(fn, cond, active_lock, locks)
            if active_lock
              extract_guard_ivars(cond, fn.owner, {} of String => GuardEvent).each do |g|
                @fn_checks_in_lock << {fn.id, active_lock, g.ivar}
              end
            end
          end
          scan_fn_summary(fn, s.body, active_lock, locks)
          scan_fn_summary(fn, s.else_body, active_lock, locks)
          scan_fn_summary(fn, s.ensure_body, active_lock, locks)
          next
        end

        scan_expr_summary(fn, s.cond.not_nil!, active_lock, locks) if s.cond
        scan_expr_summary(fn, s.expr.not_nil!, active_lock, locks) if s.expr
        scan_fn_summary(fn, s.body, active_lock, locks)
        scan_fn_summary(fn, s.else_body, active_lock, locks)
        scan_fn_summary(fn, s.ensure_body, active_lock, locks)
      end
    end

    private def scan_expr_summary(
      fn : CIR::Function,
      expr : CIR::Expr,
      active_lock : String?,
      locks : Set(String),
    ) : Nil
      if sync_stmt = extract_sync_stmt(expr)
        lock = normalize_lock_name(sync_stmt.lock_name || "@lock")
        locks << lock
        scan_expr_summary(fn, expr.target.not_nil!, active_lock, locks) if expr.target
        expr.args.each { |a| scan_expr_summary(fn, a, active_lock, locks) }
        scan_fn_summary(fn, sync_stmt.body, lock, locks)
        return
      end

      if expr.kind == "if"
        if cond = expr.target
          scan_expr_summary(fn, cond, active_lock, locks)
          if active_lock
            extract_guard_ivars(cond, fn.owner, {} of String => GuardEvent).each do |g|
              @fn_checks_in_lock << {fn.id, active_lock, g.ivar}
            end
          end
        end
        expr.args.each { |a| scan_expr_summary(fn, a, active_lock, locks) }
        return
      end

      if expr.kind == "call"
        mname = expr.name || ""
        if recv = expr.target
          if recv.kind == "ivar" && (rname = recv.name) && is_instance_var?(rname)
            if MUTATING_IVAR_METHODS.includes?(mname) && !log_ivar?(fn.owner, rname)
              record_mutation(fn, rname, active_lock)
            end
          end
        end
      end

      is_spawn = expr.kind == "call" && expr.name == "spawn"
      scan_expr_summary(fn, expr.target.not_nil!, active_lock, locks) if expr.target
      expr.args.each { |a| scan_expr_summary(fn, a, is_spawn ? nil : active_lock, locks) }
      if blk = expr.inlined_block
        scan_fn_summary(fn, blk, is_spawn ? nil : active_lock, locks)
      end
    end

    private def record_mutation(fn : CIR::Function, ivar : String, active_lock : String?) : Nil
      return if fn.owner.empty?
      return if log_ivar?(fn.owner, ivar) || lock_ivar?(fn.owner, ivar)
      key = {fn.owner, ivar}
      (@ivar_mutators[key] ||= Set(String).new) << fn.id
      (@owner_mutator_names[fn.owner] ||= Set(String).new) << fn.name
      if active_lock
        (@ivar_mutated_under_lock[key] ||= Set(String).new) << active_lock
      end
      if lifecycle_method_name?(fn.name)
        @ivar_mutated_in_lifecycle << key
      end
    end

    private def single_ivar_predicate_target(fn : CIR::Function) : String?
      return nil if fn.body.empty? || fn.body.size > 2
      ivars = Set(String).new
      mutates = false
      has_sync = false
      fn.body.each do |s|
        case s.kind
        when "sync", "spawn", "while", "ivar_assign"
          return nil
        when "return", "expr"
          if e = s.expr
            mut, sync, _ = collect_expr_ivars(fn.owner, e, ivars)
            mutates ||= mut
            has_sync ||= sync
          end
        else
          return nil
        end
      end
      return nil if mutates || has_sync || ivars.size != 1
      iv = ivars.first
      return nil if log_ivar?(fn.owner, iv) || lock_ivar?(fn.owner, iv)
      iv
    end

    private def collect_expr_ivars(owner : String, expr : CIR::Expr, ivars : Set(String)) : Tuple(Bool, Bool, Bool)
      mutates = false
      has_sync = false
      has_unknown = false
      if extract_sync_stmt(expr)
        return {false, true, false}
      end
      case expr.kind
      when "ivar"
        if n = expr.name
          ivars << n if is_instance_var?(n)
        end
      when "call"
        mname = expr.name || ""
        if MUTATING_IVAR_METHODS.includes?(mname)
          mutates = true
        end
        if self_receiver?(expr.target) && (pred_ivar = @predicates[{owner, mname}]?)
          ivars << pred_ivar
          return {false, false, false}
        end
        if recv = expr.target
          m, s, u = collect_expr_ivars(owner, recv, ivars)
          mutates ||= m
          has_sync ||= s
          has_unknown ||= u
        end
        expr.args.each do |a|
          m, s, u = collect_expr_ivars(owner, a, ivars)
          mutates ||= m
          has_sync ||= s
          has_unknown ||= u
        end
        if expr.inlined_block
          has_sync = true
        end
      when "prim", "if"
        if t = expr.target
          m, s, u = collect_expr_ivars(owner, t, ivars)
          mutates ||= m
          has_sync ||= s
          has_unknown ||= u
        end
        expr.args.each do |a|
          m, s, u = collect_expr_ivars(owner, a, ivars)
          mutates ||= m
          has_sync ||= s
          has_unknown ||= u
        end
      end
      {mutates, has_sync, has_unknown}
    end

    # ------------------------------------------------------------------
    # Per-function flow analysis
    # ------------------------------------------------------------------

    private def analyze_function(fn : CIR::Function) : Nil
      state = FlowState.new
      walk_stmts(fn, fn.body, state, active_lock: nil)
    end

    private def walk_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      state : FlowState,
      active_lock : String?,
    ) : Bool
      last_atomic : AtomicEvent? = nil

      stmts.each_with_index do |s, idx|
        case s.kind
        when "sync"
          lock = normalize_lock_name(s.lock_name || "@lock")
          if active_lock.nil?
            check_lock_toctou(fn, lock, s.body, s.span, state, via_callee: nil)
          end
          walk_stmts(fn, s.body, FlowState.new, active_lock: lock)
          last_atomic = nil
          next
        when "spawn"
          if active_lock.nil?
            handle_yield_boundary(state, YieldHit.new("spawn", s.span))
          end
          walk_stmts(fn, s.body, FlowState.new, active_lock: nil)
          last_atomic = nil
          next
        when "yield"
          if active_lock.nil?
            handle_yield_boundary(state, YieldHit.new("yield", s.span))
          end
          last_atomic = nil
          next
        when "if"
          if cond = s.cond
            exits = handle_if_stmt(fn, s, cond, state, active_lock, last_atomic, idx)
            last_atomic = nil
            return true if exits
            next
          end
        when "while"
          if cond = s.cond
            check_expr_for_sync_and_calls(fn, cond, state, active_lock)
          end
          loop_state = state.dup
          walk_stmts(fn, s.body, loop_state, active_lock)
          last_atomic = nil
          next
        when "return", "raise", "break", "next"
          if e = s.expr
            if active_lock.nil?
              check_expr_post_yield(fn, e, state, is_return: s.kind == "return")
              check_expr_for_sync_and_calls(fn, e, state, active_lock)
              if y = find_yield_boundary(fn, e)
                handle_yield_boundary(state, y)
              end
            end
          end
          return true
        when "assign"
          handle_assign_stmt(fn, s, stmts, idx, state, active_lock, last_atomic)
          if e = s.expr
            if ac = find_atomic_write(fn.owner, e)
              rvars = Set(String).new
              if t = s.target
                rvars << t
              end
              if next_s = stmts[idx + 1]?
                if next_s.kind == "assign" && next_s.expr.nil? && (nt = next_s.target)
                  rvars << nt
                end
              end
              ev = AtomicEvent.new(ac[0], rvars, idx, e.span, op_name: ac[1].name || "")
              if active_lock.nil?
                rvars.each { |rv| state.atomic_results[rv] = ev }
              end
              last_atomic = ev
              next
            end
            # Propagate alias for atomic result (e.g. ok = res[1]).
            if t = s.target
              matched_ev : AtomicEvent? = nil
              if (prev = last_atomic) && expr_uses_any_var?(e, prev.result_vars)
                prev.result_vars << t
                matched_ev = prev
              elsif !state.atomic_results.empty?
                state.atomic_results.each do |rv, aev|
                  if expr_uses_var?(e, rv)
                    matched_ev = aev
                    break
                  end
                end
              end
              if active_lock.nil?
                if me = matched_ev
                  state.atomic_results[t] = me
                else
                  state.atomic_results.delete(t)
                end
              end
            end
          elsif s.expr.nil? && last_atomic && last_atomic.stmt_index == idx - 1
            # Second target of MultiAssign lowered with expr: nil — keep last_atomic alive.
            next
          end
          last_atomic = nil
          next
        when "ivar_assign"
          handle_ivar_assign_stmt(fn, s, idx, state, active_lock, last_atomic)
          last_atomic = nil
          next
        when "expr"
          if e = s.expr
            if active_lock.nil?
              # Pattern 3: adjacent unlocked atomic/ivar write.
              if (prev = last_atomic) && idx == prev.stmt_index + 1
                if ac = find_atomic_write(fn.owner, e)
                  cur_op = ac[1].name || ""
                  both_comm = ATOMIC_COMMUTATIVE_OPS.includes?(prev.op_name) &&
                              ATOMIC_COMMUTATIVE_OPS.includes?(cur_op)
                  if ac[0] != prev.ivar && !both_comm
                    emit_split_atomic(fn, prev, ac[0], e.span, conditional: false, plain_second: false)
                  end
                end
              end

              check_expr_post_yield(fn, e, state, is_return: false)
              check_expr_for_sync_and_calls(fn, e, state, active_lock)
              if y = find_yield_boundary(fn, e)
                handle_yield_boundary(state, y)
              end
            end

            if ac = find_atomic_write(fn.owner, e)
              last_atomic = AtomicEvent.new(ac[0], Set(String).new, idx, e.span, op_name: ac[1].name || "")
              next
            end
          end
          last_atomic = nil
          next
        end

        # Generic fallback for try_ensure, etc.
        if c = s.cond
          check_expr_for_sync_and_calls(fn, c, state, active_lock)
        end
        if e = s.expr
          check_expr_for_sync_and_calls(fn, e, state, active_lock)
        end
        walk_stmts(fn, s.body, state.dup, active_lock)
        walk_stmts(fn, s.else_body, state.dup, active_lock)
        walk_stmts(fn, s.ensure_body, state.dup, active_lock)
        last_atomic = nil
      end
      false
    end

    private def handle_if_stmt(
      fn : CIR::Function,
      s : CIR::Stmt,
      cond : CIR::Expr,
      state : FlowState,
      active_lock : String?,
      last_atomic : AtomicEvent?,
      idx : Int32,
    ) : Bool
      if active_lock.nil?
        check_expr_for_sync_and_calls(fn, cond, state, active_lock)

        # Pattern 3: atomic call directly inside `if` condition or condition uses result var.
        cond_atomic = find_atomic_write(fn.owner, cond)
        if cond_atomic
          ae = AtomicEvent.new(cond_atomic[0], Set(String).new, idx, cond_atomic[1].span, op_name: cond_atomic[1].name || "")
          check_conditional_atomic_updates(fn, ae, s.body)
          check_conditional_atomic_updates(fn, ae, s.else_body)
        else
          matched_atomics = [] of AtomicEvent
          if (prev = last_atomic) && expr_uses_any_var?(cond, prev.result_vars)
            matched_atomics << prev
          end
          state.atomic_results.each do |rv, aev|
            if expr_uses_var?(cond, rv) && !matched_atomics.any? { |m| m.ivar == aev.ivar && m.stmt_index == aev.stmt_index }
              matched_atomics << aev
            end
          end
          matched_atomics.each do |aev|
            check_conditional_atomic_updates(fn, aev, s.body)
            check_conditional_atomic_updates(fn, aev, s.else_body)
          end
        end

        # Check if condition re-checks any post-yield stale ivars.
        cond_guards = extract_guard_ivars(cond, fn.owner, state.aliases)
        cond_rechecked = cond_guards.map(&.ivar).to_set

        then_state = state.dup
        else_state = state.dup

        # Re-checking inside the condition clears staleness inside guarded branches.
        cond_rechecked.each do |iv|
          then_state.post_yield_stale.delete(iv)
          else_state.post_yield_stale.delete(iv)
        end

        # Record checked guards for both branches and lifecycle events before yield.
        cond_guards.each do |g|
          then_state.unchecked_guards[g.ivar] ||= g
          else_state.unchecked_guards[g.ivar] ||= g
          if lifecycle_state_ivar?(fn.owner, g.ivar)
            ev = LifecycleEvent.new(g.ivar, "checked", g.span)
            then_state.pre_yield_events[g.ivar] ||= ev
            else_state.pre_yield_events[g.ivar] ||= ev
          end
        end

        if y = find_yield_boundary(fn, cond)
          handle_yield_boundary(then_state, y)
          handle_yield_boundary(else_state, y)
        end

        then_exits = walk_stmts(fn, s.body, then_state, active_lock)
        else_exits = walk_stmts(fn, s.else_body, else_state, active_lock)

        if then_exits && !else_exits
          state.copy_from(else_state)
        elsif else_exits && !then_exits
          state.copy_from(then_state)
        elsif !then_exits && !else_exits
          # Neither branch exits: propagate guards/yields that occurred in branches,
          # while keeping pre-existing post_yield_stale for ivars not guaranteed re-checked.
          prev_stale = state.post_yield_stale
          state.merge_from(then_state)
          state.merge_from(else_state)
          prev_stale.each do |k, v|
            state.post_yield_stale[k] ||= v
          end
        end

        # Early-return guards (one exiting branch) keep the surviving branch's cleared staleness.
        return then_exits && else_exits
      else
        then_exits = walk_stmts(fn, s.body, FlowState.new, active_lock)
        else_exits = walk_stmts(fn, s.else_body, FlowState.new, active_lock)
        return then_exits && else_exits
      end
    end

    private def handle_assign_stmt(
      fn : CIR::Function,
      s : CIR::Stmt,
      stmts : Array(CIR::Stmt),
      idx : Int32,
      state : FlowState,
      active_lock : String?,
      last_atomic : AtomicEvent?,
    ) : Nil
      e = s.expr
      return unless e
      return unless active_lock.nil?

      # Pattern 3: adjacent atomic write on RHS of assign.
      if (prev = last_atomic) && idx == prev.stmt_index + 1
        if ac = find_atomic_write(fn.owner, e)
          cur_op = ac[1].name || ""
          both_comm = ATOMIC_COMMUTATIVE_OPS.includes?(prev.op_name) &&
                      ATOMIC_COMMUTATIVE_OPS.includes?(cur_op)
          if ac[0] != prev.ivar && !both_comm
            emit_split_atomic(fn, prev, ac[0], e.span, conditional: false, plain_second: false)
          end
        end
      end

      check_expr_post_yield(fn, e, state, is_return: false)
      check_expr_for_sync_and_calls(fn, e, state, active_lock)

      if y = find_yield_boundary(fn, e)
        handle_yield_boundary(state, y)
      end

      # Track local alias of a single-ivar guard/state read (e.g., `closed = @closed`).
      if t = s.target
        if !is_instance_var?(t)
          guards = extract_guard_ivars(e, fn.owner, state.aliases)
          if guards.size == 1
            state.aliases[t] = guards.first
          else
            state.aliases.delete(t)
          end
        end
      end
    end

    private def handle_ivar_assign_stmt(
      fn : CIR::Function,
      s : CIR::Stmt,
      idx : Int32,
      state : FlowState,
      active_lock : String?,
      last_atomic : AtomicEvent?,
    ) : Nil
      target = s.target
      return unless active_lock.nil?

      if e = s.expr
        check_expr_post_yield(fn, e, state, is_return: false)
        check_expr_for_sync_and_calls(fn, e, state, active_lock)
      end

      if target && is_instance_var?(target) && !log_ivar?(fn.owner, target) && !lock_ivar?(fn.owner, target)
        # Pattern 3: adjacent unlocked plain ivar write after Atomic op.
        if (prev = last_atomic) && idx == prev.stmt_index + 1 && target != prev.ivar
          emit_split_atomic(fn, prev, target, s.span, conditional: false, plain_second: true)
        end

        # Pattern 2: post-yield mutation!
        if !state.post_yield_stale.empty?
          emit_post_yield_findings(fn, state, "mutates `#{target}`", s.span, high_severity: true)
        end

        # Record write of a mutable lifecycle ivar as a pre-yield event.
        if lifecycle_state_ivar?(fn.owner, target) && has_other_mutator?(fn.owner, target, fn.id)
          state.pre_yield_events[target] ||= LifecycleEvent.new(target, "written", s.span)
        end
      end

      if e = s.expr
        if y = find_yield_boundary(fn, e)
          handle_yield_boundary(state, y)
        end
      end
    end

    private def check_expr_for_sync_and_calls(
      fn : CIR::Function,
      expr : CIR::Expr,
      state : FlowState,
      active_lock : String?,
    ) : Nil
      return unless active_lock.nil?

      # Expression-position @lock.synchronize { ... }
      if sync_stmt = extract_sync_stmt(expr)
        lock = normalize_lock_name(sync_stmt.lock_name || "@lock")
        check_lock_toctou(fn, lock, sync_stmt.body, sync_stmt.span, state, via_callee: nil)
        walk_stmts(fn, sync_stmt.body, FlowState.new, active_lock: lock)
        return
      end

      # Expression-position spawn { ... }
      if expr.kind == "call" && expr.name == "spawn" && (blk = expr.inlined_block)
        handle_yield_boundary(state, YieldHit.new("spawn", expr.span))
        walk_stmts(fn, blk, FlowState.new, active_lock: nil)
        return
      end

      if expr.kind == "if"
        if cond = expr.target
          check_expr_for_sync_and_calls(fn, cond, state, active_lock)
          cond_guards = extract_guard_ivars(cond, fn.owner, state.aliases)
          cond_guards.each do |g|
            state.unchecked_guards[g.ivar] ||= g
          end
        end
        expr.args.each { |a| check_expr_for_sync_and_calls(fn, a, state, active_lock) }
        return
      end

      if expr.kind == "call" && self_receiver?(expr.target)
        mname = expr.name || ""
        # Don't treat a predicate helper call itself as acquiring a lock.
        if !@predicates.has_key?({fn.owner, mname})
          if callees = @fns_by_owner_name[{fn.owner, mname}]?
            callees.each do |callee|
              next if callee.id == fn.id
              if locks = @fn_locks[callee.id]?
                locks.each do |lock|
                  check_lock_toctou(fn, lock, nil, expr.span, state, via_callee: callee)
                end
              end
            end
          end
        end
      end

      check_expr_for_sync_and_calls(fn, expr.target.not_nil!, state, active_lock) if expr.target
      expr.args.each { |a| check_expr_for_sync_and_calls(fn, a, state, active_lock) }
      if blk = expr.inlined_block
        blk.each do |bs|
          check_expr_for_sync_and_calls(fn, bs.cond.not_nil!, state, active_lock) if bs.cond
          check_expr_for_sync_and_calls(fn, bs.expr.not_nil!, state, active_lock) if bs.expr
        end
      end
    end

    # ------------------------------------------------------------------
    # Pattern 1: Check-outside-lock TOCTOU
    # ------------------------------------------------------------------

    private def check_lock_toctou(
      fn : CIR::Function,
      lock : String,
      sync_body : Array(CIR::Stmt)?,
      sync_span : CIR::Span,
      state : FlowState,
      via_callee : CIR::Function?,
    ) : Nil
      return if state.unchecked_guards.empty?
      return if sync_body && logging_only_stmts?(sync_body)

      state.unchecked_guards.each do |ivar, guard|
        next if ivar == lock
        next if log_ivar?(fn.owner, ivar) || lock_ivar?(fn.owner, ivar)
        next unless has_other_mutator?(fn.owner, ivar, fn.id)

        mutated_under_lock = @ivar_mutated_under_lock[{fn.owner, ivar}]?.try(&.includes?(lock)) || false
        mutated_in_lifecycle = @ivar_mutated_in_lifecycle.includes?({fn.owner, ivar})
        next unless mutated_under_lock || mutated_in_lifecycle

        rechecked = if body = sync_body
                      rechecked_in_stmts?(fn.owner, body, ivar, lock, depth: 0)
                    elsif callee = via_callee
                      @fn_checks_in_lock.includes?({callee.id, lock, ivar})
                    else
                      false
                    end
        next if rechecked

        severity = mutated_under_lock ? "high" : "medium"
        action_desc = if callee = via_callee
                        "before calling `#{callee.name}` which acquires `#{lock}`"
                      else
                        "before entering `#{lock}.synchronize`"
                      end
        emit(
          fn,
          subkind: "check_outside_lock",
          severity: severity,
          category: "TOCTOU_CHECK_OUTSIDE_LOCK",
          state_root: "#{fn.owner}##{ivar}",
          span: sync_span,
          message: "Guard `#{guard.label}` (reading `#{ivar}`) is checked outside lock `#{lock}` and not re-checked inside the lock #{action_desc}.",
          suggested_fix: "Move the `#{guard.label}` check inside `#{lock}.synchronize`, or re-check `#{ivar}` after acquiring `#{lock}`.",
          dedup_detail: "#{ivar}|#{lock}",
        )
      end
    end

    private def rechecked_in_stmts?(
      owner : String,
      stmts : Array(CIR::Stmt),
      ivar : String,
      lock : String,
      depth : Int32,
    ) : Bool
      aliases = {} of String => GuardEvent
      stmts.each do |s|
        if s.kind == "assign" && (t = s.target) && (e = s.expr) && !is_instance_var?(t)
          guards = extract_guard_ivars(e, owner, aliases)
          aliases[t] = guards.first if guards.size == 1
        end
        if c = s.cond
          return true if extract_guard_ivars(c, owner, aliases).any? { |g| g.ivar == ivar }
        end
        if e = s.expr
          if e.kind == "if" && (ic = e.target)
            return true if extract_guard_ivars(ic, owner, aliases).any? { |g| g.ivar == ivar }
          end
          if depth == 0 && e.kind == "call" && self_receiver?(e.target) && (mname = e.name)
            if callees = @fns_by_owner_name[{owner, mname}]?
              callees.each do |callee|
                return true if rechecked_in_stmts?(owner, callee.body, ivar, lock, depth + 1)
              end
            end
          end
          if s.kind == "return"
            # Returning the guarded ivar itself is not a re-check unless in a condition.
          end
        end
        return true if rechecked_in_stmts?(owner, s.body, ivar, lock, depth)
        return true if rechecked_in_stmts?(owner, s.else_body, ivar, lock, depth)
      end
      false
    end

    private def logging_only_stmts?(stmts : Array(CIR::Stmt)) : Bool
      return true if stmts.empty?
      stmts.all? do |s|
        s.kind == "expr" && (e = s.expr) && log_receiver?(e)
      end
    end

    # ------------------------------------------------------------------
    # Pattern 2: Check-yield-mutate TOCTOU
    # ------------------------------------------------------------------

    private def handle_yield_boundary(state : FlowState, hit : YieldHit) : Nil
      state.pre_yield_events.each do |ivar, ev|
        state.post_yield_stale[ivar] ||= {ev, hit.label}
      end
    end

    private def check_expr_post_yield(
      fn : CIR::Function,
      expr : CIR::Expr,
      state : FlowState,
      is_return : Bool,
    ) : Nil
      return if state.post_yield_stale.empty?
      return if log_receiver?(expr)

      if expr.kind == "if"
        if cond = expr.target
          cond_rechecked = extract_guard_ivars(cond, fn.owner, state.aliases).map(&.ivar).to_set
          branch_state = state.dup
          cond_rechecked.each { |iv| branch_state.post_yield_stale.delete(iv) }
          expr.args.each { |a| check_expr_post_yield(fn, a, branch_state, is_return: is_return) }
        end
        return
      end

      if expr.kind == "call"
        mname = expr.name || ""
        # Check mutating method call on an ivar (e.g., `@items.clear`).
        if (recv = expr.target) && recv.kind == "ivar" && (rname = recv.name) && is_instance_var?(rname)
          if MUTATING_IVAR_METHODS.includes?(mname) && !log_ivar?(fn.owner, rname) && !lock_ivar?(fn.owner, rname)
            emit_post_yield_findings(fn, state, "mutates `#{rname}` via `#{mname}`", expr.span, high_severity: true)
            return
          end
        end

        # Check call to a state-transitioning or mutating method on self.
        if self_receiver?(expr.target)
          is_transition = lifecycle_method_name?(mname) ||
                          (@owner_mutator_names[fn.owner]?.try(&.includes?(mname)) || false)
          if is_transition && !@predicates.has_key?({fn.owner, mname})
            emit_post_yield_findings(fn, state, "calls state-transitioning method `#{mname}`", expr.span, high_severity: true)
            return
          end
        end

        # Check arguments and receiver for relying on stale ivar (ignoring log calls).
        if recv = expr.target
          check_expr_post_yield(fn, recv, state, is_return: false)
        end
        expr.args.each do |a|
          check_expr_post_yield(fn, a, state, is_return: false)
        end
        return
      end

      if is_return
        stale_read = extract_guard_ivars(expr, fn.owner, state.aliases)
        stale_read.each do |g|
          if pair = state.post_yield_stale[g.ivar]?
            ev, boundary = pair
            emit_single_post_yield(fn, ev, boundary, "returns value relying on stale `#{g.ivar}`", expr.span, high_severity: false)
          end
        end
      end
    end

    private def emit_post_yield_findings(
      fn : CIR::Function,
      state : FlowState,
      post_desc : String,
      span : CIR::Span,
      high_severity : Bool,
    ) : Nil
      state.post_yield_stale.each_value do |(ev, boundary)|
        emit_single_post_yield(fn, ev, boundary, post_desc, span, high_severity: high_severity)
      end
    end

    private def emit_single_post_yield(
      fn : CIR::Function,
      ev : LifecycleEvent,
      boundary : String,
      post_desc : String,
      span : CIR::Span,
      high_severity : Bool,
    ) : Nil
      return unless has_other_mutator?(fn.owner, ev.ivar, fn.id)
      emit(
        fn,
        subkind: "check_yield_mutate",
        severity: high_severity ? "high" : "medium",
        category: "TOCTOU_CHECK_YIELD_MUTATE",
        state_root: "#{fn.owner}##{ev.ivar}",
        span: span,
        message: "Lifecycle field `#{ev.ivar}` is #{ev.action} before yielding boundary `#{boundary}`, then #{post_desc} without re-checking `#{ev.ivar}` after resuming.",
        suggested_fix: "Re-check `#{ev.ivar}` immediately after `#{boundary}` before mutating state or proceeding, or guard the transition under a lock.",
        dedup_detail: "#{ev.ivar}|#{boundary}",
      )
    end

    private def find_yield_boundary(fn : CIR::Function, expr : CIR::Expr) : YieldHit?
      return nil if extract_sync_stmt(expr)

      if expr.kind == "yield"
        return YieldHit.new("yield", expr.span)
      end

      if expr.kind == "call"
        return nil if log_receiver?(expr)
        mname = expr.name || ""
        recv = expr.target
        recv_name = (recv.try(&.name) || "").lstrip(':')
        recv_type = recv.try(&.type_name) || ""
        recv_base = recv_type.empty? || recv_type == "Unknown" ? "" : recv_type.split('(').first

        return YieldHit.new("spawn", expr.span) if mname == "spawn"
        return YieldHit.new("Fiber.yield", expr.span) if mname == "yield" && recv_name == "Fiber"
        return YieldHit.new("Channel#send", expr.span) if mname == "send" && recv_type.includes?("Channel")
        if mname == "wait" && (recv_type.includes?("WaitGroup") || recv_type.includes?("Isolated") || recv_type.includes?("Fiber"))
          return YieldHit.new("#{recv_base}#wait", expr.span)
        end
        if NON_CONTAINER_BLOCKING.includes?(mname) && !CONTAINER_TYPES.includes?(recv_base)
          return YieldHit.new(mname, expr.span)
        end
        if BLOCKING_IO_METHODS.includes?(mname) && !recv_type.empty? && recv_type != "Unknown" && !recv_type.includes?("IO::Memory")
          if recv_type.includes?("Socket") || recv_type.includes?("HTTP::Client") || recv_type.includes?("OpenSSL::SSL") ||
             recv_base.in?("File", "IO", "IO::FileDescriptor", "IO::Buffered") || recv_type.starts_with?("IO::")
            return YieldHit.new("#{recv_base}##{mname}", expr.span)
          end
        end

        # Check callee CanYield effect / ExecutionContextResult#fn_can_yield.
        if callees = resolve_callees(fn, expr)
          callees.each do |callee|
            if @fn_can_yield.includes?(callee.id)
              return YieldHit.new(callee.name, expr.span)
            end
          end
        end
      end

      if t = expr.target
        if hit = find_yield_boundary(fn, t)
          return hit
        end
      end
      expr.args.each do |a|
        if hit = find_yield_boundary(fn, a)
          return hit
        end
      end
      nil
    end

    private def resolve_callees(fn : CIR::Function, expr : CIR::Expr) : Array(CIR::Function)?
      mname = expr.name
      return nil unless mname
      if self_receiver?(expr.target)
        return @fns_by_owner_name[{fn.owner, mname}]? || @fns_by_owner_name[{"", mname}]?
      end
      if recv = expr.target
        rt = recv.type_name
        if !rt.empty? && rt != "Unknown"
          base = rt.split('(').first
          return @fns_by_owner_name[{base, mname}]?
        end
      end
      nil
    end

    # ------------------------------------------------------------------
    # Pattern 3: Split multi-field atomic update
    # ------------------------------------------------------------------

    private def find_atomic_write(owner : String, expr : CIR::Expr) : Tuple(String, CIR::Expr)?
      if expr.kind == "call"
        mname = expr.name || ""
        if ATOMIC_WRITE_METHODS.includes?(mname)
          if (recv = expr.target) && recv.kind == "ivar" && (rname = recv.name) && is_instance_var?(rname)
            if atomic_type?(owner, rname, recv.type_name)
              return {rname, expr}
            end
          end
        end
        if t = expr.target
          if found = find_atomic_write(owner, t)
            return found
          end
        end
        expr.args.each do |a|
          if found = find_atomic_write(owner, a)
            return found
          end
        end
      elsif expr.kind == "prim"
        expr.args.each do |a|
          if found = find_atomic_write(owner, a)
            return found
          end
        end
      end
      nil
    end

    private def check_conditional_atomic_updates(
      fn : CIR::Function,
      prev : AtomicEvent,
      stmts : Array(CIR::Stmt),
    ) : Nil
      stmts.each do |s|
        next if s.kind == "sync" || s.kind == "spawn"
        case s.kind
        when "ivar_assign"
          if (t = s.target) && is_instance_var?(t) && t != prev.ivar && !log_ivar?(fn.owner, t) && !lock_ivar?(fn.owner, t)
            emit_split_atomic(fn, prev, t, s.span, conditional: true, plain_second: true)
          end
        when "expr", "assign"
          if e = s.expr
            if ac = find_atomic_write(fn.owner, e)
              if ac[0] != prev.ivar
                emit_split_atomic(fn, prev, ac[0], e.span, conditional: true, plain_second: false)
              end
            end
          end
        end
        check_conditional_atomic_updates(fn, prev, s.body)
        check_conditional_atomic_updates(fn, prev, s.else_body)
      end
    end

    private def emit_split_atomic(
      fn : CIR::Function,
      prev : AtomicEvent,
      other_ivar : String,
      span : CIR::Span,
      conditional : Bool,
      plain_second : Bool,
    ) : Nil
      severity = (conditional || plain_second) ? "high" : "medium"
      relation = conditional ? "conditionally updates" : "immediately updates"
      kind_desc = plain_second ? "plain field" : "atomic field"
      emit(
        fn,
        subkind: "split_atomic",
        severity: severity,
        category: "SPLIT_ATOMIC_UPDATE",
        state_root: "#{fn.owner}##{prev.ivar}",
        span: span,
        message: "Unlocked `Atomic` operation on `#{prev.ivar}` #{relation} correlated #{kind_desc} `#{other_ivar}` without a common lock protecting both.",
        suggested_fix: "Guard both `#{prev.ivar}` and `#{other_ivar}` with a single `Mutex#synchronize` block or pack correlated state into one atomic value/snapshot.",
        dedup_detail: "#{prev.ivar}|#{other_ivar}",
      )
    end

    private def expr_uses_any_var?(expr : CIR::Expr, vars : Set(String)) : Bool
      return false if vars.empty?
      if expr.kind == "var" && (n = expr.name) && vars.includes?(n)
        return true
      end
      if (t = expr.target) && expr_uses_any_var?(t, vars)
        return true
      end
      expr.args.any? { |a| expr_uses_any_var?(a, vars) }
    end

    private def expr_uses_var?(expr : CIR::Expr, var_name : String) : Bool
      if expr.kind == "var" && expr.name == var_name
        return true
      end
      if (t = expr.target) && expr_uses_var?(t, var_name)
        return true
      end
      expr.args.any? { |a| expr_uses_var?(a, var_name) }
    end

    # ------------------------------------------------------------------
    # Shared helpers
    # ------------------------------------------------------------------

    private def extract_sync_stmt(expr : CIR::Expr) : CIR::Stmt?
      return nil unless expr.kind == "call"
      if blk = expr.inlined_block
        if blk.size == 1 && blk.first.kind == "sync"
          return blk.first
        end
      end
      nil
    end

    private def extract_guard_ivars(
      expr : CIR::Expr,
      owner : String,
      aliases : Hash(String, GuardEvent),
    ) : Array(GuardEvent)
      result = [] of GuardEvent
      collect_guard_ivars(expr, owner, aliases, result)
      result
    end

    private def collect_guard_ivars(
      expr : CIR::Expr,
      owner : String,
      aliases : Hash(String, GuardEvent),
      result : Array(GuardEvent),
    ) : Nil
      case expr.kind
      when "ivar"
        if (n = expr.name) && is_instance_var?(n) && !log_ivar?(owner, n) && !lock_ivar?(owner, n)
          result << GuardEvent.new(n, n, expr.span)
        end
      when "var"
        if (n = expr.name) && (ev = aliases[n]?)
          result << GuardEvent.new(ev.ivar, n, expr.span)
        end
      when "prim"
        case expr.op
        when CIR::PrimOp::BoolNot, CIR::PrimOp::BoolAnd, CIR::PrimOp::BoolOr,
             CIR::PrimOp::Eq, CIR::PrimOp::Neq, CIR::PrimOp::Lt, CIR::PrimOp::Lte,
             CIR::PrimOp::Gt, CIR::PrimOp::Gte, CIR::PrimOp::NotNilChecked,
             CIR::PrimOp::UnionTagCheck
          expr.args.each { |a| collect_guard_ivars(a, owner, aliases, result) }
        end
      when "call"
        return if log_receiver?(expr)
        mname = expr.name || ""
        if self_receiver?(expr.target) && (pred_ivar = @predicates[{owner, mname}]?)
          if !log_ivar?(owner, pred_ivar) && !lock_ivar?(owner, pred_ivar)
            result << GuardEvent.new(pred_ivar, mname, expr.span)
          end
          return
        end
        if (recv = expr.target) && GUARD_QUERY_METHODS.includes?(mname)
          if recv.kind == "ivar" && (rn = recv.name) && is_instance_var?(rn) && !log_ivar?(owner, rn) && !lock_ivar?(owner, rn)
            result << GuardEvent.new(rn, "#{rn}.#{mname}", expr.span)
            return
          end
          collect_guard_ivars(recv, owner, aliases, result)
          return
        end
        if mname.in?("==", "!=", "!")
          collect_guard_ivars(expr.target.not_nil!, owner, aliases, result) if expr.target
          expr.args.each { |a| collect_guard_ivars(a, owner, aliases, result) }
        end
      end
    end

    private def has_other_mutator?(owner : String, ivar : String, current_fn_id : String) : Bool
      muts = @ivar_mutators[{owner, ivar}]?
      return false unless muts
      muts.any? { |id| id != current_fn_id }
    end

    private def lifecycle_state_ivar?(owner : String, ivar : String) : Bool
      return false if log_ivar?(owner, ivar) || lock_ivar?(owner, ivar)
      if t = @ivar_types[{owner, ivar}]?
        base = t.gsub(" | Nil", "").gsub("(", "").gsub(")", "").strip
        return true if base == "Bool"
        if td = @types_by_name[base]?
          return true if td.kind == CIR::TypeKind::Enum
        end
      end
      tokens = ivar.lstrip('@').split('_').map(&.rstrip("!?").downcase)
      tokens.any? { |tok| STATE_IVAR_TOKENS.includes?(tok) }
    end

    private def lifecycle_method_name?(name : String) : Bool
      tokens = name.split('_').map(&.rstrip("!?").downcase)
      tokens.any? { |tok| LIFECYCLE_TOKENS.includes?(tok) }
    end

    private def atomic_type?(owner : String, ivar : String, expr_type : String) : Bool
      return true if expr_type.starts_with?("Atomic(")
      if t = @ivar_types[{owner, ivar}]?
        return true if t.starts_with?("Atomic(")
      end
      false
    end

    private def is_instance_var?(name : String) : Bool
      name.starts_with?('@') && !name.starts_with?("@@")
    end

    private def normalize_lock_name(raw : String) : String
      name = raw.strip.sub(/\Aself\./, "")
      name.starts_with?('@') ? name : "@#{name}"
    end

    private def self_receiver?(expr : CIR::Expr?) : Bool
      return true if expr.nil?
      expr.kind == "self" || expr.name == "self"
    end

    private def log_receiver?(expr : CIR::Expr) : Bool
      rn = (expr.target.try(&.name) || "").lstrip(':')
      rt = expr.target.try(&.type_name) || ""
      LOG_RECEIVERS.includes?(rn) || rt.starts_with?("Log")
    end

    private def log_ivar?(owner : String, ivar : String) : Bool
      return true if ivar.in?("@log", "@logger")
      if t = @ivar_types[{owner, ivar}]?
        return true if t.starts_with?("Log")
      end
      false
    end

    private def lock_ivar?(owner : String, ivar : String) : Bool
      if t = @ivar_types[{owner, ivar}]?
        return true if LOCK_TYPE_MARKERS.any? { |m| t.includes?(m) }
      end
      false
    end
  end
end
