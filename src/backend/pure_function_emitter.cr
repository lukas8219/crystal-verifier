require "../cir"
require "./value_lowering"

module CrystalVerifier::Backend
  # Lowers pure Crystal CIR types and functions into compilable, total Lean 4 definitions.
  # Never emits `partial def`, `sorry`, `admit`, `native_decide`, `unsafe`,
  # `@[implemented_by]`, `@[extern]`, custom `axiom`, or `opaque`.
  module PureFunctionEmitter
    struct Result
      property source : String
      property emitted_types : Array(String)
      property emitted_functions : Array(String)
      property skipped_types : Hash(String, String)
      property skipped_functions : Hash(String, String)

      def initialize(
        @source : String,
        @emitted_types : Array(String),
        @emitted_functions : Array(String),
        @skipped_types : Hash(String, String),
        @skipped_functions : Hash(String, String),
      )
      end
    end

    private class SkipError < Exception
    end

    private enum LeanTypeKind
      Bool
      BitVec
      LeanInt
      Unit
      CrystalString
      BytesView
      Option
      List
      AssocList
      UserType
    end

    private class LeanType
      getter kind : LeanTypeKind
      getter width : Int32
      getter signed : Bool
      getter name : String
      getter crystal_name : String
      getter inner : LeanType?
      getter val_type : LeanType?
      getter? is_literal : Bool

      def initialize(
        @kind : LeanTypeKind,
        @width : Int32 = 0,
        @signed : Bool = false,
        @name : String = "",
        @crystal_name : String = "",
        @inner : LeanType? = nil,
        @val_type : LeanType? = nil,
        @is_literal : Bool = false,
      )
      end

      def self.bool : LeanType
        new(LeanTypeKind::Bool, crystal_name: "Bool")
      end

      def self.bitvec(width : Int32, signed : Bool, is_literal : Bool = false) : LeanType
        cname = signed ? "Int#{width}" : "UInt#{width}"
        new(LeanTypeKind::BitVec, width: width, signed: signed, crystal_name: cname, is_literal: is_literal)
      end

      def self.lean_int(is_literal : Bool = false) : LeanType
        new(LeanTypeKind::LeanInt, crystal_name: "Int", is_literal: is_literal)
      end

      def self.unit : LeanType
        new(LeanTypeKind::Unit, crystal_name: "Nil")
      end

      def self.crystal_string : LeanType
        new(LeanTypeKind::CrystalString, crystal_name: "String")
      end

      def self.bytes_view : LeanType
        new(LeanTypeKind::BytesView, crystal_name: "Bytes")
      end

      def self.option(inner : LeanType) : LeanType
        new(LeanTypeKind::Option, crystal_name: "#{inner.crystal_name}?", inner: inner)
      end

      def self.list(elem : LeanType) : LeanType
        new(LeanTypeKind::List, crystal_name: "Array(#{elem.crystal_name})", inner: elem)
      end

      def self.assoc_list(key_t : LeanType, val_t : LeanType) : LeanType
        new(LeanTypeKind::AssocList, crystal_name: "Hash(#{key_t.crystal_name}, #{val_t.crystal_name})", inner: key_t, val_type: val_t)
      end

      def self.user(lean_name : String, crystal_name : String) : LeanType
        new(LeanTypeKind::UserType, name: lean_name, crystal_name: crystal_name)
      end

      def bool? : Bool
        @kind == LeanTypeKind::Bool
      end

      def bitvec? : Bool
        @kind == LeanTypeKind::BitVec
      end

      def lean_int? : Bool
        @kind == LeanTypeKind::LeanInt
      end

      def unit? : Bool
        @kind == LeanTypeKind::Unit
      end

      def crystal_string? : Bool
        @kind == LeanTypeKind::CrystalString
      end

      def bytes_view? : Bool
        @kind == LeanTypeKind::BytesView
      end

      def option? : Bool
        @kind == LeanTypeKind::Option
      end

      def list? : Bool
        @kind == LeanTypeKind::List
      end

      def assoc_list? : Bool
        @kind == LeanTypeKind::AssocList
      end

      def user? : Bool
        @kind == LeanTypeKind::UserType
      end

      def to_lean : String
        case @kind
        when LeanTypeKind::Bool          then "Bool"
        when LeanTypeKind::BitVec        then "BitVec #{@width}"
        when LeanTypeKind::LeanInt       then "Int"
        when LeanTypeKind::Unit          then "Unit"
        when LeanTypeKind::CrystalString then "CrystalString"
        when LeanTypeKind::BytesView     then "BytesView"
        when LeanTypeKind::Option
          inner_str = @inner.not_nil!.to_lean_atom
          "Option #{inner_str}"
        when LeanTypeKind::List
          elem_str = @inner.not_nil!.to_lean_atom
          "List #{elem_str}"
        when LeanTypeKind::AssocList
          k_str = @inner.not_nil!.to_lean
          v_str = @val_type.not_nil!.to_lean
          "List (#{k_str} × #{v_str})"
        when LeanTypeKind::UserType then @name
        else
          raise SkipError.new("unhandled Lean type kind #{@kind}")
        end
      end

      def to_lean_atom : String
        s = to_lean
        s.includes?(' ') ? "(#{s})" : s
      end

      def same_type?(other : LeanType) : Bool
        return false unless @kind == other.kind
        case @kind
        when LeanTypeKind::BitVec
          @width == other.width && @signed == other.signed
        when LeanTypeKind::Option, LeanTypeKind::List
          @inner.not_nil!.same_type?(other.inner.not_nil!)
        when LeanTypeKind::AssocList
          @inner.not_nil!.same_type?(other.inner.not_nil!) &&
            @val_type.not_nil!.same_type?(other.val_type.not_nil!)
        when LeanTypeKind::UserType
          @name == other.name
        else
          true
        end
      end

      def uses_crystal_string? : Bool
        return true if @kind == LeanTypeKind::CrystalString
        return true if @inner.try(&.uses_crystal_string?)
        return true if @val_type.try(&.uses_crystal_string?)
        false
      end
    end

    private class EmittedTypeInfo
      getter td : CIR::TypeDef
      getter lean_name : String
      getter fields : Hash(String, {String, LeanType})
      getter enum_predicates : Hash(String, String) # "<snake_variant>?" => "<Enum>_<snake_variant>?"
      getter? is_flags : Bool
      getter? has_decidable_eq : Bool
      getter? has_repr : Bool

      def initialize(
        @td : CIR::TypeDef,
        @lean_name : String,
        @fields : Hash(String, {String, LeanType}),
        @enum_predicates : Hash(String, String),
        @is_flags : Bool,
        @has_decidable_eq : Bool,
        @has_repr : Bool,
      )
      end

      def enum? : Bool
        @td.kind == CIR::TypeKind::Enum && !@is_flags
      end

      def struct_or_class? : Bool
        @td.kind == CIR::TypeKind::Struct || @td.kind == CIR::TypeKind::Class
      end
    end

    private class FnCandidate
      getter fn : CIR::Function
      getter lean_name : String
      getter? is_instance : Bool
      getter params : Array({String, LeanType})
      getter declared_ret : LeanType
      getter? inferred_ret : Bool

      def initialize(
        @fn : CIR::Function,
        @lean_name : String,
        @is_instance : Bool,
        @params : Array({String, LeanType}),
        @declared_ret : LeanType,
        @inferred_ret : Bool = false,
      )
      end
    end

    private class EmittedFnInfo
      getter lean_name : String
      getter ret_type : LeanType
      getter param_types : Array(LeanType)
      getter? is_instance : Bool

      def initialize(
        @lean_name : String,
        @ret_type : LeanType,
        @param_types : Array(LeanType),
        @is_instance : Bool,
      )
      end
    end

    private struct LoweredExpr
      getter code : String
      getter type : LeanType
      getter lit_int_value : String?

      def initialize(@code : String, @type : LeanType, @lit_int_value : String? = nil)
      end

      def literal_int? : Bool
        !@lit_int_value.nil?
      end
    end

    OPERATOR_NAMES = {
      "<=>" => "cmp",
      "=="  => "eq",
      "!="  => "neq",
      "<"   => "lt",
      "<="  => "le",
      ">"   => "gt",
      ">="  => "ge",
      "+"   => "add",
      "-"   => "sub",
      "*"   => "mul",
      "&+"  => "add_wrap",
      "&-"  => "sub_wrap",
      "&*"  => "mul_wrap",
      "&"   => "bit_and",
      "|"   => "bit_or",
      "^"   => "bit_xor",
      "~"   => "bit_not",
      "!"   => "not",
      "[]"  => "index",
      "[]?" => "index?",
    }

    LEAN_KEYWORDS = Set{
      "abbrev", "by", "calc", "class", "def", "deriving", "do", "else",
      "end", "example", "exists", "export", "extends", "for", "fun", "have",
      "if", "import", "in", "inductive", "infix", "infixl", "infixr",
      "instance", "let", "lemma", "macro", "match", "mut", "namespace",
      "noncomputable", "notation", "open", "postfix", "prefix", "private",
      "protected", "rec", "return", "section", "set_option", "show",
      "structure", "syntax", "then", "theorem", "type", "universe",
      "variable", "where", "with",
    }

    UNSOUND_EFFECTS = Set{
      CIR::Effect::UnsafePtr,
      CIR::Effect::SharedMut,
      CIR::Effect::CanYield,
    }

    ALLOWED_STMT_KINDS = Set{"assign", "if", "return", "expr"}

    def self.emit(mod : CIR::Module, namespace : String? = nil) : Result
      Emitter.new(mod, namespace).run
    end

    def self.sanitize_fn_name(owner : String, name : String) : String
      overload_suffix = ""
      base_name = name
      if m = name.match(/\A(.*)@(\d+)\z/)
        base_name = m[1]
        overload_suffix = "_#{m[2]}"
      end

      mapped = OPERATOR_NAMES[base_name]? || sanitize_method_ident(base_name)
      mapped = "#{mapped}#{overload_suffix}"
      if owner.empty?
        escape_lean_ident(mapped)
      else
        "#{ValueLowering.sanitize_ident(owner)}_#{mapped}"
      end
    end

    def self.camel_to_snake(name : String) : String
      name
        .gsub(/([A-Z]+)([A-Z][a-z])/, "\\1_\\2")
        .gsub(/([a-z\d])([A-Z])/, "\\1_\\2")
        .downcase
        .gsub(/[^a-z0-9_]/, "_")
    end

    private def self.sanitize_method_ident(name : String) : String
      if name.ends_with?('?')
        stem = name[0...-1].gsub(/[^A-Za-z0-9_]/, "_")
        "#{stem}?"
      else
        name.gsub(/[^A-Za-z0-9_]/, "_")
      end
    end

    def self.escape_lean_ident(name : String) : String
      LEAN_KEYWORDS.includes?(name) ? "«#{name}»" : name
    end

    def self.sanitize_namespace(ns : String?) : String?
      return nil unless ns
      trimmed = ns.strip
      return nil if trimmed.empty?
      parts = trimmed.gsub("::", ".").split('.').map(&.strip).reject(&.empty?)
      return nil if parts.empty?
      parts.map do |seg|
        clean = seg.gsub(/[^A-Za-z0-9_]/, "_")
        clean = "v" if clean.empty?
        clean = "v_#{clean}" if clean[0].ascii_number?
        escape_lean_ident(clean)
      end.join(".")
    end

    private class Emitter
      def initialize(@mod : CIR::Module, namespace : String?)
        @namespace = PureFunctionEmitter.sanitize_namespace(namespace)
        @emitted_types = {} of String => EmittedTypeInfo
        @emitted_type_names = [] of String
        @used_type_lean_names = Set(String).new
        @skipped_types = {} of String => String

        @emitted_functions = {} of String => EmittedFnInfo # fn.id => info
        @emitted_fn_names = [] of String
        @used_fn_lean_names = Set(String).new
        @skipped_functions = {} of String => String

        @type_blocks = [] of String
        @fn_blocks = [] of String
        @needs_crystal_std_string = false
      end

      def run : Result
        emit_types
        emit_functions

        source = build_source
        Result.new(
          source: source,
          emitted_types: @emitted_type_names,
          emitted_functions: @emitted_fn_names,
          skipped_types: @skipped_types,
          skipped_functions: @skipped_functions,
        )
      end

      # ── Types ──────────────────────────────────────────────────────────────

      private def emit_types : Nil
        candidates = {} of String => CIR::TypeDef
        @mod.types.sort_by(&.name).each do |td|
          case td.kind
          when CIR::TypeKind::Enum
            if td.is_flags
              candidates[td.name] = td
            elsif enum_variants(td).empty?
              @skipped_types[td.name] = "enum has no variants"
            else
              candidates[td.name] = td
            end
          when CIR::TypeKind::Struct, CIR::TypeKind::Class
            candidates[td.name] = td
          else
            @skipped_types[td.name] = "unsupported type kind #{td.kind.to_s.downcase}"
          end
        end

        # Iteratively prune Struct/Class types whose field types cannot be lowered
        changed = true
        while changed
          changed = false
          candidates.keys.sort.each do |tname|
            td = candidates[tname]
            next if td.kind == CIR::TypeKind::Enum
            reason = check_type_fields(td, candidates)
            if reason
              @skipped_types[tname] = reason
              candidates.delete(tname)
              changed = true
            end
          end
        end

        # Topological sort with cycle detection (Kahn's algorithm)
        deps = {} of String => Set(String)
        rdeps = {} of String => Array(String)
        candidates.keys.each do |tname|
          deps[tname] = Set(String).new
          rdeps[tname] = [] of String
        end

        candidates.each do |tname, td|
          next if td.kind == CIR::TypeKind::Enum
          td.fields.each do |f|
            collect_type_deps(f.type_name, candidates, deps[tname])
          end
          deps[tname].each do |dep|
            rdeps[dep] << tname
          end
        end

        ready = candidates.keys.select { |k| deps[k].empty? }.sort
        ordered = [] of String
        while !ready.empty?
          cur = ready.shift
          ordered << cur
          rdeps[cur].sort.each do |dependent|
            deps[dependent].delete(cur)
            if deps[dependent].empty?
              ready << dependent
            end
          end
          ready.sort!
        end

        candidates.keys.sort.each do |tname|
          unless ordered.includes?(tname)
            @skipped_types[tname] = "cyclic type dependency"
          end
        end

        ordered.each do |tname|
          td = candidates[tname]
          emit_single_type(td)
        end
      end

      private def enum_variants(td : CIR::TypeDef) : Array(String)
        if !td.fields.empty?
          td.fields.map(&.name)
        else
          td.variants
        end
      end

      private def check_type_fields(td : CIR::TypeDef, candidates : Hash(String, CIR::TypeDef)) : String?
        seen_fields = Set(String).new
        td.fields.each do |f|
          fname = f.name.lstrip('@')
          return "empty field name" if fname.empty?
          if seen_fields.includes?(fname)
            return "duplicate field name #{fname}"
          end
          seen_fields << fname
          unless field_type_lowerable?(f.type_name, candidates)
            if skipped_reason = @skipped_types[f.type_name]?
              return "field #{f.name} depends on skipped type #{f.type_name} (#{skipped_reason})"
            end
            return "unlowerable field type #{f.type_name} (field #{f.name})"
          end
        end
        nil
      end

      private def field_type_lowerable?(tname : String, candidates : Hash(String, CIR::TypeDef)) : Bool
        return true if ValueLowering::INT_WIDTHS.has_key?(tname)
        return true if tname.in?("Bool", "Nil", "String", "Bytes")
        return true if candidates.has_key?(tname)
        if (tname.starts_with?("Array(") || tname.starts_with?("Slice(")) && tname.ends_with?(')')
          return field_type_lowerable?(tname[6...-1].strip, candidates)
        end
        if tname.starts_with?("Hash(") && tname.ends_with?(')')
          parts = split_top_level_comma(tname[5...-1])
          return parts.size == 2 && field_type_lowerable?(parts[0].strip, candidates) && field_type_lowerable?(parts[1].strip, candidates)
        end
        if inner = unwrap_option_type_name(tname)
          return field_type_lowerable?(inner, candidates)
        end
        false
      end

      private def collect_type_deps(tname : String, candidates : Hash(String, CIR::TypeDef), out_deps : Set(String)) : Nil
        if candidates.has_key?(tname)
          out_deps << tname
        elsif (tname.starts_with?("Array(") || tname.starts_with?("Slice(")) && tname.ends_with?(')')
          collect_type_deps(tname[6...-1].strip, candidates, out_deps)
        elsif tname.starts_with?("Hash(") && tname.ends_with?(')')
          parts = split_top_level_comma(tname[5...-1])
          parts.each { |p| collect_type_deps(p.strip, candidates, out_deps) }
        elsif inner = unwrap_option_type_name(tname)
          collect_type_deps(inner, candidates, out_deps)
        end
      end

      private def unwrap_option_type_name(tname : String) : String?
        trimmed = tname.strip
        if trimmed.ends_with?('?') && trimmed.size > 1
          return trimmed[0...-1].strip
        end
        if trimmed.includes?(" | ")
          inner = trimmed
          if inner.starts_with?('(') && inner.ends_with?(')')
            inner = inner[1...-1].strip
          end
          parts = inner.split(" | ").map(&.strip)
          non_nil = parts.reject { |p| p == "Nil" }
          if non_nil.size == 1 && non_nil.size < parts.size
            return non_nil.first
          end
        end
        nil
      end

      private def emit_single_type(td : CIR::TypeDef) : Nil
        lean_name = PureFunctionEmitter.escape_lean_ident(ValueLowering.sanitize_ident(td.name))
        if @used_type_lean_names.includes?(lean_name)
          @skipped_types[td.name] = "Lean type name collision (#{lean_name})"
          return
        end

        case td.kind
        when CIR::TypeKind::Enum
          if td.is_flags
            @type_blocks << "abbrev #{lean_name} := CrystalVerifier.Flags 64"
            @emitted_types[td.name] = EmittedTypeInfo.new(
              td: td,
              lean_name: lean_name,
              fields: {} of String => {String, LeanType},
              enum_predicates: {} of String => String,
              is_flags: true,
              has_decidable_eq: true,
              has_repr: true,
            )
          else
            variants = enum_variants(td)
            variant_lines = [] of String
            pred_map = {} of String => String
            pred_blocks = [] of String

            variants.each do |v|
              lean_v = PureFunctionEmitter.escape_lean_ident(ValueLowering.sanitize_ident(v))
              variant_lines << "  | #{lean_v}"

              snake = PureFunctionEmitter.camel_to_snake(v)
              pred_key = "#{snake}?"
              pred_fn = "#{lean_name}_#{pred_key}"
              unless pred_map.has_key?(pred_key) || @used_fn_lean_names.includes?(pred_fn)
                pred_map[pred_key] = pred_fn
                @used_fn_lean_names << pred_fn
                pred_blocks << String.build do |io|
                  io << "def #{pred_fn} (self : #{lean_name}) : Bool :=\n"
                  io << "  match self with\n"
                  io << "  | .#{lean_v} => true\n"
                  io << "  | _ => false"
                end
              end
            end

            block = String.build do |io|
              io << "inductive #{lean_name} where\n"
              io << variant_lines.join("\n")
              io << "\n  deriving DecidableEq, Repr"
            end
            @type_blocks << block
            @type_blocks.concat(pred_blocks)

            @emitted_types[td.name] = EmittedTypeInfo.new(
              td: td,
              lean_name: lean_name,
              fields: {} of String => {String, LeanType},
              enum_predicates: pred_map,
              is_flags: false,
              has_decidable_eq: true,
              has_repr: true,
            )
          end
        when CIR::TypeKind::Struct, CIR::TypeKind::Class
          field_lines = [] of String
          field_map = {} of String => {String, LeanType}
          has_deq = true
          has_repr = true

          td.fields.each do |f|
            lt = resolve_lean_type(f.type_name)
            unless lt
              @skipped_types[td.name] = "unlowerable field type #{f.type_name} (field #{f.name})"
              return
            end
            @needs_crystal_std_string = true if lt.uses_crystal_string?
            has_deq &&= type_has_decidable_eq?(lt)
            has_repr &&= type_has_repr?(lt)

            raw_fname = f.name.lstrip('@')
            lean_fname = PureFunctionEmitter.escape_lean_ident(ValueLowering.sanitize_ident(raw_fname))
            field_lines << "  #{lean_fname} : #{lt.to_lean}"
            field_map[raw_fname] = {lean_fname, lt}
          end

          deriving_list = [] of String
          deriving_list << "DecidableEq" if has_deq
          deriving_list << "Repr" if has_repr

          block = String.build do |io|
            if td.includes_comparable
              io << "/-- Comparable lowered as raw `<=>` only; total order requires an explicit proof. -/\n"
            end
            io << "structure #{lean_name} where\n"
            io << field_lines.join("\n")
            io << "\n" unless field_lines.empty?
            unless deriving_list.empty?
              io << "  deriving #{deriving_list.join(", ")}"
            end
          end
          @type_blocks << block

          @emitted_types[td.name] = EmittedTypeInfo.new(
            td: td,
            lean_name: lean_name,
            fields: field_map,
            enum_predicates: {} of String => String,
            is_flags: false,
            has_decidable_eq: has_deq,
            has_repr: has_repr,
          )
        else
          @skipped_types[td.name] = "unsupported type kind #{td.kind.to_s.downcase}"
          return
        end

        @used_type_lean_names << lean_name
        @emitted_type_names << td.name
      end

      private def resolve_lean_type(tname : String, owner_crystal_name : String? = nil) : LeanType?
        tname = tname.lchop("::")
        return resolve_lean_type(owner_crystal_name) if tname == "self" && owner_crystal_name
        if info = ValueLowering::INT_WIDTHS[tname]?
          return LeanType.bitvec(info[0], info[1])
        end
        case tname
        when "Bool"   then LeanType.bool
        when "Nil"    then LeanType.unit
        when "String" then LeanType.crystal_string
        when "Bytes"  then LeanType.bytes_view
        when "Int"    then LeanType.lean_int
        else
          if et = @emitted_types[tname]?
            LeanType.user(et.lean_name, tname)
          elsif (tname.starts_with?("Array(") || tname.starts_with?("Slice(")) && tname.ends_with?(')')
            prefix_len = tname.starts_with?("Array(") ? 6 : 6
            inner_str = tname[prefix_len...-1].strip
            if inner = resolve_lean_type(inner_str, owner_crystal_name)
              LeanType.list(inner)
            end
          elsif tname.starts_with?("Hash(") && tname.ends_with?(')')
            inner_str = tname[5...-1]
            parts = split_top_level_comma(inner_str)
            if parts.size == 2
              kt = resolve_lean_type(parts[0].strip, owner_crystal_name)
              vt = resolve_lean_type(parts[1].strip, owner_crystal_name)
              LeanType.assoc_list(kt, vt) if kt && vt
            end
          elsif inner_name = unwrap_option_type_name(tname)
            if inner = resolve_lean_type(inner_name, owner_crystal_name)
              LeanType.option(inner)
            end
          else
            nil
          end
        end
      end

      private def split_top_level_comma(s : String) : Array(String)
        parts = [] of String
        depth = 0
        start = 0
        s.each_char_with_index do |ch, i|
          depth += 1 if ch == '('
          depth -= 1 if ch == ')' && depth > 0
          if ch == ',' && depth == 0
            parts << s[start...i]
            start = i + 1
          end
        end
        parts << s[start..]
        parts
      end

      private def type_has_decidable_eq?(lt : LeanType) : Bool
        case lt.kind
        when LeanTypeKind::Bool, LeanTypeKind::BitVec, LeanTypeKind::LeanInt,
             LeanTypeKind::Unit, LeanTypeKind::CrystalString
          true
        when LeanTypeKind::BytesView
          false
        when LeanTypeKind::Option, LeanTypeKind::List
          type_has_decidable_eq?(lt.inner.not_nil!)
        when LeanTypeKind::AssocList
          type_has_decidable_eq?(lt.inner.not_nil!) && type_has_decidable_eq?(lt.val_type.not_nil!)
        when LeanTypeKind::UserType
          @emitted_types[lt.crystal_name]?.try(&.has_decidable_eq?) || false
        else
          false
        end
      end

      private def type_has_repr?(lt : LeanType) : Bool
        case lt.kind
        when LeanTypeKind::Bool, LeanTypeKind::BitVec, LeanTypeKind::LeanInt, LeanTypeKind::Unit
          true
        when LeanTypeKind::CrystalString, LeanTypeKind::BytesView
          false
        when LeanTypeKind::Option, LeanTypeKind::List
          type_has_repr?(lt.inner.not_nil!)
        when LeanTypeKind::AssocList
          type_has_repr?(lt.inner.not_nil!) && type_has_repr?(lt.val_type.not_nil!)
        when LeanTypeKind::UserType
          @emitted_types[lt.crystal_name]?.try(&.has_repr?) || false
        else
          false
        end
      end

      # ── Functions ──────────────────────────────────────────────────────────

      private def emit_functions : Nil
        candidates = {} of String => FnCandidate
        by_owner_and_name = {} of {String, String, Bool} => Array(String) # {owner, name, is_instance} => [fn.id]

        @mod.functions.sort_by(&.id).each do |fn|
          reason = validate_function_header(fn)
          if reason
            @skipped_functions[fn.id] = reason
            next
          end

          is_inst = instance_method?(fn)
          owner_name = fn.owner

          params = [] of {String, LeanType}
          param_err : String? = nil
          fn.params.each do |p|
            if p.name == "self"
              param_err = "parameter named self is not supported"
              break
            end
            pt = resolve_lean_type(p.type_name, is_inst ? owner_name : nil)
            unless pt
              param_err = "unsupported parameter type #{p.type_name} (param #{p.name})"
              break
            end
            params << {PureFunctionEmitter.escape_lean_ident(ValueLowering.sanitize_ident(p.name)), pt}
          end
          if param_err
            @skipped_functions[fn.id] = param_err
            next
          end

          inferred_ret = fn.return_type.empty? || fn.return_type == "Unknown"
          ret = if inferred_ret
                  LeanType.unit
                else
                  resolve_lean_type(fn.return_type, is_inst ? owner_name : nil)
                end
          unless ret
            @skipped_functions[fn.id] = "unsupported return type #{fn.return_type}"
            next
          end

          lean_name = allocate_fn_name(fn)
          candidates[fn.id] = FnCandidate.new(
            fn: fn,
            lean_name: lean_name,
            is_instance: is_inst,
            params: params,
            declared_ret: ret,
            inferred_ret: inferred_ret,
          )
          key = {owner_name, fn.name, is_inst}
          (by_owner_and_name[key] ||= [] of String) << fn.id
        end

        # Build call dependency graph across candidate functions
        deps = {} of String => Set(String)
        rdeps = {} of String => Array(String)
        candidates.keys.each do |fid|
          deps[fid] = Set(String).new
          rdeps[fid] = [] of String
        end

        candidates.each do |fid, cand|
          collect_stmt_call_deps(cand.fn.body, cand, candidates, by_owner_and_name, deps[fid])
          cand.fn.calls.each do |call_id|
            if candidates.has_key?(call_id)
              deps[fid] << call_id
            end
          end
          deps[fid].each do |callee_id|
            rdeps[callee_id] << fid
          end
        end

        # Kahn's topological sort (rejects self-recursion & mutual recursion for totality)
        ready = candidates.keys.select { |fid| deps[fid].empty? }.sort
        ordered = [] of String
        while !ready.empty?
          cur = ready.shift
          ordered << cur
          rdeps[cur].sort.each do |caller|
            deps[caller].delete(cur)
            if deps[caller].empty?
              ready << caller
            end
          end
          ready.sort!
        end

        candidates.keys.sort.each do |fid|
          unless ordered.includes?(fid)
            @skipped_functions[fid] = "recursive or mutually recursive function"
          end
        end

        ordered.each do |fid|
          cand = candidates[fid]
          emit_single_function(cand, candidates, by_owner_and_name)
        end
      end

      private def validate_function_header(fn : CIR::Function) : String?
        return "synthetic main entrypoint is skipped" if fn.id == "<main>" || fn.is_main == true
        return "constructor initialize is skipped" if fn.name == "initialize"
        return "empty body" if fn.body.empty?

        fn.effects.each do |eff|
          if UNSOUND_EFFECTS.includes?(eff)
            return "impure effect #{eff}"
          end
        end

        if instance_method?(fn)
          unless @emitted_types.has_key?(fn.owner)
            return "owner type #{fn.owner} not emitted"
          end
        end

        nil
      end

      private def instance_method?(fn : CIR::Function) : Bool
        return false if fn.owner.empty? || fn.owner == "Program"
        if fn.id.includes?('#')
          true
        elsif fn.id.includes?('.')
          false
        else
          true
        end
      end

      private def allocate_fn_name(fn : CIR::Function) : String
        overload = ""
        if m = fn.id.match(/@(\d+)\z/)
          overload = "@#{m[1]}"
        end
        base = PureFunctionEmitter.sanitize_fn_name(fn.owner, "#{fn.name}#{overload}")
        candidate = base
        idx = 2
        while @used_fn_lean_names.includes?(candidate)
          candidate = "#{base}_#{idx}"
          idx += 1
        end
        @used_fn_lean_names << candidate
        candidate
      end

      private def collect_stmt_call_deps(
        stmts : Array(CIR::Stmt),
        caller : FnCandidate,
        candidates : Hash(String, FnCandidate),
        by_owner_and_name : Hash({String, String, Bool}, Array(String)),
        out_deps : Set(String),
      ) : Nil
        stmts.each do |stmt|
          if c = stmt.cond
            collect_expr_call_deps(c, caller, candidates, by_owner_and_name, out_deps)
          end
          if e = stmt.expr
            collect_expr_call_deps(e, caller, candidates, by_owner_and_name, out_deps)
          end
          collect_stmt_call_deps(stmt.body, caller, candidates, by_owner_and_name, out_deps)
          collect_stmt_call_deps(stmt.else_body, caller, candidates, by_owner_and_name, out_deps)
          collect_stmt_call_deps(stmt.ensure_body, caller, candidates, by_owner_and_name, out_deps)
        end
      end

      private def collect_expr_call_deps(
        expr : CIR::Expr,
        caller : FnCandidate,
        candidates : Hash(String, FnCandidate),
        by_owner_and_name : Hash({String, String, Bool}, Array(String)),
        out_deps : Set(String),
      ) : Nil
        if expr.kind == "call"
          if name = expr.name
            if expr.target.nil? && caller.is_instance?
              if ids = by_owner_and_name[{caller.fn.owner, name, true}]?
                ids.each { |id| out_deps << id }
              end
            end
            if ids = by_owner_and_name[{caller.fn.owner, name, false}]?
              ids.each { |id| out_deps << id }
            end
            if t = expr.target
              if ids = by_owner_and_name[{t.type_name.lchop("::"), name, true}]?
                ids.each { |id| out_deps << id }
              end
            end
          end
        end
        if t = expr.target
          collect_expr_call_deps(t, caller, candidates, by_owner_and_name, out_deps)
        end
        expr.args.each do |a|
          collect_expr_call_deps(a, caller, candidates, by_owner_and_name, out_deps)
        end
      end

      private def emit_single_function(
        cand : FnCandidate,
        candidates : Hash(String, FnCandidate),
        by_owner_and_name : Hash({String, String, Bool}, Array(String)),
      ) : Nil
        fn = cand.fn
        env = {} of String => LeanType
        param_sig_parts = [] of String

        owner_info = cand.is_instance? ? @emitted_types[fn.owner]? : nil
        if owner_info
          self_type = LeanType.user(owner_info.lean_name, fn.owner)
          env["self"] = self_type
          param_sig_parts << "(self : #{self_type.to_lean})"
        end

        cand.params.each do |pname, pt|
          env[pname] = pt
          param_sig_parts << "(#{pname} : #{pt.to_lean})"
        end

        # Track whether CrystalString is needed before committing the block
        saved_needs_string = @needs_crystal_std_string
        cand.params.each { |_, pt| @needs_crystal_std_string = true if pt.uses_crystal_string? }
        @needs_crystal_std_string = true if !cand.inferred_ret? && cand.declared_ret.uses_crystal_string?

        ctx = LowerContext.new(
          emitter: self,
          owner_info: owner_info,
          owner_name: fn.owner,
          is_instance: cand.is_instance?,
          candidates: candidates,
          by_owner_and_name: by_owner_and_name,
        )

        # Pass Option hint only when declared return type is Option, so RawSpaceship stays LeanInt.
        ret_hint = (!cand.inferred_ret? && cand.declared_ret.option?) ? cand.declared_ret : nil
        lowered_body = ctx.lower_stmts(fn.body, env, ret_hint, 0)

        final_code = lowered_body.code
        final_ret = lowered_body.type

        if !cand.inferred_ret?
          if cand.declared_ret.option? && lowered_body.type.unit? && lowered_body.code == "()"
            final_code = "none"
            final_ret = cand.declared_ret
          elsif cand.declared_ret.option? && !lowered_body.type.option? && lowered_body.type.same_type?(cand.declared_ret.inner.not_nil!)
            final_code = "some (#{lowered_body.code})"
            final_ret = cand.declared_ret
          elsif lowered_body.type.lean_int? && (cand.declared_ret.bitvec? || cand.declared_ret.lean_int?)
            final_ret = LeanType.lean_int
          elsif lowered_body.literal_int? && cand.declared_ret.bitvec?
            final_code = emit_int_literal(lowered_body.lit_int_value.not_nil!, cand.declared_ret)
            final_ret = cand.declared_ret
          elsif !lowered_body.type.same_type?(cand.declared_ret)
            @needs_crystal_std_string = saved_needs_string
            raise SkipError.new("body type #{lowered_body.type.to_lean} does not match return type #{cand.declared_ret.to_lean}")
          end
        end

        @needs_crystal_std_string = true if ctx.uses_crystal_string? || final_ret.uses_crystal_string?

        sig = param_sig_parts.empty? ? "" : " #{param_sig_parts.join(" ")}"
        indented_body = indent_block(final_code, 2)
        @fn_blocks << "def #{cand.lean_name}#{sig} : #{final_ret.to_lean} :=\n#{indented_body}"

        @emitted_functions[fn.id] = EmittedFnInfo.new(
          lean_name: cand.lean_name,
          ret_type: final_ret,
          param_types: cand.params.map(&.[1]),
          is_instance: cand.is_instance?,
        )
        @emitted_fn_names << fn.id
      rescue ex : SkipError
        @needs_crystal_std_string = saved_needs_string unless saved_needs_string.nil?
        @skipped_functions[cand.fn.id] = ex.message || "unsupported construct"
      end

      def emitted_type(crystal_name : String) : EmittedTypeInfo?
        @emitted_types[crystal_name]?
      end

      def emitted_function(fn_id : String) : EmittedFnInfo?
        @emitted_functions[fn_id]?
      end

      def type_has_decidable_eq_public?(lt : LeanType) : Bool
        type_has_decidable_eq?(lt)
      end

      def resolve_type_public(tname : String, owner_name : String? = nil) : LeanType?
        resolve_lean_type(tname, owner_name)
      end

      def emit_int_literal(raw : String, target_type : LeanType) : String
        if target_type.lean_int?
          "(#{raw} : Int)"
        elsif target_type.bitvec?
          if target_type.signed
            "(BitVec.ofInt #{target_type.width} (#{raw}))"
          elsif raw.starts_with?('-')
            "(BitVec.ofInt #{target_type.width} (#{raw}))"
          else
            "(BitVec.ofNat #{target_type.width} #{raw})"
          end
        else
          "(#{raw} : Int)"
        end
      end

      private def indent_block(text : String, spaces : Int32) : String
        pad = " " * spaces
        text.lines.map { |l| l.empty? ? l : "#{pad}#{l}" }.join("\n")
      end

      private def build_source : String
        String.build do |io|
          io << "import CrystalPrelude\n"
          io << "import CrystalStd.String\n" if @needs_crystal_std_string
          io << "\n"
          io << "open CrystalVerifier\n"
          if ns = @namespace
            io << "\nnamespace #{ns}\n"
          end

          unless @type_blocks.empty?
            io << "\n"
            io << @type_blocks.join("\n\n")
            io << "\n"
          end

          unless @fn_blocks.empty?
            io << "\n"
            io << @fn_blocks.join("\n\n")
            io << "\n"
          end

          unless @skipped_types.empty?
            io << "\n"
            @skipped_types.keys.sort.each do |tname|
              io << "-- skipped type #{tname}: #{@skipped_types[tname]}\n"
            end
          end

          unless @skipped_functions.empty?
            io << "\n"
            @skipped_functions.keys.sort.each do |fid|
              io << "-- skipped #{fid}: #{@skipped_functions[fid]}\n"
            end
          end

          if ns = @namespace
            io << "\nend #{ns}\n"
          end
        end
      end
    end

    private class LowerContext
      getter? uses_crystal_string : Bool

      def initialize(
        @emitter : Emitter,
        @owner_info : EmittedTypeInfo?,
        @owner_name : String,
        @is_instance : Bool,
        @candidates : Hash(String, FnCandidate),
        @by_owner_and_name : Hash({String, String, Bool}, Array(String)),
      )
        @uses_crystal_string = false
      end

      def lower_stmts(
        stmts : Array(CIR::Stmt),
        env : Hash(String, LeanType),
        expected_ret : LeanType?,
        depth : Int32,
      ) : LoweredExpr
        if stmts.empty?
          if expected_ret && expected_ret.unit?
            return LoweredExpr.new("()", LeanType.unit)
          end
          raise SkipError.new("empty statement block")
        end
        if depth > 8
          raise SkipError.new("control flow nesting depth exceeded")
        end

        head = stmts[0]
        rest = stmts[1..]

        unless ALLOWED_STMT_KINDS.includes?(head.kind)
          raise SkipError.new("unsupported stmt kind '#{head.kind}'")
        end

        case head.kind
        when "return"
          if expr = head.expr
            lower_expr(expr, env, expected_ret)
          else
            LoweredExpr.new("()", LeanType.unit)
          end
        when "assign"
          raw_target = head.target
          raise SkipError.new("assign missing target") unless raw_target
          if raw_target.starts_with?('@') || raw_target.starts_with?('$')
            raise SkipError.new("unsupported assign target '#{raw_target}'")
          end
          if raw_target[0]?.try(&.uppercase?)
            raise SkipError.new("constant assign '#{raw_target}' not supported")
          end
          expr = head.expr
          raise SkipError.new("assign missing rhs") unless expr

          rhs = lower_expr(expr, env, nil)
          lean_target = PureFunctionEmitter.escape_lean_ident(ValueLowering.sanitize_ident(raw_target))
          if rest.empty?
            rhs
          else
            next_env = env.dup
            next_env[lean_target] = rhs.type
            next_res = lower_stmts(rest, next_env, expected_ret, depth)
            code = "let #{lean_target} := #{rhs.code}\n#{next_res.code}"
            LoweredExpr.new(code, next_res.type)
          end
        when "expr"
          expr = head.expr
          raise SkipError.new("expr stmt missing expression") unless expr
          lowered = lower_expr(expr, env, rest.empty? ? expected_ret : nil)
          if rest.empty?
            lowered
          else
            next_res = lower_stmts(rest, env, expected_ret, depth)
            code = "let _ := #{lowered.code}\n#{next_res.code}"
            LoweredExpr.new(code, next_res.type)
          end
        when "if"
          cond_expr = head.cond
          raise SkipError.new("if stmt missing condition") unless cond_expr
          cond = lower_expr(cond_expr, env, LeanType.bool)
          unless cond.type.bool?
            raise SkipError.new("if condition must be Bool, got #{cond.type.to_lean}")
          end

          then_ret = always_returns?(head.body)
          else_ret = always_returns?(head.else_body)

          if rest.empty?
            t_res = lower_stmts(head.body, env.dup, expected_ret, depth + 1)
            e_res = lower_stmts(head.else_body, env.dup, expected_ret, depth + 1)
          elsif head.else_body.empty? && then_ret
            t_res = lower_stmts(head.body, env.dup, expected_ret, depth + 1)
            e_res = lower_stmts(rest, env.dup, expected_ret, depth + 1)
          elsif head.body.empty? && else_ret
            t_res = lower_stmts(rest, env.dup, expected_ret, depth + 1)
            e_res = lower_stmts(head.else_body, env.dup, expected_ret, depth + 1)
          elsif then_ret && else_ret
            t_res = lower_stmts(head.body, env.dup, expected_ret, depth + 1)
            e_res = lower_stmts(head.else_body, env.dup, expected_ret, depth + 1)
          else
            if depth >= 4 || rest.size > 4
              raise SkipError.new("unsupported non-tail if continuation")
            end
            t_stmts = then_ret ? head.body : (head.body + rest)
            e_stmts = else_ret ? head.else_body : (head.else_body + rest)
            t_res = lower_stmts(t_stmts, env.dup, expected_ret, depth + 1)
            e_res = lower_stmts(e_stmts, env.dup, expected_ret, depth + 1)
          end

          unify_branch_results(cond.code, t_res, e_res)
        else
          raise SkipError.new("unsupported stmt kind '#{head.kind}'")
        end
      end

      private def always_returns?(stmts : Array(CIR::Stmt)) : Bool
        return false if stmts.empty?
        last = stmts.last
        case last.kind
        when "return"
          true
        when "if"
          always_returns?(last.body) && always_returns?(last.else_body)
        else
          false
        end
      end

      private def lower_expr(
        expr : CIR::Expr,
        env : Hash(String, LeanType),
        expected : LeanType?,
      ) : LoweredExpr
        case expr.kind
        when "lit_int"
          lower_lit_int(expr, expected)
        when "lit_bool"
          raw = expr.value.try(&.raw)
          bool_str = case raw
                     when Bool   then raw ? "true" : "false"
                     when String then raw == "true" ? "true" : "false"
                     else
                       raise SkipError.new("invalid bool literal")
                     end
          LoweredExpr.new(bool_str, LeanType.bool)
        when "lit_nil"
          if expected && expected.option?
            LoweredExpr.new("none", expected)
          else
            LoweredExpr.new("()", LeanType.unit)
          end
        when "lit_string"
          val = expr.value
          raise SkipError.new("invalid string literal") unless val && val.as_s?
          @uses_crystal_string = true
          bytes = val.as_s.to_slice.map { |b| "0x#{b.to_s(16).rjust(2, '0')}" }.join(", ")
          LoweredExpr.new("(CrystalVerifier.CrystalString.ofBytes [#{bytes}])", LeanType.crystal_string)
        when "self"
          if self_type = env["self"]?
            LoweredExpr.new("self", self_type)
          else
            raise SkipError.new("self referenced outside instance method")
          end
        when "var"
          raw_name = expr.name
          raise SkipError.new("var missing name") unless raw_name
          if raw_name == "self"
            if self_type = env["self"]?
              return LoweredExpr.new("self", self_type)
            end
            raise SkipError.new("self referenced outside instance method")
          end
          lean_name = PureFunctionEmitter.escape_lean_ident(ValueLowering.sanitize_ident(raw_name))
          if var_type = env[lean_name]?
            LoweredExpr.new(lean_name, var_type)
          else
            raise SkipError.new("unbound variable '#{raw_name}'")
          end
        when "ivar"
          raw_name = expr.name
          raise SkipError.new("ivar missing name") unless raw_name
          owner = @owner_info
          raise SkipError.new("ivar '#{raw_name}' outside emitted struct/class") unless owner && owner.struct_or_class?
          stripped = raw_name.lstrip('@')
          field_entry = owner.fields[stripped]?
          raise SkipError.new("unknown field '#{raw_name}' on #{owner.td.name}") unless field_entry
          lean_fname, ftype = field_entry
          LoweredExpr.new("(self.#{lean_fname})", ftype)
        when "if"
          cond_expr = expr.target
          raise SkipError.new("if expr missing condition target") unless cond_expr
          unless expr.args.size == 2
            raise SkipError.new("if expr expected 2 branch args, got #{expr.args.size}")
          end
          cond = lower_expr(cond_expr, env, LeanType.bool)
          unless cond.type.bool?
            raise SkipError.new("if expr condition must be Bool, got #{cond.type.to_lean}")
          end
          t_res = lower_expr(expr.args[0], env, expected)
          e_res = lower_expr(expr.args[1], env, expected)
          unify_branch_results(cond.code, t_res, e_res)
        when "prim"
          lower_prim(expr, env, expected)
        when "call"
          lower_call(expr, env, expected)
        else
          raise SkipError.new("unsupported expr kind '#{expr.kind}'")
        end
      end

      private def lower_lit_int(expr : CIR::Expr, expected : LeanType?) : LoweredExpr
        raw_val = extract_int_literal(expr.value)
        raise SkipError.new("invalid int literal '#{expr.value}'") unless raw_val

        if expected && expected.lean_int?
          return LoweredExpr.new(@emitter.emit_int_literal(raw_val, expected), LeanType.lean_int(is_literal: true), raw_val)
        end
        if expected && expected.bitvec?
          return LoweredExpr.new(@emitter.emit_int_literal(raw_val, expected), LeanType.bitvec(expected.width, expected.signed, is_literal: true), raw_val)
        end

        if info = ValueLowering::INT_WIDTHS[expr.type_name]?
          lt = LeanType.bitvec(info[0], info[1], is_literal: true)
          LoweredExpr.new(@emitter.emit_int_literal(raw_val, lt), lt, raw_val)
        else
          lt = LeanType.lean_int(is_literal: true)
          LoweredExpr.new(@emitter.emit_int_literal(raw_val, lt), lt, raw_val)
        end
      end

      private def extract_int_literal(val : JSON::Any?) : String?
        return nil unless val
        raw = val.raw
        case raw
        when Int64, Int32
          raw.to_s
        when String
          cleaned = raw.gsub('_', "").strip
          # Strip optional Crystal integer type suffix like _i32, i32, _u64, u8
          cleaned = cleaned.sub(/(?:i|u)(?:8|16|32|64|128)\z/, "")
          if cleaned.starts_with?("0x") || cleaned.starts_with?("0X")
            cleaned[2..].to_i128?(16).try(&.to_s)
          elsif cleaned.starts_with?("-0x") || cleaned.starts_with?("-0X")
            cleaned[3..].to_i128?(16).try { |n| (-n).to_s }
          elsif cleaned.starts_with?("0b") || cleaned.starts_with?("0B")
            cleaned[2..].to_i128?(2).try(&.to_s)
          elsif cleaned.starts_with?("0o") || cleaned.starts_with?("0O")
            cleaned[2..].to_i128?(8).try(&.to_s)
          elsif cleaned.matches?(/\A-?\d+\z/)
            cleaned
          else
            nil
          end
        else
          nil
        end
      end

      private def extract_unary_arg(expr : CIR::Expr) : CIR::Expr
        if expr.args.size == 1 && expr.target.nil?
          expr.args[0]
        elsif expr.args.empty? && expr.target
          expr.target.not_nil!
        else
          raise SkipError.new("unsupported arity for unary prim op #{expr.op}")
        end
      end

      private def extract_binary_args(expr : CIR::Expr) : {CIR::Expr, CIR::Expr}
        if expr.args.size == 2 && expr.target.nil?
          {expr.args[0], expr.args[1]}
        elsif expr.args.size == 1 && expr.target
          {expr.target.not_nil!, expr.args[0]}
        else
          raise SkipError.new("unsupported arity for binary prim op #{expr.op}")
        end
      end

      private def lower_prim(expr : CIR::Expr, env : Hash(String, LeanType), expected : LeanType?) : LoweredExpr
        op = expr.op
        raise SkipError.new("prim expr missing op") unless op

        case op
        when CIR::PrimOp::BoolNot
          arg = lower_expr(extract_unary_arg(expr), env, LeanType.bool)
          raise SkipError.new("BoolNot expects Bool, got #{arg.type.to_lean}") unless arg.type.bool?
          LoweredExpr.new("(!#{arg.code})", LeanType.bool)
        when CIR::PrimOp::BoolAnd, CIR::PrimOp::BoolOr
          lhs_e, rhs_e = extract_binary_args(expr)
          lhs = lower_expr(lhs_e, env, LeanType.bool)
          rhs = lower_expr(rhs_e, env, LeanType.bool)
          unless lhs.type.bool? && rhs.type.bool?
            raise SkipError.new("#{op} expects Bool operands, got #{lhs.type.to_lean} and #{rhs.type.to_lean}")
          end
          sym = op == CIR::PrimOp::BoolAnd ? "&&" : "||"
          LoweredExpr.new("(#{lhs.code} #{sym} #{rhs.code})", LeanType.bool)
        when CIR::PrimOp::Eq, CIR::PrimOp::Neq
          lhs_e, rhs_e = extract_binary_args(expr)
          lower_equality(op, lhs_e, rhs_e, env)
        when CIR::PrimOp::Lt, CIR::PrimOp::Lte, CIR::PrimOp::Gt, CIR::PrimOp::Gte
          lhs_e, rhs_e = extract_binary_args(expr)
          lower_ordering(op, lhs_e, rhs_e, env)
        when CIR::PrimOp::RawSpaceship
          lhs_e, rhs_e = extract_binary_args(expr)
          lhs = lower_expr(lhs_e, env, nil)
          rhs = lower_expr(rhs_e, env, nil)
          unless (lhs.type.bitvec? || lhs.type.lean_int?) && (rhs.type.bitvec? || rhs.type.lean_int?)
            raise SkipError.new("unsupported RawSpaceship operand types #{lhs.type.to_lean} and #{rhs.type.to_lean}")
          end
          l_int = to_int_expr(lhs)
          r_int = to_int_expr(rhs)
          LoweredExpr.new("(CrystalVerifier.rawSpaceshipInt #{l_int} #{r_int})", LeanType.lean_int)
        when CIR::PrimOp::AddWrap, CIR::PrimOp::SubWrap, CIR::PrimOp::MulWrap
          lhs_e, rhs_e = extract_binary_args(expr)
          lhs = lower_expr(lhs_e, env, nil)
          rhs_hint = lhs.type.bitvec? ? lhs.type : nil
          rhs = lower_expr(rhs_e, env, rhs_hint)
          if lhs.literal_int? && rhs.type.bitvec?
            lhs = LoweredExpr.new(@emitter.emit_int_literal(lhs.lit_int_value.not_nil!, rhs.type), rhs.type, lhs.lit_int_value)
          end
          unless lhs.type.bitvec? && rhs.type.bitvec? && lhs.type.width == rhs.type.width
            raise SkipError.new("#{op} requires matching BitVec widths, got #{lhs.type.to_lean} and #{rhs.type.to_lean}")
          end
          fn_name = ValueLowering.lower_prim_op(op, lhs.type.crystal_name)
          LoweredExpr.new("(#{fn_name} #{lhs.code} #{rhs.code})", lhs.type)
        else
          raise SkipError.new("unsupported prim op #{op}")
        end
      end

      private def lower_equality(
        op : CIR::PrimOp,
        lhs_e : CIR::Expr,
        rhs_e : CIR::Expr,
        env : Hash(String, LeanType),
      ) : LoweredExpr
        is_neq = op == CIR::PrimOp::Neq
        sym = is_neq ? "!=" : "=="

        lhs = lower_expr(lhs_e, env, nil)
        rhs = lower_expr(rhs_e, env, lhs.type.option? ? lhs.type : (lhs.type.lean_int? ? LeanType.lean_int : nil))

        # Re-coerce literal ints when paired with LeanInt or BitVec
        if lhs.literal_int? && rhs.type.lean_int?
          lhs = LoweredExpr.new(@emitter.emit_int_literal(lhs.lit_int_value.not_nil!, LeanType.lean_int), LeanType.lean_int, lhs.lit_int_value)
        elsif rhs.literal_int? && lhs.type.lean_int?
          rhs = LoweredExpr.new(@emitter.emit_int_literal(rhs.lit_int_value.not_nil!, LeanType.lean_int), LeanType.lean_int, rhs.lit_int_value)
        elsif lhs.literal_int? && rhs.type.bitvec?
          lhs = LoweredExpr.new(@emitter.emit_int_literal(lhs.lit_int_value.not_nil!, rhs.type), rhs.type, lhs.lit_int_value)
        elsif rhs.literal_int? && lhs.type.bitvec?
          rhs = LoweredExpr.new(@emitter.emit_int_literal(rhs.lit_int_value.not_nil!, lhs.type), lhs.type, rhs.lit_int_value)
        end

        if lhs.type.option? && rhs_e.kind == "lit_nil"
          return LoweredExpr.new(is_neq ? "(!#{lhs.code}.isNone)" : "(#{lhs.code}.isNone)", LeanType.bool)
        end
        if rhs.type.option? && lhs_e.kind == "lit_nil"
          return LoweredExpr.new(is_neq ? "(!#{rhs.code}.isNone)" : "(#{rhs.code}.isNone)", LeanType.bool)
        end

        if lhs.type.same_type?(rhs.type)
          unless @emitter.type_has_decidable_eq_public?(lhs.type)
            raise SkipError.new("type #{lhs.type.to_lean} does not derive DecidableEq")
          end
          return LoweredExpr.new("(#{lhs.code} #{sym} #{rhs.code})", LeanType.bool)
        end

        if (lhs.type.bitvec? || lhs.type.lean_int?) && (rhs.type.bitvec? || rhs.type.lean_int?)
          return LoweredExpr.new("(#{to_int_expr(lhs)} #{sym} #{to_int_expr(rhs)})", LeanType.bool)
        end

        raise SkipError.new("incompatible #{op} operand types #{lhs.type.to_lean} and #{rhs.type.to_lean}")
      end

      private def lower_ordering(
        op : CIR::PrimOp,
        lhs_e : CIR::Expr,
        rhs_e : CIR::Expr,
        env : Hash(String, LeanType),
      ) : LoweredExpr
        sym = case op
              when CIR::PrimOp::Lt  then "<"
              when CIR::PrimOp::Lte then "<="
              when CIR::PrimOp::Gt  then ">"
              when CIR::PrimOp::Gte then ">="
              else                       raise SkipError.new("unexpected ordering op #{op}")
              end

        lhs = lower_expr(lhs_e, env, nil)
        rhs = lower_expr(rhs_e, env, lhs.type.lean_int? ? LeanType.lean_int : nil)

        unless (lhs.type.bitvec? || lhs.type.lean_int?) && (rhs.type.bitvec? || rhs.type.lean_int?)
          raise SkipError.new("unsupported #{op} operand types #{lhs.type.to_lean} and #{rhs.type.to_lean}")
        end

        if lhs.type.bitvec? && rhs.type.bitvec? && lhs.type.width == rhs.type.width && lhs.type.signed == rhs.type.signed
          if lhs.type.signed
            LoweredExpr.new("(decide (#{lhs.code}.toInt #{sym} #{rhs.code}.toInt))", LeanType.bool)
          else
            LoweredExpr.new("(decide (#{lhs.code}.toNat #{sym} #{rhs.code}.toNat))", LeanType.bool)
          end
        else
          l_int = to_int_expr(lhs)
          r_int = to_int_expr(rhs)
          LoweredExpr.new("(decide (#{l_int} #{sym} #{r_int}))", LeanType.bool)
        end
      end

      private def to_int_expr(expr : LoweredExpr) : String
        if expr.type.lean_int?
          expr.code
        elsif expr.type.bitvec?
          if expr.type.signed
            "#{expr.code}.toInt"
          else
            "(Int.ofNat #{expr.code}.toNat)"
          end
        else
          raise SkipError.new("cannot convert #{expr.type.to_lean} to Int")
        end
      end

      private def lower_call(
        expr : CIR::Expr,
        env : Hash(String, LeanType),
        expected : LeanType?,
      ) : LoweredExpr
        name = expr.name
        raise SkipError.new("call expr missing name") unless name

        recv : LoweredExpr? = nil
        if t = expr.target
          recv = lower_expr(t, env, nil)
        elsif @is_instance && (self_type = env["self"]?)
          recv = LoweredExpr.new("self", self_type)
        end

        # Built-in pure Array/Slice (List) and Hash (AssocList) methods
        if recv && recv.type.list?
          elem_t = recv.type.inner.not_nil!
          if expr.args.empty?
            case name
            when "size"
              return LoweredExpr.new("(BitVec.ofNat 32 #{recv.code}.length)", LeanType.bitvec(32, true))
            when "empty?"
              return LoweredExpr.new("(#{recv.code}.isEmpty)", LeanType.bool)
            when "first?"
              return LoweredExpr.new("(#{recv.code}.head?)", LeanType.option(elem_t))
            when "last?"
              return LoweredExpr.new("(#{recv.code}.getLast?)", LeanType.option(elem_t))
            when "reverse"
              return LoweredExpr.new("(#{recv.code}.reverse)", recv.type)
            end
          elsif expr.args.size == 1 && name == "includes?"
            arg = lower_expr(expr.args[0], env, elem_t)
            return LoweredExpr.new("(#{recv.code}.any (fun x => x == #{arg.code}))", LeanType.bool)
          end
        end

        if recv && recv.type.assoc_list?
          key_t = recv.type.inner.not_nil!
          val_t = recv.type.val_type.not_nil!
          if expr.args.empty?
            case name
            when "size"
              return LoweredExpr.new("(BitVec.ofNat 32 #{recv.code}.length)", LeanType.bitvec(32, true))
            when "empty?"
              return LoweredExpr.new("(#{recv.code}.isEmpty)", LeanType.bool)
            when "keys"
              return LoweredExpr.new("(#{recv.code}.map Prod.fst)", LeanType.list(key_t))
            when "values"
              return LoweredExpr.new("(#{recv.code}.map Prod.snd)", LeanType.list(val_t))
            end
          elsif expr.args.size == 1
            arg = lower_expr(expr.args[0], env, key_t)
            case name
            when "has_key?"
              return LoweredExpr.new("(#{recv.code}.any (fun p => p.1 == #{arg.code}))", LeanType.bool)
            when "[]?"
              return LoweredExpr.new("((#{recv.code}.find? (fun p => p.1 == #{arg.code})).map Prod.snd)", LeanType.option(val_t))
            end
          end
        end

        # Built-in zero-arg predicates
        if expr.args.empty? && recv
          if name == "zero?"
            if recv.type.bitvec? || recv.type.lean_int?
              return LoweredExpr.new("(#{recv.code} == 0)", LeanType.bool)
            end
          elsif name == "nil?"
            if recv.type.option?
              return LoweredExpr.new("(#{recv.code}.isNone)", LeanType.bool)
            elsif recv.type.unit?
              return LoweredExpr.new("true", LeanType.bool)
            else
              return LoweredExpr.new("false", LeanType.bool)
            end
          end

          if recv.type.user?
            if recv_info = @emitter.emitted_type(recv.type.crystal_name)
              if recv_info.struct_or_class?
                if field_entry = recv_info.fields[name]?
                  lean_fname, ftype = field_entry
                  return LoweredExpr.new("(#{recv.code}.#{lean_fname})", ftype)
                end
              end
              if recv_info.enum?
                if pred_fn = recv_info.enum_predicates[name]?
                  return LoweredExpr.new("(#{pred_fn} #{recv.code})", LeanType.bool)
                end
              end
            end
          end
        end

        # Calls to other emitted pure functions in the same module
        if recv && recv.type.user?
          if called = try_resolve_module_call(recv.type.crystal_name, name, true, recv, expr.args, env)
            return called
          end
        end

        if expr.target.nil?
          if called = try_resolve_module_call(@owner_name, name, false, nil, expr.args, env)
            return called
          end
        end

        recv_desc = recv ? recv.type.to_lean : "<none>"
        raise SkipError.new("unsupported call '#{name}' on #{recv_desc}")
      end

      private def try_resolve_module_call(
        owner_crystal : String,
        name : String,
        is_inst : Bool,
        recv : LoweredExpr?,
        args : Array(CIR::Expr),
        env : Hash(String, LeanType),
      ) : LoweredExpr?
        ids = @by_owner_and_name[{owner_crystal, name, is_inst}]?
        return nil unless ids && !ids.empty?

        # Match candidates with the right arity
        matching_ids = ids.select do |id|
          cand = @candidates[id]?
          cand && cand.params.size == args.size
        end
        return nil if matching_ids.empty?

        # Prefer already-emitted candidate whose parameter types match lowered args
        lowered_args = args.map { |a| lower_expr(a, env, nil) }

        matching_ids.each do |id|
          info = @emitter.emitted_function(id)
          next unless info
          next unless info.param_types.size == lowered_args.size
          coerced = [] of String
          ok = true
          info.param_types.each_with_index do |pt, i|
            arg = lowered_args[i]
            if arg.type.same_type?(pt)
              coerced << arg.code
            elsif arg.literal_int? && (pt.bitvec? || pt.lean_int?)
              coerced << @emitter.emit_int_literal(arg.lit_int_value.not_nil!, pt)
            elsif pt.option? && arg.type.unit? && (arg.code == "()" || arg.code == "none")
              coerced << "none"
            elsif pt.option? && arg.type.same_type?(pt.inner.not_nil!)
              coerced << "(some #{arg.code})"
            else
              ok = false
              break
            end
          end
          next unless ok

          call_parts = [info.lean_name]
          call_parts << recv.code if is_inst && recv
          call_parts.concat(coerced)
          return LoweredExpr.new("(#{call_parts.join(" ")})", info.ret_type)
        end

        # If matching candidate exists in module but wasn't emitted, report that clearly
        skipped_id = matching_ids.first
        raise SkipError.new("calls skipped function #{skipped_id}")
      end

      private def unify_branch_results(cond_code : String, t_res : LoweredExpr, e_res : LoweredExpr) : LoweredExpr
        t_code = t_res.code
        e_code = e_res.code
        res_type : LeanType? = nil

        if t_res.type.same_type?(e_res.type)
          res_type = t_res.type.lean_int? ? LeanType.lean_int : t_res.type
        elsif t_res.type.lean_int? && e_res.literal_int?
          e_code = @emitter.emit_int_literal(e_res.lit_int_value.not_nil!, LeanType.lean_int)
          res_type = LeanType.lean_int
        elsif e_res.type.lean_int? && t_res.literal_int?
          t_code = @emitter.emit_int_literal(t_res.lit_int_value.not_nil!, LeanType.lean_int)
          res_type = LeanType.lean_int
        elsif t_res.type.bitvec? && e_res.literal_int?
          e_code = @emitter.emit_int_literal(e_res.lit_int_value.not_nil!, t_res.type)
          res_type = t_res.type
        elsif e_res.type.bitvec? && t_res.literal_int?
          t_code = @emitter.emit_int_literal(t_res.lit_int_value.not_nil!, e_res.type)
          res_type = e_res.type
        elsif t_res.type.option? && e_res.type.unit? && (e_res.code == "()" || e_res.code == "none")
          e_code = "none"
          res_type = t_res.type
        elsif e_res.type.option? && t_res.type.unit? && (t_res.code == "()" || t_res.code == "none")
          t_code = "none"
          res_type = e_res.type
        elsif t_res.type.option? && t_res.type.inner.not_nil!.same_type?(e_res.type)
          e_code = "some (#{e_code})"
          res_type = t_res.type
        elsif e_res.type.option? && e_res.type.inner.not_nil!.same_type?(t_res.type)
          t_code = "some (#{t_code})"
          res_type = e_res.type
        end

        unless res_type
          raise SkipError.new("incompatible branch types #{t_res.type.to_lean} and #{e_res.type.to_lean}")
        end

        t_indented = t_code.lines.map { |l| l.empty? ? l : "  #{l}" }.join("\n")
        e_indented = e_code.lines.map { |l| l.empty? ? l : "  #{l}" }.join("\n")
        code = "if #{cond_code} then\n#{t_indented}\nelse\n#{e_indented}"
        LoweredExpr.new(code, res_type)
      end
    end
  end
end
