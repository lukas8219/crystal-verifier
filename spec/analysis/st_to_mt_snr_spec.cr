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
  asymmetric_only : Bool = false,
  library_mode : Bool = false,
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
      asymmetric_only: asymmetric_only,
      library_mode: library_mode,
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

  describe "P8.1: Closed-world dead-method pruning" do
    it "prunes uncalled spec-reset helpers and does not let typed calls revive sibling setters" do
      source = <<-CR
        class ServerConfig
          class_property instance = new
          getter port : Int32

          def initialize
            @port = 8080
          end

          def clear
            @port = 3000
          end

          def reset_all
            clear
          end
        end

        class WorkerLike
          property bid : String?

          def initialize
            @bid = nil
          end
        end

        class JobLike
          property bid : String?

          def initialize
            @bid = nil
          end
        end

        class AppServer
          def serve(w : WorkerLike, j : JobLike)
            arr = ["a"]
            arr.clear
            w.bid = "b1"
            puts ServerConfig.instance.port
            puts j.bid
          end
        end

        srv = AppServer.new
        w = WorkerLike.new
        j = JobLike.new
        spawn do
          srv.serve(w, j)
        end
        CR

      tuned = audit_crystal_source(source, boot_filter: true, extra_shared_roots: ["AppServer", "ServerConfig", "JobLike"])
      tuned.select { |f| f.state_root == "ServerConfig#@port" }.should be_empty
      tuned.select { |f| f.state_root == "JobLike#@bid" }.should be_empty

      unfiltered = audit_crystal_source(source, boot_filter: false, extra_shared_roots: ["AppServer", "ServerConfig", "JobLike"])
      unfiltered.select { |f| f.state_root == "ServerConfig#@port" }.should_not be_empty
    end
  end

  describe "P8.2: Constructor-only helper immutability" do
    it "treats private helpers called only from initialize as init-only, but flags them when also called concurrently" do
      safe_source = <<-CR
        class RedisConfigLike
          getter host : String

          def initialize(raw : String)
            @host = "localhost"
            initialize_from_env(raw)
          end

          private def initialize_from_env(raw : String)
            @host = raw
          end
        end

        cfg = RedisConfigLike.new("redis.local")
        spawn { puts cfg.host }
        spawn { puts cfg.host }
        CR

      unsafe_source = <<-CR
        class RedisConfigLike
          getter host : String

          def initialize(raw : String)
            @host = "localhost"
            initialize_from_env(raw)
          end

          def reconfigure(raw : String)
            initialize_from_env(raw)
          end

          private def initialize_from_env(raw : String)
            @host = raw
          end
        end

        cfg = RedisConfigLike.new("redis.local")
        spawn { cfg.reconfigure("other") }
        spawn { puts cfg.host }
        CR

      audit_crystal_source(safe_source, extra_shared_roots: ["RedisConfigLike"]).select { |f| f.state_root.includes?("RedisConfigLike#@host") }.should be_empty
      audit_crystal_source(unsafe_source, extra_shared_roots: ["RedisConfigLike"]).select { |f| f.state_root.includes?("RedisConfigLike#@host") }.should_not be_empty
    end
  end

  describe "P8.3: Cross-module lock propagation and Sync::Exclusive confinement" do
    it "propagates @policy_lock across included modules and keeps Sync::Exclusive payloads confined" do
      source = <<-CR
        require "sync/mutex"
        require "sync/exclusive"

        module PolicyLike
          def initialize_policy
            @policy_lock = Sync::Mutex.new
          end

          def apply_policy(val : Int32)
            @policy_lock.synchronize do
              stage_policy(val)
            end
          end
        end

        class QueueLike
          include PolicyLike

          def initialize
            @policy_lock = Sync::Mutex.new
            @staged = 0
          end

          def stage_policy(val : Int32)
            @staged = val
          end
        end

        class BatchLike
          getter items : Array(Int32)

          def initialize
            @items = [] of Int32
          end

          def add_item(x : Int32)
            @items << x
          end
        end

        class PersisterLike
          def initialize
            @pending = Sync::Exclusive(BatchLike).new(BatchLike.new)
          end

          def enqueue(x : Int32)
            @pending.lock do |b|
              b.add_item(x)
            end
          end
        end

        q = QueueLike.new
        p = PersisterLike.new
        spawn { q.apply_policy(1) }
        spawn { q.apply_policy(2) }
        spawn { p.enqueue(10) }
        spawn { p.enqueue(20) }
        CR

      findings = audit_crystal_source(source, extra_shared_roots: ["QueueLike", "PersisterLike"])
      findings.select { |f| f.state_root == "QueueLike#@staged" }.should be_empty
      findings.select { |f| f.state_root == "BatchLike#@items" }.should be_empty
    end
  end

  describe "P8.4: Closure-captured local Mutex correlation" do
    it "suppresses double-spawn capture when guarded by the same captured local Mutex and flags unlocked or disjoint locks" do
      safe_source = <<-CR
        require "sync/mutex"

        class NotifierLike
          def run
            to_notify = {} of String => Int32
            mu = Sync::Mutex.new
            spawn do
              mu.synchronize do
                to_notify["a"] = 1
              end
            end
            spawn do
              mu.synchronize do
                to_notify.clear
              end
            end
          end
        end

        n = NotifierLike.new
        spawn { n.run }
        CR

      unlocked_source = <<-CR
        require "sync/mutex"

        class NotifierLike
          def run
            to_notify = {} of String => Int32
            mu = Sync::Mutex.new
            spawn do
              mu.synchronize do
                to_notify["a"] = 1
              end
            end
            spawn do
              to_notify.clear
            end
          end
        end

        n = NotifierLike.new
        spawn { n.run }
        CR

      disjoint_source = <<-CR
        require "sync/mutex"

        class NotifierLike
          def run
            to_notify = {} of String => Int32
            mu1 = Sync::Mutex.new
            mu2 = Sync::Mutex.new
            spawn do
              mu1.synchronize do
                to_notify["a"] = 1
              end
            end
            spawn do
              mu2.synchronize do
                to_notify.clear
              end
            end
          end
        end

        n = NotifierLike.new
        spawn { n.run }
        CR

      audit_crystal_source(safe_source).select { |f| f.state_root.includes?("to_notify") }.should be_empty
      audit_crystal_source(unlocked_source).select { |f| f.rule_id == "MT001" && f.state_root.includes?("to_notify") }.should_not be_empty
      audit_crystal_source(disjoint_source).select { |f| f.rule_id == "MT001" && f.state_root.includes?("to_notify") }.should_not be_empty
    end
  end

  describe "P8.5: Per-request DTO and exclusive pool-checkout escape precision" do
    it "keeps local DTOs serialized via to_json/pure getters and DB::Pool payloads non-shared" do
      source = <<-CR
        module DB
          class Pool(T)
            def initialize(@item : T)
            end

            def checkout : T
              @item
            end
          end
        end

        class PooledClient
          property timeout : Int32
          property host : String

          def initialize
            @timeout = 30
            @host = "localhost"
          end

          def configure(host : String)
            @host = host
          end
        end

        class VideoLike
          getter id : String

          def initialize(@id : String)
          end

          def to_json : String
            @id
          end

          def touch
            @id = "changed"
          end
        end

        class RequestHandler
          def initialize
            @pool = DB::Pool(PooledClient).new(PooledClient.new)
          end

          def handle(id : String)
            v = VideoLike.new(id)
            puts v.id
            puts v.to_json
            c = @pool.checkout
            c.timeout = 10
            c.configure("example.com")
          end
        end

        h = RequestHandler.new
        spawn { h.handle("abc") }
        spawn { h.handle("def") }
        CR

      findings = audit_crystal_source(source, extra_shared_roots: ["RequestHandler"])
      findings.select { |f| f.state_root.starts_with?("VideoLike#") }.should be_empty
      findings.select { |f| f.state_root.starts_with?("PooledClient#") }.should be_empty
    end
  end

  describe "P8.6: MT006 lock-cycle attribution and asymmetric-first ranking" do
    it "populates MT006 state_root/methods, sorts asymmetric findings first, and filters via asymmetric_only" do
      source = <<-CR
        require "sync/mutex"

        class BrokerLike
          def initialize
            @a = Sync::Mutex.new
            @b = Sync::Mutex.new
            @size = 0_u32
            @free = 0_u32
          end

          def first_order
            @a.synchronize do
              @b.synchronize do
                @size += 1_u32
              end
            end
          end

          def second_order
            @b.synchronize do
              @a.synchronize do
                @size += 1_u32
              end
            end
          end

          def size_unlocked : UInt32
            @size
          end

          def bump_free
            @free += 1_u32
          end

          def read_free : UInt32
            @free
          end
        end

        bk = BrokerLike.new
        spawn { bk.first_order }
        spawn { bk.second_order }
        spawn { bk.size_unlocked }
        spawn { bk.bump_free }
        spawn { bk.read_free }
        CR

      all = audit_crystal_source(source, extra_shared_roots: ["BrokerLike"])
      mt006 = all.find { |f| f.rule_id == "MT006" }
      mt006.should_not be_nil
      mt006.not_nil!.state_root.should contain("BrokerLike#")
      mt006.not_nil!.state_root.should contain("@a")
      mt006.not_nil!.state_root.should contain("@b")
      mt006.not_nil!.witness_write.method.should_not eq("<unknown>")

      # Asymmetric finding (`@size`) must sort before non-asymmetric `@free` inside Tier1.
      size_idx = all.index { |f| f.rule_id == "MT001" && f.state_root == "BrokerLike#@size" }
      free_idx = all.index { |f| f.rule_id == "MT001" && f.state_root == "BrokerLike#@free" }
      size_idx.should_not be_nil
      free_idx.should_not be_nil
      size_idx.not_nil!.should be < free_idx.not_nil!

      asym = audit_crystal_source(source, extra_shared_roots: ["BrokerLike"], asymmetric_only: true)
      asym.should_not be_empty
      asym.all? { |f| !f.locks_on_write.empty? && f.locks_on_read.empty? }.should be_true
      asym.any? { |f| f.state_root == "BrokerLike#@size" }.should be_true
      asym.any? { |f| f.state_root == "BrokerLike#@free" }.should be_false
    end
  end

  describe "P8.7: Stdlib HTTP::StaticFileHandler hook liveness and single-site global collection writes" do
    it "emits MT002 for a single steady-state write site mutating a class Hash inside an HTTP::StaticFileHandler subclass" do
      source = <<-CR
        require "http/server/handler"
        require "http/server/handlers/static_file_handler"

        class AssetsHandlerLike < HTTP::StaticFileHandler
          @@cached_files = {} of String => Bytes

          private def serve_file(context : HTTP::Server::Context, file_path : String)
            @@cached_files[file_path] = Bytes.empty
          end
        end

        handler = AssetsHandlerLike.new(".")
        spawn { puts handler.class }
        CR

      findings = audit_crystal_source(source, boot_filter: true)
      mt002 = findings.find { |f| f.rule_id == "MT002" && f.state_root.includes?("AssetsHandlerLike::@@cached_files") }
      mt002.should_not be_nil
    end
  end

  describe "P9.1: LockGraph resets held locks across spawn boundaries" do
    it "does not report a false MT006 cycle through spawn while preserving same-fiber AB-BA detection" do
      safe_spawn_source = <<-CR
        require "sync/mutex"

        class SessionLike
          def initialize
            @client_lock = Sync::Mutex.new
            @msg_store_lock = Sync::Mutex.new
            @count = 0
          end

          def client_attach
            @client_lock.synchronize do
              @msg_store_lock.synchronize { @count += 1 }
            end
          end

          def publish
            @msg_store_lock.synchronize do
              ensure_loop
            end
          end

          private def ensure_loop
            spawn detach, name: "worker"
          end

          def detach
            @client_lock.synchronize { @count += 1 }
          end
        end

        s = SessionLike.new
        spawn { s.client_attach }
        spawn { s.publish }
        CR

      findings = audit_crystal_source(safe_spawn_source, extra_shared_roots: ["SessionLike"])
      findings.select { |f| f.rule_id == "MT006" }.should be_empty
    end
  end

  describe "P9.2: LockPropagation skips init-only helpers for 2-hop propagation" do
    it "propagates @lock across append -> compact -> adopt when load is init-only" do
      source = <<-CR
        require "sync/mutex"

        class LogLike
          def initialize
            @lock = Sync::Mutex.new
            @mfile = 0
            load_log
          end

          private def load_log
            compact
          end

          def append(v : Int32)
            @lock.synchronize do
              compact
            end
          end

          private def compact
            adopt(1)
          end

          private def adopt(x : Int32)
            @mfile = x
          end
        end

        log = LogLike.new
        spawn { log.append(1) }
        spawn { log.append(2) }
        CR

      findings = audit_crystal_source(source, extra_shared_roots: ["LogLike"])
      findings.select { |f| f.state_root == "LogLike#@mfile" }.should be_empty
    end
  end

  describe "P9.3 & P9.4: Interprocedural boot dominator, concurrent callbacks, and --library-mode" do
    it "suppresses Config#setup before server.listen while flagging captured Deque/Array in ws callback" do
      source = <<-CR
        require "deque"

        class FakeServer
          def listen
            spawn { handle_forever }
          end

          def handle_forever
          end
        end

        class ConfigLike
          getter port : Int32
          getter ready : Bool

          def initialize
            @port = 3000
            @ready = false
          end

          def setup
            @port = 8080
            @ready = true
          end
        end

        def ws(path : String, &block : String -> Nil)
          block
        end

        def run_app(cfg : ConfigLike)
          run_app(cfg, 8080)
        end

        def run_app(cfg : ConfigLike, port : Int32)
          cfg.setup
          srv = FakeServer.new
          srv.listen
        end

        cfg = ConfigLike.new
        messages = Deque(String).new
        sockets = [] of String

        ws "/" do |msg|
          messages.push(msg)
          messages.each { |m| puts m }
          sockets.push(msg)
          sockets.delete(msg)
        end

        run_app(cfg)
        CR

      findings = audit_crystal_source(source, boot_filter: true, extra_shared_roots: ["ConfigLike"])
      findings.select { |f| f.state_root.starts_with?("ConfigLike#") }.should be_empty
      findings.any? { |f| f.rule_id == "MT002" && f.state_root.ends_with?(":messages") }.should be_true
      findings.any? { |f| f.rule_id == "MT002" && f.state_root.ends_with?(":sockets") }.should be_true
    end

    it "retains uncalled public methods when library_mode is enabled" do
      source = <<-CR
        class LibCache
          def initialize
            @entries = {} of String => Int32
          end

          def put(k : String, v : Int32)
            @entries[k] = v
          end

          def get(k : String) : Int32?
            @entries[k]?
          end
        end

        c = LibCache.new
        spawn { puts c.class }
        CR

      closed = audit_crystal_source(source, boot_filter: true, library_mode: false, extra_shared_roots: ["LibCache"])
      closed.select { |f| f.state_root == "LibCache#@entries" }.should be_empty

      lib_mode = audit_crystal_source(source, boot_filter: true, library_mode: true, extra_shared_roots: ["LibCache"])
      lib_mode.any? { |f| f.rule_id == "MT002" && f.state_root == "LibCache#@entries" }.should be_true
    end
  end

  describe "P9.5: Owner-locked sub-object confinement and fresh-local DTO precision" do
    it "keeps strictly owner-locked sub-objects and fresh local DTOs non-shared" do
      source = <<-CR
        require "sync/mutex"

        class CoreLike
          property term : Int64
          property votes : Array(Int32)

          def initialize
            @term = 0_i64
            @votes = [] of Int32
          end

          def advance
            @term += 1_i64
            @votes << 1
          end
        end

        class NodeLike
          def initialize
            @core_lock = Sync::Mutex.new
            @core = CoreLike.new
          end

          private def step(&)
            @core_lock.synchronize do
              yield
            end
          end

          def tick
            step do
              @core.advance
            end
          end
        end

        class RequestLike
          property session : String

          def initialize
            @session = ""
          end

          def mark(s : String)
            @session = s
          end
        end

        class HandlerLike
          def handle(s : String)
            req = RequestLike.new
            req.mark(s)
            puts req.session
          end
        end

        n = NodeLike.new
        h = HandlerLike.new
        spawn { n.tick }
        spawn { h.handle("abc") }
        CR

      findings = audit_crystal_source(source, extra_shared_roots: ["NodeLike", "HandlerLike"])
      findings.select { |f| f.state_root.starts_with?("CoreLike#") }.should be_empty
      findings.select { |f| f.state_root.starts_with?("RequestLike#") }.should be_empty
    end
  end

  describe "P13: lexical yield, value structs, Serializable fixes, and overload boot barrier" do
    it "ignores lexical block yield for MT005, skips value structs, avoids Atomic on Serializable, and keeps MT005 fix lock-safe" do
      sp = CIR::Span.new("app.cr", 1, 1)
      # 1. Lexical block yield must NOT emit MT005
      source_lex = <<-CR
        class BlockYielder
          def initialize
            @val = 0
          end

          def with_item(&)
            @val = 1
            yield
            @val = 2
          end
        end

        by = BlockYielder.new
        spawn { by.with_item { 1 } }
        spawn { by.with_item { 2 } }
        CR
      findings_lex = audit_crystal_source(source_lex, extra_shared_roots: ["BlockYielder"])
      findings_lex.select { |f| f.rule_id == "MT005" }.should be_empty

      # 2. Value struct must NOT emit MT001
      source_struct = <<-CR
        struct ValueCfg
          property port : Int32
          property host : String

          def initialize
            @port = 80
            @host = "localhost"
          end
        end

        cfg = ValueCfg.new
        spawn { cfg.port = 81 }
        spawn { puts cfg.port }
        CR
      findings_struct = audit_crystal_source(source_struct, extra_shared_roots: ["ValueCfg"])
      findings_struct.select { |f| f.state_root.starts_with?("ValueCfg#") }.should be_empty

      # 3. JSON::Serializable fix must prefer Sync::Mutex over Atomic
      fix_ser = CrystalVerifier::Analysis::StToMtAuditor.compute_suggested_fix(
        state_type: "Int32",
        is_lazy_memoization: false,
        critical_section_can_yield: false,
        all_mutations_simple_scalar: true,
        read_site_count: 1,
        write_site_count: 1,
        prefer_mutex_over_atomic: true,
      )
      fix_ser.should contain("Sync::Mutex#synchronize")
      fix_ser.should_not contain("Use `Atomic(Int32)`")

      # 4. MT005 fix must NOT tell users to hold Sync::Mutex across CanYield
      source_mt005 = <<-CR
        class YieldMutator
          def initialize
            @val = 0
          end

          def run
            @val = 1
            Fiber.yield
            @val = 2
          end
        end

        ym = YieldMutator.new
        spawn { ym.run }
        spawn { ym.run }
        CR
      mt005 = audit_crystal_source(source_mt005, extra_shared_roots: ["YieldMutator"]).select { |f| f.rule_id == "MT005" }
      mt005.size.should eq(1)
      mt005.first.suggested_fix.should contain("avoid holding `Sync::Mutex` across I/O")
    end

    it "partitions multi-overload bootstrap chains before server.listen while keeping on_terminate callbacks concurrent" do
      sp = CIR::Span.new("srv.cr", 1, 1)
      td_cfg = CIR::TypeDef.new(
        name: "App::Cfg",
        kind: CIR::TypeKind::Class,
        fields: [
          CIR::Field.new("@boot_pos", "Int32"),
          CIR::Field.new("@running", "Bool"),
        ],
        span: sp,
      )
      fn_main = CIR::Function.new(
        id: "<main>", owner: "", name: "<main>", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect, is_main: true,
        body: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "run", target: CIR::Expr.new(kind: "const", type_name: "App", name: "App", span: sp), span: sp), span: sp)],
        span: sp,
      )
      fn_run0 = CIR::Function.new(
        id: "App.run", owner: "App", name: "run", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect,
        body: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "run", target: CIR::Expr.new(kind: "const", type_name: "App", name: "App", span: sp), args: [CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(80_i64), span: sp)], span: sp), span: sp)],
        span: sp,
      )
      fn_run1 = CIR::Function.new(
        id: "App.run@1", owner: "App", name: "run", params: [CIR::Param.new("port", "Int32")], return_type: "Nil", effects: [] of CIR::Effect,
        body: [
          CIR::Stmt.new(kind: "assign", target: "cfg", expr: CIR::Expr.new(kind: "call", type_name: "Unknown", name: "config", target: CIR::Expr.new(kind: "const", type_name: "App", name: "App", span: sp), span: sp), span: sp),
          CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "setup", target: CIR::Expr.new(kind: "var", type_name: "Unknown", name: "cfg", span: sp), span: sp), span: sp),
          CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "on_terminate", target: CIR::Expr.new(kind: "const", type_name: "Process", name: "Process", span: sp), inlined_block: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "stop", target: CIR::Expr.new(kind: "const", type_name: "App", name: "App", span: sp), span: sp), span: sp)], span: sp), span: sp),
          CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "listen", target: CIR::Expr.new(kind: "var", type_name: "HTTP::Server", name: "server", span: sp), span: sp), span: sp),
        ],
        span: sp,
      )
      fn_cfg = CIR::Function.new(
        id: "App.config", owner: "App", name: "config", params: [] of CIR::Param, return_type: "App::Cfg", effects: [] of CIR::Effect,
        body: [] of CIR::Stmt, span: sp,
      )
      fn_setup = CIR::Function.new(
        id: "App::Cfg#setup", owner: "App::Cfg", name: "setup", params: [] of CIR::Param, return_type: "Nil", effects: [CIR::Effect::LocalMut],
        body: [CIR::Stmt.new(kind: "ivar_assign", target: "@boot_pos", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(1_i64), span: sp), span: sp)],
        span: sp,
      )
      fn_stop = CIR::Function.new(
        id: "App.stop", owner: "App", name: "stop", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect,
        body: [] of CIR::Stmt, span: sp,
      )
      mod = CIR::Module.new(
        entrypoint: "srv.cr",
        drift_hash: "0" * 64,
        types: [td_cfg],
        functions: [fn_main, fn_run0, fn_run1, fn_cfg, fn_setup, fn_stop],
      )
      ec = CrystalVerifier::Analysis::ExecutionContextAnalyzer.new(mod).analyze
      ec.boot_only_fns.includes?("App::Cfg#setup").should be_true
      ec.concurrent_reachable_fns.includes?("App.stop").should be_true
    end

    it "P14: handles standalone barrier roots with nested barrier blocks, ::INSTANCE boot calls, and non-escaping request DTOs" do
      sp = CIR::Span.new("m.cr", 1, 1)
      # Standalone barrier root M.start with Time.measure { setup; resize }
      fn_main = CIR::Function.new(
        id: "<main>", owner: "", name: "<main>", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect, is_main: true,
        body: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "run", target: CIR::Expr.new(kind: "const", type_name: "CLI", name: "CLI", span: sp), span: sp), span: sp)],
        span: sp,
      )
      fn_setup = CIR::Function.new(
        id: "M.setup", owner: "M", name: "setup", params: [] of CIR::Param, return_type: "Nil", effects: [CIR::Effect::SharedMut],
        body: [CIR::Stmt.new(kind: "assign", target: "@@routes", expr: CIR::Expr.new(kind: "lit_int", type_name: "Int32", value: JSON::Any.new(1_i64), span: sp), span: sp)],
        span: sp,
      )
      fn_start = CIR::Function.new(
        id: "M.start", owner: "M", name: "start", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect,
        body: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "measure",
              target: CIR::Expr.new(kind: "const", type_name: "Time", name: "Time", span: sp),
              inlined_block: [
                CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "setup", target: CIR::Expr.new(kind: "const", type_name: "M", name: "M", span: sp), span: sp), span: sp),
                CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "resize", target: CIR::Expr.new(kind: "const", type_name: "Fiber::ExecutionContext", name: "Fiber::ExecutionContext", span: sp), span: sp), span: sp),
              ],
              span: sp,
            ),
            span: sp,
          ),
        ],
        span: sp,
      )
      mod = CIR::Module.new(entrypoint: "m.cr", drift_hash: "0" * 64, types: [] of CIR::TypeDef, functions: [fn_main, fn_setup, fn_start])
      ec = CrystalVerifier::Analysis::ExecutionContextAnalyzer.new(mod).analyze
      ec.boot_only_fns.includes?("M.setup").should be_true

      # Per-request DTO parameter passed to shared handler must stay FiberLocal
      req_source = <<-CR
        class CookiesLike
          def initialize
            @jar = [] of String
          end

          def set(k : String)
            @jar << k
          end
        end

        class ReqHandler
          def handle(c : CookiesLike)
            c.set("sid")
          end
        end

        h = ReqHandler.new
        spawn do
          c = CookiesLike.new
          h.handle(c)
        end
        CR
      audit_crystal_source(req_source, extra_shared_roots: ["ReqHandler"]).select { |f| f.state_root.includes?("CookiesLike") }.should be_empty

      # Synchronous bare proc_literal inside a shared handler must NOT mark local DTO as Shared
      proc_source = <<-CR
        class CookiesLike
          def initialize
            @jar = [] of String
          end

          def set(k : String)
            @jar << k
          end
        end

        class ReqHandler
          def handle
            cookies = CookiesLike.new
            fn = -> { cookies.set("sid") }
            fn.call
          end
        end

        h = ReqHandler.new
        spawn { h.handle }
        CR
      audit_crystal_source(proc_source, extra_shared_roots: ["ReqHandler"]).select { |f| f.state_root.includes?("CookiesLike") }.should be_empty

      # ::INSTANCE singleton return type inference via CirDumper (including nested module path)
      singleton_src = <<-CR
        module Outer
          class Cfg
            INSTANCE = Cfg.new
            property port : Int32 = 3000

            def setup
              @port = 4000
            end
          end

          def self.config
            Cfg::INSTANCE
          end
        end

        Outer.config.setup
        CR
      tmp = File.tempfile("cv_p14_inst", ".cr") { |f| f.print(singleton_src) }
      begin
        analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp.path)
        smod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
        cfg_fn = smod.functions.find { |f| f.id == "Outer.config" }.not_nil!
        cfg_fn.return_type.should eq("Outer::Cfg")
      ensure
        tmp.delete
      end
    end
  end

  describe "P15: on_terminate callback, virtual + stripping, multi-field setter Mutex advice, and live witness preference" do
    it "marks Process.on_terminate callbacks as shared, strips trailing +, avoids Atomic on multi-field writers, and prefers live witnesses" do
      # 1. Virtual type `+` stripping & Serializable wording
      fix_plus = CrystalVerifier::Analysis::StToMtAuditor.compute_suggested_fix(
        state_type: "Hash(String, App::Config+)+",
        is_lazy_memoization: false,
        critical_section_can_yield: false,
        all_mutations_simple_scalar: false,
        read_site_count: 1,
        write_site_count: 1,
      )
      fix_plus.should eq("Protect all reads and writes with `Sync::Exclusive(Hash(String, App::Config))#lock` or `Sync::Mutex#synchronize`.")

      fix_ser = CrystalVerifier::Analysis::StToMtAuditor.compute_suggested_fix(
        state_type: "Int32",
        is_lazy_memoization: false,
        critical_section_can_yield: false,
        all_mutations_simple_scalar: false,
        read_site_count: 1,
        write_site_count: 1,
        prefer_mutex_over_atomic: true,
      )
      fix_ser.should contain("YAML")
      fix_ser.should contain("Sync::Mutex#synchronize")

      # 2. Process.on_terminate callback marks mutated state shared
      term_src = <<-CR
        class ServerState
          INSTANCE = ServerState.new
          property running : Bool = false
          property extra : Int32 = 0

          def initialize
            @lock = Sync::Mutex.new
          end

          def stop
            @lock.synchronize do
              @running = false
            end
          end

          def alive? : Bool
            @running
          end
        end

        def setup_signal
          Process.on_terminate do
            ServerState::INSTANCE.stop
          end
        end

        setup_signal
        spawn { puts ServerState::INSTANCE.alive? }
        CR
      findings_term = audit_crystal_source(term_src)
      findings_term.any? { |f| f.state_root == "ServerState#@running" }.should be_true

      # 3. Multi-field setter avoids Atomic(Bool)
      multi_src = <<-CR
        class SrvCfg
          def initialize
            @enabled = false
            @mw = [] of String
          end

          def enabled=(v : Bool)
            @enabled = v
            @mw << "m"
          end

          def enabled? : Bool
            @enabled
          end
        end

        s = SrvCfg.new
        spawn { s.enabled = true }
        spawn { puts s.enabled? }
        CR
      enabled_f = audit_crystal_source(multi_src, extra_shared_roots: ["SrvCfg"]).find { |f| f.state_root == "SrvCfg#@enabled" }.not_nil!
      enabled_f.suggested_fix.should_not contain("Atomic(Bool)")
      enabled_f.suggested_fix.should contain("Sync::Mutex#synchronize")

      # 4. Live hot-path witness beats load_default_* / load_from_* helper even when the helper is a write
      witness_src = <<-CR
        class RegistryLike
          def initialize
            @lock = Sync::Mutex.new
            @items = {} of String => Int32
          end

          def register(k : String, v : Int32)
            @lock.synchronize do
              @items[k] = v
            end
          end

          def load_from_disk(k : String)
            @items[k] = 0
          end

          def lookup(k : String) : Int32?
            @items[k]?
          end
        end

        r = RegistryLike.new
        spawn { r.register("a", 1) }
        spawn { puts r.lookup("a") }
        spawn { r.load_from_disk("b") }
        CR
      reg_f = audit_crystal_source(witness_src, extra_shared_roots: ["RegistryLike"]).find { |f| f.state_root == "RegistryLike#@items" }.not_nil!
      reg_f.witness_conflict.method.should eq("lookup")
    end
  end

  describe "callback block-parameter scoping and const: mutable collection parity" do
    it "does not mark per-invocation callback block params as shared while still catching outer captures and nested spawns" do
      src = <<-CR
        class ScratchBuf
          def initialize
            @data = [] of String
          end

          def append(v : String)
            @data << v
          end
        end

        class FrameCtx
          property scratch : ScratchBuf

          def initialize
            @scratch = ScratchBuf.new
          end
        end

        class Emitter
          def on_message(&block : FrameCtx ->)
          end
        end

        emitter = Emitter.new
        shared_log = [] of String

        emitter.on_message do |ctx|
          ctx.scratch.append("local")
          shared_log << "event"
        end
        CR

      findings = audit_crystal_source(src)
      findings.any? { |f| f.state_root == "ScratchBuf#@data" }.should be_false
      findings.any? { |f| f.state_root == "<main>:shared_log" }.should be_true

      nested_spawn_src = <<-CR
        class JobBag
          def initialize
            @items = [] of String
          end

          def add(v : String)
            @items << v
          end
        end

        class WorkerHost
          def on_message(&block : JobBag ->)
          end
        end

        host = WorkerHost.new
        host.on_message do |bag|
          spawn { bag.add("a") }
          spawn { bag.add("b") }
        end
        CR

      nested_findings = audit_crystal_source(nested_spawn_src)
      nested_findings.any? { |f| f.state_root == "JobBag#@items" }.should be_true
    end

    it "flags mutated const collections as MT002 and stays quiet on read-only const collections" do
      src = <<-CR
        MUT_REGISTRY = [] of String
        READ_ONLY_LIST = ["alpha", "beta"]

        class Coordinator
          def add_entry(v : String)
            MUT_REGISTRY.push(v)
          end

          def allowed?(v : String) : Bool
            READ_ONLY_LIST.includes?(v)
          end
        end

        c = Coordinator.new
        spawn { c.add_entry("x") }
        spawn { puts c.allowed?("alpha") }
        CR

      findings = audit_crystal_source(src, extra_shared_roots: ["Coordinator"])
      findings.any? { |f| f.rule_id == "MT002" && f.state_root == "const:MUT_REGISTRY" }.should be_true
      findings.any? { |f| f.state_root.includes?("READ_ONLY_LIST") }.should be_false
    end

    it "does not mark a shadowed callback block_param as escaping an outer local in EscapeAnalyzer" do
      sp = CIR::Span.new("app.cr", 1, 1)
      fn = CIR::Function.new(
        id: "run_cb",
        owner: "Main",
        name: "run_cb",
        params: [] of CIR::Param,
        return_type: "Nil",
        effects: [] of CIR::Effect,
        body: [
          CIR::Stmt.new(
            kind: "assign",
            target: "item",
            expr: CIR::Expr.new(kind: "call", type_name: "String", name: "new", span: sp),
            span: sp,
          ),
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "connect_listen",
              block_params: ["item"],
              inlined_block: [
                CIR::Stmt.new(
                  kind: "expr",
                  expr: CIR::Expr.new(
                    kind: "call",
                    type_name: "Nil",
                    name: "puts",
                    args: [CIR::Expr.new(kind: "var", type_name: "String", name: "item", span: sp)],
                    span: sp,
                  ),
                  span: sp,
                ),
              ],
              span: sp,
            ),
            span: sp,
          ),
        ],
        span: sp,
      )
      mod = CIR::Module.new(entrypoint: "app.cr", drift_hash: "0" * 64, types: [] of CIR::TypeDef, functions: [fn])
      esc = CrystalVerifier::Analysis::EscapeAnalyzer.new(mod).analyze
      esc.escaped_local?("run_cb", "item").should be_false
    end
  end

  describe "A1: mutable constant collection roots" do
    it "reports MT002 races on mutable top-level and module-scoped Hash/Array constants while ignoring immutable constants" do
      source = <<-CR
        CACHE = {} of String => Int32
        IMMUT = {"a" => 1}

        class Worker
          def put(k : String, v : Int32)
            CACHE[k] = v
          end

          def get(k : String) : Int32?
            CACHE[k]?
          end

          def read_immut(k : String) : Int32?
            IMMUT[k]?
          end
        end

        w = Worker.new
        spawn { w.put("k", 1) }
        spawn { puts w.get("k") }
        spawn { puts w.read_immut("a") }
        CR

      findings = audit_crystal_source(source)
      findings.any? { |f| f.rule_id == "MT002" && f.state_root.starts_with?("const:") && f.state_root.includes?("CACHE") }.should be_true
      findings.any? { |f| f.state_root.includes?("IMMUT") }.should be_false
    end
  end

  describe "A2: relative Crystal::Path qualification and callback depth cap" do
    it "resolves relative receiver paths via enclosing namespace prefixes and traverses nested callbacks past depth 2" do
      sp = CIR::Span.new("app.cr", 1, 1)
      fn_main = CIR::Function.new(
        id: "<main>", owner: "", name: "<main>", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect, is_main: true,
        body: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "boot", target: CIR::Expr.new(kind: "const", type_name: "App::Routing", name: "App::Routing", span: sp), span: sp), span: sp)],
        span: sp,
      )
      fn_boot = CIR::Function.new(
        id: "App::Routing.boot", owner: "App::Routing", name: "boot", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect,
        body: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "step1", target: CIR::Expr.new(kind: "const", type_name: "Unknown", name: "Routes::Target", span: sp), span: sp), span: sp)],
        span: sp,
      )
      fn_s1 = CIR::Function.new(
        id: "App::Routes::Target.step1", owner: "App::Routes::Target", name: "step1", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect,
        body: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "step2", span: sp), span: sp)],
        span: sp,
      )
      fn_s2 = CIR::Function.new(
        id: "App::Routes::Target.step2", owner: "App::Routes::Target", name: "step2", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect,
        body: [CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "step3", span: sp), span: sp)],
        span: sp,
      )
      fn_s3 = CIR::Function.new(
        id: "App::Routes::Target.step3", owner: "App::Routes::Target", name: "step3", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect,
        body: [
          CIR::Stmt.new(
            kind: "expr",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Nil",
              name: "on_terminate",
              target: CIR::Expr.new(kind: "const", type_name: "Process", name: "Process", span: sp),
              inlined_block: [
                CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "call", type_name: "Nil", name: "handler", target: CIR::Expr.new(kind: "const", type_name: "App::Routes::Target", name: "App::Routes::Target", span: sp), span: sp), span: sp),
              ],
              span: sp,
            ),
            span: sp,
          ),
        ],
        span: sp,
      )
      fn_handler = CIR::Function.new(
        id: "App::Routes::Target.handler", owner: "App::Routes::Target", name: "handler", params: [] of CIR::Param, return_type: "Nil", effects: [] of CIR::Effect,
        body: [] of CIR::Stmt, span: sp,
      )
      mod = CIR::Module.new(
        entrypoint: "app.cr",
        drift_hash: "0" * 64,
        types: [] of CIR::TypeDef,
        functions: [fn_main, fn_boot, fn_s1, fn_s2, fn_s3, fn_handler],
      )
      ec = CrystalVerifier::Analysis::ExecutionContextAnalyzer.new(mod).analyze
      ec.live_fns.includes?("App::Routes::Target.step1").should be_true
      ec.concurrent_reachable_fns.includes?("App::Routes::Target.handler").should be_true
    end
  end

  describe "A8/FP1: callback block_params exclusion and captured outer mutable collection tracking" do
    it "excludes callback block parameters from shared state roots and flags captured outer mutable collections" do
      source = <<-CR
        class Listener
          def self.on_message(&block : Array(String) -> Nil)
            block.call([] of String)
          end
        end

        def run_listener
          clients = [] of String
          Listener.on_message do |event_items|
            event_items << "local"
            clients.each { |c| puts c }
          end
          clients << "conn1"
        end

        run_listener
        CR

      findings = audit_crystal_source(source)
      findings.any? { |f| f.state_root.includes?("event_items") }.should be_false
      findings.any? { |f| f.rule_id == "MT002" && f.state_root.ends_with?(":clients") }.should be_true
    end
  end
end
