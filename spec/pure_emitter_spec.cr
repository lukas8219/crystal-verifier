require "./spec_helper"
require "../src/backend/pure_function_emitter"
require "file_utils"

private def sp : CIR::Span
  CIR::Span.zero
end

private def e_var(name : String, type_name : String) : CIR::Expr
  CIR::Expr.new(kind: "var", type_name: type_name, name: name, span: sp)
end

private def e_ivar(name : String, type_name : String) : CIR::Expr
  CIR::Expr.new(kind: "ivar", type_name: type_name, name: name, span: sp)
end

private def e_int(val : Int32 | String, type_name : String = "Int32") : CIR::Expr
  CIR::Expr.new(kind: "lit_int", type_name: type_name, value: JSON::Any.new(val.to_s), span: sp)
end

private def e_bool(val : Bool) : CIR::Expr
  CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(val), span: sp)
end

private def e_call(name : String, type_name : String, target : CIR::Expr? = nil, args : Array(CIR::Expr) = [] of CIR::Expr) : CIR::Expr
  CIR::Expr.new(kind: "call", type_name: type_name, name: name, target: target, args: args, span: sp)
end

private def e_prim(op : CIR::PrimOp, type_name : String, args : Array(CIR::Expr), target : CIR::Expr? = nil, name : String? = nil) : CIR::Expr
  CIR::Expr.new(kind: "prim", type_name: type_name, op: op, name: name, target: target, args: args, span: sp)
end

private def e_if(cond : CIR::Expr, then_expr : CIR::Expr, else_expr : CIR::Expr, type_name : String) : CIR::Expr
  CIR::Expr.new(kind: "if", type_name: type_name, target: cond, args: [then_expr, else_expr], span: sp)
end

private def s_assign(target : String, expr : CIR::Expr) : CIR::Stmt
  CIR::Stmt.new(kind: "assign", target: target, expr: expr, span: sp)
end

private def s_if(cond : CIR::Expr, body : Array(CIR::Stmt), else_body : Array(CIR::Stmt) = [] of CIR::Stmt) : CIR::Stmt
  CIR::Stmt.new(kind: "if", cond: cond, body: body, else_body: else_body, span: sp)
end

private def s_return(expr : CIR::Expr) : CIR::Stmt
  CIR::Stmt.new(kind: "return", expr: expr, span: sp)
end

private def s_expr(expr : CIR::Expr) : CIR::Stmt
  CIR::Stmt.new(kind: "expr", expr: expr, span: sp)
end

