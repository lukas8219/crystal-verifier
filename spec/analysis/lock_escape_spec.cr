require "../spec_helper"
require "digest/sha256"
require "file_utils"
require "../../src/frontend"
require "../../src/analysis/lock_escape_analyzer"

private def analyze_lock_escapes(
  source : String,
  library_mode : Bool = true,
  cluster : Bool = false,
  include_deps : Bool = false,
) : Array(CrystalVerifier::Analysis::BugFinding)
  dir = File.tempname("cv_le_")
  FileUtils.mkdir_p(dir)
  path = File.join(dir, "app.cr")
  File.write(path, source)
  begin
    analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
    CrystalVerifier::Analysis::LockEscapeAnalyzer.new(
      mod,
      repo: "le_spec",
      commit: "abc123",
      root_dir: dir,
      library_mode: library_mode,
      include_deps: include_deps,
      cluster: cluster,
    ).analyze
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe CrystalVerifier::Analysis::LockEscapeAnalyzer do
  it "flags local escape with post-lock dereference as BUG013 medium" do
    source = <<-CR
      require "sync/mutex"

      class Entry
        property value : Int32

        def initialize(@value : Int32)
        end

        def read : Int32
          @value
        end
      end

      class EntryStore
        @lock = Mutex.new
        @store = [] of Entry

        def add(item : Entry) : Nil
          @lock.synchronize { @store << item }
        end

        def clear : Nil
          @lock.synchronize { @store.clear }
        end

        def read_first : Int32
          env = @lock.synchronize { @store.first? }
          return 0 if env.nil?
          env.read
        end
      end

      s = EntryStore.new
      s.add(Entry.new(7))
      puts s.read_first
      s.clear
      CR

    findings = analyze_lock_escapes(source)
    bugs = findings.select { |f| f.method == "read_first" }
    bugs.size.should eq(1)
    f = bugs.first
    f.rule_id.should eq("BUG013")
    f.severity.should eq("medium")
    f.state_root.should eq("EntryStore#@store")
    f.category.should eq("lock_escape")
    f.file.should eq("app.cr")
    f.fingerprint.should eq(Digest::SHA256.hexdigest("BUG013|EntryStore#@store|read_first"))
  end

  it "flags outer local assigned inside standalone sync block and used after lock exit" do
    source = <<-CR
      require "sync/mutex"

      class Record
        property score : Int32

        def initialize(@score : Int32)
        end

        def compute : Int32
          @score * 2
        end
      end

      class RecordPool
        @lock = Mutex.new
        @records = [] of Record

        def push(r : Record) : Nil
          @lock.synchronize { @records << r }
        end

        def purge_all : Nil
          @lock.synchronize { @records.clear }
        end

        def compute_first : Int32
          rec : Record? = nil
          @lock.synchronize do
            rec = @records.first?
          end
          rec.try(&.compute) || 0
        end
      end

      p = RecordPool.new
      p.push(Record.new(5))
      puts p.compute_first
      p.purge_all
      CR

    findings = analyze_lock_escapes(source)
    bugs = findings.select { |f| f.method == "compute_first" }
    bugs.size.should eq(1)
    bugs.first.severity.should eq("medium")
    bugs.first.state_root.should eq("RecordPool#@records")
  end

  it "flags direct return escape of mutable reference from guarded collection" do
    source = <<-CR
      require "sync/mutex"

      class Item
        property label : String

        def initialize(@label : String)
        end
      end

      class ItemCache
        @lock = Mutex.new
        @items = [] of Item

        def insert(item : Item) : Nil
          @lock.synchronize { @items << item }
        end

        def remove_at(idx : Int32) : Nil
          @lock.synchronize { @items.delete_at(idx) }
        end

        def first_item : Item?
          @lock.synchronize { @items.first? }
        end

        def at_index(idx : Int32) : Item?
          @lock.synchronize { @items[idx]? }
        end

        def explicit_return(idx : Int32) : Item?
          return @lock.synchronize { @items[idx] }
        end
      end

      c = ItemCache.new
      c.insert(Item.new("a"))
      puts c.first_item.try(&.label)
      puts c.at_index(0).try(&.label)
      puts c.explicit_return(0).try(&.label)
      c.remove_at(0)
      CR

    findings = analyze_lock_escapes(source)
    findings.any? { |f| f.method == "first_item" && f.severity == "medium" }.should be_true
    findings.any? { |f| f.method == "at_index" && f.severity == "medium" }.should be_true
    findings.any? { |f| f.method == "explicit_return" && f.severity == "medium" }.should be_true
  end

  it "flags Slice, Bytes, and Pointer view escapes with high severity" do
    source = <<-CR
      require "sync/mutex"

      class ByteRing
        @lock = Mutex.new
        @buf : Bytes = Bytes.new(16)
        @chunks = [] of Slice(UInt8)

        def reset : Nil
          @lock.synchronize { @chunks.clear }
        end

        def release : Nil
          @lock.synchronize { @buf.fill(0_u8) }
        end

        def peek_chunk : Slice(UInt8)?
          @lock.synchronize { @chunks.first? }
        end

        def read_chunk_byte : UInt8
          view = @lock.synchronize { @chunks.first? }
          return 0_u8 if view.nil?
          view[0]
        end

        def unsafe_ptr : Pointer(UInt8)
          @lock.synchronize { @chunks.first.to_unsafe }
        end
      end

      r = ByteRing.new
      puts r.peek_chunk
      puts r.read_chunk_byte
      puts r.unsafe_ptr
      r.reset
      r.release
      CR

    findings = analyze_lock_escapes(source)
    peek = findings.find { |f| f.method == "peek_chunk" }
    peek.should_not be_nil
    peek.not_nil!.severity.should eq("high")
    peek.not_nil!.state_root.should eq("ByteRing#@chunks")

    read_byte = findings.find { |f| f.method == "read_chunk_byte" }
    read_byte.should_not be_nil
    read_byte.not_nil!.severity.should eq("high")

    ptr = findings.find { |f| f.method == "unsafe_ptr" }
    ptr.should_not be_nil
    ptr.not_nil!.severity.should eq("high")
  end

  it "flags passing an escaped local to a non-trivial function after lock exit" do
    source = <<-CR
      require "sync/mutex"

      class Payload
        property size_val : Int32

        def initialize(@size_val : Int32)
        end
      end

      def consume(p : Payload) : Int32
        p.size_val
      end

      class PayloadBox
        @lock = Mutex.new
        @items = [] of Payload

        def clear : Nil
          @lock.synchronize { @items.clear }
        end

        def process : Int32
          p = @lock.synchronize { @items.first? }
          return 0 if p.nil?
          consume(p)
        end
      end

      b = PayloadBox.new
      puts b.process
      b.clear
      CR

    findings = analyze_lock_escapes(source)
    findings.any? { |f| f.method == "process" && f.severity == "medium" }.should be_true
  end

  it "skips Hash#[]= mutator false positives while detecting real reference escapes" do
    source = <<-CR
      require "sync/mutex"

      class Session
        property active : Bool

        def initialize(@active : Bool)
        end
      end

      class SessionTable
        @lock = Mutex.new
        @sessions = {} of String => Session

        def put(k : String, v : Session) : Nil
          @lock.synchronize { @sessions[k] = v }
        end

        def fetch(k : String) : Session?
          @lock.synchronize { @sessions[k]? }
        end
      end

      t = SessionTable.new
      t.put("k", Session.new(true))
      puts t.fetch("k").try(&.active)
      CR

    findings = analyze_lock_escapes(source)
    findings.any? { |f| f.method == "put" }.should be_false
    findings.any? { |f| f.method == "fetch" && f.state_root == "SessionTable#@sessions" }.should be_true
  end

  it "skips primitive, immutable, nilable primitive, and enum returns" do
    source = <<-CR
      require "sync/mutex"

      enum Status
        Ready
        Busy
        Done
      end

      class Metrics
        @lock = Mutex.new
        @counts = [] of Int32
        @names = [] of String
        @statuses = [] of Status
        @times = [] of Time

        def clear : Nil
          @lock.synchronize do
            @counts.clear
            @names.clear
            @statuses.clear
            @times.clear
          end
        end

        def first_count : Int32?
          @lock.synchronize { @counts.first? }
        end

        def first_name : String?
          @lock.synchronize { @names.first? }
        end

        def first_status : Status?
          @lock.synchronize { @statuses.first? }
        end

        def first_time : Time?
          @lock.synchronize { @times.first? }
        end

        def use_primitives : Int32
          n = @lock.synchronize { @counts.first? }
          return 0 if n.nil?
          n + 1
        end
      end

      m = Metrics.new
      puts m.first_count
      puts m.first_name
      puts m.first_status
      puts m.first_time
      puts m.use_primitives
      m.clear
      CR

    findings = analyze_lock_escapes(source)
    findings.should be_empty
  end

  it "skips values explicitly copied via dup, clone, to_a, to_h, or to_s inside lock" do
    source = <<-CR
      require "sync/mutex"

      class Entry
        property tag : String

        def initialize(@tag : String)
        end

        def dup : Entry
          Entry.new(@tag)
        end

        def clone : Entry
          Entry.new(@tag)
        end
      end

      class SafeStore
        @lock = Mutex.new
        @items = [] of Entry
        @table = {} of String => Entry

        def clear : Nil
          @lock.synchronize do
            @items.clear
            @table.clear
          end
        end

        def dup_item : Entry?
          @lock.synchronize { @items.first?.try(&.dup) }
        end

        def clone_item : Entry?
          @lock.synchronize { @items.first?.try(&.clone) }
        end

        def items_copy : Array(Entry)
          @lock.synchronize { @items.dup }
        end

        def items_to_a : Array(Entry)
          @lock.synchronize { @items.to_a }
        end

        def table_to_h : Hash(String, Entry)
          @lock.synchronize { @table.to_h }
        end

        def item_to_s : String
          @lock.synchronize { @items.first?.to_s }
        end
      end

      s = SafeStore.new
      puts s.dup_item
      puts s.clone_item
      puts s.items_copy.size
      puts s.items_to_a.size
      puts s.table_to_h.size
      puts s.item_to_s
      s.clear
      CR

    findings = analyze_lock_escapes(source)
    findings.should be_empty
  end

  it "skips extracted locals that are only checked with nil? or is_a?" do
    source = <<-CR
      require "sync/mutex"

      class Node
        property id : Int32

        def initialize(@id : Int32)
        end
      end

      class NodeList
        @lock = Mutex.new
        @nodes = [] of Node

        def clear : Nil
          @lock.synchronize { @nodes.clear }
        end

        def has_first? : Bool
          n = @lock.synchronize { @nodes.first? }
          !n.nil?
        end

        def first_is_node? : Bool
          n = @lock.synchronize { @nodes.first? }
          n.is_a?(Node)
        end

        def try_nil_check : Bool
          n = @lock.synchronize { @nodes.first? }
          n.try(&.nil?) || false
        end
      end

      nl = NodeList.new
      puts nl.has_first?
      puts nl.first_is_node?
      puts nl.try_nil_check
      nl.clear
      CR

    findings = analyze_lock_escapes(source)
    findings.should be_empty
  end

  it "skips guarded fields that have no lifecycle-invalidating mutator in the class" do
    source = <<-CR
      require "sync/mutex"

      class Config
        property timeout : Int32

        def initialize(@timeout : Int32)
        end
      end

      class ReadOnlyRegistry
        @lock = Mutex.new
        @configs = [] of Config

        def initialize
          @configs << Config.new(30)
        end

        def first_config : Config?
          @lock.synchronize { @configs.first? }
        end

        def read_timeout : Int32
          cfg = @lock.synchronize { @configs.first? }
          return 0 if cfg.nil?
          cfg.timeout
        end
      end

      r = ReadOnlyRegistry.new
      puts r.first_config
      puts r.read_timeout
      CR

    findings = analyze_lock_escapes(source)
    findings.should be_empty
  end

  it "skips synchronization primitives returned from inside locks" do
    source = <<-CR
      require "sync/mutex"

      class SyncHolder
        @lock = Mutex.new
        @channels = [] of Channel(Int32)
        @mutexes = [] of Mutex

        def clear : Nil
          @lock.synchronize do
            @channels.clear
            @mutexes.clear
          end
        end

        def first_channel : Channel(Int32)?
          @lock.synchronize { @channels.first? }
        end

        def first_mutex : Mutex?
          @lock.synchronize { @mutexes.first? }
        end
      end

      h = SyncHolder.new
      puts h.first_channel
      puts h.first_mutex
      h.clear
      CR

    findings = analyze_lock_escapes(source)
    findings.should be_empty
  end

  it "skips self-returning clear method without explicit Nil annotation" do
    source = <<-CR
      require "sync/mutex"

      class BufferItem
        property data : Int32

        def initialize(@data : Int32)
        end
      end

      class BufferList
        @lock = Mutex.new
        @items = [] of BufferItem

        def clear
          @lock.synchronize { @items.clear }
        end

        def pop_one : BufferItem?
          @lock.synchronize { @items.pop? }
        end

        def shift_one : BufferItem?
          @lock.synchronize { @items.shift? }
        end
      end

      bl = BufferList.new
      bl.clear
      puts bl.pop_one
      puts bl.shift_one
      CR

    findings = analyze_lock_escapes(source)
    findings.should be_empty
  end

  it "clusters multiple escapes on the same state_root when cluster is true" do
    source = <<-CR
      require "sync/mutex"

      class Row
        property val : Int32

        def initialize(@val : Int32)
        end
      end

      class RowStore
        @lock = Mutex.new
        @rows = [] of Row

        def clear : Nil
          @lock.synchronize { @rows.clear }
        end

        def first_row : Row?
          @lock.synchronize { @rows.first? }
        end

        def last_row : Row?
          @lock.synchronize { @rows.last? }
        end

        def read_first_val : Int32
          r = @lock.synchronize { @rows.first? }
          return 0 if r.nil?
          r.val
        end
      end

      rs = RowStore.new
      puts rs.first_row
      puts rs.last_row
      puts rs.read_first_val
      rs.clear
      CR

    unclustered = analyze_lock_escapes(source, cluster: false)
    unclustered.size.should eq(3)

    clustered = analyze_lock_escapes(source, cluster: true)
    clustered.size.should eq(1)
    clustered.first.state_root.should eq("RowStore#@rows")
    clustered.first.suppressed_sites_count.should eq(2)
  end

  it "flags explicit return inside a sync block and conditional sync binding" do
    source = <<-CR
      require "sync/mutex"

      class Entry
        property value : Int32

        def initialize(@value : Int32)
        end
      end

      class EntryBox
        @lock = Mutex.new
        @entries = [] of Entry

        def clear : Nil
          @lock.synchronize { @entries.clear }
        end

        def early_return : Entry?
          @lock.synchronize do
            item = @entries.first?
            return item if item
            nil
          end
        end

        def cond_binding : Int32
          if item = @lock.synchronize { @entries.first? }
            return item.value
          end
          0
        end
      end

      b = EntryBox.new
      puts b.early_return
      puts b.cond_binding
      b.clear
      CR

    findings = analyze_lock_escapes(source)
    findings.any? { |f| f.method == "early_return" && f.severity == "medium" }.should be_true
    findings.any? { |f| f.method == "cond_binding" && f.severity == "medium" }.should be_true
  end

  it "respects closed-world live_fns filtering and skip_file? rules" do
    span = CIR::Span.new("src/store.cr", 10, 1)
    mut_fn = CIR::Function.new(
      id: "Store#clear",
      owner: "Store",
      name: "clear",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "sync",
          lock_name: "@lock",
          body: [
            CIR::Stmt.new(
              kind: "expr",
              expr: CIR::Expr.new(
                kind: "call",
                type_name: "Array(Entry)",
                name: "clear",
                target: CIR::Expr.new(kind: "ivar", type_name: "Array(Entry)", name: "@entries", span: span),
                span: span,
              ),
              span: span,
            ),
          ],
          span: span,
        ),
      ],
      span: span,
    )
    dead_fn = CIR::Function.new(
      id: "Store#dead_escape",
      owner: "Store",
      name: "dead_escape",
      params: [] of CIR::Param,
      return_type: "(Bytes | Nil)",
      effects: [CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "expr",
          expr: CIR::Expr.new(
            kind: "call",
            type_name: "(Bytes | Nil)",
            name: "synchronize",
            target: CIR::Expr.new(kind: "ivar", type_name: "Sync::Mutex", name: "@lock", span: span),
            inlined_block: [
              CIR::Stmt.new(
                kind: "sync",
                lock_name: "@lock",
                body: [
                  CIR::Stmt.new(
                    kind: "expr",
                    expr: CIR::Expr.new(
                      kind: "call",
                      type_name: "(Bytes | Nil)",
                      name: "first?",
                      target: CIR::Expr.new(kind: "ivar", type_name: "Array(Bytes)", name: "@entries", span: span),
                      span: span,
                    ),
                    span: span,
                  ),
                ],
                span: span,
              ),
            ],
            span: span,
          ),
          span: span,
        ),
      ],
      span: span,
    )
    mod = CIR::Module.new(entrypoint: "src/store.cr", drift_hash: "0", functions: [mut_fn, dead_fn])
    exec_ctx = CrystalVerifier::Analysis::ExecutionContextResult.new(
      has_closed_world_main: true,
      live_fns: Set{"Store#clear"},
    )

    lib_findings = CrystalVerifier::Analysis::LockEscapeAnalyzer.new(
      mod,
      exec_ctx: exec_ctx,
      library_mode: true,
    ).analyze
    lib_findings.size.should eq(1)
    lib_findings.first.method.should eq("dead_escape")
    lib_findings.first.severity.should eq("high")

    closed_findings = CrystalVerifier::Analysis::LockEscapeAnalyzer.new(
      mod,
      exec_ctx: exec_ctx,
      library_mode: false,
    ).analyze
    closed_findings.should be_empty

    dep_span = CIR::Span.new("lib/pkg/src/store.cr", 10, 1)
    dep_mut = CIR::Function.new(
      id: "DepStore#clear",
      owner: "DepStore",
      name: "clear",
      params: [] of CIR::Param,
      return_type: "Nil",
      effects: [CIR::Effect::SharedMut],
      body: mut_fn.body,
      span: dep_span,
    )
    dep_esc = CIR::Function.new(
      id: "DepStore#peek",
      owner: "DepStore",
      name: "peek",
      params: [] of CIR::Param,
      return_type: "(Bytes | Nil)",
      effects: [CIR::Effect::SharedMut],
      body: dead_fn.body,
      span: dep_span,
    )
    dep_mod = CIR::Module.new(entrypoint: "src/main.cr", drift_hash: "0", functions: [dep_mut, dep_esc])

    CrystalVerifier::Analysis::LockEscapeAnalyzer.new(
      dep_mod,
      library_mode: true,
      include_deps: false,
    ).analyze.should be_empty

    CrystalVerifier::Analysis::LockEscapeAnalyzer.new(
      dep_mod,
      library_mode: true,
      include_deps: true,
    ).analyze.size.should eq(1)
  end

  it "suppresses Hash#keys and Hash#values fresh-array copies returned from synchronize" do
    source = <<-CR
      require "sync/mutex"

      class Entry
        property name : String
        def initialize(@name)
        end
      end

      class Registry
        def initialize
          @mu = Sync::Mutex.new
          @entries = Hash(String, Entry).new
        end

        def values_copy : Array(Entry)
          @mu.synchronize { @entries.values }
        end

        def keys_copy : Array(String)
          @mu.synchronize { @entries.keys }
        end

        def leak_hash : Hash(String, Entry)
          @mu.synchronize { @entries }
        end

        def clear : Nil
          @mu.synchronize { @entries.clear }
        end
      end

      r = Registry.new
      puts r.values_copy.size
      puts r.keys_copy.size
      puts r.leak_hash.size
      r.clear
      CR

    findings = analyze_lock_escapes(source)
    findings.any? { |f| f.method == "values_copy" }.should be_false
    findings.any? { |f| f.method == "keys_copy" }.should be_false
    findings.any? { |f| f.method == "leak_hash" }.should be_true
  end
end
