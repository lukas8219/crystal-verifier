require "../spec_helper"
require "file_utils"
require "../../src/frontend"
require "../../src/analysis/st_to_mt_auditor"
require "../../src/verification/interleaving_simulator"

alias Sim = CrystalVerifier::Verification::InterleavingSimulator

private def verify_source(source : String, extra_shared_roots : Array(String) = [] of String) : Array(CrystalVerifier::Verification::VerifiedFinding)
  dir = File.tempname("cv_sim_")
  FileUtils.mkdir_p(dir)
  path = File.join(dir, "app.cr")
  File.write(path, source)
  begin
    analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
    opts = CrystalVerifier::Analysis::AuditOptions.new(
      repo: "sim_spec",
      commit: "0000000",
      root_dir: dir,
      extra_shared_roots: extra_shared_roots,
      use_default_shared_roots: true,
    )
    findings = CrystalVerifier::Analysis::StToMtAuditor.new(mod, opts).audit
    Sim.new(mod).verify_all(findings)
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Sim do
  it "proves PROVEN_LOST_UPDATE on unsynchronized @@counter += 1" do
    source = <<-CR
      class Counter
        @@count = 0

        def self.inc
          @@count += 1
        end
      end

      spawn { Counter.inc }
      spawn { Counter.inc }
      CR

    verified = verify_source(source, ["Counter"])
    hit = verified.find { |v| v.finding.state_root == "Counter::@@count" }
    hit.should_not be_nil
    hit.not_nil!.verification_status.should eq(Sim::STATUS_PROVEN)
    hit.not_nil!.bug_class.should eq("PROVEN_LOST_UPDATE")
    hit.not_nil!.trace.should_not be_empty
  end

  it "proves PROVEN_COLLECTION_CORRUPTION on unsynchronized Hash mutation vs read" do
    source = <<-CR
      class Cache
        @@items = {} of String => Int32

        def self.put(k : String, v : Int32)
          @@items[k] = v
        end

        def self.get(k : String) : Int32?
          @@items[k]?
        end
      end

      spawn { Cache.put("a", 1) }
      spawn { Cache.get("a") }
      CR

    verified = verify_source(source, ["Cache"])
    hit = verified.find { |v| v.finding.rule_id == "MT002" && v.finding.state_root == "Cache::@@items" }
    hit.should_not be_nil
    hit.not_nil!.verification_status.should eq(Sim::STATUS_PROVEN)
    hit.not_nil!.bug_class.should eq("PROVEN_COLLECTION_CORRUPTION")
  end

  it "proves PROVEN_TOCTOU_YIELD_REENTRANCY on MT005 read -> yield -> clear" do
    source = <<-CR
      class Registry
        @@map = {} of String => Int32

        def self.close_all
          @@map.each { |k, v| puts k }
          Fiber.yield
          @@map.clear
        end
      end

      spawn { Registry.close_all }
      spawn { Registry.close_all }
      CR

    verified = verify_source(source, ["Registry"])
    hit = verified.find { |v| v.finding.rule_id == "MT005" && v.finding.state_root == "Registry::@@map" }
    hit.should_not be_nil
    hit.not_nil!.verification_status.should eq(Sim::STATUS_PROVEN)
    hit.not_nil!.bug_class.should eq("PROVEN_TOCTOU_YIELD_REENTRANCY")
  end

  it "proves PROVEN_ABBA_DEADLOCK on same-fiber AB-BA lock cycle" do
    source = <<-CR
      require "sync/mutex"

      class Broker
        def initialize
          @a = Sync::Mutex.new
          @b = Sync::Mutex.new
          @x = 0
        end

        def ab
          @a.synchronize do
            @b.synchronize { @x += 1 }
          end
        end

        def ba
          @b.synchronize do
            @a.synchronize { @x += 1 }
          end
        end
      end

      bk = Broker.new
      spawn { bk.ab }
      spawn { bk.ba }
      CR

    verified = verify_source(source, ["Broker"])
    hit = verified.find { |v| v.finding.rule_id == "MT006" }
    hit.should_not be_nil
    hit.not_nil!.verification_status.should eq(Sim::STATUS_PROVEN)
    hit.not_nil!.bug_class.should eq("PROVEN_ABBA_DEADLOCK")
    hit.not_nil!.trace.any? { |e| e.state_note == "DEADLOCK" }.should be_true
  end

  it "proves PROVEN_CONCURRENT_DATA_RACE on asymmetric lock write vs unlocked read" do
    source = <<-CR
      require "sync/mutex"

      class Store
        def initialize
          @mu = Sync::Mutex.new
          @size = 0_u32
        end

        def push
          @mu.synchronize { @size = 42_u32 }
        end

        def read_size : UInt32
          @size
        end
      end

      s = Store.new
      spawn { s.push }
      spawn { puts s.read_size }
      CR

    verified = verify_source(source, ["Store"])
    hit = verified.find { |v| v.finding.state_root == "Store#@size" }
    hit.should_not be_nil
    hit.not_nil!.verification_status.should eq(Sim::STATUS_PROVEN)
    hit.not_nil!.bug_class.should eq("PROVEN_CONCURRENT_DATA_RACE")
  end

  it "returns REFUTED_SAFE when both fibers hold the same mutex" do
    sp = CIR::Span.new("safe.cr", 1, 1)
    fn_w = CIR::Function.new(
      id: "Safe#write",
      owner: "Safe",
      name: "write",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::LocalMut],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "@mu",
          body: [CIR::Stmt.new(kind: "ivar_assign", target: "@val", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(1_i64), span: sp), span: sp)],
          span: sp,
        ),
      ],
      span: sp,
    )
    fn_r = CIR::Function.new(
      id: "Safe#read",
      owner: "Safe",
      name: "read",
      params: [] of CIR::Param,
      return_type: "Int32",
      effects: [CIR::Effect::SharedRead],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "@mu",
          body: [CIR::Stmt.new(kind: "return", expr: CIR::Expr.new(kind: "ivar", name: "@val", type_name: "Int32", span: sp), span: sp)],
          span: sp,
        ),
      ],
      span: sp,
    )
    mod = CIR::Module.new(entrypoint: "safe.cr", drift_hash: "0" * 64, types: [] of CIR::TypeDef, functions: [fn_w, fn_r])
    finding = CrystalVerifier::Analysis::ClusteredFinding.new(
      repo: "spec",
      commit: "0",
      fingerprint: "fp",
      rule_id: "MT001",
      migration_tier: "Tier1_ParallelBreakage",
      state_root: "Safe#@val",
      context_mode: "Parallel",
      locks_on_write: ["@mu"],
      locks_on_read: ["@mu"],
      effects: ["SharedRead", "SharedMut"],
      witness_write: CrystalVerifier::Analysis::WitnessSite.new("safe.cr", 1, "write"),
      witness_conflict: CrystalVerifier::Analysis::WitnessSite.new("safe.cr", 1, "read"),
      suppressed_sites_count: 0,
      suggested_fix: "none",
    )

    res = Sim.new(mod).verify_one(finding)
    res.verification_status.should eq(Sim::STATUS_REFUTED)
  end
end
