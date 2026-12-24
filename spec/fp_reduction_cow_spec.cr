require "./spec_helper"
require "../src/analysis/immutability_analyzer"

private def cow_sp(line : Int32, file : String = "cow.cr", col : Int32 = 1) : CIR::Span
  CIR::Span.new(file, line, col)
end

private def cow_module(
  types : Array(CIR::TypeDef) = [] of CIR::TypeDef,
  functions : Array(CIR::Function) = [] of CIR::Function,
) : CIR::Module
  CIR::Module.new(
    entrypoint: "cow.cr",
    drift_hash: "0" * 64,
    types: types,
    functions: functions,
  )
end

private def cow_fn(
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
    span: cow_sp(line),
    calls: calls,
  )
end

private def cow_ivar(name : String, type_name : String = "Unknown", line : Int32 = 1) : CIR::Expr
  CIR::Expr.new(kind: "ivar", type_name: type_name, name: name, span: cow_sp(line))
end

private def cow_var(name : String, type_name : String = "Unknown", line : Int32 = 1) : CIR::Expr
  CIR::Expr.new(kind: "var", type_name: type_name, name: name, span: cow_sp(line))
end

private def cow_int(val : Int64, line : Int32 = 1) : CIR::Expr
  CIR::Expr.new(kind: "lit_int", type_name: "Int64", value: JSON::Any.new(val), span: cow_sp(line))
end

private def cow_sym(val : String, line : Int32 = 1) : CIR::Expr
  CIR::Expr.new(kind: "lit_symbol", type_name: "Symbol", value: JSON::Any.new(val), span: cow_sp(line))
end

private def cow_call(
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
    span: cow_sp(line),
  )
end

private def settings_typedef(name : String = "Settings") : CIR::TypeDef
  CIR::TypeDef.new(
    name: name,
    kind: CIR::TypeKind::Class,
    span: cow_sp(1),
    fields: [
      CIR::Field.new("@timeout", "Int64?"),
      CIR::Field.new("@effective_args", "Hash(String, Int32)"),
    ],
  )
end

private def settings_base_funcs(owner : String = "Settings") : Array(CIR::Function)
  init = cow_fn(owner, "initialize", [
    CIR::Stmt.new(kind: "assign", target: "@timeout", expr: cow_var("t", "Int64?"), span: cow_sp(2)),
    CIR::Stmt.new(kind: "assign", target: "@effective_args", expr: cow_call("new", target: cow_var("Hash(String, Int32)"), type_name: "Hash(String, Int32)"), span: cow_sp(3)),
  ])
  timeout_getter = cow_fn(owner, "timeout", [
    CIR::Stmt.new(kind: "expr", expr: cow_ivar("@timeout", "Int64?"), span: cow_sp(6)),
  ], return_type: "Int64?")
  timeout_setter = cow_fn(owner, "timeout=", [
    CIR::Stmt.new(kind: "assign", target: "@timeout", expr: cow_var("v", "Int64?"), span: cow_sp(9)),
  ], params: [CIR::Param.new("v", "Int64?")], return_type: "Int64?")
  args_getter = cow_fn(owner, "effective_args", [
    CIR::Stmt.new(kind: "expr", expr: cow_ivar("@effective_args", "Hash(String, Int32)"), span: cow_sp(12)),
  ], return_type: "Hash(String, Int32)")
  [init, timeout_getter, timeout_setter, args_getter]
end

private def queue_typedef(
  settings_field_type : String = "Atomic(Settings)",
  queue_name : String = "Queue",
) : CIR::TypeDef
  CIR::TypeDef.new(
    name: queue_name,
    kind: CIR::TypeKind::Class,
    span: cow_sp(20),
    fields: [
      CIR::Field.new("@settings", settings_field_type),
      CIR::Field.new("@staged", "Settings"),
    ],
  )
end

