require "big"
require "json"
require "./value_lowering"

module CrystalVerifier::Backend
  struct DecodedBinding
    include JSON::Serializable

    property name : String
    property crystal_type : String
    property raw_bv : String
    property crystal_literal : String
    property label : String?

    def initialize(
      @name : String,
      @crystal_type : String,
      @raw_bv : String,
      @crystal_literal : String,
      @label : String? = nil,
    )
    end

    def to_display : String
      if lbl = @label
        "#{@name} = #{@crystal_literal} (#{lbl})"
      else
        "#{@name} = #{@crystal_literal}"
      end
    end
  end

  # Decodes Lean 4 `bv_decide` counterexample strings into exact Crystal literals
  # with boundary annotations (e.g. `Int64::MAX`, `Int32::MIN`, `UInt16::MAX`).
  module CounterexampleDecoder
    BV_HEX_RE = /\A0x([0-9a-fA-F]+)#(\d+)\z/
    BV_DEC_RE = /\A(\d+)#(\d+)\z/

    TYPE_SUFFIX = {
      "Int8"    => "_i8",
      "Int16"   => "_i16",
      "Int32"   => "_i32",
      "Int64"   => "_i64",
      "Int128"  => "_i128",
      "UInt8"   => "_u8",
      "UInt16"  => "_u16",
      "UInt32"  => "_u32",
      "UInt64"  => "_u64",
      "UInt128" => "_u128",
    }

    OF_BOOL_IS_SOME_RE = /\ABitVec\.ofBool\s+([A-Za-z0-9_']+)\.isSome\z/
    OF_BOOL_IS_LEFT_RE = /\ABitVec\.ofBool\s+([A-Za-z0-9_']+)\.isLeft\z/

    def self.decode(
      raw_counterexample : String?,
      param_types : Hash(String, Tuple(String, String)) = {} of String => Tuple(String, String),
    ) : Array(DecodedBinding)
      return [] of DecodedBinding unless raw = raw_counterexample
      bindings = [] of DecodedBinding

      raw.split(',').each do |part|
        entry = part.strip
        next if entry.empty?
        eq_idx = entry.index('=')
        next unless eq_idx
        ident = entry[0...eq_idx].strip
        raw_val = entry[(eq_idx + 1)..].strip
        next if ident.empty? || raw_val.empty?

        if m = OF_BOOL_IS_SOME_RE.match(ident)
          vname = m[1]
          crystal_name, crystal_type = param_types[vname]? || {vname, "Nilable"}
          is_zero = raw_val.starts_with?("0x0#") || raw_val.starts_with?("0#")
          bindings << DecodedBinding.new(
            name: crystal_name,
            crystal_type: crystal_type,
            raw_bv: raw_val,
            crystal_literal: is_zero ? "nil" : "non-nil",
            label: is_zero ? "nil" : "non-nil",
          )
          next
        elsif m = OF_BOOL_IS_LEFT_RE.match(ident)
          vname = m[1]
          crystal_name, crystal_type = param_types[vname]? || {vname, "Union"}
          is_zero = raw_val.starts_with?("0x0#") || raw_val.starts_with?("0#")
          bindings << DecodedBinding.new(
            name: crystal_name,
            crystal_type: crystal_type,
            raw_bv: raw_val,
            crystal_literal: is_zero ? "other_union_branch" : "expected_branch",
            label: is_zero ? "wrong union variant" : nil,
          )
          next
        end

        next if ident.includes?(' ') || ident.includes?('\n') || ident.includes?('\t')

        crystal_name, crystal_type = param_types[ident]? || {ident, infer_type_from_bv(raw_val)}
        literal, label = decode_value(raw_val, crystal_type)
        bindings << DecodedBinding.new(
          name: crystal_name,
          crystal_type: crystal_type,
          raw_bv: raw_val,
          crystal_literal: literal,
          label: label,
        )
      end
      bindings
    end

    def self.decode_value(raw_val : String, crystal_type : String) : Tuple(String, String?)
      if raw_val == "none"
        return {"nil", nil}
      elsif raw_val.starts_with?("some ")
        return {"non-nil", nil}
      end

      if m = BV_HEX_RE.match(raw_val)
        unsigned_val = m[1].to_big_i(16)
        width = m[2].to_i
        return format_bitvec(unsigned_val, width, crystal_type)
      elsif m = BV_DEC_RE.match(raw_val)
        unsigned_val = m[1].to_big_i(10)
        width = m[2].to_i
        return format_bitvec(unsigned_val, width, crystal_type)
      end

      {raw_val, nil}
    end

    def self.hint_for_op(op : String) : String
      case op
      when "AddChecked"
        "guard upper/lower bounds or widen operand (.to_i64) before '+'"
      when "SubChecked"
        "guard lhs >= rhs (unsigned) or bounds (signed) before '-'"
      when "MulChecked"
        "widen to Int64 (.to_i64) or guard upper bound before '*'"
      when "NegChecked"
        "guard value != Int::MIN before unary '-'"
      when "FloorDiv", "TruncDiv"
        "guard divisor != 0 (and avoid Int::MIN // -1) before division"
      when "FloorMod", "TruncMod"
        "guard divisor != 0 before modulo"
      when "SliceIndexChecked"
        "guard 0 <= idx && idx < slice.size before indexing"
      when "ArrayIndexSignedChecked"
        "guard -arr.size <= idx && idx < arr.size before indexing"
      when "IntCastChecked"
        "validate range or use safe checked cast (e.g. to_u16? / to_i32?)"
      when "NotNilChecked"
        "check for nil (if/try) instead of calling .not_nil!"
      when "UnionDowncastChecked"
        "use .as?(T) or guard with .is_a?(T) instead of .as(T)"
      else
        "add a precondition guard or runtime validation"
      end
    end

    private def self.infer_type_from_bv(raw_val : String) : String
      if m = (BV_HEX_RE.match(raw_val) || BV_DEC_RE.match(raw_val))
        return "Int#{m[2]}"
      elsif raw_val == "none" || raw_val.starts_with?("some ")
        return "Nilable"
      end
      "Unknown"
    end

    private def self.format_bitvec(unsigned_val : BigInt, width : Int32, crystal_type : String) : Tuple(String, String?)
      info = ValueLowering::INT_WIDTHS[crystal_type]?
      signed = info ? info[1] : true
      eff_w = info ? info[0] : width
      if eff_w <= 1
        return {unsigned_val == 0 ? "false" : "true", nil}
      end
      suffix = TYPE_SUFFIX[crystal_type]? || (signed ? "_i#{eff_w}" : "_u#{eff_w}")

      modulus = BigInt.new(1) << eff_w
      val = unsigned_val % modulus

      if signed
        sign_bit = BigInt.new(1) << (eff_w - 1)
        signed_val = val >= sign_bit ? val - modulus : val
        min_v = -sign_bit
        max_v = sign_bit - 1
        label = if signed_val == min_v
                  "Int#{eff_w}::MIN"
                elsif signed_val == max_v
                  "Int#{eff_w}::MAX"
                end
        {"#{signed_val}#{suffix}", label}
      else
        max_u = modulus - 1
        label = val == max_u ? "UInt#{eff_w}::MAX" : nil
        {"#{val}#{suffix}", label}
      end
    end
  end
end
