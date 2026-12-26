require "../spec_helper"
require "file_utils"
require "json"
require "../../src/frontend"
require "../../src/analysis/st_to_mt_auditor"
require "../../src/cli"

private def with_temp_app_dir(source : String, &)
  dir = File.tempname("cv_snr_")
  FileUtils.mkdir_p(dir)
  path = File.join(dir, "app.cr")
  File.write(path, source)
  begin
    yield dir, path
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def audit_crystal_source(
  source : String,
  repo : String = "spec_repo",
  commit : String = "deadbee",
  cluster : Bool = true,
  verbose : Bool = false,
  region_decay : Bool = true,
  boot_filter : Bool = true,
  context_filter : Bool = true,
  assume_parallel_default : Bool = true,
  extra_shared_roots : Array(String) = [] of String,
) : Array(CrystalVerifier::Analysis::ClusteredFinding)
  with_temp_app_dir(source) do |dir, path|
    analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
    opts = CrystalVerifier::Analysis::AuditOptions.new(
      repo: repo,
      commit: commit,
      root_dir: dir,
      cluster: cluster,
      verbose: verbose,
      region_decay: region_decay,
      boot_filter: boot_filter,
      context_filter: context_filter,
      assume_parallel_default: assume_parallel_default,
      extra_shared_roots: extra_shared_roots,
      use_default_shared_roots: true,
    )
    CrystalVerifier::Analysis::StToMtAuditor.new(mod, opts).audit
  end
end

