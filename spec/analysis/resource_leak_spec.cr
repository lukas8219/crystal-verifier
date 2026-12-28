require "../spec_helper"
require "file_utils"
require "../../src/frontend"
require "../../src/analysis/resource_leak_analyzer"

private def analyze_resource_source(
  source : String,
  library_mode : Bool = true,
  cluster : Bool = false,
  include_deps : Bool = false,
) : Array(CrystalVerifier::Analysis::BugFinding)
  dir = File.tempname("cv_rl_")
  FileUtils.mkdir_p(dir)
  path = File.join(dir, "app.cr")
  File.write(path, source)
  begin
    analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
    CrystalVerifier::Analysis::ResourceLeakAnalyzer.new(
      mod,
      repo: "rl_spec",
      commit: "0",
      root_dir: dir,
      library_mode: library_mode,
      include_deps: include_deps,
      cluster: cluster,
    ).analyze
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe CrystalVerifier::Analysis::ResourceLeakAnalyzer do
  it "Pattern 1: flags unbounded resource-caching Hash default blocks and ignores safe ones" do
    source = <<-CR
      require "socket"
      require "sync/mutex"

      class CustomHandle
        def initialize(@name : String)
        end

        def close : Nil
        end
      end

      class CacheHolder
        def initialize
          @mu = Sync::Mutex.new
          @bad_files = Hash(String, File).new { |h, k| h[k] = File.new(k) }
          @bad_open = Hash(String, File).new { |h, k| h[k] = File.open(k) }
          @bad_custom = Hash(String, CustomHandle).new { |h, k| h[k] = CustomHandle.new(k) }
          @bad_locked = Hash(String, File).new do |h, k|
            @mu.synchronize do
              h[k] = File.new(k)
            end
          end
          @safe_block_form = Hash(String, String).new { |h, k| h[k] = File.open(k) { |f| f.gets_to_end } }
          @safe_memory = Hash(String, IO::Memory).new { |h, k| h[k] = IO::Memory.new(k) }
          @safe_ensured = Hash(String, String).new do |h, k|
            f = File.open(k)
            begin
              h[k] = f.gets_to_end
            ensure
              f.close
            end
          end
          @safe_plain = Hash(String, Array(Int32)).new { |h, k| h[k] = [] of Int32 }
        end

        def bad_socket_cache
          cache = Hash(String, TCPSocket).new { |h, k| h[k] = TCPSocket.new(k, 80) }
          cache.size
        end
      end

      holder = CacheHolder.new
      puts holder.bad_socket_cache
      CR

    findings = analyze_resource_source(source)
    p1 = findings.select { |f| f.category == "UNBOUNDED_RESOURCE_HASH_CACHE" }
    p1.all? { |f| f.rule_id == "BUG010" && f.severity == "high" }.should be_true

    state_roots = p1.map(&.state_root)
    state_roots.should contain("CacheHolder#@bad_files")
    state_roots.should contain("CacheHolder#@bad_open")
    state_roots.should contain("CacheHolder#@bad_custom")
    state_roots.should contain("CacheHolder#@bad_locked")
    state_roots.should contain("CacheHolder#cache")

    state_roots.should_not contain("CacheHolder#@safe_block_form")
    state_roots.should_not contain("CacheHolder#@safe_memory")
    state_roots.should_not contain("CacheHolder#@safe_ensured")
    state_roots.should_not contain("CacheHolder#@safe_plain")
  end

  it "Pattern 2a: flags unclosed non-block local resources and respects ensure/return/transfer/exclusion guards" do
    source = <<-CR
      require "socket"
      require "sync/mutex"

      class OwnerBox
        @file : File? = nil

        def store(f : File) : Nil
          @file = f
        end
      end

      def leak_file_new(path : String) : String
        f = File.new(path)
        f.gets_to_end
      end

      def leak_file_open(path : String) : String
        f = File.open(path)
        data = f.gets_to_end
        data
      end

      def leak_socket(host : String) : Nil
        sock = TCPSocket.new(host, 80)
        sock.puts("ping")
      end

      def leak_closed_without_ensure(path : String) : String
        f = File.open(path)
        data = f.gets_to_end
        f.close
        data
      end

      def safe_block_open(path : String) : String
        File.open(path) do |f|
          f.gets_to_end
        end
      end

      def safe_ensure_close(path : String) : String
        f = File.open(path)
        begin
          f.gets_to_end
        ensure
          f.close
        end
      end

      def safe_ensure_try_close(path : String) : String
        f : File? = File.open(path)
        begin
          f.not_nil!.gets_to_end
        ensure
          f.try(&.close)
        end
      end

      def safe_factory(path : String) : File
        f = File.new(path)
        f.sync = true
        f
      end

      def safe_explicit_return(path : String) : File
        f = File.new(path)
        return f
      end

      def safe_store_in_container(path : String, list : Array(File)) : Nil
        f = File.new(path)
        list << f
      end

      def safe_transfer_to_owner(path : String, box : OwnerBox) : Nil
        f = File.new(path)
        box.store(f)
      end

      def safe_memory : String
        mem = IO::Memory.new
        mem << "hello"
        mem.to_s
      end

      def safe_std_streams : Nil
        out = STDOUT
        err = STDERR
        inp = STDIN
        out.flush
        err.flush
        inp.peek
      end

      def safe_lock_wrapped(path : String, mu : Sync::Mutex) : String
        f = File.open(path)
        begin
          mu.synchronize { f.gets_to_end }
        ensure
          f.close
        end
      end

      box = OwnerBox.new
      list = [] of File
      mu = Sync::Mutex.new
      puts leak_file_new("a")
      puts leak_file_open("a")
      leak_socket("127.0.0.1")
      puts leak_closed_without_ensure("a")
      puts safe_block_open("a")
      puts safe_ensure_close("a")
      puts safe_ensure_try_close("a")
      puts safe_factory("a")
      puts safe_explicit_return("a")
      safe_store_in_container("a", list)
      safe_transfer_to_owner("a", box)
      puts safe_memory
      safe_std_streams
      puts safe_lock_wrapped("a", mu)
      CR

    findings = analyze_resource_source(source)
    p2 = findings.select { |f| f.category == "UNCLOSED_RESOURCE" }
    methods = p2.map(&.method)

    methods.should contain("leak_file_new")
    methods.should contain("leak_file_open")
    methods.should contain("leak_socket")
    methods.should contain("leak_closed_without_ensure")
    p2.find { |f| f.method == "leak_closed_without_ensure" }.not_nil!.message.should contain("outside an `ensure` block")

    methods.should_not contain("safe_block_open")
    methods.should_not contain("safe_ensure_close")
    methods.should_not contain("safe_ensure_try_close")
    methods.should_not contain("safe_factory")
    methods.should_not contain("safe_explicit_return")
    methods.should_not contain("safe_store_in_container")
    methods.should_not contain("safe_transfer_to_owner")
    methods.should_not contain("safe_memory")
    methods.should_not contain("safe_std_streams")
    methods.should_not contain("safe_lock_wrapped")
  end

  it "Pattern 2b: flags overwriting a closeable @ivar without closing first and ignores safe reopen" do
    source = <<-CR
      class FileHolder
        @fh : File? = nil

        def bad_reopen(path : String) : Nil
          @fh = File.new(path)
        end

        def safe_reopen_close_first(path : String) : Nil
          @fh.try(&.close)
          @fh = File.new(path)
        end

        def safe_reopen_save_old(path : String) : Nil
          old = @fh
          @fh = File.new(path)
          old.try(&.close)
        end

        def safe_lazy_nil_check(path : String) : Nil
          if @fh.nil?
            @fh = File.new(path)
          end
        end

        def safe_lazy_or_assign(path : String) : File
          @fh ||= File.new(path)
        end

        def close : Nil
          @fh.try(&.close)
        end
      end

      h = FileHolder.new
      h.bad_reopen("a")
      h.safe_reopen_close_first("b")
      h.safe_reopen_save_old("c")
      h.safe_lazy_nil_check("d")
      h.safe_lazy_or_assign("e")
      h.close
      CR

    findings = analyze_resource_source(source)
    overwrites = findings.select { |f| f.category == "RESOURCE_OVERWRITE_WITHOUT_CLOSE" }
    methods = overwrites.map(&.method)

    methods.should contain("bad_reopen")
    methods.should_not contain("safe_reopen_close_first")
    methods.should_not contain("safe_reopen_save_old")
    methods.should_not contain("safe_lazy_nil_check")
    methods.should_not contain("safe_lazy_or_assign")
  end

  it "Pattern 3: flags partial-init resource leaks in initialize/load and ignores rescued/ensured cleanup" do
    source = <<-CR
      class BadInitStore
        @a : File
        @b : File

        def initialize(p1 : String, p2 : String)
          @a = File.new(p1)
          @b = File.new(p2)
          raise "invalid"
        end

        def close : Nil
          @a.close
          @b.close
        end
      end

      class BadLoadStore
        @f : File? = nil

        def load(path : String) : String
          @f = File.open(path)
          @f.not_nil!.read_line
        end

        def close : Nil
          @f.try(&.close)
        end
      end

      class SafeRescuedStore
        @a : File? = nil
        @b : File? = nil

        def initialize(p1 : String, p2 : String)
          @a = File.new(p1)
          @b = File.new(p2)
          raise "invalid"
        rescue ex
          @a.try(&.close)
          @b.try(&.close)
          raise ex
        end

        def close : Nil
          @a.try(&.close)
          @b.try(&.close)
        end
      end

      class SafeEnsuredStore
        @f : File? = nil
        @header : String? = nil

        def initialize(path : String)
          initialized = false
          @f = File.open(path)
          @header = @f.not_nil!.read_line
          initialized = true
        ensure
          @f.try(&.close) unless initialized
        end

        def close : Nil
          @f.try(&.close)
        end
      end

      class SafeSelfCloseStore
        @f : File? = nil

        def initialize(path : String)
          @f = File.open(path)
          raise "bad header"
        rescue ex
          close
          raise ex
        end

        def close : Nil
          @f.try(&.close)
        end
      end

      class SafeAliasedInitStore
        @f : File? = nil

        def initialize(path : String)
          tmp = File.new(path)
          @f = tmp
          raise "bad"
        rescue ex
          @f.try(&.close)
          raise ex
        end

        def close : Nil
          @f.try(&.close)
        end
      end

      class BadLocalInitStore
        @count : Int32 = 0

        def initialize(path : String)
          tmp = File.new(path)
          @count = tmp.read_line.size
        end
      end

      class SafeSimpleInit
        @f : File
        @count : Int32

        def initialize(path : String)
          @f = File.new(path)
          @count = 0
        end

        def close : Nil
          @f.close
        end
      end

      s1 = BadInitStore.new("a", "b")
      s1.close
      s2 = BadLoadStore.new
      puts s2.load("a")
      s2.close
      s3 = SafeRescuedStore.new("a", "b")
      s3.close
      s4 = SafeEnsuredStore.new("a")
      s4.close
      s5 = SafeSelfCloseStore.new("a")
      s5.close
      s6 = SafeAliasedInitStore.new("a")
      s6.close
      BadLocalInitStore.new("a")
      s7 = SafeSimpleInit.new("a")
      s7.close
      CR

    findings = analyze_resource_source(source)
    p3 = findings.select { |f| f.category == "PARTIAL_INIT_RESOURCE_LEAK" }
    roots = p3.map(&.state_root)

    roots.should contain("BadInitStore#@a")
    roots.should contain("BadInitStore#@b")
    roots.should contain("BadLoadStore#@f")
    roots.should contain("BadLocalInitStore#tmp")

    roots.should_not contain("SafeRescuedStore#@a")
    roots.should_not contain("SafeRescuedStore#@b")
    roots.should_not contain("SafeEnsuredStore#@f")
    roots.should_not contain("SafeSelfCloseStore#@f")
    roots.should_not contain("SafeAliasedInitStore#tmp")
    roots.should_not contain("SafeSimpleInit#@f")
  end

  it "Pattern 4: flags unchecked spawn loops in closeable classes and ignores lifecycle-guarded or signal-driven loops" do
    source = <<-CR
      class UncheckedWorker
        @closed = false

        def start : Nil
          spawn do
            loop do
              sleep 1.millisecond
              retry_work
            end
          end
        end

        def retry_work : Nil
        end

        def close : Nil
          @closed = true
        end
      end

      class UncheckedHelperWorker
        @running = true

        def start : Nil
          spawn { run_loop }
        end

        def run_loop : Nil
          while true
            sleep 1.millisecond
          end
        end

        def stop : Nil
          @running = false
        end
      end

      class SafeFlagWorker
        @closed = false

        def start : Nil
          spawn do
            until @closed
              sleep 1.millisecond
            end
          end
        end

        def close : Nil
          @closed = true
        end
      end

      class SafePredicateWorker
        @stopped = false

        def stopped? : Bool
          @stopped
        end

        def start : Nil
          spawn do
            loop do
              break if stopped?
              sleep 1.millisecond
            end
          end
        end

        def stop : Nil
          @stopped = true
        end
      end

      class SafeChannelWorker
        @closed = false
        @ch = Channel(Int32).new(1)

        def start : Nil
          spawn do
            loop do
              msg = @ch.receive?
              break unless msg
              sleep 1.millisecond
            end
          end
        end

        def close : Nil
          @closed = true
          @ch.close
        end
      end

      class SafeSelectWorker
        @closed = false
        @ch = Channel(Int32).new(1)

        def start : Nil
          spawn do
            loop do
              select
              when @ch.receive
                break
              when timeout(1.millisecond)
              end
            end
          end
        end

        def close : Nil
          @closed = true
          @ch.close
        end
      end

      class UncheckedLoopExprWorker
        @closed = false

        def start : Nil
          _fib = spawn(name: "loop_expr") do
            _x = loop do
              sleep 1.millisecond
            end
          end
        end

        def close : Nil
          @closed = true
        end
      end

      class SafeCounterWorker
        @closed = false

        def start : Nil
          spawn do
            i = 0
            while i < 3
              sleep 1.millisecond
              i += 1
            end
          end
        end

        def close : Nil
          @closed = true
        end
      end

      class NoLifecycleClass
        def start : Nil
          spawn do
            loop do
              sleep 1.millisecond
            end
          end
        end

        def close : Nil
        end
      end

      UncheckedWorker.new.start
      UncheckedHelperWorker.new.start
      UncheckedLoopExprWorker.new.start
      SafeFlagWorker.new.start
      SafePredicateWorker.new.start
      SafeChannelWorker.new.start
      SafeSelectWorker.new.start
      SafeCounterWorker.new.start
      NoLifecycleClass.new.start
      CR

    findings = analyze_resource_source(source)
    p4 = findings.select { |f| f.category == "UNCHECKED_SPAWN_LOOP" }
    roots = p4.map(&.state_root)

    roots.should contain("UncheckedWorker#start:spawn_loop")
    roots.should contain("UncheckedHelperWorker#run_loop:spawn_loop")
    roots.should contain("UncheckedLoopExprWorker#start:spawn_loop")

    roots.should_not contain("SafeFlagWorker#start:spawn_loop")
    roots.should_not contain("SafePredicateWorker#start:spawn_loop")
    roots.should_not contain("SafeChannelWorker#start:spawn_loop")
    roots.should_not contain("SafeSelectWorker#start:spawn_loop")
    roots.should_not contain("SafeCounterWorker#start:spawn_loop")
    roots.should_not contain("NoLifecycleClass#start:spawn_loop")
  end

  it "skips spec/ and lib/ files by default, includes lib/ with include_deps, and supports clustering" do
    sp_lib = CIR::Span.new("lib/dep/src/dep.cr", 5, 1)
    sp_spec = CIR::Span.new("spec/dep_spec.cr", 5, 1)
    sp_app = CIR::Span.new("src/app.cr", 10, 1)

    mk_hash_fn = ->(id : String, name : String, sp : CIR::Span) do
      CIR::Function.new(
        id: id,
        owner: "Svc",
        name: name,
        params: [] of CIR::Param,
        return_type: "Void",
        effects: [] of CIR::Effect,
        body: [
          CIR::Stmt.new(
            kind: "ivar_assign",
            target: "@cache",
            expr: CIR::Expr.new(
              kind: "call",
              type_name: "Hash(String, File)",
              name: "new",
              target: CIR::Expr.new(kind: "const", type_name: "Hash(String, File).class", name: "Hash(String, File)", span: sp),
              inlined_block: [
                CIR::Stmt.new(
                  kind: "expr",
                  expr: CIR::Expr.new(
                    kind: "call",
                    type_name: "File",
                    name: "new",
                    target: CIR::Expr.new(kind: "const", type_name: "File.class", name: "File", span: sp),
                    args: [CIR::Expr.new(kind: "var", type_name: "String", name: "k", span: sp)],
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
    end

    mod = CIR::Module.new(
      entrypoint: "src/app.cr",
      drift_hash: "0" * 64,
      types: [] of CIR::TypeDef,
      functions: [
        mk_hash_fn.call("Svc#from_lib", "from_lib", sp_lib),
        mk_hash_fn.call("Svc#from_spec", "from_spec", sp_spec),
        mk_hash_fn.call("Svc#from_app1", "from_app1", sp_app),
        mk_hash_fn.call("Svc#from_app2", "from_app2", sp_app),
      ],
    )

    unclustered = CrystalVerifier::Analysis::ResourceLeakAnalyzer.new(mod, library_mode: true, cluster: false).analyze
    unclustered.size.should eq(2)
    unclustered.all? { |f| f.file == "src/app.cr" }.should be_true

    clustered = CrystalVerifier::Analysis::ResourceLeakAnalyzer.new(mod, library_mode: true, cluster: true).analyze
    clustered.size.should eq(1)
    clustered.first.suppressed_sites_count.should eq(1)

    with_deps = CrystalVerifier::Analysis::ResourceLeakAnalyzer.new(mod, library_mode: true, include_deps: true, cluster: false).analyze
    with_deps.size.should eq(3)
    with_deps.any? { |f| f.file == "lib/dep/src/dep.cr" }.should be_true
    with_deps.any? { |f| f.file == "spec/dep_spec.cr" }.should be_false
  end
end