private def build_sample_module : CIR::Module
  seg_pos = CIR::TypeDef.new(
    name: "SegmentPosition",
    kind: CIR::TypeKind::Struct,
    span: sp,
    includes_comparable: true,
    fields: [
      CIR::Field.new(name: "@segment", type_name: "UInt32"),
      CIR::Field.new(name: "@position", type_name: "UInt32"),
      CIR::Field.new(name: "@priority", type_name: "UInt8"),
    ],
  )

  state_enum = CIR::TypeDef.new(
    name: "State",
    kind: CIR::TypeKind::Enum,
    span: sp,
    fields: [
      CIR::Field.new(name: "AwaitingPubAck", type_name: "Int32"),
      CIR::Field.new(name: "AwaitingPubRec", type_name: "Int32"),
      CIR::Field.new(name: "ResendQos1", type_name: "Int32"),
      CIR::Field.new(name: "ResendQos2", type_name: "Int32"),
    ],
  )

  # def <=>(other : self) : Int32
  #   r = segment <=> other.segment
  #   return r unless r.zero?
  #   position <=> other.position
  # end
  cmp_fn = CIR::Function.new(
    id: "SegmentPosition#<=>",
    owner: "SegmentPosition",
    name: "<=>",
    params: [CIR::Param.new(name: "other", type_name: "SegmentPosition")],
    return_type: "Int32",
    effects: [CIR::Effect::Pure],
    span: sp,
    body: [
      s_assign("r", e_prim(
        CIR::PrimOp::RawSpaceship,
        "Int32",
        target: e_call("segment", "UInt32"),
        args: [e_call("segment", "UInt32", target: e_var("other", "SegmentPosition"))],
        name: "<=>",
      )),
      s_if(
        e_call("zero?", "Bool", target: e_var("r", "Int32")),
        body: [] of CIR::Stmt,
        else_body: [s_return(e_var("r", "Int32"))],
      ),
      s_expr(e_prim(
        CIR::PrimOp::RawSpaceship,
        "Int32",
        args: [
          e_call("position", "UInt32"),
          e_call("position", "UInt32", target: e_var("other", "SegmentPosition")),
        ],
        name: "<=>",
      )),
    ],
  )

  # Impure: def to_s(io : IO) : Nil
  to_s_fn = CIR::Function.new(
    id: "SegmentPosition#to_s",
    owner: "SegmentPosition",
    name: "to_s",
    params: [CIR::Param.new(name: "io", type_name: "IO")],
    return_type: "Nil",
    effects: [CIR::Effect::Pure],
    span: sp,
    body: [s_expr(e_call("print", "Nil", target: e_var("io", "IO")))],
  )

  # Enum method using implicit self predicates + BoolOr
  # def in_window? : Bool
  #   awaiting_pub_ack? || awaiting_pub_rec?
  # end
  in_window_fn = CIR::Function.new(
    id: "State#in_window?",
    owner: "State",
    name: "in_window?",
    params: [] of CIR::Param,
    return_type: "Bool",
    effects: [CIR::Effect::Pure],
    span: sp,
    body: [
      s_expr(e_prim(
        CIR::PrimOp::BoolOr,
        "Bool",
        args: [
          e_call("awaiting_pub_ack?", "Bool"),
          e_call("awaiting_pub_rec?", "Bool"),
        ],
        name: "||",
      )),
    ],
  )

  # Enum method using explicit self target + BoolOr (target + 1 arg form)
  # def resend? : Bool
  #   self.resend_qos1? || self.resend_qos2?
  # end
  resend_fn = CIR::Function.new(
    id: "State#resend?",
    owner: "State",
    name: "resend?",
    params: [] of CIR::Param,
    return_type: "Bool",
    effects: [CIR::Effect::Pure],
    span: sp,
    body: [
      s_expr(e_prim(
        CIR::PrimOp::BoolOr,
        "Bool",
        target: e_call("resend_qos1?", "Bool", target: e_var("self", "State")),
        args: [e_call("resend_qos2?", "Bool", target: e_var("self", "State"))],
        name: "||",
      )),
    ],
  )

  # Method with if expression, BoolNot, and BoolAnd
  # def pick_priority(active : Bool, urgent : Bool, fallback : UInt8) : UInt8
  #   if active && !urgent then @priority else fallback
  # end
  pick_priority_fn = CIR::Function.new(
    id: "SegmentPosition#pick_priority",
    owner: "SegmentPosition",
    name: "pick_priority",
    params: [
      CIR::Param.new(name: "active", type_name: "Bool"),
      CIR::Param.new(name: "urgent", type_name: "Bool"),
      CIR::Param.new(name: "fallback", type_name: "UInt8"),
    ],
    return_type: "UInt8",
    effects: [CIR::Effect::Pure],
    span: sp,
    body: [
      s_expr(e_if(
        e_prim(
          CIR::PrimOp::BoolAnd,
          "Bool",
          args: [
            e_var("active", "Bool"),
            e_prim(CIR::PrimOp::BoolNot, "Bool", args: [e_var("urgent", "Bool")], name: "!"),
          ],
          name: "&&",
        ),
        e_ivar("@priority", "UInt8"),
        e_var("fallback", "UInt8"),
        "UInt8",
      )),
    ],
  )

  CIR::Module.new(
    entrypoint: "sample.cr",
    drift_hash: "deadbeef",
    types: [seg_pos, state_enum],
    functions: [cmp_fn, to_s_fn, in_window_fn, resend_fn, pick_priority_fn],
  )
end

