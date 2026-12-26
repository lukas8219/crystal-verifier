require "../cir"

module CrystalVerifier::Backend
  # Maps CIR value types, primitive ops, closed unions, and Comparable types to Lean 4.
  # Never emits automatic LinearOrder / LawfulEqOrd instances for `include Comparable`.
  module ValueLowering
    INT_WIDTHS = {
      "Int8"    => {8, true},
      "Int16"   => {16, true},
      "Int32"   => {32, true},
      "Int64"   => {64, true},
      "Int128"  => {128, true},
      "UInt8"   => {8, false},
      "UInt16"  => {16, false},
      "UInt32"  => {32, false},
      "UInt64"  => {64, false},
      "UInt128" => {128, false},
    }

    def self.lower_type(crystal_type : String) : String
      if info = INT_WIDTHS[crystal_type]?
        return "BitVec #{info[0]}"
      end
      case crystal_type
      when "Bool"    then "Bool"
      when "Nil"     then "Unit"
      when "String"  then "CrystalString"
      when "Bytes"   then "BytesView"
      when "Float64" then "Float"
      else
        if crystal_type.ends_with?(" | Nil)") || crystal_type.starts_with?("(") && crystal_type.includes?(" | Nil")
          inner = crystal_type.strip('(').strip(')').split(" | ").reject { |t| t == "Nil" }
          inner.size == 1 ? "Option (#{lower_type(inner.first)})" : "UnionN"
        else
          sanitize_ident(crystal_type)
        end
      end
    end

    def self.lower_prim_op(op : CIR::PrimOp, receiver_type : String, rhs_type : String? = nil) : String
      width, signed = INT_WIDTHS[receiver_type]? || {32, true}
      case op
      when CIR::PrimOp::AddChecked
        signed ? "CrystalVerifier.addSignedChecked" : "CrystalVerifier.addUnsignedChecked"
      when CIR::PrimOp::SubChecked
        signed ? "CrystalVerifier.subSignedChecked" : "CrystalVerifier.subUnsignedChecked"
      when CIR::PrimOp::MulChecked
        signed ? "CrystalVerifier.mulSignedChecked" : "CrystalVerifier.mulUnsignedChecked"
      when CIR::PrimOp::AddWrap
        "CrystalVerifier.addWrap"
      when CIR::PrimOp::SubWrap
        "CrystalVerifier.subWrap"
      when CIR::PrimOp::MulWrap
        "CrystalVerifier.mulWrap"
      when CIR::PrimOp::FloorDiv
        "CrystalVerifier.floorDivSigned"
      when CIR::PrimOp::FloorMod
        "CrystalVerifier.floorModSigned"
      when CIR::PrimOp::TruncDiv
        "CrystalVerifier.truncDivSigned"
      when CIR::PrimOp::TruncMod
        "CrystalVerifier.truncModSigned"
      when CIR::PrimOp::FloatDiv
        "Float.div"
      when CIR::PrimOp::CrystalShl
        "CrystalVerifier.crystalShlSigned"
      when CIR::PrimOp::CrystalShr
        signed ? "CrystalVerifier.crystalShrSigned" : "CrystalVerifier.crystalShrUnsigned"
      when CIR::PrimOp::IntCastChecked
        signed ? "CrystalVerifier.checkedSigned #{width}" : "CrystalVerifier.checkedUnsigned #{width}"
      when CIR::PrimOp::IntCmpMixed
        "CrystalVerifier.ltSignedUnsigned"
      when CIR::PrimOp::NotNilChecked
        "CrystalVerifier.notNil"
      when CIR::PrimOp::UnionTagCheck
        "CrystalVerifier.Union2.isLeft"
      when CIR::PrimOp::UnionDowncastChecked
        "CrystalVerifier.Union2.asLeft"
      when CIR::PrimOp::UnionDowncastNilable
        "CrystalVerifier.Union2.asLeft?"
      when CIR::PrimOp::RawSpaceship
        "CrystalVerifier.rawSpaceshipInt"
      else
        op.to_s
      end
    end

    LEAN_KEYWORDS = Set{
      "type", "def", "theorem", "structure", "inductive", "where", "match",
      "with", "if", "then", "else", "do", "let", "in", "fun", "by", "end",
      "namespace", "open", "import", "instance", "class", "prec", "private",
      "protected", "partial", "noncomputable", "unsafe", "axiom", "opaque",
      "abbrev", "example", "deriving", "for", "return", "mut", "variable",
      "section", "attribute", "syntax", "macro", "elab", "set_option",
      "universe", "extends", "from", "have", "show", "calc", "exists",
      "forall", "true", "false", "rec", "as", "at", "of", "to", "using",
      "renaming", "hiding", "only", "export", "scoped", "local",
      "prefix", "infix", "infixl", "infixr", "postfix", "notation", "lemma",
      "Type", "Prop", "Sort", "try", "catch", "finally", "break", "continue",
      "unless", "mutual", "termination_by", "decreasing_by",
    }

    def self.decidable_primitive_type?(crystal_type : String) : Bool
      t = crystal_type.strip
      return false if t.empty? || t == "Unknown"
      return true if INT_WIDTHS.has_key?(t)
      return true if t.in?("Bool", "Nil", "String", "Bytes")
      if t.ends_with?('?')
        return decidable_primitive_type?(t[0...-1])
      end
      if t.starts_with?('(') && t.ends_with?(')') && t.includes?(" | Nil")
        inner = t[1...-1].split(" | ").map(&.strip).reject { |m| m == "Nil" }
        return inner.size == 1 && decidable_primitive_type?(inner.first)
      end
      false
    end

    def self.typedef_lean_safe?(td : CIR::TypeDef) : Bool
      case td.kind
      when CIR::TypeKind::Struct, CIR::TypeKind::Class
        td.fields.all? { |f| decidable_primitive_type?(f.type_name) }
      when CIR::TypeKind::Enum
        td.is_flags || (!td.fields.empty? && td.fields.all? { |f| !f.name.strip.empty? })
      when CIR::TypeKind::Union
        !td.variants.empty? && td.variants.all? { |v| decidable_primitive_type?(v) }
      else
        true
      end
    end

    def self.lower_typedef(td : CIR::TypeDef) : String
      name = escape_lean_ident(td.name)
      deriving_clause = typedef_lean_safe?(td) ? "\n  deriving DecidableEq, Repr" : ""
      case td.kind
      when CIR::TypeKind::Struct, CIR::TypeKind::Class
        fields = td.fields.map { |f| "  #{escape_lean_ident(f.name.lstrip('@'))} : #{lower_type(f.type_name)}" }.join("\n")
        # Rule #5: NEVER emit LinearOrder / LawfulEqOrd automatically for `include Comparable`
        note = td.includes_comparable ? "/-- Comparable lowered as raw `<=>` only; total order requires an explicit proof. -/\n" : ""
        "#{note}structure #{name} where\n#{fields}#{deriving_clause}"
      when CIR::TypeKind::Enum
        if td.is_flags
          "abbrev #{name} := CrystalVerifier.Flags 64"
        else
          variants = td.fields.map { |f| "  | #{escape_lean_ident(f.name)}" }.join("\n")
          "inductive #{name} where\n#{variants}#{deriving_clause}"
        end
      when CIR::TypeKind::Union
        if td.variants.size == 2
          "abbrev #{name} := CrystalVerifier.Union2 (#{lower_type(td.variants[0])}) (#{lower_type(td.variants[1])})"
        else
          variants = td.variants.map_with_index { |v, i| "  | v#{i} (x : #{lower_type(v)})" }.join("\n")
          "inductive #{name} where\n#{variants}#{deriving_clause}"
        end
      else
        "-- #{td.kind}: #{name}"
      end
    end

    def self.escape_lean_ident(raw : String) : String
      s = sanitize_ident(raw)
      return "v" if s.empty?
      s = "v_#{s}" if s[0].ascii_number?
      s = "#{s}_" if LEAN_KEYWORDS.includes?(s)
      s
    end

    def self.sanitize_ident(name : String) : String
      name.gsub("::", "_").gsub(/[^A-Za-z0-9_]/, "_")
    end
  end
end
