require "json"
require "../cir"
require "./value_lowering"

module CrystalVerifier::Backend
  # Automated spec-free verification condition generator for CIR modules.
  # Emits individual panic-freedom obligations for checked arithmetic,
  # division/modulo, slice/array indexing, checked casts, not-nil assertions,
  # and checked union downcasts, attaches dominating path preconditions as
  # Lean 4 hypotheses, and parses `lake env lean` failures into
  # JSON-serializable GapReport entries with `bv_decide` counterexamples.
  module VCGen
    TARGET_OPS = Set{
      CIR::PrimOp::AddChecked,
      CIR::PrimOp::SubChecked,
      CIR::PrimOp::MulChecked,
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

    CAST_TARGET_TYPES = {
      "to_i8"   => "Int8",
      "to_i16"  => "Int16",
      "to_i32"  => "Int32",
      "to_i64"  => "Int64",
      "to_i128" => "Int128",
      "to_u8"   => "UInt8",
      "to_u16"  => "UInt16",
      "to_u32"  => "UInt32",
      "to_u64"  => "UInt64",
      "to_u128" => "UInt128",
    }

    ARITH_DIV_OPS = Set{
      CIR::PrimOp::AddChecked,
      CIR::PrimOp::SubChecked,
      CIR::PrimOp::MulChecked,
      CIR::PrimOp::FloorDiv,
      CIR::PrimOp::FloorMod,
      CIR::PrimOp::TruncDiv,
      CIR::PrimOp::TruncMod,
    }

    NON_INT_PREFIXES = {
      "Array(", "Hash(", "Set(", "Deque(", "Pointer(", "Slice(", "Range(",
      "IO", "Big", "Tuple(", "NamedTuple(", "Proc(", "Channel(",
    }

    private struct PathGuard
      getter kind : String
      getter lhs : String
      getter rhs : String
      getter val : Int64

      def initialize(@kind : String, @lhs : String, @rhs : String = "", @val : Int64 = 0_i64)
      end

      def references?(var_name : String) : Bool
        @lhs == var_name || (!@rhs.empty? && @rhs == var_name)
      end
    end

    struct VCObligation
      include JSON::Serializable

      property id : String
      property fn_id : String
      property op : CIR::PrimOp
      property span : CIR::Span
      property lean_theorem : String
      property preconditions : Array(String) = [] of String

      def initialize(
        @id : String,
        @fn_id : String,
        @op : CIR::PrimOp,
        @span : CIR::Span,
        @lean_theorem : String,
        @preconditions : Array(String) = [] of String,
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
      )
      end

      def location : String
        "#{@file}:#{@line}:#{@column}"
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

      def initialize(
        @lean_file : String,
        @total_vcs : Int32,
        @discharged_vcs : Int32,
        @failed_vcs : Int32,
        @exit_code : Int32,
        @gaps : Array(GapEntry),
        @raw_output : String,
      )
      end
    end

    def self.generate(mod : CIR::Module) : Array(VCObligation)
      obligations = [] of VCObligation
      mod.functions.each do |fn|
        next if fn.id == "<main>" || fn.is_main == true
        obligations.concat(generate_for_function(fn))
      end
      obligations
    end

    def self.generate_for_function(fn : CIR::Function) : Array(VCObligation)
      obligations = [] of VCObligation
      vt = collect_var_types(fn)
      guards = Set(PathGuard).new
      fn.params.each do |p|
        if !p.type_name.empty? && p.type_name != "Unknown" && !nilable_type?(p.type_name)
          guards << PathGuard.new("non_nil", p.name)
        end
      end
      counter = 0
      collect_from_stmts(fn, fn.body, vt, guards, obligations) { counter += 1; counter - 1 }
      obligations
    end

    private def self.collect_from_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      vt : Hash(String, String),
      guards : Set(PathGuard),
      obligations : Array(VCObligation),
      &next_idx : -> Int32
    ) : Bool
      stmts.each do |stmt|
        case stmt.kind
        when "if"
          if cond = stmt.cond
            collect_from_expr(fn, cond, vt, guards, obligations, &next_idx)
            then_guards = guards.dup
            else_guards = guards.dup
            apply_cond_guards(cond, then_guards, positive: true)
            apply_cond_guards(cond, else_guards, positive: false)
            then_exits = collect_from_stmts(fn, stmt.body, vt, then_guards, obligations, &next_idx)
            else_exits = collect_from_stmts(fn, stmt.else_body, vt, else_guards, obligations, &next_idx)
            if then_exits && !else_exits
              replace_guards(guards, else_guards)
            elsif else_exits && !then_exits
              replace_guards(guards, then_guards)
            elsif !then_exits && !else_exits
              replace_guards(guards, then_guards & else_guards)
            end
            return true if then_exits && else_exits
            next
          end
        when "return", "raise", "break"
          if expr = stmt.expr
            collect_from_expr(fn, expr, vt, guards, obligations, &next_idx)
          end
          return true
        when "assign", "ivar_assign"
          if expr = stmt.expr
            collect_from_expr(fn, expr, vt, guards, obligations, &next_idx)
            if target = stmt.target
              drop_guards_for(guards, target)
              if val = parse_int_lit(expr)
                guards << PathGuard.new("eq_lit", target, val: val)
                guards << PathGuard.new("non_nil", target)
              elsif expr.kind.in?("lit_string", "lit_bool") || (expr.kind == "call" && expr.name == "new")
                guards << PathGuard.new("non_nil", target)
              elsif expr.kind != "lit_nil" && !expr.type_name.empty? && expr.type_name != "Unknown" && !nilable_type?(expr.type_name)
                guards << PathGuard.new("non_nil", target)
              end
            end
          end
          next
        when "yield"
          drop_shared_non_nil_guards(guards)
          next
        end

        if cond = stmt.cond
          collect_from_expr(fn, cond, vt, guards, obligations, &next_idx)
        end
        if expr = stmt.expr
          collect_from_expr(fn, expr, vt, guards, obligations, &next_idx)
        end
        collect_from_stmts(fn, stmt.body, vt, guards.dup, obligations, &next_idx)
        collect_from_stmts(fn, stmt.else_body, vt, guards.dup, obligations, &next_idx)
        collect_from_stmts(fn, stmt.ensure_body, vt, guards.dup, obligations, &next_idx)
      end
      false
    end

    private def self.collect_from_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      guards : Set(PathGuard),
      obligations : Array(VCObligation),
      &next_idx : -> Int32
    ) : Nil
      if expr.kind == "if"
        if cond = expr.target
          collect_from_expr(fn, cond, vt, guards, obligations, &next_idx)
          then_guards = guards.dup
          else_guards = guards.dup
          apply_cond_guards(cond, then_guards, positive: true)
          apply_cond_guards(cond, else_guards, positive: false)
          if then_expr = expr.args[0]?
            collect_from_expr(fn, then_expr, vt, then_guards, obligations, &next_idx)
          end
          if else_expr = expr.args[1]?
            collect_from_expr(fn, else_expr, vt, else_guards, obligations, &next_idx)
          end
          return
        end
      end

      if expr.kind == "call" && yielding_call?(expr)
        drop_shared_non_nil_guards(guards)
      end

      if target = expr.target
        collect_from_expr(fn, target, vt, guards, obligations, &next_idx)
      end
      expr.args.each { |arg| collect_from_expr(fn, arg, vt, guards, obligations, &next_idx) }
      if block = expr.inlined_block
        collect_from_stmts(fn, block, vt, guards.dup, obligations, &next_idx)
      end

      if expr.kind == "prim"
        if op = expr.op
          if TARGET_OPS.includes?(op) && !should_skip_op?(fn, expr, op, vt)
            idx = next_idx.call
            vc_id = build_vc_id(fn.id, idx, op)
            theorem, preconditions = build_theorem(vc_id, fn, expr, op, vt, guards)
            obligations << VCObligation.new(
              id: vc_id,
              fn_id: fn.id,
              op: op,
              span: expr.span,
              lean_theorem: theorem,
              preconditions: preconditions,
            )
          end
        end
      end
    end

    private def self.should_skip_op?(fn : CIR::Function, expr : CIR::Expr, op : CIR::PrimOp, vt : Hash(String, String)) : Bool
      if ARITH_DIV_OPS.includes?(op)
        lhs = expr.target || expr.args[0]?
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        lhs_t = lhs ? resolve_type(lhs, vt) : ""
        rhs_t = rhs ? resolve_type(rhs, vt) : ""
        return true if lhs && (lhs.kind == "lit_string" || lhs_t == "String")
        et = expr.type_name
        if !et.empty? && et != "Unknown" && !ValueLowering::INT_WIDTHS.has_key?(et)
          return true
        end
        if op.in?(CIR::PrimOp::FloorDiv, CIR::PrimOp::TruncDiv, CIR::PrimOp::FloorMod, CIR::PrimOp::TruncMod)
          if op.in?(CIR::PrimOp::FloorMod, CIR::PrimOp::TruncMod)
            return true if !lhs_t.empty? && lhs_t != "Unknown" && !ValueLowering::INT_WIDTHS.has_key?(lhs_t)
            return true if !rhs_t.empty? && rhs_t != "Unknown" && !ValueLowering::INT_WIDTHS.has_key?(rhs_t)
            return true if (et.empty? || et == "Unknown") && (lhs_t.empty? || lhs_t == "Unknown") && (rhs_t.empty? || rhs_t == "Unknown") && (fn.return_type == "String" || fn.return_type == "::String")
          end
          if rhs && rhs.kind == "const" && rhs.value.try(&.to_s) != "0"
            return true
          end
          if rhs && rhs.name.try(&.includes?("SizeOf"))
            return true
          end
        end
      elsif op == CIR::PrimOp::IntCastChecked
        dst_t = resolve_cast_dest_type(expr)
        return true if !dst_t.empty? && dst_t != "Unknown" && !ValueLowering::INT_WIDTHS.has_key?(dst_t)
      end
      false
    end

    private def self.replace_guards(dst : Set(PathGuard), src : Set(PathGuard)) : Nil
      dst.clear
      src.each { |g| dst << g }
    end

    private def self.drop_guards_for(guards : Set(PathGuard), var_name : String) : Nil
      guards.reject! { |g| g.references?(var_name) }
    end

    private def self.drop_shared_non_nil_guards(guards : Set(PathGuard)) : Nil
      guards.reject! { |g| g.kind == "non_nil" && g.lhs.starts_with?('@') }
    end

    private def self.yielding_call?(expr : CIR::Expr) : Bool
      mname = expr.name || ""
      recv_name = expr.target.try(&.name) || ""
      recv_type = expr.target.try(&.type_name) || ""
      mname.in?("sleep", "receive", "receive?", "gets", "read_line", "connect") ||
        (mname == "yield" && recv_name == "Fiber") ||
        (mname == "send" && recv_type.includes?("Channel")) ||
        (mname == "wait" && recv_type.includes?("WaitGroup"))
    end

    private def self.apply_cond_guards(cond : CIR::Expr, guards : Set(PathGuard), positive : Bool) : Nil
      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolNot && (inner = cond.args.first?)
        apply_cond_guards(inner, guards, positive: !positive)
        return
      end

      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolAnd && positive
        cond.args.each { |a| apply_cond_guards(a, guards, positive: true) }
        return
      end

      if cond.kind.in?("var", "ivar", "cvar") && (n = cond.name)
        guards << PathGuard.new("non_nil", n) if positive
        return
      end

      if cond.kind == "call" && (m = cond.name)
        recv_name = cond.target.try(&.name)
        return unless recv_name
        if m == "nil?" && !positive
          guards << PathGuard.new("non_nil", recv_name)
        elsif m == "zero?"
          guards << PathGuard.new(positive ? "eq_lit" : "neq_lit", recv_name, val: 0_i64)
        end
        return
      end

      if cond.kind == "prim" && (op = cond.op)
        lhs = cond.target || cond.args[0]?
        rhs = cond.target ? cond.args[0]? : cond.args[1]?
        return unless lhs && rhs

        if op == CIR::PrimOp::UnionTagCheck
          if lhs_name = lhs.name
            tag = rhs.value.try(&.as_s?) || ""
            if (tag == "Nil" || tag == "::Nil") && !positive
              guards << PathGuard.new("non_nil", lhs_name)
            elsif !tag.empty? && tag != "Nil" && tag != "::Nil" && positive
              guards << PathGuard.new("non_nil", lhs_name)
            end
          end
          return
        end

        lhs_val = parse_int_lit(lhs)
        rhs_val = parse_int_lit(rhs)
        lhs_name = lhs.name
        rhs_name = rhs.name

        if lhs_name && rhs_val
          add_cmp_lit_guard(guards, op, lhs_name, rhs_val, positive)
        elsif rhs_name && lhs_val
          add_cmp_lit_guard(guards, flip_cmp(op), rhs_name, lhs_val, positive)
        elsif lhs_name && rhs_name
          add_cmp_var_guard(guards, op, lhs_name, rhs_name, positive)
        end
      end
    end

    private def self.flip_cmp(op : CIR::PrimOp) : CIR::PrimOp
      case op
      when CIR::PrimOp::Lt  then CIR::PrimOp::Gt
      when CIR::PrimOp::Lte then CIR::PrimOp::Gte
      when CIR::PrimOp::Gt  then CIR::PrimOp::Lt
      when CIR::PrimOp::Gte then CIR::PrimOp::Lte
      else                       op
      end
    end

    private def self.add_cmp_lit_guard(
      guards : Set(PathGuard),
      op : CIR::PrimOp,
      var_name : String,
      val : Int64,
      positive : Bool,
    ) : Nil
      kind = case op
             when CIR::PrimOp::Eq  then positive ? "eq_lit" : "neq_lit"
             when CIR::PrimOp::Neq then positive ? "neq_lit" : "eq_lit"
             when CIR::PrimOp::Lt  then positive ? "lt_lit" : "gte_lit"
             when CIR::PrimOp::Lte then positive ? "lte_lit" : "gt_lit"
             when CIR::PrimOp::Gt  then positive ? "gt_lit" : "lte_lit"
             when CIR::PrimOp::Gte then positive ? "gte_lit" : "lt_lit"
             else                       return
             end
      guards << PathGuard.new(kind, var_name, val: val)
    end

    private def self.add_cmp_var_guard(
      guards : Set(PathGuard),
      op : CIR::PrimOp,
      lhs_name : String,
      rhs_name : String,
      positive : Bool,
    ) : Nil
      case op
      when CIR::PrimOp::Lt
        guards << (positive ? PathGuard.new("var_lt", lhs_name, rhs: rhs_name) : PathGuard.new("var_lte", rhs_name, rhs: lhs_name))
      when CIR::PrimOp::Lte
        guards << (positive ? PathGuard.new("var_lte", lhs_name, rhs: rhs_name) : PathGuard.new("var_lt", rhs_name, rhs: lhs_name))
      when CIR::PrimOp::Gt
        guards << (positive ? PathGuard.new("var_lt", rhs_name, rhs: lhs_name) : PathGuard.new("var_lte", lhs_name, rhs: rhs_name))
      when CIR::PrimOp::Gte
        guards << (positive ? PathGuard.new("var_lte", rhs_name, rhs: lhs_name) : PathGuard.new("var_lt", lhs_name, rhs: rhs_name))
      end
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

    private def self.resolve_type(expr : CIR::Expr, vt : Hash(String, String)) : String
      return expr.type_name if !expr.type_name.empty? && expr.type_name != "Unknown"
      if n = expr.name
        return vt[n]? || ""
      end
      ""
    end

    private def self.resolve_cast_dest_type(expr : CIR::Expr) : String
      return expr.type_name if !expr.type_name.empty? && expr.type_name != "Unknown"
      if m = expr.name
        return CAST_TARGET_TYPES[m]? || ""
      end
      ""
    end

    private def self.parse_int_lit(expr : CIR::Expr) : Int64?
      return nil unless expr.kind == "lit_int"
      if raw = expr.value
        raw.as_i64? || raw.to_s.gsub('_', "").to_i64?
      end
    end

    private def self.bv_lit(val : Int64, width : Int32) : String
      if val >= 0
        "#{val}##{width}"
      else
        "(BitVec.ofInt #{width} (#{val}))"
      end
    end

    private def self.bv_int_min_hex(width : Int32) : String
      hex = (1_u128 << (width - 1)).to_s(16)
      "0x#{hex}##{width}"
    end

    private def self.bv_all_ones_hex(width : Int32) : String
      mask = width >= 128 ? UInt128::MAX : ((1_u128 << width) - 1)
      "0x#{mask.to_s(16)}##{width}"
    end

    private def self.bv_operand(
      expr : CIR::Expr?,
      fallback_name : String,
      width : Int32,
      signed : Bool,
      params : Array(String),
      seen_params : Set(String),
      param_info : Hash(String, {Int32, Bool}),
      raw_to_ident : Hash(String, String),
    ) : String
      if e = expr
        case e.kind
        when "lit_int"
          if val = parse_int_lit(e)
            return bv_lit(val, width)
          end
        when "var", "ivar", "cvar"
          if raw_name = e.name
            ident = sanitize_lean_var(raw_name.lstrip('@'), fallback_name)
            unless seen_params.includes?(ident)
              seen_params << ident
              params << "(#{ident} : BitVec #{width})"
              param_info[ident] = {width, signed}
            end
            raw_to_ident[raw_name] = ident
            return ident
          end
        end
      end

      unless seen_params.includes?(fallback_name)
        seen_params << fallback_name
        params << "(#{fallback_name} : BitVec #{width})"
        param_info[fallback_name] = {width, signed}
      end
      fallback_name
    end

    private def self.sanitize_lean_var(name : String, fallback : String) : String
      clean = ValueLowering.sanitize_ident(name)
      return fallback if clean.empty?
      return "v_#{clean}" if clean[0].ascii_number?
      clean
    end

    private def self.build_theorem(
      vc_id : String,
      fn : CIR::Function,
      expr : CIR::Expr,
      op : CIR::PrimOp,
      vt : Hash(String, String),
      guards : Set(PathGuard),
    ) : {String, Array(String)}
      op_type = op == CIR::PrimOp::IntCastChecked ? resolve_cast_dest_type(expr) : expr.type_name
      width, signed = int_width_and_signed(op_type)
      params = [] of String
      seen = Set(String).new
      param_info = {} of String => {Int32, Bool}
      raw_to_ident = {} of String => String
      preconditions = [] of String

      header = "-- Source: #{expr.span} (#{fn.id} : #{op})"
      prop = case op
             when CIR::PrimOp::AddChecked
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = bv_operand(lhs_expr, "a", width, signed, params, seen, param_info, raw_to_ident)
               b = bv_operand(rhs_expr, "b", width, signed, params, seen, param_info, raw_to_ident)
               if signed
                 "¬ ((#{a}).msb = (#{b}).msb ∧ (#{a} + #{b}).msb ≠ (#{a}).msb)"
               else
                 "BitVec.ule #{a} (#{a} + #{b})"
               end
             when CIR::PrimOp::SubChecked
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = bv_operand(lhs_expr, "a", width, signed, params, seen, param_info, raw_to_ident)
               b = bv_operand(rhs_expr, "b", width, signed, params, seen, param_info, raw_to_ident)
               if signed
                 "¬ ((#{a}).msb ≠ (#{b}).msb ∧ (#{a} - #{b}).msb ≠ (#{a}).msb)"
               else
                 "BitVec.ule #{b} #{a}"
               end
             when CIR::PrimOp::MulChecked
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = bv_operand(lhs_expr, "a", width, signed, params, seen, param_info, raw_to_ident)
               b = bv_operand(rhs_expr, "b", width, signed, params, seen, param_info, raw_to_ident)
               dw = width * 2
               if signed
                 "((#{a}).signExtend #{dw} * (#{b}).signExtend #{dw}) = (#{a} * #{b}).signExtend #{dw}"
               else
                 "((#{a}).zeroExtend #{dw} * (#{b}).zeroExtend #{dw}) = (#{a} * #{b}).zeroExtend #{dw}"
               end
             when CIR::PrimOp::FloorDiv, CIR::PrimOp::TruncDiv
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = bv_operand(lhs_expr, "a", width, signed, params, seen, param_info, raw_to_ident)
               b = bv_operand(rhs_expr, "b", width, signed, params, seen, param_info, raw_to_ident)
               if signed
                 "#{b} ≠ 0##{width} ∧ ¬ (#{a} = #{bv_int_min_hex(width)} ∧ #{b} = #{bv_all_ones_hex(width)})"
               else
                 "#{b} ≠ 0##{width}"
               end
             when CIR::PrimOp::FloorMod, CIR::PrimOp::TruncMod
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               b = bv_operand(rhs_expr, "b", width, signed, params, seen, param_info, raw_to_ident)
               "#{b} ≠ 0##{width}"
             when CIR::PrimOp::SliceIndexChecked
               idx_expr = expr.args[0]?
               len_expr = expr.args[1]?
               idx = bv_operand(idx_expr, "i", 32, true, params, seen, param_info, raw_to_ident)
               len = bv_operand(len_expr, "s_len", 32, true, params, seen, param_info, raw_to_ident)
               "BitVec.ult #{idx} #{len}"
             when CIR::PrimOp::ArrayIndexSignedChecked
               idx_expr = expr.args[0]?
               len_expr = expr.args[1]?
               idx = bv_operand(idx_expr, "i", 32, true, params, seen, param_info, raw_to_ident)
               len = bv_operand(len_expr, "a_len", 32, true, params, seen, param_info, raw_to_ident)
               "BitVec.sle 0#32 #{len} → (BitVec.sle (-#{len}) #{idx} ∧ BitVec.slt #{idx} #{len})"
             when CIR::PrimOp::IntCastChecked
               src_expr = expr.target || expr.args[0]?
               src_type = src_expr ? resolve_type(src_expr, vt) : ""
               src_w, src_signed = src_type.empty? ? {64, true} : int_width_and_signed(src_type)
               x = bv_operand(src_expr, "x", src_w, src_signed, params, seen, param_info, raw_to_ident)
               if src_w > width || (src_signed && !signed)
                 if signed
                   if src_signed
                     min_v = (1_u128 << (width - 1))
                     max_v = min_v - 1
                     "BitVec.sle (BitVec.ofInt #{src_w} (-#{min_v})) #{x} ∧ BitVec.sle #{x} (BitVec.ofInt #{src_w} #{max_v})"
                   else
                     max_v = ((1_u128 << (width - 1)) - 1)
                     "BitVec.ule #{x} #{max_v}##{src_w}"
                   end
                 else
                   max_v = ((1_u128 << width) - 1)
                   if src_signed
                     if src_w > width
                       "BitVec.sle (BitVec.ofInt #{src_w} 0) #{x} ∧ BitVec.sle #{x} (BitVec.ofInt #{src_w} #{max_v})"
                     else
                       "BitVec.sle (BitVec.ofInt #{src_w} 0) #{x}"
                     end
                   else
                     "BitVec.ule #{x} #{max_v}##{src_w}"
                   end
                 end
               else
                 "#{x} = #{x}"
               end
             when CIR::PrimOp::NotNilChecked
               params << "(opt_val : Option Unit)"
               operand = expr.target || expr.args[0]?
               if (op_name = operand.try(&.name)) && guards.any? { |g| g.kind == "non_nil" && g.lhs == op_name }
                 preconditions << "opt_val.isSome = true"
               end
               "opt_val.isSome = true"
             when CIR::PrimOp::UnionDowncastChecked
               params << "(u : CrystalVerifier.Union2 Unit Unit)"
               "u.isLeft = true"
             else
               "True"
             end

      if op != CIR::PrimOp::NotNilChecked && op != CIR::PrimOp::UnionDowncastChecked
        attach_bv_preconditions(guards, raw_to_ident, param_info, preconditions)
      end

      hyp_params = [] of String
      preconditions.uniq!.sort!.each_with_index do |pred, i|
        hyp_params << "(h_guard_#{i} : #{pred})"
      end

      all_params = params + hyp_params
      sig = all_params.empty? ? "" : " " + all_params.join(" ")
      theorem = "#{header}\ntheorem #{vc_id}#{sig} :\n    #{prop} := by\n  crystal_vc"
      {theorem, preconditions}
    end

    private def self.attach_bv_preconditions(
      guards : Set(PathGuard),
      raw_to_ident : Hash(String, String),
      param_info : Hash(String, {Int32, Bool}),
      preconditions : Array(String),
    ) : Nil
      guards.each do |g|
        next if g.kind == "non_nil"
        lhs_ident = raw_to_ident[g.lhs]?
        next unless lhs_ident
        info = param_info[lhs_ident]?
        next unless info
        w, signed = info

        if g.kind.in?("var_lt", "var_lte")
          rhs_ident = raw_to_ident[g.rhs]?
          next unless rhs_ident
          rhs_info = param_info[rhs_ident]?
          next unless rhs_info && rhs_info[0] == w
          if g.kind == "var_lt"
            preconditions << (signed ? "BitVec.slt #{lhs_ident} #{rhs_ident}" : "BitVec.ult #{lhs_ident} #{rhs_ident}")
          else
            preconditions << (signed ? "BitVec.sle #{lhs_ident} #{rhs_ident}" : "BitVec.ule #{lhs_ident} #{rhs_ident}")
          end
        else
          # Skip negative literal comparisons on unsigned BitVecs.
          next if !signed && g.val < 0
          lit = bv_lit(g.val, w)
          pred = case g.kind
                 when "eq_lit"  then "#{lhs_ident} = #{lit}"
                 when "neq_lit" then "#{lhs_ident} ≠ #{lit}"
                 when "lt_lit"  then signed ? "BitVec.slt #{lhs_ident} #{lit}" : "BitVec.ult #{lhs_ident} #{lit}"
                 when "lte_lit" then signed ? "BitVec.sle #{lhs_ident} #{lit}" : "BitVec.ule #{lhs_ident} #{lit}"
                 when "gt_lit"  then signed ? "BitVec.slt #{lit} #{lhs_ident}" : "BitVec.ult #{lit} #{lhs_ident}"
                 when "gte_lit" then signed ? "BitVec.sle #{lit} #{lhs_ident}" : "BitVec.ule #{lit} #{lhs_ident}"
                 else                nil
                 end
          preconditions << pred if pred
        end
      end
    end

    private def self.nilable_type?(t : String) : Bool
      t.ends_with?('?') || t.includes?("Nil")
    end

    private def self.collect_var_types(fn : CIR::Function) : Hash(String, String)
      vt = {} of String => String
      fn.params.each { |p| vt[p.name] = p.type_name unless p.type_name.empty? || p.type_name == "Unknown" }
      scan_vt(fn.body, vt)
      vt
    end

    private def self.scan_vt(stmts : Array(CIR::Stmt), vt : Hash(String, String)) : Nil
      stmts.each do |s|
        if (t = s.target) && (e = s.expr) && !e.type_name.empty? && e.type_name != "Unknown"
          vt[t] ||= e.type_name
        end
        scan_vt_expr(s.cond.not_nil!, vt) if s.cond
        scan_vt_expr(s.expr.not_nil!, vt) if s.expr
        scan_vt(s.body, vt)
        scan_vt(s.else_body, vt)
        scan_vt(s.ensure_body, vt)
      end
    end

    private def self.scan_vt_expr(e : CIR::Expr, vt : Hash(String, String)) : Nil
      scan_vt_expr(e.target.not_nil!, vt) if e.target
      e.args.each { |a| scan_vt_expr(a, vt) }
      scan_vt(e.inlined_block.not_nil!, vt) if e.inlined_block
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

            if ob
              entries << GapEntry.new(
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
              )
            else
              entries << GapEntry.new(
                vc_id: thm_name || "unknown",
                fn_id: "unknown",
                op: "unknown",
                file: diag_file,
                line: lean_line,
                column: lean_col,
                lean_file: diag_file,
                lean_line: lean_line,
                lean_column: lean_col,
                message: full_msg,
                counterexample: counterexample,
              )
            end
            next
          end
        end
        i += 1
      end

      failed_ids = entries.map(&.vc_id).uniq
      failed_count = entries.size
      total = obligations.size
      discharged = {total - failed_ids.count { |id| by_id.has_key?(id) }, 0}.max

      GapReport.new(
        lean_file: lean_file,
        total_vcs: total,
        discharged_vcs: discharged,
        failed_vcs: failed_count,
        exit_code: exit_code,
        gaps: entries,
        raw_output: output,
      )
    end

    private def self.extract_counterexample(msg_lines : Array(String)) : String?
      return nil unless msg_lines.any?(&.includes?("counterexample"))
      assign_lines = [] of String
      capture = false
      msg_lines.each do |l|
        if l.includes?("consider the following assignment:")
          capture = true
          next
        end
        if capture
          stripped = l.strip
          assign_lines << stripped unless stripped.empty?
        end
      end
      return assign_lines.join(", ") unless assign_lines.empty?
      msg_lines.join("\n").strip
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

    def self.default_lean_dir : String
      cwd_lean = File.expand_path("lean", Dir.current)
      return cwd_lean if Dir.exists?(cwd_lean)
      File.expand_path("../../lean", __DIR__)
    end
  end
end
