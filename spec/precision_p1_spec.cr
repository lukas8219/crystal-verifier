require "./spec_helper"
require "../src/analysis/immutability_analyzer"

alias IA = CrystalVerifier::Analysis::ImmutabilityAnalyzer

private def p1_sp(line : Int32, file : String = "app.cr", col : Int32 = 1) : CIR::Span
  CIR::Span.new(file, line, col)
end

private def p1_module(
  types : Array(CIR::TypeDef) = [] of CIR::TypeDef,
  functions : Array(CIR::Function) = [] of CIR::Function,
) : CIR::Module
  CIR::Module.new(
    entrypoint: "app.cr",
    drift_hash: "0" * 64,
    types: types,
    functions: functions,
  )
end

private def p1_fn(
  owner : String,
  name : String,
  body : Array(CIR::Stmt),
  params : Array(CIR::Param) = [] of CIR::Param,
  return_type : String = "Nil",
  calls : Array(String) = [] of String,
  line : Int32 = 1,
) : CIR::Function
  id = owner.empty? ? name : "#{owner}##{name}"
  CIR::Function.new(
    id: id,
    owner: owner,
    name: name,
    params: params,
    return_type: return_type,
    effects: [] of CIR::Effect,
    body: body,
    span: p1_sp(line),
    calls: calls,
  )
end

private def p1_ivar(name : String, type_name : String = "Unknown", line : Int32 = 1) : CIR::Expr
  CIR::Expr.new(kind: "ivar", type_name: type_name, name: name, span: p1_sp(line))
end

private def p1_var(name : String, type_name : String = "Unknown", line : Int32 = 1) : CIR::Expr
  CIR::Expr.new(kind: "var", type_name: type_name, name: name, span: p1_sp(line))
end

private def p1_call(
  name : String,
  target : CIR::Expr? = nil,
  args : Array(CIR::Expr) = [] of CIR::Expr,
  type_name : String = "Unknown",
  inlined_block : Array(CIR::Stmt)? = nil,
  line : Int32 = 1,
) : CIR::Expr
  CIR::Expr.new(
    kind: "call",
    type_name: type_name,
    name: name,
    target: target,
    args: args,
    inlined_block: inlined_block,
    span: p1_sp(line),
  )
end