private def queue_base_funcs(queue_name : String = "Queue", settings_name : String = "Settings") : Array(CIR::Function)
  settings_getter = cow_fn(queue_name, "settings", [
    CIR::Stmt.new(
      kind: "expr",
      expr: cow_call("get", target: cow_ivar("@settings", "Atomic(#{settings_name})"), args: [cow_sym("acquire")], type_name: settings_name),
      span: cow_sp(25),
    ),
  ], return_type: settings_name)

  reconfigure = cow_fn(queue_name, "reconfigure", [
    CIR::Stmt.new(
      kind: "assign",
      target: "@staged",
      expr: cow_call("new", target: cow_var(settings_name), type_name: settings_name),
      span: cow_sp(30),
    ),
    CIR::Stmt.new(
      kind: "expr",
      expr: cow_call("timeout=", target: cow_ivar("@staged", settings_name), args: [cow_int(5)]),
      span: cow_sp(31),
    ),
    CIR::Stmt.new(
      kind: "expr",
      expr: cow_call("set", target: cow_ivar("@settings", "Atomic(#{settings_name})"), args: [cow_ivar("@staged", settings_name), cow_sym("release")]),
      span: cow_sp(32),
    ),
  ])

  reader = cow_fn(queue_name, "read_timeout", [
    CIR::Stmt.new(
      kind: "expr",
      expr: cow_call("timeout", target: cow_call("settings", type_name: settings_name), type_name: "Int64?"),
      span: cow_sp(36),
    ),
  ], return_type: "Int64?")

  [settings_getter, reconfigure, reader]
end

