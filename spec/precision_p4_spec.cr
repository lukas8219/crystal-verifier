require "./spec_helper"
require "../src/analysis/escape_analyzer"
require "../src/analysis/mhp_analyzer"

private def p4_span(line : Int32, file : String = "app.cr", col : Int32 = 1) : CIR::Span
  CIR::Span.new(file, line, col)
end

private def p4_module(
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

private def p4_fn(
  id : String,
  owner : String,
  name : String,
  body : Array(CIR::Stmt),
  return_type : String = "Nil",
  calls : Array(String) = [] of String,
  line : Int32 = 1,
) : CIR::Function
  CIR::Function.new(
    id: id,
    owner: owner,
    name: name,
    params: [] of CIR::Param,
    return_type: return_type,
    effects: [] of CIR::Effect,
    body: body,
    span: p4_span(line),
    calls: calls,
  )
end

private def p4_run(
  mod : CIR::Module,
  shared_roots : Set(String) = Set(String).new,
) : CrystalVerifier::Analysis::MhpAnalyzer::Result
  escape = CrystalVerifier::Analysis::EscapeAnalyzer.new(mod, extra_shared_roots: shared_roots).analyze
  CrystalVerifier::Analysis::MhpAnalyzer.new(mod, escape, shared_roots).analyze
end

private def p4_new_hash(line : Int32) : CIR::Expr
  CIR::Expr.new(
    kind: "call",
    type_name: "Hash(String, Int32)",
    name: "new",
    target: CIR::Expr.new(kind: "const", type_name: "Hash(String, Int32).class", name: "Hash", span: p4_span(line)),
    span: p4_span(line),
  )
end

private def p4_var(name : String, type_name : String = "Hash(String, Int32)", line : Int32 = 1) : CIR::Expr
  CIR::Expr.new(kind: "var", type_name: type_name, name: name, span: p4_span(line))
end

private def p4_ivar(name : String, type_name : String = "Hash(String, Int32)", line : Int32 = 1) : CIR::Expr
  CIR::Expr.new(kind: "ivar", type_name: type_name, name: name, span: p4_span(line))
end

describe CrystalVerifier::Analysis::MhpAnalyzer do
  describe "allocation-site local escape" do
    it "treats a fresh local Hash.new mutated only via receiver calls as fiber-local in a Shared class" do
      worker_type = CIR::TypeDef.new(
        name: "Server",
        kind: CIR::TypeKind::Class,
        span: p4_span(1),
        annotations: ["Shared"],
      )
      fn = p4_fn(
        id: "Server#compute",
        owner: "Server",
        name: "compute",
        return_type: "Int32",
        body: [
          CIR::Stmt.new(kind: "assign", target: "tmp", expr: p4_new_hash(2), span: p4_span(2)),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Int32",
              name: "[]=",
              target: p4_var("tmp", line: 3),
              args: [
                CIR::Expr.new(kind: "lit_string", type_name: "String", span: p4_span(3)),
                CIR::Expr.new(kind: "lit_int", type_name: "Int32", span: p4_span(3)),
              ],
              span: p4_span(3),
            ),
            span: p4_span(3),
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Int32",
              name: "size",
              target: p4_var("tmp", line: 4),
              span: p4_span(4),
            ),
            span: p4_span(4),
          ),
        ],
      )

      res = p4_run(p4_module([worker_type], [fn]), Set{"Server"})
      res.local_alloc_fiber_local?("Server#compute", "tmp").should be_true
    end

    it "marks fresh locals as escaped when sent on Channel, captured in spawn, stored in @ivar, returned, or passed as a call arg" do
      # Channel#send (both stmt and call expr forms)
      fn_ch_stmt = p4_fn("App#ch_stmt", "App", "ch_stmt", [
        CIR::Stmt.new(kind: "assign", target: "buf", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(kind: "channel_send", expr: p4_var("buf", line: 3), span: p4_span(3)),
      ])
      fn_ch_call = p4_fn("App#ch_call", "App", "ch_call", [
        CIR::Stmt.new(kind: "assign", target: "buf", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "call",
            type_name: "Nil",
            name: "send",
            target: p4_var("ch", "Channel(Hash(String, Int32))", line: 3),
            args: [p4_var("buf", line: 3)],
            span: p4_span(3),
          ),
          span: p4_span(3),
        ),
      ])

      # Captured in spawn (stmt and call expr forms)
      fn_spawn_stmt = p4_fn("App#spawn_stmt", "App", "spawn_stmt", [
        CIR::Stmt.new(kind: "assign", target: "buf", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(
          kind: "spawn",
          body: [
            CIR::Stmt.new(
              kind: "expr",
              expr: CIR::Expr.new(
                kind: "call",
                type_name: "Int32",
                name: "size",
                target: p4_var("buf", line: 4),
                span: p4_span(4),
              ),
              span: p4_span(4),
            ),
          ],
          span: p4_span(3),
        ),
      ])
      fn_spawn_call = p4_fn("App#spawn_call", "App", "spawn_call", [
        CIR::Stmt.new(kind: "assign", target: "buf", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "call",
            type_name: "Fiber",
            name: "spawn",
            inlined_block: [
              CIR::Stmt.new(kind: "expr", expr: p4_var("buf", line: 4), span: p4_span(4)),
            ],
            span: p4_span(3),
          ),
          span: p4_span(3),
        ),
      ])

      # Stored in @ivar (assign and ivar_assign) and alias propagation
      fn_ivar = p4_fn("App#store_ivar", "App", "store_ivar", [
        CIR::Stmt.new(kind: "assign", target: "buf", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(kind: "assign", target: "aliased", expr: p4_var("buf", line: 3), span: p4_span(3)),
        CIR::Stmt.new(kind: "assign", target: "@cache", expr: p4_var("aliased", line: 4), span: p4_span(4)),
      ])
      fn_ivar_op = p4_fn("App#store_ivar_op", "App", "store_ivar_op", [
        CIR::Stmt.new(kind: "assign", target: "buf", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(kind: "ivar_assign", target: "@list", expr: p4_var("buf", line: 3), span: p4_span(3)),
      ])

      # Explicit return and implicit tail return
      fn_ret = p4_fn("App#ret_explicit", "App", "ret_explicit", [
        CIR::Stmt.new(kind: "assign", target: "buf", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(kind: "return", expr: p4_var("buf", line: 3), span: p4_span(3)),
      ], return_type: "Hash(String, Int32)")
      fn_tail = p4_fn("App#ret_implicit", "App", "ret_implicit", [
        CIR::Stmt.new(kind: "assign", target: "buf", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(kind: "expr", expr: p4_var("buf", line: 3), span: p4_span(3)),
      ], return_type: "Hash(String, Int32)")

      # Passed as an argument to another call (and passed as arg to itself)
      fn_arg = p4_fn("App#pass_arg", "App", "pass_arg", [
        CIR::Stmt.new(kind: "assign", target: "buf", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "call",
            type_name: "Nil",
            name: "process",
            args: [p4_var("buf", line: 3)],
            span: p4_span(3),
          ),
          span: p4_span(3),
        ),
      ])
      fn_self_arg = p4_fn("App#pass_self_arg", "App", "pass_self_arg", [
        CIR::Stmt.new(kind: "assign", target: "buf", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "call",
            type_name: "Nil",
            name: "push",
            target: p4_var("buf", line: 3),
            args: [p4_var("buf", line: 3)],
            span: p4_span(3),
          ),
          span: p4_span(3),
        ),
      ])

      res = p4_run(p4_module([] of CIR::TypeDef, [
        fn_ch_stmt, fn_ch_call, fn_spawn_stmt, fn_spawn_call,
        fn_ivar, fn_ivar_op, fn_ret, fn_tail, fn_arg, fn_self_arg,
      ]))

      res.local_alloc_fiber_local?("App#ch_stmt", "buf").should be_false
      res.local_alloc_fiber_local?("App#ch_call", "buf").should be_false
      res.local_alloc_fiber_local?("App#spawn_stmt", "buf").should be_false
      res.local_alloc_fiber_local?("App#spawn_call", "buf").should be_false
      res.local_alloc_fiber_local?("App#store_ivar", "buf").should be_false
      res.local_alloc_fiber_local?("App#store_ivar", "aliased").should be_false
      res.local_alloc_fiber_local?("App#store_ivar_op", "buf").should be_false
      res.local_alloc_fiber_local?("App#ret_explicit", "buf").should be_false
      res.local_alloc_fiber_local?("App#ret_implicit", "buf").should be_false
      res.local_alloc_fiber_local?("App#pass_arg", "buf").should be_false
      res.local_alloc_fiber_local?("App#pass_self_arg", "buf").should be_false
    end

    it "marks fresh local as not fiber-local when reassigned from a non-.new call" do
      fn = p4_fn("App#reassign", "App", "reassign", [
        CIR::Stmt.new(kind: "assign", target: "buf", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(
          kind: "assign",
          target: "buf",
          expr: CIR::Expr.new(kind: "call", type_name: "Hash(String, Int32)", name: "shared_cache", span: p4_span(3)),
          span: p4_span(3),
        ),
      ])

      res = p4_run(p4_module([] of CIR::TypeDef, [fn]))
      res.local_alloc_fiber_local?("App#reassign", "buf").should be_false
    end
  end

  describe "per-spawn MHP" do
    it "proves an ivar written and read only in a single singleton spawn worker does not race" do
      td = CIR::TypeDef.new(
        name: "Worker",
        kind: CIR::TypeKind::Class,
        span: p4_span(1),
        fields: [
          CIR::Field.new(name: "@state", type_name: "Hash(String, Int32)"),
        ],
      )
      init_fn = p4_fn(
        id: "Worker#initialize",
        owner: "Worker",
        name: "initialize",
        calls: ["Worker#run"],
        body: [
          CIR::Stmt.new(kind: "assign", target: "@state", expr: p4_new_hash(2), span: p4_span(2)),
          CIR::Stmt.new(
            kind: "spawn",
            body: [
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "run", span: p4_span(4)),
                span: p4_span(4),
              ),
            ],
            span: p4_span(3),
          ),
        ],
      )
      run_fn = p4_fn(
        id: "Worker#run",
        owner: "Worker",
        name: "run",
        body: [
          CIR::Stmt.new(kind: "assign", target: "@state", expr: p4_new_hash(10), span: p4_span(10)),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(kind: "call", type_name: "Int32", name: "size", target: p4_ivar("@state", line: 11), span: p4_span(11)),
            span: p4_span(11),
          ),
        ],
      )

      res = p4_run(p4_module([td], [init_fn, run_fn]))
      res.may_race_ivar?("Worker", "@state").should be_false
      res.fn_fibers["Worker#run"].size.should eq(1)
      res.fn_fibers["Worker#run"].first.multi_instance.should be_false
    end

    it "marks an ivar accessed inside a while-loop spawn as may-race" do
      td = CIR::TypeDef.new(
        name: "Acceptor",
        kind: CIR::TypeKind::Class,
        span: p4_span(1),
        fields: [
          CIR::Field.new(name: "@clients", type_name: "Hash(String, Int32)"),
        ],
      )
      init_fn = p4_fn(
        id: "Acceptor#initialize",
        owner: "Acceptor",
        name: "initialize",
        calls: ["Acceptor#handle"],
        body: [
          CIR::Stmt.new(kind: "assign", target: "@clients", expr: p4_new_hash(2), span: p4_span(2)),
          CIR::Stmt.new(
            kind: "while",
            cond: CIR::Expr.new(kind: "lit_bool", type_name: "Bool", span: p4_span(3)),
            body: [
              CIR::Stmt.new(
                kind: "spawn",
                body: [
                  CIR::Stmt.new(
                    kind: "expr",
                    expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "handle", span: p4_span(5)),
                    span: p4_span(5),
                  ),
                ],
                span: p4_span(4),
              ),
            ],
            span: p4_span(3),
          ),
        ],
      )
      handle_fn = p4_fn(
        id: "Acceptor#handle",
        owner: "Acceptor",
        name: "handle",
        body: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "clear", target: p4_ivar("@clients", line: 10), span: p4_span(10)),
            span: p4_span(10),
          ),
        ],
      )

      res = p4_run(p4_module([td], [init_fn, handle_fn]))
      res.may_race_ivar?("Acceptor", "@clients").should be_true
      res.fn_fibers["Acceptor#handle"].first.multi_instance.should be_true
    end

    it "marks an ivar accessed by a loop-call spawn as may-race" do
      td = CIR::TypeDef.new(
        name: "LoopServer",
        kind: CIR::TypeKind::Class,
        span: p4_span(1),
        fields: [
          CIR::Field.new(name: "@data", type_name: "Hash(String, Int32)"),
        ],
      )
      init_fn = p4_fn(
        id: "LoopServer#initialize",
        owner: "LoopServer",
        name: "initialize",
        body: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "NoReturn",
              name: "loop",
              inlined_block: [
                CIR::Stmt.new(
                  kind: "spawn",
                  body: [
                    CIR::Stmt.new(kind: "assign", target: "@data", expr: p4_new_hash(5), span: p4_span(5)),
                  ],
                  span: p4_span(4),
                ),
              ],
              span: p4_span(3),
            ),
            span: p4_span(3),
          ),
        ],
      )

      res = p4_run(p4_module([td], [init_fn]))
      res.may_race_ivar?("LoopServer", "@data").should be_true
    end

    it "marks an ivar accessed by two distinct singleton spawns where one writes as may-race" do
      td = CIR::TypeDef.new(
        name: "Dual",
        kind: CIR::TypeKind::Class,
        span: p4_span(1),
        fields: [
          CIR::Field.new(name: "@count", type_name: "Int32"),
        ],
      )
      init_fn = p4_fn(
        id: "Dual#initialize",
        owner: "Dual",
        name: "initialize",
        body: [
          CIR::Stmt.new(kind: "assign", target: "@count", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", span: p4_span(2)), span: p4_span(2)),
          CIR::Stmt.new(
            kind: "spawn",
            body: [
              CIR::Stmt.new(kind: "ivar_assign", target: "@count", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", span: p4_span(4)), span: p4_span(4)),
            ],
            span: p4_span(3),
          ),
          CIR::Stmt.new(
            kind: "spawn",
            body: [
              CIR::Stmt.new(kind: "expr", expr: p4_ivar("@count", "Int32", line: 7), span: p4_span(7)),
            ],
            span: p4_span(6),
          ),
        ],
      )

      res = p4_run(p4_module([td], [init_fn]))
      res.may_race_ivar?("Dual", "@count").should be_true
    end

    it "proves an ivar accessed only by pure-read calls across multiple fibers does not race" do
      td = CIR::TypeDef.new(
        name: "Config",
        kind: CIR::TypeKind::Class,
        span: p4_span(1),
        fields: [
          CIR::Field.new(name: "@table", type_name: "Hash(String, Int32)"),
        ],
      )
      init_fn = p4_fn(
        id: "Config#initialize",
        owner: "Config",
        name: "initialize",
        calls: ["Config#read_a", "Config#read_b"],
        body: [
          CIR::Stmt.new(kind: "assign", target: "@table", expr: p4_new_hash(2), span: p4_span(2)),
          CIR::Stmt.new(
            kind: "spawn",
            body: [
              CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Int32", name: "read_a", span: p4_span(4)), span: p4_span(4)),
            ],
            span: p4_span(3),
          ),
          CIR::Stmt.new(
            kind: "spawn",
            body: [
              CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Bool", name: "read_b", span: p4_span(7)), span: p4_span(7)),
            ],
            span: p4_span(6),
          ),
        ],
      )
      read_a = p4_fn(
        id: "Config#read_a",
        owner: "Config",
        name: "read_a",
        return_type: "Int32?",
        body: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Int32?",
              name: "[]?",
              target: p4_ivar("@table", line: 10),
              args: [CIR::Expr.new(kind: "lit_string", type_name: "String", span: p4_span(10))],
              span: p4_span(10),
            ),
            span: p4_span(10),
          ),
        ],
      )
      read_b = p4_fn(
        id: "Config#read_b",
        owner: "Config",
        name: "read_b",
        return_type: "Bool",
        body: [
          CIR::Stmt.new(kind: "assign", target: "t", expr: p4_ivar("@table", line: 12), span: p4_span(12)),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Bool",
              name: "empty?",
              target: p4_var("t", line: 13),
              span: p4_span(13),
            ),
            span: p4_span(13),
          ),
        ],
      )

      res = p4_run(p4_module([td], [init_fn, read_a, read_b]))
      res.may_race_ivar?("Config", "@table").should be_false
    end

    it "conservatively marks ivar written in an unreachable/unmodeled callback as may-race" do
      td = CIR::TypeDef.new(
        name: "CallbackObj",
        kind: CIR::TypeKind::Class,
        span: p4_span(1),
        fields: [
          CIR::Field.new(name: "@items", type_name: "Hash(String, Int32)"),
        ],
      )
      init_fn = p4_fn("CallbackObj#initialize", "CallbackObj", "initialize", [
        CIR::Stmt.new(kind: "assign", target: "@items", expr: p4_new_hash(2), span: p4_span(2)),
      ])
      cb_fn = p4_fn("CallbackObj#on_event", "CallbackObj", "on_event", [
        CIR::Stmt.new(kind: "assign", target: "ref", expr: p4_ivar("@items", line: 5), span: p4_span(5)),
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "call",
            type_name: "Nil",
            name: "delete",
            target: p4_var("ref", line: 6),
            args: [CIR::Expr.new(kind: "lit_string", type_name: "String", span: p4_span(6))],
            span: p4_span(6),
          ),
          span: p4_span(6),
        ),
      ])

      res = p4_run(p4_module([td], [init_fn, cb_fn]))
      res.fn_fibers["CallbackObj#on_event"].empty?.should be_true
      res.may_race_ivar?("CallbackObj", "@items").should be_true
    end

    it "conservatively marks ivars on types without initialize as may-race" do
      td = CIR::TypeDef.new(
        name: "SyntheticServer",
        kind: CIR::TypeKind::Class,
        span: p4_span(1),
        fields: [
          CIR::Field.new(name: "@map", type_name: "Hash(String, Int32)"),
        ],
      )
      read_fn = p4_fn("SyntheticServer#read", "SyntheticServer", "read", [
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "call",
            type_name: "Int32",
            name: "size",
            target: p4_ivar("@map", line: 3),
            span: p4_span(3),
          ),
          span: p4_span(3),
        ),
      ])

      res = p4_run(p4_module([td], [read_fn]))
      res.may_race_ivar?("SyntheticServer", "@map").should be_true
    end

    it "marks an ivar written in a singleton spawn and read by an unknown-fiber method as may-race" do
      td = CIR::TypeDef.new(
        name: "MixedFiber",
        kind: CIR::TypeKind::Class,
        span: p4_span(1),
        fields: [CIR::Field.new(name: "@state", type_name: "Int32")],
      )
      init_fn = p4_fn("MixedFiber#initialize", "MixedFiber", "initialize", [
        CIR::Stmt.new(kind: "assign", target: "@state", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", span: p4_span(2)), span: p4_span(2)),
        CIR::Stmt.new(
          kind: "spawn",
          body: [
            CIR::Stmt.new(kind: "ivar_assign", target: "@state", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", span: p4_span(4)), span: p4_span(4)),
          ],
          span: p4_span(3),
        ),
      ])
      external_read = p4_fn("MixedFiber#peek", "MixedFiber", "peek", [
        CIR::Stmt.new(kind: "expr", expr: p4_ivar("@state", "Int32", line: 8), span: p4_span(8)),
      ], return_type: "Int32")

      res = p4_run(p4_module([td], [init_fn, external_read]))
      res.fn_fibers["MixedFiber#peek"].empty?.should be_true
      res.may_race_ivar?("MixedFiber", "@state").should be_true
    end

    it "marks a getter-exposed ivar mutated externally as may-race" do
      td = CIR::TypeDef.new(
        name: "Box",
        kind: CIR::TypeKind::Class,
        span: p4_span(1),
        fields: [CIR::Field.new(name: "@map", type_name: "Hash(String, Int32)")],
      )
      init_fn = p4_fn("Box#initialize", "Box", "initialize", [
        CIR::Stmt.new(kind: "assign", target: "@map", expr: p4_new_hash(2), span: p4_span(2)),
      ])
      getter_fn = p4_fn(
        "Box#map",
        "Box",
        "map",
        [CIR::Stmt.new(kind: "expr", expr: p4_ivar("@map", "Hash(String, Int32)", line: 5), span: p4_span(5))],
        return_type: "Hash(String, Int32)",
      )
      caller_fn = p4_fn(
        "Caller#mutate",
        "Caller",
        "mutate",
        [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Int32",
              name: "[]=",
              target: CIR::Expr.new(
                kind: "call",
                type_name: "Hash(String, Int32)",
                name: "map",
                target: p4_var("b", "Box", line: 10),
                span: p4_span(10),
              ),
              args: [
                CIR::Expr.new(kind: "lit_string", type_name: "String", span: p4_span(10)),
                CIR::Expr.new(kind: "lit_int", type_name: "Int32", span: p4_span(10)),
              ],
              span: p4_span(10),
            ),
            span: p4_span(10),
          ),
        ],
      )

      res = p4_run(p4_module([td], [init_fn, getter_fn, caller_fn]))
      res.may_race_ivar?("Box", "@map").should be_true
    end

    it "escapes a fresh local pushed via prim CrystalShl into a container" do
      fn = p4_fn("Worker#run", "Worker", "run", [
        CIR::Stmt.new(kind: "assign", target: "x", expr: p4_new_hash(2), span: p4_span(2)),
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "prim",
            type_name: "Array(Hash(String, Int32))",
            op: CIR::PrimOp::CrystalShl,
            name: "<<",
            args: [p4_var("arr", "Array(Hash(String, Int32))", line: 3), p4_var("x", "Hash(String, Int32)", line: 3)],
            span: p4_span(3),
          ),
          span: p4_span(3),
        ),
      ])

      res = p4_run(p4_module([] of CIR::TypeDef, [fn]))
      res.local_alloc_fiber_local?("Worker#run", "x").should be_false
    end
  end
end
