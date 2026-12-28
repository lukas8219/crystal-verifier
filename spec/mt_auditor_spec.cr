require "./spec_helper"
require "../src/analysis/escape_analyzer"
require "../src/analysis/mt_auditor"

alias EA = CrystalVerifier::Analysis::EscapeAnalyzer
alias ES = CrystalVerifier::Analysis::EscapeState
alias MTA = CrystalVerifier::Analysis::MTAuditor

private def sp(file : String, line : Int32, col : Int32 = 1) : CIR::Span
  CIR::Span.new(file, line, col)
end

private def make_module(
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

describe CrystalVerifier::Analysis::MTAuditor do
  describe ".abi_size_of" do
    it "matches Crystal 1.22.3 x86_64 ABI sizes for primitives, nilables, and stdlib structs" do
      MTA.abi_size_of("Nil").should eq(0)
      MTA.abi_size_of("Bool").should eq(1)
      MTA.abi_size_of("Int8").should eq(1)
      MTA.abi_size_of("UInt8").should eq(1)
      MTA.abi_size_of("Int16").should eq(2)
      MTA.abi_size_of("UInt16").should eq(2)
      MTA.abi_size_of("Int32").should eq(4)
      MTA.abi_size_of("UInt32").should eq(4)
      MTA.abi_size_of("Float32").should eq(4)
      MTA.abi_size_of("Char").should eq(4)
      MTA.abi_size_of("Symbol").should eq(4)
      MTA.abi_size_of("Int64").should eq(8)
      MTA.abi_size_of("UInt64").should eq(8)
      MTA.abi_size_of("Float64").should eq(8)
      MTA.abi_size_of("Int128").should eq(16)
      MTA.abi_size_of("UInt128").should eq(16)
      MTA.abi_size_of("String").should eq(8)
      MTA.abi_size_of("Bytes").should eq(16)
      MTA.abi_size_of("Slice(UInt8)").should eq(16)
      MTA.abi_size_of("Time::Span").should eq(16)
      MTA.abi_size_of("Time::Instant").should eq(16)
      MTA.abi_size_of("Time").should eq(24)
      MTA.abi_size_of("UUID").should eq(16)
      MTA.abi_size_of("GC::ProfStats").should eq(96)
    end

    it "computes nilable, union, tuple, named tuple, range, and static array sizes" do
      MTA.abi_size_of("Bool?").should eq(16)
      MTA.abi_size_of("Int8?").should eq(16)
      MTA.abi_size_of("Int32?").should eq(16)
      MTA.abi_size_of("Int64?").should eq(16)
      MTA.abi_size_of("(Int64 | Nil)").should eq(16)
      MTA.abi_size_of("Float64?").should eq(16)
      MTA.abi_size_of("String?").should eq(8)
      MTA.abi_size_of("Bytes?").should eq(24)
      MTA.abi_size_of("Time::Span?").should eq(24)
      MTA.abi_size_of("Time?").should eq(32)
      MTA.abi_size_of("Tuple(Int32, Int32)").should eq(8)
      MTA.abi_size_of("Tuple(Int8, Int64)").should eq(16)
      MTA.abi_size_of("Tuple(Int8, Int16)").should eq(4)
      MTA.abi_size_of("Tuple(Int8, Int16)?").should eq(16)
      MTA.abi_size_of("NamedTuple(a: Int64, b: Int32)").should eq(16)
      MTA.abi_size_of("Int32 | Int64").should eq(16)
      MTA.abi_size_of("Int32 | String").should eq(16)
      MTA.abi_size_of("Int32 | Bool").should eq(16)
      MTA.abi_size_of("Array(Int32) | Hash(String, Int32)").should eq(8)
      MTA.abi_size_of("Range(Int32, Int32)").should eq(12)
      MTA.abi_size_of("Range(Int64, Int64)").should eq(24)
      MTA.abi_size_of("StaticArray(UInt8, 12)").should eq(12)
      MTA.abi_size_of("Tuple").should eq(16)
      MTA.abi_size_of("NamedTuple").should eq(16)
      MTA.abi_size_of("Union").should eq(16)
    end

    it "computes user-defined struct, enum, class, and cyclic struct layouts" do
      types = {
        "SmallPair" => CIR::TypeDef.new(
          name: "SmallPair",
          kind: CIR::TypeKind::Struct,
          span: sp("t.cr", 1),
          fields: [
            CIR::Field.new("a", "Int32"),
            CIR::Field.new("b", "Int32"),
          ],
        ),
        "BigStruct" => CIR::TypeDef.new(
          name: "BigStruct",
          kind: CIR::TypeKind::Struct,
          span: sp("t.cr", 5),
          fields: [
            CIR::Field.new("tag", "UInt8"),
            CIR::Field.new("value", "Int64"),
          ],
        ),
        "MyEnum" => CIR::TypeDef.new(
          name: "MyEnum",
          kind: CIR::TypeKind::Enum,
          span: sp("t.cr", 10),
        ),
        "MyClass" => CIR::TypeDef.new(
          name: "MyClass",
          kind: CIR::TypeKind::Class,
          span: sp("t.cr", 12),
          fields: [
            CIR::Field.new("x", "Int64"),
            CIR::Field.new("y", "Int64"),
          ],
        ),
        "CyclicNode" => CIR::TypeDef.new(
          name: "CyclicNode",
          kind: CIR::TypeKind::Struct,
          span: sp("t.cr", 15),
          fields: [
            CIR::Field.new("self_ref", "CyclicNode"),
            CIR::Field.new("id", "Int32"),
          ],
        ),
      }

      MTA.abi_size_of("SmallPair", types).should eq(8)
      MTA.abi_size_of("BigStruct", types).should eq(16)
      MTA.abi_size_of("MyEnum", types).should eq(4)
      MTA.abi_size_of("MyClass", types).should eq(8)
      MTA.abi_size_of("MyClass?", types).should eq(8)
      MTA.abi_size_of("CyclicNode", types).should eq(16)
    end
  end

  describe EA do
    it "seeds shared roots and propagates reachability interprocedurally via fn.calls and fields" do
      server = CIR::TypeDef.new(
        name: "LavinMQ::Server",
        kind: CIR::TypeKind::Class,
        span: sp("server.cr", 1, 1),
        fields: [CIR::Field.new("@vhost", "LavinMQ::VHost")],
      )
      vhost = CIR::TypeDef.new(
        name: "LavinMQ::VHost",
        kind: CIR::TypeKind::Class,
        span: sp("vhost.cr", 1, 1),
        fields: [CIR::Field.new("@store", "QueueStore")],
      )
      store = CIR::TypeDef.new(
        name: "QueueStore",
        kind: CIR::TypeKind::Class,
        span: sp("store.cr", 1, 1),
        fields: [CIR::Field.new("@count", "Int64")],
      )
      worker = CIR::TypeDef.new(
        name: "Worker",
        kind: CIR::TypeKind::Class,
        span: sp("worker.cr", 1, 1),
        fields: [CIR::Field.new("@stats", "Time::Span")],
      )
      local_parser = CIR::TypeDef.new(
        name: "LocalParser",
        kind: CIR::TypeKind::Class,
        span: sp("parser.cr", 1, 1),
        fields: [CIR::Field.new("@buf", "Bytes")],
      )
      mqtt = CIR::TypeDef.new(
        name: "MQTT::Broker",
        kind: CIR::TypeKind::Class,
        span: sp("mqtt.cr", 1, 1),
      )
      defs = CIR::TypeDef.new(
        name: "DefinitionsStore",
        kind: CIR::TypeKind::Class,
        span: sp("defs.cr", 1, 1),
      )

      fn_dispatch = CIR::Function.new(
        id: "LavinMQ::Server#dispatch",
        owner: "LavinMQ::Server",
        name: "dispatch",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        calls: ["Worker#process"],
        body: [] of CIR::Stmt,
        span: sp("server.cr", 10, 3),
      )
      fn_worker = CIR::Function.new(
        id: "Worker#process",
        owner: "Worker",
        name: "process",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::LocalMut],
        calls: [] of String,
        body: [] of CIR::Stmt,
        span: sp("worker.cr", 5, 3),
      )
      fn_local = CIR::Function.new(
        id: "LocalParser#parse",
        owner: "LocalParser",
        name: "parse",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::LocalMut],
        calls: [] of String,
        body: [] of CIR::Stmt,
        span: sp("parser.cr", 4, 3),
      )

      res = EA.new(make_module([server, vhost, store, worker, local_parser, mqtt, defs], [fn_dispatch, fn_worker, fn_local])).analyze

      res.type_state("LavinMQ::Server").should eq(ES::Shared)
      res.type_state("LavinMQ::VHost").should eq(ES::Shared)
      res.type_state("MQTT::Broker").should eq(ES::Shared)
      res.type_state("DefinitionsStore").should eq(ES::Shared)
      res.type_state("QueueStore").should eq(ES::Shared)
      res.ivar_state("QueueStore", "@count").should eq(ES::Shared)
      res.call_state("Worker#process").should eq(ES::Shared)
      res.type_state("Worker").should eq(ES::Shared)
      res.ivar_state("Worker", "@stats").should eq(ES::Shared)

      res.type_state("LocalParser").should eq(ES::FiberLocal)
      res.ivar_state("LocalParser", "@buf").should eq(ES::FiberLocal)
      res.call_state("LocalParser#parse").should eq(ES::FiberLocal)
    end

    it "seeds escape roots from Fiber::ExecutionContext, class vars, and globals" do
      exec_fn = CIR::Function.new(
        id: "Runner#start",
        owner: "Runner",
        name: "start",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::CanYield],
        body: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Fiber",
              name: "spawn",
              target: CIR::Expr.new(kind: "var", type_name: "Fiber::ExecutionContext::MultiThreaded", name: "ctx", span: sp("r.cr", 3, 5)),
              args: [] of CIR::Expr,
              span: sp("r.cr", 3, 5),
            ),
            span: sp("r.cr", 3, 5),
          ),
        ],
        span: sp("r.cr", 2, 3),
      )
      cvar_fn = CIR::Function.new(
        id: "Config#set",
        owner: "Config",
        name: "set",
        params: [CIR::Param.new("cfg", "Cfg")],
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "assign",
            target: "@@global_cfg",
            expr: CIR::Expr.new(kind: "var", type_name: "Cfg", name: "cfg", span: sp("c.cr", 4, 19)),
            span: sp("c.cr", 4, 5),
          ),
        ],
        span: sp("c.cr", 3, 3),
      )
      glob_fn = CIR::Function.new(
        id: "GlobalHolder#store",
        owner: "GlobalHolder",
        name: "store",
        params: [CIR::Param.new("s", "GlobalState")],
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "assign",
            target: "$state",
            expr: CIR::Expr.new(kind: "var", type_name: "GlobalState", name: "s", span: sp("g.cr", 4, 14)),
            span: sp("g.cr", 4, 5),
          ),
        ],
        span: sp("g.cr", 3, 3),
      )

      cfg_td = CIR::TypeDef.new("Cfg", CIR::TypeKind::Class, sp("c.cr", 1))
      gs_td = CIR::TypeDef.new("GlobalState", CIR::TypeKind::Class, sp("g.cr", 1))
      res = EA.new(make_module([cfg_td, gs_td], [exec_fn, cvar_fn, glob_fn])).analyze

      res.call_state("Runner#start").should eq(ES::Shared)
      res.call_state("Config#set").should eq(ES::Shared)
      res.type_state("Cfg").should eq(ES::Shared)
      res.call_state("GlobalHolder#store").should eq(ES::Shared)
      res.type_state("GlobalState").should eq(ES::Shared)
    end
  end

  describe "MT000_CHANNEL_ALIAS_AFTER_SEND" do
    it "flags unsynchronized aliasing after Channel#send of a mutable non-@[Immutable] value" do
      payload_td = CIR::TypeDef.new(
        name: "MutableMsg",
        kind: CIR::TypeKind::Class,
        span: sp("msg.cr", 1, 1),
        immutable: false,
        fields: [CIR::Field.new("@data", "String")],
      )
      fn = CIR::Function.new(
        id: "Producer#run",
        owner: "Producer",
        name: "run",
        params: [
          CIR::Param.new("ch", "Channel(MutableMsg)"),
          CIR::Param.new("msg", "MutableMsg"),
        ],
        return_type: "Nil",
        effects: [CIR::Effect::CanYield],
        body: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "send",
              target: CIR::Expr.new(kind: "var", type_name: "Channel(MutableMsg)", name: "ch", span: sp("prod.cr", 10, 5)),
              args: [CIR::Expr.new(kind: "var", type_name: "MutableMsg", name: "msg", span: sp("prod.cr", 10, 13))],
              span: sp("prod.cr", 10, 5),
            ),
            span: sp("prod.cr", 10, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "mutate",
              target: CIR::Expr.new(kind: "var", type_name: "MutableMsg", name: "msg", span: sp("prod.cr", 11, 5)),
              span: sp("prod.cr", 11, 5),
            ),
            span: sp("prod.cr", 11, 5),
          ),
        ],
        span: sp("prod.cr", 8, 3),
      )

      diags = MTA.new(make_module([payload_td], [fn])).audit
      mt000 = diags.select { |d| d.code == MTA::CODE_ALIAS_AFTER_SEND }
      mt000.size.should eq(1)
      mt000.first.span.to_s.should eq("prod.cr:11:5")
      mt000.first.message.should contain("msg")
    end

    it "flags unsynchronized aliasing after spawn capture of a mutable buffer" do
      fn = CIR::Function.new(
        id: "Streamer#pump",
        owner: "Streamer",
        name: "pump",
        params: [CIR::Param.new("buf", "Bytes")],
        return_type: "Nil",
        effects: [CIR::Effect::CanYield],
        body: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Fiber",
              name: "spawn",
              inlined_block: [
                CIR::Stmt.new(
                  kind: "expr",
                  expr: CIR::Expr.new(
                    kind: "call",
                    type_name: "Int32",
                    name: "size",
                    target: CIR::Expr.new(kind: "var", type_name: "Bytes", name: "buf", span: sp("stream.cr", 6, 7)),
                    span: sp("stream.cr", 6, 7),
                  ),
                  span: sp("stream.cr", 6, 7),
                ),
              ],
              span: sp("stream.cr", 5, 5),
            ),
            span: sp("stream.cr", 5, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "UInt8",
              name: "[]=",
              target: CIR::Expr.new(kind: "var", type_name: "Bytes", name: "buf", span: sp("stream.cr", 8, 5)),
              args: [
                CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new("0"), span: sp("stream.cr", 8, 9)),
                CIR::Expr.new(kind: "lit_int", type_name: "UInt8", value: JSON::Any.new("1"), span: sp("stream.cr", 8, 14)),
              ],
              span: sp("stream.cr", 8, 5),
            ),
            span: sp("stream.cr", 8, 5),
          ),
        ],
        span: sp("stream.cr", 4, 3),
      )

      diags = MTA.new(make_module([] of CIR::TypeDef, [fn])).audit
      mt000 = diags.select { |d| d.code == MTA::CODE_ALIAS_AFTER_SEND }
      mt000.size.should eq(1)
      mt000.first.span.to_s.should eq("stream.cr:8:5")
    end

    it "allows aliasing after Channel#send for @[Immutable] types, primitives, reassignment, and synchronized access" do
      imm_td = CIR::TypeDef.new(
        name: "ImmutableEvent",
        kind: CIR::TypeKind::Struct,
        span: sp("ev.cr", 1, 1),
        immutable: true,
        annotations: ["Immutable"],
        fields: [CIR::Field.new("@id", "Int64", immutable: true)],
      )
      mut_td = CIR::TypeDef.new(
        name: "MutableMsg",
        kind: CIR::TypeKind::Class,
        span: sp("ev.cr", 6, 1),
        immutable: false,
      )
      fn = CIR::Function.new(
        id: "Producer#clean",
        owner: "Producer",
        name: "clean",
        params: [
          CIR::Param.new("ch", "Channel(ImmutableEvent)"),
          CIR::Param.new("mch", "Channel(MutableMsg)"),
          CIR::Param.new("ev", "ImmutableEvent"),
          CIR::Param.new("msg", "MutableMsg"),
        ],
        return_type: "Nil",
        effects: [CIR::Effect::CanYield, CIR::Effect::SharedMut],
        body: [
          # Immutable send + subsequent read -> OK
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "send",
              target: CIR::Expr.new(kind: "var", type_name: "Channel(ImmutableEvent)", name: "ch", span: sp("ev.cr", 12, 5)),
              args: [CIR::Expr.new(kind: "var", type_name: "ImmutableEvent", name: "ev", span: sp("ev.cr", 12, 13))],
              span: sp("ev.cr", 12, 5),
            ),
            span: sp("ev.cr", 12, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Int64",
              name: "id",
              target: CIR::Expr.new(kind: "var", type_name: "ImmutableEvent", name: "ev", span: sp("ev.cr", 13, 5)),
              span: sp("ev.cr", 13, 5),
            ),
            span: sp("ev.cr", 13, 5),
          ),
          # Mutable send followed by synchronized access -> OK
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "send",
              target: CIR::Expr.new(kind: "var", type_name: "Channel(MutableMsg)", name: "mch", span: sp("ev.cr", 14, 5)),
              args: [CIR::Expr.new(kind: "var", type_name: "MutableMsg", name: "msg", span: sp("ev.cr", 14, 14))],
              span: sp("ev.cr", 14, 5),
            ),
            span: sp("ev.cr", 14, 5),
          ),
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@lock",
            body: [
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(
                  kind: "call",
                  type_name: "Nil",
                  name: "read",
                  target: CIR::Expr.new(kind: "var", type_name: "MutableMsg", name: "msg", span: sp("ev.cr", 16, 7)),
                  span: sp("ev.cr", 16, 7),
                ),
                span: sp("ev.cr", 16, 7),
              ),
            ],
            span: sp("ev.cr", 15, 5),
          ),
          # Reassigning to a fresh binding clears the moved state -> OK
          CIR::Stmt.new(
            kind: "assign",
            target: "msg",
            expr: CIR::Expr.new(kind: "call", type_name: "MutableMsg", name: "new", span: sp("ev.cr", 18, 11)),
            span: sp("ev.cr", 18, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "mutate",
              target: CIR::Expr.new(kind: "var", type_name: "MutableMsg", name: "msg", span: sp("ev.cr", 19, 5)),
              span: sp("ev.cr", 19, 5),
            ),
            span: sp("ev.cr", 19, 5),
          ),
        ],
        span: sp("ev.cr", 10, 3),
      )

      diags = MTA.new(make_module([imm_td, mut_td], [fn])).audit
      diags.select { |d| d.code == MTA::CODE_ALIAS_AFTER_SEND }.should be_empty
    end
  end

  describe "MT001_MULTIWORD_TEARING" do
    it "flags every unsynchronized multi-word shared mutable ivar and ignores 8-byte single-word fields" do
      server = CIR::TypeDef.new(
        name: "Server",
        kind: CIR::TypeKind::Class,
        span: sp("srv.cr", 1, 1),
        fields: [
          CIR::Field.new("@maybe_i64", "Int64?", span: sp("srv.cr", 2, 3)),
          CIR::Field.new("@elapsed", "Time::Span", span: sp("srv.cr", 3, 3)),
          CIR::Field.new("@started", "Time::Instant", span: sp("srv.cr", 4, 3)),
          CIR::Field.new("@buf", "Bytes", span: sp("srv.cr", 5, 3)),
          CIR::Field.new("@slice", "Slice(UInt8)", span: sp("srv.cr", 6, 3)),
          CIR::Field.new("@prof", "GC::ProfStats", span: sp("srv.cr", 7, 3)),
          CIR::Field.new("@pair", "Tuple(Int64, Int64)", span: sp("srv.cr", 8, 3)),
          CIR::Field.new("@named", "NamedTuple(a: Int64, b: Int32)", span: sp("srv.cr", 9, 3)),
          CIR::Field.new("@val_union", "(Int32 | String)", span: sp("srv.cr", 10, 3)),
          # Safe single-word (<= 8 bytes) fields:
          CIR::Field.new("@counter", "Int64", span: sp("srv.cr", 11, 3)),
          CIR::Field.new("@opt_str", "String?", span: sp("srv.cr", 12, 3)),
          CIR::Field.new("@ref_union", "Array(Int32) | Hash(String, Int32)", span: sp("srv.cr", 13, 3)),
          # Guarded multi-word field with all accesses protected:
          CIR::Field.new("@guarded_span", "Time::Span", guarded_by: "@lock", span: sp("srv.cr", 14, 3)),
          # Guarded multi-word field violated by an unsynchronized write:
          CIR::Field.new("@broken_guard", "Time::Span", guarded_by: "@lock", span: sp("srv.cr", 15, 3)),
        ],
      )

      fn = CIR::Function.new(
        id: "Server#update",
        owner: "Server",
        name: "update",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@lock",
            body: [
              CIR::Stmt.new(
                kind: "ivar_assign",
                target: "@guarded_span",
                expr: CIR::Expr.new(kind: "ivar", type_name: "Time::Span", name: "@elapsed", span: sp("srv.cr", 20, 23)),
                span: sp("srv.cr", 20, 7),
              ),
            ],
            span: sp("srv.cr", 19, 5),
          ),
          CIR::Stmt.new(
            kind: "ivar_assign",
            target: "@broken_guard",
            expr: CIR::Expr.new(kind: "ivar", type_name: "Time::Span", name: "@elapsed", span: sp("srv.cr", 22, 21)),
            span: sp("srv.cr", 22, 5),
          ),
        ],
        span: sp("srv.cr", 18, 3),
      )

      diags = MTA.new(make_module([server], [fn])).audit
      mt001 = diags.select { |d| d.code == MTA::CODE_MULTIWORD_TEAR }
      lines = mt001.map(&.span.line)
      lines.should eq([2, 3, 4, 5, 6, 7, 8, 9, 10, 15])
      mt001.all? { |d| d.span.file == "srv.cr" && d.span.column == 3 }.should be_true
    end
  end

  describe "MT002_COLLECTION_RACE" do
    it "flags unsynchronized shared Hash, Deque, and Set accesses (including local alias) and allows synced ones" do
      server = CIR::TypeDef.new(
        name: "Server",
        kind: CIR::TypeKind::Class,
        span: sp("col.cr", 1, 1),
        fields: [
          CIR::Field.new("@map", "Hash(String, Int32)", span: sp("col.cr", 2, 3)),
          CIR::Field.new("@queue", "Deque(Int32)", span: sp("col.cr", 3, 3)),
          CIR::Field.new("@seen", "Set(String)", span: sp("col.cr", 4, 3)),
          CIR::Field.new("@safe_map", "Hash(String, Int32)", guarded_by: "@lock", span: sp("col.cr", 5, 3)),
        ],
      )

      fn = CIR::Function.new(
        id: "Server#handle",
        owner: "Server",
        name: "handle",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        body: [
          # Unsynchronized Hash read/write via alias
          CIR::Stmt.new(
            kind: "assign",
            target: "m",
            expr: CIR::Expr.new(kind: "ivar", type_name: "Hash(String, Int32)", name: "@map", span: sp("col.cr", 10, 9)),
            span: sp("col.cr", 10, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "each",
              target: CIR::Expr.new(kind: "var", type_name: "Hash(String, Int32)", name: "m", span: sp("col.cr", 11, 5)),
              span: sp("col.cr", 11, 5),
            ),
            span: sp("col.cr", 11, 5),
          ),
          # Unsynchronized Deque push
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Deque(Int32)",
              name: "push",
              target: CIR::Expr.new(kind: "ivar", type_name: "Deque(Int32)", name: "@queue", span: sp("col.cr", 12, 5)),
              span: sp("col.cr", 12, 5),
            ),
            span: sp("col.cr", 12, 5),
          ),
          # Unsynchronized Set add
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Set(String)",
              name: "add",
              target: CIR::Expr.new(kind: "ivar", type_name: "Set(String)", name: "@seen", span: sp("col.cr", 13, 5)),
              span: sp("col.cr", 13, 5),
            ),
            span: sp("col.cr", 13, 5),
          ),
          # Synchronized Hash write -> OK
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@lock",
            body: [
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(
                  kind: "call",
                  type_name: "Int32",
                  name: "[]=",
                  target: CIR::Expr.new(kind: "ivar", type_name: "Hash(String, Int32)", name: "@safe_map", span: sp("col.cr", 15, 7)),
                  span: sp("col.cr", 15, 7),
                ),
                span: sp("col.cr", 15, 7),
              ),
            ],
            span: sp("col.cr", 14, 5),
          ),
          # Local Hash inside Server#handle -> OK (FiberLocal!)
          CIR::Stmt.new(
            kind: "assign",
            target: "scratch",
            expr: CIR::Expr.new(kind: "call", type_name: "Hash(String, Int32)", name: "new", span: sp("col.cr", 18, 15)),
            span: sp("col.cr", 18, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Int32",
              name: "[]=",
              target: CIR::Expr.new(kind: "var", type_name: "Hash(String, Int32)", name: "scratch", span: sp("col.cr", 19, 5)),
              span: sp("col.cr", 19, 5),
            ),
            span: sp("col.cr", 19, 5),
          ),
        ],
        span: sp("col.cr", 8, 3),
      )

      diags = MTA.new(make_module([server], [fn])).audit
      mt002 = diags.select { |d| d.code == MTA::CODE_COLLECTION_RACE }
      mt002.map { |d| "#{d.span}" }.should eq(["col.cr:11:5", "col.cr:12:5", "col.cr:13:5"])
    end
  end

  describe "MT003_HIDDEN_CACHE_RACE" do
    it "flags String#size on shared String ivar while ignoring FiberLocal and spawn-local Strings" do
      vhost = CIR::TypeDef.new(
        name: "VHost",
        kind: CIR::TypeKind::Class,
        span: sp("str.cr", 1, 1),
        fields: [
          CIR::Field.new("@name", "String", span: sp("str.cr", 2, 3)),
          CIR::Field.new("@safe_name", "String", guarded_by: "@lock", span: sp("str.cr", 3, 3)),
        ],
      )

      fn = CIR::Function.new(
        id: "VHost#inspect_name",
        owner: "VHost",
        name: "inspect_name",
        params: [] of CIR::Param,
        return_type: "Int32",
        effects: [CIR::Effect::SharedRead, CIR::Effect::CanYield],
        body: [
          # Unsynchronized shared @name.size -> MT003
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Int32",
              name: "size",
              target: CIR::Expr.new(kind: "ivar", type_name: "String", name: "@name", span: sp("str.cr", 10, 5)),
              span: sp("str.cr", 10, 5),
            ),
            span: sp("str.cr", 10, 5),
          ),
          # Synchronized @safe_name.size -> OK
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@lock",
            body: [
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(
                  kind: "call",
                  type_name: "Int32",
                  name: "size",
                  target: CIR::Expr.new(kind: "ivar", type_name: "String", name: "@safe_name", span: sp("str.cr", 12, 7)),
                  span: sp("str.cr", 12, 7),
                ),
                span: sp("str.cr", 12, 7),
              ),
            ],
            span: sp("str.cr", 11, 5),
          ),
          # Spawn-local string -> OK (never escapes!)
          CIR::Stmt.new(
            kind: "spawn",
            body: [
              CIR::Stmt.new(
                kind: "assign",
                target: "tmp",
                expr: CIR::Expr.new(kind: "lit_string", type_name: "String", value: JSON::Any.new("hi"), span: sp("str.cr", 15, 13)),
                span: sp("str.cr", 15, 7),
              ),
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(
                  kind: "call",
                  type_name: "Int32",
                  name: "size",
                  target: CIR::Expr.new(kind: "var", type_name: "String", name: "tmp", span: sp("str.cr", 16, 7)),
                  span: sp("str.cr", 16, 7),
                ),
                span: sp("str.cr", 16, 7),
              ),
            ],
            span: sp("str.cr", 14, 5),
          ),
        ],
        span: sp("str.cr", 8, 3),
      )

      diags = MTA.new(make_module([vhost], [fn])).audit
      mt003 = diags.select { |d| d.code == MTA::CODE_HIDDEN_CACHE }
      mt003.size.should eq(1)
      mt003.first.span.to_s.should eq("str.cr:10:5")
    end
  end

  describe "MT004_FFI_DUPLEX_UB" do
    it "flags unsynchronized duplex read/write on shared OpenSSL::SSL::Socket" do
      server = CIR::TypeDef.new(
        name: "Server",
        kind: CIR::TypeKind::Class,
        span: sp("ssl.cr", 1, 1),
        fields: [
          CIR::Field.new("@ssl", "OpenSSL::SSL::Socket::Client", span: sp("ssl.cr", 2, 3)),
        ],
      )
      reader = CIR::Function.new(
        id: "Server#read_loop",
        owner: "Server",
        name: "read_loop",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Int32",
              name: "read",
              target: CIR::Expr.new(kind: "ivar", type_name: "OpenSSL::SSL::Socket::Client", name: "@ssl", span: sp("ssl.cr", 10, 5)),
              span: sp("ssl.cr", 10, 5),
            ),
            span: sp("ssl.cr", 10, 5),
          ),
        ],
        span: sp("ssl.cr", 9, 3),
      )
      writer = CIR::Function.new(
        id: "Server#write_frame",
        owner: "Server",
        name: "write_frame",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "write",
              target: CIR::Expr.new(kind: "ivar", type_name: "OpenSSL::SSL::Socket::Client", name: "@ssl", span: sp("ssl.cr", 15, 5)),
              span: sp("ssl.cr", 15, 5),
            ),
            span: sp("ssl.cr", 15, 5),
          ),
        ],
        span: sp("ssl.cr", 14, 3),
      )

      diags = MTA.new(make_module([server], [reader, writer])).audit
      mt004 = diags.select { |d| d.code == MTA::CODE_FFI_DUPLEX_UB }
      mt004.map { |d| d.span.to_s }.should eq(["ssl.cr:10:5", "ssl.cr:15:5"])
    end

    it "flags duplex read in spawn + write in parent on local OpenSSL::SSL::Socket" do
      fn = CIR::Function.new(
        id: "Client#connect",
        owner: "Client",
        name: "connect",
        params: [CIR::Param.new("sock", "OpenSSL::SSL::Socket")],
        return_type: "Nil",
        effects: [CIR::Effect::CanYield],
        body: [
          CIR::Stmt.new(
            kind: "spawn",
            body: [
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(
                  kind: "call",
                  type_name: "Int32",
                  name: "read",
                  target: CIR::Expr.new(kind: "var", type_name: "OpenSSL::SSL::Socket", name: "sock", span: sp("cli.cr", 6, 7)),
                  span: sp("cli.cr", 6, 7),
                ),
                span: sp("cli.cr", 6, 7),
              ),
            ],
            span: sp("cli.cr", 5, 5),
          ),
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@ssl_lock",
            body: [
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(
                  kind: "call",
                  type_name: "Nil",
                  name: "write",
                  target: CIR::Expr.new(kind: "var", type_name: "OpenSSL::SSL::Socket", name: "sock", span: sp("cli.cr", 9, 7)),
                  span: sp("cli.cr", 9, 7),
                ),
                span: sp("cli.cr", 9, 7),
              ),
            ],
            span: sp("cli.cr", 8, 5),
          ),
        ],
        span: sp("cli.cr", 3, 3),
      )

      diags = MTA.new(make_module([] of CIR::TypeDef, [fn])).audit
      mt004 = diags.select { |d| d.code == MTA::CODE_FFI_DUPLEX_UB }
      mt004.size.should eq(1)
      mt004.first.span.to_s.should eq("cli.cr:6:7")
    end

    it "emits zero MT004 when both read and write are synchronized with a lock" do
      server = CIR::TypeDef.new(
        name: "Server",
        kind: CIR::TypeKind::Class,
        span: sp("ssl_ok.cr", 1, 1),
        fields: [
          CIR::Field.new("@ssl", "OpenSSL::SSL::Socket::Client", guarded_by: "@ssl_lock", span: sp("ssl_ok.cr", 2, 3)),
        ],
      )
      reader = CIR::Function.new(
        id: "Server#read_loop",
        owner: "Server",
        name: "read_loop",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@ssl_lock",
            body: [
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(
                  kind: "call",
                  type_name: "Int32",
                  name: "read",
                  target: CIR::Expr.new(kind: "ivar", type_name: "OpenSSL::SSL::Socket::Client", name: "@ssl", span: sp("ssl_ok.cr", 6, 7)),
                  span: sp("ssl_ok.cr", 6, 7),
                ),
                span: sp("ssl_ok.cr", 6, 7),
              ),
            ],
            span: sp("ssl_ok.cr", 5, 5),
          ),
        ],
        span: sp("ssl_ok.cr", 4, 3),
      )
      writer = CIR::Function.new(
        id: "Server#write_frame",
        owner: "Server",
        name: "write_frame",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::SharedMut],
        body: [
          CIR::Stmt.new(
            kind: "sync",
            lock_name: "@ssl_lock",
            body: [
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(
                  kind: "call",
                  type_name: "Nil",
                  name: "write",
                  target: CIR::Expr.new(kind: "ivar", type_name: "OpenSSL::SSL::Socket::Client", name: "@ssl", span: sp("ssl_ok.cr", 12, 7)),
                  span: sp("ssl_ok.cr", 12, 7),
                ),
                span: sp("ssl_ok.cr", 12, 7),
              ),
            ],
            span: sp("ssl_ok.cr", 11, 5),
          ),
        ],
        span: sp("ssl_ok.cr", 10, 3),
      )

      diags = MTA.new(make_module([server], [reader, writer])).audit
      diags.select { |d| d.code == MTA::CODE_FFI_DUPLEX_UB }.should be_empty
    end
  end

  describe "zero false positives on strictly FiberLocal code" do
    it "reports 0 diagnostics for FiberLocal buffers, hashes, strings, SSL sockets, and multi-word ivars" do
      local_td = CIR::TypeDef.new(
        name: "LocalConnection",
        kind: CIR::TypeKind::Class,
        span: sp("local.cr", 1, 1),
        fields: [
          CIR::Field.new("@buf", "Bytes", span: sp("local.cr", 2, 3)),
          CIR::Field.new("@stats", "GC::ProfStats", span: sp("local.cr", 3, 3)),
          CIR::Field.new("@elapsed", "Time::Span", span: sp("local.cr", 4, 3)),
          CIR::Field.new("@headers", "Hash(String, String)", span: sp("local.cr", 5, 3)),
          CIR::Field.new("@pending", "Deque(Bytes)", span: sp("local.cr", 6, 3)),
          CIR::Field.new("@tags", "Set(String)", span: sp("local.cr", 7, 3)),
          CIR::Field.new("@label", "String", span: sp("local.cr", 8, 3)),
          CIR::Field.new("@ssl", "OpenSSL::SSL::Socket::Client", span: sp("local.cr", 9, 3)),
        ],
      )

      fn = CIR::Function.new(
        id: "LocalConnection#process",
        owner: "LocalConnection",
        name: "process",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [CIR::Effect::LocalMut],
        body: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "String",
              name: "[]=",
              target: CIR::Expr.new(kind: "ivar", type_name: "Hash(String, String)", name: "@headers", span: sp("local.cr", 12, 5)),
              span: sp("local.cr", 12, 5),
            ),
            span: sp("local.cr", 12, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Deque(Bytes)",
              name: "push",
              target: CIR::Expr.new(kind: "ivar", type_name: "Deque(Bytes)", name: "@pending", span: sp("local.cr", 13, 5)),
              span: sp("local.cr", 13, 5),
            ),
            span: sp("local.cr", 13, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Set(String)",
              name: "add",
              target: CIR::Expr.new(kind: "ivar", type_name: "Set(String)", name: "@tags", span: sp("local.cr", 14, 5)),
              span: sp("local.cr", 14, 5),
            ),
            span: sp("local.cr", 14, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Int32",
              name: "size",
              target: CIR::Expr.new(kind: "ivar", type_name: "String", name: "@label", span: sp("local.cr", 15, 5)),
              span: sp("local.cr", 15, 5),
            ),
            span: sp("local.cr", 15, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Int32",
              name: "read",
              target: CIR::Expr.new(kind: "ivar", type_name: "OpenSSL::SSL::Socket::Client", name: "@ssl", span: sp("local.cr", 16, 5)),
              span: sp("local.cr", 16, 5),
            ),
            span: sp("local.cr", 16, 5),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "write",
              target: CIR::Expr.new(kind: "ivar", type_name: "OpenSSL::SSL::Socket::Client", name: "@ssl", span: sp("local.cr", 17, 5)),
              span: sp("local.cr", 17, 5),
            ),
            span: sp("local.cr", 17, 5),
          ),
        ],
        span: sp("local.cr", 11, 3),
      )

      diags = MTA.new(make_module([local_td], [fn])).audit
      diags.should be_empty
    end

    it "records 8-byte size for external Class? fields via compiler reference_like? while keeping Int32? and Bool? multiword" do
      source = <<-CR
        require "uri"

        class Holder
          property endpoint : URI?
          property count : Int32?
          property flag : Bool?

          def initialize
            @endpoint = nil
            @count = nil
            @flag = nil
          end

          def update(u : URI?, n : Int32?, f : Bool?)
            @endpoint = u
            @count = n
            @flag = f
          end
        end

        h = Holder.new
        spawn { h.update(URI.parse("https://example.com"), 1, true) }
        spawn { h.update(nil, nil, false) }
        CR

      tmp = File.tempname("cv_refsize_", ".cr")
      begin
        File.write(tmp, source)
        analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp)
        mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
        td = mod.types.find { |t| t.name == "Holder" }.not_nil!
        td.fields.find { |f| f.name == "@endpoint" }.not_nil!.byte_size.should eq(8)
        td.fields.find { |f| f.name == "@count" }.not_nil!.byte_size.should be_nil
        td.fields.find { |f| f.name == "@flag" }.not_nil!.byte_size.should be_nil

        diags = MTA.new(mod, extra_shared_roots: ["Holder"]).audit
        mt001 = diags.select { |d| d.code == MTA::CODE_MULTIWORD_TEAR }
        mt001.any? { |d| d.message.includes?("@endpoint") }.should be_false
      ensure
        File.delete?(tmp)
      end
    end
  end
end