describe CrystalVerifier::Analysis::ImmutabilityAnalyzer do
  describe "effectively_immutable_ivars" do
    it "marks fields written only in initialize as effectively immutable" do
      td = CIR::TypeDef.new(
        name: "Config",
        kind: CIR::TypeKind::Class,
        span: p1_sp(1),
        fields: [
          CIR::Field.new("@timeout", "Time::Span"),
          CIR::Field.new("name", "String"),
        ],
      )
      init = p1_fn("Config", "initialize", [
        CIR::Stmt.new(kind: "assign", target: "@timeout", expr: p1_var("t", "Time::Span"), span: p1_sp(2)),
        CIR::Stmt.new(kind: "assign", target: "@name", expr: p1_var("n", "String"), span: p1_sp(3)),
      ])
      reader = p1_fn("Config", "timeout", [
        CIR::Stmt.new(kind: "expr", expr: p1_ivar("@timeout", "Time::Span"), span: p1_sp(6)),
      ], return_type: "Time::Span")

      res = IA.new(p1_module([td], [init, reader])).analyze
      res.effectively_immutable?("Config", "@timeout").should be_true
      res.effectively_immutable?("Config", "timeout").should be_true
      res.effectively_immutable?("Config", "@name").should be_true
      res.effectively_immutable_ivars.should contain("Config#@timeout")
      res.effectively_immutable_ivars.should contain("Config#@name")
    end

    it "marks fields written in non-initialize methods via assign or ivar_assign as mutable" do
      td = CIR::TypeDef.new(
        name: "Worker",
        kind: CIR::TypeKind::Class,
        span: p1_sp(1),
        fields: [
          CIR::Field.new("@a", "Time::Span"),
          CIR::Field.new("@b", "Int64"),
          CIR::Field.new("@c", "Time::Span"),
          CIR::Field.new("@d", "Time::Span"),
        ],
      )
      init = p1_fn("Worker", "initialize", [
        CIR::Stmt.new(kind: "assign", target: "@a", expr: p1_var("x", "Time::Span"), span: p1_sp(2)),
        CIR::Stmt.new(kind: "assign", target: "@b", expr: p1_var("y", "Int64"), span: p1_sp(3)),
        CIR::Stmt.new(kind: "assign", target: "@c", expr: p1_var("z", "Time::Span"), span: p1_sp(4)),
        CIR::Stmt.new(kind: "assign", target: "@d", expr: p1_var("w", "Time::Span"), span: p1_sp(5)),
      ])
      mutate_assign = p1_fn("Worker", "reset", [
        CIR::Stmt.new(
          kind: "if",
          cond: p1_var("flag", "Bool"),
          body: [
            CIR::Stmt.new(kind: "assign", target: "@a", expr: p1_var("x", "Time::Span"), span: p1_sp(10)),
          ],
          span: p1_sp(9),
        ),
      ])
      mutate_op_assign = p1_fn("Worker", "bump", [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "@lock",
          body: [
            CIR::Stmt.new(
              kind: "expr",
              expr: p1_call(
                "each",
                inlined_block: [
                  CIR::Stmt.new(kind: "ivar_assign", target: "@b", expr: p1_var("n", "Int64"), span: p1_sp(16)),
                ],
              ),
              span: p1_sp(15),
            ),
          ],
          span: p1_sp(14),
        ),
      ])
      setter = p1_fn("Worker", "c=", [
        CIR::Stmt.new(kind: "assign", target: "@c", expr: p1_var("v", "Time::Span"), span: p1_sp(20)),
      ])
      cvar_write = p1_fn("Worker", "touch_cvar", [
        CIR::Stmt.new(kind: "assign", target: "@@d", expr: p1_var("v", "Time::Span"), span: p1_sp(24)),
      ])

      res = IA.new(p1_module([td], [init, mutate_assign, mutate_op_assign, setter, cvar_write])).analyze
      res.effectively_immutable?("Worker", "@a").should be_false
      res.effectively_immutable?("Worker", "@b").should be_false
      res.effectively_immutable?("Worker", "@c").should be_false
      res.effectively_immutable?("Worker", "@d").should be_true
    end

    it "disqualifies types with spawn or channel_send in any initialize" do
      td_spawn_stmt = CIR::TypeDef.new(
        name: "SpawnerStmt",
        kind: CIR::TypeKind::Class,
        span: p1_sp(1),
        fields: [CIR::Field.new("@t", "Time::Span")],
      )
      init_spawn_stmt = p1_fn("SpawnerStmt", "initialize", [
        CIR::Stmt.new(kind: "assign", target: "@t", expr: p1_var("t", "Time::Span"), span: p1_sp(2)),
        CIR::Stmt.new(kind: "spawn", body: [] of CIR::Stmt, span: p1_sp(3)),
      ])

      td_spawn_call = CIR::TypeDef.new(
        name: "SpawnerCall",
        kind: CIR::TypeKind::Class,
        span: p1_sp(10),
        fields: [CIR::Field.new("@t", "Time::Span")],
      )
      init_spawn_call = p1_fn("SpawnerCall", "initialize", [
        CIR::Stmt.new(kind: "assign", target: "@t", expr: p1_var("t", "Time::Span"), span: p1_sp(11)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("spawn", line: 12), span: p1_sp(12)),
      ])

      td_ch_stmt = CIR::TypeDef.new(
        name: "SenderStmt",
        kind: CIR::TypeKind::Class,
        span: p1_sp(20),
        fields: [CIR::Field.new("@t", "Time::Span")],
      )
      init_ch_stmt = p1_fn("SenderStmt", "initialize", [
        CIR::Stmt.new(kind: "channel_send", expr: p1_ivar("@t", "Time::Span"), span: p1_sp(21)),
      ])

      td_ch_call = CIR::TypeDef.new(
        name: "SenderCall",
        kind: CIR::TypeKind::Class,
        span: p1_sp(30),
        fields: [CIR::Field.new("@t", "Time::Span")],
      )
      init_ch_call = p1_fn(
        "SenderCall",
        "initialize",
        [
          CIR::Stmt.new(
            kind: "expr",
            expr: p1_call("send", target: p1_var("ch"), args: [p1_ivar("@t")]),
            span: p1_sp(31),
          ),
        ],
        params: [CIR::Param.new("ch", "Channel(Time::Span)")],
      )

      res = IA.new(p1_module(
        [td_spawn_stmt, td_spawn_call, td_ch_stmt, td_ch_call],
        [init_spawn_stmt, init_spawn_call, init_ch_stmt, init_ch_call],
      )).analyze

      res.effectively_immutable?("SpawnerStmt", "@t").should be_false
      res.effectively_immutable?("SpawnerCall", "@t").should be_false
      res.effectively_immutable?("SenderStmt", "@t").should be_false
      res.effectively_immutable?("SenderCall", "@t").should be_false
    end

    it "disqualifies types without an initialize method" do
      td = CIR::TypeDef.new(
        name: "Server",
        kind: CIR::TypeKind::Class,
        span: p1_sp(1),
        fields: [
          CIR::Field.new("@deadline", "Time::Span"),
          CIR::Field.new("@map", "Hash(String, Int32)"),
        ],
      )
      reader = p1_fn("Server", "deadline", [
        CIR::Stmt.new(kind: "expr", expr: p1_ivar("@deadline", "Time::Span"), span: p1_sp(4)),
      ])

      res = IA.new(p1_module([td], [reader])).analyze
      res.effectively_immutable?("Server", "@deadline").should be_false
      res.readonly_collection?("Server", "@map").should be_false
    end

    it "marks read-only fields on structs with initialize as effectively immutable" do
      td = CIR::TypeDef.new(
        name: "Point",
        kind: CIR::TypeKind::Struct,
        span: p1_sp(1),
        fields: [
          CIR::Field.new("@x", "Int64"),
          CIR::Field.new("@y", "Int64"),
          CIR::Field.new("@label", "String"),
        ],
      )
      init = p1_fn("Point", "initialize", [
        CIR::Stmt.new(kind: "assign", target: "@x", expr: p1_var("x", "Int64"), span: p1_sp(2)),
        CIR::Stmt.new(kind: "assign", target: "@y", expr: p1_var("y", "Int64"), span: p1_sp(3)),
        CIR::Stmt.new(kind: "assign", target: "@label", expr: p1_var("label", "String"), span: p1_sp(4)),
      ])
      shift = p1_fn("Point", "shift_x", [
        CIR::Stmt.new(kind: "assign", target: "@x", expr: p1_var("nx", "Int64"), span: p1_sp(8)),
      ])

      res = IA.new(p1_module([td], [init, shift])).analyze
      res.effectively_immutable?("Point", "@x").should be_false
      res.effectively_immutable?("Point", "@y").should be_true
      res.effectively_immutable?("Point", "@label").should be_true
    end
  end

  describe "readonly_collections" do
    it "marks collections populated in initialize and only read afterward as read-only" do
      td = CIR::TypeDef.new(
        name: "Registry",
        kind: CIR::TypeKind::Class,
        span: p1_sp(1),
        fields: [
          CIR::Field.new("@routes", "Hash(String, Int32)"),
          CIR::Field.new("@queue", "Deque(String)"),
          CIR::Field.new("@tags", "Set(String)?"),
        ],
      )
      init = p1_fn("Registry", "initialize", [
        CIR::Stmt.new(kind: "expr", expr: p1_call("[]=", target: p1_ivar("@routes", "Hash(String, Int32)")), span: p1_sp(2)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("push", target: p1_ivar("@queue", "Deque(String)")), span: p1_sp(3)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("add", target: p1_ivar("@tags", "Set(String)?")), span: p1_sp(4)),
      ])
      reads = p1_fn("Registry", "lookup", [
        CIR::Stmt.new(kind: "expr", expr: p1_call("[]?", target: p1_ivar("@routes", "Hash(String, Int32)")), span: p1_sp(8)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("each", target: p1_ivar("@queue", "Deque(String)")), span: p1_sp(9)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("size", target: p1_ivar("@routes", "Hash(String, Int32)")), span: p1_sp(10)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("empty?", target: p1_ivar("@tags", "Set(String)?")), span: p1_sp(11)),
      ])
      derived_copy = p1_fn("Registry", "keys_copy", [
        CIR::Stmt.new(
          kind: "assign",
          target: "ks",
          expr: p1_call("keys", target: p1_ivar("@routes", "Hash(String, Int32)"), type_name: "Array(String)"),
          span: p1_sp(15),
        ),
        CIR::Stmt.new(kind: "expr", expr: p1_call("push", target: p1_var("ks", "Array(String)")), span: p1_sp(16)),
      ])

      res = IA.new(p1_module([td], [init, reads, derived_copy])).analyze
      res.readonly_collection?("Registry", "@routes").should be_true
      res.readonly_collection?("Registry", "@queue").should be_true
      res.readonly_collection?("Registry", "@tags").should be_true
      res.readonly_collections.size.should eq(3)
    end

    it "disqualifies collections mutated directly or via transitive local aliases" do
      td = CIR::TypeDef.new(
        name: "Store",
        kind: CIR::TypeKind::Class,
        span: p1_sp(1),
        fields: [
          CIR::Field.new("@by_set", "Hash(String, Int32)"),
          CIR::Field.new("@by_push", "Deque(Int32)"),
          CIR::Field.new("@by_delete", "Hash(String, Int32)"),
          CIR::Field.new("@by_clear", "Set(String)"),
          CIR::Field.new("@by_shovel", "Deque(Int32)"),
          CIR::Field.new("@by_alias", "Hash(String, Int32)"),
          CIR::Field.new("@by_reassign", "Hash(String, Int32)"),
        ],
      )
      init = p1_fn("Store", "initialize", [] of CIR::Stmt)
      muts = p1_fn("Store", "mutate_all", [
        CIR::Stmt.new(kind: "expr", expr: p1_call("[]=", target: p1_ivar("@by_set")), span: p1_sp(5)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("push", target: p1_ivar("@by_push")), span: p1_sp(6)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("delete", target: p1_ivar("@by_delete")), span: p1_sp(7)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("clear", target: p1_ivar("@by_clear")), span: p1_sp(8)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("<<", target: p1_ivar("@by_shovel")), span: p1_sp(9)),
        CIR::Stmt.new(kind: "assign", target: "a1", expr: p1_ivar("@by_alias"), span: p1_sp(10)),
        CIR::Stmt.new(kind: "assign", target: "a2", expr: p1_var("a1"), span: p1_sp(11)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("[]=", target: p1_var("a2")), span: p1_sp(12)),
        CIR::Stmt.new(kind: "ivar_assign", target: "@by_reassign", expr: p1_var("fresh"), span: p1_sp(13)),
      ])

      res = IA.new(p1_module([td], [init, muts])).analyze
      td.fields.each do |field|
        res.readonly_collection?("Store", field.name).should be_false
      end
    end

    it "disqualifies collections returned by a getter and mutated externally" do
      td = CIR::TypeDef.new(
        name: "Cache",
        kind: CIR::TypeKind::Class,
        span: p1_sp(1),
        fields: [
          CIR::Field.new("@direct", "Hash(String, Int32)"),
          CIR::Field.new("@aliased", "Deque(String)"),
          CIR::Field.new("@safe", "Hash(String, Int32)"),
        ],
      )
      other_td = CIR::TypeDef.new(
        name: "Other",
        kind: CIR::TypeKind::Class,
        span: p1_sp(30),
        fields: [CIR::Field.new("@safe", "Hash(String, Int32)")],
      )
      init = p1_fn("Cache", "initialize", [] of CIR::Stmt)
      getter_direct = p1_fn("Cache", "direct", [
        CIR::Stmt.new(kind: "expr", expr: p1_ivar("@direct", "Hash(String, Int32)"), span: p1_sp(5)),
      ], return_type: "Hash(String, Int32)")
      getter_aliased = p1_fn("Cache", "aliased", [
        CIR::Stmt.new(kind: "assign", target: "tmp", expr: p1_ivar("@aliased", "Deque(String)"), span: p1_sp(8)),
        CIR::Stmt.new(kind: "return", expr: p1_var("tmp", "Deque(String)"), span: p1_sp(9)),
      ], return_type: "Deque(String)")
      getter_safe = p1_fn("Cache", "safe", [
        CIR::Stmt.new(kind: "expr", expr: p1_ivar("@safe", "Hash(String, Int32)"), span: p1_sp(12)),
      ], return_type: "Hash(String, Int32)")

      ext_direct = p1_fn(
        "Caller",
        "tamper_direct",
        [
          CIR::Stmt.new(
            kind: "expr",
            expr: p1_call(
              "[]=",
              target: p1_call("direct", target: p1_var("c", "Cache"), type_name: "Hash(String, Int32)"),
            ),
            span: p1_sp(20),
          ),
        ],
        params: [CIR::Param.new("c", "Cache")],
      )
      ext_aliased = p1_fn(
        "Caller",
        "tamper_aliased",
        [
          CIR::Stmt.new(
            kind: "assign",
            target: "q",
            expr: p1_call("aliased", target: p1_var("c", "Cache"), type_name: "Deque(String)"),
            span: p1_sp(25),
          ),
          CIR::Stmt.new(kind: "expr", expr: p1_call("push", target: p1_var("q", "Deque(String)")), span: p1_sp(26)),
        ],
        params: [CIR::Param.new("c", "Cache")],
      )
      ext_safe_read = p1_fn(
        "Caller",
        "read_safe",
        [
          CIR::Stmt.new(
            kind: "expr",
            expr: p1_call(
              "[]?",
              target: p1_call("safe", target: p1_var("c", "Cache"), type_name: "Hash(String, Int32)"),
            ),
            span: p1_sp(28),
          ),
        ],
        params: [CIR::Param.new("c", "Cache")],
      )
      unrelated_other_mut = p1_fn(
        "Other",
        "mutate_own",
        [
          CIR::Stmt.new(
            kind: "expr",
            expr: p1_call("[]=", target: p1_call("safe", target: p1_var("o", "Other"))),
            span: p1_sp(35),
          ),
        ],
        params: [CIR::Param.new("o", "Other")],
      )

      res = IA.new(p1_module(
        [td, other_td],
        [init, getter_direct, getter_aliased, getter_safe, ext_direct, ext_aliased, ext_safe_read, unrelated_other_mut],
      )).analyze

      res.readonly_collection?("Cache", "@direct").should be_false
      res.readonly_collection?("Cache", "@aliased").should be_false
      res.readonly_collection?("Cache", "@safe").should be_true
    end

    it "disqualifies collections mutated via CirDumper prim CrystalShl, downcasts, and extra mutators" do
      td = CIR::TypeDef.new(
        name: "PrimStore",
        kind: CIR::TypeKind::Class,
        span: p1_sp(1),
        fields: [
          CIR::Field.new("@shl_deque", "Deque(Int32)"),
          CIR::Field.new("@shl_set", "Set(String)"),
          CIR::Field.new("@cast_hash", "Hash(String, Int32)?"),
          CIR::Field.new("@nil_cast_hash", "Hash(String, Int32)?"),
          CIR::Field.new("@rehashed", "Hash(String, Int32)"),
          CIR::Field.new("@subtracted", "Set(String)"),
          CIR::Field.new("@deleted_at", "Deque(Int32)"),
        ],
      )
      init = p1_fn("PrimStore", "initialize", [] of CIR::Stmt)
      muts = p1_fn("PrimStore", "mutate_prim", [
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "prim",
            type_name: "Deque(Int32)",
            op: CIR::PrimOp::CrystalShl,
            name: "<<",
            args: [p1_ivar("@shl_deque", "Deque(Int32)"), p1_var("v", "Int32")],
            span: p1_sp(5),
          ),
          span: p1_sp(5),
        ),
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "prim",
            type_name: "Set(String)",
            op: CIR::PrimOp::CrystalShl,
            name: "<<",
            args: [p1_ivar("@shl_set", "Set(String)"), p1_var("s", "String")],
            span: p1_sp(6),
          ),
          span: p1_sp(6),
        ),
        CIR::Stmt.new(
          kind: "expr",
          expr: p1_call(
            "[]=",
            target: CIR::Expr.new(
              kind: "prim",
              type_name: "Hash(String, Int32)",
              op: CIR::PrimOp::UnionDowncastChecked,
              name: "as",
              target: p1_ivar("@cast_hash", "Hash(String, Int32)?"),
              span: p1_sp(7),
            ),
            line: 7,
          ),
          span: p1_sp(7),
        ),
        CIR::Stmt.new(
          kind: "assign",
          target: "maybe_h",
          expr: CIR::Expr.new(
            kind: "prim",
            type_name: "Hash(String, Int32)?",
            op: CIR::PrimOp::UnionDowncastNilable,
            name: "as?",
            target: p1_ivar("@nil_cast_hash", "Hash(String, Int32)?"),
            span: p1_sp(8),
          ),
          span: p1_sp(8),
        ),
        CIR::Stmt.new(
          kind: "expr",
          expr: p1_call("update", target: p1_var("maybe_h", "Hash(String, Int32)?"), line: 9),
          span: p1_sp(9),
        ),
        CIR::Stmt.new(kind: "expr", expr: p1_call("rehash", target: p1_ivar("@rehashed"), line: 10), span: p1_sp(10)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("subtract", target: p1_ivar("@subtracted"), line: 11), span: p1_sp(11)),
        CIR::Stmt.new(kind: "expr", expr: p1_call("delete_at", target: p1_ivar("@deleted_at"), line: 12), span: p1_sp(12)),
      ])

      res = IA.new(p1_module([td], [init, muts])).analyze
      td.fields.each do |field|
        res.readonly_collection?("PrimStore", field.name).should be_false
      end
    end
  end
end
