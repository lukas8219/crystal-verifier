require "json"
require "../cir"
require "./value_lowering"
require "./path_env"
require "./counterexample_decoder"

module CrystalVerifier::Backend
  # Path-sensitive verification condition generator for CIR modules.
  # Propagates dominant branch guards, early-exit returns/raises, short-circuit
  # boolean operators, assignments (`clamp`, `min`, `max`, `.size`, aliases),
  # and contracts (`@[Requires]`, `@[Invariant]`) into Lean 4 theorems, then
  # decodes `bv_decide` counterexamples back into Crystal literals.
  module VCGen
    TARGET_OPS = Set{
      CIR::PrimOp::AddChecked,
      CIR::PrimOp::SubChecked,
      CIR::PrimOp::MulChecked,
      CIR::PrimOp::NegChecked,
      CIR::PrimOp::FloorDiv,
      CIR::PrimOp::FloorMod,
      CIR::PrimOp::TruncDiv,
      CIR::PrimOp::TruncMod,
      CIR::PrimOp::SliceIndexChecked,
      CIR::PrimOp::ArrayIndexSignedChecked,
      CIR::PrimOp::IntCastChecked,
      CIR::PrimOp::NotNilChecked,
      CIR::PrimOp::UnionDowncastChecked,
    }

    struct VCObligation
      include JSON::Serializable

      property id : String
      property fn_id : String
      property op : CIR::PrimOp
      property span : CIR::Span
      property lean_theorem : String
      property active_guards : Array(String) = [] of String
      property param_types : Hash(String, Tuple(String, String)) = {} of String => Tuple(String, String)
      property vc_signature : String = ""
      property tier : String = "B_internal"
      property priority_hint : String = "P3-P4"
      property is_unit_step_counter : Bool = false
      property has_opaque_operand : Bool = false

      def initialize(
        @id : String,
        @fn_id : String,
        @op : CIR::PrimOp,
        @span : CIR::Span,
        @lean_theorem : String,
        @active_guards : Array(String) = [] of String,
        @param_types : Hash(String, Tuple(String, String)) = {} of String => Tuple(String, String),
        @vc_signature : String = "",
        @tier : String = "B_internal",
        @priority_hint : String = "P3-P4",
        @is_unit_step_counter : Bool = false,
        @has_opaque_operand : Bool = false,
      )
      end
    end

    struct GapEntry
      include JSON::Serializable

      property vc_id : String
      property fn_id : String
      property op : String
      property file : String
      property line : Int32
      property column : Int32
      property lean_file : String
      property lean_line : Int32
      property lean_column : Int32
      property counterexample : String?
      property message : String
      property active_guards : Array(String) = [] of String
      property decoded_counterexample : Array(DecodedBinding) = [] of DecodedBinding
      property snippet : String? = nil
      property hint : String? = nil
      property tier : String = "B_internal"
      property priority_hint : String = "P3-P4"
      property vc_signature : String = ""
      property kind : String = "counterexample"

      def initialize(
        @vc_id : String,
        @fn_id : String,
        @op : String,
        @file : String,
        @line : Int32,
        @column : Int32,
        @lean_file : String,
        @lean_line : Int32,
        @lean_column : Int32,
        @message : String,
        @counterexample : String? = nil,
        @active_guards : Array(String) = [] of String,
        @decoded_counterexample : Array(DecodedBinding) = [] of DecodedBinding,
        @snippet : String? = nil,
        @hint : String? = nil,
        @tier : String = "B_internal",
        @priority_hint : String = "P3-P4",
        @vc_signature : String = "",
        @kind : String = "counterexample",
      )
      end

      def location : String
        "#{@file}:#{@line}:#{@column}"
      end
    end

    struct LeanError
      include JSON::Serializable

      property vc_id : String?
      property lean_file : String
      property lean_line : Int32
      property lean_column : Int32
      property message : String

      def initialize(
        @lean_file : String,
        @lean_line : Int32,
        @lean_column : Int32,
        @message : String,
        @vc_id : String? = nil,
      )
      end
    end

    struct GapReport
      include JSON::Serializable

      property lean_file : String
      property total_vcs : Int32
      property discharged_vcs : Int32
      property failed_vcs : Int32
      property exit_code : Int32
      property gaps : Array(GapEntry)
      property raw_output : String
      property lean_errors : Array(LeanError) = [] of LeanError

      def initialize(
        @lean_file : String,
        @total_vcs : Int32,
        @discharged_vcs : Int32,
        @failed_vcs : Int32,
        @exit_code : Int32,
        @gaps : Array(GapEntry),
        @raw_output : String,
        @lean_errors : Array(LeanError) = [] of LeanError,
      )
      end
    end

    def self.generate(
      mod : CIR::Module,
      extra_facts_by_fn : Hash(String, Array(PathFact))? = nil,
    ) : Array(VCObligation)
      obligations = [] of VCObligation
      types_by_name = {} of String => CIR::TypeDef
      mod.types.each { |td| types_by_name[td.name] = td }

      mod.functions.each do |fn|
        next if fn.id == "<main>" || fn.is_main == true
        extra = extra_facts_by_fn.try(&.[fn.id]?)
        owner_td = types_by_name[fn.owner]?
        obligations.concat(generate_for_function(fn, owner_td, extra))
      end
      obligations
    end

    def self.generate_for_function(
      fn : CIR::Function,
      owner_type : CIR::TypeDef? = nil,
      extra_facts : Array(PathFact)? = nil,
    ) : Array(VCObligation)
      obligations = [] of VCObligation
      counter = 0
      env = PathEnv.new
      fn.params.each do |p|
        env.register_var(p.name, p.type_name)
      end
      if owner = owner_type
        owner.fields.each do |f|
          env.register_var("@#{f.name.lstrip('@')}", f.type_name)
        end
        owner.class_fields.try &.each do |f|
          env.register_var(f.name, f.type_name)
        end
      end
      extra_facts.try(&.each { |f| env.add_fact(f.lean_prop, f.crystal_text, f.vars_used, f.span) })

      next_idx = -> { counter += 1; counter - 1 }
      fn.body.each do |stmt|
        env = collect_from_stmt(fn, stmt, env, obligations, next_idx)
      end
      obligations
    end

    private def self.collect_from_stmt(
      fn : CIR::Function,
      stmt : CIR::Stmt,
      env : PathEnv,
      obligations : Array(VCObligation),
      next_idx : -> Int32,
    ) : PathEnv
      case stmt.kind
      when "assign", "ivar_assign"
        if expr = stmt.expr
          collect_from_expr(fn, expr, env, obligations, next_idx, assign_target: stmt.target)
        end
        if target = stmt.target
          return env.assign(target, stmt.expr)
        end
        env
      when "if"
        if cond = stmt.cond
          collect_from_expr(fn, cond, env, obligations, next_idx)
        end
        then_env = env.assume(stmt.cond, negated: false)
        else_env = env.assume(stmt.cond, negated: true)

        stmt.body.each do |s|
          then_env = collect_from_stmt(fn, s, then_env, obligations, next_idx)
        end
        stmt.else_body.each do |s|
          else_env = collect_from_stmt(fn, s, else_env, obligations, next_idx)
        end

        then_term = PathEnv.always_terminates?(stmt.body)
        else_term = PathEnv.always_terminates?(stmt.else_body)

        if then_term && !else_term
          return env.assume(stmt.cond, negated: true) if stmt.else_body.empty?
          else_env
        elsif else_term && !then_term
          return env.assume(stmt.cond, negated: false)
        elsif then_term && else_term
          env
        else
          mutated = PathEnv.collect_assigned_vars(stmt.body)
          PathEnv.collect_assigned_vars(stmt.else_body, mutated)
          env.havoc(mutated)
        end
      when "while"
        mutated = PathEnv.collect_assigned_vars(stmt.body)
        loop_env = env.havoc(mutated)
        if cond = stmt.cond
          collect_from_expr(fn, cond, loop_env, obligations, next_idx)
        end
        body_env = loop_env.assume(stmt.cond, negated: false)
        stmt.body.each do |s|
          body_env = collect_from_stmt(fn, s, body_env, obligations, next_idx)
        end
        loop_env
      when "sync", "spawn"
        cur = env
        stmt.body.each do |s|
          cur = collect_from_stmt(fn, s, cur, obligations, next_idx)
        end
        cur
      when "try_ensure"
        cur = env
        stmt.body.each do |s|
          cur = collect_from_stmt(fn, s, cur, obligations, next_idx)
        end
        mutated = PathEnv.collect_assigned_vars(stmt.body)
        PathEnv.collect_assigned_vars(stmt.else_body, mutated)
        handler_env = env.havoc(mutated)
        stmt.else_body.each do |s|
          handler_env = collect_from_stmt(fn, s, handler_env, obligations, next_idx)
        end
        ensure_env = handler_env.dup
        stmt.ensure_body.each do |s|
          ensure_env = collect_from_stmt(fn, s, ensure_env, obligations, next_idx)
        end
        ensure_env
      else
        if cond = stmt.cond
          collect_from_expr(fn, cond, env, obligations, next_idx)
        end
        if expr = stmt.expr
          collect_from_expr(fn, expr, env, obligations, next_idx)
        end
        cur = env
        stmt.body.each { |s| cur = collect_from_stmt(fn, s, cur, obligations, next_idx) }
        stmt.else_body.each { |s| cur = collect_from_stmt(fn, s, cur, obligations, next_idx) }
        stmt.ensure_body.each { |s| cur = collect_from_stmt(fn, s, cur, obligations, next_idx) }
        cur
      end
    end

    private def self.collect_from_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      env : PathEnv,
      obligations : Array(VCObligation),
      next_idx : -> Int32,
      assign_target : String? = nil,
    ) : Nil
      # Short-circuit boolean operators propagate left condition into right operand.
      if expr.kind == "prim" && expr.op == CIR::PrimOp::BoolAnd && expr.args.size == 2
        collect_from_expr(fn, expr.args[0], env, obligations, next_idx)
        right_env = env.assume(expr.args[0], negated: false)
        collect_from_expr(fn, expr.args[1], right_env, obligations, next_idx)
        return
      elsif expr.kind == "prim" && expr.op == CIR::PrimOp::BoolOr && expr.args.size == 2
        collect_from_expr(fn, expr.args[0], env, obligations, next_idx)
        right_env = env.assume(expr.args[0], negated: true)
        collect_from_expr(fn, expr.args[1], right_env, obligations, next_idx)
        return
      end

      # Ternary / expression-level if propagates condition into each branch.
      if expr.kind == "if"
        if cond = expr.target
          collect_from_expr(fn, cond, env, obligations, next_idx)
        end
        if then_expr = expr.args[0]?
          collect_from_expr(fn, then_expr, env.assume(expr.target, negated: false), obligations, next_idx)
        end
        if else_expr = expr.args[1]?
          collect_from_expr(fn, else_expr, env.assume(expr.target, negated: true), obligations, next_idx)
        end
        return
      end

      if target = expr.target
        collect_from_expr(fn, target, env, obligations, next_idx)
      end
      expr.args.each { |arg| collect_from_expr(fn, arg, env, obligations, next_idx) }
      if block = expr.inlined_block
        cur = env
        block.each { |s| cur = collect_from_stmt(fn, s, cur, obligations, next_idx) }
      end

      if expr.kind == "prim"
        if op = expr.op
          if TARGET_OPS.includes?(op) && !should_skip_op?(expr, op, env)
            idx = next_idx.call
            vc_id = build_vc_id(fn.id, idx, op)
            theorem, active_guards, param_types, vc_sig, has_opaque = build_theorem(vc_id, fn, expr, op, env)
            is_counter = unit_step_counter?(fn, expr, op, assign_target, env)
            obligations << VCObligation.new(
              id: vc_id,
              fn_id: fn.id,
              op: op,
              span: expr.span,
              lean_theorem: theorem,
              active_guards: active_guards,
              param_types: param_types,
              vc_signature: vc_sig,
              is_unit_step_counter: is_counter,
              has_opaque_operand: has_opaque,
            )
          end
        end
      end
    end

    ARITH_DIV_OPS = Set{
      CIR::PrimOp::AddChecked,
      CIR::PrimOp::SubChecked,
      CIR::PrimOp::MulChecked,
      CIR::PrimOp::NegChecked,
      CIR::PrimOp::FloorDiv,
      CIR::PrimOp::FloorMod,
      CIR::PrimOp::TruncDiv,
      CIR::PrimOp::TruncMod,
    }

    private def self.resolve_expr_type_in_env(expr : CIR::Expr, env : PathEnv) : String
      if (expr.kind == "var" || expr.kind == "ivar") && (v = expr.name)
        ssa = env.current_ssa(v, expr.type_name)
        return env.var_types[ssa]? || expr.type_name
      end
      expr.type_name
    end

    private def self.unit_step_counter?(
      fn : CIR::Function,
      expr : CIR::Expr,
      op : CIR::PrimOp,
      assign_target : String?,
      env : PathEnv,
    ) : Bool
      return false unless op.in?(CIR::PrimOp::AddChecked, CIR::PrimOp::SubChecked)
      return false unless tgt = assign_target
      return false if tgt.empty? || tgt.starts_with?('@') || tgt.starts_with?('$')
      return false if fn.params.any? { |p| p.name == tgt }
      lhs = expr.target || expr.args[0]?
      rhs = expr.target ? expr.args[0]? : expr.args[1]?
      return false unless lhs && rhs
      lhs_key = env.extract_var_name(lhs)
      return false unless lhs_key && lhs_key == tgt
      env.eval_const_int(rhs) == BigInt.new(1)
    end

    private def self.should_skip_op?(expr : CIR::Expr, op : CIR::PrimOp, env : PathEnv) : Bool
      if ARITH_DIV_OPS.includes?(op)
        lhs = expr.target || expr.args[0]?
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        return true if lhs && lhs.kind.in?("lit_string", "lit_char", "lit_float", "string_interp")
        return true if rhs && rhs.kind.in?("lit_string", "lit_char", "lit_float", "string_interp")
        lhs_t = lhs ? resolve_expr_type_in_env(lhs, env) : ""
        rhs_t = rhs ? resolve_expr_type_in_env(rhs, env) : ""
        et = expr.type_name
        return true if !lhs_t.empty? && lhs_t != "Unknown" && !ValueLowering::INT_WIDTHS.has_key?(lhs_t)
        return true if !rhs_t.empty? && rhs_t != "Unknown" && !ValueLowering::INT_WIDTHS.has_key?(rhs_t)
        return true if !et.empty? && et != "Unknown" && !ValueLowering::INT_WIDTHS.has_key?(et)
        has_int_evidence = ValueLowering::INT_WIDTHS.has_key?(et) ||
                           ValueLowering::INT_WIDTHS.has_key?(lhs_t) ||
                           ValueLowering::INT_WIDTHS.has_key?(rhs_t) ||
                           (lhs && lhs.kind == "lit_int") ||
                           (rhs && rhs.kind == "lit_int")
        return true unless has_int_evidence

        if op.in?(CIR::PrimOp::FloorDiv, CIR::PrimOp::TruncDiv, CIR::PrimOp::FloorMod, CIR::PrimOp::TruncMod)
          if rhs && (rv = env.eval_const_int(rhs)) && rv > 0
            return true
          end
          if rhs && rhs.name.try(&.includes?("SizeOf"))
            return true
          end
          if rhs && rhs.kind == "call" && rhs.name.try(&.in?("size", "bytesize", "length")) && rhs.args.empty? && rhs.target.try(&.kind) == "const"
            return true
          end
        elsif op.in?(CIR::PrimOp::AddChecked, CIR::PrimOp::SubChecked, CIR::PrimOp::MulChecked, CIR::PrimOp::NegChecked)
          if env.eval_const_int(expr)
            return true
          end
        end
      elsif op == CIR::PrimOp::IntCastChecked
        src_expr = expr.target || expr.args[0]?
        return true if src_expr && src_expr.kind.in?("lit_string", "lit_char", "lit_float", "string_interp")
        src_t = src_expr ? resolve_expr_type_in_env(src_expr, env) : ""
        return true if !src_t.empty? && src_t != "Unknown" && !ValueLowering::INT_WIDTHS.has_key?(src_t)
        has_src_int_evidence = ValueLowering::INT_WIDTHS.has_key?(src_t) || (src_expr && src_expr.kind == "lit_int")
        return true unless has_src_int_evidence
        dst_t = expr.type_name
        return true unless ValueLowering::INT_WIDTHS.has_key?(dst_t)
        src_w, src_signed = int_width_and_signed(src_t)
        dst_w, dst_signed = int_width_and_signed(dst_t)
        narrowing = src_w > dst_w ||
                    (src_signed && !dst_signed) ||
                    (src_w == dst_w && !src_signed && dst_signed)
        return true unless narrowing
      end
      false
    end

    private def self.build_vc_id(fn_id : String, idx : Int32, op : CIR::PrimOp) : String
      "vc_#{ValueLowering.sanitize_ident(fn_id)}_#{idx}_#{op_slug(op)}"
    end

    private def self.op_slug(op : CIR::PrimOp) : String
      op.to_s.underscore
    end

    private def self.int_width_and_signed(type_name : String) : {Int32, Bool}
      ValueLowering::INT_WIDTHS[type_name]? || {32, true}
    end

    private def self.bv_int_min_hex(width : Int32) : String
      hex = (BigInt.new(1) << (width - 1)).to_s(16)
      "0x#{hex}##{width}"
    end

    private def self.bv_all_ones_hex(width : Int32) : String
      mask = (BigInt.new(1) << width) - 1
      "0x#{mask.to_s(16)}##{width}"
    end

    private def self.build_theorem(
      vc_id : String,
      fn : CIR::Function,
      expr : CIR::Expr,
      op : CIR::PrimOp,
      env : PathEnv,
    ) : Tuple(String, Array(String), Hash(String, Tuple(String, String)), String, Bool)
      width, signed = int_width_and_signed(expr.type_name)
      used_vars = Set(String).new
      param_map = {} of String => Tuple(String, String)
      extra_params = [] of String

      local_env = env.dup
      local_env.used_opaque_fallback = false
      header = "-- Source: #{expr.span} (#{fn.id} : #{op})"
      prop = case op
             when CIR::PrimOp::AddChecked
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = local_env.operand_to_lean(lhs_expr, "a", width, signed, used_vars, param_map)
               b = local_env.operand_to_lean(rhs_expr, "b", width, signed, used_vars, param_map)
               if signed
                 "¬ ((#{a}).msb = (#{b}).msb ∧ (#{a} + #{b}).msb ≠ (#{a}).msb)"
               else
                 "BitVec.ule #{a} (#{a} + #{b})"
               end
             when CIR::PrimOp::SubChecked
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = local_env.operand_to_lean(lhs_expr, "a", width, signed, used_vars, param_map)
               b = local_env.operand_to_lean(rhs_expr, "b", width, signed, used_vars, param_map)
               if signed
                 "¬ ((#{a}).msb ≠ (#{b}).msb ∧ (#{a} - #{b}).msb ≠ (#{a}).msb)"
               else
                 "BitVec.ule #{b} #{a}"
               end
             when CIR::PrimOp::MulChecked
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = local_env.operand_to_lean(lhs_expr, "a", width, signed, used_vars, param_map)
               b = local_env.operand_to_lean(rhs_expr, "b", width, signed, used_vars, param_map)
               dw = width * 2
               if signed
                 "((#{a}).signExtend #{dw} * (#{b}).signExtend #{dw}) = (#{a} * #{b}).signExtend #{dw}"
               else
                 "((#{a}).zeroExtend #{dw} * (#{b}).zeroExtend #{dw}) = (#{a} * #{b}).zeroExtend #{dw}"
               end
             when CIR::PrimOp::NegChecked
               src_expr = expr.target || expr.args[0]?
               a = local_env.operand_to_lean(src_expr, "a", width, true, used_vars, param_map)
               "#{a} ≠ #{bv_int_min_hex(width)}"
             when CIR::PrimOp::FloorDiv, CIR::PrimOp::TruncDiv
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = local_env.operand_to_lean(lhs_expr, "a", width, signed, used_vars, param_map)
               b = local_env.operand_to_lean(rhs_expr, "b", width, signed, used_vars, param_map)
               if signed
                 "#{b} ≠ 0##{width} ∧ ¬ (#{a} = #{bv_int_min_hex(width)} ∧ #{b} = #{bv_all_ones_hex(width)})"
               else
                 "#{b} ≠ 0##{width}"
               end
             when CIR::PrimOp::FloorMod, CIR::PrimOp::TruncMod
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               b = local_env.operand_to_lean(rhs_expr, "b", width, signed, used_vars, param_map)
               "#{b} ≠ 0##{width}"
             when CIR::PrimOp::SliceIndexChecked
               first_arg = expr.target || expr.args[0]?
               if first_arg && PathEnv.collection_type?(first_arg.type_name)
                 col_raw = local_env.extract_var_name(first_arg) || "s"
                 col_ssa = local_env.current_ssa(col_raw, first_arg.type_name)
                 len = PathEnv.size_var(col_ssa)
                 param_map[len] ||= {"#{col_raw}.size", "Int32"}
                 used_vars << len
                 local_env.add_fact("BitVec.sle 0#32 #{len}", "#{col_raw}.size >= 0", Set{len}, expr.span)
                 idx_expr = expr.target ? expr.args[0]? : expr.args[1]?
                 idx = local_env.operand_to_lean(idx_expr, "i", 32, true, used_vars, param_map)
                 "BitVec.sle 0#32 #{idx} ∧ BitVec.slt #{idx} #{len}"
               else
                 idx_expr = expr.args[0]?
                 len_expr = expr.args[1]?
                 idx = local_env.operand_to_lean(idx_expr, "i", 32, true, used_vars, param_map)
                 len = local_env.operand_to_lean(len_expr, "s_len", 32, true, used_vars, param_map)
                 "BitVec.ult #{idx} #{len}"
               end
             when CIR::PrimOp::ArrayIndexSignedChecked
               first_arg = expr.target || expr.args[0]?
               if first_arg && PathEnv.non_empty_split_call?(first_arg)
                 len = "split__size"
                 param_map[len] = {"split.size", "Int32"}
                 used_vars << len
                 local_env.add_fact("BitVec.sle 1#32 #{len}", "split(...).size >= 1", Set{len}, first_arg.span)
                 idx_expr = expr.target ? expr.args[0]? : expr.args[1]?
                 idx = local_env.operand_to_lean(idx_expr, "i", 32, true, used_vars, param_map)
                 "BitVec.sle 0#32 #{len} → (BitVec.sle (-#{len}) #{idx} ∧ BitVec.slt #{idx} #{len})"
               elsif first_arg && PathEnv.collection_type?(first_arg.type_name)
                 col_raw = local_env.extract_var_name(first_arg) || "arr"
                 col_ssa = local_env.current_ssa(col_raw, first_arg.type_name)
                 len = PathEnv.size_var(col_ssa)
                 param_map[len] ||= {"#{col_raw}.size", "Int32"}
                 used_vars << len
                 local_env.add_fact("BitVec.sle 0#32 #{len}", "#{col_raw}.size >= 0", Set{len}, expr.span)
                 idx_expr = expr.target ? expr.args[0]? : expr.args[1]?
                 idx = local_env.operand_to_lean(idx_expr, "i", 32, true, used_vars, param_map)
                 "BitVec.sle 0#32 #{len} → (BitVec.sle (-#{len}) #{idx} ∧ BitVec.slt #{idx} #{len})"
               else
                 idx_expr = expr.args[0]?
                 len_expr = expr.args[1]?
                 idx = local_env.operand_to_lean(idx_expr, "i", 32, true, used_vars, param_map)
                 len = local_env.operand_to_lean(len_expr, "a_len", 32, true, used_vars, param_map)
                 "BitVec.sle 0#32 #{len} → (BitVec.sle (-#{len}) #{idx} ∧ BitVec.slt #{idx} #{len})"
               end
             when CIR::PrimOp::IntCastChecked
               src_expr = expr.target || expr.args[0]?
               src_type = src_expr.try(&.type_name) || "Int64"
               if src_expr && (sraw = local_env.extract_var_name(src_expr))
                 sssa = local_env.current_ssa(sraw, src_type)
                 src_type = local_env.var_types[sssa]? || src_type
               end
               src_w, src_signed = int_width_and_signed(src_type)
               x = local_env.operand_to_lean(src_expr, "x", src_w, src_signed, used_vars, param_map)
               build_int_cast_prop(x, src_w, src_signed, width, signed)
             when CIR::PrimOp::NotNilChecked
               if (src_expr = expr.target || expr.args[0]?) && (sraw = local_env.extract_var_name(src_expr))
                 ssa = local_env.current_ssa(sraw, src_expr.type_name)
                 param_map[ssa] = {sraw, src_expr.type_name}
                 used_vars << ssa
                 extra_params << "(#{ssa} : Option Unit)"
                 eff_t = (!src_expr.type_name.empty? && src_expr.type_name != "Unknown") ? src_expr.type_name : (local_env.var_types[ssa]? || "")
                 if statically_non_nilable?(eff_t)
                   local_env.add_fact("#{ssa}.isSome = true", "#{sraw} : #{eff_t} (non-nilable)", Set{ssa}, expr.span)
                 end
                 "#{ssa}.isSome = true"
               else
                 extra_params << "(opt_val : Option Unit)"
                 param_map["opt_val"] = {"opt_val", "Nilable"}
                 "opt_val.isSome = true"
               end
             when CIR::PrimOp::UnionDowncastChecked
               if (src_expr = expr.target || expr.args[0]?) && (sraw = local_env.extract_var_name(src_expr))
                 ssa = local_env.current_ssa(sraw, src_expr.type_name)
                 param_map[ssa] = {sraw, src_expr.type_name}
                 used_vars << ssa
                 extra_params << "(#{ssa} : CrystalVerifier.Union2 Unit Unit)"
                 "#{ssa}.isLeft = true"
               else
                 extra_params << "(u : CrystalVerifier.Union2 Unit Unit)"
                 param_map["u"] = {"u", "Union"}
                 "u.isLeft = true"
               end
             else
               "True"
             end

      rel_facts = local_env.relevant_facts(used_vars)
      active_guards = rel_facts.map(&.crystal_text)

      # Collect any extra variables referenced solely in relevant path facts.
      rel_facts.each do |f|
        f.vars_used.each do |v|
          next if param_map.has_key?(v)
          vt = local_env.var_types[v]? || "Int32"
          disp = local_env.display_names[v]? || v
          param_map[v] = {disp, vt}
        end
      end

      params = [] of String
      param_map.each do |lean_id, (_disp, tname)|
        next if extra_params.any? { |ep| ep.starts_with?("(#{lean_id} :") }
        w, _s = int_width_and_signed(tname)
        params << "(#{lean_id} : BitVec #{w})"
      end
      params.concat(extra_params)

      rel_facts.each_with_index do |f, i|
        params << "(h_#{i} : #{f.lean_prop})"
      end

      # Avoid `bv_decide` crash/error on empty BitVec hypothesis set or non-BitVec types;
      # crystal_vc handles simp/omega/bv_decide/decide cleanly.
      sig = params.empty? ? "" : " " + params.join(" ")
      theorem = "#{header}\ntheorem #{vc_id}#{sig} :\n    #{prop} := by\n  crystal_vc"
      vc_sig = "#{fn.id}|#{op}|#{prop}"
      {theorem, active_guards, param_map, vc_sig, local_env.used_opaque_fallback}
    end

    private def self.build_int_cast_prop(
      x : String,
      src_w : Int32,
      src_signed : Bool,
      dst_w : Int32,
      dst_signed : Bool,
    ) : String
      if src_signed && dst_signed
        if src_w > dst_w
          min_v = BigInt.new(1) << (dst_w - 1)
          max_v = min_v - 1
          "BitVec.sle (BitVec.ofInt #{src_w} (-#{min_v})) #{x} ∧ BitVec.sle #{x} (BitVec.ofInt #{src_w} #{max_v})"
        else
          "#{x} = #{x}"
        end
      elsif !src_signed && !dst_signed
        if src_w > dst_w
          max_v = (BigInt.new(1) << dst_w) - 1
          "BitVec.ule #{x} #{max_v}##{src_w}"
        else
          "#{x} = #{x}"
        end
      elsif src_signed && !dst_signed
        if src_w > dst_w
          max_v = (BigInt.new(1) << dst_w) - 1
          "BitVec.sle 0##{src_w} #{x} ∧ BitVec.sle #{x} (BitVec.ofInt #{src_w} #{max_v})"
        else
          "BitVec.sle 0##{src_w} #{x}"
        end
      else
        # unsigned -> signed
        if src_w >= dst_w
          max_v = (BigInt.new(1) << (dst_w - 1)) - 1
          "BitVec.ule #{x} #{max_v}##{src_w}"
        else
          "#{x} = #{x}"
        end
      end
    end

    def self.run_and_report(
      lean_file : String,
      obligations : Array(VCObligation),
      lean_dir : String? = nil,
    ) : GapReport
      abs_lean_file = File.expand_path(lean_file)
      resolved_lean_dir = lean_dir || default_lean_dir
      lean_source = File.exists?(abs_lean_file) ? File.read(abs_lean_file) : ""

      home = ENV["HOME"]? || ""
      current_path = ENV["PATH"]? || ""
      elan_bin = File.join(home, ".elan", "bin")
      path_env = current_path.includes?(elan_bin) ? current_path : "#{elan_bin}:#{current_path}"

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      status = Process.run(
        "lake",
        ["env", "lean", abs_lean_file],
        env: {"PATH" => path_env},
        chdir: resolved_lean_dir,
        output: stdout_io,
        error: stderr_io,
      )

      combined = [stdout_io.to_s, stderr_io.to_s].reject(&.empty?).join("\n")
      parse_lean_output(abs_lean_file, lean_source, combined, obligations, status.exit_code)
    end

    def self.parse_lean_output(
      lean_file : String,
      lean_source : String,
      output : String,
      obligations : Array(VCObligation),
      exit_code : Int32,
    ) : GapReport
      by_id = {} of String => VCObligation
      obligations.each { |ob| by_id[ob.id] = ob }

      source_lines = lean_source.lines
      diag_header = /^(.+?):(\d+):(\d+):\s+(error|warning|info):\s*(.*)$/

      entries = [] of GapEntry
      entries_by_id = {} of String => Int32
      lean_errors = [] of LeanError
      errored_vc_ids = Set(String).new
      lines = output.lines
      i = 0
      while i < lines.size
        line = lines[i]
        if m = diag_header.match(line)
          severity = m[4]
          if severity == "error"
            diag_file = m[1]
            lean_line = m[2].to_i32
            lean_col = m[3].to_i32
            msg_lines = [m[5]]

            j = i + 1
            while j < lines.size && !diag_header.matches?(lines[j])
              msg_lines << lines[j]
              j += 1
            end
            i = j

            full_msg = msg_lines.join("\n").strip
            counterexample = extract_counterexample(msg_lines)
            thm_name = find_enclosing_theorem(source_lines, lean_line)
            ob = thm_name ? by_id[thm_name]? : nil

            if ob.nil?
              lean_errors << LeanError.new(
                lean_file: diag_file,
                lean_line: lean_line,
                lean_column: lean_col,
                message: full_msg,
                vc_id: thm_name,
              )
            elsif elaboration_error?(full_msg)
              errored_vc_ids << ob.id
              lean_errors << LeanError.new(
                lean_file: diag_file,
                lean_line: lean_line,
                lean_column: lean_col,
                message: full_msg,
                vc_id: ob.id,
              )
            else
              decoded = CounterexampleDecoder.decode(counterexample, ob.param_types)
              kind = if ob.has_opaque_operand ||
                        (ob.op.in?(CIR::PrimOp::NotNilChecked, CIR::PrimOp::UnionDowncastChecked) &&
                        (full_msg.includes?("opaque") || counterexample.try(&.includes?("isSome")) || counterexample.try(&.includes?("isLeft"))))
                       "opaque_abstraction"
                     else
                       "counterexample"
                     end
              gap = GapEntry.new(
                vc_id: ob.id,
                fn_id: ob.fn_id,
                op: ob.op.to_s,
                file: ob.span.file,
                line: ob.span.line,
                column: ob.span.column,
                lean_file: diag_file,
                lean_line: lean_line,
                lean_column: lean_col,
                message: full_msg,
                counterexample: counterexample,
                active_guards: ob.active_guards,
                decoded_counterexample: decoded,
                snippet: read_snippet(ob.span.file, ob.span.line),
                hint: CounterexampleDecoder.hint_for_op(ob.op.to_s),
                tier: ob.tier,
                priority_hint: ob.priority_hint,
                vc_signature: ob.vc_signature,
                kind: kind,
              )
              if existing_idx = entries_by_id[ob.id]?
                if entries[existing_idx].counterexample.nil? && !counterexample.nil?
                  entries[existing_idx] = gap
                end
              else
                entries_by_id[ob.id] = entries.size
                entries << gap
              end
            end
            next
          end
        end
        i += 1
      end

      unproved_ids = Set(String).new
      entries_by_id.each_key { |id| unproved_ids << id }
      errored_vc_ids.each { |id| unproved_ids << id }
      failed_count = entries.size
      total = obligations.size
      discharged = {total - unproved_ids.size, 0}.max

      GapReport.new(
        lean_file: lean_file,
        total_vcs: total,
        discharged_vcs: discharged,
        failed_vcs: failed_count,
        exit_code: exit_code,
        gaps: entries,
        raw_output: output,
        lean_errors: lean_errors,
      )
    end

    private def self.elaboration_error?(msg : String) : Bool
      return false if msg.includes?("counterexample") ||
                      msg.includes?("crystal_vc:") ||
                      msg.includes?("unsolved goals") ||
                      msg.includes?("tactic '")
      msg.includes?("unknown identifier") ||
        msg.includes?("unknown constant") ||
        msg.includes?("application type mismatch") ||
        msg.includes?("type mismatch") ||
        msg.includes?("typeclass instance problem is stuck") ||
        msg.includes?("failed to synthesize") ||
        msg.includes?("unexpected token") ||
        msg.includes?("unexpected identifier") ||
        msg.includes?("expected '")
    end

    private def self.read_snippet(file : String, line : Int32) : String?
      return nil if file.empty? || line <= 0 || !File.exists?(file)
      idx = 0
      File.each_line(file) do |content|
        idx += 1
        return content.strip if idx == line
      end
      nil
    rescue
      nil
    end

    private def self.extract_counterexample(msg_lines : Array(String)) : String?
      return nil unless msg_lines.any?(&.includes?("counterexample"))
      assign_lines = [] of String
      capture = false
      msg_lines.each do |l|
        if l.downcase.includes?("consider the following assignment:")
          capture = true
          next
        end
        if capture
          stripped = l.strip
          assign_lines << stripped unless stripped.empty?
        end
      end
      return assign_lines.join(", ") unless assign_lines.empty?
      nil
    end

    private def self.find_enclosing_theorem(source_lines : Array(String), lean_line : Int32) : String?
      return nil if source_lines.empty? || lean_line <= 0
      start_idx = {lean_line - 1, source_lines.size - 1}.min
      start_idx.downto(0) do |idx|
        if m = /^\s*(?:private\s+)?theorem\s+([A-Za-z0-9_']+)/.match(source_lines[idx])
          return m[1]
        end
      end
      nil
    end

    private def self.statically_non_nilable?(t : String) : Bool
      clean = t.strip
      return false if clean.empty? || clean == "Unknown" || clean == "Nil" || clean == "Nilable"
      return false if clean.ends_with?('?')
      return false if clean.split('|').any? { |m| m.strip.strip('(').strip(')') == "Nil" }
      true
    end

    def self.default_lean_dir : String
      cwd_lean = File.expand_path("lean", Dir.current)
      return cwd_lean if Dir.exists?(cwd_lean)
      File.expand_path("../../lean", __DIR__)
    end
  end
end