describe CrystalVerifier::Backend::PureFunctionEmitter do
  it "converts CamelCase enum variants to snake_case" do
    CrystalVerifier::Backend::PureFunctionEmitter.camel_to_snake("AwaitingPubAck").should eq("awaiting_pub_ack")
    CrystalVerifier::Backend::PureFunctionEmitter.camel_to_snake("ResendQos1").should eq("resend_qos1")
    CrystalVerifier::Backend::PureFunctionEmitter.camel_to_snake("UnknownPubRec").should eq("unknown_pub_rec")
  end

  it "sanitizes operator, predicate, and overloaded function names" do
    CrystalVerifier::Backend::PureFunctionEmitter.sanitize_fn_name("SegmentPosition", "<=>").should eq("SegmentPosition_cmp")
    CrystalVerifier::Backend::PureFunctionEmitter.sanitize_fn_name("State", "in_window?").should eq("State_in_window?")
    CrystalVerifier::Backend::PureFunctionEmitter.sanitize_fn_name("Foo", "bar@2").should eq("Foo_bar_2")
    CrystalVerifier::Backend::PureFunctionEmitter.sanitize_fn_name("Foo", "==").should eq("Foo_eq")
    CrystalVerifier::Backend::PureFunctionEmitter.sanitize_fn_name("Foo", "!=").should eq("Foo_neq")
  end

  it "emits structs, enums, predicates, pure functions, and skips impure ones" do
    mod = build_sample_module
    res = CrystalVerifier::Backend::PureFunctionEmitter.emit(mod, namespace: "PureEmitTest")

    res.emitted_types.should contain("SegmentPosition")
    res.emitted_types.should contain("State")
    res.skipped_types.should be_empty

    res.emitted_functions.should contain("SegmentPosition#<=>")
    res.emitted_functions.should contain("SegmentPosition#pick_priority")
    res.emitted_functions.should contain("State#in_window?")
    res.emitted_functions.should contain("State#resend?")
    res.skipped_functions.has_key?("SegmentPosition#to_s").should be_true
    res.source.should contain("-- skipped SegmentPosition#to_s:")

    # Soundness: zero forbidden constructs
    %w[partial\ def sorry admit native_decide unsafe implemented_by extern axiom opaque].each do |bad|
      res.source.should_not contain(bad)
    end
    res.source.should_not contain("LinearOrder")
    res.source.should_not contain("LawfulEqOrd")

    # Key emitted definitions
    res.source.should contain("namespace PureEmitTest")
    res.source.should contain("end PureEmitTest")
    res.source.should contain("def State_awaiting_pub_ack? (self : State) : Bool")
    res.source.should contain("def State_resend_qos1? (self : State) : Bool")
    res.source.should contain("def SegmentPosition_cmp (self : SegmentPosition) (other : SegmentPosition) : Int")
    res.source.should contain("def State_in_window? (self : State) : Bool")
    res.source.should contain("def State_resend? (self : State) : Bool")
    res.source.should contain("def SegmentPosition_pick_priority")
    res.source.should contain("CrystalVerifier.rawSpaceshipInt")
  end

  it "topologically sorts types and skips cycles and unlowerable fields" do
    outer = CIR::TypeDef.new(
      name: "Outer",
      kind: CIR::TypeKind::Struct,
      span: sp,
      fields: [CIR::Field.new(name: "@inner", type_name: "Inner")],
    )
    inner = CIR::TypeDef.new(
      name: "Inner",
      kind: CIR::TypeKind::Struct,
      span: sp,
      fields: [CIR::Field.new(name: "@x", type_name: "Int32")],
    )
    cyc_a = CIR::TypeDef.new(
      name: "CycA",
      kind: CIR::TypeKind::Struct,
      span: sp,
      fields: [CIR::Field.new(name: "@b", type_name: "CycB")],
    )
    cyc_b = CIR::TypeDef.new(
      name: "CycB",
      kind: CIR::TypeKind::Struct,
      span: sp,
      fields: [CIR::Field.new(name: "@a", type_name: "CycA")],
    )
    bad = CIR::TypeDef.new(
      name: "Bad",
      kind: CIR::TypeKind::Struct,
      span: sp,
      fields: [CIR::Field.new(name: "@io", type_name: "IO")],
    )

    mod = CIR::Module.new(
      entrypoint: "topo.cr",
      drift_hash: "1234",
      types: [outer, inner, cyc_a, cyc_b, bad],
      functions: [] of CIR::Function,
    )
    res = CrystalVerifier::Backend::PureFunctionEmitter.emit(mod)

    res.emitted_types.should eq(["Inner", "Outer"])
    res.skipped_types.has_key?("CycA").should be_true
    res.skipped_types.has_key?("CycB").should be_true
    res.skipped_types.has_key?("Bad").should be_true
  end

  it "skips initialize, unsafe/yield/sync effects, unsupported stmts, and recursion" do
    t = CIR::TypeDef.new(
      name: "Counter",
      kind: CIR::TypeKind::Struct,
      span: sp,
      fields: [CIR::Field.new(name: "@n", type_name: "UInt32")],
    )
    init_fn = CIR::Function.new(
      id: "Counter#initialize", owner: "Counter", name: "initialize",
      params: [] of CIR::Param, return_type: "Nil", effects: [CIR::Effect::Pure],
      span: sp, body: [s_expr(e_int(0, "UInt32"))],
    )
    unsafe_fn = CIR::Function.new(
      id: "Counter#bad_ptr", owner: "Counter", name: "bad_ptr",
      params: [] of CIR::Param, return_type: "UInt32", effects: [CIR::Effect::UnsafePtr],
      span: sp, body: [s_expr(e_ivar("@n", "UInt32"))],
    )
    while_fn = CIR::Function.new(
      id: "Counter#spin", owner: "Counter", name: "spin",
      params: [] of CIR::Param, return_type: "Nil", effects: [CIR::Effect::Pure],
      span: sp, body: [CIR::Stmt.new(kind: "while", cond: e_bool(true), span: sp)],
    )
    rec_fn = CIR::Function.new(
      id: "Counter#loop_rec", owner: "Counter", name: "loop_rec",
      params: [] of CIR::Param, return_type: "UInt32", effects: [CIR::Effect::Pure],
      span: sp, body: [s_expr(e_call("loop_rec", "UInt32"))],
    )
    good_fn = CIR::Function.new(
      id: "Counter#val", owner: "Counter", name: "val",
      params: [] of CIR::Param, return_type: "UInt32", effects: [CIR::Effect::Pure],
      span: sp, body: [s_expr(e_ivar("@n", "UInt32"))],
    )
    caller_fn = CIR::Function.new(
      id: "Counter#is_small?", owner: "Counter", name: "is_small?",
      params: [] of CIR::Param, return_type: "Bool", effects: [CIR::Effect::Pure],
      span: sp, body: [s_expr(e_prim(CIR::PrimOp::Lt, "Bool", args: [e_call("val", "UInt32"), e_int(10, "UInt32")]))],
    )

    mod = CIR::Module.new(
      entrypoint: "skips.cr", drift_hash: "abcd",
      types: [t],
      functions: [init_fn, unsafe_fn, while_fn, rec_fn, caller_fn, good_fn],
    )
    res = CrystalVerifier::Backend::PureFunctionEmitter.emit(mod)

    res.skipped_functions.has_key?("Counter#initialize").should be_true
    res.skipped_functions.has_key?("Counter#bad_ptr").should be_true
    res.skipped_functions.has_key?("Counter#spin").should be_true
    res.skipped_functions.has_key?("Counter#loop_rec").should be_true
    res.emitted_functions.should eq(["Counter#val", "Counter#is_small?"])
  end

  it "typechecks emitted Lean 4 definitions and real theorems in Lean 4.16" do
    mod = build_sample_module
    res = CrystalVerifier::Backend::PureFunctionEmitter.emit(mod, namespace: "PureEmitTest")

    theorems = <<-LEAN

    section Proofs
    open PureEmitTest

    theorem cmp_refl (a : SegmentPosition) :
        SegmentPosition_cmp a a = 0 := by
      simp [SegmentPosition_cmp, CrystalVerifier.rawSpaceshipInt]

    theorem in_window_disjoint_resend (s : State) :
        ¬ (State_in_window? s = true ∧ State_resend? s = true) := by
      cases s <;> decide

    theorem pick_priority_urgent_uses_fallback (p : SegmentPosition) (fb : BitVec 8) :
        SegmentPosition_pick_priority p true true fb = fb := by
      simp [SegmentPosition_pick_priority]

    end Proofs
    LEAN

    lean_dir = File.expand_path("../lean", __DIR__)
    tmp_file = File.tempname("pure_emitter_test_", ".lean")
    begin
      File.write(tmp_file, res.source + "\n" + theorems)

      stdout = IO::Memory.new
      stderr = IO::Memory.new
      env = {"PATH" => "#{ENV["HOME"]}/.elan/bin:#{ENV["PATH"]?}"}
      status = Process.run(
        "lake",
        ["env", "lean", tmp_file],
        chdir: lean_dir,
        env: env,
        output: stdout,
        error: stderr,
      )
      unless status.success?
        fail "Lean 4 typecheck failed (exit #{status.exit_code}):\nSTDOUT:\n#{stdout}\nSTDERR:\n#{stderr}\nSOURCE:\n#{res.source + "\n" + theorems}"
      end
      status.exit_code.should eq(0)
    ensure
      File.delete?(tmp_file)
    end
  end

  it "emits true for nil.nil? and () for unannotated lit_nil functions" do
    nil_is_nil = CIR::Function.new(
      id: "NilHelpers#is_nil?", owner: "NilHelpers", name: "is_nil?",
      params: [] of CIR::Param, return_type: "Bool", effects: [CIR::Effect::Pure],
      body: [
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "call", type_name: "Bool", name: "nil?",
            target: CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: CIR::Span.zero),
            span: CIR::Span.zero,
          ),
          span: CIR::Span.zero,
        ),
      ],
      span: CIR::Span.zero, drift_hash: "nil1",
    )
    returns_nil = CIR::Function.new(
      id: "NilHelpers#always_nil", owner: "NilHelpers", name: "always_nil",
      params: [] of CIR::Param, return_type: "Unknown", effects: [CIR::Effect::Pure],
      body: [
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: CIR::Span.zero),
          span: CIR::Span.zero,
        ),
      ],
      span: CIR::Span.zero, drift_hash: "nil2",
    )
    t = CIR::TypeDef.new(name: "NilHelpers", kind: CIR::TypeKind::Struct, span: CIR::Span.zero)
    mod = CIR::Module.new(
      entrypoint: "nil_helpers.cr", drift_hash: "nil0",
      types: [t], functions: [nil_is_nil, returns_nil],
    )
    res = CrystalVerifier::Backend::PureFunctionEmitter.emit(mod, namespace: "NilCheck")
    res.source.should contain("def NilHelpers_is_nil? (self : NilHelpers) : Bool :=\n  true")
    res.source.should contain("def NilHelpers_always_nil (self : NilHelpers) : Unit :=\n  ()")
    res.source.should_not contain(": Unit :=\n  none")

    lean_dir = File.expand_path("../lean", __DIR__)
    tmp_file = File.tempname("pure_emitter_nil_", ".lean")
    begin
      File.write(tmp_file, res.source)
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      env = {"PATH" => "#{ENV["HOME"]}/.elan/bin:#{ENV["PATH"]?}"}
      status = Process.run(
        "lake",
        ["env", "lean", tmp_file],
        chdir: lean_dir,
        env: env,
        output: stdout,
        error: stderr,
      )
      unless status.success?
        fail "Lean 4 typecheck failed for nil helpers (exit #{status.exit_code}):\nSTDOUT:\n#{stdout}\nSTDERR:\n#{stderr}\nSOURCE:\n#{res.source}"
      end
      status.exit_code.should eq(0)
    ensure
      File.delete?(tmp_file)
    end
  end

  it "escapes Lean 4 keywords from ValueLowering::LEAN_KEYWORDS such as from and to in emitted structures" do
    sp = CIR::Span.zero
    msg_td = CIR::TypeDef.new(
      name: "Packet",
      kind: CIR::TypeKind::Struct,
      span: sp,
      fields: [
        CIR::Field.new(name: "@from", type_name: "Int32", span: sp),
        CIR::Field.new(name: "@to", type_name: "Int32", span: sp),
        CIR::Field.new(name: "@term", type_name: "Int64", span: sp),
      ],
    )
    getter_fn = CIR::Function.new(
      id: "Packet#sender",
      owner: "Packet",
      name: "sender",
      params: [] of CIR::Param,
      return_type: "Int32",
      effects: [CIR::Effect::Pure],
      body: [
        CIR::Stmt.new(kind: "return", expr: CIR::Expr.new(kind: "ivar", name: "@from", type_name: "Int32", span: sp), span: sp),
      ],
      span: sp,
      drift_hash: "pkt1",
    )
    mod = CIR::Module.new(
      entrypoint: "packet.cr",
      drift_hash: "pkt0",
      types: [msg_td],
      functions: [getter_fn],
    )
    res = CrystalVerifier::Backend::PureFunctionEmitter.emit(mod, namespace: "KeywordCheck")
    res.source.should contain("«from» : BitVec 32")
    res.source.should contain("«to» : BitVec 32")
    res.source.should contain("self.«from»")

    lean_dir = File.expand_path("../lean", __DIR__)
    tmp_file = File.tempname("pure_emitter_kw_", ".lean")
    begin
      File.write(tmp_file, res.source)
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      env = {"PATH" => "#{ENV["HOME"]}/.elan/bin:#{ENV["PATH"]?}"}
      status = Process.run(
        "lake",
        ["env", "lean", tmp_file],
        chdir: lean_dir,
        env: env,
        output: stdout,
        error: stderr,
      )
      unless status.success?
        fail "Lean 4 typecheck failed for keyword escaping (exit #{status.exit_code}):\nSTDOUT:\n#{stdout}\nSTDERR:\n#{stderr}\nSOURCE:\n#{res.source}"
      end
      status.exit_code.should eq(0)
    ensure
      File.delete?(tmp_file)
    end
  end
end