describe "ST -> MT high-signal / low-noise concurrency auditing" do
  describe "Positive 1: Tier-1 asymmetric lock read (lavinmq#2085 pattern)" do
    it "promotes locked-write / unlocked-read scalar field to Tier1_ParallelBreakage with Atomic fix" do
      source = <<-CR
        require "sync/mutex"

        class MessageStoreLike
          def initialize
            @msg_store_lock = Sync::Mutex.new
            @size = 0_u32
          end

          def push_segment
            @msg_store_lock.synchronize do
              @size += 1_u32
            end
          end

          def empty_check_unlocked? : Bool
            @size == 0_u32
          end
        end

        store = MessageStoreLike.new
        workers = Fiber::ExecutionContext::Parallel.new("workers", 4)
        workers.spawn { store.push_segment }
        workers.spawn { store.empty_check_unlocked? }
        CR

      findings = audit_crystal_source(source)
      size_findings = findings.select { |f| f.state_root == "MessageStoreLike#@size" }
      size_findings.size.should eq(1)

      f = size_findings.first
      f.rule_id.should eq("MT001")
      f.migration_tier.should eq("Tier1_ParallelBreakage")
      f.context_mode.should eq("Parallel")
      f.locks_on_write.should eq(["@msg_store_lock"])
      f.locks_on_read.should be_empty
      f.witness_write.method.should eq("push_segment")
      f.witness_conflict.method.should eq("empty_check_unlocked?")
      (f.suggested_fix.includes?("Atomic(UInt32)") || f.suggested_fix.includes?("Sync::Mutex")).should be_true
      f.suggested_fix.should_not contain("Sync::Lazy")
    end
  end

  describe "Positive 2: Tier-1 non-atomic lazy memoization" do
    it "flags @cache ||= build_hash and suggests Sync::Mutex#synchronize (never Sync::Lazy)" do
      source = <<-CR
        class PureCacheService
          @cache : Hash(String, Int32)?

          def initialize
            @cache = nil
          end

          def cache : Hash(String, Int32)
            @cache ||= build_hash
          end

          private def build_hash : Hash(String, Int32)
            {"a" => 1}
          end
        end

        svc = PureCacheService.new
        workers = Fiber::ExecutionContext::Parallel.new("workers", 4)
        2.times do
          workers.spawn { svc.cache }
        end
        CR

      findings = audit_crystal_source(source)
      cache_findings = findings.select { |f| f.state_root == "PureCacheService#@cache" }
      cache_findings.size.should eq(1)
      f = cache_findings.first
      f.rule_id.should eq("MT001")
      f.migration_tier.should eq("Tier1_ParallelBreakage")
      (f.suggested_fix.includes?("Sync::Mutex#synchronize") || f.suggested_fix.includes?("Sync::Exclusive")).should be_true
      f.suggested_fix.should_not contain("Sync::Lazy")
    end

    it "detects CanYield inside lazy memoization and macro getter block" do
      source = <<-CR
        class YieldingCacheService
          @cache : Hash(String, Int32)?

          def initialize
            @cache = nil
          end

          def cache : Hash(String, Int32)
            @cache ||= build_hash
          end

          private def build_hash : Hash(String, Int32)
            Fiber.yield
            {"a" => 1}
          end
        end

        class MacroGetterService
          getter items : Hash(String, Int32) do
            {"k" => 2}
          end

          def initialize
          end
        end

        y = YieldingCacheService.new
        m = MacroGetterService.new
        workers = Fiber::ExecutionContext::Parallel.new("workers", 4)
        2.times do
          workers.spawn do
            y.cache
            m.items
          end
        end
        CR

      findings = audit_crystal_source(source)
      yf = findings.find { |f| f.state_root == "YieldingCacheService#@cache" }
      yf.should_not be_nil
      yf.not_nil!.migration_tier.should eq("Tier1_ParallelBreakage")
      yf.not_nil!.suggested_fix.should contain("CanYield")
      yf.not_nil!.suggested_fix.should contain("Sync::Mutex#synchronize")
      yf.not_nil!.suggested_fix.should_not contain("Sync::Lazy")

      mf = findings.find { |f| f.state_root == "MacroGetterService#@items" }
      mf.should_not be_nil
      mf.not_nil!.migration_tier.should eq("Tier1_ParallelBreakage")
      mf.not_nil!.suggested_fix.should_not contain("Sync::Lazy")
    end
  end

  describe "Positive 3: Tier-1 SE-0414 post-send alias and loop reuse" do
    it "flags both produce_and_corrupt (Example B2) and produce_in_loop_bug (Example B3)" do
      source = <<-CR
        def produce_and_corrupt(ch : Channel(Array(UInt8)))
          buf = Array(UInt8).new(16, 0_u8)
          alias_ref = buf
          ch.send(buf)
          alias_ref << 99_u8
        end

        def produce_in_loop_bug(ch : Channel(Array(UInt8)))
          buf = Array(UInt8).new(16, 0_u8)
          3.times do |i|
            buf << i.to_u8
            ch.send(buf)
          end
        end

        ch = Channel(Array(UInt8)).new(8)
        produce_and_corrupt(ch)
        produce_in_loop_bug(ch)
        CR

      findings = audit_crystal_source(source)
      b2 = findings.select { |f| f.rule_id == "MT001" && f.migration_tier == "Tier1_ParallelBreakage" && f.witness_write.method == "produce_and_corrupt" }
      b3 = findings.select { |f| f.rule_id == "MT001" && f.migration_tier == "Tier1_ParallelBreakage" && f.witness_write.method == "produce_in_loop_bug" }
      b2.size.should eq(1)
      b3.size.should eq(1)
    end
  end

  describe "Positive 4: Clustering anti-spam check" do
    it "collapses 1 writer + 6 reader methods on @@cache to 1 finding by default and expands under verbose" do
      source = <<-CR
        class SharedCache
          @@cache = {} of String => Int32

          def self.put(k : String, v : Int32)
            @@cache[k] = v
          end

          def self.read_a(k : String)
            @@cache[k]?
          end

          def self.read_b(k : String)
            @@cache[k]?
          end

          def self.read_c(k : String)
            @@cache[k]?
          end

          def self.read_d(k : String)
            @@cache[k]?
          end

          def self.read_e(k : String)
            @@cache[k]?
          end

          def self.read_f(k : String)
            @@cache[k]?
          end
        end

        workers = Fiber::ExecutionContext::Parallel.new("workers", 4)
        workers.spawn { SharedCache.put("a", 1) }
        workers.spawn { SharedCache.read_a("a") }
        workers.spawn { SharedCache.read_b("a") }
        workers.spawn { SharedCache.read_c("a") }
        workers.spawn { SharedCache.read_d("a") }
        workers.spawn { SharedCache.read_e("a") }
        workers.spawn { SharedCache.read_f("a") }
        CR

      clustered = audit_crystal_source(source, cluster: true, verbose: false)
      cc = clustered.select { |f| f.state_root == "SharedCache::@@cache" }
      cc.size.should eq(1)
      cc.first.suppressed_sites_count.should eq(5)
      cc.first.suggested_fix.should contain("Sync::RWLock")

      expanded = audit_crystal_source(source, cluster: true, verbose: true)
      ec = expanded.select { |f| f.state_root == "SharedCache::@@cache" }
      ec.size.should eq(6)
    end
  end

  describe "Negative 1: SE-0414 safe disconnected Channel#send" do
    it "emits 0 warnings in tuned mode and flags raw transfer when region_decay is disabled" do
      source = <<-CR
        def produce_once(ch : Channel(Array(UInt8)))
          buf = Array(UInt8).new(16, 0_u8)
          buf << 42_u8
          ch.send(buf)
        end

        ch = Channel(Array(UInt8)).new(4)
        workers = Fiber::ExecutionContext::Parallel.new("workers", 2)
        workers.spawn do
          payload = ch.receive
          payload[0] = 99_u8
        end
        produce_once(ch)
        CR

      tuned = audit_crystal_source(source, region_decay: true)
      tuned.should be_empty

      raw = audit_crystal_source(source, region_decay: false, cluster: false)
      raw.should_not be_empty
    end
  end

  describe "Negative 2: Pre-spawn boot setup" do
    it "emits 0 warnings for AppConfig.routes written before Parallel spawn and read-only after" do
      source = <<-CR
        module AppConfig
          class_property routes = {} of String => String
        end

        AppConfig.routes["/health"] = "ok"
        AppConfig.routes["/metrics"] = "prom"

        workers = Fiber::ExecutionContext::Parallel.new("http", 4)
        4.times do
          workers.spawn do
            puts AppConfig.routes["/health"]?
          end
        end
        CR

      tuned = audit_crystal_source(source, boot_filter: true)
      tuned.select { |f| f.state_root.includes?("routes") }.should be_empty

      raw = audit_crystal_source(source, boot_filter: false, cluster: false)
      raw.select { |f| f.state_root.includes?("routes") }.should_not be_empty
    end
  end

  describe "Negative 3: ExecutionContext::Isolated and Concurrent scoping" do
    it "emits 0 warnings for mutable state accessed solely inside ExecutionContext::Isolated" do
      source = <<-CR
        class IsoState
          def initialize
            @count = 0_i64
            @map = {} of String => Int32
          end

          def tick
            @count += 1_i64
            Fiber.yield
            @map["k"] = @count.to_i32
          end
        end

        iso = Fiber::ExecutionContext::Isolated.new("iso") do
          st = IsoState.new
          st.tick
        end
        iso.wait
        CR

      findings = audit_crystal_source(source)
      findings.should be_empty
    end

    it "suppresses tearing in ExecutionContext::Concurrent without yield, but emits MT005 on CanYield mid-mutation" do
      no_yield_src = <<-CR
        class CoopNoYield
          @value : String | Int64

          def initialize
            @value = 0_i64
          end

          def step_a
            @value = "hello"
          end

          def step_b
            @value = 42_i64
          end
        end

        state = CoopNoYield.new
        coop = Fiber::ExecutionContext::Concurrent.new("coop")
        coop.spawn { state.step_a }
        coop.spawn { state.step_b }
        CR

      no_yield_findings = audit_crystal_source(no_yield_src)
      no_yield_findings.should be_empty

      yield_src = <<-CR
        class CoopWithYield
          @value : String | Int64

          def initialize
            @value = 0_i64
          end

          def mutate_across_yield
            @value = "start"
            Fiber.yield
            @value = 99_i64
          end
        end

        state = CoopWithYield.new
        coop = Fiber::ExecutionContext::Concurrent.new("coop")
        2.times do
          coop.spawn { state.mutate_across_yield }
        end
        CR

      yield_findings = audit_crystal_source(yield_src)
      yield_findings.select { |f| f.rule_id.in?("MT001", "MT002", "MT003", "MT004") }.should be_empty
      mt005 = yield_findings.select { |f| f.rule_id == "MT005" }
      mt005.size.should eq(1)
      mt005.first.migration_tier.should eq("Tier3_CooperativeYield")
      mt005.first.context_mode.should eq("Concurrent")
    end

    it "emits 0 findings for strictly FiberLocal class that never escapes to spawn/Channel/shared root" do
      local_src = <<-CR
        class LocalScratch
          def initialize
            @map = {} of String => Int32
            @counter = 0_u32
          end

          def run
            @map["k"] = 1
            @counter += 1_u32
            Fiber.yield
            @map["k"]?
          end
        end

        scratch = LocalScratch.new
        scratch.run
        workers = Fiber::ExecutionContext::Parallel.new("workers", 2)
        workers.spawn { 1 + 1 }
        CR

      findings = audit_crystal_source(local_src)
      findings.should be_empty
    end
  end

  describe "JSONL telemetry and line-insensitive baseline ratchet" do
    it "emits 14-field JSONL records and ratchets net-new findings across shifted line numbers" do
      base_source = <<-CR
        require "sync/mutex"

        class Store
          def initialize
            @lock = Sync::Mutex.new
            @size = 0_u32
          end

          def push
            @lock.synchronize { @size += 1_u32 }
          end

          def empty?
            @size == 0_u32
          end
        end

        s = Store.new
        w = Fiber::ExecutionContext::Parallel.new("w", 2)
        w.spawn { s.push }
        w.spawn { s.empty? }
        CR

      shifted_source = ("\n" * 20) + base_source
      regressed_source = shifted_source + <<-CR

        class ExtraStore
          def initialize
            @lock = Sync::Mutex.new
            @count = 0_u32
          end

          def inc
            @lock.synchronize { @count += 1_u32 }
          end

          def zero?
            @count == 0_u32
          end
        end

        es = ExtraStore.new
        w.spawn { es.inc }
        w.spawn { es.zero? }
        CR

      with_temp_app_dir(base_source) do |dir, path|
        baseline_path = File.join(dir, ".teinaguard-baseline.json")
        jsonl_path = File.join(dir, "out.jsonl")

        rc_init = CrystalVerifier::CLI.run([
          "sweep", path,
          "--repo=demo",
          "--commit=abc1234",
          "--format=jsonl",
          "--init-baseline=#{baseline_path}",
          "-o", jsonl_path,
        ])
        rc_init.should eq(0)
        File.exists?(baseline_path).should be_true

        lines = File.read_lines(jsonl_path).reject(&.empty?)
        lines.size.should eq(1)
        obj = JSON.parse(lines.first).as_h
        %w[
          repo commit fingerprint rule_id migration_tier state_root
          context_mode locks_on_write locks_on_read effects
          witness_write witness_conflict suppressed_sites_count suggested_fix
        ].each do |k|
          obj.has_key?(k).should be_true
        end
        obj["repo"].as_s.should eq("demo")
        obj["commit"].as_s.should eq("abc1234")
        obj["fingerprint"].as_s.size.should eq(64)

        bjson = JSON.parse(File.read(baseline_path)).as_h
        entries = bjson["entries"].as_a
        entries.size.should eq(1)
        entry = entries.first.as_h
        entry.has_key?("line").should be_false
        entry["fingerprint"].as_s.should eq(obj["fingerprint"].as_s)

        # Shifted lines -> 0 net-new findings -> exit 0
        File.write(path, shifted_source)
        rc_shifted = CrystalVerifier::CLI.run([
          "sweep", path,
          "--format=jsonl",
          "--baseline=#{baseline_path}",
          "-o", jsonl_path,
        ])
        rc_shifted.should eq(0)
        File.read_lines(jsonl_path).reject(&.empty?).should be_empty

        # Net-new bug -> 1 net-new finding -> exit 1
        File.write(path, regressed_source)
        rc_reg = CrystalVerifier::CLI.run([
          "sweep", path,
          "--format=jsonl",
          "--baseline=#{baseline_path}",
          "-o", jsonl_path,
        ])
        rc_reg.should eq(1)
        File.read_lines(jsonl_path).reject(&.empty?).size.should eq(1)
      end
    end
  end
end
