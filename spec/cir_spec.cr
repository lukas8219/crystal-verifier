require "./spec_helper"

describe CIR do
  describe CIR::EffectSet do
    it "normalizes pure and joins lattice elements" do
      pure = CIR::EffectSet.pure
      pure.pure?.should be_true
      pure.to_lean_monad("Int32").should eq("Int32")

      raised = pure.add(CIR::Effect::MayRaise)
      raised.pure?.should be_false
      raised.effects.should eq([CIR::Effect::MayRaise])
      raised.to_lean_monad("Int32").should eq("Except CrystalExn (Int32)")

      mut = raised | CIR::EffectSet.new([CIR::Effect::LocalMut, CIR::Effect::Pure])
      mut.effects.should eq([CIR::Effect::MayRaise, CIR::Effect::LocalMut])
      mut.to_lean_monad("Int32").should eq("ExceptT CrystalExn (StateM σ) (Int32)")
    end
  end

  describe "hand-validated CIR v0.1 fixtures" do
    %w[pure_struct closed_union mutex_sync].each do |name|
      path = File.join(__DIR__, "../fixtures/cir/#{name}.cir.json")

      it "round-trips #{name}.cir.json cleanly" do
        raw = File.read(path)
        mod = CIR::Module.from_json(raw)
        mod.version.should eq("0.1")
        mod.drift_hash.size.should eq(64)
        mod.types.should_not be_empty
        mod.functions.should_not be_empty

        reparsed = CIR::Module.from_json(mod.to_json)
        reparsed.to_json.should eq(mod.to_json)
      end
    end

    it "captures guarded locks on mutex_sync fixture" do
      mod = CIR::Module.from_json(File.read(File.join(__DIR__, "../fixtures/cir/mutex_sync.cir.json")))
      fn = mod.functions.first
      fn.guarded_locks.should eq(["@lock"])
      fn.effects.should eq([CIR::Effect::MayRaise, CIR::Effect::SharedMut])
      fn.body.first.kind.should eq("sync")
      fn.body.first.lock_name.should eq("@lock")
    end

    it "preserves explicit union tag check and downcast ops" do
      mod = CIR::Module.from_json(File.read(File.join(__DIR__, "../fixtures/cir/closed_union.cir.json")))
      stmt = mod.functions.first.body.first
      stmt.cond.try(&.op).should eq(CIR::PrimOp::UnionTagCheck)
      stmt.body.first.expr.try(&.op).should eq(CIR::PrimOp::UnionDowncastChecked)
    end
  end
end
