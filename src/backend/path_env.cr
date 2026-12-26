require "big"
require "../cir"
require "./value_lowering"

module CrystalVerifier::Backend
  # A single path condition fact extracted from dominant control flow,
  # assignments (clamp/min/max/size/alias), or contracts.
  struct PathFact
    property lean_prop : String
    property crystal_text : String
    property vars_used : Set(String)
    property span : CIR::Span

    def initialize(
      @lean_prop : String,
      @crystal_text : String,
      @vars_used : Set(String),
      @span : CIR::Span = CIR::Span.zero,
    )
    end
  end

  # Immutable-style lexical path environment for path-sensitive VCGen.
  # Tracks SSA variable versions (version 0 keeps base name for backwards
  # compatibility; version >= 1 appends `_vN`), known Crystal types, and
  # active path facts with cone-of-relevance filtering.
  class PathEnv
    getter ssa_ver : Hash(String, Int32)
    getter var_types : Hash(String, String)
    getter display_names : Hash(String, String)
    getter facts : Array(PathFact)
    property used_opaque_fallback : Bool = false

    def initialize(
      @ssa_ver : Hash(String, Int32) = {} of String => Int32,
      @var_types : Hash(String, String) = {} of String => String,
      @display_names : Hash(String, String) = {} of String => String,
      @facts : Array(PathFact) = [] of PathFact,
      @used_opaque_fallback : Bool = false,
    )
    end

    def dup : PathEnv
      PathEnv.new(
        ssa_ver: @ssa_ver.dup,
        var_types: @var_types.dup,
        display_names: @display_names.dup,
        facts: @facts.dup,
        used_opaque_fallback: @used_opaque_fallback,
      )
    end

    def self.sanitize_var(raw : String) : String
      clean = ValueLowering.sanitize_ident(raw.lstrip('@'))
      return "v" if clean.empty?
      return "v_#{clean}" if clean[0].ascii_number? || ValueLowering::LEAN_KEYWORDS.includes?(clean)
      clean
    end

    def self.size_var(col_ssa : String) : String
      "#{col_ssa}__size"
    end

    def self.int_info(type_name : String) : {Int32, Bool}
      ValueLowering::INT_WIDTHS[type_name]? || {32, true}
    end

    def self.int_type?(type_name : String) : Bool
      ValueLowering::INT_WIDTHS.has_key?(type_name)
    end

    def self.collection_type?(type_name : String) : Bool
      type_name.starts_with?("Slice(") ||
        type_name.starts_with?("StaticArray(") ||
        type_name == "Bytes" ||
        type_name.starts_with?("Array(") ||
        type_name.starts_with?("Deque(")
    end

    def register_var(raw_name : String, type_name : String) : String
      base = PathEnv.sanitize_var(raw_name)
      ver = @ssa_ver[base]? || 0
      ssa = ssa_name(base, ver)
      if !type_name.empty? && type_name != "Unknown"
        @var_types[ssa] = type_name
      end
      @display_names[ssa] = raw_name
      if PathEnv.collection_type?(type_name)
        sz_var = PathEnv.size_var(ssa)
        @var_types[sz_var] = "Int32"
        @display_names[sz_var] = "#{raw_name}.size"
      end
      ssa
    end

    def current_ssa(raw_name : String, type_name : String = "Unknown") : String
      base = PathEnv.sanitize_var(raw_name)
      ver = @ssa_ver[base]? || 0
      ssa = ssa_name(base, ver)
      if !type_name.empty? && type_name != "Unknown" && !@var_types.has_key?(ssa)
        @var_types[ssa] = type_name
      end
      @display_names[ssa] ||= raw_name
      ssa
    end

    def bump_var(raw_name : String, type_name : String = "Unknown") : String
      base = PathEnv.sanitize_var(raw_name)
      next_ver = (@ssa_ver[base]? || 0) + 1
      @ssa_ver[base] = next_ver
      ssa = ssa_name(base, next_ver)
      if !type_name.empty? && type_name != "Unknown"
        @var_types[ssa] = type_name
      end
      @display_names[ssa] = raw_name
      if PathEnv.collection_type?(type_name)
        sz_var = PathEnv.size_var(ssa)
        @var_types[sz_var] = "Int32"
        @display_names[sz_var] = "#{raw_name}.size"
      end
      ssa
    end

    def havoc(vars : Set(String)) : PathEnv
      return self if vars.empty?
      env = dup
      vars.each do |raw|
        base = PathEnv.sanitize_var(raw)
        next_ver = (env.ssa_ver[base]? || 0) + 1
        env.ssa_ver[base] = next_ver
        ssa = ssa_name(base, next_ver)
        prev_ssa = ssa_name(base, next_ver - 1)
        if t = @var_types[prev_ssa]?
          env.var_types[ssa] = t
        end
        env.display_names[ssa] = @display_names[prev_ssa]? || raw
      end
      env
    end

    def add_fact(lean_prop : String, crystal_text : String, vars_used : Set(String), span : CIR::Span = CIR::Span.zero) : Nil
      return if lean_prop.empty?
      return if @facts.any? { |f| f.lean_prop == lean_prop }
      @facts << PathFact.new(lean_prop, crystal_text, vars_used, span)
    end

    # Returns a new PathEnv extended with facts implied by `cond` (or `!cond`).
    def assume(cond : CIR::Expr?, negated : Bool = false) : PathEnv
      env = dup
      return env unless cond
      env.assume_in_place(cond, negated)
      env
    end

    protected def assume_in_place(cond : CIR::Expr, negated : Bool) : Nil
      case cond.kind
      when "prim"
        case cond.op
        when CIR::PrimOp::BoolNot
          if inner = cond.args[0]?
            assume_in_place(inner, !negated)
          end
        when CIR::PrimOp::BoolAnd
          unless negated
            cond.args.each { |a| assume_in_place(a, false) }
          end
        when CIR::PrimOp::BoolOr
          if negated
            cond.args.each { |a| assume_in_place(a, true) }
          end
        when CIR::PrimOp::Lt, CIR::PrimOp::Lte, CIR::PrimOp::Gt, CIR::PrimOp::Gte,
             CIR::PrimOp::Eq, CIR::PrimOp::Neq
          assume_comparison(cond, negated)
        when CIR::PrimOp::UnionTagCheck
          target = cond.target || cond.args[0]?
          type_node = cond.target ? cond.args[0]? : cond.args[1]?
          if target && (v = extract_var_name(target))
            ssa = current_ssa(v, target.type_name)
            type_arg = type_node.try(&.value.try(&.as_s?)) || "T"
            if type_arg == "Nil"
              prop = negated ? "#{ssa}.isSome = true" : "#{ssa}.isNone = true"
              ctext = negated ? "!#{v}.nil?" : "#{v}.nil?"
            else
              prop = negated ? "#{ssa}.isLeft = false" : "#{ssa}.isLeft = true"
              ctext = negated ? "!#{v}.is_a?(#{type_arg})" : "#{v}.is_a?(#{type_arg})"
            end
            add_fact(prop, ctext, Set{ssa}, cond.span)
          end
        end
      when "assign_expr"
        if inner = cond.args[0]?
          assume_in_place(inner, negated)
        end
      when "block"
        if first = cond.inlined_block.try(&.first?)
          if first.kind.in?("assign", "ivar_assign") && (inner = first.expr)
            assume_in_place(inner, negated)
          end
        end
      when "if"
        # Crystal 1.22.3 CleanupTransformer lowers `a || b` into:
        #   if (__temp = a) then __temp else b end
        # and `a && b` into:
        #   if (__temp = a) then b else __temp end  (or `else false`).
        c = cond.target
        t_br = cond.args[0]?
        e_br = cond.args[1]?
        if c && t_br && e_br
          temp_name : String? = nil
          inner_c : CIR::Expr = c
          if c.kind == "assign_expr"
            temp_name = c.name
            inner_c = c.args[0]? || c
          elsif c.kind == "block" && (first = c.inlined_block.try(&.first?)) && first.kind.in?("assign", "ivar_assign") && (fe = first.expr)
            temp_name = first.target
            inner_c = fe
          end
          is_or = (temp_name && t_br.kind == "var" && t_br.name == temp_name) ||
                  (t_br.kind == "lit_bool" && t_br.value.try(&.as_bool?) == true)
          is_and = (temp_name && e_br.kind == "var" && e_br.name == temp_name) ||
                   (e_br.kind == "lit_bool" && e_br.value.try(&.as_bool?) == false)
          if is_or && negated
            assume_in_place(inner_c, true)
            assume_in_place(e_br, true)
          elsif is_and && !negated
            assume_in_place(inner_c, false)
            assume_in_place(t_br, false)
          end
        end
      when "call"
        assume_call(cond, negated)
      when "var", "ivar"
        if v = cond.name
          if cond.type_name.includes?("Nil")
            ssa = current_ssa(v, cond.type_name)
            prop = negated ? "#{ssa}.isNone = true" : "#{ssa}.isSome = true"
            ctext = negated ? "#{v}.nil?" : "!#{v}.nil?"
            add_fact(prop, ctext, Set{ssa}, cond.span)
          end
        end
      end
    end

    # Applies an assignment `target = rhs`, bumping SSA version and recording
    # guaranteed value/bound facts (`clamp`, `Math.min`, `Math.max`, `.size`,
    # simple aliases, and integer literals).
    def assign(raw_target : String, rhs : CIR::Expr?) : PathEnv
      env = dup
      rhs_type = rhs.try(&.type_name) || "Unknown"
      new_ssa = env.bump_var(raw_target, rhs_type)
      return env unless rhs

      vars = Set{new_ssa}
      if rhs.kind == "call"
        env.record_call_assignment(raw_target, new_ssa, rhs)
      elsif rhs.kind == "var" || rhs.kind == "ivar"
        if src_name = rhs.name
          src_ssa = current_ssa(src_name, rhs.type_name)
          if src_ssa != new_ssa && PathEnv.int_type?(rhs.type_name) && (rhs.type_name == env.var_types[new_ssa]? || !env.var_types.has_key?(new_ssa))
            env.var_types[new_ssa] = rhs.type_name
            vars << src_ssa
            env.add_fact("#{new_ssa} = #{src_ssa}", "#{raw_target} == #{src_name}", vars, rhs.span)
          end
        end
      elsif (val = eval_const_int(rhs)) && PathEnv.int_type?(rhs_type)
        w, _signed = PathEnv.int_info(rhs_type)
        lit = bv_lit(val, w)
        env.add_fact("#{new_ssa} = #{lit}", "#{raw_target} == #{val}", vars, rhs.span)
      elsif rhs.kind == "prim" && rhs.op == CIR::PrimOp::IntCastChecked
        if src_expr = rhs.args[0]?
          if src_name = extract_var_name(src_expr)
            src_ssa = current_ssa(src_name, src_expr.type_name)
            src_w, src_s = PathEnv.int_info(src_expr.type_name)
            dst_w, dst_s = PathEnv.int_info(rhs.type_name)
            if PathEnv.int_type?(src_expr.type_name) && PathEnv.int_type?(rhs.type_name)
              if dst_w >= src_w && src_s == dst_s
                ext_src = extend_bv(src_ssa, src_w, dst_w, src_s)
                env.add_fact("#{new_ssa} = #{ext_src}", "#{raw_target} == #{src_name}.#{rhs.name}", Set{new_ssa, src_ssa}, rhs.span)
              end
            end
          end
        end
      end
      env
    end

    def self.non_empty_split_call?(expr : CIR::Expr) : Bool
      return false unless expr.kind == "call" && expr.name == "split"
      return false unless expr.target.try(&.type_name) == "String"
      return false if expr.args.empty?
      return false if expr.value.try(&.as_s?) == "remove_empty"
      return false unless expr.inlined_block.nil?
      # Crystal 1.22.3 lowers `remove_empty: true` into a positional Bool arg.
      expr.args.each do |arg|
        if arg.type_name == "Bool" || arg.kind == "lit_bool"
          return false unless arg.kind == "lit_bool" && arg.value.try(&.as_bool?) == false
        end
      end
      true
    end

    # Collects all variable/ivar names written within a list of statements.
    def self.collect_assigned_vars(stmts : Array(CIR::Stmt), out_vars : Set(String) = Set(String).new) : Set(String)
      stmts.each do |s|
        if (s.kind == "assign" || s.kind == "ivar_assign") && (t = s.target)
          out_vars << t
        end
        collect_assigned_vars(s.body, out_vars)
        collect_assigned_vars(s.else_body, out_vars)
        collect_assigned_vars(s.ensure_body, out_vars)
      end
      out_vars
    end

    # Returns true when every execution path through `stmts` exits early
    # via `return`, `raise`, `break`, or `next`.
    def self.always_terminates?(stmts : Array(CIR::Stmt)) : Bool
      stmts.any? do |s|
        case s.kind
        when "return", "raise", "break", "next"
          true
        when "if"
          !s.body.empty? && !s.else_body.empty? &&
            always_terminates?(s.body) && always_terminates?(s.else_body)
        when "sync"
          always_terminates?(s.body)
        when "try_ensure"
          always_terminates?(s.body) && (s.else_body.empty? || always_terminates?(s.else_body))
        else
          false
        end
      end
    end

    # Cone-of-relevance filtering: keeps only facts transitively connected
    # to `seed_vars` (capped at `max_facts` most recent facts).
    def relevant_facts(seed_vars : Set(String), max_facts : Int32 = 24) : Array(PathFact)
      return [] of PathFact if seed_vars.empty? || @facts.empty?
      closure = seed_vars.dup
      selected_indices = Set(Int32).new

      changed = true
      while changed
        changed = false
        (@facts.size - 1).downto(0) do |i|
          next if selected_indices.includes?(i)
          fact = @facts[i]
          if fact.vars_used.any? { |v| closure.includes?(v) }
            selected_indices << i
            fact.vars_used.each { |v| closure << v }
            changed = true
            break if selected_indices.size >= max_facts
          end
        end
        break if selected_indices.size >= max_facts
      end

      result = [] of PathFact
      @facts.each_with_index do |fact, i|
        result << fact if selected_indices.includes?(i)
      end
      result
    end

    # Produces a Lean expression for an operand (matching the current SSA version),
    # recording referenced SSA variables and their Crystal types into `used_vars`
    # and `param_map`.
    def operand_to_lean(
      expr : CIR::Expr?,
      fallback_name : String,
      target_width : Int32,
      target_signed : Bool,
      used_vars : Set(String),
      param_map : Hash(String, Tuple(String, String)),
    ) : String
      if e = expr
        if folded = eval_const_int(e)
          return bv_lit(folded, target_width)
        end
        case e.kind
        when "var", "ivar"
          if raw = e.name
            ssa = current_ssa(raw, e.type_name)
            orig_type = @var_types[ssa]? || e.type_name
            orig_w, orig_s = PathEnv.int_info(orig_type)
            unless param_map.has_key?(ssa)
              param_map[ssa] = {raw, PathEnv.int_type?(orig_type) ? orig_type : default_int_type(target_width, target_signed)}
            end
            used_vars << ssa
            if orig_w == target_width
              return ssa
            elsif orig_w < target_width
              return extend_bv(ssa, orig_w, target_width, orig_s)
            else
              return "(#{ssa}.truncate #{target_width})"
            end
          end
        when "call"
          if e.name == "copy" &&
             (e.target.try(&.name) == "IO" || e.target.try(&.type_name) == "IO.class")
            ident = "io_copy_bytes"
            idx = 1
            while param_map.has_key?(ident)
              ident = "io_copy_bytes_#{idx}"
              idx += 1
            end
            copy_w = 64
            param_map[ident] = {"IO.copy(...)", "Int64"}
            used_vars << ident
            add_fact("BitVec.sle (BitVec.ofInt 64 0) #{ident}", "IO.copy(...) >= 0", Set{ident}, e.span)
            if target_width == copy_w
              return ident
            elsif target_width > copy_w
              return extend_bv(ident, copy_w, target_width, true)
            else
              return "(#{ident}.truncate #{target_width})"
            end
          elsif e.name == "rand" && e.args.size == 1 && (bound = eval_const_int(e.args.first)) && bound > 0 && fits_int_bounds?(bound, target_width, target_signed)
            ident = "rand_val"
            idx = 1
            while param_map.has_key?(ident)
              ident = "rand_val_#{idx}"
              idx += 1
            end
            param_map[ident] = {"rand(#{bound})", default_int_type(target_width, target_signed)}
            used_vars << ident
            cmp_ge = target_signed ? "BitVec.sle" : "BitVec.ule"
            cmp_lt = target_signed ? "BitVec.slt" : "BitVec.ult"
            add_fact("#{cmp_ge} 0##{target_width} #{ident}", "rand(#{bound}) >= 0", Set{ident}, e.span)
            add_fact("#{cmp_lt} #{ident} #{bv_lit(bound, target_width)}", "rand(#{bound}) < #{bound}", Set{ident}, e.span)
            return ident
          elsif (e.name == "size" || e.name == "bytesize") && (obj = e.target)
            if col_raw = extract_var_name(obj)
              col_ssa = current_ssa(col_raw, obj.type_name)
              sz_var = PathEnv.size_var(col_ssa)
              @var_types[sz_var] ||= "Int32"
              @display_names[sz_var] ||= "#{col_raw}.#{e.name}"
              param_map[sz_var] ||= {"#{col_raw}.#{e.name}", "Int32"}
              used_vars << sz_var
              add_fact("BitVec.sle 0#32 #{sz_var}", "#{col_raw}.#{e.name} >= 0", Set{sz_var}, e.span)
              if target_width == 32
                return sz_var
              elsif target_width > 32
                return extend_bv(sz_var, 32, target_width, true)
              else
                return "(#{sz_var}.truncate #{target_width})"
              end
            end
          end
        when "prim"
          if e.op == CIR::PrimOp::IntCastChecked && (inner = e.target || e.args[0]?)
            inner_t = inner.type_name
            if inner_raw = extract_var_name(inner)
              inner_ssa = current_ssa(inner_raw, inner_t)
              inner_t = @var_types[inner_ssa]? || inner_t
            end
            src_w, src_s = PathEnv.int_info(inner_t)
            dst_w, dst_s = PathEnv.int_info(e.type_name)
            if PathEnv.int_type?(inner_t) && PathEnv.int_type?(e.type_name)
              if (dst_w >= src_w) && (src_s == dst_s || (!src_s && dst_s && dst_w > src_w))
                inner_lean = operand_to_lean(inner, fallback_name, src_w, src_s, used_vars, param_map)
                casted = extend_bv(inner_lean, src_w, dst_w, src_s)
                return dst_w == target_width ? casted : extend_bv(casted, dst_w, target_width, dst_s)
              end
            end
          elsif (op = e.op) && op.in?(CIR::PrimOp::BitAnd, CIR::PrimOp::CrystalShr, CIR::PrimOp::CrystalShl)
            lhs_e = e.target || e.args[0]?
            rhs_e = e.target ? e.args[0]? : e.args[1]?
            if lhs_e && rhs_e
              if (rval = eval_const_int(rhs_e)) && rval >= 0
                l = operand_to_lean(lhs_e, fallback_name, target_width, target_signed, used_vars, param_map)
                r = bv_lit(rval, target_width)
                lean_op = case op
                          when CIR::PrimOp::BitAnd     then "&&&"
                          when CIR::PrimOp::CrystalShr then ">>>"
                          else                              "<<<"
                          end
                return "(#{l} #{lean_op} #{r})"
              elsif op == CIR::PrimOp::BitAnd && (lval = eval_const_int(lhs_e)) && lval >= 0
                r = operand_to_lean(rhs_e, fallback_name, target_width, target_signed, used_vars, param_map)
                l = bv_lit(lval, target_width)
                return "(#{l} &&& #{r})"
              end
            end
          end
        end
        @used_opaque_fallback = true
      end

      unless param_map.has_key?(fallback_name)
        param_map[fallback_name] = {fallback_name, default_int_type(target_width, target_signed)}
      end
      used_vars << fallback_name
      fallback_name
    end

    def extract_var_name(expr : CIR::Expr) : String?
      case expr.kind
      when "var", "ivar"
        expr.name
      else
        nil
      end
    end

    def parse_int_literal(expr : CIR::Expr) : BigInt?
      return nil unless expr.kind == "lit_int"
      if raw = expr.value
        str = raw.as_s? || raw.to_s
        clean = str.gsub('_', "").strip
        return clean.to_big_i
      end
      nil
    rescue
      nil
    end

    INT_CONSTANTS = {
      "Int8::MIN"    => "-128",
      "Int8::MAX"    => "127",
      "Int16::MIN"   => "-32768",
      "Int16::MAX"   => "32767",
      "Int32::MIN"   => "-2147483648",
      "Int32::MAX"   => "2147483647",
      "Int64::MIN"   => "-9223372036854775808",
      "Int64::MAX"   => "9223372036854775807",
      "Int128::MIN"  => "-170141183460469231731687303715884105728",
      "Int128::MAX"  => "170141183460469231731687303715884105727",
      "UInt8::MIN"   => "0",
      "UInt8::MAX"   => "255",
      "UInt16::MIN"  => "0",
      "UInt16::MAX"  => "65535",
      "UInt32::MIN"  => "0",
      "UInt32::MAX"  => "4294967295",
      "UInt64::MIN"  => "0",
      "UInt64::MAX"  => "18446744073709551615",
      "UInt128::MIN" => "0",
      "UInt128::MAX" => "340282366920938463463374607431768211455",
    }

    # Folds constant integer expressions strictly when the exact BigInt result
    # fits within the expression's target Crystal integer bounds so real
    # constant overflows are never hidden.
    def eval_const_int(expr : CIR::Expr, depth : Int32 = 0) : BigInt?
      return nil if depth > 16
      return parse_int_literal(expr) if expr.kind == "lit_int"
      if expr.kind.in?("path", "const") && (cn = expr.name)
        if val_s = INT_CONSTANTS[cn.lstrip("::")]?
          return val_s.to_big_i
        end
      end
      return nil unless expr.kind == "prim"
      op = expr.op || return nil
      return nil unless PathEnv.int_type?(expr.type_name)
      w, signed = PathEnv.int_info(expr.type_name)

      result : BigInt? = case op
      when CIR::PrimOp::NegChecked
        src = expr.target || expr.args[0]? || return nil
        v = eval_const_int(src, depth + 1) || return nil
        -v
      when CIR::PrimOp::AddChecked
        lhs = expr.target || expr.args[0]? || return nil
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        return nil unless rhs
        lv = eval_const_int(lhs, depth + 1) || return nil
        rv = eval_const_int(rhs, depth + 1) || return nil
        lv + rv
      when CIR::PrimOp::SubChecked
        lhs = expr.target || expr.args[0]? || return nil
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        return nil unless rhs
        lv = eval_const_int(lhs, depth + 1) || return nil
        rv = eval_const_int(rhs, depth + 1) || return nil
        lv - rv
      when CIR::PrimOp::MulChecked
        lhs = expr.target || expr.args[0]? || return nil
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        return nil unless rhs
        lv = eval_const_int(lhs, depth + 1) || return nil
        rv = eval_const_int(rhs, depth + 1) || return nil
        lv * rv
      when CIR::PrimOp::FloorDiv
        lhs = expr.target || expr.args[0]? || return nil
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        return nil unless rhs
        lv = eval_const_int(lhs, depth + 1) || return nil
        rv = eval_const_int(rhs, depth + 1) || return nil
        return nil if rv == 0
        lv // rv
      when CIR::PrimOp::CrystalShl
        lhs = expr.target || expr.args[0]? || return nil
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        return nil unless rhs
        lv = eval_const_int(lhs, depth + 1) || return nil
        rv = eval_const_int(rhs, depth + 1) || return nil
        return nil if rv < 0 || rv > 128
        lv << rv.to_i32
      when CIR::PrimOp::CrystalShr
        lhs = expr.target || expr.args[0]? || return nil
        rhs = expr.target ? expr.args[0]? : expr.args[1]?
        return nil unless rhs
        lv = eval_const_int(lhs, depth + 1) || return nil
        rv = eval_const_int(rhs, depth + 1) || return nil
        return nil if rv < 0 || rv > 128
        lv >> rv.to_i32
      when CIR::PrimOp::IntCastChecked
        src = expr.target || expr.args[0]? || return nil
        eval_const_int(src, depth + 1)
      else
        nil
      end
      return nil unless val = result
      return nil unless fits_int_bounds?(val, w, signed)
      val
    rescue
      nil
    end

    private def fits_int_bounds?(val : BigInt, width : Int32, signed : Bool) : Bool
      if signed
        sign_bit = BigInt.new(1) << (width - 1)
        val >= -sign_bit && val <= sign_bit - 1
      else
        val >= 0 && val <= (BigInt.new(1) << width) - 1
      end
    end

    def bv_lit(val : BigInt, width : Int32) : String
      if val >= 0
        "#{val}##{width}"
      else
        "(BitVec.ofInt #{width} (#{val}))"
      end
    end

    def extend_bv(name : String, src_w : Int32, dst_w : Int32, signed : Bool) : String
      return name if src_w == dst_w
      if src_w < dst_w
        signed ? "(#{name}.signExtend #{dst_w})" : "(#{name}.zeroExtend #{dst_w})"
      else
        "(#{name}.truncate #{dst_w})"
      end
    end

    private def ssa_name(base : String, ver : Int32) : String
      ver == 0 ? base : "#{base}_v#{ver}"
    end

    private def default_int_type(width : Int32, signed : Bool) : String
      prefix = signed ? "Int" : "UInt"
      "#{prefix}#{width}"
    end

    private def assume_comparison(cond : CIR::Expr, negated : Bool) : Nil
      lhs = cond.args[0]?
      rhs = cond.args[1]?
      return unless lhs && rhs
      op = cond.op || return
      eff_op = negated ? negate_cmp(op) : op
      return unless eff_op

      # Handle `x == nil` / `x != nil`
      if lhs.kind == "lit_nil" || rhs.kind == "lit_nil"
        other = lhs.kind == "lit_nil" ? rhs : lhs
        if v = extract_var_name(other)
          ssa = current_ssa(v, other.type_name)
          is_nil = (eff_op == CIR::PrimOp::Eq)
          prop = is_nil ? "#{ssa}.isNone = true" : "#{ssa}.isSome = true"
          ctext = is_nil ? "#{v}.nil?" : "!#{v}.nil?"
          add_fact(prop, ctext, Set{ssa}, cond.span)
        end
        return
      end

      lhs_t = resolve_expr_type(lhs)
      rhs_t = resolve_expr_type(rhs)
      return unless int_comparable?(lhs, lhs_t) && int_comparable?(rhs, rhs_t)

      lhs_w, lhs_s = int_cmp_info(lhs, lhs_t)
      rhs_w, rhs_s = int_cmp_info(rhs, rhs_t)
      w = Math.max(lhs_w, rhs_w)
      signed = lhs_s || rhs_s
      if lhs_s != rhs_s && w < 128
        w = Math.min(w * 2, 128)
      end

      used = Set(String).new
      l_lean = cmp_operand(lhs, w, lhs_s, used)
      r_lean = cmp_operand(rhs, w, rhs_s, used)
      return unless l_lean && r_lean && !used.empty?

      prop = format_cmp_prop(eff_op, l_lean, r_lean, signed)
      l_txt = expr_display(lhs)
      r_txt = expr_display(rhs)
      ctext = "#{l_txt} #{cmp_symbol(eff_op)} #{r_txt}"
      add_fact(prop, ctext, used, cond.span)
    end

    private def assume_call(cond : CIR::Expr, negated : Bool) : Nil
      name = cond.name || return
      case name
      when "zero?", "negative?", "positive?"
        if target = cond.target
          tname = resolve_expr_type(target)
          if PathEnv.int_type?(tname)
            w, signed = PathEnv.int_info(tname)
            used = Set(String).new
            if t_lean = cmp_operand(target, w, signed, used)
              base_op = case name
                        when "zero?"     then CIR::PrimOp::Eq
                        when "negative?" then CIR::PrimOp::Lt
                        else                  CIR::PrimOp::Gt
                        end
              eff_op = negated ? negate_cmp(base_op).not_nil! : base_op
              prop = format_cmp_prop(eff_op, t_lean, "0##{w}", signed)
              ctext = "#{expr_display(target)} #{cmp_symbol(eff_op)} 0"
              add_fact(prop, ctext, used, cond.span)
            end
          end
        end
      when "empty?"
        if target = cond.target
          if col_raw = extract_var_name(target)
            col_ssa = current_ssa(col_raw, target.type_name)
            sz_var = PathEnv.size_var(col_ssa)
            @var_types[sz_var] ||= "Int32"
            eff_op = negated ? CIR::PrimOp::Gt : CIR::PrimOp::Eq
            prop = format_cmp_prop(eff_op, sz_var, "0#32", true)
            ctext = negated ? "#{col_raw}.size > 0" : "#{col_raw}.size == 0"
            add_fact(prop, ctext, Set{sz_var}, cond.span)
          end
        end
      when "nil?"
        if target = cond.target
          if v = extract_var_name(target)
            ssa = current_ssa(v, target.type_name)
            is_nil = !negated
            prop = is_nil ? "#{ssa}.isNone = true" : "#{ssa}.isSome = true"
            ctext = is_nil ? "#{v}.nil?" : "!#{v}.nil?"
            add_fact(prop, ctext, Set{ssa}, cond.span)
          end
        end
      when "includes?"
        if !negated && (range = cond.target) && range.kind == "range" && (val = cond.args[0]?)
          assume_range(val, range, cond.span)
        end
      when "in?"
        if !negated && (val = cond.target) && (range = cond.args[0]?) && range.kind == "range"
          assume_range(val, range, cond.span)
        end
      end
    end

    private def assume_range(val : CIR::Expr, range : CIR::Expr, span : CIR::Span) : Nil
      lo = range.args[0]?
      hi = range.args[1]?
      return unless lo && hi
      exclusive = range.value.try(&.as_bool?) || false
      vt = resolve_expr_type(val)
      return unless PathEnv.int_type?(vt)
      w, signed = PathEnv.int_info(vt)
      used = Set(String).new
      v_lean = cmp_operand(val, w, signed, used)
      return unless v_lean && !used.empty?

      if lo_lean = cmp_operand(lo, w, signed, used)
        add_fact(format_cmp_prop(CIR::PrimOp::Gte, v_lean, lo_lean, signed), "#{expr_display(val)} >= #{expr_display(lo)}", used.dup, span)
      end
      if hi_lean = cmp_operand(hi, w, signed, used)
        hi_op = exclusive ? CIR::PrimOp::Lt : CIR::PrimOp::Lte
        add_fact(format_cmp_prop(hi_op, v_lean, hi_lean, signed), "#{expr_display(val)} #{cmp_symbol(hi_op)} #{expr_display(hi)}", used.dup, span)
      end
    end

    protected def record_call_assignment(raw_target : String, new_ssa : String, rhs : CIR::Expr) : Nil
      name = rhs.name || return
      if PathEnv.non_empty_split_call?(rhs)
        sz_var = PathEnv.size_var(new_ssa)
        @var_types[sz_var] = "Int32"
        @display_names[sz_var] = "#{raw_target}.size"
        add_fact("BitVec.sle 1#32 #{sz_var}", "#{raw_target}.size >= 1", Set{sz_var}, rhs.span)
        return
      end
      rhs_type = rhs.type_name
      return unless PathEnv.int_type?(rhs_type)
      w, signed = PathEnv.int_info(rhs_type)

      case name
      when "clamp"
        lo = rhs.args[0]?
        hi = rhs.args[1]?
        used = Set{new_ssa}
        if lo && (lo_lean = cmp_operand(lo, w, signed, used))
          add_fact(format_cmp_prop(CIR::PrimOp::Gte, new_ssa, lo_lean, signed), "#{raw_target} >= #{expr_display(lo)}", used.dup, rhs.span)
        end
        if hi && (hi_lean = cmp_operand(hi, w, signed, used))
          add_fact(format_cmp_prop(CIR::PrimOp::Lte, new_ssa, hi_lean, signed), "#{raw_target} <= #{expr_display(hi)}", used.dup, rhs.span)
        end
      when "min"
        if rhs.args.size == 2
          a = rhs.args[0]
          b = rhs.args[1]
          used = Set{new_ssa}
          if a_lean = cmp_operand(a, w, signed, used)
            add_fact(format_cmp_prop(CIR::PrimOp::Lte, new_ssa, a_lean, signed), "#{raw_target} <= #{expr_display(a)}", used.dup, rhs.span)
          end
          if b_lean = cmp_operand(b, w, signed, used)
            add_fact(format_cmp_prop(CIR::PrimOp::Lte, new_ssa, b_lean, signed), "#{raw_target} <= #{expr_display(b)}", used.dup, rhs.span)
          end
        end
      when "max"
        if rhs.args.size == 2
          a = rhs.args[0]
          b = rhs.args[1]
          used = Set{new_ssa}
          if a_lean = cmp_operand(a, w, signed, used)
            add_fact(format_cmp_prop(CIR::PrimOp::Gte, new_ssa, a_lean, signed), "#{raw_target} >= #{expr_display(a)}", used.dup, rhs.span)
          end
          if b_lean = cmp_operand(b, w, signed, used)
            add_fact(format_cmp_prop(CIR::PrimOp::Gte, new_ssa, b_lean, signed), "#{raw_target} >= #{expr_display(b)}", used.dup, rhs.span)
          end
        end
      when "rand"
        if rhs.args.size == 1 && (bound = eval_const_int(rhs.args.first)) && bound > 0 && fits_int_bounds?(bound, w, signed)
          add_fact(format_cmp_prop(CIR::PrimOp::Gte, new_ssa, "0##{w}", signed), "#{raw_target} >= 0", Set{new_ssa}, rhs.span)
          add_fact(format_cmp_prop(CIR::PrimOp::Lt, new_ssa, bv_lit(bound, w), signed), "#{raw_target} < #{bound}", Set{new_ssa}, rhs.span)
        end
      when "copy"
        if obj = rhs.target
          tname = obj.type_name
          tlabel = obj.name || ""
          if tname == "IO" || tname.starts_with?("IO::") || tname == "IO.class" || tlabel == "IO"
            zero_lit = signed ? "(BitVec.ofInt #{w} 0)" : "0##{w}"
            add_fact(format_cmp_prop(CIR::PrimOp::Gte, new_ssa, zero_lit, signed), "#{raw_target} >= 0", Set{new_ssa}, rhs.span)
          end
        end
      when "size", "bytesize"
        add_fact(format_cmp_prop(CIR::PrimOp::Gte, new_ssa, "0##{w}", signed), "#{raw_target} >= 0", Set{new_ssa}, rhs.span)
        if obj = rhs.target
          if col_raw = extract_var_name(obj)
            col_ssa = current_ssa(col_raw, obj.type_name)
            sz_var = PathEnv.size_var(col_ssa)
            @var_types[sz_var] ||= "Int32"
            sz_lean = extend_bv(sz_var, 32, w, true)
            add_fact("#{new_ssa} = #{sz_lean}", "#{raw_target} == #{col_raw}.#{name}", Set{new_ssa, sz_var}, rhs.span)
            add_fact(format_cmp_prop(CIR::PrimOp::Gte, sz_var, "0#32", true), "#{col_raw}.#{name} >= 0", Set{sz_var}, rhs.span)
          end
        end
      end
    end

    private def resolve_expr_type(expr : CIR::Expr) : String
      if (expr.kind == "var" || expr.kind == "ivar") && (v = expr.name)
        ssa = current_ssa(v, expr.type_name)
        return @var_types[ssa]? || expr.type_name
      elsif expr.kind == "call" && (expr.name == "size" || expr.name == "bytesize")
        return "Int32"
      end
      expr.type_name
    end

    private def int_comparable?(expr : CIR::Expr, type_name : String) : Bool
      return true if expr.kind == "lit_int"
      return true if PathEnv.int_type?(type_name)
      return true if expr.kind == "call" && (expr.name == "size" || expr.name == "bytesize")
      return true unless eval_const_int(expr).nil?
      false
    end

    private def int_cmp_info(expr : CIR::Expr, type_name : String) : {Int32, Bool}
      if PathEnv.int_type?(type_name)
        PathEnv.int_info(type_name)
      elsif expr.kind == "lit_int"
        {32, true}
      else
        {32, true}
      end
    end

    private def cmp_operand(expr : CIR::Expr, target_w : Int32, _src_signed_hint : Bool, used : Set(String)) : String?
      if folded = eval_const_int(expr)
        return bv_lit(folded, target_w)
      end
      case expr.kind
      when "var", "ivar"
        raw = expr.name || return nil
        ssa = current_ssa(raw, expr.type_name)
        tname = @var_types[ssa]? || expr.type_name
        src_w, src_s = PathEnv.int_info(tname)
        used << ssa
        return extend_bv(ssa, src_w, target_w, src_s)
      when "call"
        if (expr.name == "size" || expr.name == "bytesize") && (obj = expr.target)
          if col_raw = extract_var_name(obj)
            col_ssa = current_ssa(col_raw, obj.type_name)
            sz_var = PathEnv.size_var(col_ssa)
            @var_types[sz_var] ||= "Int32"
            @display_names[sz_var] ||= "#{col_raw}.#{expr.name}"
            used << sz_var
            add_fact("BitVec.sle 0#32 #{sz_var}", "#{col_raw}.#{expr.name} >= 0", Set{sz_var}, expr.span)
            return extend_bv(sz_var, 32, target_w, true)
          end
        end
      end
      nil
    end

    private def negate_cmp(op : CIR::PrimOp) : CIR::PrimOp?
      case op
      when CIR::PrimOp::Lt  then CIR::PrimOp::Gte
      when CIR::PrimOp::Lte then CIR::PrimOp::Gt
      when CIR::PrimOp::Gt  then CIR::PrimOp::Lte
      when CIR::PrimOp::Gte then CIR::PrimOp::Lt
      when CIR::PrimOp::Eq  then CIR::PrimOp::Neq
      when CIR::PrimOp::Neq then CIR::PrimOp::Eq
      else                       nil
      end
    end

    private def format_cmp_prop(op : CIR::PrimOp, lhs : String, rhs : String, signed : Bool) : String
      case op
      when CIR::PrimOp::Lt  then signed ? "BitVec.slt #{lhs} #{rhs}" : "BitVec.ult #{lhs} #{rhs}"
      when CIR::PrimOp::Lte then signed ? "BitVec.sle #{lhs} #{rhs}" : "BitVec.ule #{lhs} #{rhs}"
      when CIR::PrimOp::Gt  then signed ? "BitVec.slt #{rhs} #{lhs}" : "BitVec.ult #{rhs} #{lhs}"
      when CIR::PrimOp::Gte then signed ? "BitVec.sle #{rhs} #{lhs}" : "BitVec.ule #{rhs} #{lhs}"
      when CIR::PrimOp::Eq  then "#{lhs} = #{rhs}"
      when CIR::PrimOp::Neq then "#{lhs} ≠ #{rhs}"
      else                       ""
      end
    end

    private def cmp_symbol(op : CIR::PrimOp) : String
      case op
      when CIR::PrimOp::Lt  then "<"
      when CIR::PrimOp::Lte then "<="
      when CIR::PrimOp::Gt  then ">"
      when CIR::PrimOp::Gte then ">="
      when CIR::PrimOp::Eq  then "=="
      when CIR::PrimOp::Neq then "!="
      else                       "?"
      end
    end

    private def expr_display(expr : CIR::Expr) : String
      case expr.kind
      when "lit_int"
        expr.value.try(&.to_s) || "?"
      when "var", "ivar"
        expr.name || "?"
      when "call"
        if (expr.name == "size" || expr.name == "bytesize") && (obj = expr.target)
          "#{expr_display(obj)}.#{expr.name}"
        else
          expr.name || "call"
        end
      else
        expr.name || expr.kind
      end
    end
  end
end
