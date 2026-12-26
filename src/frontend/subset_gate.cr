require "../cir"

module CrystalVerifier::Frontend
  # Static SubsetGate pass over CIR modules.
  #
  # Rejects constructs outside the verifiable Crystal subset — currently
  # mutating `Hash.new { |h, k| ... }` default blocks (SG001_MUTATING_HASH_DEFAULT),
  # which violate read-purity by mutating state on lookup.
  module SubsetGate
    CODE_MUTATING_HASH_DEFAULT = "SG001_MUTATING_HASH_DEFAULT"

    MUTATING_METHODS = Set{
      "[]=",
      "store",
      "put_if_absent",
      "push",
      "<<",
      "pop",
      "shift",
      "unshift",
      "concat",
      "delete",
      "delete_at",
      "clear",
      "update",
      "replace",
      "insert",
      "add",
      "add?",
    }

    SYNC_ITER_METHODS = Set{
      "each", "each_with_index", "each_key", "each_value", "map",
      "select", "reject", "find", "any?", "all?", "none?", "count",
      "times", "upto", "downto", "step", "tap", "try",
    }

    def self.check(mod : CIR::Module, escaping_only : Bool = false) : Array(CIR::Diagnostic)
      diagnostics = [] of CIR::Diagnostic
      mod.functions.each do |fn|
        non_escaping = escaping_only ? collect_non_escaping_locals(fn) : nil
        fn.body.each do |stmt|
          scan_stmt(stmt, fn.id, diagnostics, non_escaping)
        end
      end
      diagnostics.sort_by! { |d| {d.span.file, d.span.line, d.span.column, d.code, d.message} }
      diagnostics
    end

    def self.valid?(mod : CIR::Module) : Bool
      check(mod).empty?
    end

    private def self.collect_non_escaping_locals(fn : CIR::Function) : Set(String)
      candidates = Set(String).new
      escaping = Set(String).new
      aliases = {} of String => Set(String)

      fn.params.each do |p|
        escaping << p.name
      end

      scan_escape_stmts(fn.body, candidates, escaping, aliases, in_non_sync_block: false)
      # If the function may return a value, check implicit tail expression of the body.
      if fn.return_type != "Nil" && fn.return_type != "::Nil"
        mark_tail_escapes(fn.body, escaping)
      end

      changed = true
      while changed
        changed = false
        aliases.each do |lhs, rhs_vars|
          next unless escaping.includes?(lhs)
          rhs_vars.each do |rv|
            if escaping.add?(rv)
              changed = true
            end
          end
        end
      end

      candidates.reject { |v| escaping.includes?(v) }.to_set
    end

    private def self.mark_tail_escapes(stmts : Array(CIR::Stmt), escaping : Set(String)) : Nil
      last = stmts.last?
      return unless last
      case last.kind
      when "expr"
        if expr = last.expr
          mark_expr_vars_escaping(expr, escaping) if expr.kind == "var"
        end
      when "if"
        mark_tail_escapes(last.body, escaping)
        mark_tail_escapes(last.else_body, escaping)
      end
    end

    private def self.scan_escape_stmts(
      stmts : Array(CIR::Stmt),
      candidates : Set(String),
      escaping : Set(String),
      aliases : Hash(String, Set(String)),
      in_non_sync_block : Bool,
    ) : Nil
      stmts.each do |stmt|
        case stmt.kind
        when "spawn"
          mark_expr_vars_escaping(stmt.expr.not_nil!, escaping) if stmt.expr
          scan_escape_stmts(stmt.body, candidates, escaping, aliases, in_non_sync_block: true)
          next
        when "channel_send", "return", "raise", "break"
          mark_expr_vars_escaping(stmt.expr.not_nil!, escaping) if stmt.expr
          next
        when "ivar_assign"
          mark_expr_vars_escaping(stmt.expr.not_nil!, escaping) if stmt.expr
          next
        when "assign"
          if target = stmt.target
            if target.starts_with?('@') || target.starts_with?('$') || target.includes?('[')
              mark_expr_vars_escaping(stmt.expr.not_nil!, escaping) if stmt.expr
            elsif expr = stmt.expr
              if mutating_hash_default_block?(expr)
                candidates << target
                escaping << target if in_non_sync_block
              elsif expr.kind == "var" && (rname = expr.name)
                (aliases[target] ||= Set(String).new) << rname
                escaping << rname if in_non_sync_block
              else
                scan_escape_expr(expr, candidates, escaping, aliases, in_non_sync_block)
              end
              next
            end
          end
        end

        scan_escape_expr(stmt.cond.not_nil!, candidates, escaping, aliases, in_non_sync_block) if stmt.cond
        scan_escape_expr(stmt.expr.not_nil!, candidates, escaping, aliases, in_non_sync_block) if stmt.expr
        scan_escape_stmts(stmt.body, candidates, escaping, aliases, in_non_sync_block)
        scan_escape_stmts(stmt.else_body, candidates, escaping, aliases, in_non_sync_block)
        scan_escape_stmts(stmt.ensure_body, candidates, escaping, aliases, in_non_sync_block)
      end
    end

    private def self.scan_escape_expr(
      expr : CIR::Expr,
      candidates : Set(String),
      escaping : Set(String),
      aliases : Hash(String, Set(String)),
      in_non_sync_block : Bool,
    ) : Nil
      if expr.kind == "var" && (name = expr.name)
        escaping << name if in_non_sync_block
        return
      end

      if expr.kind == "call"
        if target = expr.target
          # A local hash used strictly as the receiver of a call (outside a non-sync closure)
          # does not escape unless the call itself returns/aliases it into an escaping slot.
          if target.kind == "var" && (tname = target.name)
            escaping << tname if in_non_sync_block
          else
            scan_escape_expr(target, candidates, escaping, aliases, in_non_sync_block)
          end
        end
        # Passing a local hash as an argument conservatively escapes it.
        expr.args.each do |arg|
          if arg.kind == "var" && (aname = arg.name)
            escaping << aname
          else
            scan_escape_expr(arg, candidates, escaping, aliases, in_non_sync_block)
          end
        end
        if block = expr.inlined_block
          child_non_sync = in_non_sync_block || !SYNC_ITER_METHODS.includes?(expr.name || "")
          scan_escape_stmts(block, candidates, escaping, aliases, child_non_sync)
        end
        return
      end

      if target = expr.target
        scan_escape_expr(target, candidates, escaping, aliases, in_non_sync_block)
      end
      expr.args.each { |arg| scan_escape_expr(arg, candidates, escaping, aliases, in_non_sync_block) }
      if block = expr.inlined_block
        scan_escape_stmts(block, candidates, escaping, aliases, in_non_sync_block: true)
      end
    end

    private def self.mark_expr_vars_escaping(expr : CIR::Expr, escaping : Set(String)) : Nil
      if expr.kind == "var" && (name = expr.name)
        escaping << name
      end
      mark_expr_vars_escaping(expr.target.not_nil!, escaping) if expr.target
      expr.args.each { |arg| mark_expr_vars_escaping(arg, escaping) }
      if block = expr.inlined_block
        block.each { |s| mark_stmt_vars_escaping(s, escaping) }
      end
    end

    private def self.mark_stmt_vars_escaping(stmt : CIR::Stmt, escaping : Set(String)) : Nil
      mark_expr_vars_escaping(stmt.cond.not_nil!, escaping) if stmt.cond
      mark_expr_vars_escaping(stmt.expr.not_nil!, escaping) if stmt.expr
      stmt.body.each { |s| mark_stmt_vars_escaping(s, escaping) }
      stmt.else_body.each { |s| mark_stmt_vars_escaping(s, escaping) }
      stmt.ensure_body.each { |s| mark_stmt_vars_escaping(s, escaping) }
    end

    private def self.scan_stmt(
      stmt : CIR::Stmt,
      fn_id : String,
      diagnostics : Array(CIR::Diagnostic),
      non_escaping : Set(String)? = nil,
    ) : Nil
      if stmt.kind == "assign" && (ne = non_escaping) && (target = stmt.target) && ne.includes?(target)
        if (expr = stmt.expr) && mutating_hash_default_block?(expr)
          # Suppress SG001 for strictly method-local, non-escaping Hash.new default block.
          if block = expr.inlined_block
            block.each { |s| scan_stmt(s, fn_id, diagnostics, non_escaping) }
          end
          return
        end
      end
      if cond = stmt.cond
        scan_expr(cond, fn_id, diagnostics, non_escaping)
      end
      if expr = stmt.expr
        scan_expr(expr, fn_id, diagnostics, non_escaping)
      end
      stmt.body.each { |s| scan_stmt(s, fn_id, diagnostics, non_escaping) }
      stmt.else_body.each { |s| scan_stmt(s, fn_id, diagnostics, non_escaping) }
      stmt.ensure_body.each { |s| scan_stmt(s, fn_id, diagnostics, non_escaping) }
    end

    private def self.scan_expr(
      expr : CIR::Expr,
      fn_id : String,
      diagnostics : Array(CIR::Diagnostic),
      non_escaping : Set(String)? = nil,
    ) : Nil
      if mutating_hash_default_block?(expr)
        span = expr.span
        diagnostics << CIR::Diagnostic.new(
          code: CODE_MUTATING_HASH_DEFAULT,
          severity: "error",
          message: "#{CODE_MUTATING_HASH_DEFAULT} at #{span} in #{fn_id}: mutating Hash.new default block is forbidden (mutates state on read). Replace with an explicit fetch/has_key? check or initialize entries on write.",
          span: span,
        )
      end

      if target = expr.target
        scan_expr(target, fn_id, diagnostics, non_escaping)
      end
      expr.args.each { |arg| scan_expr(arg, fn_id, diagnostics, non_escaping) }
      if block = expr.inlined_block
        block.each { |s| scan_stmt(s, fn_id, diagnostics, non_escaping) }
      end
    end

    private def self.mutating_hash_default_block?(expr : CIR::Expr) : Bool
      return false unless hash_new_call?(expr)
      block = expr.inlined_block
      return false unless block && !block.empty?
      block.any? { |s| stmt_mutates?(s) }
    end

    private def self.hash_new_call?(expr : CIR::Expr) : Bool
      return false unless expr.kind == "call" && expr.name == "new"
      if target = expr.target
        tname = target.name
        return true if tname && hash_type_name?(tname)
        return true if hash_type_name?(target.type_name)
        false
      else
        hash_type_name?(expr.type_name)
      end
    end

    private def self.hash_type_name?(raw : String) : Bool
      normalized = raw.lstrip(':')
      normalized == "Hash" ||
        normalized == "Hash.class" ||
        normalized.starts_with?("Hash(")
    end

    private def self.stmt_mutates?(stmt : CIR::Stmt) : Bool
      return true if stmt.kind == "ivar_assign"
      if stmt.kind == "assign"
        if target = stmt.target
          return true if target.includes?('[') || target.starts_with?('@') || target.starts_with?('$')
        end
      end
      if cond = stmt.cond
        return true if expr_mutates?(cond)
      end
      if expr = stmt.expr
        return true if expr_mutates?(expr)
      end
      stmt.body.any? { |s| stmt_mutates?(s) } ||
        stmt.else_body.any? { |s| stmt_mutates?(s) } ||
        stmt.ensure_body.any? { |s| stmt_mutates?(s) }
    end

    private def self.expr_mutates?(expr : CIR::Expr) : Bool
      if expr.kind == "call"
        if name = expr.name
          return true if MUTATING_METHODS.includes?(name) || name.ends_with?('!')
        end
      end
      if target = expr.target
        return true if expr_mutates?(target)
      end
      return true if expr.args.any? { |a| expr_mutates?(a) }
      if block = expr.inlined_block
        return true if block.any? { |s| stmt_mutates?(s) }
      end
      false
    end
  end
end
