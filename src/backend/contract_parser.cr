require "../cir"
require "./path_env"
require "./vcgen"
require "../frontend/manifest"

module CrystalVerifier::Backend
  # Lightweight parser for @[Requires("...")], @[Ensures("...")], and @[Invariant("...")]
  # contract strings. Converts contracts into:
  #  1. PathFact assumptions injected into callee functions' initial PathEnv.
  #  2. Caller-side VCObligations verifying call sites satisfy callee preconditions.
  #  3. Runtime assert overlays compiled under `-Dverify_contracts`.
  module ContractParser
    CMP_RE = /\A\s*([@A-Za-z_][@A-Za-z0-9_.]*)\s*(<=|>=|==|!=|<|>)\s*(-?\d+(?:_[iu]\d+)?|[A-Za-z0-9_:.@]+)\s*\z/

    struct ParsedClause
      property lhs : String
      property op : String
      property rhs : String

      def initialize(@lhs : String, @op : String, @rhs : String)
      end

      def to_crystal : String
        "#{@lhs} #{@op} #{@rhs}"
      end
    end

    INT_CONST_VALUES = {
      "Int8::MIN"   => BigInt.new(-128),
      "Int8::MAX"   => BigInt.new(127),
      "Int16::MIN"  => BigInt.new(-32768),
      "Int16::MAX"  => BigInt.new(32767),
      "Int32::MIN"  => BigInt.new(-2147483648),
      "Int32::MAX"  => BigInt.new(2147483647),
      "Int64::MIN"  => BigInt.new(-9223372036854775808),
      "Int64::MAX"  => BigInt.new(9223372036854775807),
      "UInt8::MIN"  => BigInt.new(0),
      "UInt8::MAX"  => BigInt.new(255),
      "UInt16::MIN" => BigInt.new(0),
      "UInt16::MAX" => BigInt.new(65535),
      "UInt32::MIN" => BigInt.new(0),
      "UInt32::MAX" => BigInt.new(4294967295),
      "UInt64::MIN" => BigInt.new(0),
      "UInt64::MAX" => BigInt.new(18446744073709551615_u64),
    }

    def self.parse_clauses(contract : String) : Array(ParsedClause)
      clauses = [] of ParsedClause
      contract.split("&&").each do |part|
        if m = CMP_RE.match(part)
          clauses << ParsedClause.new(m[1], m[2], m[3])
        end
      end
      clauses
    end

    # Collects extra PathFacts per function from CIR requires/invariants and manifest [contracts]/[invariants].
    def self.build_extra_facts(
      mod : CIR::Module,
      manifest : Frontend::Manifest? = nil,
    ) : Hash(String, Array(PathFact))
      by_fn = Hash(String, Array(PathFact)).new { |h, k| h[k] = [] of PathFact }
      types_by_name = {} of String => CIR::TypeDef
      mod.types.each { |td| types_by_name[td.name] = td }

      mod.functions.each do |fn|
        var_types = {} of String => String
        fn.params.each { |p| var_types[p.name] = p.type_name }
        if td = types_by_name[fn.owner]?
          td.fields.each { |f| var_types["@#{f.name.lstrip('@')}"] = f.type_name }
        end

        contracts = fn.requires.dup
        if td = types_by_name[fn.owner]?
          contracts.concat(td.invariants)
        end
        if m = manifest
          if list = m.contracts[fn.id]?
            list.each do |entry|
              if entry.starts_with?("requires:")
                contracts << entry.sub("requires:", "").strip
              end
            end
          end
          if invs = m.invariants[fn.owner]?
            contracts.concat(invs)
          end
        end

        contracts.each do |expr_str|
          parse_clauses(expr_str).each do |cl|
            if fact = clause_to_fact(cl, var_types, fn.span)
              by_fn[fn.id] << fact
            end
          end
        end
      end

      by_fn
    end

    # Emits caller-side VC obligations whenever a function calls another function
    # in `mod` that declares `@[Requires("...")]` (or manifest `requires:`).
    def self.generate_callsite_obligations(
      mod : CIR::Module,
      manifest : Frontend::Manifest? = nil,
    ) : Array(VCGen::VCObligation)
      req_map = {} of String => Tuple(CIR::Function, Array(ParsedClause))
      mod.functions.each do |fn|
        reqs = fn.requires.dup
        if m = manifest
          if list = m.contracts[fn.id]?
            list.each do |entry|
              reqs << entry.sub("requires:", "").strip if entry.starts_with?("requires:")
            end
          end
        end
        next if reqs.empty?
        clauses = reqs.flat_map { |r| parse_clauses(r) }
        req_map[fn.id] = {fn, clauses} unless clauses.empty?
      end
      return [] of VCGen::VCObligation if req_map.empty?

      by_short = Hash(String, Array(Tuple(CIR::Function, Array(ParsedClause)))).new do |h, k|
        h[k] = [] of Tuple(CIR::Function, Array(ParsedClause))
      end
      req_map.each_value { |pair| by_short[pair[0].name] << pair }

      obligations = [] of VCGen::VCObligation
      counter = 0
      mod.functions.each do |caller_fn|
        env = PathEnv.new
        caller_fn.params.each { |p| env.register_var(p.name, p.type_name) }
        caller_fn.body.each do |stmt|
          env = walk_stmt_for_calls(caller_fn, stmt, env, by_short, obligations) { counter += 1; counter - 1 }
        end
      end
      obligations
    end

    # Generates a Crystal runtime assertion overlay compiled under `-Dverify_contracts`.
    def self.generate_overlay(mod : CIR::Module, manifest : Frontend::Manifest? = nil) : String
      String.build do |io|
        io << "# Generated by crystal-verifier gen-contract-overlay\n"
        io << "# Compile with `-Dverify_contracts` in tests to assert contracts at runtime.\n\n"
        io << "{% if flag?(:verify_contracts) %}\n"
        io << "  class ContractViolation < Exception\n  end\n\n"

        grouped = Hash(String, Array(CIR::Function)).new { |h, k| h[k] = [] of CIR::Function }
        mod.functions.each do |fn|
          has_req = !fn.requires.empty? || (manifest.try(&.contracts[fn.id]?.try(&.any?(&.starts_with?("requires:")))) || false)
          has_ens = !fn.ensures.empty? || (manifest.try(&.contracts[fn.id]?.try(&.any?(&.starts_with?("ensures:")))) || false)
          grouped[fn.owner] << fn if has_req || has_ens
        end

        grouped.each do |owner, fns|
          next if owner.empty? || owner == "Program"
          io << "  class #{owner}\n"
          fns.each do |fn|
            reqs = fn.requires.dup
            ens = fn.ensures.dup
            if m = manifest
              if list = m.contracts[fn.id]?
                list.each do |item|
                  reqs << item.sub("requires:", "").strip if item.starts_with?("requires:")
                  ens << item.sub("ensures:", "").strip if item.starts_with?("ensures:")
                end
              end
            end
            sig = fn.params.map { |p| p.type_name != "Unknown" ? "#{p.name} : #{p.type_name}" : p.name }.join(", ")
            args_fwd = fn.params.map(&.name).join(", ")
            io << "    def #{fn.name}(#{sig})\n"
            reqs.each do |r|
              io << "      raise ContractViolation.new(\"Requires failed in #{fn.id}: #{r}\") unless (#{r})\n"
            end
            io << "      __cv_result = previous_def(#{args_fwd})\n"
            ens.each do |e|
              io << "      raise ContractViolation.new(\"Ensures failed in #{fn.id}: #{e}\") unless (#{e.gsub("result", "__cv_result")})\n"
            end
            io << "      __cv_result\n"
            io << "    end\n\n"
          end
          io << "  end\n\n"
        end

        io << "{% end %}\n"
      end
    end

    private def self.walk_stmt_for_calls(
      caller_fn : CIR::Function,
      stmt : CIR::Stmt,
      env : PathEnv,
      by_short : Hash(String, Array(Tuple(CIR::Function, Array(ParsedClause)))),
      obligations : Array(VCGen::VCObligation),
      &next_idx : -> Int32
    ) : PathEnv
      case stmt.kind
      when "assign", "ivar_assign"
        if expr = stmt.expr
          walk_expr_for_calls(caller_fn, expr, env, by_short, obligations, &next_idx)
        end
        if t = stmt.target
          return env.assign(t, stmt.expr)
        end
        env
      when "if"
        if c = stmt.cond
          walk_expr_for_calls(caller_fn, c, env, by_short, obligations, &next_idx)
        end
        then_env = env.assume(stmt.cond, false)
        else_env = env.assume(stmt.cond, true)
        stmt.body.each { |s| then_env = walk_stmt_for_calls(caller_fn, s, then_env, by_short, obligations, &next_idx) }
        stmt.else_body.each { |s| else_env = walk_stmt_for_calls(caller_fn, s, else_env, by_short, obligations, &next_idx) }
        if PathEnv.always_terminates?(stmt.body) && !PathEnv.always_terminates?(stmt.else_body)
          stmt.else_body.empty? ? env.assume(stmt.cond, true) : else_env
        elsif PathEnv.always_terminates?(stmt.else_body) && !PathEnv.always_terminates?(stmt.body)
          env.assume(stmt.cond, false)
        else
          mutated = PathEnv.collect_assigned_vars(stmt.body)
          PathEnv.collect_assigned_vars(stmt.else_body, mutated)
          env.havoc(mutated)
        end
      else
        if c = stmt.cond
          walk_expr_for_calls(caller_fn, c, env, by_short, obligations, &next_idx)
        end
        if e = stmt.expr
          walk_expr_for_calls(caller_fn, e, env, by_short, obligations, &next_idx)
        end
        cur = env
        stmt.body.each { |s| cur = walk_stmt_for_calls(caller_fn, s, cur, by_short, obligations, &next_idx) }
        stmt.else_body.each { |s| cur = walk_stmt_for_calls(caller_fn, s, cur, by_short, obligations, &next_idx) }
        cur
      end
    end

    private def self.walk_expr_for_calls(
      caller_fn : CIR::Function,
      expr : CIR::Expr,
      env : PathEnv,
      by_short : Hash(String, Array(Tuple(CIR::Function, Array(ParsedClause)))),
      obligations : Array(VCGen::VCObligation),
      &next_idx : -> Int32
    ) : Nil
      if t = expr.target
        walk_expr_for_calls(caller_fn, t, env, by_short, obligations, &next_idx)
      end
      expr.args.each { |a| walk_expr_for_calls(caller_fn, a, env, by_short, obligations, &next_idx) }

      if expr.kind == "call" && (cname = expr.name)
        if candidates = by_short[cname]?
          candidates.each do |(callee, clauses)|
            next if callee.params.size != expr.args.size
            subst = {} of String => CIR::Expr
            callee.params.each_with_index { |p, i| subst[p.name] = expr.args[i] }

            clauses.each do |cl|
              arg_expr = subst[cl.lhs]? || next
              used_vars = Set(String).new
              param_map = {} of String => Tuple(String, String)
              callee_param = callee.params.find { |p| p.name == cl.lhs } || next
              w, signed = PathEnv.int_info(callee_param.type_name)
              next unless PathEnv.int_type?(callee_param.type_name)

              lhs_lean = env.operand_to_lean(arg_expr, "arg", w, signed, used_vars, param_map)
              rhs_val = parse_const_or_int(cl.rhs)
              rhs_lean = if rhs_val
                           env.bv_lit(rhs_val, w)
                         elsif rhs_arg = subst[cl.rhs]?
                           env.operand_to_lean(rhs_arg, "arg_rhs", w, signed, used_vars, param_map)
                         else
                           next
                         end

              prop = lean_cmp(cl.op, lhs_lean, rhs_lean, signed) || next
              rel = env.relevant_facts(used_vars)
              rel.each do |f|
                f.vars_used.each do |v|
                  param_map[v] ||= {env.display_names[v]? || v, env.var_types[v]? || "Int32"}
                end
              end
              params = param_map.map do |lid, (_d, tname)|
                pw, _ps = PathEnv.int_info(tname)
                "(#{lid} : BitVec #{pw})"
              end
              rel.each_with_index { |f, i| params << "(h_#{i} : #{f.lean_prop})" }

              idx = next_idx.call
              vc_id = "vc_req_#{ValueLowering.sanitize_ident(caller_fn.id)}_#{idx}_#{ValueLowering.sanitize_ident(callee.name)}"
              sig = params.empty? ? "" : " " + params.join(" ")
              thm = "-- Source: #{expr.span} (#{caller_fn.id} calls #{callee.id} : requires #{cl.to_crystal})\ntheorem #{vc_id}#{sig} :\n    #{prop} := by\n  crystal_vc"
              obligations << VCGen::VCObligation.new(
                id: vc_id,
                fn_id: caller_fn.id,
                op: CIR::PrimOp::IntCastChecked,
                span: expr.span,
                lean_theorem: thm,
                active_guards: rel.map(&.crystal_text),
                param_types: param_map,
                vc_signature: "#{caller_fn.id}|requires:#{callee.id}|#{cl.to_crystal}",
              )
            end
          end
        end
      end
    end

    private def self.clause_to_fact(
      cl : ParsedClause,
      var_types : Hash(String, String),
      span : CIR::Span,
    ) : PathFact?
      lhs_t = var_types[cl.lhs]? || var_types[cl.lhs.lstrip('@')]? || return nil
      return nil unless PathEnv.int_type?(lhs_t)
      w, signed = PathEnv.int_info(lhs_t)
      lhs_ssa = PathEnv.sanitize_var(cl.lhs)
      used = Set{lhs_ssa}

      rhs_lean = if val = parse_const_or_int(cl.rhs)
                   val >= 0 ? "#{val}##{w}" : "(BitVec.ofInt #{w} (#{val}))"
                 elsif rhs_t = var_types[cl.rhs]? || var_types[cl.rhs.lstrip('@')]?
                   return nil unless PathEnv.int_type?(rhs_t)
                   rhs_ssa = PathEnv.sanitize_var(cl.rhs)
                   used << rhs_ssa
                   rw, rs = PathEnv.int_info(rhs_t)
                   if rw == w
                     rhs_ssa
                   elsif rw < w
                     rs ? "(#{rhs_ssa}.signExtend #{w})" : "(#{rhs_ssa}.zeroExtend #{w})"
                   else
                     "(#{rhs_ssa}.truncate #{w})"
                   end
                 else
                   return nil
                 end

      prop = lean_cmp(cl.op, lhs_ssa, rhs_lean, signed) || return nil
      PathFact.new(prop, cl.to_crystal, used, span)
    end

    private def self.parse_const_or_int(token : String) : BigInt?
      raw = token.lstrip("::")
      return INT_CONST_VALUES[raw] if INT_CONST_VALUES.has_key?(raw)
      clean = raw.sub(/_[iu]\d+\z/, "").gsub('_', "")
      clean.to_big_i
    rescue
      nil
    end

    private def self.lean_cmp(op : String, lhs : String, rhs : String, signed : Bool) : String?
      case op
      when "<"  then signed ? "BitVec.slt #{lhs} #{rhs}" : "BitVec.ult #{lhs} #{rhs}"
      when "<=" then signed ? "BitVec.sle #{lhs} #{rhs}" : "BitVec.ule #{lhs} #{rhs}"
      when ">"  then signed ? "BitVec.slt #{rhs} #{lhs}" : "BitVec.ult #{rhs} #{lhs}"
      when ">=" then signed ? "BitVec.sle #{rhs} #{lhs}" : "BitVec.ule #{rhs} #{lhs}"
      when "==" then "#{lhs} = #{rhs}"
      when "!=" then "#{lhs} ≠ #{rhs}"
      else           nil
      end
    end
  end
end
