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

    def self.check(mod : CIR::Module) : Array(CIR::Diagnostic)
      diagnostics = [] of CIR::Diagnostic
      mod.functions.each do |fn|
        fn.body.each do |stmt|
          scan_stmt(stmt, fn.id, diagnostics)
        end
      end
      diagnostics.sort_by! { |d| {d.span.file, d.span.line, d.span.column, d.code, d.message} }
      diagnostics
    end

    def self.valid?(mod : CIR::Module) : Bool
      check(mod).empty?
    end

    private def self.scan_stmt(
      stmt : CIR::Stmt,
      fn_id : String,
      diagnostics : Array(CIR::Diagnostic),
    ) : Nil
      if cond = stmt.cond
        scan_expr(cond, fn_id, diagnostics)
      end
      if expr = stmt.expr
        scan_expr(expr, fn_id, diagnostics)
      end
      stmt.body.each { |s| scan_stmt(s, fn_id, diagnostics) }
      stmt.else_body.each { |s| scan_stmt(s, fn_id, diagnostics) }
      stmt.ensure_body.each { |s| scan_stmt(s, fn_id, diagnostics) }
    end

    private def self.scan_expr(
      expr : CIR::Expr,
      fn_id : String,
      diagnostics : Array(CIR::Diagnostic),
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
        scan_expr(target, fn_id, diagnostics)
      end
      expr.args.each { |arg| scan_expr(arg, fn_id, diagnostics) }
      if block = expr.inlined_block
        block.each { |s| scan_stmt(s, fn_id, diagnostics) }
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
