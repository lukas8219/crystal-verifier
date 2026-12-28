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
    hit.not_nil!.bug_class.should eq("PROVEN_COLLECTION_CORRUPTION")
  end

  it "proves PROVEN_TOCTOU_YIELD_REENTRANCY on Concurrent-mode MT005 read -> yield -> clear" do
    sp1 = CIR::Span.new("coop.cr", 10, 1)
    sp2 = CIR::Span.new("coop.cr", 11, 1)
    sp3 = CIR::Span.new("coop.cr", 12, 1)
    fn = CIR::Function.new(
      id: "CoopRegistry.close_all",
      owner: "CoopRegistry",
      name: "close_all",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut, CIR::Effect::CanYield],
      body: [
        CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Int32", name: "size", target: CIR::Expr.new(kind: "cvar", name: "@@map", type_name: "Hash(String, Int32)", span: sp1), span: sp1), span: sp1),
        CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "yield", target: CIR::Expr.new(kind: "const", name: "Fiber", type_name: "Fiber.class", span: sp2), span: sp2), span: sp2),
        CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Hash(String, Int32)", name: "clear", target: CIR::Expr.new(kind: "cvar", name: "@@map", type_name: "Hash(String, Int32)", span: sp3), span: sp3), span: sp3),
      ],
      span: sp1,
    )
    mod = CIR::Module.new(entrypoint: "coop.cr", drift_hash: "0" * 64, types: [] of CIR::TypeDef, functions: [fn])
    finding = CrystalVerifier::Analysis::ClusteredFinding.new(
      repo: "spec",
      commit: "0",
      fingerprint: "fp_coop_mt005",
      rule_id: "MT005",
      migration_tier: "Tier3_CooperativeOnly",
      state_root: "CoopRegistry::@@map",
      context_mode: "Concurrent",
      locks_on_write: [] of String,
      locks_on_read: [] of String,
      effects: ["SharedRead", "SharedMut", "CanYield"],
      witness_write: CrystalVerifier::Analysis::WitnessSite.new("coop.cr", 10, "close_all"),
      witness_conflict: CrystalVerifier::Analysis::WitnessSite.new("coop.cr", 12, "close_all"),
      suppressed_sites_count: 0,
      suggested_fix: "snapshot",
    )
    res = Sim.new(mod).verify_one(finding)
    res.verification_status.should eq(Sim::STATUS_PROVEN)
    res.bug_class.should eq("PROVEN_TOCTOU_YIELD_REENTRANCY")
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

  it "traces <main> closure captures inside callbacks instead of top-level declarations" do
    sp_decl = CIR::Span.new("app.cr", 10, 1)
    sp_cb = CIR::Span.new("app.cr", 19, 3)
    fn_main = CIR::Function.new(
      id: "<main>",
      owner: "",
      name: "<main>",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      is_main: true,
      body: [
        CIR::Stmt.new(kind: "assign", target: "sockets", expr: CIR::Expr.new(kind: "call", type_name: "Array(Int32)", name: "new", span: sp_decl), span: sp_decl),
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "call",
            type_name: "Nil",
            name: "ws",
            inlined_block: [
              CIR::Stmt.new(
                kind: "expr",
                expr: CIR::Expr.new(
                  kind: "call",
                  type_name: "Array(Int32)",
                  name: "push",
                  target: CIR::Expr.new(kind: "var", type_name: "Array(Int32)", name: "sockets", span: sp_cb),
                  span: sp_cb,
                ),
                span: sp_cb,
              ),
            ],
            span: sp_cb,
          ),
          span: sp_cb,
        ),
      ],
      span: sp_decl,
    )
    mod = CIR::Module.new(entrypoint: "app.cr", drift_hash: "0" * 64, types: [] of CIR::TypeDef, functions: [fn_main])
    finding = CrystalVerifier::Analysis::ClusteredFinding.new(
      repo: "spec",
      commit: "0",
      fingerprint: "fp_main",
      rule_id: "MT002",
      migration_tier: "Tier1_ParallelBreakage",
      state_root: "<main>:sockets",
      context_mode: "Parallel",
      locks_on_write: [] of String,
      locks_on_read: [] of String,
      effects: ["SharedRead", "SharedMut"],
      witness_write: CrystalVerifier::Analysis::WitnessSite.new("app.cr", 19, "<main>"),
      witness_conflict: CrystalVerifier::Analysis::WitnessSite.new("app.cr", 19, "<main>"),
      suppressed_sites_count: 0,
      suggested_fix: "guard",
    )
    res = Sim.new(mod).verify_one(finding)
    res.verification_status.should eq(Sim::STATUS_PROVEN)
    res.trace.should_not be_empty
    res.trace.any? { |e| e.location.ends_with?(":10") }.should be_false
    res.trace.any? { |e| e.location.ends_with?(":19") }.should be_true
  end

  it "returns NEEDS_TRIAGE for read-only MT007 sites without fabricating a write" do
    sp = CIR::Span.new("mon.cr", 5, 1)
    fn_r = CIR::Function.new(
      id: "Mon#size",
      owner: "Mon",
      name: "size",
      params: [] of CIR::Param,
      return_type: "Int32",
      effects: [CIR::Effect::SharedRead],
      body: [CIR::Stmt.new(kind: "return", expr: CIR::Expr.new(kind: "ivar", name: "@items", type_name: "Int32", span: sp), span: sp)],
      span: sp,
    )
    mod = CIR::Module.new(entrypoint: "mon.cr", drift_hash: "0" * 64, types: [] of CIR::TypeDef, functions: [fn_r])
    finding = CrystalVerifier::Analysis::ClusteredFinding.new(
      repo: "spec",
      commit: "0",
      fingerprint: "fp_mt007",
      rule_id: "MT007",
      migration_tier: "Tier1_ParallelBreakage",
      state_root: "Mon#@items",
      context_mode: "Parallel",
      locks_on_write: [] of String,
      locks_on_read: [] of String,
      effects: ["SharedRead"],
      witness_write: CrystalVerifier::Analysis::WitnessSite.new("mon.cr", 5, "size"),
      witness_conflict: CrystalVerifier::Analysis::WitnessSite.new("mon.cr", 5, "size"),
      suppressed_sites_count: 0,
      suggested_fix: "lock",
    )
    res = Sim.new(mod).verify_one(finding)
    res.verification_status.should eq(Sim::STATUS_TRIAGE)
    res.trace.should be_empty
  end

  it "never returns REFUTED_SAFE for unlocked Parallel findings (including MT005)" do
    sp1 = CIR::Span.new("hub.cr", 10, 1)
    sp2 = CIR::Span.new("hub.cr", 20, 1)
    fn_a = CIR::Function.new(
      id: "Hub#add_item",
      owner: "Hub",
      name: "add_item",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [CIR::Stmt.new(kind: "ivar_assign", target: "@entries", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(1_i64), span: sp1), span: sp1)],
      span: sp1,
    )
    fn_b = CIR::Function.new(
      id: "Hub#clear_items",
      owner: "Hub",
      name: "clear_items",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::SharedRead],
      body: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "ivar", name: "@entries", type_name: "Int32", span: sp2), span: sp2)],
      span: sp2,
    )
    mod = CIR::Module.new(entrypoint: "hub.cr", drift_hash: "0" * 64, types: [] of CIR::TypeDef, functions: [fn_a, fn_b])
    finding = CrystalVerifier::Analysis::ClusteredFinding.new(
      repo: "spec",
      commit: "0",
      fingerprint: "fp_unlocked_mt005",
      rule_id: "MT005",
      migration_tier: "Tier3_CooperativeOnly",
      state_root: "Hub#@entries",
      context_mode: "Parallel",
      locks_on_write: [] of String,
      locks_on_read: [] of String,
      effects: ["SharedMut", "CanYield"],
      witness_write: CrystalVerifier::Analysis::WitnessSite.new("hub.cr", 10, "add_item"),
      witness_conflict: CrystalVerifier::Analysis::WitnessSite.new("hub.cr", 20, "clear_items"),
      suppressed_sites_count: 0,
      suggested_fix: "guard",
    )
    res = Sim.new(mod).verify_one(finding)
    res.verification_status.should_not eq(Sim::STATUS_REFUTED)
  end
end
