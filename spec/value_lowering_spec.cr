require "./spec_helper"
require "../src/backend/value_lowering"

describe CrystalVerifier::Backend::ValueLowering do
  it "maps integer types to exact BitVec widths and preserves Comparable rule" do
    CrystalVerifier::Backend::ValueLowering.lower_type("Int8").should eq("BitVec 8")
    CrystalVerifier::Backend::ValueLowering.lower_type("UInt32").should eq("BitVec 32")
    CrystalVerifier::Backend::ValueLowering.lower_type("Int64").should eq("BitVec 64")
    CrystalVerifier::Backend::ValueLowering.lower_type("String").should eq("CrystalString")
    CrystalVerifier::Backend::ValueLowering.lower_type("Bytes").should eq("BytesView")

    td = CIR::TypeDef.new(
      name: "SegmentPosition",
      kind: CIR::TypeKind::Struct,
      span: CIR::Span.zero,
      includes_comparable: true,
      fields: [
        CIR::Field.new(name: "@segment", type_name: "UInt32"),
        CIR::Field.new(name: "@priority", type_name: "UInt8"),
      ],
    )
    lean = CrystalVerifier::Backend::ValueLowering.lower_typedef(td)
    lean.should_not contain("LinearOrder")
    lean.should_not contain("LawfulEqOrd")
    lean.should contain("structure SegmentPosition where")
  end

  it "distinguishes checked vs wrapping arithmetic and Crystal shifts" do
    CrystalVerifier::Backend::ValueLowering.lower_prim_op(CIR::PrimOp::AddChecked, "Int32").should contain("addSignedChecked")
    CrystalVerifier::Backend::ValueLowering.lower_prim_op(CIR::PrimOp::AddChecked, "UInt8").should contain("addUnsignedChecked")
    CrystalVerifier::Backend::ValueLowering.lower_prim_op(CIR::PrimOp::AddWrap, "UInt8").should contain("addWrap")
    CrystalVerifier::Backend::ValueLowering.lower_prim_op(CIR::PrimOp::FloorDiv, "Int32").should contain("floorDivSigned")
    CrystalVerifier::Backend::ValueLowering.lower_prim_op(CIR::PrimOp::CrystalShr, "Int32").should contain("crystalShrSigned")
    CrystalVerifier::Backend::ValueLowering.lower_prim_op(CIR::PrimOp::CrystalShr, "UInt32").should contain("crystalShrUnsigned")
  end
end
