require "./spec_helper"
require "../src/frontend"

describe CrystalVerifier::Frontend do
  fixture = File.join(__DIR__, "../fixtures/closed_world/app.cr")

  it "populates ASTNode#type? inside method bodies and macro expansions" do
    analysis = CrystalVerifier::Frontend.analyze_closed_world(fixture)
    handler = analysis.program.types["ConcreteHandler"]

    instantiated = analysis.instantiated_defs("compute")
    instantiated.should_not be_empty
    instantiated.any? { |d| !d.body.type?.nil? }.should be_true

    # Verify macro finished hook expanded on subclass
    handler.metaclass.defs.not_nil!.has_key?("registered_name").should be_true
  end

  it "extracts byte-for-byte identical CIR JSON and stable SHA-256 drift hash" do
    a1 = CrystalVerifier::Frontend.analyze_closed_world(fixture)
    j1 = CrystalVerifier::Frontend::CirDumper.new(a1).dump.to_pretty_json

    a2 = CrystalVerifier::Frontend.analyze_closed_world(fixture)
    j2 = CrystalVerifier::Frontend::CirDumper.new(a2).dump.to_pretty_json

    j1.should eq(j2)

    mod = CIR::Module.from_json(j1)
    mod.drift_hash.size.should eq(64)
    mod.types.map(&.name).should contain("ConcreteHandler")
    mod.functions.map(&.id).should contain("ConcreteHandler#compute")
    mod.functions.map(&.id).should contain("ConcreteHandler.registered_name")
  end

  it "parses TOML target manifests cleanly" do
    toml = <<-TOML
      name = "test"
      entrypoint = "src/lavinmq.cr"
      targets = ["LavinMQ::RingConsistentHasher", "LavinMQ::MQTT::PacketIdLog"]
      immutables = ["LavinMQ::SegmentPosition"]

      [guarded_by]
      "Safe#val" = "@lock"

      [invariants]
      "Safe" = ["@val >= 0"]
      TOML

    m = CrystalVerifier::Frontend::Manifest.parse_toml(toml)
    m.name.should eq("test")
    m.matches_target?("LavinMQ::RingConsistentHasher", "get").should be_true
    m.matches_target?("LavinMQ::Other", "get").should be_false
    m.guarded_by["Safe#val"].should eq("@lock")
    m.invariants["Safe"].should eq(["@val >= 0"])
  end
end
