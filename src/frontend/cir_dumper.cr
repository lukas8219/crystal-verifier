require "big"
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
      @known_type_names = Set(String).new
      @types = {} of String => CIR::TypeDef
      @functions = {} of String => CIR::Function
      @instantiated_by_loc = {} of Tuple(String, Int32, Int32, String) => Array(Crystal::Def)
      @reentrant_locks = Set(Tuple(String, String)).new
      @ast_depth = 0
    end

    def dump : CIR::Module
      build_instantiated_def_index
      collect_known_type_names(@analysis.program, Set(String).new)
      collect_types(@analysis.program)
      collect_top_level_defs(@analysis.program)
      collect_main_function(@analysis.node)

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

    private def collect_known_type_names(container : Crystal::Type, visited : Set(String)) : Nil
      subtypes = container.types?
      return unless subtypes
      subtypes.each_value do |type|
        full_name = type.to_s
        next if visited.includes?(full_name)
        visited << full_name
        @known_type_names << full_name if selected_type?(type)
        collect_known_type_names(type, visited)
      end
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

    private def collect_top_level_defs(program : Crystal::Program) : Nil
      entry_dir = File.dirname(File.expand_path(@analysis.entrypoint))
      entry_file = File.expand_path(@analysis.entrypoint)
      defs = program.defs
      return unless defs

      defs.keys.sort.each do |def_name|
        defs[def_name].each_with_index do |dwm, idx|
          d = resolve_typed_def(dwm.def)
          file = d.location.try { |l| l.filename.as?(String) }
          next unless file && user_file?(file, entry_dir)
          if m = @manifest
            unless m.targets.empty? || m.audit_all_classes || m.targets.includes?("*") || m.matches_target?("Program", d.name) || File.expand_path(file) == entry_file
              next
            end
          end
          extract_def("Program", d, idx, is_class_method: false)
        end
      end
    end

    private def collect_main_function(root : Crystal::ASTNode) : Nil
      entry_dir = File.dirname(File.expand_path(@analysis.entrypoint))
      main_nodes = [] of Crystal::ASTNode
      collect_main_nodes(root, entry_dir, in_user_file: false, collected: main_nodes)
      return if main_nodes.empty?

      effects = Set(CIR::Effect).new
      calls = Set(String).new
      guarded_locks = Set(String).new
      type_env = {} of String => String
      body_stmts = [] of CIR::Stmt
      main_nodes.each do |n|
        body_stmts.concat(lower_node_to_stmts(n, effects, calls, guarded_locks, type_env, "<main>"))
      end
      return if body_stmts.empty?

      effect_list = effects.empty? ? [CIR::Effect::Pure] : CIR::EffectSet.new(effects.to_a).effects
      span = span_from_node(main_nodes.first)
      fn_hash = Digest::SHA256.hexdigest("<main>|Nil||#{main_nodes.size}|#{body_stmts.map(&.span.line).join(",")}")

      @functions["<main>"] = CIR::Function.new(
        id: "<main>",
        owner: "<main>",
        name: "<main>",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: effect_list,
        guarded_locks: guarded_locks.to_a.sort,
        calls: calls.to_a.sort,
        body: body_stmts,
        span: span,
        drift_hash: fn_hash,
        is_main: true,
      )
    end

    private def collect_main_nodes(
      node : Crystal::ASTNode,
      entry_dir : String,
      in_user_file : Bool,
      collected : Array(Crystal::ASTNode),
    ) : Nil
      case node
      when Crystal::FileNode
        if user_file?(node.filename, entry_dir)
          collect_main_nodes(node.node, entry_dir, in_user_file: true, collected: collected)
        end
      when Crystal::Expressions
        node.expressions.each do |sub|
          collect_main_nodes(sub, entry_dir, in_user_file: in_user_file, collected: collected)
        end
      when Crystal::Nop,
           Crystal::ClassDef,
           Crystal::ModuleDef,
           Crystal::Def,
           Crystal::Macro,
           Crystal::AnnotationDef,
           Crystal::Require,
           Crystal::LibDef,
           Crystal::EnumDef,
           Crystal::Alias,
           Crystal::Include,
           Crystal::Extend,
           Crystal::CStructOrUnionDef,
           Crystal::FunDef
        return
      when Crystal::VisibilityModifier
        collect_main_nodes(node.exp, entry_dir, in_user_file: in_user_file, collected: collected)
      when Crystal::Call
        file = node.location.try { |l| l.filename.as?(String) }
        is_user = file ? user_file?(file, entry_dir) : in_user_file
        return unless is_user
        if (expanded = node.expanded) && !expanded.same?(node) && node.name != "spawn" && node.name != "synchronize"
          collect_main_nodes(expanded, entry_dir, in_user_file: is_user, collected: collected)
        else
          collected << node
        end
      else
        file = node.location.try { |l| l.filename.as?(String) }
        is_user = file ? user_file?(file, entry_dir) : in_user_file
        collected << node if is_user
      end
    end

    private def user_file?(file : String, entry_dir : String) : Bool
      return false if file.empty?
      return false if file.starts_with?("/usr/share/crystal/")
      return false if file.includes?("/lib/")
      expanded = File.expand_path(file)
      expanded == entry_dir || expanded.starts_with?(entry_dir.rstrip('/') + "/")
    rescue
      false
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
      class_fields = extract_class_fields(type)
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
      ancestors = collect_ancestors(type)
      @types[full_name] = CIR::TypeDef.new(
        name: full_name,
        kind: kind,
        span: span,
        is_flags: is_flags,
        immutable: immutable,
        includes_comparable: includes_comparable,
        variants: variants,
        fields: fields,
        class_fields: class_fields.empty? ? nil : class_fields,
        parents: ancestors.empty? ? nil : ancestors,
        invariants: invariants,
        annotations: ann_names,
      )

      if defs = type.defs
        defs.keys.sort.each do |def_name|
          defs[def_name].each_with_index do |dwm, idx|
            d = resolve_typed_def(dwm.def)
            next unless selected_def?(full_name, d)
            extract_def(full_name, d, idx, type_obj: type)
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
              extract_def(full_name, d, idx, is_class_method: true, type_obj: type)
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
        ivar_type_obj = ivar.type?
        ivar_type = ivar_type_obj.try(&.to_s) || "Unknown"
        byte_size = ivar_type_obj.try { |t| (t.reference_like? && !t.nil_type?) ? 8 : nil }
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
          byte_size: byte_size,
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

    private def extract_class_fields(type : Crystal::Type) : Array(CIR::Field)
      fields = [] of CIR::Field
      return fields unless type.is_a?(Crystal::ClassVarContainer)
      cvars = type.class_vars?
      return fields unless cvars
      cvars.keys.sort.each do |cvar_name|
        cvar = cvars[cvar_name]
        cvar_type_obj = cvar.type?
        byte_size = cvar_type_obj.try { |t| (t.reference_like? && !t.nil_type?) ? 8 : nil }
        guarded_by = @manifest.try(&.guarded_by["#{type}::#{cvar_name}"]?)
        span = cvar.location.try { |l| span_from_loc(l) }
        fields << CIR::Field.new(
          name: cvar_name,
          type_name: cvar_type_obj.try(&.to_s) || "Unknown",
          byte_size: byte_size,
          guarded_by: guarded_by,
          immutable: false,
          span: span,
        )
      end
      fields
    rescue
      fields || [] of CIR::Field
    end

    private def build_type_env(type_obj : Crystal::Type?, d : Crystal::Def, is_class_method : Bool) : Hash(String, String)
      env = {} of String => String
      if t = type_obj
        if !is_class_method && t.responds_to?(:instance_vars)
          begin
            t.instance_vars.each do |iname, ivar|
              if it = ivar.type?.try(&.to_s)
                env[iname] = it unless it.empty? || it == "Unknown"
              end
            end
          rescue
          end
        end
        if t.is_a?(Crystal::ClassVarContainer)
          if cvars = t.class_vars?
            cvars.each do |cname, cvar|
              if ct = cvar.type?.try(&.to_s)
                env[cname] = ct unless ct.empty? || ct == "Unknown"
              end
            end
          end
        end
      end
      d.args.each do |arg|
        tname = arg.type?.try(&.to_s) || arg.restriction.try(&.to_s) || ""
        env[arg.name] = tname unless tname.empty? || tname == "Unknown"
      end
      env
    end

    private def extract_def(
      owner : String,
      d : Crystal::Def,
      overload_idx : Int32,
      is_class_method : Bool = false,
      type_obj : Crystal::Type? = nil,
    ) : Nil
      base_id = if owner.empty?
                  d.name
                else
                  sep = is_class_method ? "." : "#"
                  "#{owner}#{sep}#{d.name}"
                end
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
      type_env = build_type_env(type_obj, d, is_class_method)

      body_stmts = lower_node_to_stmts(d.body, effects, calls, guarded_locks, type_env, owner)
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
      if (ret_type.empty? || ret_type == "Unknown") && body_stmts.size == 1
        only_stmt = body_stmts.first
        if only_stmt.kind.in?("expr", "return") && (oe = only_stmt.expr) && !oe.type_name.empty? && oe.type_name != "Unknown"
          ret_type = oe.type_name
        end
      end
      span = span_from_node(d)
      fn_hash = Digest::SHA256.hexdigest("#{id}|#{ret_type}|#{params.map(&.type_name).join(",")}|#{d.body}")
      vis = case d.visibility
            when Crystal::Visibility::Private   then "private"
            when Crystal::Visibility::Protected then "protected"
            else                                     nil
            end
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
        visibility: vis,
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

    private IGNORED_ANCESTORS = Set{"Object", "Reference", "Value", "Struct", "Class"}

    private def collect_ancestors(type : Crystal::Type) : Array(String)
      return [] of String unless type.is_a?(Crystal::ModuleType)
      visited = Set(String).new
      ancestors = Set(String).new
      queue = [] of Crystal::Type
      type.parents.try &.each { |p| queue << p }
      while cur = queue.pop?
        name = cur.to_s
        next if visited.includes?(name)
        visited << name
        ancestors << name unless IGNORED_ANCESTORS.includes?(name)
        if cur.is_a?(Crystal::ModuleType)
          cur.parents.try &.each do |p|
            queue << p unless visited.includes?(p.to_s)
          end
        end
      end
      ancestors.to_a.sort
    end

    private def lower_node_to_stmts(
      node : Crystal::ASTNode,
      effects : Set(CIR::Effect),
      calls : Set(String),
      guarded_locks : Set(String),
      type_env : Hash(String, String) = {} of String => String,
      owner : String = "",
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
            stmts.concat(lower_node_to_stmts(sub, effects, calls, guarded_locks, type_env, owner))
          end
        when Crystal::TypeDeclaration
          var_name = node.var.to_s
          decl_type = node.declared_type.to_s
          if !decl_type.empty? && decl_type != "Unknown"
            type_env[var_name] = decl_type
          end
          if val = node.value
            rhs = lower_expr(val, effects, calls, guarded_locks, type_env, owner)
            record_var_assign_type(type_env, var_name, rhs.type_name)
            add_assign_effect(node.var, effects)
            record_if_reentrant_lock(owner, var_name, val)
            stmts << CIR::Stmt.new(
              kind: node.var.is_a?(Crystal::InstanceVar) ? "ivar_assign" : "assign",
              target: var_name,
              expr: rhs,
              span: span_from_node(node),
            )
          end
        when Crystal::Assign
          rhs = lower_expr(node.value, effects, calls, guarded_locks, type_env, owner)
          target_str = node.target.to_s
          record_var_assign_type(type_env, target_str, rhs.type_name)
          add_assign_effect(node.target, effects)
          record_if_reentrant_lock(owner, target_str, node.value)
          stmts << CIR::Stmt.new(
            kind: node.target.is_a?(Crystal::InstanceVar) ? "ivar_assign" : "assign",
            target: target_str,
            expr: rhs,
            span: span_from_node(node),
          )
        when Crystal::OpAssign
          rhs = lower_expr(node.value, effects, calls, guarded_locks, type_env, owner)
          target_str = node.target.to_s
          record_var_assign_type(type_env, target_str, rhs.type_name, is_or_assign: node.op == "||")
          add_assign_effect(node.target, effects)
          stmts << CIR::Stmt.new(
            kind: node.target.is_a?(Crystal::InstanceVar) ? "ivar_assign" : "assign",
            target: target_str,
            expr: rhs,
            span: span_from_node(node),
          )
        when Crystal::If
          cond = lower_expr(node.cond, effects, calls, guarded_locks, type_env, owner)
          if node.type?.try(&.to_s) == "Bool"
            then_e = lower_expr(node.then, effects, calls, guarded_locks, type_env, owner)
            else_e = lower_expr(node.else, effects, calls, guarded_locks, type_env, owner)
            if recovered = recover_bool_op(cond, then_e, else_e, span_from_node(node))
              stmts << CIR::Stmt.new(kind: "expr", expr: recovered, span: span_from_node(node))
              return stmts
            end
          end
          then_body = lower_node_to_stmts(node.then, effects, calls, guarded_locks, type_env, owner)
          else_body = lower_node_to_stmts(node.else, effects, calls, guarded_locks, type_env, owner)
          stmts << CIR::Stmt.new(
            kind: "if",
            cond: cond,
            body: then_body,
            else_body: else_body,
            span: span_from_node(node),
          )
        when Crystal::Unless
          cond = lower_expr(node.cond, effects, calls, guarded_locks, type_env, owner)
          then_body = lower_node_to_stmts(node.then, effects, calls, guarded_locks, type_env, owner)
          else_body = lower_node_to_stmts(node.else, effects, calls, guarded_locks, type_env, owner)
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
          case_cond = node.cond.try { |c| lower_expr(c, effects, calls, guarded_locks, type_env, owner) }
          branches = node.whens.map do |wh|
            cond_exprs = wh.conds.map do |wc|
              wc_expr = lower_expr(wc, effects, calls, guarded_locks, type_env, owner)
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
            when_body = lower_node_to_stmts(wh.body, effects, calls, guarded_locks, type_env, owner)
            {when_cond, when_body, span_from_node(wh)}
          end
          acc = node.else.try { |e| lower_node_to_stmts(e, effects, calls, guarded_locks, type_env, owner) } || [] of CIR::Stmt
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
          values = node.values.map { |v| lower_expr(v, effects, calls, guarded_locks, type_env, owner) }
          node.targets.each_with_index do |target, idx|
            is_ivar = target.is_a?(Crystal::InstanceVar)
            add_assign_effect(target, effects)
            if v = values[idx]?
              record_var_assign_type(type_env, target.to_s, v.type_name)
            end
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
          cond = lower_expr(node.cond, effects, calls, guarded_locks, type_env, owner)
          body = lower_node_to_stmts(node.body, effects, calls, guarded_locks, type_env, owner)
          stmts << CIR::Stmt.new(
            kind: "while",
            cond: cond,
            body: body,
            span: span_from_node(node),
          )
        when Crystal::Until
          cond = lower_expr(node.cond, effects, calls, guarded_locks, type_env, owner)
          body = lower_node_to_stmts(node.body, effects, calls, guarded_locks, type_env, owner)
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
          val = node.exp.try { |e| lower_expr(e, effects, calls, guarded_locks, type_env, owner) }
          stmts << CIR::Stmt.new(
            kind: "return",
            expr: val,
            span: span_from_node(node),
          )
        when Crystal::Break
          val = node.exp.try { |e| lower_expr(e, effects, calls, guarded_locks, type_env, owner) }
          stmts << CIR::Stmt.new(kind: "break", expr: val, span: span_from_node(node))
        when Crystal::Next
          val = node.exp.try { |e| lower_expr(e, effects, calls, guarded_locks, type_env, owner) }
          stmts << CIR::Stmt.new(kind: "next", expr: val, span: span_from_node(node))
        when Crystal::Yield
          effects << CIR::Effect::CanYield
          lowered_exps = node.exps.map { |e| lower_expr(e, effects, calls, guarded_locks, type_env, owner) }
          scope_expr = node.scope.try { |s| lower_expr(s, effects, calls, guarded_locks, type_env, owner) }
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
          body = lower_node_to_stmts(node.body, effects, calls, guarded_locks, type_env, owner)
          else_body = [] of CIR::Stmt
          if rescues = node.rescues
            rescues.each do |res|
              if res.body.is_a?(Crystal::Nop)
                rescued_types = res.types.try(&.map(&.to_s).join(",")) || ""
                else_body << CIR::Stmt.new(
                  kind: "empty_rescue",
                  target: rescued_types,
                  span: span_from_node(res),
                )
              else
                else_body.concat(lower_node_to_stmts(res.body, effects, calls, guarded_locks, type_env, owner))
              end
            end
          end
          if node_else = node.else
            else_body.concat(lower_node_to_stmts(node_else, effects, calls, guarded_locks, type_env, owner))
          end
          ensure_body = node.ensure.try { |e| lower_node_to_stmts(e, effects, calls, guarded_locks, type_env, owner) } || [] of CIR::Stmt
          stmts << CIR::Stmt.new(
            kind: "try_ensure",
            body: body,
            else_body: else_body,
            ensure_body: ensure_body,
            span: span_from_node(node),
          )
        when Crystal::Call
          if (blk = node.block) && (lock_mode = sync_lock_mode(node, type_env))
            lock_name = node.obj.try(&.to_s) || "@lock"
            guarded_locks << lock_name
            effects << (lock_mode == "read" ? CIR::Effect::SharedRead : CIR::Effect::SharedMut)
            calls << call_edge_name(node, type_env)
            block_env = type_env.dup
            bind_block_arg_types(blk, node, type_env, block_env)
            block_body = lower_node_to_stmts(blk.body, effects, calls, guarded_locks, block_env, owner)
            stmts << CIR::Stmt.new(
              kind: "sync",
              lock_name: lock_name,
              lock_is_reentrant: reentrant_lock?(owner, lock_name),
              lock_mode: lock_mode,
              body: block_body,
              span: span_from_node(node),
            )
          elsif (blk = node.block) && isolated_new_call?(node, type_env)
            effects << CIR::Effect::CanYield
            calls << "Fiber::ExecutionContext::Isolated.new"
            ctx_id = node.args.first?.try(&.to_s) || "iso@#{span_from_node(node)}"
            block_body = lower_node_to_stmts(blk.body, effects, calls, guarded_locks, type_env.dup, owner)
            stmts << CIR::Stmt.new(
              kind: "spawn",
              execution_context: "Isolated",
              context_id: ctx_id,
              body: block_body,
              span: span_from_node(node),
            )
          elsif node.name == "spawn" && (blk = node.block)
            effects << CIR::Effect::CanYield
            calls << "spawn"
            exec_ctx, ctx_id = classify_spawn_context(node, type_env)
            block_body = lower_node_to_stmts(blk.body, effects, calls, guarded_locks, type_env.dup, owner)
            stmts << CIR::Stmt.new(
              kind: "spawn",
              execution_context: exec_ctx,
              context_id: ctx_id,
              body: block_body,
              span: span_from_node(node),
            )
          elsif node.name == "loop" && (blk = node.block)
            block_body = lower_node_to_stmts(blk.body, effects, calls, guarded_locks, type_env, owner)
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
            return lower_node_to_stmts(expanded, effects, calls, guarded_locks, type_env, owner)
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
            expr = lower_expr(node, effects, calls, guarded_locks, type_env, owner)
            stmts << CIR::Stmt.new(kind: "expr", expr: expr, span: span_from_node(node))
          end
        else
          expr = lower_expr(node, effects, calls, guarded_locks, type_env, owner)
          stmts << CIR::Stmt.new(kind: "expr", expr: expr, span: span_from_node(node))
        end
        stmts
      ensure
        @ast_depth -= 1
      end
    end

    private def lower_expr(
      node : Crystal::ASTNode,
      effects : Set(CIR::Effect),
      calls : Set(String),
      guarded_locks : Set(String),
      type_env : Hash(String, String) = {} of String => String,
      owner : String = "",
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
          lit_t = resolve_type_fallback(tname, number_literal_type(node))
          CIR::Expr.new(kind: node.kind.to_s.starts_with?('f') ? "lit_float" : "lit_int", type_name: lit_t, value: JSON::Any.new(node.value), span: span)
        when Crystal::CharLiteral
          CIR::Expr.new(kind: "lit_char", type_name: "Char", value: JSON::Any.new(node.value.to_s), span: span)
        when Crystal::BoolLiteral
          CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(node.value), span: span)
        when Crystal::StringLiteral
          CIR::Expr.new(kind: "lit_string", type_name: "String", value: JSON::Any.new(node.value), span: span)
        when Crystal::RegexLiteral
          if val = node.value.as?(Crystal::StringLiteral)
            opts = String.build do |io|
              io << 'i' if node.options.includes?(Regex::CompileOptions::IGNORE_CASE)
              io << 'm' if node.options.includes?(Regex::CompileOptions::MULTILINE_ONLY)
              io << 'x' if node.options.includes?(Regex::CompileOptions::EXTENDED)
            end
            CIR::Expr.new(
              kind: "lit_regex",
              type_name: resolve_type_fallback(tname, "Regex"),
              value: JSON::Any.new(val.value),
              name: opts.empty? ? nil : opts,
              span: span,
            )
          else
            CIR::Expr.new(kind: "unsupported", type_name: resolve_type_fallback(tname, "Regex"), name: "Crystal::RegexLiteral", span: span)
          end
        when Crystal::StringInterpolation
          parts = node.expressions.map { |e| lower_expr(e, effects, calls, guarded_locks, type_env, owner) }
          CIR::Expr.new(kind: "string_interp", type_name: "String", args: parts, span: span)
        when Crystal::NilLiteral
          CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: span)
        when Crystal::SymbolLiteral
          CIR::Expr.new(kind: "lit_symbol", type_name: "Symbol", value: JSON::Any.new(node.value), span: span)
        when Crystal::Var
          resolved = resolve_type_fallback(tname, type_env[node.name]?)
          CIR::Expr.new(kind: "var", type_name: resolved, name: node.name, span: span)
        when Crystal::InstanceVar
          resolved = resolve_type_fallback(tname, type_env[node.name]?)
          CIR::Expr.new(kind: "ivar", type_name: resolved, name: node.name, span: span)
        when Crystal::ClassVar
          resolved = resolve_type_fallback(tname, type_env[node.name]?)
          CIR::Expr.new(kind: "cvar", type_name: resolved, name: node.name, span: span)
        when Crystal::Global
          resolved = resolve_type_fallback(tname, type_env[node.name]?)
          CIR::Expr.new(kind: "global", type_name: resolved, name: node.name, span: span)
        when Crystal::Self
          resolved = resolve_type_fallback(tname, owner.empty? ? nil : owner)
          CIR::Expr.new(kind: "var", type_name: resolved, name: "self", span: span)
        when Crystal::Path, Crystal::Generic
          raw = node.to_s
          if node.is_a?(Crystal::Path) && (resolved_int = resolve_int_constant(node, tname))
            CIR::Expr.new(kind: "lit_int", type_name: resolved_int[0], value: JSON::Any.new(resolved_int[1]), span: span)
          elsif node.is_a?(Crystal::Path) && (resolved_re = resolve_regex_constant(node))
            CIR::Expr.new(
              kind: "lit_regex",
              type_name: resolve_type_fallback(tname, "Regex"),
              value: JSON::Any.new(resolved_re[0]),
              name: resolved_re[1],
              span: span,
            )
          else
            qual_name = node.is_a?(Crystal::Path) ? qualify_path_name(node, owner) : raw
            path_fallback = node.is_a?(Crystal::Path) ? resolve_path_const_type(node, owner, qual_name) : nil
            resolved = resolve_type_fallback(tname, path_fallback || qual_name)
            CIR::Expr.new(kind: "const", type_name: resolved, name: qual_name, span: span)
          end
        when Crystal::ArrayLiteral
          arr_type = tname
          if (arr_type.empty? || arr_type == "Unknown") && (of_node = node.of)
            arr_type = "Array(#{of_node})"
          end
          arr_type = "Array(Unknown)" if arr_type.empty? || arr_type == "Unknown"
          elems = node.elements.map { |e| lower_expr(e, effects, calls, guarded_locks, type_env, owner) }
          CIR::Expr.new(
            kind: "call",
            type_name: arr_type,
            name: "new",
            target: CIR::Expr.new(kind: "const", type_name: "#{arr_type}.class", name: arr_type, span: span),
            args: elems,
            span: span,
          )
        when Crystal::HashLiteral
          hash_type = tname
          if (hash_type.empty? || hash_type == "Unknown") && (of_entry = node.of)
            hash_type = "Hash(#{of_entry.key}, #{of_entry.value})"
          end
          hash_type = "Hash(Unknown, Unknown)" if hash_type.empty? || hash_type == "Unknown"
          kv_args = [] of CIR::Expr
          node.entries.each do |entry|
            kv_args << lower_expr(entry.key, effects, calls, guarded_locks, type_env, owner)
            kv_args << lower_expr(entry.value, effects, calls, guarded_locks, type_env, owner)
          end
          CIR::Expr.new(
            kind: "call",
            type_name: hash_type,
            name: "new",
            target: CIR::Expr.new(kind: "const", type_name: "#{hash_type}.class", name: hash_type, span: span),
            args: kv_args,
            span: span,
          )
        when Crystal::TupleLiteral
          elems = node.elements.map { |e| lower_expr(e, effects, calls, guarded_locks, type_env, owner) }
          CIR::Expr.new(kind: "construct", type_name: tname, name: "Tuple", args: elems, span: span)
        when Crystal::NamedTupleLiteral
          vals = node.entries.map { |e| lower_expr(e.value, effects, calls, guarded_locks, type_env, owner) }
          CIR::Expr.new(kind: "construct", type_name: tname, name: "NamedTuple", args: vals, span: span)
        when Crystal::Assign
          rhs = lower_expr(node.value, effects, calls, guarded_locks, type_env, owner)
          target_str = node.target.to_s
          record_var_assign_type(type_env, target_str, rhs.type_name)
          add_assign_effect(node.target, effects)
          record_if_reentrant_lock(owner, target_str, node.value)
          assign_kind = node.target.is_a?(Crystal::InstanceVar) ? "ivar_assign" : "assign"
          assign_stmt = CIR::Stmt.new(kind: assign_kind, target: target_str, expr: rhs, span: span)
          read_expr = lower_target_read_expr(node.target, rhs.type_name, type_env, owner, span)
          read_stmt = CIR::Stmt.new(kind: "expr", expr: read_expr, span: span)
          CIR::Expr.new(
            kind: "block",
            type_name: resolve_type_fallback(tname, rhs.type_name),
            inlined_block: [assign_stmt, read_stmt],
            span: span,
          )
        when Crystal::OpAssign
          rhs = lower_expr(node.value, effects, calls, guarded_locks, type_env, owner)
          target_str = node.target.to_s
          record_var_assign_type(type_env, target_str, rhs.type_name, is_or_assign: node.op == "||")
          add_assign_effect(node.target, effects)
          assign_kind = node.target.is_a?(Crystal::InstanceVar) ? "ivar_assign" : "assign"
          assign_stmt = CIR::Stmt.new(kind: assign_kind, target: target_str, expr: rhs, span: span)
          read_expr = lower_target_read_expr(node.target, tname, type_env, owner, span)
          read_stmt = CIR::Stmt.new(kind: "expr", expr: read_expr, span: span)
          CIR::Expr.new(
            kind: "block",
            type_name: resolve_type_fallback(tname, rhs.type_name),
            inlined_block: [assign_stmt, read_stmt],
            span: span,
          )
        when Crystal::TypeDeclaration
          var_name = node.var.to_s
          decl_type = node.declared_type.to_s
          if !decl_type.empty? && decl_type != "Unknown"
            type_env[var_name] = decl_type
          end
          if val = node.value
            rhs = lower_expr(val, effects, calls, guarded_locks, type_env, owner)
            add_assign_effect(node.var, effects)
            assign_kind = node.var.is_a?(Crystal::InstanceVar) ? "ivar_assign" : "assign"
            assign_stmt = CIR::Stmt.new(kind: assign_kind, target: var_name, expr: rhs, span: span)
            read_expr = lower_target_read_expr(node.var, rhs.type_name, type_env, owner, span)
            CIR::Expr.new(
              kind: "block",
              type_name: resolve_type_fallback(tname, rhs.type_name),
              inlined_block: [assign_stmt, CIR::Stmt.new(kind: "expr", expr: read_expr, span: span)],
              span: span,
            )
          else
            CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: span)
          end
        when Crystal::IsA
          CIR::Expr.new(
            kind: "prim",
            type_name: "Bool",
            op: CIR::PrimOp::UnionTagCheck,
            name: "is_a?",
            target: lower_expr(node.obj, effects, calls, guarded_locks, type_env, owner),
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
            target: lower_expr(node.obj, effects, calls, guarded_locks, type_env, owner),
            span: span,
          )
        when Crystal::NilableCast
          CIR::Expr.new(
            kind: "prim",
            type_name: tname,
            op: CIR::PrimOp::UnionDowncastNilable,
            name: "as?",
            target: lower_expr(node.obj, effects, calls, guarded_locks, type_env, owner),
            span: span,
          )
        when Crystal::Nop
          CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: span)
        when Crystal::And
          left = lower_expr(node.left, effects, calls, guarded_locks, type_env, owner)
          right = lower_expr(node.right, effects, calls, guarded_locks, type_env, owner)
          CIR::Expr.new(
            kind: "prim",
            type_name: "Bool",
            op: CIR::PrimOp::BoolAnd,
            name: "&&",
            args: [left, right],
            span: span,
          )
        when Crystal::Or
          left = lower_expr(node.left, effects, calls, guarded_locks, type_env, owner)
          if (ra = node.right).is_a?(Crystal::Assign) && ra.target.to_s == node.left.to_s
            rtarget = ra.target.to_s
            prev_t = type_env[rtarget]?
            right = lower_expr(node.right, effects, calls, guarded_locks, type_env, owner)
            if prev_t
              type_env[rtarget] = prev_t
              record_var_assign_type(type_env, rtarget, right.type_name, is_or_assign: true)
            end
          else
            right = lower_expr(node.right, effects, calls, guarded_locks, type_env, owner)
          end
          CIR::Expr.new(
            kind: "prim",
            type_name: "Bool",
            op: CIR::PrimOp::BoolOr,
            name: "||",
            args: [left, right],
            span: span,
          )
        when Crystal::Not
          exp = lower_expr(node.exp, effects, calls, guarded_locks, type_env, owner)
          CIR::Expr.new(
            kind: "prim",
            type_name: "Bool",
            op: CIR::PrimOp::BoolNot,
            name: "!",
            args: [exp],
            span: span,
          )
        when Crystal::If
          cond_expr = lower_expr(node.cond, effects, calls, guarded_locks, type_env, owner)
          then_expr = lower_expr(node.then, effects, calls, guarded_locks, type_env, owner)
          else_expr = lower_expr(node.else, effects, calls, guarded_locks, type_env, owner)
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
          cond_expr = lower_expr(node.cond, effects, calls, guarded_locks, type_env, owner)
          not_cond = CIR::Expr.new(
            kind: "prim",
            type_name: "Bool",
            op: CIR::PrimOp::BoolNot,
            name: "!",
            args: [cond_expr],
            span: span_from_node(node.cond),
          )
          then_expr = lower_expr(node.then, effects, calls, guarded_locks, type_env, owner)
          else_expr = lower_expr(node.else, effects, calls, guarded_locks, type_env, owner)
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
            lower_expr(node.expressions.first, effects, calls, guarded_locks, type_env, owner)
          else
            block_stmts = [] of CIR::Stmt
            node.expressions.each do |sub|
              block_stmts.concat(lower_node_to_stmts(sub, effects, calls, guarded_locks, type_env, owner))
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
          lowered_exps = node.exps.map { |e| lower_expr(e, effects, calls, guarded_locks, type_env, owner) }
          scope_expr = node.scope.try { |s| lower_expr(s, effects, calls, guarded_locks, type_env, owner) }
          CIR::Expr.new(
            kind: "yield",
            type_name: tname,
            name: "yield",
            target: scope_expr,
            args: lowered_exps,
            span: span,
          )
        when Crystal::Call
          if (blk = node.block) && (lock_mode = sync_lock_mode(node, type_env))
            lock_name = node.obj.try(&.to_s) || "@lock"
            guarded_locks << lock_name
            effects << (lock_mode == "read" ? CIR::Effect::SharedRead : CIR::Effect::SharedMut)
            calls << call_edge_name(node, type_env)
            target_expr = node.obj.try { |o| lower_expr(o, effects, calls, guarded_locks, type_env, owner) }
            arg_exprs = node.args.map { |a| lower_expr(a, effects, calls, guarded_locks, type_env, owner) }
            block_env = type_env.dup
            bind_block_arg_types(blk, node, type_env, block_env)
            block_stmts = lower_node_to_stmts(blk.body, effects, calls, guarded_locks, block_env, owner)
            sync_stmt = CIR::Stmt.new(
              kind: "sync",
              lock_name: lock_name,
              lock_is_reentrant: reentrant_lock?(owner, lock_name),
              lock_mode: lock_mode,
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
          elsif (blk = node.block) && isolated_new_call?(node, type_env)
            effects << CIR::Effect::CanYield
            calls << "Fiber::ExecutionContext::Isolated.new"
            target_expr = node.obj.try { |o| lower_expr(o, effects, calls, guarded_locks, type_env, owner) }
            arg_exprs = node.args.map { |a| lower_expr(a, effects, calls, guarded_locks, type_env, owner) }
            ctx_id = node.args.first?.try(&.to_s) || "iso@#{span}"
            block_stmts = lower_node_to_stmts(blk.body, effects, calls, guarded_locks, type_env.dup, owner)
            spawn_stmt = CIR::Stmt.new(
              kind: "spawn",
              execution_context: "Isolated",
              context_id: ctx_id,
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
          elsif node.name == "spawn" && (blk = node.block)
            effects << CIR::Effect::CanYield
            calls << "spawn"
            exec_ctx, ctx_id = classify_spawn_context(node, type_env)
            target_expr = node.obj.try { |o| lower_expr(o, effects, calls, guarded_locks, type_env, owner) }
            arg_exprs = node.args.map { |a| lower_expr(a, effects, calls, guarded_locks, type_env, owner) }
            block_stmts = lower_node_to_stmts(blk.body, effects, calls, guarded_locks, type_env.dup, owner)
            spawn_stmt = CIR::Stmt.new(
              kind: "spawn",
              execution_context: exec_ctx,
              context_id: ctx_id,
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
            calls << call_edge_name(node, type_env)
            target_expr = node.obj.try { |o| lower_expr(o, effects, calls, guarded_locks, type_env, owner) }
            arg_exprs = node.args.map { |a| lower_expr(a, effects, calls, guarded_locks, type_env, owner) }
            block_stmts = lower_node_to_stmts(blk.body, effects, calls, guarded_locks, type_env, owner)
            while_stmt = CIR::Stmt.new(
              kind: "while",
              cond: CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(true), span: span),
              body: block_body_or_empty(block_stmts),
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
            return lower_expr(expanded, effects, calls, guarded_locks, type_env, owner)
          end

          calls << call_edge_name(node, type_env)
          prim_op = classify_prim_op(node, type_env)
          target_expr = node.obj.try { |o| lower_expr(o, effects, calls, guarded_locks, type_env, owner) }
          arg_exprs = node.args.map { |a| lower_expr(a, effects, calls, guarded_locks, type_env, owner) }
          inlined_block = if blk = node.block
                            block_env = blk.args.empty? ? type_env : type_env.dup
                            bind_block_arg_types(blk, node, type_env, block_env, target_expr.try(&.type_name))
                            stmts_in_blk = lower_node_to_stmts(blk.body, effects, calls, guarded_locks, block_env, owner)
                            stmts_in_blk.empty? ? nil : stmts_in_blk
                          else
                            nil
                          end
          block_params = if (blk = node.block) && !blk.args.empty?
                           blk.args.map(&.name)
                         else
                           nil
                         end

          if call_can_yield?(node, type_env)
            effects << CIR::Effect::CanYield
          end
          if node.name.includes?("unsafe") || node.name == "mmap" || node.name == "munmap"
            effects << CIR::Effect::UnsafePtr
          end

          resolved_tname = tname
          if resolved_tname.empty? || resolved_tname == "Unknown"
            if inferred = infer_call_return_type(node, target_expr, arg_exprs, prim_op, type_env)
              resolved_tname = inferred
            elsif node.name == "try" && (blk_stmts = inlined_block) && !blk_stmts.empty?
              if bt = blk_stmts.last.expr.try(&.type_name)
                if !bt.empty? && bt != "Unknown"
                  resolved_tname = bt.ends_with?('?') ? bt : "#{bt}?"
                end
              end
            end
          end

          if prim_op
            if may_raise_prim_op?(prim_op)
              effects << CIR::Effect::MayRaise
            end
            all_args = target_expr ? ([target_expr] + arg_exprs) : arg_exprs
            CIR::Expr.new(
              kind: "prim",
              type_name: resolved_tname,
              op: prim_op,
              name: node.name,
              args: all_args,
              inlined_block: inlined_block,
              block_params: block_params,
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
              type_name: resolved_tname,
              name: node.name,
              target: target_expr,
              args: arg_exprs,
              value: split_meta,
              inlined_block: inlined_block,
              block_params: block_params,
              span: span,
            )
          end
        when Crystal::ProcLiteral
          proc_env = type_env.dup
          node.def.args.each do |arg|
            arg_t = arg.type?.try(&.to_s) || arg.restriction.try(&.to_s) || "Unknown"
            proc_env[arg.name] = arg_t unless arg_t.empty? || arg_t == "Unknown"
          end
          proc_stmts = lower_node_to_stmts(node.def.body, effects, calls, guarded_locks, proc_env, owner)
          CIR::Expr.new(
            kind: "proc_literal",
            type_name: tname,
            name: "proc",
            inlined_block: proc_stmts.empty? ? nil : proc_stmts,
            span: span,
          )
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

    private def block_body_or_empty(stmts : Array(CIR::Stmt)) : Array(CIR::Stmt)
      stmts
    end

    private def resolve_type_fallback(primary : String, fallback : String?) : String
      return primary if !primary.empty? && primary != "Unknown"
      return fallback if fallback && !fallback.empty? && fallback != "Unknown"
      primary
    end

    private def number_literal_type(node : Crystal::NumberLiteral) : String
      case node.kind
      when :i8   then "Int8"
      when :i16  then "Int16"
      when :i32  then "Int32"
      when :i64  then "Int64"
      when :i128 then "Int128"
      when :u8   then "UInt8"
      when :u16  then "UInt16"
      when :u32  then "UInt32"
      when :u64  then "UInt64"
      when :u128 then "UInt128"
      when :f32  then "Float32"
      when :f64  then "Float64"
      else            "Int32"
      end
    end

    private def qualify_path_name(node : Crystal::Path, owner : String = "") : String
      raw = node.to_s
      return raw if node.global? || owner.empty? || owner == "<main>" || owner == "Program"
      return raw if node.target_const
      if tt = node.target_type
        tt_s = tt.to_s.sub(/\.class\z/, "")
        return tt_s if !tt_s.empty? && tt_s != "Unknown" && tt_s.ends_with?("::#{raw}")
      end
      unless raw.starts_with?("::")
        parts = owner.split("::")
        (parts.size - 1).downto(0) do |i|
          cand = "#{parts[0..i].join("::")}::#{raw}"
          return cand if @known_type_names.includes?(cand)
        end
      end
      raw
    rescue
      node.to_s
    end

    private def resolve_path_const_type(node : Crystal::Path, owner : String = "", qual_name : String = "") : String?
      if tc = node.target_const
        if tc.name == "INSTANCE"
          ns = tc.namespace.to_s
          return ns unless ns.empty? || ns == "main"
        end
        if vt = tc.value.type?.try(&.to_s)
          return vt unless vt.empty? || vt == "Unknown"
        end
        val = tc.value
        if val.is_a?(Crystal::Call) && val.name == "new" && (obj = val.obj)
          ot = obj.to_s
          unless ot.empty? || ot == "Unknown"
            if ot == tc.namespace.name
              return tc.namespace.to_s
            end
            return ot
          end
        end
      end
      if node.names.size >= 2 && node.names.last == "INSTANCE"
        prefix = node.names[0...-1].join("::")
        if !owner.empty? && !@known_type_names.includes?(prefix) && !@types.has_key?(prefix) && !prefix.starts_with?("#{owner}::") && !node.global?
          return "#{owner}::#{prefix}"
        end
        return prefix
      end
      if !qual_name.empty? && @known_type_names.includes?(qual_name)
        return qual_name
      end
      if !node.global? && !owner.empty? && owner != "<main>" && owner != "Program"
        raw = node.to_s
        parts = owner.split("::")
        (parts.size - 1).downto(0) do |i|
          cand = "#{parts[0..i].join("::")}::#{raw}"
          return cand if @known_type_names.includes?(cand)
        end
      end
      nil
    rescue
      nil
    end

    private def strip_nil_from_type(raw : String) : String?
      t = raw.strip
      return nil if t.empty? || t == "Unknown" || t == "Nil"
      return t[0...-1].strip if t.ends_with?('?')
      if t.starts_with?('(') && t.ends_with?(')')
        inner = t[1...-1]
        parts = inner.split('|').map(&.strip).reject { |p| p.empty? || p == "Nil" }
        return parts.first if parts.size == 1
        return parts.join(" | ") unless parts.empty?
      elsif t.includes?(" | ")
        parts = t.split('|').map(&.strip).reject { |p| p.empty? || p == "Nil" }
        return parts.first if parts.size == 1
        return parts.join(" | ") unless parts.empty?
      end
      t
    end

    private CRYSTAL_INT_TYPES = Set{
      "Int8", "Int16", "Int32", "Int64", "Int128",
      "UInt8", "UInt16", "UInt32", "UInt64", "UInt128",
    }

    private def non_int_arith_type?(t : String) : Bool
      return false if t.empty? || t == "Unknown"
      t.split(" | ").any? do |part|
        p = part.strip
        p.in?("String", "Char", "Float32", "Float64", "Time", "Time::Span", "Time::MonthSpan") ||
          p.starts_with?("Array(") ||
          p.starts_with?("Hash(") ||
          p.starts_with?("Set(") ||
          p.starts_with?("Tuple(") ||
          p.starts_with?("Big")
      end
    end

    private def infer_call_return_type(
      node : Crystal::Call,
      target_expr : CIR::Expr?,
      arg_exprs : Array(CIR::Expr),
      prim_op : CIR::PrimOp?,
      type_env : Hash(String, String),
    ) : String?
      mname = node.name
      tgt_t = target_expr.try(&.type_name) || ""
      tgt_name = target_expr.try(&.name) || ""

      if mname == "new" && (obj = node.obj)
        obj_t = obj.to_s
        return obj_t unless obj_t.empty?
      end

      if mname == "not_nil!"
        return strip_nil_from_type(tgt_t)
      end

      if prim_op == CIR::PrimOp::FloatDiv
        return "Float64"
      end

      case mname
      when "to_i8"   then return "Int8"
      when "to_i16"  then return "Int16"
      when "to_i32"  then return "Int32"
      when "to_i64"  then return "Int64"
      when "to_i128" then return "Int128"
      when "to_u8"   then return "UInt8"
      when "to_u16"  then return "UInt16"
      when "to_u32"  then return "UInt32"
      when "to_u64"  then return "UInt64"
      when "to_u128" then return "UInt128"
      when "to_i"    then return "Int32"
      when "to_i?", "to_i32?"
        return "Int32?"
      when "to_i64?"
        return "Int64?"
      when "to_f", "to_f64", "total_seconds", "total_milliseconds", "total_microseconds", "total_nanoseconds", "total_minutes", "total_hours", "total_days", "total_weeks"
        return "Float64"
      when "to_f?", "to_f64?"
        return "Float64?"
      when "to_f32" then return "Float32"
      when "to_f32?"
        return "Float32?"
      when "to_s", "downcase", "upcase", "strip", "lstrip", "rstrip", "chomp", "gsub", "sub", "join", "inspect", "to_json", "to_yaml"
        return "String"
      when "split"
        return "Array(String)" if tgt_t.includes?("String") || tgt_name == "address" || tgt_name == "str" || tgt_name == "string"
      when "build"
        return "String" if tgt_name == "String" || tgt_t == "String.class"
      when "size", "bytesize", "length", "count", "index!", "rindex!"
        if mname == "size" && (tgt_name == "File" || tgt_t.includes?("File::Info"))
          return "Int64"
        end
        return "Int32"
      when "index", "rindex"
        return "Int32?"
      when "seconds", "milliseconds", "microseconds", "nanoseconds", "minutes", "hours", "days", "weeks"
        return "Time::Span"
      when "months", "years"
        return "Time::MonthSpan"
      when "utc", "local", "unix", "unix_ms"
        return "Time" if tgt_name == "Time" || tgt_t == "Time.class"
      when "monotonic"
        return "Time::Span" if tgt_name == "Time" || tgt_t == "Time.class"
      when "rand"
        return arg_exprs.empty? ? "Float64" : "Int32"
      when "copy"
        return "Int64" if tgt_name == "IO" || tgt_t == "IO.class"
      end

      if prim_op && prim_op.in?(
           CIR::PrimOp::AddChecked,
           CIR::PrimOp::SubChecked,
           CIR::PrimOp::MulChecked,
           CIR::PrimOp::FloorDiv,
           CIR::PrimOp::FloorMod,
           CIR::PrimOp::TruncDiv,
           CIR::PrimOp::TruncMod,
         )
        rhs_t = arg_exprs.first?.try(&.type_name) || ""
        if non_int_arith_type?(tgt_t) || non_int_arith_type?(rhs_t)
          return "String" if tgt_t.includes?("String") || rhs_t.includes?("String")
          return "Time" if tgt_t.includes?("Time") || rhs_t.includes?("Time")
          return "Float64" if tgt_t.includes?("Float64") || rhs_t.includes?("Float64")
          return "Float32" if tgt_t.includes?("Float32") || rhs_t.includes?("Float32")
          return tgt_t if non_int_arith_type?(tgt_t)
          return rhs_t
        end
        return tgt_t if CRYSTAL_INT_TYPES.includes?(tgt_t)
      end

      if prim_op && prim_op.in?(
           CIR::PrimOp::BitAnd,
           CIR::PrimOp::BitOr,
           CIR::PrimOp::BitXor,
           CIR::PrimOp::CrystalShl,
           CIR::PrimOp::CrystalShr,
         )
        return tgt_t if CRYSTAL_INT_TYPES.includes?(tgt_t)
      end

      nil
    end

    private def resolve_node_type(node : Crystal::ASTNode?, type_env : Hash(String, String)) : String
      return "" unless node
      if t = node.type?.try(&.to_s)
        return t if !t.empty? && t != "Unknown"
      end
      case node
      when Crystal::Var
        return type_env[node.name]? || ""
      when Crystal::InstanceVar
        return type_env[node.name]? || ""
      when Crystal::ClassVar
        return type_env[node.name]? || ""
      when Crystal::Path, Crystal::Generic
        return node.to_s
      end
      type_env[node.to_s]? || ""
    end

    private def record_var_assign_type(type_env : Hash(String, String), target : String, rhs_type : String, is_or_assign : Bool = false) : Nil
      return if rhs_type.empty? || rhs_type == "Unknown"
      return if target.includes?('[')
      if is_or_assign && (existing = type_env[target]?) &&
         (existing.includes?("Float64") || existing.includes?("Float32")) &&
         CRYSTAL_INT_TYPES.includes?(rhs_type)
        base = strip_nil_from_type(existing) || existing
        type_env[target] = "#{base} | #{rhs_type}"
        return
      end
      type_env[target] = rhs_type
    end

    private def add_assign_effect(target : Crystal::ASTNode, effects : Set(CIR::Effect)) : Nil
      case target
      when Crystal::InstanceVar
        effects << CIR::Effect::LocalMut
      when Crystal::ClassVar, Crystal::Global
        effects << CIR::Effect::SharedMut
      end
    end

    private def lower_target_read_expr(
      target : Crystal::ASTNode,
      type_name : String,
      type_env : Hash(String, String),
      owner : String,
      span : CIR::Span,
    ) : CIR::Expr
      case target
      when Crystal::InstanceVar
        CIR::Expr.new(kind: "ivar", type_name: resolve_type_fallback(type_name, type_env[target.name]?), name: target.name, span: span)
      when Crystal::ClassVar
        CIR::Expr.new(kind: "cvar", type_name: resolve_type_fallback(type_name, type_env[target.name]?), name: target.name, span: span)
      when Crystal::Global
        CIR::Expr.new(kind: "global", type_name: resolve_type_fallback(type_name, type_env[target.name]?), name: target.name, span: span)
      else
        name = target.to_s
        CIR::Expr.new(kind: "var", type_name: resolve_type_fallback(type_name, type_env[name]?), name: name, span: span)
      end
    end

    private def call_edge_name(node : Crystal::Call, type_env : Hash(String, String)) : String
      if obj = node.obj
        recv = resolve_node_type(obj, type_env)
        recv = obj.to_s if recv.empty?
        "#{recv}##{node.name}"
      else
        node.name
      end
    end

    private def normalize_lock_key(raw : String) : String
      name = raw.strip.sub(/\Aself\./, "")
      name.starts_with?('@') ? name : "@#{name}"
    end

    private def record_if_reentrant_lock(owner : String, target : String, value : Crystal::ASTNode) : Nil
      return unless value.is_a?(Crystal::Call) && value.name == "new"
      obj_s = value.obj.try(&.to_s) || ""
      return unless obj_s.includes?("Mutex") || obj_s.includes?("RWLock")
      is_reent = value.args.any? { |a| a.to_s.includes?("reentrant") || a.to_s.includes?("Reentrant") } ||
                 (value.named_args.try(&.any? { |na| na.value.to_s.includes?("reentrant") || na.value.to_s.includes?("Reentrant") }) || false)
      @reentrant_locks << {owner, normalize_lock_key(target)} if is_reent
    end

    private def reentrant_lock?(owner : String, lock_name : String) : Bool
      @reentrant_locks.includes?({owner, normalize_lock_key(lock_name)})
    end

    private def sync_lock_mode(node : Crystal::Call, type_env : Hash(String, String)) : String?
      case node.name
      when "synchronize"
        "exclusive"
      when "read"
        recv_t = resolve_node_type(node.obj, type_env)
        recv_t.includes?("RWLock") ? "read" : nil
      when "write"
        recv_t = resolve_node_type(node.obj, type_env)
        recv_t.includes?("RWLock") ? "exclusive" : nil
      when "lock", "replace"
        recv_t = resolve_node_type(node.obj, type_env)
        (recv_t.includes?("Sync::Exclusive") || recv_t.includes?("Sync::Shared")) ? "exclusive" : nil
      when "shared"
        recv_t = resolve_node_type(node.obj, type_env)
        recv_t.includes?("Sync::Shared") ? "read" : nil
      else
        nil
      end
    end

    private def bind_block_arg_types(
      blk : Crystal::Block,
      node : Crystal::Call,
      outer_env : Hash(String, String),
      block_env : Hash(String, String),
      recv_type_override : String? = nil,
    ) : Nil
      recv_t = recv_type_override || ""
      recv_t = resolve_node_type(node.obj, outer_env) if recv_t.empty? || recv_t == "Unknown"
      if blk.args.size == 1 && node.name.in?("lock", "replace", "shared")
        return unless recv_t.starts_with?("Sync::Exclusive(") || recv_t.starts_with?("Sync::Shared(")
        if open_idx = recv_t.index('(')
          inner = recv_t[(open_idx + 1)...-1]
          block_env[blk.args.first.name] = inner unless inner.empty?
        end
      elsif blk.args.size >= 1 && node.name.in?("each", "each_with_index", "map", "select", "reject")
        return unless recv_t.starts_with?("Array(") && recv_t.ends_with?(')')
        if open_idx = recv_t.index('(')
          inner = recv_t[(open_idx + 1)...-1]
          block_env[blk.args.first.name] = inner unless inner.empty?
        end
      end
    end

    private def isolated_new_call?(node : Crystal::Call, type_env : Hash(String, String)) : Bool
      return false unless node.name == "new"
      obj_s = node.obj.try(&.to_s) || ""
      obj_t = resolve_node_type(node.obj, type_env)
      obj_s.includes?("Fiber::ExecutionContext::Isolated") || obj_t.includes?("Fiber::ExecutionContext::Isolated")
    end

    private def classify_spawn_context(node : Crystal::Call, type_env : Hash(String, String)) : Tuple(String?, String?)
      obj = node.obj
      return {nil, nil} unless obj
      obj_s = obj.to_s
      if obj_s == "Fiber::ExecutionContext.default" || obj_s.ends_with?(".default")
        return {nil, nil}
      end
      obj_t = resolve_node_type(obj, type_env)
      if obj_t.includes?("Fiber::ExecutionContext::Concurrent") ||
         obj_t.includes?("Fiber::ExecutionContext::SingleThreaded") ||
         obj_s.includes?("Fiber::ExecutionContext::Concurrent")
        {"Concurrent", obj_s}
      elsif obj_t.includes?("Fiber::ExecutionContext::Parallel") ||
            obj_s.includes?("Fiber::ExecutionContext::Parallel")
        {"Parallel", obj_s}
      elsif obj_t.includes?("Fiber::ExecutionContext::Isolated")
        # In Crystal 1.22.3, Isolated#spawn delegates to its @spawn_context (default).
        {nil, nil}
      else
        {nil, nil}
      end
    end

    private def call_can_yield?(node : Crystal::Call, type_env : Hash(String, String)) : Bool
      name = node.name
      return true if name.in?("yield", "spawn", "sleep", "receive", "receive?")
      recv_t = resolve_node_type(node.obj, type_env)
      obj_s = node.obj.try(&.to_s) || ""
      combined = "#{recv_t} #{obj_s}"

      return true if name == "yield" && obj_s == "Fiber"
      return true if name == "send" && combined.includes?("Channel")
      return true if name == "wait" && (combined.includes?("WaitGroup") || combined.includes?("Isolated") || combined.includes?("Fiber"))
      if name.in?("read", "write", "gets", "accept", "connect", "flush")
        return true if combined.includes?("IO") ||
                       combined.includes?("Socket") ||
                       combined.includes?("HTTP::Client") ||
                       combined.includes?("OpenSSL::SSL::Socket")
      end
      false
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

    private def resolve_regex_constant(node : Crystal::Path) : Tuple(String, String?)?
      cnst = node.target_const
      if cnst.nil?
        raw = node.to_s
        if raw.starts_with?("$Regex")
          if found = @analysis.program.types[raw]?.as?(Crystal::Const)
            cnst = found
          end
        end
      end
      return nil unless cnst
      eval_regex_ast(cnst.value)
    rescue
      nil
    end

    private def eval_regex_ast(node : Crystal::ASTNode, depth : Int32 = 0) : Tuple(String, String?)?
      return nil if depth > 8
      case node
      when Crystal::RegexLiteral
        if val = node.value.as?(Crystal::StringLiteral)
          opts = String.build do |io|
            io << 'i' if node.options.includes?(Regex::CompileOptions::IGNORE_CASE)
            io << 'm' if node.options.includes?(Regex::CompileOptions::MULTILINE_ONLY)
            io << 'x' if node.options.includes?(Regex::CompileOptions::EXTENDED)
          end
          return {val.value, opts.empty? ? nil : opts}
        end
      when Crystal::Call
        if node.name == "new" && (obj = node.obj) && obj.to_s.lstrip(':') == "Regex" && !node.args.empty?
          if pat_lit = node.args[0].as?(Crystal::StringLiteral)
            bits = 0
            if opt_arg = node.args[1]?
              if opt_arg.is_a?(Crystal::Call) && opt_arg.name == "new" && (first_num = opt_arg.args.first?.as?(Crystal::NumberLiteral))
                bits = first_num.value.to_i? || 0
              elsif opt_num = opt_arg.as?(Crystal::NumberLiteral)
                bits = opt_num.value.to_i? || 0
              end
            end
            opts = String.build do |io|
              io << 'i' if (bits & 0x01) != 0
              io << 'm' if (bits & 0x04) != 0
              io << 'x' if (bits & 0x08) != 0
            end
            return {pat_lit.value, opts.empty? ? nil : opts}
          end
        end
      when Crystal::Path
        if cnst = node.target_const
          return eval_regex_ast(cnst.value, depth + 1)
        end
      when Crystal::Expressions
        return eval_regex_ast(node.expressions.first, depth + 1) if node.expressions.size == 1
      end
      nil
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

    private def classify_prim_op(call : Crystal::Call, type_env : Hash(String, String) = {} of String => String) : CIR::PrimOp?
      obj_t = call.obj.try(&.type?.try(&.to_s))
      if (obj_t.nil? || obj_t.empty? || obj_t == "Unknown") && (obj = call.obj)
        inferred_obj = resolve_node_type(obj, type_env)
        obj_t = inferred_obj unless inferred_obj.empty? || inferred_obj == "Unknown"
      end
      res_t = call.type?.try(&.to_s)
      if res_t.nil? || res_t.empty? || res_t == "Unknown"
        inferred_res = resolve_node_type(call, type_env)
        res_t = inferred_res unless inferred_res.empty? || inferred_res == "Unknown"
      end
      obj_known_non_int = obj_t ? non_int_arith_type?(obj_t) : false
      res_known_non_int = res_t ? non_int_arith_type?(res_t) : false
      is_int_arith = if obj_t && res_t && !obj_t.empty? && obj_t != "Unknown" && !res_t.empty? && res_t != "Unknown"
                       int_type_name?(obj_t) && int_type_name?(res_t)
                     else
                       !obj_known_non_int && !res_known_non_int
                     end

      case call.name
      when "not_nil!" then CIR::PrimOp::NotNilChecked
      when "+"
        is_int_arith ? CIR::PrimOp::AddChecked : nil
      when "-"
        if call.args.empty? && signed_int_type_name?(obj_t) && (res_t.nil? || int_type_name?(res_t))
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
        return nil unless call.args.empty?
        if obj_t && res_t && !obj_t.empty? && obj_t != "Unknown" && !res_t.empty? && res_t != "Unknown"
          (int_type_name?(obj_t) && int_type_name?(res_t)) ? CIR::PrimOp::IntCastChecked : nil
        elsif !obj_known_non_int && !res_known_non_int
          CIR::PrimOp::IntCastChecked
        else
          nil
        end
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
      cond_var : String? = nil
      inner_c : CIR::Expr = cond_expr
      if cond_expr.kind == "assign_expr"
        cond_var = cond_expr.name
        inner_c = cond_expr.args[0]? || cond_expr
      elsif cond_expr.kind == "var"
        cond_var = cond_expr.name
      elsif cond_expr.kind == "block" && (blk = cond_expr.inlined_block) && !blk.empty?
        first = blk.first
        if first.kind.in?("assign", "ivar_assign") && (ae = first.expr)
          cond_var = first.target
          inner_c = ae
        end
      end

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
      resolved = loc.expanded_location || loc
      file = resolved.filename.as?(String) || ""
      CIR::Span.new(file, resolved.line_number, resolved.column_number)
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