describe CrystalVerifier::Analysis::ImmutabilityAnalyzer do
  describe "atomic_cow_types" do
    it "1. promotes fields of a safe Atomic(T) copy-on-write snapshot without marking mutable collections readonly" do
      mutate_staged_collection = cow_fn("Queue", "strip_arg", [
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("delete", target: cow_call("effective_args", target: cow_ivar("@staged", "Settings"), type_name: "Hash(String, Int32)")),
          span: cow_sp(40),
        ),
      ])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [mutate_staged_collection],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_true
      res.readonly_collection?("Settings", "@effective_args").should be_false
    end

    it "2. disqualifies snapshot type when published snapshot is mutated via local alias" do
      bad_local = cow_fn("Queue", "bad_local", [
        CIR::Stmt.new(
          kind: "assign",
          target: "s",
          expr: cow_call("get", target: cow_ivar("@settings", "Atomic(Settings)"), args: [cow_sym("acquire")], type_name: "Settings"),
          span: cow_sp(40),
        ),
        CIR::Stmt.new(
          kind: "assign",
          target: "s2",
          expr: CIR::Expr.new(
            kind: "prim",
            op: CIR::PrimOp::NotNilChecked,
            type_name: "Settings",
            target: cow_var("s", "Settings"),
            span: cow_sp(41),
          ),
          span: cow_sp(41),
        ),
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("timeout=", target: cow_var("s2", "Settings"), args: [cow_int(5)]),
          span: cow_sp(42),
        ),
      ])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [bad_local],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "3. disqualifies snapshot type when published snapshot is mutated via getter call" do
      bad_getter = cow_fn("Queue", "bad_getter", [
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("timeout=", target: cow_call("settings", type_name: "Settings"), args: [cow_int(5)]),
          span: cow_sp(40),
        ),
      ])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [bad_getter],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "4. disqualifies snapshot type when mutated via non-setter method" do
      mutator = cow_fn("Settings", "mutate!", [
        CIR::Stmt.new(kind: "assign", target: "@timeout", expr: cow_int(9), span: cow_sp(15)),
      ])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + [mutator] + queue_base_funcs,
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "5. disqualifies snapshot type when a setter is called inside a spawn block" do
      bad_spawn = cow_fn("Queue", "bad_spawn", [
        CIR::Stmt.new(
          kind: "spawn",
          body: [
            CIR::Stmt.new(
              kind: "expr",
              expr: cow_call("timeout=", target: cow_ivar("@staged", "Settings"), args: [cow_int(5)]),
              span: cow_sp(41),
            ),
          ],
          span: cow_sp(40),
        ),
      ])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [bad_spawn],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "6. disqualifies snapshot type when staged is mutated after Atomic#set in the same method" do
      bad_after_set = cow_fn("Queue", "bad_after_set", [
        CIR::Stmt.new(
          kind: "assign",
          target: "staged",
          expr: cow_call("new", target: cow_var("Settings"), type_name: "Settings"),
          span: cow_sp(40),
        ),
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("set", target: cow_ivar("@settings", "Atomic(Settings)"), args: [cow_var("staged", "Settings")]),
          span: cow_sp(41),
        ),
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("timeout=", target: cow_var("staged", "Settings"), args: [cow_int(5)]),
          span: cow_sp(42),
        ),
      ])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [bad_after_set],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "7. does not promote a type with no Atomic(T) holder anywhere" do
      plain_holder = CIR::TypeDef.new(
        name: "PlainHolder",
        kind: CIR::TypeKind::Class,
        span: cow_sp(20),
        fields: [CIR::Field.new("@settings", "Settings")],
      )

      mod = cow_module(
        [settings_typedef, plain_holder],
        settings_base_funcs,
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "handles Atomic(T?), Atomic((T | Nil)), and unambiguous ::T suffixes" do
      fqn_settings = "App::Queue::Settings"
      mod_nilable = cow_module(
        [settings_typedef(fqn_settings), queue_typedef("Atomic(Settings?)", "App::Queue")],
        settings_base_funcs(fqn_settings) + queue_base_funcs("App::Queue", fqn_settings),
      )
      res_nilable = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod_nilable).analyze
      res_nilable.atomic_cow_types.should contain(fqn_settings)
      res_nilable.effectively_immutable?(fqn_settings, "@timeout").should be_true

      mod_union = cow_module(
        [settings_typedef(fqn_settings), queue_typedef("Atomic((Settings | Nil))", "App::Queue")],
        settings_base_funcs(fqn_settings) + queue_base_funcs("App::Queue", fqn_settings),
      )
      res_union = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod_union).analyze
      res_union.atomic_cow_types.should contain(fqn_settings)
      res_union.effectively_immutable?(fqn_settings, "@timeout").should be_true
    end

    it "disqualifies snapshot type on ambiguous ::T suffix match" do
      mod = cow_module(
        [
          settings_typedef("A::Settings"),
          settings_typedef("B::Settings"),
          queue_typedef("Atomic(Settings)", "Queue"),
        ],
        settings_base_funcs("A::Settings") + settings_base_funcs("B::Settings"),
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should be_empty
      res.effectively_immutable?("A::Settings", "@timeout").should be_false
      res.effectively_immutable?("B::Settings", "@timeout").should be_false
    end

    it "disqualifies snapshot type when a setter runs after Channel#send or spawn" do
      bad_after_send = cow_fn("Queue", "bad_after_send", [
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("send", target: cow_var("ch", "Channel(Nil)"), args: [CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: cow_sp(40))]),
          span: cow_sp(40),
        ),
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("timeout=", target: cow_ivar("@staged", "Settings"), args: [cow_int(5)]),
          span: cow_sp(41),
        ),
      ], params: [CIR::Param.new("ch", "Channel(Nil)")])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [bad_after_send],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "disqualifies snapshot type when a published snapshot is passed to a mutating helper" do
      helper = cow_fn("Queue", "mutate_helper", [
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("timeout=", target: cow_var("s", "Settings"), args: [cow_int(5)]),
          span: cow_sp(50),
        ),
      ], params: [CIR::Param.new("s", "Settings")])

      caller = cow_fn("Queue", "call_helper", [
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("mutate_helper", target: nil, args: [cow_call("get", target: cow_ivar("@settings", "Atomic(Settings)"), type_name: "Settings")]),
          span: cow_sp(51),
        ),
      ])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [helper, caller],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "disqualifies snapshot type when a published ivar is mutated in a separate method" do
      publish_ivar = cow_fn("Queue", "publish_ivar", [
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("set", target: cow_ivar("@settings", "Atomic(Settings)"), args: [cow_ivar("@staged", "Settings")]),
          span: cow_sp(60),
        ),
      ])
      mutate_ivar = cow_fn("Queue", "mutate_staged", [
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("timeout=", target: cow_ivar("@staged", "Settings"), args: [cow_int(5)]),
          span: cow_sp(61),
        ),
      ])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [publish_ivar, mutate_ivar],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "disqualifies snapshot type when mutating the return value of Atomic#set" do
      bad_set_ret = cow_fn("Queue", "bad_set_ret", [
        CIR::Stmt.new(
          kind: "assign",
          target: "pub",
          expr: cow_call("set", target: cow_ivar("@settings", "Atomic(Settings)"), args: [cow_var("staged", "Settings")], type_name: "Settings"),
          span: cow_sp(70),
        ),
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("timeout=", target: cow_var("pub", "Settings"), args: [cow_int(5)]),
          span: cow_sp(71),
        ),
      ], params: [CIR::Param.new("staged", "Settings")])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [bad_set_ret],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "disqualifies snapshot type when mutating snapshot returned by synchronize block getter" do
      sync_getter = cow_fn("Queue", "synced_settings", [
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "call",
            name: "synchronize",
            target: cow_ivar("@lock", "Mutex"),
            type_name: "Settings",
            inlined_block: [
              CIR::Stmt.new(
                kind: "sync",
                lock_name: "@lock",
                body: [
                  CIR::Stmt.new(
                    kind: "expr",
                    expr: cow_call("get", target: cow_ivar("@settings", "Atomic(Settings)"), type_name: "Settings"),
                    span: cow_sp(81),
                  ),
                ],
                span: cow_sp(80),
              ),
            ],
            span: cow_sp(80),
          ),
          span: cow_sp(80),
        ),
      ])
      bad_caller = cow_fn("Queue", "bad_sync_caller", [
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("timeout=", target: cow_call("synced_settings", target: nil, type_name: "Settings"), args: [cow_int(5)]),
          span: cow_sp(82),
        ),
      ])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [sync_getter, bad_caller],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "disqualifies snapshot type when mutating a conditionally published arg" do
      cond_pub = cow_fn("Queue", "cond_pub", [
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("set", target: cow_ivar("@settings", "Atomic(Settings)"), args: [
            CIR::Expr.new(
              kind: "if",
              type_name: "Settings",
              target: cow_var("flag", "Bool"),
              args: [cow_var("staged", "Settings"), cow_var("other", "Settings")],
              span: cow_sp(90),
            ),
          ]),
          span: cow_sp(90),
        ),
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("timeout=", target: cow_var("staged", "Settings"), args: [cow_int(5)]),
          span: cow_sp(91),
        ),
      ], params: [CIR::Param.new("flag", "Bool"), CIR::Param.new("staged", "Settings"), CIR::Param.new("other", "Settings")])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [cond_pub],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "disqualifies snapshot type when non-setter method mutates via self alias" do
      self_alias_mut = cow_fn("Settings", "bump", [
        CIR::Stmt.new(
          kind: "assign",
          target: "me",
          expr: cow_var("self", "Settings"),
          span: cow_sp(100),
        ),
        CIR::Stmt.new(
          kind: "expr",
          expr: cow_call("timeout=", target: cow_var("me", "Settings"), args: [cow_int(5)]),
          span: cow_sp(101),
        ),
      ])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + [self_alias_mut] + queue_base_funcs,
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end

    it "disqualifies snapshot type when setter is inside spawn stmt.expr" do
      bad_spawn_expr = cow_fn("Queue", "bad_spawn_expr", [
        CIR::Stmt.new(
          kind: "spawn",
          expr: cow_call("timeout=", target: cow_ivar("@staged", "Settings"), args: [cow_int(5)]),
          span: cow_sp(110),
        ),
      ])

      mod = cow_module(
        [settings_typedef, queue_typedef],
        settings_base_funcs + queue_base_funcs + [bad_spawn_expr],
      )
      res = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze

      res.atomic_cow_types.should_not contain("Settings")
      res.effectively_immutable?("Settings", "@timeout").should be_false
    end
  end
end
