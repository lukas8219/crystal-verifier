require "../cir"

module CrystalVerifier::Frontend
  # Inlines non-escaping yield blocks (.times, .each, .each_with_index) at the CIR level,
  # matching Crystal's per-call-site non-closure block semantics.
  module YieldInliner
    INLINABLE = {"times", "each", "each_with_index", "each_byte"}

    def self.inline_stmt(stmt : CIR::Stmt) : Array(CIR::Stmt)
      if stmt.kind == "expr" && (expr = stmt.expr)
        if expr.kind == "call" && expr.name.in?(INLINABLE) && (block = expr.inlined_block)
          return [lower_inlined_loop(expr, block)]
        end
      end
      if !stmt.body.empty?
        stmt.body = stmt.body.flat_map { |s| inline_stmt(s) }
      end
      if !stmt.else_body.empty?
        stmt.else_body = stmt.else_body.flat_map { |s| inline_stmt(s) }
      end
      [stmt]
    end

    def self.inline_function(fn : CIR::Function) : CIR::Function
      fn.body = fn.body.flat_map { |s| inline_stmt(s) }
      fn
    end

    private def self.lower_inlined_loop(expr : CIR::Expr, block : Array(CIR::Stmt)) : CIR::Stmt
      CIR::Stmt.new(
        kind: "yield_inline",
        target: expr.name,
        cond: expr.target,
        body: block.flat_map { |s| inline_stmt(s) },
        span: expr.span,
      )
    end
  end
end
