require "../cir"
require "./value_lowering"

module CrystalVerifier::Backend
  # Desugars CIR while/break/next/early-return control flow into Lean 4 `whileFuel`
  # and `LoopSignal` combinators, preserving copy-on-pass value semantics.
  module ControlFlow
    def self.lower_stmt(stmt : CIR::Stmt, fuel : Int32 = 1024) : String
      case stmt.kind
      when "while"
        cond = stmt.cond ? lower_expr(stmt.cond.not_nil!) : "false"
        body = stmt.body.map { |s| lower_stmt(s, fuel) }.join("\n      ")
        <<-LEAN
          CrystalVerifier.whileFuel #{fuel} state (fun state => #{cond}) (fun state => do
            #{body}
            pure (.cont state))
          LEAN
      when "break"
        "pure (.brk state)"
      when "next"
        "pure (.cont state)"
      when "return"
        val = stmt.expr ? lower_expr(stmt.expr.not_nil!) : "()"
        "pure (.ret state (#{val}))"
      when "yield_inline"
        body = stmt.body.map { |s| lower_stmt(s, fuel) }.join("\n  ")
        "-- inlined #{stmt.target}\n  #{body}"
      when "if"
        cond = stmt.cond ? lower_expr(stmt.cond.not_nil!) : "false"
        t = stmt.body.map { |s| lower_stmt(s, fuel) }.join("\n    ")
        e = stmt.else_body.map { |s| lower_stmt(s, fuel) }.join("\n    ")
        "if #{cond} then\n    #{t}\n  else\n    #{e}"
      when "assign"
        rhs = stmt.expr ? lower_expr(stmt.expr.not_nil!) : "()"
        "let #{stmt.target} := #{rhs}"
      else
        stmt.expr ? lower_expr(stmt.expr.not_nil!) : "()"
      end
    end

    def self.lower_expr(expr : CIR::Expr) : String
      case expr.kind
      when "lit_int"
        expr.value.try(&.to_s) || "0"
      when "lit_bool"
        expr.value.try(&.to_s) || "false"
      when "lit_nil"
        "none"
      when "var", "ivar"
        (expr.name || "x").lstrip('@')
      when "prim"
        if op = expr.op
          fn = ValueLowering.lower_prim_op(op, expr.type_name)
          args = expr.args.map { |a| "(#{lower_expr(a)})" }.join(" ")
          "#{fn} #{args}"
        else
          "()"
        end
      else
        expr.name || "()"
      end
    end
  end
end
