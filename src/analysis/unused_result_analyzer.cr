require "../cir"

module CrystalVerifier::Analysis
  # Static unused-result pass over CIR::Module targeting lost signaling and
  # silently discarded failure returns in any Crystal program:
  #
  # - `CH001_IGNORED_TRY_SEND`: a `Channel#try_send?` / `Channel#try_send` call
  #   (direct or tail-propagated through a wrapper method) whose `Bool` result is
  #   discarded, unless it is a coalescing unit/bool wakeup on a buffered channel
  #   (`capacity >= 1`).
  # - `RV001_IGNORED_FAILURE_BOOL`: a call to a non-predicate mutating `: Bool`
  #   method (returning both explicit `true` and `false`, or tail-delegating to
  #   one) whose `Bool` result is silently discarded.
  class UnusedResultAnalyzer
    CODE_IGNORED_TRY_SEND     = "CH001_IGNORED_TRY_SEND"
    CODE_IGNORED_FAILURE_BOOL = "RV001_IGNORED_FAILURE_BOOL"
    CODE_EMPTY_RESCUE         = "RV002_EMPTY_RESCUE"

    VOID_ITERATORS = Set{
      "each", "times", "tap", "each_key", "each_value",
      "each_with_index", "each_with_object", "each_slice",
      "each_line", "each_char", "reverse_each",
    }

    MUTATING_METHODS = Set{
      "[]=", "store", "put_if_absent", "push", "<<", "pop", "shift", "unshift",
      "concat", "delete", "delete_at", "clear", "update", "replace", "insert",
      "add", "add?", "bind", "unbind", "write", "flush", "close", "send",
      "enqueue", "dequeue", "save", "remove", "register", "unregister",
    }

    private record TrySendInfo,
      channel_label : String,
      capacity : Int32?,
      reason : String,
      origin_fn_id : String,
      origin_span : CIR::Span

    def initialize(@mod : CIR::Module)
      @types_by_name = {} of String => CIR::TypeDef
      @fns_by_owner_name = {} of Tuple(String, String) => Array(CIR::Function)
      @fns_by_name = {} of String => Array(CIR::Function)
      @ivar_channel_caps = {} of Tuple(String, String) => Int32
      @channel_getters = {} of Tuple(String, String) => String
      @try_send_propagators = {} of String => TrySendInfo
      @failure_bool_fns = Set(String).new
      @diagnostics = [] of CIR::Diagnostic
      @seen_diags = Set(Tuple(String, String, Int32, Int32, String)).new
    end

    def audit : Array(CIR::Diagnostic)
      @diagnostics.clear
      @seen_diags.clear

      build_indices
      collect_channel_metadata
      compute_try_send_propagators
      compute_failure_bool_fns

      @mod.functions.each do |fn|
        next if fn.id == "<main>" || fn.is_main == true
        local_caps = {} of String => Int32
        collect_local_channel_caps(fn.body, local_caps)
        top_used = fn.return_type != "Nil" && fn.return_type != "Void"
        scan_stmt_list(fn.body, fn, local_caps, top_used)
      end

      @diagnostics.sort_by { |d| {d.span.file, d.span.line, d.span.column, d.code, d.message} }
    end

    private def build_indices : Nil
      @types_by_name.clear
      @fns_by_owner_name.clear
      @fns_by_name.clear

      @mod.types.each { |td| @types_by_name[td.name] = td }
      @mod.functions.each do |fn|
        key = {fn.owner, fn.name}
        (@fns_by_owner_name[key] ||= [] of CIR::Function) << fn
        (@fns_by_name[fn.name] ||= [] of CIR::Function) << fn
      end
    end

    private def collect_channel_metadata : Nil
      @ivar_channel_caps.clear
      @channel_getters.clear

      @mod.types.each do |td|
        td.fields.each do |field|
          if cap = field.channel_capacity
            record_ivar_cap(td.name, field.name, cap)
          end
        end
      end

      @mod.functions.each do |fn|
        scan_stmts_for_ivar_channel_caps(fn.body, fn.owner)
        if ivar_name = simple_channel_getter_ivar(fn)
          @channel_getters[{fn.owner, fn.name}] = ivar_name
        end
      end
    end

    private def record_ivar_cap(owner : String, ivar_name : String, cap : Int32) : Nil
      key = {owner, ivar_name}
      if existing = @ivar_channel_caps[key]?
        @ivar_channel_caps[key] = Math.min(existing, cap)
      else
        @ivar_channel_caps[key] = cap
      end
    end

    private def scan_stmts_for_ivar_channel_caps(stmts : Array(CIR::Stmt), owner : String) : Nil
      stmts.each do |stmt|
        if stmt.kind == "ivar_assign" && (target = stmt.target) && (expr = stmt.expr)
          if cap = parse_channel_new_capacity(expr)
            record_ivar_cap(owner, target, cap)
          end
        end
        scan_stmts_for_ivar_channel_caps(stmt.body, owner)
        scan_stmts_for_ivar_channel_caps(stmt.else_body, owner)
        scan_stmts_for_ivar_channel_caps(stmt.ensure_body, owner)
      end
    end

    private def collect_local_channel_caps(stmts : Array(CIR::Stmt), local_caps : Hash(String, Int32)) : Nil
      stmts.each do |stmt|
        if stmt.kind == "assign" && (target = stmt.target) && (expr = stmt.expr)
          if !target.starts_with?('@') && !target.starts_with?('$') && !target.includes?('[')
            if cap = parse_channel_new_capacity(expr)
              if existing = local_caps[target]?
                local_caps[target] = Math.min(existing, cap)
              else
                local_caps[target] = cap
              end
            end
          end
        end
        collect_local_channel_caps(stmt.body, local_caps)
        collect_local_channel_caps(stmt.else_body, local_caps)
        collect_local_channel_caps(stmt.ensure_body, local_caps)
      end
    end

    private def simple_channel_getter_ivar(fn : CIR::Function) : String?
      return nil unless fn.params.empty?
      return nil unless fn.body.size == 1
      stmt = fn.body.first
      expr = case stmt.kind
             when "expr", "return"
               stmt.expr
             else
               nil
             end
      return nil unless expr && expr.kind == "ivar" && (ivar_name = expr.name)
      return ivar_name if channel_type?(fn.return_type) || channel_type?(expr.type_name)
      nil
    end

    private def compute_try_send_propagators : Nil
      @try_send_propagators.clear

      # Seed direct tail-returning try_send?/try_send propagators.
      @mod.functions.each do |fn|
        next unless fn.return_type == "Bool" || fn.return_type == "Unknown"
        local_caps = {} of String => Int32
        collect_local_channel_caps(fn.body, local_caps)

        tail_exprs(fn.body).each do |expr|
          if info = direct_try_send_issue(expr, fn, local_caps)
            @try_send_propagators[fn.id] = info
            break
          end
        end
      end

      # Propagate transitively through wrapper functions that tail-return a propagator.
      changed = true
      while changed
        changed = false
        @mod.functions.each do |fn|
          next if @try_send_propagators.has_key?(fn.id)
          next unless fn.return_type == "Bool" || fn.return_type == "Unknown"

          tail_exprs(fn.body).each do |expr|
            next unless expr.kind == "call"
            callees = resolve_callees(expr, fn.owner)
            if prop = callees.compact_map { |c| @try_send_propagators[c.id]? }.first?
              @try_send_propagators[fn.id] = prop
              changed = true
              break
            end
          end
        end
      end
    end

    private def compute_failure_bool_fns : Nil
      @failure_bool_fns.clear

      # Base case: non-predicate mutating `: Bool` methods with both explicit true and false returns.
      @mod.functions.each do |fn|
        next unless candidate_failure_bool_fn?(fn)
        has_true, has_false = scan_explicit_bool_returns(fn.body)
        next unless has_true && has_false
        next unless function_mutates_or_effects?(fn)
        @failure_bool_fns << fn.id
      end

      # Fixed point: non-predicate `: Bool` methods tail-returning a failure-bool function.
      changed = true
      while changed
        changed = false
        @mod.functions.each do |fn|
          next if @failure_bool_fns.includes?(fn.id)
          next unless candidate_failure_bool_fn?(fn)

          delegates = tail_exprs(fn.body).any? do |expr|
            next false unless expr.kind == "call"
            callees = resolve_callees(expr, fn.owner)
            !callees.empty? && callees.all? { |c| @failure_bool_fns.includes?(c.id) }
          end
          if delegates
            @failure_bool_fns << fn.id
            changed = true
          end
        end
      end
    end

    private def candidate_failure_bool_fn?(fn : CIR::Function) : Bool
      return false unless fn.return_type == "Bool"
      return false if fn.name.ends_with?('?') || fn.name.ends_with?('=')
      return false if fn.name == "initialize" || fn.name == "finalize"
      return false unless fn.name =~ /\A[a-z_]/
      true
    end

    private def scan_explicit_bool_returns(stmts : Array(CIR::Stmt)) : Tuple(Bool, Bool)
      has_true = false
      has_false = false

      # Check tail expressions of the function body (including sync/if/try_ensure tails).
      tail_exprs(stmts).each do |expr|
        if expr.kind == "lit_bool"
          val = expr.value.try(&.as_bool?)
          unless val.nil?
            has_true = true if val
            has_false = true unless val
          end
        end
      end

      # Check explicit `return true` / `return false` statements anywhere in the body.
      t2, f2 = scan_stmts_for_return_bools(stmts)
      {has_true || t2, has_false || f2}
    end

    private def scan_stmts_for_return_bools(stmts : Array(CIR::Stmt)) : Tuple(Bool, Bool)
      has_true = false
      has_false = false
      stmts.each do |stmt|
        if stmt.kind == "return"
          if expr = stmt.expr
            if expr.kind == "lit_bool"
              val = expr.value.try(&.as_bool?)
              unless val.nil?
                has_true = true if val
                has_false = true unless val
              end
            end
          end
        end
        # Do not cross into spawned fibers when looking for returns from the enclosing method.
        next if stmt.kind == "spawn"
        bt, bf = scan_stmts_for_return_bools(stmt.body)
        et, ef = scan_stmts_for_return_bools(stmt.else_body)
        has_true ||= bt || et
        has_false ||= bf || ef
        if expr = stmt.expr
          xt, xf = scan_expr_for_return_bools(expr)
          has_true ||= xt
          has_false ||= xf
        end
        if cond = stmt.cond
          ct, cf = scan_expr_for_return_bools(cond)
          has_true ||= ct
          has_false ||= cf
        end
      end
      {has_true, has_false}
    end

    private def scan_expr_for_return_bools(expr : CIR::Expr) : Tuple(Bool, Bool)
      has_true = false
      has_false = false
      if t = expr.target
        tt, tf = scan_expr_for_return_bools(t)
        has_true ||= tt
        has_false ||= tf
      end
      expr.args.each do |arg|
        at, af = scan_expr_for_return_bools(arg)
        has_true ||= at
        has_false ||= af
      end
      if blk = expr.inlined_block
        bt, bf = scan_stmts_for_return_bools(blk)
        has_true ||= bt
        has_false ||= bf
      end
      {has_true, has_false}
    end

    private def function_mutates_or_effects?(fn : CIR::Function) : Bool
      fn.effects.each do |eff|
        return true if eff == CIR::Effect::LocalMut || eff == CIR::Effect::SharedMut || eff == CIR::Effect::CanYield
      end
      stmts_mutate?(fn.body)
    end

    private def stmts_mutate?(stmts : Array(CIR::Stmt)) : Bool
      stmts.any? do |stmt|
        return true if stmt.kind == "ivar_assign" || stmt.kind == "sync"
        if stmt.kind == "assign"
          if target = stmt.target
            return true if target.starts_with?('@') || target.starts_with?('$') || target.includes?('[')
          end
        end
        (stmt.cond.try { |c| expr_mutates?(c) } || false) ||
          (stmt.expr.try { |e| expr_mutates?(e) } || false) ||
          stmts_mutate?(stmt.body) ||
          stmts_mutate?(stmt.else_body) ||
          stmts_mutate?(stmt.ensure_body)
      end
    end

    private def expr_mutates?(expr : CIR::Expr) : Bool
      if expr.kind == "call"
        if name = expr.name
          return true if MUTATING_METHODS.includes?(name) || name.ends_with?('!')
        end
      end
      return true if expr.target.try { |t| expr_mutates?(t) }
      return true if expr.args.any? { |a| expr_mutates?(a) }
      if blk = expr.inlined_block
        return true if stmts_mutate?(blk)
      end
      false
    end

    private def tail_exprs(stmts : Array(CIR::Stmt)) : Array(CIR::Expr)
      result = [] of CIR::Expr
      collect_tail_exprs(stmts, result)
      result
    end

    private def collect_tail_exprs(stmts : Array(CIR::Stmt), result : Array(CIR::Expr)) : Nil
      collect_non_tail_returns(stmts, result)
      return if stmts.empty?
      last = stmts.last
      case last.kind
      when "expr"
        if expr = last.expr
          collect_expr_tails(expr, result)
        end
      when "if"
        collect_tail_exprs_only(last.body, result)
        collect_tail_exprs_only(last.else_body, result)
      when "sync"
        collect_tail_exprs_only(last.body, result)
      when "try_ensure"
        collect_tail_exprs_only(last.body, result)
        collect_tail_exprs_only(last.else_body, result)
      end
    end

    private def collect_tail_exprs_only(stmts : Array(CIR::Stmt), result : Array(CIR::Expr)) : Nil
      return if stmts.empty?
      last = stmts.last
      case last.kind
      when "expr", "return"
        if expr = last.expr
          collect_expr_tails(expr, result)
        end
      when "if"
        collect_tail_exprs_only(last.body, result)
        collect_tail_exprs_only(last.else_body, result)
      when "sync"
        collect_tail_exprs_only(last.body, result)
      when "try_ensure"
        collect_tail_exprs_only(last.body, result)
        collect_tail_exprs_only(last.else_body, result)
      end
    end

    private def collect_non_tail_returns(stmts : Array(CIR::Stmt), result : Array(CIR::Expr)) : Nil
      stmts.each do |stmt|
        if stmt.kind == "return"
          if expr = stmt.expr
            collect_expr_tails(expr, result)
          end
        end
        next if stmt.kind == "spawn"
        collect_non_tail_returns(stmt.body, result)
        collect_non_tail_returns(stmt.else_body, result)
        if expr = stmt.expr
          if blk = expr.inlined_block
            collect_non_tail_returns(blk, result)
          end
        end
        if cond = stmt.cond
          if blk = cond.inlined_block
            collect_non_tail_returns(blk, result)
          end
        end
      end
    end

    private def collect_expr_tails(expr : CIR::Expr, result : Array(CIR::Expr)) : Nil
      case expr.kind
      when "if"
        expr.args.each { |branch| collect_expr_tails(branch, result) }
      when "call"
        if expr.name == "synchronize" && (blk = expr.inlined_block)
          collect_tail_exprs_only(blk, result)
        else
          result << expr
        end
      else
        result << expr
      end
    end

    private def scan_stmt_list(
      stmts : Array(CIR::Stmt),
      fn : CIR::Function,
      local_caps : Hash(String, Int32),
      value_used : Bool,
    ) : Nil
      stmts.each_with_index do |stmt, idx|
        used = (idx == stmts.size - 1) ? value_used : false
        scan_stmt(stmt, fn, local_caps, used)
      end
    end

    private def scan_stmt(
      stmt : CIR::Stmt,
      fn : CIR::Function,
      local_caps : Hash(String, Int32),
      value_used : Bool,
    ) : Nil
      case stmt.kind
      when "assign", "ivar_assign", "return", "break", "next", "yield", "raise"
        if expr = stmt.expr
          scan_expr(expr, fn, local_caps, value_used: true)
        end
      when "if"
        if cond = stmt.cond
          scan_expr(cond, fn, local_caps, value_used: true)
        end
        scan_stmt_list(stmt.body, fn, local_caps, value_used)
        scan_stmt_list(stmt.else_body, fn, local_caps, value_used)
      when "while"
        if cond = stmt.cond
          if stmt.body.empty?
            emit_if_try_send_issue(cond, fn, local_caps)
          end
          scan_expr(cond, fn, local_caps, value_used: true)
        end
        scan_stmt_list(stmt.body, fn, local_caps, value_used: false)
      when "sync"
        scan_stmt_list(stmt.body, fn, local_caps, value_used)
      when "spawn"
        scan_stmt_list(stmt.body, fn, local_caps, value_used: false)
      when "try_ensure"
        scan_stmt_list(stmt.body, fn, local_caps, value_used)
        scan_stmt_list(stmt.else_body, fn, local_caps, value_used)
        scan_stmt_list(stmt.ensure_body, fn, local_caps, value_used: false)
      when "empty_rescue"
        rescued = (stmt.target || "").strip
        is_broad = rescued.empty? || rescued.split(',').any? { |t| t.strip.lstrip(':').in?("Exception", "StandardError") }
        if is_broad
          label = rescued.empty? ? "bare `rescue`" : "`rescue #{rescued}`"
          add_diagnostic(
            code: CODE_EMPTY_RESCUE,
            severity: "warning",
            message: "#{CODE_EMPTY_RESCUE} in #{fn.id}: empty #{label} silently swallows exceptions without logging, re-raising, or returning a fallback.",
            span: stmt.span,
          )
        end
      when "expr"
        if expr = stmt.expr
          scan_expr(expr, fn, local_caps, value_used: value_used)
        end
      else
        if cond = stmt.cond
          scan_expr(cond, fn, local_caps, value_used: true)
        end
        if expr = stmt.expr
          scan_expr(expr, fn, local_caps, value_used: value_used)
        end
        scan_stmt_list(stmt.body, fn, local_caps, value_used: false)
        scan_stmt_list(stmt.else_body, fn, local_caps, value_used: false)
        scan_stmt_list(stmt.ensure_body, fn, local_caps, value_used: false)
      end
    end

    private def scan_expr(
      expr : CIR::Expr,
      fn : CIR::Function,
      local_caps : Hash(String, Int32),
      value_used : Bool,
    ) : Nil
      if !value_used
        if expr.kind == "if"
          if cond = expr.target
            scan_expr(cond, fn, local_caps, value_used: true)
          end
          expr.args.each { |branch| scan_expr(branch, fn, local_caps, value_used: false) }
          return
        end

        if emit_if_try_send_issue(expr, fn, local_caps)
          # emitted CH001
        elsif expr.kind == "call" && expr.type_name == "Bool" && (cname = expr.name)
          callees = resolve_callees(expr, fn.owner)
          if !callees.empty? && callees.all? { |c| @failure_bool_fns.includes?(c.id) }
            target_id = callees.first.id
            add_diagnostic(
              code: CODE_IGNORED_FAILURE_BOOL,
              severity: "warning",
              message: "#{CODE_IGNORED_FAILURE_BOOL} in #{fn.id}: discarded Bool failure return from mutating method `#{target_id}`. Handle the false path explicitly or assign `_ = ...` to opt out.",
              span: expr.span,
            )
          end
        end
      end

      if target = expr.target
        scan_expr(target, fn, local_caps, value_used: true)
      end
      expr.args.each do |arg|
        scan_expr(arg, fn, local_caps, value_used: true)
      end
      if blk = expr.inlined_block
        blk_used = if expr.kind == "call"
                     cname = expr.name || ""
                     if cname == "synchronize"
                       value_used
                     elsif VOID_ITERATORS.includes?(cname) || expr.type_name == "Nil" || expr.type_name == "Void"
                       false
                     else
                       true
                     end
                   else
                     true
                   end
        scan_stmt_list(blk, fn, local_caps, value_used: blk_used)
      end
    end

    private def emit_if_try_send_issue(
      expr : CIR::Expr,
      fn : CIR::Function,
      local_caps : Hash(String, Int32),
    ) : Bool
      if info = direct_try_send_issue(expr, fn, local_caps)
        cap_desc = format_capacity_reason(info)
        add_diagnostic(
          code: CODE_IGNORED_TRY_SEND,
          severity: "error",
          message: "#{CODE_IGNORED_TRY_SEND} in #{fn.id}: discarded `#{expr.name}` result on #{info.channel_label} (#{cap_desc}). Signal can be silently lost if no receiver is waiting; check the Bool return or use a buffered coalescing channel (e.g. Channel(Nil).new(1)).",
          span: expr.span,
        )
        return true
      end
      if expr.kind == "call" && expr.type_name.in?({"Bool", "Unknown"}) && (cname = expr.name)
        callees = resolve_callees(expr, fn.owner)
        if prop = callees.compact_map { |c| @try_send_propagators[c.id]? }.first?
          origin_loc = "#{prop.origin_span.file}:#{prop.origin_span.line}"
          add_diagnostic(
            code: CODE_IGNORED_TRY_SEND,
            severity: "error",
            message: "#{CODE_IGNORED_TRY_SEND} in #{fn.id}: discarded result of `#{cname}` which propagates `try_send?`/`try_send` from #{prop.origin_fn_id} (#{origin_loc}) on #{prop.channel_label} (#{format_capacity_reason(prop)}). Check the returned Bool or synchronize signaling with state transitions.",
            span: expr.span,
          )
          return true
        end
      end
      false
    end

    private def direct_try_send_issue(
      expr : CIR::Expr,
      fn : CIR::Function,
      local_caps : Hash(String, Int32),
    ) : TrySendInfo?
      return nil unless expr.kind == "call"
      return nil unless expr.name.in?({"try_send?", "try_send"})
      target = expr.target
      return nil unless target && channel_type?(target.type_name)

      cap = resolve_channel_capacity(target, fn.owner, local_caps)
      return nil if coalescing_signal?(expr, cap)

      label = format_channel_label(target)
      reason = if cap.nil?
                 "unknown capacity"
               elsif cap == 0
                 "unbuffered (capacity=0)"
               else
                 "buffered (capacity=#{cap}) with non-signal payload"
               end
      TrySendInfo.new(
        channel_label: label,
        capacity: cap,
        reason: reason,
        origin_fn_id: fn.id,
        origin_span: expr.span,
      )
    end

    private def coalescing_signal?(expr : CIR::Expr, cap : Int32?) : Bool
      return false unless cap && cap >= 1
      return false unless expr.args.size == 1
      arg = expr.args.first
      arg.kind.in?({"lit_nil", "lit_bool"}) || arg.type_name.in?({"Nil", "Bool"})
    end

    private def format_capacity_reason(info : TrySendInfo) : String
      info.reason
    end

    private def format_channel_label(target : CIR::Expr) : String
      case target.kind
      when "ivar", "var", "cvar", "global"
        target.name || target.type_name
      when "call"
        if name = target.name
          if recv = target.target
            "#{format_channel_label(recv)}.#{name}"
          else
            name
          end
        else
          target.type_name
        end
      else
        target.type_name
      end
    end

    private def resolve_channel_capacity(
      target : CIR::Expr,
      owner : String,
      local_caps : Hash(String, Int32),
    ) : Int32?
      case target.kind
      when "var"
        if name = target.name
          return local_caps[name]?
        end
      when "ivar"
        if name = target.name
          return @ivar_channel_caps[{owner, name}]?
        end
      when "call"
        if target.args.empty? && (name = target.name)
          recv_types = if recv = target.target
                         normalize_type_members(recv.type_name, owner)
                       else
                         [owner]
                       end
          recv_types.each do |rt|
            ivar_name = @channel_getters[{rt, name}]? || "@#{name}"
            if cap = @ivar_channel_caps[{rt, ivar_name}]?
              return cap
            end
          end
          # Namespace fallback for virtual/module receivers calling a getter.
          recv_types.each do |rt|
            next unless rt == "Unknown" || target.target.try(&.type_name.ends_with?('+')) || @types_by_name[rt]?.try(&.kind) == CIR::TypeKind::Module
            prefix = namespace_prefix(rt == "Unknown" ? owner : rt)
            matches = @channel_getters.select { |(gowner, gname), _| gname == name && gowner.starts_with?(prefix) }
            caps = matches.compact_map { |(gowner, _), ivar_name| @ivar_channel_caps[{gowner, ivar_name}]? }
            if caps.empty?
              ivar_fallback = "@#{name}"
              @ivar_channel_caps.each do |(gowner, ivar_name), cap|
                caps << cap if ivar_name == ivar_fallback && gowner.starts_with?(prefix)
              end
            end
            uniq_caps = caps.uniq
            return uniq_caps.first if uniq_caps.size == 1
          end
        end
      end
      nil
    end

    private def parse_channel_new_capacity(expr : CIR::Expr) : Int32?
      return nil unless expr.kind == "call" && expr.name == "new"
      is_channel = if target = expr.target
                     channel_type?(target.name || "") || channel_type?(target.type_name)
                   else
                     channel_type?(expr.type_name)
                   end
      return nil unless is_channel
      return 0 if expr.args.empty?
      first = expr.args.first
      if first.kind == "lit_int"
        if raw = first.value
          return raw.as_s?.try(&.to_i?) || raw.as_i64?.try { |v| (v >= Int32::MIN && v <= Int32::MAX) ? v.to_i32 : nil }
        end
      end
      nil
    end

    private def channel_type?(type_name : String) : Bool
      return false if type_name.empty?
      type_name.split('|').any? do |member|
        cleaned = member.strip.lstrip(':').rstrip('+')
        cleaned == "Channel" || cleaned.starts_with?("Channel(") || cleaned.starts_with?("Channel.class")
      end
    end

    private def resolve_callees(expr : CIR::Expr, caller_owner : String) : Array(CIR::Function)
      call_name = expr.name
      return [] of CIR::Function unless call_name

      recv_types = if target = expr.target
                     if target.name == "self" && target.type_name == "Unknown"
                       [caller_owner]
                     else
                       normalize_type_members(target.type_name, caller_owner)
                     end
                   else
                     [caller_owner]
                   end

      resolved = [] of CIR::Function
      seen_ids = Set(String).new

      recv_types.each do |rt|
        if exact = @fns_by_owner_name[{rt, call_name}]?
          selected = exact.size > 1 ? narrow_overloads(exact, expr.args) : exact
          selected.each do |fn|
            next if seen_ids.includes?(fn.id)
            seen_ids << fn.id
            resolved << fn
          end
          next
        end

        # Fallback for abstract/module/virtual receivers (e.g., interface module -> concrete class).
        raw_tname = expr.target.try(&.type_name) || ""
        is_poly = rt == "Unknown" || raw_tname.ends_with?('+') || @types_by_name[rt]?.try(&.kind) == CIR::TypeKind::Module
        next unless is_poly
        if candidates = @fns_by_name[call_name]?
          prefix = namespace_prefix(rt == "Unknown" ? caller_owner : rt)
          scoped = candidates.select { |fn| fn.owner.starts_with?(prefix) }
          selected = scoped.size > 1 ? narrow_overloads(scoped, expr.args) : scoped
          selected.each do |fn|
            next if seen_ids.includes?(fn.id)
            seen_ids << fn.id
            resolved << fn
          end
        end
      end

      resolved
    end

    private def narrow_overloads(candidates : Array(CIR::Function), args : Array(CIR::Expr)) : Array(CIR::Function)
      arity_matched = candidates.select { |fn| fn.params.size == args.size }
      if arity_matched.empty?
        arity_matched = candidates.select { |fn| fn.params.count { |p| !p.name.empty? } == args.size }
      end
      return candidates if arity_matched.empty?
      return arity_matched if arity_matched.size == 1

      type_matched = arity_matched.select do |fn|
        fn.params.size == args.size && fn.params.zip(args).all? do |param, arg|
          param.type_name == "Unknown" || arg.type_name == "Unknown" ||
            param.type_name.lstrip(':') == arg.type_name.lstrip(':')
        end
      end
      type_matched.empty? ? arity_matched : type_matched
    end

    private def normalize_type_members(raw : String, fallback : String) : Array(String)
      return [fallback] if raw.empty?
      members = [] of String
      raw.split('|').each do |part|
        cleaned = part.strip.lstrip(':').rstrip('+')
        cleaned = cleaned.rchop(":Module") if cleaned.ends_with?(":Module")
        cleaned = cleaned.rchop(".class") if cleaned.ends_with?(".class")
        next if cleaned.empty? || cleaned == "Nil"
        members << cleaned
      end
      members.empty? ? [fallback] : members.uniq
    end

    private def namespace_prefix(type_name : String) : String
      if idx = type_name.index("::")
        type_name[0, idx + 2]
      else
        type_name
      end
    end

    private def add_diagnostic(code : String, severity : String, message : String, span : CIR::Span) : Nil
      key = {code, span.file, span.line, span.column, message}
      return if @seen_diags.includes?(key)
      @seen_diags << key
      @diagnostics << CIR::Diagnostic.new(
        code: code,
        severity: severity,
        message: message,
        span: span,
      )
    end
  end
end
