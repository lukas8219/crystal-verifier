require "digest/sha256"
require "../cir"
require "./compiler_hook"
require "./manifest"

module CrystalVerifier::Frontend
  # Lowers a post-semantic Crystal::Program into deterministic CIR v0.1 JSON
  # with Effect Lattice inference, SubsetGate diagnostics, and SHA-256 AST drift hashing.
  class CirDumper
    getter diagnostics : Array(CIR::Diagnostic)

    MAX_AST_DEPTH = 2048

    def initialize(
      @analysis : AnalysisResult,
      @manifest : Manifest? = nil,
    )
      @diagnostics = [] of CIR::Diagnostic
      @visited_types = Set(String).new
      @types = {} of String => CIR::TypeDef
      @functions = {} of String => CIR::Function
      @instantiated_by_loc = {} of Tuple(String, Int32, Int32, String) => Array(Crystal::Def)
      @ast_depth = 0
    end

    def dump : CIR::Module
      build_instantiated_def_index
      collect_types(@analysis.program)
      collect_top_level_defs(@analysis.program)

      sorted_types = @types.values.sort_by(&.name)
      sorted_funcs = @functions.values.sort_by(&.id)
      sorted_diags = @diagnostics.sort_by { |d| {d.span.file, d.span.line, d.span.column, d.code, d.message} }

      drift_hash = compute_module_drift_hash(sorted_types, sorted_funcs)

      CIR::Module.new(
        entrypoint: @analysis.entrypoint,
        drift_hash: drift_hash,
        types: sorted_types,
        functions: sorted_funcs,
        diagnostics: sorted_diags,
        crystal_version: Crystal::VERSION,
        endianness: "little",
      )
    end

    private def build_instantiated_def_index : Nil
      collector = InstantiatedDefCollector.new
      @analysis.node.accept(collector)
      collector.defs_by_name.each do |dname, list|
        list.each do |td|
          loc = td.location
          next unless loc
          file = loc.filename.as?(String)
          next unless file
          next if file.starts_with?("/usr/share/crystal/")
          key = {file, loc.line_number, loc.column_number, dname}
          (@instantiated_by_loc[key] ||= [] of Crystal::Def) << td
        end
      end
    end

    private def resolve_typed_def(d : Crystal::Def) : Crystal::Def
      if d.body.type?
        return d
      end
      if loc = d.location
        if file = loc.filename.as?(String)
          key = {file, loc.line_number, loc.column_number, d.name}
          if matches = @instantiated_by_loc[key]?
            if typed = matches.find { |m| m.body.type? }
              return typed
            end
            return matches.first unless matches.empty?
          end
        end
      end
      d
    end

    private def collect_types(container : Crystal::Type) : Nil
      subtypes = container.types?
      return unless subtypes

      subtypes.keys.sort.each do |name|
        type = subtypes[name]
        full_name = type.to_s
        next if @visited_types.includes?(full_name)
        @visited_types << full_name

        # Skip crystal stdlib/compiler internal namespace dumps unless explicitly targeted
        should_extract = selected_type?(type)
        if should_extract
          extract_type_and_defs(type)
        end

        collect_types(type)
      end
    end

    private def collect_top_level_defs(program : Crystal::Type) : Nil
      defs = program.defs
      return unless defs
      entry_dir = File.dirname(@analysis.entrypoint)
      defs.keys.sort.each do |def_name|
        defs[def_name].each_with_index do |dwm, idx|
          d = resolve_typed_def(dwm.def)
          file = d.location.try { |l| l.filename.as?(String) }
          next unless file
          next if file.starts_with?("/usr/share/crystal/") || file.includes?("/lib/")
          next unless file == @analysis.entrypoint || file.starts_with?(entry_dir + "/")
          if m = @manifest
            if !m.targets.empty? && !m.audit_all_classes
              next unless m.matches_target?("Program", d.name)
            end
          end
          extract_def("Program", d, idx)
        end
      end
    end

    private def selected_type?(type : Crystal::Type) : Bool
      full_name = type.to_s
      if has_annotation?(type, "Verify")
        return true
      end
      if m = @manifest
        if m.targets.empty? && !m.audit_all_classes
          return user_defined_type?(type)
        end
        return true if m.matches_target?(full_name)
        if defs = type.defs
          return true if defs.keys.any? { |dn| m.matches_target?(full_name, dn) }
        end
        if type.responds_to?(:metaclass) && type.metaclass != type
          if mdefs = type.metaclass.defs
            return true if mdefs.keys.any? { |dn| m.matches_target?(full_name, dn) || m.matches_target?("#{full_name}.class", dn) }
          end
        end
        return false
      end
      user_defined_type?(type)
    end

    private def user_defined_type?(type : Crystal::Type) : Bool
      locs = type.locations
      return false unless locs && !locs.empty?
      entry_dir = File.dirname(@analysis.entrypoint)
      locs.any? do |loc|
        file = loc.filename.as?(String)
        next false unless file
        file.starts_with?(entry_dir) && !file.includes?("/lib/")
      end
    end

    private def has_annotation?(type : Crystal::Type, ann_name : String) : Bool
      return false unless type.responds_to?(:all_annotations)
      anns = type.all_annotations
      return false unless anns
      anns.any? { |a| (a.type?.try(&.to_s) || a.path.to_s) == ann_name }
    end

    private def has_def_annotation?(d : Crystal::Def, ann_name : String) : Bool
      anns = d.annotations(ann_name)
      return false unless anns
      !anns.empty?
    rescue
      false
    end

    private def extract_type_and_defs(type : Crystal::Type) : Nil
      full_name = type.to_s
      kind = classify_type(type)
      return unless kind

      fields = extract_fields(type)
      variants = [] of String
      if type.is_a?(Crystal::UnionType)
        variants = type.union_types.map(&.to_s).sort
      elsif type.is_a?(Crystal::EnumType)
        variants = type.types.compact_map { |name, val| val.is_a?(Crystal::Const) ? name : nil }
      end

      includes_comparable = false
      if type.is_a?(Crystal::ModuleType)
        includes_comparable = type.parents.try(&.any? { |p| p.to_s == "Comparable" }) || false
      end

      is_flags = type.is_a?(Crystal::EnumType) && has_annotation?(type, "Flags")
      immutable = has_annotation?(type, "Immutable") ||
                  (@manifest.try(&.immutables.includes?(full_name)) || false)

      invariants = extract_string_annotations(type, "Invariant")
      if m = @manifest
        if extra = m.invariants[full_name]?
          invariants = (invariants + extra).uniq
        end
      end

      ann_names = [] of String
      if type.responds_to?(:all_annotations)
        if anns = type.all_annotations
          ann_names = anns.map { |a| a.type?.try(&.to_s) || a.path.to_s }.uniq.sort
        end
      end

      span = type_span(type)
      @types[full_name] = CIR::TypeDef.new(
        name: full_name,
        kind: kind,
        span: span,
        is_flags: is_flags,
        immutable: immutable,
        includes_comparable: includes_comparable,
        variants: variants,
        fields: fields,
        invariants: invariants,
        annotations: ann_names,
      )

      if defs = type.defs
        defs.keys.sort.each do |def_name|
          defs[def_name].each_with_index do |dwm, idx|
            d = resolve_typed_def(dwm.def)
            next unless selected_def?(full_name, d)
            extract_def(full_name, d, idx)
          end
        end
      end

      if type.responds_to?(:metaclass) && type.metaclass != type
        meta = type.metaclass
        if mdefs = meta.defs
          mdefs.keys.sort.each do |def_name|
            mdefs[def_name].each_with_index do |dwm, idx|
              d = resolve_typed_def(dwm.def)
              next unless selected_def?("#{full_name}.class", d) || selected_def?(full_name, d)
              extract_def(full_name, d, idx, is_class_method: true)
            end
          end
        end
      end
    end

    private def selected_def?(owner : String, d : Crystal::Def) : Bool
      if d.location.try { |l| l.filename.as?(String) }.try { |f| f.starts_with?("/usr/share/crystal/") }
        return false
      end
      if m = @manifest
        return true if m.audit_all_classes && m.targets.empty?
        return true if m.matches_target?(owner, d.name)
        return true if m.targets.empty?
        return false
      end
      true
    end

    private def classify_type(type : Crystal::Type) : CIR::TypeKind?
      case type
      when Crystal::EnumType
        CIR::TypeKind::Enum
      when Crystal::UnionType
        CIR::TypeKind::Union
      when Crystal::AliasType
        CIR::TypeKind::Alias
      when Crystal::NonGenericClassType
        type.struct? ? CIR::TypeKind::Struct : CIR::TypeKind::Class
      when Crystal::GenericClassType
        type.struct? ? CIR::TypeKind::Struct : CIR::TypeKind::Class
      when Crystal::GenericClassInstanceType
        type.struct? ? CIR::TypeKind::Struct : CIR::TypeKind::Class
      when Crystal::NonGenericModuleType, Crystal::GenericModuleType
        CIR::TypeKind::Module
      else
        nil
      end
    end

    private def extract_fields(type : Crystal::Type) : Array(CIR::Field)
      fields = [] of CIR::Field
      return fields unless type.responds_to?(:instance_vars)
      ivars = type.instance_vars
      ivars.keys.sort.each do |ivar_name|
        ivar = ivars[ivar_name]
        ivar_type = ivar.type?.try(&.to_s) || "Unknown"
        guarded_by = @manifest.try(&.guarded_by["#{type}##{ivar_name}"]?)
        span = ivar.location.try { |l| span_from_loc(l) }
        channel_capacity = if ivar_type.lstrip(':').starts_with?("Channel(")
                             extract_channel_capacity(type, ivar_name)
                           else
                             nil
                           end
        fields << CIR::Field.new(
          name: ivar_name,
          type_name: ivar_type,
          guarded_by: guarded_by,
          immutable: false,
          span: span,
          channel_capacity: channel_capacity,
        )
      end
      fields
    rescue
      fields || [] of CIR::Field
    end

    private def extract_channel_capacity(type : Crystal::Type, ivar_name : String) : Int32?
      return nil unless type.responds_to?(:get_instance_var_initializer)
      init = type.get_instance_var_initializer(ivar_name)
      return nil unless init
      node : Crystal::ASTNode = init.value
      loop do
        case node
        when Crystal::Cast
          node = node.obj
        when Crystal::Expressions
          last = node.expressions.last?
          return nil unless last
          node = last
        when Crystal::Call
          if (expanded = node.expanded) && !expanded.same?(node)
            node = expanded
          else
            break
          end
        else
          break
        end
      end
      return nil unless node.is_a?(Crystal::Call) && node.name == "new"
      if named_args = node.named_args
        if cap_arg = named_args.find { |na| na.name == "capacity" }
          val = cap_arg.value
          return val.as(Crystal::NumberLiteral).value.to_i? if val.is_a?(Crystal::NumberLiteral)
          return nil
        end
      end
      return 0 if node.args.empty?
      first = node.args.first
      return first.as(Crystal::NumberLiteral).value.to_i? if first.is_a?(Crystal::NumberLiteral)
      nil
    rescue
      nil
    end

    private def extract_def(owner : String, d : Crystal::Def, overload_idx : Int32, is_class_method : Bool = false) : Nil
      sep = is_class_method ? "." : "#"
      base_id = "#{owner}#{sep}#{d.name}"
      id = @functions.has_key?(base_id) ? "#{base_id}@#{overload_idx}" : base_id

      params = d.args.map do |arg|
        tname = arg.type?.try(&.to_s) || arg.restriction.try(&.to_s) || "Unknown"
        CIR::Param.new(
          name: arg.name,
          type_name: tname,
          copy_on_pass: value_type_name?(tname),
        )
      end

      effects = Set(CIR::Effect).new
      calls = Set(String).new
      guarded_locks = Set(String).new

      body_stmts = lower_node_to_stmts(d.body, effects, calls, guarded_locks)
      effect_list = effects.empty? ? [CIR::Effect::Pure] : CIR::EffectSet.new(effects.to_a).effects
      ret_type = begin
        dt = d.type?.try(&.to_s)
        bt = d.body.type?.try(&.to_s)
        rt = d.return_type.try(&.to_s)
        if dt && !dt.empty? && dt != "Nil"
          dt
        elsif rt && !rt.empty?
          rt
        elsif bt && !bt.empty? && bt != "Nil"
          bt
        elsif d.body.is_a?(Crystal::Nop) || d.body.is_a?(Crystal::NilLiteral)
          "Nil"
        else
          "Unknown"
        end
      end
      span = span_from_node(d)
      fn_hash = Digest::SHA256.hexdigest("#{id}|#{ret_type}|#{params.map(&.type_name).join(",")}|#{d.body}")

      requires = extract_def_annotations(d, "Requires")
      ensures = extract_def_annotations(d, "Ensures")

      @functions[id] = CIR::Function.new(
        id: id,
        owner: owner,
        name: d.name,
        params: params,
        return_type: ret_type,
        effects: effect_list,
        requires: requires,
        ensures: ensures,
        guarded_locks: guarded_locks.to_a.sort,
        calls: calls.to_a.sort,
        body: body_stmts,
        span: span,
        drift_hash: fn_hash,
      )
    end

    private def extract_def_annotations(d : Crystal::Def, ann_name : String) : Array(String)
      result = [] of String
      return result unless d.responds_to?(:all_annotations)
      anns = d.all_annotations
      return result unless anns
      anns.each do |ann|
        next unless (ann.type?.try(&.to_s) || ann.path.to_s) == ann_name
        ann.args.each { |a| result << a.to_s.strip('"') }
      end
      result
    rescue
      result || [] of String
    end

    private def lower_node_to_stmts(
      node : Crystal::ASTNode,
      effects : Set(CIR::Effect),
      calls : Set(String),
      guarded_locks : Set(String),
    ) : Array(CIR::Stmt)
      stmts = [] of CIR::Stmt
      if @ast_depth > MAX_AST_DEPTH
        stmts << CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(kind: "unsupported", type_name: "Unknown", name: "MAX_AST_DEPTH", span: span_from_node(node)),
          span: span_from_node(node),
        )
        return stmts
      end
      @ast_depth += 1
      begin
        case node
        when Crystal::Nop
          return stmts
        when Crystal::Expressions
          node.expressions.each do |sub|
            stmts.concat(lower_node_to_stmts(sub, effects, calls, guarded_locks))
          end
        when Crystal::Assign
          rhs = lower_expr(node.value, effects, calls, guarded_locks)
          is_ivar = node.target.is_a?(Crystal::InstanceVar)
          effects << CIR::Effect::LocalMut if is_ivar
          stmts << CIR::Stmt.new(
            kind: is_ivar ? "ivar_assign" : "assign",
            target: node.target.to_s,
            expr: rhs,
            span: span_from_node(node),
          )
        when Crystal::OpAssign
          rhs = lower_expr(node.value, effects, calls, guarded_locks)
          effects << CIR::Effect::LocalMut if node.target.is_a?(Crystal::InstanceVar)
          stmts << CIR::Stmt.new(
            kind: node.target.is_a?(Crystal::InstanceVar) ? "ivar_assign" : "assign",
            target: node.target.to_s,
            expr: rhs,
            span: span_from_node(node),
          )
        when Crystal::If
          cond = lower_expr(node.cond, effects, calls, guarded_locks)
          if node.type?.try(&.to_s) == "Bool"
            then_e = lower_expr(node.then, effects, calls, guarded_locks)
            else_e = lower_expr(node.else, effects, calls, guarded_locks)
            if recovered = recover_bool_op(cond, then_e, else_e, span_from_node(node))
              stmts << CIR::Stmt.new(kind: "expr", expr: recovered, span: span_from_node(node))
              return stmts
            end
          end
          then_body = lower_node_to_stmts(node.then, effects, calls, guarded_locks)
          else_body = lower_node_to_stmts(node.else, effects, calls, guarded_locks)
          stmts << CIR::Stmt.new(
            kind: "if",
            cond: cond,
            body: then_body,
            else_body: else_body,
            span: span_from_node(node),
          )
        when Crystal::Unless
          cond = lower_expr(node.cond, effects, calls, guarded_locks)
          then_body = lower_node_to_stmts(node.then, effects, calls, guarded_locks)
          else_body = lower_node_to_stmts(node.else, effects, calls, guarded_locks)
          stmts << CIR::Stmt.new(
            kind: "if",
            cond: CIR::Expr.new(
              kind: "prim",
              type_name: "Bool",
              op: CIR::PrimOp::BoolNot,
              name: "!",
              args: [cond],
              span: span_from_node(node.cond),
            ),
            body: then_body,
            else_body: else_body,
            span: span_from_node(node),
          )
        when Crystal::Case
          case_cond = node.cond.try { |c| lower_expr(c, effects, calls, guarded_locks) }
          branches = node.whens.map do |wh|
            cond_exprs = wh.conds.map do |wc|
              wc_expr = lower_expr(wc, effects, calls, guarded_locks)
              if case_cond
                CIR::Expr.new(
                  kind: "prim",
                  type_name: "Bool",
                  op: CIR::PrimOp::Eq,
                  name: "==",
                  args: [case_cond, wc_expr],
                  span: span_from_node(wc),
                )
              else
                wc_expr
              end
            end
            when_cond = if cond_exprs.empty?
                          CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(false), span: span_from_node(wh))
                        else
                          cond_exprs.reduce do |lhs, rhs|
                            CIR::Expr.new(
                              kind: "prim",
                              type_name: "Bool",
                              op: CIR::PrimOp::BoolOr,
                              name: "||",
                              args: [lhs, rhs],
                              span: span_from_node(wh),
                            )
                          end
                        end
            when_body = lower_node_to_stmts(wh.body, effects, calls, guarded_locks)
            {when_cond, when_body, span_from_node(wh)}
          end
          acc = node.else.try { |e| lower_node_to_stmts(e, effects, calls, guarded_locks) } || [] of CIR::Stmt
          branches.reverse_each do |(when_cond, when_body, wh_span)|
            acc = [CIR::Stmt.new(
              kind: "if",
              cond: when_cond,
              body: when_body,
              else_body: acc,
              span: wh_span,
            )]
          end
          stmts.concat(acc)
        when Crystal::MultiAssign
          values = node.values.map { |v| lower_expr(v, effects, calls, guarded_locks) }
          node.targets.each_with_index do |target, idx|
            is_ivar = target.is_a?(Crystal::InstanceVar)
            effects << CIR::Effect::LocalMut if is_ivar
            stmts << CIR::Stmt.new(
              kind: is_ivar ? "ivar_assign" : "assign",
              target: target.to_s,
              expr: values[idx]?,
              span: span_from_node(node),
            )
          end
          if values.size > node.targets.size
            values[node.targets.size..].each_with_index do |extra_rhs, offset|
              stmts << CIR::Stmt.new(
                kind: "expr",
                expr: extra_rhs,
                span: span_from_node(node.values[node.targets.size + offset]),
              )
            end
          end
        when Crystal::While
          cond = lower_expr(node.cond, effects, calls, guarded_locks)
          body = lower_node_to_stmts(node.body, effects, calls, guarded_locks)
          stmts << CIR::Stmt.new(
            kind: "while",
            cond: cond,
            body: body,
            span: span_from_node(node),
          )
        when Crystal::Until
          cond = lower_expr(node.cond, effects, calls, guarded_locks)
          body = lower_node_to_stmts(node.body, effects, calls, guarded_locks)
          stmts << CIR::Stmt.new(
            kind: "while",
            cond: CIR::Expr.new(
              kind: "prim",
              type_name: "Bool",
              op: CIR::PrimOp::BoolNot,
              name: "!",
              args: [cond],
              span: span_from_node(node.cond),
            ),
            body: body,
            span: span_from_node(node),
          )
        when Crystal::Return
          val = node.exp.try { |e| lower_expr(e, effects, calls, guarded_locks) }
          stmts << CIR::Stmt.new(
            kind: "return",
            expr: val,
            span: span_from_node(node),
          )
        when Crystal::Break
          val = node.exp.try { |e| lower_expr(e, effects, calls, guarded_locks) }
          stmts << CIR::Stmt.new(kind: "break", expr: val, span: span_from_node(node))
        when Crystal::Next
          val = node.exp.try { |e| lower_expr(e, effects, calls, guarded_locks) }
          stmts << CIR::Stmt.new(kind: "next", expr: val, span: span_from_node(node))
        when Crystal::Yield
          effects << CIR::Effect::CanYield
          lowered_exps = node.exps.map { |e| lower_expr(e, effects, calls, guarded_locks) }
          scope_expr = node.scope.try { |s| lower_expr(s, effects, calls, guarded_locks) }
          span = span_from_node(node)
          stmts << CIR::Stmt.new(
            kind: "yield",
            expr: CIR::Expr.new(
              kind: "yield",
              type_name: "Unknown",
              name: "yield",
              target: scope_expr,
              args: lowered_exps,
              span: span,
            ),
            span: span,
          )
        when Crystal::ExceptionHandler
          body = lower_node_to_stmts(node.body, effects, calls, guarded_locks)
          else_body = [] of CIR::Stmt
          if rescues = node.rescues
            rescues.each do |res|
              else_body.concat(lower_node_to_stmts(res.body, effects, calls, guarded_locks))
            end
          end
          if node_else = node.else
            else_body.concat(lower_node_to_stmts(node_else, effects, calls, guarded_locks))
          end
          ensure_body = node.ensure.try { |e| lower_node_to_stmts(e, effects, calls, guarded_locks) } || [] of CIR::Stmt
          stmts << CIR::Stmt.new(
            kind: "try_ensure",
            body: body,
            else_body: else_body,
            ensure_body: ensure_body,
            span: span_from_node(node),
          )
        when Crystal::Call
          if node.name == "synchronize" && (blk = node.block)
            lock_name = node.obj.try(&.to_s) || "@lock"
            guarded_locks << lock_name
            effects << CIR::Effect::SharedMut
            block_body = lower_node_to_stmts(blk.body, effects, calls, guarded_locks)
            stmts << CIR::Stmt.new(
              kind: "sync",
              lock_name: lock_name,
              body: block_body,
              span: span_from_node(node),
            )
          elsif node.name == "spawn" && (blk = node.block)
            effects << CIR::Effect::CanYield
            calls << "spawn"
            block_body = lower_node_to_stmts(blk.body, effects, calls, guarded_locks)
            stmts << CIR::Stmt.new(
              kind: "spawn",
              body: block_body,
              span: span_from_node(node),
            )
          elsif node.name == "loop" && (blk = node.block)
            block_body = lower_node_to_stmts(blk.body, effects, calls, guarded_locks)
            stmts << CIR::Stmt.new(
              kind: "while",
              cond: CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(true), span: span_from_node(node)),
              body: block_body,
              span: span_from_node(node),
            )
          elsif node.name == "raise"
            effects << CIR::Effect::MayRaise
            stmts << CIR::Stmt.new(
              kind: "raise",
              message: node.args.first?.try(&.to_s),
              span: span_from_node(node),
            )
          elsif (expanded = node.expanded) && !expanded.same?(node)
            return lower_node_to_stmts(expanded, effects, calls, guarded_locks)
          else
            # Check for mutating Hash.new { |h, k| ... }
            if hash_default_block?(node)
              @diagnostics << CIR::Diagnostic.new(
                code: "SG001_MUTATING_HASH_DEFAULT",
                severity: "error",
                message: "Hash.new with default block is forbidden by SubsetGate (mutates on read)",
                span: span_from_node(node),
              )
            end
            expr = lower_expr(node, effects, calls, guarded_locks)
            stmts << CIR::Stmt.new(kind: "expr", expr: expr, span: span_from_node(node))
          end
        else
          expr = lower_expr(node, effects, calls, guarded_locks)
          stmts << CIR::Stmt.new(kind: "expr", expr: expr, span: span_from_node(node))
        end
      ensure
        @ast_depth -= 1
      end
      stmts
    end

    private def lower_expr(
      node : Crystal::ASTNode,
      effects : Set(CIR::Effect),
      calls : Set(String),
      guarded_locks : Set(String),
    ) : CIR::Expr
      tname = node.type?.try(&.to_s) || "Unknown"
      span = span_from_node(node)
      if @ast_depth > MAX_AST_DEPTH
        return CIR::Expr.new(kind: "unsupported", type_name: tname, name: "MAX_AST_DEPTH", span: span)
      end
      @ast_depth += 1
      begin
        case node
        when Crystal::NumberLiteral
          CIR::Expr.new(kind: node.kind.to_s.starts_with?('f') ? "lit_float" : "lit_int", type_name: tname, value: JSON::Any.new(node.value), span: span)
        when Crystal::BoolLiteral
          CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(node.value), span: span)
        when Crystal::StringLiteral
          CIR::Expr.new(kind: "lit_string", type_name: "String", value: JSON::Any.new(node.value), span: span)
        when Crystal::CharLiteral
          CIR::Expr.new(kind: "lit_char", type_name: "Char", value: JSON::Any.new(node.value.to_s), span: span)
        when Crystal::NilLiteral
          CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: span)
        when Crystal::SymbolLiteral
          CIR::Expr.new(kind: "lit_symbol", type_name: "Symbol", value: JSON::Any.new(node.value), span: span)
        when Crystal::ClassVar
          CIR::Expr.new(kind: "cvar", type_name: tname, name: node.name, span: span)
        when Crystal::Global
          CIR::Expr.new(kind: "global", type_name: tname, name: node.name, span: span)
        when Crystal::Path
          if resolved = resolve_int_constant(node, tname)
            CIR::Expr.new(kind: "lit_int", type_name: resolved[0], value: JSON::Any.new(resolved[1]), span: span)
          else
            CIR::Expr.new(kind: "path", type_name: tname, name: node.to_s, span: span)
          end
        when Crystal::RangeLiteral
          from_expr = lower_expr(node.from, effects, calls, guarded_locks)
          to_expr = lower_expr(node.to, effects, calls, guarded_locks)
          CIR::Expr.new(
            kind: "range",
            type_name: tname,
            value: JSON::Any.new(node.exclusive?),
            args: [from_expr, to_expr],
            span: span,
          )
        when Crystal::Var
          CIR::Expr.new(kind: "var", type_name: tname, name: node.name, span: span)
        when Crystal::InstanceVar
          CIR::Expr.new(kind: "ivar", type_name: tname, name: node.name, span: span)
        when Crystal::Assign
          val_expr = lower_expr(node.value, effects, calls, guarded_locks)
          CIR::Expr.new(
            kind: "assign_expr",
            type_name: tname,
            name: node.target.to_s,
            args: [val_expr],
            span: span,
          )
        when Crystal::IsA
          CIR::Expr.new(
            kind: "prim",
            type_name: "Bool",
            op: CIR::PrimOp::UnionTagCheck,
            name: "is_a?",
            target: lower_expr(node.obj, effects, calls, guarded_locks),
            args: [CIR::Expr.new(kind: "lit_string", type_name: "String", value: JSON::Any.new(node.const.to_s), span: span_from_node(node.const))],
            span: span,
          )
        when Crystal::Cast
          effects << CIR::Effect::MayRaise
          CIR::Expr.new(
            kind: "prim",
            type_name: tname,
            op: CIR::PrimOp::UnionDowncastChecked,
            name: "as",
            target: lower_expr(node.obj, effects, calls, guarded_locks),
            span: span,
          )
        when Crystal::NilableCast
          CIR::Expr.new(
            kind: "prim",
            type_name: tname,
            op: CIR::PrimOp::UnionDowncastNilable,
            name: "as?",
            target: lower_expr(node.obj, effects, calls, guarded_locks),
            span: span,
          )
        when Crystal::Nop
          CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: span)
        when Crystal::And
          left = lower_expr(node.left, effects, calls, guarded_locks)
          right = lower_expr(node.right, effects, calls, guarded_locks)
          CIR::Expr.new(
            kind: "prim",
            type_name: "Bool",
            op: CIR::PrimOp::BoolAnd,
            name: "&&",
            args: [left, right],
            span: span,
          )
        when Crystal::Or
          left = lower_expr(node.left, effects, calls, guarded_locks)
          right = lower_expr(node.right, effects, calls, guarded_locks)
          CIR::Expr.new(
            kind: "prim",
            type_name: "Bool",
            op: CIR::PrimOp::BoolOr,
            name: "||",
            args: [left, right],
            span: span,
          )
        when Crystal::Not
          exp = lower_expr(node.exp, effects, calls, guarded_locks)
          CIR::Expr.new(
            kind: "prim",
            type_name: "Bool",
            op: CIR::PrimOp::BoolNot,
            name: "!",
            args: [exp],
            span: span,
          )
        when Crystal::If
          cond_expr = lower_expr(node.cond, effects, calls, guarded_locks)
          then_expr = lower_expr(node.then, effects, calls, guarded_locks)
          else_expr = lower_expr(node.else, effects, calls, guarded_locks)
          if tname == "Bool"
            if recovered = recover_bool_op(cond_expr, then_expr, else_expr, span)
              return recovered
            end
          end
          CIR::Expr.new(
            kind: "if",
            type_name: tname,
            target: cond_expr,
            args: [then_expr, else_expr],
            span: span,
          )
        when Crystal::Unless
          cond_expr = lower_expr(node.cond, effects, calls, guarded_locks)
          not_cond = CIR::Expr.new(
            kind: "prim",
            type_name: "Bool",
            op: CIR::PrimOp::BoolNot,
            name: "!",
            args: [cond_expr],
            span: span_from_node(node.cond),
          )
          then_expr = lower_expr(node.then, effects, calls, guarded_locks)
          else_expr = lower_expr(node.else, effects, calls, guarded_locks)
          CIR::Expr.new(
            kind: "if",
            type_name: tname,
            target: not_cond,
            args: [then_expr, else_expr],
            span: span,
          )
        when Crystal::Expressions
          if node.expressions.empty?
            CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: span)
          elsif node.expressions.size == 1
            lower_expr(node.expressions.first, effects, calls, guarded_locks)
          else
            block_stmts = [] of CIR::Stmt
            node.expressions.each do |sub|
              block_stmts.concat(lower_node_to_stmts(sub, effects, calls, guarded_locks))
            end
            CIR::Expr.new(
              kind: "block",
              type_name: tname,
              inlined_block: block_stmts,
              span: span,
            )
          end
        when Crystal::Yield
          effects << CIR::Effect::CanYield
          lowered_exps = node.exps.map { |e| lower_expr(e, effects, calls, guarded_locks) }
          scope_expr = node.scope.try { |s| lower_expr(s, effects, calls, guarded_locks) }
          CIR::Expr.new(
            kind: "yield",
            type_name: tname,
            name: "yield",
            target: scope_expr,
            args: lowered_exps,
            span: span,
          )
        when Crystal::Call
          if node.name == "synchronize" && (blk = node.block)
            lock_name = node.obj.try(&.to_s) || "@lock"
            guarded_locks << lock_name
            effects << CIR::Effect::SharedMut
            calls << (node.obj ? "#{node.obj.not_nil!.type?.try(&.to_s) || node.obj}##{node.name}" : node.name)
            target_expr = node.obj.try { |o| lower_expr(o, effects, calls, guarded_locks) }
            arg_exprs = node.args.map { |a| lower_expr(a, effects, calls, guarded_locks) }
            block_stmts = lower_node_to_stmts(blk.body, effects, calls, guarded_locks)
            sync_stmt = CIR::Stmt.new(
              kind: "sync",
              lock_name: lock_name,
              body: block_stmts,
              span: span,
            )
            return CIR::Expr.new(
              kind: "call",
              type_name: tname,
              name: node.name,
              target: target_expr,
              args: arg_exprs,
              inlined_block: [sync_stmt],
              span: span,
            )
          elsif node.name == "spawn" && (blk = node.block)
            effects << CIR::Effect::CanYield
            calls << "spawn"
            target_expr = node.obj.try { |o| lower_expr(o, effects, calls, guarded_locks) }
            arg_exprs = node.args.map { |a| lower_expr(a, effects, calls, guarded_locks) }
            block_stmts = lower_node_to_stmts(blk.body, effects, calls, guarded_locks)
            spawn_stmt = CIR::Stmt.new(
              kind: "spawn",
              body: block_stmts,
              span: span,
            )
            return CIR::Expr.new(
              kind: "call",
              type_name: tname,
              name: node.name,
              target: target_expr,
              args: arg_exprs,
              inlined_block: [spawn_stmt],
              span: span,
            )
          elsif node.name == "loop" && (blk = node.block)
            calls << (node.obj ? "#{node.obj.not_nil!.type?.try(&.to_s) || node.obj}##{node.name}" : node.name)
            target_expr = node.obj.try { |o| lower_expr(o, effects, calls, guarded_locks) }
            arg_exprs = node.args.map { |a| lower_expr(a, effects, calls, guarded_locks) }
            block_stmts = lower_node_to_stmts(blk.body, effects, calls, guarded_locks)
            while_stmt = CIR::Stmt.new(
              kind: "while",
              cond: CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(true), span: span),
              body: block_stmts,
              span: span,
            )
            return CIR::Expr.new(
              kind: "call",
              type_name: tname,
              name: node.name,
              target: target_expr,
              args: arg_exprs,
              inlined_block: [while_stmt],
              span: span,
            )
          end

          if (expanded = node.expanded) && !expanded.same?(node)
            return lower_expr(expanded, effects, calls, guarded_locks)
          end

          calls << (node.obj ? "#{node.obj.not_nil!.type?.try(&.to_s) || node.obj}##{node.name}" : node.name)
          prim_op = classify_prim_op(node)
          target_expr = node.obj.try { |o| lower_expr(o, effects, calls, guarded_locks) }
          arg_exprs = node.args.map { |a| lower_expr(a, effects, calls, guarded_locks) }
          inlined_block = if blk = node.block
                            stmts_in_blk = lower_node_to_stmts(blk.body, effects, calls, guarded_locks)
                            stmts_in_blk.empty? ? nil : stmts_in_blk
                          else
                            nil
                          end

          if node.name == "yield" || node.name == "spawn" || node.name == "sleep" || node.name == "receive"
            effects << CIR::Effect::CanYield
          end
          if node.name.includes?("unsafe") || node.name == "mmap" || node.name == "munmap"
            effects << CIR::Effect::UnsafePtr
          end

          if prim_op
            if may_raise_prim_op?(prim_op)
              effects << CIR::Effect::MayRaise
            end
            all_args = target_expr ? ([target_expr] + arg_exprs) : arg_exprs
            CIR::Expr.new(
              kind: "prim",
              type_name: tname,
              op: prim_op,
              name: node.name,
              args: all_args,
              inlined_block: inlined_block,
              span: span,
            )
          else
            split_meta : JSON::Any? = nil
            if node.name == "split"
              if nargs = node.named_args
                if re_arg = nargs.find { |na| na.name == "remove_empty" }
                  unless re_arg.value.is_a?(Crystal::BoolLiteral) && re_arg.value.as(Crystal::BoolLiteral).value == false
                    split_meta = JSON::Any.new("remove_empty")
                  end
                end
              end
            end
            CIR::Expr.new(
              kind: "call",
              type_name: tname,
              name: node.name,
              target: target_expr,
              args: arg_exprs,
              value: split_meta,
              inlined_block: inlined_block,
              span: span,
            )
          end
        else
          CIR::Expr.new(
            kind: "unsupported",
            type_name: tname,
            name: node.class.name,
            span: span,
          )
        end
      ensure
        @ast_depth -= 1
      end
    end

    private def may_raise_prim_op?(op : CIR::PrimOp) : Bool
      op.in?(
        CIR::PrimOp::AddChecked,
        CIR::PrimOp::SubChecked,
        CIR::PrimOp::MulChecked,
        CIR::PrimOp::NegChecked,
        CIR::PrimOp::FloorDiv,
        CIR::PrimOp::FloorMod,
        CIR::PrimOp::TruncDiv,
        CIR::PrimOp::TruncMod,
        CIR::PrimOp::IntCastChecked,
        CIR::PrimOp::NotNilChecked,
        CIR::PrimOp::SliceIndexChecked,
        CIR::PrimOp::ArrayIndexSignedChecked,
        CIR::PrimOp::UnionDowncastChecked,
      )
    end

    INT_TYPE_NAMES = Set{
      "Int8", "Int16", "Int32", "Int64", "Int128",
      "UInt8", "UInt16", "UInt32", "UInt64", "UInt128",
    }

    SIGNED_INT_TYPE_NAMES = Set{
      "Int8", "Int16", "Int32", "Int64", "Int128",
    }

    INT_CONSTANTS = {
      "Int8::MIN"    => {"Int8", "-128"},
      "Int8::MAX"    => {"Int8", "127"},
      "Int16::MIN"   => {"Int16", "-32768"},
      "Int16::MAX"   => {"Int16", "32767"},
      "Int32::MIN"   => {"Int32", "-2147483648"},
      "Int32::MAX"   => {"Int32", "2147483647"},
      "Int64::MIN"   => {"Int64", "-9223372036854775808"},
      "Int64::MAX"   => {"Int64", "9223372036854775807"},
      "Int128::MIN"  => {"Int128", "-170141183460469231731687303715884105728"},
      "Int128::MAX"  => {"Int128", "170141183460469231731687303715884105727"},
      "UInt8::MIN"   => {"UInt8", "0"},
      "UInt8::MAX"   => {"UInt8", "255"},
      "UInt16::MIN"  => {"UInt16", "0"},
      "UInt16::MAX"  => {"UInt16", "65535"},
      "UInt32::MIN"  => {"UInt32", "0"},
      "UInt32::MAX"  => {"UInt32", "4294967295"},
      "UInt64::MIN"  => {"UInt64", "0"},
      "UInt64::MAX"  => {"UInt64", "18446744073709551615"},
      "UInt128::MIN" => {"UInt128", "0"},
      "UInt128::MAX" => {"UInt128", "340282366920938463463374607431768211455"},
    }

    private def int_type_name?(tname : String?) : Bool
      return false unless t = tname
      INT_TYPE_NAMES.includes?(t)
    end

    private def signed_int_type_name?(tname : String?) : Bool
      return false unless t = tname
      SIGNED_INT_TYPE_NAMES.includes?(t)
    end

    private def resolve_int_constant(node : Crystal::Path, tname : String) : Tuple(String, String)?
      raw = node.to_s.lstrip("::")
      if info = INT_CONSTANTS[raw]?
        return info
      end
      if cnst = node.target_const
        if val = eval_const_int_ast(cnst.value)
          resolved_t = int_type_name?(tname) ? tname : (cnst.value.type?.try(&.to_s) || "Int32")
          return {resolved_t, val.to_s} if int_type_name?(resolved_t) && const_fits_bounds?(val, resolved_t)
        end
      end
      nil
    end

    private def eval_const_int_ast(node : Crystal::ASTNode, depth : Int32 = 0) : BigInt?
      return nil if depth > 16
      case node
      when Crystal::NumberLiteral
        return nil if node.kind.to_s.starts_with?('f')
        node.value.gsub('_', "").strip.to_big_i
      when Crystal::Path
        raw = node.to_s.lstrip("::")
        if info = INT_CONSTANTS[raw]?
          return info[1].to_big_i
        end
        if cnst = node.target_const
          return eval_const_int_ast(cnst.value, depth + 1)
        end
        nil
      when Crystal::Expressions
        node.expressions.size == 1 ? eval_const_int_ast(node.expressions.first, depth + 1) : nil
      when Crystal::Call
        if node.args.empty?
          case node.name
          when "-"
            inner = node.obj.try { |o| eval_const_int_ast(o, depth + 1) } || return nil
            return -inner
          when "to_i8", "to_i16", "to_i32", "to_i64", "to_i128",
               "to_u8", "to_u16", "to_u32", "to_u64", "to_u128",
               "to_i", "to_u"
            return node.obj.try { |o| eval_const_int_ast(o, depth + 1) }
          end
        elsif node.args.size == 1 && (obj = node.obj)
          lv = eval_const_int_ast(obj, depth + 1) || return nil
          rv = eval_const_int_ast(node.args[0], depth + 1) || return nil
          case node.name
          when "+"  then return lv + rv
          when "-"  then return lv - rv
          when "*"  then return lv * rv
          when "//" then return rv == 0 ? nil : lv // rv
          when "<<" then return (rv >= 0 && rv <= 128) ? (lv << rv.to_i32) : nil
          when ">>" then return (rv >= 0 && rv <= 128) ? (lv >> rv.to_i32) : nil
          end
        end
        nil
      else
        nil
      end
    rescue
      nil
    end

    private def const_fits_bounds?(val : BigInt, type_name : String) : Bool
      case type_name
      when "Int8"    then val >= -128 && val <= 127
      when "Int16"   then val >= -32768 && val <= 32767
      when "Int32"   then val >= -2147483648_i64 && val <= 2147483647_i64
      when "Int64"   then val >= (BigInt.new(-1) << 63) && val <= (BigInt.new(1) << 63) - 1
      when "Int128"  then val >= (BigInt.new(-1) << 127) && val <= (BigInt.new(1) << 127) - 1
      when "UInt8"   then val >= 0 && val <= 255
      when "UInt16"  then val >= 0 && val <= 65535
      when "UInt32"  then val >= 0 && val <= 4294967295_u64
      when "UInt64"  then val >= 0 && val <= (BigInt.new(1) << 64) - 1
      when "UInt128" then val >= 0 && val <= (BigInt.new(1) << 128) - 1
      else                false
      end
    end

    private def classify_prim_op(call : Crystal::Call) : CIR::PrimOp?
      obj_t = call.obj.try(&.type?.try(&.to_s))
      res_t = call.type?.try(&.to_s)
      is_int_arith = int_type_name?(obj_t) && int_type_name?(res_t)

      case call.name
      when "not_nil!" then CIR::PrimOp::NotNilChecked
      when "+"
        is_int_arith ? CIR::PrimOp::AddChecked : nil
      when "-"
        if call.args.empty? && signed_int_type_name?(obj_t) && int_type_name?(res_t)
          CIR::PrimOp::NegChecked
        elsif is_int_arith
          CIR::PrimOp::SubChecked
        else
          nil
        end
      when "*"
        is_int_arith ? CIR::PrimOp::MulChecked : nil
      when "&+"
        is_int_arith ? CIR::PrimOp::AddWrap : nil
      when "&-"
        is_int_arith ? CIR::PrimOp::SubWrap : nil
      when "&*"
        is_int_arith ? CIR::PrimOp::MulWrap : nil
      when "//"
        is_int_arith ? CIR::PrimOp::FloorDiv : nil
      when "%"
        is_int_arith ? CIR::PrimOp::FloorMod : nil
      when "tdiv"
        is_int_arith ? CIR::PrimOp::TruncDiv : nil
      when "remainder"
        is_int_arith ? CIR::PrimOp::TruncMod : nil
      when "/"
        (obj_t.in?("Float32", "Float64") || res_t.in?("Float32", "Float64")) ? CIR::PrimOp::FloatDiv : nil
      when "<<"
        is_int_arith ? CIR::PrimOp::CrystalShl : nil
      when ">>"
        is_int_arith ? CIR::PrimOp::CrystalShr : nil
      when "<=>" then CIR::PrimOp::RawSpaceship
      when "=="  then CIR::PrimOp::Eq
      when "==="
        (int_type_name?(obj_t) || obj_t.in?("Bool", "Symbol", "String", "Char", "Nil")) ? CIR::PrimOp::Eq : nil
      when "!=" then CIR::PrimOp::Neq
      when "<"  then CIR::PrimOp::Lt
      when "<=" then CIR::PrimOp::Lte
      when ">"  then CIR::PrimOp::Gt
      when ">=" then CIR::PrimOp::Gte
      when "&"  then is_int_arith ? CIR::PrimOp::BitAnd : nil
      when "|"  then is_int_arith ? CIR::PrimOp::BitOr : nil
      when "^"  then is_int_arith ? CIR::PrimOp::BitXor : nil
      when "~"  then is_int_arith ? CIR::PrimOp::BitNot : nil
      when "to_i8", "to_i16", "to_i32", "to_i64", "to_i128",
           "to_u8", "to_u16", "to_u32", "to_u64", "to_u128",
           "to_i", "to_u"
        (int_type_name?(obj_t) && int_type_name?(res_t)) ? CIR::PrimOp::IntCastChecked : nil
      when "[]"
        ot = obj_t || ""
        if ot.starts_with?("Slice(") || ot.starts_with?("StaticArray(") || ot == "Bytes"
          CIR::PrimOp::SliceIndexChecked
        elsif ot.starts_with?("Array(") || ot.starts_with?("Deque(")
          CIR::PrimOp::ArrayIndexSignedChecked
        else
          nil
        end
      else
        nil
      end
    end

    private def recover_bool_op(cond_expr : CIR::Expr, then_expr : CIR::Expr, else_expr : CIR::Expr, span : CIR::Span) : CIR::Expr?
      cond_var = (cond_expr.kind == "assign_expr" || cond_expr.kind == "var") ? cond_expr.name : nil
      inner_c = (cond_expr.kind == "assign_expr" && cond_expr.args[0]?) ? cond_expr.args[0] : cond_expr
      is_or = (cond_var && then_expr.kind == "var" && then_expr.name == cond_var) ||
              (then_expr.kind == "lit_bool" && then_expr.value.try(&.as_bool?) == true)
      is_and = (cond_var && else_expr.kind == "var" && else_expr.name == cond_var) ||
               (else_expr.kind == "lit_bool" && else_expr.value.try(&.as_bool?) == false)
      is_neg_and = (then_expr.kind == "lit_bool" && then_expr.value.try(&.as_bool?) == false)
      is_neg_or = (else_expr.kind == "lit_bool" && else_expr.value.try(&.as_bool?) == true)

      if is_or
        CIR::Expr.new(kind: "prim", type_name: "Bool", op: CIR::PrimOp::BoolOr, name: "||", args: [inner_c, else_expr], span: span)
      elsif is_and
        CIR::Expr.new(kind: "prim", type_name: "Bool", op: CIR::PrimOp::BoolAnd, name: "&&", args: [inner_c, then_expr], span: span)
      elsif is_neg_and
        not_c = CIR::Expr.new(kind: "prim", type_name: "Bool", op: CIR::PrimOp::BoolNot, name: "!", args: [inner_c], span: inner_c.span)
        CIR::Expr.new(kind: "prim", type_name: "Bool", op: CIR::PrimOp::BoolAnd, name: "&&", args: [not_c, else_expr], span: span)
      elsif is_neg_or
        not_c = CIR::Expr.new(kind: "prim", type_name: "Bool", op: CIR::PrimOp::BoolNot, name: "!", args: [inner_c], span: inner_c.span)
        CIR::Expr.new(kind: "prim", type_name: "Bool", op: CIR::PrimOp::BoolOr, name: "||", args: [not_c, then_expr], span: span)
      else
        nil
      end
    end

    private def hash_default_block?(node : Crystal::Call) : Bool
      node.name == "new" && node.block != nil && (node.obj.try(&.to_s) || "").starts_with?("Hash")
    end

    private def value_type_name?(tname : String) : Bool
      tname.in?("Int8", "Int16", "Int32", "Int64", "UInt8", "UInt16", "UInt32", "UInt64", "Bool", "Float32", "Float64", "Char")
    end

    private def extract_string_annotations(type : Crystal::Type, ann_name : String) : Array(String)
      result = [] of String
      return result unless type.responds_to?(:all_annotations)
      anns = type.all_annotations
      return result unless anns
      anns.each do |ann|
        next unless (ann.type?.try(&.to_s) || ann.path.to_s) == ann_name
        ann.args.each { |a| result << a.to_s.strip('"') }
      end
      result
    rescue
      result || [] of String
    end

    private def type_span(type : Crystal::Type) : CIR::Span
      loc = type.locations.try(&.first?)
      loc ? span_from_loc(loc) : CIR::Span.zero
    end

    private def span_from_node(node : Crystal::ASTNode) : CIR::Span
      loc = node.location
      loc ? span_from_loc(loc) : CIR::Span.zero
    end

    private def span_from_loc(loc : Crystal::Location) : CIR::Span
      eff = loc.expanded_location || loc
      file = eff.filename.as?(String) || ""
      CIR::Span.new(file, eff.line_number, eff.column_number)
    end

    private def compute_module_drift_hash(types : Array(CIR::TypeDef), funcs : Array(CIR::Function)) : String
      digest = Digest::SHA256.new
      digest.update("cir-v0.1\n")
      types.each do |t|
        digest.update("T:#{t.name}:#{t.kind}:#{t.fields.map { |f| "#{f.name}:#{f.type_name}" }.join(",")}\n")
      end
      funcs.each do |f|
        digest.update("F:#{f.id}:#{f.drift_hash}\n")
      end
      digest.final.hexstring
    end
  end
end
