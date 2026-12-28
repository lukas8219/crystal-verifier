require "json"
require "./effects"

module CIR
  record Span, file : String, line : Int32, column : Int32 do
    include JSON::Serializable

    def self.zero : Span
      Span.new("", 0, 0)
    end

    def to_s(io : IO) : Nil
      io << @file << ':' << @line << ':' << @column
    end
  end

  # Explicit primitive operations with unambiguous Crystal 1.22.3 semantics.
  enum PrimOp
    AddChecked
    SubChecked
    MulChecked
    NegChecked
    AddWrap
    SubWrap
    MulWrap
    FloorDiv
    FloorMod
    TruncDiv
    TruncMod
    FloatDiv
    CrystalShl
    CrystalShr
    IntCastChecked
    IntCmpMixed
    UnionTagCheck
    UnionDowncastChecked
    UnionDowncastNilable
    NotNilChecked
    SliceIndexChecked
    ArrayIndexSignedChecked
    RawSpaceship
    Eq
    Neq
    Lt
    Lte
    Gt
    Gte
    BitAnd
    BitOr
    BitXor
    BitNot
    BoolAnd
    BoolOr
    BoolNot
  end

  enum TypeKind
    Struct
    Class
    Module
    Enum
    Union
    Alias
    Primitive

    def to_json(json : JSON::Builder)
      json.string(to_s.downcase)
    end

    def self.from_json(pull : JSON::PullParser) : TypeKind
      parse(pull.read_string)
    end
  end

  class Field
    include JSON::Serializable

    property name : String
    property type_name : String
    property byte_size : Int32?
    property guarded_by : String?
    property immutable : Bool
    property span : Span?
    property channel_capacity : Int32?

    def initialize(
      @name : String,
      @type_name : String,
      @byte_size : Int32? = nil,
      @guarded_by : String? = nil,
      @immutable : Bool = false,
      @span : Span? = nil,
      @channel_capacity : Int32? = nil,
    )
    end
  end

  class TypeDef
    include JSON::Serializable

    property name : String
    property kind : TypeKind
    property byte_size : Int32?
    property is_flags : Bool
    property immutable : Bool
    property includes_comparable : Bool
    property variants : Array(String)
    property fields : Array(Field)
    @[JSON::Field(emit_null: false)]
    property class_fields : Array(Field)?
    @[JSON::Field(emit_null: false)]
    property parents : Array(String)?
    property invariants : Array(String)
    property annotations : Array(String)
    property span : Span

    def initialize(
      @name : String,
      @kind : TypeKind,
      @span : Span,
      @byte_size : Int32? = nil,
      @is_flags : Bool = false,
      @immutable : Bool = false,
      @includes_comparable : Bool = false,
      @variants : Array(String) = [] of String,
      @fields : Array(Field) = [] of Field,
      @class_fields : Array(Field)? = nil,
      @parents : Array(String)? = nil,
      @invariants : Array(String) = [] of String,
      @annotations : Array(String) = [] of String,
    )
    end
  end

  class Param
    include JSON::Serializable

    property name : String
    property type_name : String
    property copy_on_pass : Bool

    def initialize(
      @name : String,
      @type_name : String,
      @copy_on_pass : Bool = false,
    )
    end
  end

  class Expr
    include JSON::Serializable

    property kind : String
    property type_name : String
    property value : JSON::Any?
    property op : PrimOp?
    property name : String?
    property target : Expr?
    property args : Array(Expr)
    property inlined_block : Array(Stmt)?
    @[JSON::Field(emit_null: false)]
    property block_params : Array(String)?
    property span : Span

    def initialize(
      @kind : String,
      @type_name : String,
      @span : Span,
      @value : JSON::Any? = nil,
      @op : PrimOp? = nil,
      @name : String? = nil,
      @target : Expr? = nil,
      @args : Array(Expr) = [] of Expr,
      @inlined_block : Array(Stmt)? = nil,
      @block_params : Array(String)? = nil,
    )
    end
  end

  class Stmt
    include JSON::Serializable

    property kind : String
    property target : String?
    property lock_name : String?
    property lock_is_reentrant : Bool
    @[JSON::Field(emit_null: false)]
    property lock_mode : String?
    @[JSON::Field(emit_null: false)]
    property execution_context : String?
    @[JSON::Field(emit_null: false)]
    property context_id : String?
    property expr : Expr?
    property cond : Expr?
    property body : Array(Stmt)
    property else_body : Array(Stmt)
    property ensure_body : Array(Stmt)
    property message : String?
    property span : Span

    def initialize(
      @kind : String,
      @span : Span,
      @target : String? = nil,
      @lock_name : String? = nil,
      @lock_is_reentrant : Bool = false,
      @lock_mode : String? = nil,
      @execution_context : String? = nil,
      @context_id : String? = nil,
      @expr : Expr? = nil,
      @cond : Expr? = nil,
      @body : Array(Stmt) = [] of Stmt,
      @else_body : Array(Stmt) = [] of Stmt,
      @ensure_body : Array(Stmt) = [] of Stmt,
      @message : String? = nil,
    )
    end
  end

  class Function
    include JSON::Serializable

    property id : String
    property owner : String
    property name : String
    property params : Array(Param)
    property return_type : String
    property effects : Array(Effect)
    property requires : Array(String)
    property ensures : Array(String)
    property guarded_locks : Array(String)
    property calls : Array(String)
    property body : Array(Stmt)
    property span : Span
    property drift_hash : String?
    @[JSON::Field(emit_null: false)]
    property is_main : Bool?
    @[JSON::Field(emit_null: false)]
    property visibility : String?

    def initialize(
      @id : String,
      @owner : String,
      @name : String,
      @params : Array(Param),
      @return_type : String,
      @effects : Array(Effect),
      @body : Array(Stmt),
      @span : Span,
      @requires : Array(String) = [] of String,
      @ensures : Array(String) = [] of String,
      @guarded_locks : Array(String) = [] of String,
      @calls : Array(String) = [] of String,
      @drift_hash : String? = nil,
      @is_main : Bool? = nil,
      @visibility : String? = nil,
    )
    end
  end

  class Diagnostic
    include JSON::Serializable

    property code : String
    property severity : String
    property message : String
    property span : Span

    def initialize(
      @code : String,
      @severity : String,
      @message : String,
      @span : Span,
    )
    end
  end

  class Module
    include JSON::Serializable

    property version : String
    property entrypoint : String
    property crystal_version : String
    property endianness : String
    property drift_hash : String
    property types : Array(TypeDef)
    property functions : Array(Function)
    property diagnostics : Array(Diagnostic)

    def initialize(
      @entrypoint : String,
      @drift_hash : String,
      @types : Array(TypeDef) = [] of TypeDef,
      @functions : Array(Function) = [] of Function,
      @diagnostics : Array(Diagnostic) = [] of Diagnostic,
      @version : String = "0.1",
      @crystal_version : String = Crystal::VERSION,
      @endianness : String = "little",
    )
    end
  end

  MAX_JSON_NESTING = 8192

  def self.to_json_deep(obj, pretty : Bool = false) : String
    String.build do |io|
      JSON.build(io, indent: pretty ? 2 : nil) do |builder|
        builder.max_nesting = MAX_JSON_NESTING
        obj.to_json(builder)
      end
    end
  end

  def self.from_json_deep(type : T.class, content : String) : T forall T
    parser = JSON::PullParser.new(content)
    parser.max_nesting = MAX_JSON_NESTING
    type.new(parser)
  end
end
