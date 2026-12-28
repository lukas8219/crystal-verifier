require "digest/sha256"
require "json"
require "../cir"
require "../frontend/manifest"
require "./escape_analyzer"
require "./immutability_analyzer"
require "./lock_propagation"
require "./lock_graph"
require "./monitor_analyzer"
require "./confinement_analyzer"
require "./mhp_analyzer"
require "./mt_auditor"
require "./region_isolation"
require "./execution_context_analyzer"

module CrystalVerifier::Analysis
  struct WitnessSite
    include JSON::Serializable

    property file : String
    property line : Int32
    property method : String

    def initialize(@file : String, @line : Int32, @method : String)
    end
  end

  struct ClusteredFinding
    include JSON::Serializable

    property repo : String
    property commit : String
    property fingerprint : String
    property rule_id : String
    property migration_tier : String
    property state_root : String
    property context_mode : String
    property locks_on_write : Array(String)
    property locks_on_read : Array(String)
    property effects : Array(String)
    property witness_write : WitnessSite
    property witness_conflict : WitnessSite
    property suppressed_sites_count : Int32
    property suggested_fix : String

    def initialize(
      @repo : String,
      @commit : String,
      @fingerprint : String,
      @rule_id : String,
      @migration_tier : String,
      @state_root : String,
      @context_mode : String,
      @locks_on_write : Array(String),
      @locks_on_read : Array(String),
      @effects : Array(String),
      @witness_write : WitnessSite,
      @witness_conflict : WitnessSite,
      @suppressed_sites_count : Int32,
      @suggested_fix : String,
    )
    end

    def to_human_text : String
      tier_label = case @migration_tier
                   when "Tier1_ParallelBreakage"  then "Tier-1: Parallel Breakage"
                   when "Tier2_ThreadAffinityFFI" then "Tier-2: Thread-Affinity FFI"
                   when "Tier3_CooperativeYield"  then "Tier-3: Cooperative Yield"
                   else                                @migration_tier
                   end
      w_locks = @locks_on_write.empty? ? "0 locks held" : "locks: #{@locks_on_write.join(", ")}"
      c_locks = @locks_on_read.empty? ? "0 locks held" : "locks: #{@locks_on_read.join(", ")}"
      String.build do |io|
        io << "[#{@rule_id}][#{tier_label}] Unprotected shared state `#{@state_root}`\n"
        io << "  Primary write witness:    #{@witness_write.file}:#{@witness_write.line} in `#{@witness_write.method}` (#{w_locks}, ExecutionContext::#{@context_mode})\n"
        io << "  Conflicting witness:      #{@witness_conflict.file}:#{@witness_conflict.line} in `#{@witness_conflict.method}` (#{c_locks}, ExecutionContext::#{@context_mode})\n"
        if @suppressed_sites_count > 0
          io << "  (+#{@suppressed_sites_count} additional conflicting access sites on `#{@state_root}` hidden; pass --verbose to expand)\n"
        end
        io << "  Suggested fix: #{@suggested_fix}"
      end
    end
  end

  struct AuditOptions
    property repo : String
    property commit : String
    property root_dir : String?
    property cluster : Bool
    property verbose : Bool
    property region_decay : Bool
    property boot_filter : Bool
    property context_filter : Bool
    property assume_parallel_default : Bool
    property extra_shared_roots : Array(String)
    property use_default_shared_roots : Bool
    property asymmetric_only : Bool
    property library_mode : Bool
    property manifest : Frontend::Manifest?

    def initialize(
      @repo : String = "",
      @commit : String = "",
      @root_dir : String? = nil,
      @cluster : Bool = true,
      @verbose : Bool = false,
      @region_decay : Bool = true,
      @boot_filter : Bool = true,
      @context_filter : Bool = true,
      @assume_parallel_default : Bool = true,
      @extra_shared_roots : Array(String) = [] of String,
      @use_default_shared_roots : Bool = true,
      @asymmetric_only : Bool = false,
      @library_mode : Bool = false,
      @manifest : Frontend::Manifest? = nil,
    )
    end
  end

  struct FingerprintBaselineEntry
    include JSON::Serializable

    property fingerprint : String
    property rule_id : String
    property state_root : String
    property witness_write_method : String
    property witness_conflict_method : String

    def initialize(
      @fingerprint : String,
      @rule_id : String,
      @state_root : String,
      @witness_write_method : String,
      @witness_conflict_method : String,
    )
    end
  end

  struct FingerprintBaselineFile
    include JSON::Serializable

    property version : String
    property entries : Array(FingerprintBaselineEntry)

    def initialize(@entries : Array(FingerprintBaselineEntry), @version : String = "0.2")
    end
  end

  record FingerprintDiffResult,
    suppressed_count : Int32,
    net_new_findings : Array(ClusteredFinding)

  # Line-insensitive SHA-256 fingerprint baseline ratchet (Rule A3).
  module FingerprintBaseline
    def self.is_fingerprint_baseline?(path : String) : Bool
      return false unless File.exists?(path)
      parsed = JSON.parse(File.read(path)).as_h?
      return false unless parsed
      entries = parsed["entries"]?.try(&.as_a?)
      return false unless entries
      return parsed["version"]?.try(&.as_s?) == "0.2" if entries.empty?
      entries.first.as_h?.try(&.has_key?("fingerprint")) || false
    rescue
      false
    end

    def self.save(path : String, findings : Array(ClusteredFinding)) : FingerprintBaselineFile
      entries = findings.map do |f|
        FingerprintBaselineEntry.new(
          fingerprint: f.fingerprint,
          rule_id: f.rule_id,
          state_root: f.state_root,
          witness_write_method: f.witness_write.method,
          witness_conflict_method: f.witness_conflict.method,
        )
      end
      entries.sort_by! { |e| {e.fingerprint, e.rule_id, e.state_root, e.witness_write_method, e.witness_conflict_method} }
      file = FingerprintBaselineFile.new(entries: entries)
      dir = File.dirname(path)
      Dir.mkdir_p(dir) unless dir.empty? || dir == "."
      File.write(path, file.to_pretty_json + "\n")
      file
    end

    def self.diff(findings : Array(ClusteredFinding), path : String) : FingerprintDiffResult
      baseline = FingerprintBaselineFile.from_json(File.read(path))
      counts = Hash(String, Int32).new(0)
      baseline.entries.each { |e| counts[e.fingerprint] += 1 }

      suppressed = 0
      net_new = [] of ClusteredFinding
      findings.each do |f|
        if (cnt = counts[f.fingerprint]? || 0) > 0
          counts[f.fingerprint] = cnt - 1
          suppressed += 1
        else
          net_new << f
        end
      end
      FingerprintDiffResult.new(suppressed_count: suppressed, net_new_findings: net_new)
    end
  end

  # High-signal / low-noise ST -> MT concurrency auditor integrating:
  # - Blueprint A: Tricorder state-root witness clustering + CanYield-safe Crystal 1.22.3 fix recipes + line-insensitive fingerprints
  # - Blueprint B: Swift 6 Region-Based Isolation (SE-0414)
  # - Blueprint C: Meta RacerD compositional domains + Crystal ExecutionContext gating + asymmetric lock promotion
  class StToMtAuditor
    TIER1_PARALLEL    = "Tier1_ParallelBreakage"
    TIER2_FFI         = "Tier2_ThreadAffinityFFI"
    TIER3_COOPERATIVE = "Tier3_CooperativeYield"

    ATOMIC_SCALAR_TYPES = Set{
      "Int8", "Int16", "Int32", "Int64",
      "UInt8", "UInt16", "UInt32", "UInt64",
      "Bool",
    }

    UNSAFE_COLLECTIONS = Set{"Hash", "Deque", "Set", "Array"}

    COLLECTION_MUTATING_METHODS = ImmutabilityAnalyzer::COLLECTION_MUTATING_METHODS

    COLLECTION_READ_METHODS = Set{
      "[]", "[]?", "each", "each_key", "each_value", "size", "empty?",
      "has_key?", "includes?", "keys", "values", "fetch", "first", "first?",
      "last", "last?", "find", "any?", "all?", "count", "map", "select", "reject",
      "index", "bsearch", "bsearch_index", "dig", "dig?",
    }

    STRING_CACHE_METHODS = MTAuditor::STRING_CACHE_METHODS
    SSL_READ_METHODS     = MTAuditor::SSL_READ_METHODS
    SSL_WRITE_METHODS    = MTAuditor::SSL_WRITE_METHODS

    SYNC_FIELD_BASES = Set{
      "Mutex", "RWLock", "Atomic", "Channel", "WaitGroup", "ConditionVariable",
      "Sync::Mutex", "Sync::RWLock", "Sync::Exclusive", "Sync::Shared",
      "Sync::ConditionVariable", "Fiber::ExecutionContext",
    }

    private struct LockHold
      property name : String
      property mode : String # "exclusive" or "read"

      def initialize(@name : String, @mode : String = "exclusive")
      end
    end

    private record StateAccess,
      state_root : String,
      type_name : String,
      is_write : Bool,
      is_lazy_memo : Bool,
      rhs_can_yield : Bool,
      is_simple_scalar_update : Bool,
      is_collection_op : Bool,
      is_string_cache : Bool,
      is_ssl_read : Bool,
      is_ssl_write : Bool,
      locks : Array(LockHold),
      phase : BootPhase,
      contexts : Set(ContextInstance),
      fn_id : String,
      method_name : String,
      file : String,
      line : Int32,
      in_multi_iter : Bool do
      def lock_names : Array(String)
        @locks.map(&.name).uniq.sort
      end

      def site_key : Tuple(String, Int32, String)
        {@file, @line, @method_name}
      end

      def to_witness : WitnessSite
        WitnessSite.new(@file, @line, @method_name)
      end
    end

    private record YieldAccessRecord,
      state_root : String,
      type_name : String,
      is_write : Bool,
      file : String,
      line : Int32,
      method_name : String,
      fn_id : String,
      context_mode : ExecContextKind

    def initialize(@mod : CIR::Module, @options : AuditOptions = AuditOptions.new)
      @types_by_name = {} of String => CIR::TypeDef
      @mod.types.each { |td| @types_by_name[td.name] = td }
      @accesses = {} of String => Array(StateAccess)
      @yield_findings = [] of ClusteredFinding
    end

    def self.compute_fingerprint(
      rule_id : String,
      migration_tier : String,
      state_root : String,
      write_method : String,
      conflict_method : String,
    ) : String
      Digest::SHA256.hexdigest("#{rule_id}|#{migration_tier}|#{state_root}|#{write_method}|#{conflict_method}")
    end

    def self.compute_suggested_fix(
      state_type : String,
      is_lazy_memoization : Bool,
      critical_section_can_yield : Bool,
      all_mutations_simple_scalar : Bool,
      read_site_count : Int32,
      write_site_count : Int32,
      prefer_mutex_over_atomic : Bool = false,
    ) : String
      clean_type = state_type.strip.gsub(/\+(?=[,\)\s]|\z)/, "")
      clean_type = "T" if clean_type.empty? || clean_type == "Unknown"

      if ATOMIC_SCALAR_TYPES.includes?(clean_type) && all_mutations_simple_scalar && !is_lazy_memoization && !prefer_mutex_over_atomic
        return "Use `Atomic(#{clean_type})` for lock-free single-word atomic updates."
      end

      if is_lazy_memoization
        if critical_section_can_yield
          return "Lazy initialization yields (`CanYield`) during setup; guard initialization with fiber-aware `Sync::Mutex#synchronize` (avoid non-yielding spinlocks across I/O)."
        else
          return "Guard lazy memoization with `Sync::Mutex#synchronize` or `Sync::Exclusive(#{clean_type})`."
        end
      end

      if write_site_count > 0 && read_site_count >= 4 * write_site_count
        return "Read-heavy shared state: protect writes with `Sync::RWLock#write` and reads with `Sync::RWLock#read` (or `Sync::Shared(#{clean_type})`)."
      end

      if prefer_mutex_over_atomic && ATOMIC_SCALAR_TYPES.includes?(clean_type)
        return "Owner is serializable (JSON/YAML/DB::Serializable); guard reads and writes with `Sync::Mutex#synchronize` rather than replacing the field with `Atomic(#{clean_type})`."
      end

      "Protect all reads and writes with `Sync::Exclusive(#{clean_type})#lock` or `Sync::Mutex#synchronize`."
    end

    def audit : Array(ClusteredFinding)
      @accesses.clear
      @yield_findings.clear

      effective_shared_roots = Set(String).new
      if @options.use_default_shared_roots
        EscapeAnalyzer::DEFAULT_SHARED_ROOTS.each { |r| effective_shared_roots << r }
      end
      @options.extra_shared_roots.each { |r| effective_shared_roots << r }

      escape = EscapeAnalyzer.new(
        @mod,
        extra_shared_roots: @options.extra_shared_roots,
        use_default_shared_roots: @options.use_default_shared_roots,
      ).analyze
      mhp = MhpAnalyzer.new(@mod, escape, effective_shared_roots).analyze
      exec_ctx = ExecutionContextAnalyzer.new(
        @mod,
        assume_parallel_default: @options.assume_parallel_default,
        shared_roots: effective_shared_roots,
      ).analyze
      imm = ImmutabilityAnalyzer.new(@mod).analyze
      skip_lock_callers = imm.init_only_helpers.dup
      if @options.boot_filter
        exec_ctx.boot_only_fns.each { |fid| skip_lock_callers << fid }
      end
      lp = LockPropagation.new(@mod)
      inherited = lp.compute(skip_callers: skip_lock_callers)
      yield_locks = lp.compute_yield_locks
      confined_map = @options.manifest ? @options.manifest.not_nil!.confined : {} of String => Array(String)
      conf = ConfinementAnalyzer.new(@mod, confined_map)
      region_res = RegionIsolation.new(@mod).analyze

      collect_all_accesses(escape, mhp, imm, inherited, yield_locks, conf, exec_ctx)

      clustered_yields = cluster_yield_findings(@yield_findings)

      findings = [] of ClusteredFinding
      findings.concat(evaluate_state_roots(exec_ctx))
      findings.concat(clustered_yields)
      findings.concat(emit_region_findings(region_res))
      findings.concat(emit_monitor_lock_confinement_findings(exec_ctx, conf))

      if @options.asymmetric_only
        findings.select! { |f| !f.locks_on_write.empty? && f.locks_on_read.empty? }
      end

      findings.sort_by! do |f|
        asym_rank = (!f.locks_on_write.empty? && f.locks_on_read.empty?) ? 0 : 1
        {
          tier_rank(f.migration_tier),
          asym_rank,
          f.rule_id,
          f.state_root,
          f.witness_write.file,
          f.witness_write.line,
          f.witness_conflict.file,
          f.witness_conflict.line,
        }
      end
      findings
    end

    private def cluster_yield_findings(raw : Array(ClusteredFinding)) : Array(ClusteredFinding)
      return raw unless @options.cluster && !@options.verbose
      grouped = {} of String => Array(ClusteredFinding)
      raw.each do |f|
        (grouped[f.state_root] ||= [] of ClusteredFinding) << f
      end
      result = [] of ClusteredFinding
      grouped.keys.sort.each do |root|
        group = grouped[root]
        sorted = group.sort_by do |f|
          {f.witness_write.file, f.witness_write.line, f.witness_write.method, f.witness_conflict.file, f.witness_conflict.line, f.witness_conflict.method}
        end
        best = sorted.first
        result << ClusteredFinding.new(
          repo: best.repo,
          commit: best.commit,
          fingerprint: best.fingerprint,
          rule_id: best.rule_id,
          migration_tier: best.migration_tier,
          state_root: best.state_root,
          context_mode: best.context_mode,
          locks_on_write: best.locks_on_write,
          locks_on_read: best.locks_on_read,
          effects: best.effects,
          witness_write: best.witness_write,
          witness_conflict: best.witness_conflict,
          suppressed_sites_count: group.size - 1,
          suggested_fix: best.suggested_fix,
        )
      end
      result
    end

    private def tier_rank(tier : String) : Int32
      case tier
      when TIER1_PARALLEL    then 0
      when TIER2_FFI         then 1
      when TIER3_COOPERATIVE then 2
      else                        3
      end
    end

    private def trivial_setter?(fn : CIR::Function) : Bool
      return false unless fn.name.ends_with?('=') && fn.params.size == 1
      return false if fn.body.empty? || fn.body.size > 2
      first = fn.body.first
      return false unless first.kind.in?("assign", "ivar_assign")
      return false unless first.target.try(&.starts_with?('@'))
      return true if fn.body.size == 1
      second = fn.body[1]
      second.kind == "return" && (e = second.expr) && e.kind.in?("ivar", "cvar", "var") || false
    end

    private def collect_all_accesses(
      escape : EscapeResult,
      mhp : MhpAnalyzer::Result,
      imm : ImmutabilityAnalyzer::Result,
      inherited : Hash(String, Set(String)),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      conf : ConfinementAnalyzer,
      exec_ctx : ExecutionContextResult,
    ) : Nil
      default_ctx = ContextInstance.new(
        (@options.assume_parallel_default || exec_ctx.default_resized) ? ExecContextKind::Parallel : ExecContextKind::Concurrent,
        "default",
      )

      @mod.functions.each do |fn|
        next if fn.name == "initialize"
        is_main = fn.id == "<main>" || fn.is_main == true
        if !@options.library_mode && @options.boot_filter && exec_ctx.has_closed_world_main
          next unless exec_ctx.live_fns.includes?(fn.id)
          if trivial_setter?(fn) && !exec_ctx.called_fns.includes?(fn.id) && !exec_ctx.called_method_names.includes?(fn.name)
            next
          end
        end

        var_types, local_vars = collect_fn_var_types_and_locals(fn)
        captured_collections = collect_captured_collections(fn, var_types)
        init_locks = (inherited[fn.id]?.try(&.to_a) || [] of String).map { |l| LockHold.new(l, "exclusive") }
        base_ctxs = if is_main
                      Set{default_ctx}
                    else
                      exec_ctx.fn_contexts[fn.id]? || Set{default_ctx}
                    end
        base_phase = if is_main
                       BootPhase::ConcurrentSteadyState
                     elsif @options.boot_filter && imm.init_only_helpers.includes?(fn.id)
                       BootPhase::PreConcurrencyBoot
                     elsif @options.boot_filter && exec_ctx.has_closed_world_main && exec_ctx.has_barrier && exec_ctx.boot_only_fns.includes?(fn.id)
                       BootPhase::PreConcurrencyBoot
                     else
                       BootPhase::ConcurrentSteadyState
                     end
        base_multi = exec_ctx.fn_multi_instance.includes?(fn.id)

        # Track per-function unsynchronized accesses for cooperative MT005 detection.
        pre_yield = {} of String => Array(YieldAccessRecord)
        seen_yield_in_fn = false
        reported_mt005 = Set(String).new

        pre_indices = @options.boot_filter ? exec_ctx.pre_boot_stmt_indices_by_fn[fn.id]? : nil
        if pre_indices && !pre_indices.empty? && exec_ctx.has_barrier
          fn.body.each_with_index do |stmt, idx|
            stmt_phase = pre_indices.includes?(idx) ? BootPhase::PreConcurrencyBoot : BootPhase::ConcurrentSteadyState
            seen_yield_in_fn = walk_stmt(
              fn: fn,
              stmt: stmt,
              var_types: var_types,
              local_vars: local_vars,
              active_locks: init_locks,
              phase: stmt_phase,
              contexts: base_ctxs,
              in_multi_iter: base_multi,
              escape: escape,
              mhp: mhp,
              imm: imm,
              yield_locks: yield_locks,
              conf: conf,
              exec_ctx: exec_ctx,
              default_ctx: default_ctx,
              pre_yield: pre_yield,
              seen_yield: seen_yield_in_fn,
              reported_mt005: reported_mt005,
              captured_collections: captured_collections,
            )
          end
        else
          fn.body.each do |stmt|
            seen_yield_in_fn = walk_stmt(
              fn: fn,
              stmt: stmt,
              var_types: var_types,
              local_vars: local_vars,
              active_locks: init_locks,
              phase: base_phase,
              contexts: base_ctxs,
              in_multi_iter: base_multi,
              escape: escape,
              mhp: mhp,
              imm: imm,
              yield_locks: yield_locks,
              conf: conf,
              exec_ctx: exec_ctx,
              default_ctx: default_ctx,
              pre_yield: pre_yield,
              seen_yield: seen_yield_in_fn,
              reported_mt005: reported_mt005,
              captured_collections: captured_collections,
            )
          end
        end
      end
    end

    private def walk_stmt(
      fn : CIR::Function,
      stmt : CIR::Stmt,
      var_types : Hash(String, String),
      local_vars : Set(String),
      active_locks : Array(LockHold),
      phase : BootPhase,
      contexts : Set(ContextInstance),
      in_multi_iter : Bool,
      escape : EscapeResult,
      mhp : MhpAnalyzer::Result,
      imm : ImmutabilityAnalyzer::Result,
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      conf : ConfinementAnalyzer,
      exec_ctx : ExecutionContextResult,
      default_ctx : ContextInstance,
      pre_yield : Hash(String, Array(YieldAccessRecord)),
      seen_yield : Bool,
      reported_mt005 : Set(String),
      callback_locals : Set(String)? = nil,
      captured_collections : Set(String) = Set(String).new,
    ) : Bool
      case stmt.kind
      when "sync"
        raw_lock = stmt.lock_name || "@lock"
        mode = stmt.lock_mode || "exclusive"
        norm_lock = LockGraph.normalize_lock_name(raw_lock)
        next_locks = active_locks + [LockHold.new(norm_lock, mode)]
        local_seen = seen_yield
        stmt.body.each do |s|
          local_seen = walk_stmt(fn, s, var_types, local_vars, next_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, local_seen, reported_mt005, callback_locals, captured_collections)
        end
        return local_seen
      when "spawn"
        spawn_ctx = resolve_stmt_spawn_ctx(stmt, contexts, default_ctx)
        spawn_ctxs = Set{spawn_ctx}
        spawn_pre = {} of String => Array(YieldAccessRecord)
        spawn_seen = false
        stmt.body.each do |s|
          spawn_seen = walk_stmt(fn, s, var_types, local_vars, ([] of LockHold), BootPhase::ConcurrentSteadyState, spawn_ctxs, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, spawn_pre, spawn_seen, reported_mt005, callback_locals, captured_collections)
        end
        return seen_yield
      when "yield"
        if expr = stmt.expr
          seen_yield = walk_expr(fn, expr, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
        end
        return seen_yield
      when "if"
        # Detect macro-generated lazy getter: `if (%value = @x).nil?; @x = build; else %value; end`
        if lazy_root = detect_if_lazy_memo_target(fn, stmt, var_types)
          root_key, field_t, is_unless_style = lazy_root
          init_branch = is_unless_style ? stmt.else_body : stmt.body
          can_yield_init = stmts_can_yield?(init_branch, exec_ctx, fn, var_types)
          record_access(root_key, field_t, is_write: false, is_lazy_memo: false, rhs_can_yield: false, is_simple_scalar: false, is_collection_op: false, is_string_cache: false, is_ssl_read: false, is_ssl_write: false, locks: active_locks, phase: phase, contexts: contexts, fn: fn, span: stmt.span, in_multi_iter: in_multi_iter, escape: escape, mhp: mhp, imm: imm, conf: conf)
          record_access(root_key, field_t, is_write: true, is_lazy_memo: true, rhs_can_yield: can_yield_init, is_simple_scalar: false, is_collection_op: false, is_string_cache: false, is_ssl_read: false, is_ssl_write: false, locks: active_locks, phase: phase, contexts: contexts, fn: fn, span: stmt.span, in_multi_iter: in_multi_iter, escape: escape, mhp: mhp, imm: imm, conf: conf)
        end
      when "assign", "ivar_assign"
        if target = stmt.target
          if cb_locals = callback_locals
            if !target.starts_with?('@') && !target.starts_with?('$') && !target.includes?('[')
              cb_locals << target
            end
          end
          if target.starts_with?('@') || target.starts_with?('$')
            root_key, field_t = canonical_var_root(fn.owner, target, var_types)
            simple_scalar = simple_scalar_assign?(target, stmt.expr, field_t)
            record_access(root_key, field_t, is_write: true, is_lazy_memo: false, rhs_can_yield: false, is_simple_scalar: simple_scalar, is_collection_op: false, is_string_cache: false, is_ssl_read: false, is_ssl_write: false, locks: active_locks, phase: phase, contexts: contexts, fn: fn, span: stmt.span, in_multi_iter: in_multi_iter, escape: escape, mhp: mhp, imm: imm, conf: conf)
            check_cooperative_yield_access(fn, root_key, field_t, is_write: true, span: stmt.span, locks: active_locks, phase: phase, contexts: contexts, pre_yield: pre_yield, seen_yield: seen_yield, reported_mt005: reported_mt005, exec_ctx: exec_ctx, escape: escape, mhp: mhp, conf: conf)
          end
        end
        if expr = stmt.expr
          seen_yield = walk_expr(fn, expr, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
        end
        return seen_yield
      when "expr"
        if expr = stmt.expr
          # Track explicit lock/unlock calls along sequential paths in the same block.
          if explicit_lock = match_explicit_lock_call(expr)
            lock_name, mode, is_acquire = explicit_lock
            if is_acquire
              active_locks << LockHold.new(lock_name, mode)
            else
              idx = active_locks.rindex { |h| h.name == lock_name }
              active_locks.delete_at(idx) if idx
            end
            return seen_yield
          end
        end
      end

      if cond = stmt.cond
        seen_yield = walk_expr(fn, cond, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
      end
      if expr = stmt.expr
        seen_yield = walk_expr(fn, expr, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
      end
      loop_flag = in_multi_iter || stmt.kind == "while"
      stmt.body.each do |s|
        seen_yield = walk_stmt(fn, s, var_types, local_vars, active_locks, phase, contexts, loop_flag, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
      end
      stmt.else_body.each do |s|
        seen_yield = walk_stmt(fn, s, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
      end
      stmt.ensure_body.each do |s|
        seen_yield = walk_stmt(fn, s, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
      end
      seen_yield
    end

    private def walk_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      local_vars : Set(String),
      active_locks : Array(LockHold),
      phase : BootPhase,
      contexts : Set(ContextInstance),
      in_multi_iter : Bool,
      escape : EscapeResult,
      mhp : MhpAnalyzer::Result,
      imm : ImmutabilityAnalyzer::Result,
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      conf : ConfinementAnalyzer,
      exec_ctx : ExecutionContextResult,
      default_ctx : ContextInstance,
      pre_yield : Hash(String, Array(YieldAccessRecord)),
      seen_yield : Bool,
      reported_mt005 : Set(String),
      callback_locals : Set(String)? = nil,
      captured_collections : Set(String) = Set(String).new,
    ) : Bool
      # Detect `@cache ||= rhs` / `@@cache ||= rhs` lowered as BoolOr(ivar/cvar, block([assign ivar/cvar, ...])).
      if lazy_or = detect_or_lazy_memo(fn, expr, var_types)
        root_key, field_t, rhs_expr = lazy_or
        can_yield_rhs = expr_can_yield?(rhs_expr, exec_ctx, fn, var_types)
        record_access(root_key, field_t, is_write: false, is_lazy_memo: false, rhs_can_yield: false, is_simple_scalar: false, is_collection_op: false, is_string_cache: false, is_ssl_read: false, is_ssl_write: false, locks: active_locks, phase: phase, contexts: contexts, fn: fn, span: expr.span, in_multi_iter: in_multi_iter, escape: escape, mhp: mhp, imm: imm, conf: conf)
        record_access(root_key, field_t, is_write: true, is_lazy_memo: true, rhs_can_yield: can_yield_rhs, is_simple_scalar: false, is_collection_op: false, is_string_cache: false, is_ssl_read: false, is_ssl_write: false, locks: active_locks, phase: phase, contexts: contexts, fn: fn, span: expr.span, in_multi_iter: in_multi_iter, escape: escape, mhp: mhp, imm: imm, conf: conf)
        return seen_yield || can_yield_rhs
      end

      if expr.kind == "call" && ExecutionContextAnalyzer::CONCURRENT_CALLBACK_METHODS.includes?(expr.name || "")
        if target = expr.target
          seen_yield = walk_expr(fn, target, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
        end
        expr.args.each do |arg|
          seen_yield = walk_expr(fn, arg, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
        end
        if blk = expr.inlined_block
          cb_locals = callback_locals ? callback_locals.dup : Set(String).new
          expr.block_params.try &.each { |bp| cb_locals << bp }
          cb_ctxs = Set{default_ctx}
          cb_pre = {} of String => Array(YieldAccessRecord)
          cb_seen = false
          blk.each do |s|
            cb_seen = walk_stmt(fn, s, var_types, local_vars, ([] of LockHold), BootPhase::ConcurrentSteadyState, cb_ctxs, true, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, cb_pre, cb_seen, reported_mt005, cb_locals, captured_collections)
          end
        end
        return seen_yield
      end

      if expr.kind == "call" && expr.name == "spawn"
        spawn_ctx = infer_expr_spawn_ctx(expr, contexts, default_ctx)
        spawn_ctxs = Set{spawn_ctx}
        if target = expr.target
          walk_expr(fn, target, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
        end
        if blk = expr.inlined_block
          inner = (blk.size == 1 && blk.first.kind == "spawn") ? blk.first.body : blk
          spawn_pre = {} of String => Array(YieldAccessRecord)
          spawn_seen = false
          inner.each do |s|
            spawn_seen = walk_stmt(fn, s, var_types, local_vars, ([] of LockHold), BootPhase::ConcurrentSteadyState, spawn_ctxs, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, spawn_pre, spawn_seen, reported_mt005, callback_locals, captured_collections)
          end
        end
        return seen_yield
      end

      if expr.kind == "call" && (blk = expr.inlined_block) && blk.size == 1 && blk.first.kind == "spawn"
        walk_stmt(fn, blk.first, var_types, local_vars, ([] of LockHold), BootPhase::ConcurrentSteadyState, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, {} of String => Array(YieldAccessRecord), false, reported_mt005, callback_locals, captured_collections)
        return seen_yield
      end

      if expr.kind == "call" && (blk = expr.inlined_block) && blk.size == 1 && blk.first.kind == "sync"
        return walk_stmt(fn, blk.first, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
      end

      if expr.kind == "ivar" || expr.kind == "cvar" || expr.kind == "global"
        if name = expr.name
          root_key, field_t = canonical_var_root(fn.owner, name, var_types)
          record_access(root_key, field_t, is_write: false, is_lazy_memo: false, rhs_can_yield: false, is_simple_scalar: false, is_collection_op: false, is_string_cache: false, is_ssl_read: false, is_ssl_write: false, locks: active_locks, phase: phase, contexts: contexts, fn: fn, span: expr.span, in_multi_iter: in_multi_iter, escape: escape, mhp: mhp, imm: imm, conf: conf)
          check_cooperative_yield_access(fn, root_key, field_t, is_write: false, span: expr.span, locks: active_locks, phase: phase, contexts: contexts, pre_yield: pre_yield, seen_yield: seen_yield, reported_mt005: reported_mt005, exec_ctx: exec_ctx, escape: escape, mhp: mhp, conf: conf)
        end
        return seen_yield
      end

      if expr.kind == "const"
        if name = expr.name
          tname = resolve_expr_type(expr, var_types)
          base = EscapeAnalyzer.base_type_name(tname)
          if !tname.ends_with?(".class") && UNSAFE_COLLECTIONS.includes?(base)
            root_key, field_t = canonical_var_root(fn.owner, "const:#{name}", var_types)
            field_t = tname if field_t.empty? || field_t == "Unknown"
            record_access(root_key, field_t, is_write: false, is_lazy_memo: false, rhs_can_yield: false, is_simple_scalar: false, is_collection_op: false, is_string_cache: false, is_ssl_read: false, is_ssl_write: false, locks: active_locks, phase: phase, contexts: contexts, fn: fn, span: expr.span, in_multi_iter: in_multi_iter, escape: escape, mhp: mhp, imm: imm, conf: conf)
            check_cooperative_yield_access(fn, root_key, field_t, is_write: false, span: expr.span, locks: active_locks, phase: phase, contexts: contexts, pre_yield: pre_yield, seen_yield: seen_yield, reported_mt005: reported_mt005, exec_ctx: exec_ctx, escape: escape, mhp: mhp, conf: conf)
          end
        end
        return seen_yield
      end

      if expr.kind == "call" || (expr.kind == "prim" && expr.op == CIR::PrimOp::CrystalShl)
        mname = expr.name || ""
        recv = expr.target || (expr.kind == "prim" ? expr.args.first? : nil)
        if recv
          resolved = resolve_root_for_receiver(fn, recv, var_types, exec_ctx)
          if !resolved && recv.kind == "var" && (vname = recv.name) && !vname.starts_with?('%')
            is_shadowed = callback_locals.try(&.includes?(vname)) || false
            if !is_shadowed && (!callback_locals.nil? || captured_collections.includes?(vname))
              vt = resolve_expr_type(recv, var_types)
              base_vt = EscapeAnalyzer.base_type_name(vt)
              if UNSAFE_COLLECTIONS.includes?(base_vt)
                resolved = {"#{fn.id}:#{vname}", vt}
              end
            end
          end
          if resolved
            root_key, field_t = resolved
            base = EscapeAnalyzer.base_type_name(field_t)
            is_col_write = COLLECTION_MUTATING_METHODS.includes?(mname)
            is_col_read = COLLECTION_READ_METHODS.includes?(mname)
            is_str_cache = base == "String" && STRING_CACHE_METHODS.includes?(mname)
            is_ssl = ssl_socket_type?(field_t)
            is_ssl_r = is_ssl && SSL_READ_METHODS.includes?(mname)
            is_ssl_w = is_ssl && SSL_WRITE_METHODS.includes?(mname)

            if UNSAFE_COLLECTIONS.includes?(base) && (is_col_write || is_col_read)
              record_access(root_key, field_t, is_write: is_col_write, is_lazy_memo: false, rhs_can_yield: false, is_simple_scalar: false, is_collection_op: true, is_string_cache: false, is_ssl_read: false, is_ssl_write: false, locks: active_locks, phase: phase, contexts: contexts, fn: fn, span: expr.span, in_multi_iter: in_multi_iter, escape: escape, mhp: mhp, imm: imm, conf: conf)
              check_cooperative_yield_access(fn, root_key, field_t, is_write: is_col_write, span: expr.span, locks: active_locks, phase: phase, contexts: contexts, pre_yield: pre_yield, seen_yield: seen_yield, reported_mt005: reported_mt005, exec_ctx: exec_ctx, escape: escape, mhp: mhp, conf: conf)
            elsif is_str_cache
              record_access(root_key, field_t, is_write: true, is_lazy_memo: false, rhs_can_yield: false, is_simple_scalar: false, is_collection_op: false, is_string_cache: true, is_ssl_read: false, is_ssl_write: false, locks: active_locks, phase: phase, contexts: contexts, fn: fn, span: expr.span, in_multi_iter: in_multi_iter, escape: escape, mhp: mhp, imm: imm, conf: conf)
            elsif is_ssl_r || is_ssl_w
              record_access(root_key, field_t, is_write: is_ssl_w, is_lazy_memo: false, rhs_can_yield: false, is_simple_scalar: false, is_collection_op: false, is_string_cache: false, is_ssl_read: is_ssl_r, is_ssl_write: is_ssl_w, locks: active_locks, phase: phase, contexts: contexts, fn: fn, span: expr.span, in_multi_iter: in_multi_iter, escape: escape, mhp: mhp, imm: imm, conf: conf)
            end
          else
            seen_yield = walk_expr(fn, recv, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
          end
        end

        start_idx = expr.target.nil? && expr.kind == "prim" ? 1 : 0
        expr.args[start_idx..]?.try &.each do |arg|
          seen_yield = walk_expr(fn, arg, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
        end

        if blk = expr.inlined_block
          extra = LockPropagation.resolve_block_locks(yield_locks, fn, expr, var_types, local_vars)
          blk_locks = extra.empty? ? active_locks : active_locks + extra.map { |l| LockHold.new(l, "exclusive") }
          blk_multi = in_multi_iter || ExecutionContextAnalyzer::MULTI_ITER_METHODS.includes?(mname)
          blk_cb_locals = if (cb_l = callback_locals) && (bps = expr.block_params) && !bps.empty?
                            next_cb = cb_l.dup
                            bps.each { |bp| next_cb << bp }
                            next_cb
                          else
                            callback_locals
                          end
          blk.each do |s|
            seen_yield = walk_stmt(fn, s, var_types, local_vars, blk_locks, phase, contexts, blk_multi, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, blk_cb_locals, captured_collections)
          end
        end

        if direct_yield_call?(expr, exec_ctx, fn, var_types) && active_locks.empty?
          seen_yield = true
        end
        return seen_yield
      end

      if expr.kind == "yield"
        if target = expr.target
          seen_yield = walk_expr(fn, target, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
        end
        expr.args.each do |arg|
          seen_yield = walk_expr(fn, arg, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
        end
        return seen_yield
      end

      if target = expr.target
        seen_yield = walk_expr(fn, target, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
      end
      expr.args.each do |arg|
        seen_yield = walk_expr(fn, arg, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
      end
      if blk = expr.inlined_block
        blk.each do |s|
          seen_yield = walk_stmt(fn, s, var_types, local_vars, active_locks, phase, contexts, in_multi_iter, escape, mhp, imm, yield_locks, conf, exec_ctx, default_ctx, pre_yield, seen_yield, reported_mt005, callback_locals, captured_collections)
        end
      end
      seen_yield
    end

    private def record_access(
      state_root : String,
      type_name : String,
      is_write : Bool,
      is_lazy_memo : Bool,
      rhs_can_yield : Bool,
      is_simple_scalar : Bool,
      is_collection_op : Bool,
      is_string_cache : Bool,
      is_ssl_read : Bool,
      is_ssl_write : Bool,
      locks : Array(LockHold),
      phase : BootPhase,
      contexts : Set(ContextInstance),
      fn : CIR::Function,
      span : CIR::Span,
      in_multi_iter : Bool,
      escape : EscapeResult,
      mhp : MhpAnalyzer::Result,
      imm : ImmutabilityAnalyzer::Result,
      conf : ConfinementAnalyzer,
    ) : Nil
      return if sync_handle_field?(type_name)
      if (idx = state_root.index('#')) && !state_root[(idx + 1)..].includes?(':')
        owner = state_root[0...idx]
        ivar = state_root[(idx + 1)..]
        if td = @types_by_name[owner]?
          return if td.kind == CIR::TypeKind::Struct || td.immutable || td.annotations.includes?("Immutable")
        end
        return if conf.confined_type?(owner)
        return if !escape.shared_type?(owner) && !escape.shared_ivar?(owner, ivar)
        return if !mhp.may_race_ivar?(owner, ivar)
        return if is_collection_op && imm.readonly_collection?(owner, ivar)
        if !is_lazy_memo && !is_collection_op && imm.effectively_immutable?(owner, ivar)
          return
        end
      end

      rel_file = normalize_file(span.file)
      acc = StateAccess.new(
        state_root: state_root,
        type_name: type_name,
        is_write: is_write,
        is_lazy_memo: is_lazy_memo,
        rhs_can_yield: rhs_can_yield,
        is_simple_scalar_update: is_simple_scalar,
        is_collection_op: is_collection_op,
        is_string_cache: is_string_cache,
        is_ssl_read: is_ssl_read,
        is_ssl_write: is_ssl_write,
        locks: locks.dup,
        phase: phase,
        contexts: contexts.dup,
        fn_id: fn.id,
        method_name: fn.name,
        file: rel_file,
        line: span.line,
        in_multi_iter: in_multi_iter,
      )
      (@accesses[state_root] ||= [] of StateAccess) << acc
    end

    private def check_cooperative_yield_access(
      fn : CIR::Function,
      state_root : String,
      type_name : String,
      is_write : Bool,
      span : CIR::Span,
      locks : Array(LockHold),
      phase : BootPhase,
      contexts : Set(ContextInstance),
      pre_yield : Hash(String, Array(YieldAccessRecord)),
      seen_yield : Bool,
      reported_mt005 : Set(String),
      exec_ctx : ExecutionContextResult,
      escape : EscapeResult,
      mhp : MhpAnalyzer::Result,
      conf : ConfinementAnalyzer,
    ) : Nil
      return unless locks.empty?
      return if phase == BootPhase::PreConcurrencyBoot
      return if sync_handle_field?(type_name)
      return if reported_mt005.includes?(state_root)
      if (idx = state_root.index('#')) && !state_root[(idx + 1)..].includes?(':')
        owner = state_root[0...idx]
        ivar = state_root[(idx + 1)..]
        return if conf.confined_type?(owner)
        return if !escape.shared_type?(owner) && !escape.shared_ivar?(owner, ivar)
        return if !mhp.may_race_ivar?(owner, ivar)
      end

      eff_ctx = exec_ctx.effective_context_for(contexts, @options.assume_parallel_default)
      return if @options.context_filter && eff_ctx == ExecContextKind::Isolated

      # Only report cooperative MT005 for re-entrant mutation across a yield
      # inside the same function (write -> yield -> write/read or read -> yield -> write).
      rec = YieldAccessRecord.new(
        state_root: state_root,
        type_name: type_name,
        is_write: is_write,
        file: normalize_file(span.file),
        line: span.line,
        method_name: fn.name,
        fn_id: fn.id,
        context_mode: eff_ctx,
      )

      if seen_yield
        if priors = pre_yield[state_root]?
          if prior = priors.find { |p| p.is_write || is_write }
            reported_mt005 << state_root
            w_site = WitnessSite.new(prior.file, prior.line, prior.method_name)
            c_site = WitnessSite.new(rec.file, rec.line, rec.method_name)
            fix = "Do not read/mutate `#{state_root}` across a `CanYield` suspension point: snapshot state into locals before yielding, compute outside the critical section, and re-validate/commit without yielding (avoid holding `Sync::Mutex` across I/O)."
            fp = StToMtAuditor.compute_fingerprint("MT005", TIER3_COOPERATIVE, state_root, w_site.method, c_site.method)
            @yield_findings << ClusteredFinding.new(
              repo: @options.repo,
              commit: @options.commit,
              fingerprint: fp,
              rule_id: "MT005",
              migration_tier: TIER3_COOPERATIVE,
              state_root: state_root,
              context_mode: eff_ctx.to_s,
              locks_on_write: [] of String,
              locks_on_read: [] of String,
              effects: ["SharedRead", "SharedMut", "CanYield"],
              witness_write: w_site,
              witness_conflict: c_site,
              suppressed_sites_count: 0,
              suggested_fix: fix,
            )
          end
        end
      else
        (pre_yield[state_root] ||= [] of YieldAccessRecord) << rec
      end
    end

    private def evaluate_state_roots(exec_ctx : ExecutionContextResult) : Array(ClusteredFinding)
      findings = [] of ClusteredFinding
      writes_by_fn_owner = {} of Tuple(String, String) => Set(String)
      @accesses.each do |sr, list|
        owner = if idx = sr.index('#')
                  sr[0...idx]
                elsif idx = sr.index("::@@")
                  sr[0...idx]
                else
                  ""
                end
        next if owner.empty?
        list.each do |a|
          next unless a.is_write
          (writes_by_fn_owner[{a.fn_id, owner}] ||= Set(String).new) << sr
        end
      end
      multi_field_writer_fns = Set(String).new
      writes_by_fn_owner.each do |(fn_id, _owner), roots|
        multi_field_writer_fns << fn_id if roots.size >= 2
      end

      @accesses.keys.sort.each do |state_root|
        raw_accs = @accesses[state_root]
        next if raw_accs.empty?

        # Rule C1: Pre-Spawn Boot Phase Dominator Filter
        # PreConcurrencyBoot accesses execute strictly prior to any concurrency barrier
        # and cannot race with ConcurrentSteadyState accesses.
        accs = if @options.boot_filter
                 raw_accs.select { |a| a.phase == BootPhase::ConcurrentSteadyState }
               else
                 raw_accs
               end
        next if accs.empty?

        writes = accs.select(&.is_write)
        next if writes.empty?

        # Rule C2: ExecutionContext Scoping Matrix
        all_ctxs = Set(ContextInstance).new
        accs.each { |a| a.contexts.each { |c| all_ctxs << c } }
        eff_ctx = exec_ctx.effective_context_for(all_ctxs, @options.assume_parallel_default)
        if @options.context_filter && (eff_ctx == ExecContextKind::Isolated || eff_ctx == ExecContextKind::Concurrent)
          next
        end

        # Build conflicting (write, conflict) pairs.
        conflict_pairs = [] of Tuple(StateAccess, StateAccess)
        writes.each do |w|
          accs.each do |c|
            next if protected_pair?(w, c)
            # A single access site only conflicts with itself if executed by multiple parallel instances
            # or when mutating a class/global collection across concurrent steady-state calls.
            is_global_collection_write = w.is_collection_op && (state_root.includes?("::@@") || state_root.starts_with?('$') || state_root.starts_with?("const:"))
            if w.site_key == c.site_key && !w.in_multi_iter && accs.size == 1 && !w.is_lazy_memo && !is_global_collection_write
              next
            end
            # Avoid self-pairing when another distinct conflicting site exists (handled in selection below).
            conflict_pairs << {w, c}
          end
        end
        next if conflict_pairs.empty?

        distinct_pairs = conflict_pairs.reject { |(w, c)| w.site_key == c.site_key }
        active_pairs = distinct_pairs.empty? ? conflict_pairs : distinct_pairs

        # Determine if this state_root represents a real race worth emitting.
        has_asymmetric = active_pairs.any? { |(w, c)| !w.locks.empty? && c.locks.empty? }
        has_lazy_memo = writes.any?(&.is_lazy_memo)
        has_ssl_duplex = accs.any?(&.is_ssl_read) && accs.any?(&.is_ssl_write)
        has_string_cache = accs.any?(&.is_string_cache)
        has_collection = accs.any?(&.is_collection_op)

        field_type = accs.map(&.type_name).find { |t| !t.empty? && t != "Unknown" } || "Unknown"
        if ssl_socket_type?(field_type) && !has_ssl_duplex && accs.all? { |a| a.is_ssl_read || a.is_ssl_write }
          next
        end
        byte_size = lookup_field_byte_size(state_root) || MTAuditor.abi_size_of(field_type, @types_by_name)
        is_multiword = byte_size > 8

        # Keep single-word non-asymmetric non-lazy fields out unless they are unguarded shared writes in Parallel.
        unless has_asymmetric || has_lazy_memo || has_ssl_duplex || has_string_cache || has_collection || is_multiword
          # Skip if every access is locked consistently or only 1 single-threaded write.
          next if active_pairs.all? { |(w, c)| !w.locks.empty? && !c.locks.empty? }
        end

        rule_id, tier, effects = classify_rule_and_tier(
          has_ssl_duplex: has_ssl_duplex,
          has_string_cache: has_string_cache,
          has_collection: has_collection,
          has_asymmetric: has_asymmetric,
          has_lazy_memo: has_lazy_memo,
          is_multiword: is_multiword,
          writes: writes,
        )

        # Deterministic Witness Selection Priority (Rule A1):
        # 1. Asymmetric lock (`!w.locks.empty? && c.locks.empty?`)
        # 2. Live production callers > init_*/load_default_*/load_from_*/setup_*/load!/uncalled helpers
        # 3. Distinct `(write, write)` > distinct `(write, read)` > same-site
        # 4. Lexicographical `(file, line, method)`
        sorted_pairs = active_pairs.sort_by do |(w, c)|
          asym_rank = (!w.locks.empty? && c.locks.empty?) ? 0 : 1
          live_rank = witness_live_rank(w, exec_ctx) + witness_live_rank(c, exec_ctx)
          kind_rank = if w.site_key != c.site_key && c.is_write
                        0
                      elsif w.site_key != c.site_key
                        1
                      else
                        2
                      end
          {asym_rank, live_rank, kind_rank, w.file, w.line, w.method_name, c.file, c.line, c.method_name}
        end

        best_w, best_c = sorted_pairs.first

        unique_sites = Set(Tuple(String, Int32, String)).new
        active_pairs.each do |(w, c)|
          unique_sites << w.site_key
          unique_sites << c.site_key
        end
        read_sites = accs.reject(&.is_write).map(&.site_key).uniq.size
        write_sites = writes.map(&.site_key).uniq.size
        all_simple = writes.all? { |w| w.is_simple_scalar_update && !multi_field_writer_fns.includes?(w.fn_id) }
        memo_yields = writes.any? { |w| w.is_lazy_memo && w.rhs_can_yield }

        prefer_mutex = if idx = state_root.index('#')
                         owner = state_root[0...idx]
                         @types_by_name[owner]?.try { |td| td.parents.try(&.any?(&.includes?("Serializable"))) || false } || false
                       else
                         false
                       end

        fix = if has_ssl_duplex
                "Guard all `OpenSSL::SSL::Socket` reads and writes on `#{state_root}` with a single `Sync::Mutex#synchronize` (OpenSSL objects are not thread-safe for concurrent duplex I/O)."
              elsif has_string_cache
                "Avoid calling `String#size` / char indexing concurrently on shared `#{state_root}` without `Sync::Mutex#synchronize` (Crystal lazily mutates `@length`)."
              else
                StToMtAuditor.compute_suggested_fix(
                  state_type: field_type,
                  is_lazy_memoization: has_lazy_memo,
                  critical_section_can_yield: memo_yields,
                  all_mutations_simple_scalar: all_simple,
                  read_site_count: read_sites,
                  write_site_count: write_sites,
                  prefer_mutex_over_atomic: prefer_mutex,
                )
              end

        if @options.cluster && !@options.verbose
          witness_count = best_w.site_key == best_c.site_key ? 1 : 2
          suppressed = {unique_sites.size - witness_count, 0}.max
          fp = StToMtAuditor.compute_fingerprint(rule_id, tier, state_root, best_w.method_name, best_c.method_name)
          findings << ClusteredFinding.new(
            repo: @options.repo,
            commit: @options.commit,
            fingerprint: fp,
            rule_id: rule_id,
            migration_tier: tier,
            state_root: state_root,
            context_mode: eff_ctx.to_s,
            locks_on_write: best_w.lock_names,
            locks_on_read: best_c.lock_names,
            effects: effects,
            witness_write: best_w.to_witness,
            witness_conflict: best_c.to_witness,
            suppressed_sites_count: suppressed,
            suggested_fix: fix,
          )
        else
          # Expanded mode (--verbose or --no-cluster): emit one entry per unique conflicting site paired with best_w.
          seen_sites = Set(Tuple(String, Int32, String)).new
          other_sites = [] of StateAccess
          active_pairs.each do |(w, c)|
            if c.site_key != best_w.site_key && !seen_sites.includes?(c.site_key)
              seen_sites << c.site_key
              other_sites << c
            elsif w.site_key != best_w.site_key && !seen_sites.includes?(w.site_key)
              seen_sites << w.site_key
              other_sites << w
            end
          end
          if other_sites.empty?
            other_sites << best_c
          end
          other_sites.sort_by! { |s| {s.file, s.line, s.method_name} }
          other_sites.each do |c|
            fp = StToMtAuditor.compute_fingerprint(rule_id, tier, state_root, best_w.method_name, c.method_name)
            findings << ClusteredFinding.new(
              repo: @options.repo,
              commit: @options.commit,
              fingerprint: fp,
              rule_id: rule_id,
              migration_tier: tier,
              state_root: state_root,
              context_mode: eff_ctx.to_s,
              locks_on_write: best_w.lock_names,
              locks_on_read: c.lock_names,
              effects: effects,
              witness_write: best_w.to_witness,
              witness_conflict: c.to_witness,
              suppressed_sites_count: 0,
              suggested_fix: fix,
            )
          end
        end
      end
      findings
    end

    private def witness_live_rank(acc : StateAccess, exec_ctx : ExecutionContextResult) : Int32
      m = acc.method_name
      return 1 if m.starts_with?("init_") || m.starts_with?("load_default_") || m.starts_with?("load_from_") || m.starts_with?("setup_") || m == "load!"
      if acc.fn_id != "<main>" &&
         !exec_ctx.called_fns.includes?(acc.fn_id) &&
         !exec_ctx.called_method_names.includes?(m) &&
         !ExecutionContextAnalyzer::LIVE_ROOT_METHOD_NAMES.includes?(m)
        return 1
      end
      0
    end

    private def classify_rule_and_tier(
      has_ssl_duplex : Bool,
      has_string_cache : Bool,
      has_collection : Bool,
      has_asymmetric : Bool,
      has_lazy_memo : Bool,
      is_multiword : Bool,
      writes : Array(StateAccess),
    ) : Tuple(String, String, Array(String))
      effects = ["SharedRead", "SharedMut"]
      effects << "CanYield" if writes.any?(&.rhs_can_yield)
      if has_ssl_duplex
        {"MT004", TIER2_FFI, effects + ["UnsafePtr"]}
      elsif has_string_cache
        {"MT003", TIER1_PARALLEL, effects}
      elsif has_collection && !has_asymmetric && !has_lazy_memo
        {"MT002", TIER1_PARALLEL, effects}
      else
        {"MT001", TIER1_PARALLEL, effects}
      end
    end

    private def emit_region_findings(region_res : RegionIsolationResult) : Array(ClusteredFinding)
      source = @options.region_decay ? region_res.violations : (region_res.violations + region_res.raw_transfers)
      findings = [] of ClusteredFinding
      seen = Set(Tuple(String, String)).new
      source.each do |v|
        key = {v.state_root, v.use_kind == "raw_transfer" ? "raw" : "racy"}
        next if @options.cluster && !@options.verbose && seen.includes?(key)
        seen << key

        w_site = WitnessSite.new(normalize_file(v.transfer_site.file), v.transfer_site.line, v.method_name)
        c_site = WitnessSite.new(normalize_file(v.use_site.file), v.use_site.line, v.method_name)
        fp = StToMtAuditor.compute_fingerprint("MT001", TIER1_PARALLEL, v.state_root, w_site.method, c_site.method)
        fix = "Avoid reading, mutating, or re-sending `#{v.var_name}` after transferring ownership via `#{v.transfer_kind}`; allocate a fresh buffer per iteration/send or wrap shared state in `Sync::Exclusive(#{v.type_name})`."
        findings << ClusteredFinding.new(
          repo: @options.repo,
          commit: @options.commit,
          fingerprint: fp,
          rule_id: "MT001",
          migration_tier: TIER1_PARALLEL,
          state_root: v.state_root,
          context_mode: "Parallel",
          locks_on_write: [] of String,
          locks_on_read: [] of String,
          effects: ["SharedRead", "SharedMut", "CanYield"],
          witness_write: w_site,
          witness_conflict: c_site,
          suppressed_sites_count: 0,
          suggested_fix: fix,
        )
      end
      findings
    end

    private def emit_monitor_lock_confinement_findings(
      exec_ctx : ExecutionContextResult,
      conf : ConfinementAnalyzer,
    ) : Array(ClusteredFinding)
      findings = [] of ClusteredFinding
      mon_diags = MonitorAnalyzer.audit(@mod, manifest: @options.manifest)
      lg = LockGraph.new(@mod)
      lg.build
      conf_diags = conf.audit

      lg.cycles.each do |cycle|
        classes = cycle.nodes.map(&.class_name).reject(&.empty?).uniq
        state_root = if classes.size == 1
                       "#{classes.first}##{cycle.nodes.map(&.lock_name).join(" -> ")}"
                     else
                       cycle.trace
                     end
        first_edge = cycle.edges.first?
        last_edge = cycle.edges.last?
        w_span = first_edge.try(&.span) || cycle.span
        c_span = last_edge.try(&.span) || cycle.span
        w_method = first_edge.try { |e| e.function_id.split('@', 2).first.split('#').last.split('.').last } || "<cycle>"
        c_method = last_edge.try { |e| (e.via_call || e.function_id).split('@', 2).first.split('#').last.split('.').last } || w_method
        w_site = WitnessSite.new(normalize_file(w_span.file), w_span.line, w_method)
        c_site = WitnessSite.new(normalize_file(c_span.file), c_span.line, c_method)
        cycle_locks = cycle.nodes.map(&.lock_name).uniq.sort
        fp = StToMtAuditor.compute_fingerprint("MT006", TIER1_PARALLEL, state_root, w_method, c_method)
        findings << ClusteredFinding.new(
          repo: @options.repo,
          commit: @options.commit,
          fingerprint: fp,
          rule_id: "MT006",
          migration_tier: TIER1_PARALLEL,
          state_root: state_root,
          context_mode: "Parallel",
          locks_on_write: cycle_locks,
          locks_on_read: cycle_locks,
          effects: ["SharedMut"],
          witness_write: w_site,
          witness_conflict: c_site,
          suppressed_sites_count: 0,
          suggested_fix: "Enforce a strict global lock acquisition order across `Sync::Mutex` instances to eliminate the AB-BA deadlock cycle.",
        )
      end

      (mon_diags + conf_diags).each do |d|
        short_id, tier, fix = case d.code
                              when MonitorAnalyzer::CODE_REENTRANT_HOLD
                                {"MT005", TIER3_COOPERATIVE, "Release the reentrant lock before calling external callbacks, or restructure to a non-reentrant `Sync::Mutex`."}
                              when MonitorAnalyzer::CODE_UNGUARDED_FIELD
                                {"MT007", TIER1_PARALLEL, "Acquire the declared `@[GuardedBy]` lock using `Sync::Mutex#synchronize` before accessing this field."}
                              when ConfinementAnalyzer::CODE_CONFINEMENT_BREACH
                                {"MT008", TIER1_PARALLEL, "Restrict calls to the confined owner fiber or route cross-fiber requests through a `Channel`."}
                              else
                                {d.code, TIER1_PARALLEL, "Guard shared state with `Sync::Mutex#synchronize` or `Sync::Exclusive(T)`."}
                              end
        method_guess = extract_method_from_msg(d.message)
        root_guess = extract_root_from_msg(d.message, short_id)
        site = WitnessSite.new(normalize_file(d.span.file), d.span.line, method_guess)
        fp = StToMtAuditor.compute_fingerprint(short_id, tier, root_guess, method_guess, method_guess)
        findings << ClusteredFinding.new(
          repo: @options.repo,
          commit: @options.commit,
          fingerprint: fp,
          rule_id: short_id,
          migration_tier: tier,
          state_root: root_guess,
          context_mode: "Parallel",
          locks_on_write: [] of String,
          locks_on_read: [] of String,
          effects: short_id == "MT005" ? ["SharedMut", "CanYield"] : ["SharedMut"],
          witness_write: site,
          witness_conflict: site,
          suppressed_sites_count: 0,
          suggested_fix: fix,
        )
      end
      return findings unless @options.cluster && !@options.verbose

      grouped = {} of Tuple(String, String) => Array(ClusteredFinding)
      findings.each do |f|
        (grouped[{f.rule_id, f.state_root}] ||= [] of ClusteredFinding) << f
      end

      clustered = [] of ClusteredFinding
      grouped.keys.sort.each do |key|
        group = grouped[key]
        sorted = group.sort_by do |f|
          {f.witness_write.file, f.witness_write.line, f.witness_write.method}
        end
        best = sorted.first
        clustered << ClusteredFinding.new(
          repo: best.repo,
          commit: best.commit,
          fingerprint: best.fingerprint,
          rule_id: best.rule_id,
          migration_tier: best.migration_tier,
          state_root: best.state_root,
          context_mode: best.context_mode,
          locks_on_write: best.locks_on_write,
          locks_on_read: best.locks_on_read,
          effects: best.effects,
          witness_write: best.witness_write,
          witness_conflict: best.witness_conflict,
          suppressed_sites_count: group.size - 1,
          suggested_fix: best.suggested_fix,
        )
      end
      clustered
    end

    private def protected_pair?(w : StateAccess, c : StateAccess) : Bool
      return false if w.locks.empty? || c.locks.empty?
      w.locks.any? do |wl|
        next false unless wl.mode == "exclusive"
        c.locks.any? do |cl|
          next false unless cl.name == wl.name
          c.is_write ? cl.mode == "exclusive" : true
        end
      end
    end

    private def detect_or_lazy_memo(fn : CIR::Function, expr : CIR::Expr, var_types : Hash(String, String)) : Tuple(String, String, CIR::Expr)?
      return nil unless expr.kind == "prim" && expr.op == CIR::PrimOp::BoolOr && expr.args.size == 2
      lhs = expr.args[0]
      rhs = expr.args[1]
      return nil unless lhs.kind.in?("ivar", "cvar") && (lhs_name = lhs.name)
      return nil unless rhs.kind == "block" && (blk = rhs.inlined_block)
      assign_stmt = blk.find { |s| s.kind.in?("assign", "ivar_assign") && s.target == lhs_name }
      return nil unless assign_stmt && (val_expr = assign_stmt.expr)
      root_key, field_t = canonical_var_root(fn.owner, lhs_name, var_types)
      {root_key, field_t, val_expr}
    end

    private def detect_if_lazy_memo_target(fn : CIR::Function, stmt : CIR::Stmt, var_types : Hash(String, String)) : Tuple(String, String, Bool)?
      cond = stmt.cond
      return nil unless cond

      # Case A: `if (%value = @items).nil?; @items = build; else %value; end`
      if cond.kind == "call" && cond.name == "nil?" && (tgt = cond.target)
        var_name : String? = nil
        if tgt.kind.in?("ivar", "cvar")
          var_name = tgt.name
        elsif tgt.kind == "block" && (blk = tgt.inlined_block)
          blk.each do |s|
            if s.kind.in?("assign", "ivar_assign") && (e = s.expr) && e.kind.in?("ivar", "cvar")
              var_name = e.name
              break
            end
          end
        end
        if vn = var_name
          if stmts_assign_var?(stmt.body, vn)
            root_key, field_t = canonical_var_root(fn.owner, vn, var_types)
            return {root_key, field_t, false}
          end
        end
      end

      # Case B: `if @x; @x; else @x = build; end` or `if (__temp = @x); __temp; else @x = build; end`
      b_var_name : String? = nil
      if cond.kind.in?("ivar", "cvar")
        b_var_name = cond.name
      elsif cond.kind == "block" && (blk = cond.inlined_block)
        blk.each do |s|
          if s.kind.in?("assign", "ivar_assign") && (e = s.expr) && e.kind.in?("ivar", "cvar")
            b_var_name = e.name
            break
          end
        end
      end
      if (vn = b_var_name) && stmts_assign_var?(stmt.else_body, vn)
        root_key, field_t = canonical_var_root(fn.owner, vn, var_types)
        return {root_key, field_t, true}
      end

      nil
    end

    private def stmts_assign_var?(stmts : Array(CIR::Stmt), var_name : String) : Bool
      stmts.any? do |s|
        (s.kind.in?("assign", "ivar_assign") && s.target == var_name) ||
          stmts_assign_var?(s.body, var_name) ||
          stmts_assign_var?(s.else_body, var_name)
      end
    end

    private def simple_scalar_assign?(target : String, expr : CIR::Expr?, field_type : String) : Bool
      return false unless ATOMIC_SCALAR_TYPES.includes?(field_type.strip)
      return true if expr.nil?
      return true if expr.kind.in?("lit_int", "lit_bool", "var")
      if expr.kind == "prim" && expr.op.in?(CIR::PrimOp::AddChecked, CIR::PrimOp::SubChecked, CIR::PrimOp::AddWrap, CIR::PrimOp::SubWrap)
        return expr.args.any? { |a| a.kind.in?("ivar", "cvar") && a.name == target }
      end
      false
    end

    private def match_explicit_lock_call(expr : CIR::Expr) : Tuple(String, String, Bool)?
      return nil unless expr.kind == "call" && expr.inlined_block.nil?
      recv = expr.target
      return nil unless recv
      recv_name = recv.name || return nil
      norm = LockGraph.normalize_lock_name(recv_name)
      case expr.name
      when "lock"         then {norm, "exclusive", true}
      when "unlock"       then {norm, "exclusive", false}
      when "lock_read"    then {norm, "read", true}
      when "unlock_read"  then {norm, "read", false}
      when "lock_write"   then {norm, "exclusive", true}
      when "unlock_write" then {norm, "exclusive", false}
      else                     nil
      end
    end

    private def stmts_can_yield?(stmts : Array(CIR::Stmt), exec_ctx : ExecutionContextResult, fn : CIR::Function, var_types : Hash(String, String)) : Bool
      stmts.any? do |s|
        next true if s.kind == "spawn" || s.kind == "channel_send"
        next true if s.cond && expr_can_yield?(s.cond.not_nil!, exec_ctx, fn, var_types)
        next true if s.expr && expr_can_yield?(s.expr.not_nil!, exec_ctx, fn, var_types)
        stmts_can_yield?(s.body, exec_ctx, fn, var_types) ||
          stmts_can_yield?(s.else_body, exec_ctx, fn, var_types) ||
          stmts_can_yield?(s.ensure_body, exec_ctx, fn, var_types)
      end
    end

    private def expr_can_yield?(expr : CIR::Expr, exec_ctx : ExecutionContextResult, fn : CIR::Function, var_types : Hash(String, String)) : Bool
      return true if direct_yield_call?(expr, exec_ctx, fn, var_types)
      (expr.target && expr_can_yield?(expr.target.not_nil!, exec_ctx, fn, var_types)) ||
        expr.args.any? { |a| expr_can_yield?(a, exec_ctx, fn, var_types) } ||
        (expr.inlined_block && stmts_can_yield?(expr.inlined_block.not_nil!, exec_ctx, fn, var_types)) ||
        false
    end

    private def direct_yield_call?(expr : CIR::Expr, exec_ctx : ExecutionContextResult, fn : CIR::Function, var_types : Hash(String, String)) : Bool
      return false unless expr.kind == "call"
      mname = expr.name || ""
      recv_name = expr.target.try(&.name) || ""
      return true if mname.in?("spawn", "sleep", "receive", "receive?")
      return true if mname == "yield" && recv_name == "Fiber"
      t = "#{expr.target.try(&.type_name)} #{recv_name}"
      return true if mname == "send" && t.includes?("Channel")
      return true if mname == "wait" && (t.includes?("WaitGroup") || t.includes?("Isolated"))
      if expr.target.nil? && !fn.owner.empty?
        return true if exec_ctx.fn_yields?("#{fn.owner}##{mname}")
      end
      if (tgt = expr.target) && (rt = resolve_expr_type(tgt, var_types)) && !rt.empty?
        base = EscapeAnalyzer.base_type_name(rt).sub(/\.class\z/, "")
        return true if exec_ctx.fn_yields?("#{base}##{mname}") || exec_ctx.fn_yields?("#{base}.#{mname}")
      end
      false
    end

    private def resolve_root_for_receiver(
      fn : CIR::Function,
      recv : CIR::Expr,
      var_types : Hash(String, String),
      exec_ctx : ExecutionContextResult,
    ) : Tuple(String, String)?
      case recv.kind
      when "ivar", "cvar", "global"
        name = recv.name || return nil
        return canonical_var_root(fn.owner, name, var_types)
      when "path", "const"
        name = recv.name || return nil
        tname = resolve_expr_type(recv, var_types)
        return nil if tname.empty? || tname == "Unknown" || tname.ends_with?(".class")
        base = EscapeAnalyzer.base_type_name(tname)
        return {"const:#{name}", tname} if UNSAFE_COLLECTIONS.includes?(base)
      when "call"
        mname = recv.name || return nil
        if recv.args.empty?
          owner = if tgt = recv.target
                    rt = resolve_expr_type(tgt, var_types)
                    if !rt.empty? && rt != "Unknown"
                      EscapeAnalyzer.base_type_name(rt).sub(/\.class\z/, "")
                    else
                      (tgt.name || "").sub(/\.class\z/, "")
                    end
                  else
                    fn.owner
                  end
          if info = exec_ctx.getter_roots[{owner, mname}]?
            return info
          end
        end
      end
      nil
    end

    private def canonical_var_root(owner : String, name : String, var_types : Hash(String, String)) : Tuple(String, String)
      if name.starts_with?("const:")
        raw = name.lchop("const:")
        tname = var_types[name]? || var_types[raw]? || "Unknown"
        {name, tname}
      elsif name.starts_with?("@@")
        tname = lookup_class_field_type(owner, name) || var_types[name]? || "Unknown"
        {"#{owner}::#{name}", tname}
      elsif name.starts_with?('@')
        norm = EscapeAnalyzer.normalize_ivar(name)
        tname = lookup_field_type(owner, norm) || var_types[norm]? || "Unknown"
        {"#{owner}##{norm}", tname}
      else
        tname = var_types[name]? || "Unknown"
        {name, tname}
      end
    end

    private def resolve_stmt_spawn_ctx(stmt : CIR::Stmt, parent_ctxs : Set(ContextInstance), default_ctx : ContextInstance) : ContextInstance
      case stmt.execution_context
      when "Isolated"
        ContextInstance.new(ExecContextKind::Isolated, stmt.context_id || "iso@#{stmt.span}")
      when "Concurrent"
        ContextInstance.new(ExecContextKind::Concurrent, stmt.context_id || "concurrent@#{stmt.span}")
      when "Parallel"
        ContextInstance.new(ExecContextKind::Parallel, stmt.context_id || "parallel")
      else
        if parent_ctxs.size == 1
          pc = parent_ctxs.first
          pc.kind == ExecContextKind::Isolated ? default_ctx : pc
        else
          default_ctx
        end
      end
    end

    private def infer_expr_spawn_ctx(expr : CIR::Expr, parent_ctxs : Set(ContextInstance), default_ctx : ContextInstance) : ContextInstance
      t = "#{expr.target.try(&.type_name)} #{expr.target.try(&.name)}"
      if t.includes?("Fiber::ExecutionContext::Isolated")
        ContextInstance.new(ExecContextKind::Isolated, expr.target.try(&.name) || "iso@#{expr.span}")
      elsif t.includes?("Fiber::ExecutionContext::Concurrent") || t.includes?("SingleThreaded")
        ContextInstance.new(ExecContextKind::Concurrent, expr.target.try(&.name) || "concurrent@#{expr.span}")
      elsif t.includes?("Fiber::ExecutionContext::Parallel") && !t.includes?("default")
        ContextInstance.new(ExecContextKind::Parallel, expr.target.try(&.name) || "parallel")
      else
        parent_ctxs.size == 1 && parent_ctxs.first.kind != ExecContextKind::Isolated ? parent_ctxs.first : default_ctx
      end
    end

    private def sync_handle_field?(type_name : String) : Bool
      t = type_name.strip
      base = EscapeAnalyzer.base_type_name(t)
      SYNC_FIELD_BASES.includes?(t) || SYNC_FIELD_BASES.includes?(base) ||
        base.starts_with?("Sync::") || base.starts_with?("Fiber::ExecutionContext")
    end

    private def ssl_socket_type?(type_name : String) : Bool
      EscapeAnalyzer.unwrap_union_members(type_name).any? do |m|
        base = EscapeAnalyzer.base_type_name(m)
        base == "OpenSSL::SSL::Socket" || base.starts_with?("OpenSSL::SSL::Socket::")
      end
    end

    private def lookup_field_type(owner : String, norm_ivar : String) : String?
      td = @types_by_name[owner]?
      return nil unless td
      td.fields.find { |f| EscapeAnalyzer.normalize_ivar(f.name) == norm_ivar }.try(&.type_name)
    end

    private def lookup_class_field_type(owner : String, cvar_name : String) : String?
      td = @types_by_name[owner]?
      return nil unless td
      td.class_fields.try &.find { |f| f.name == cvar_name }.try(&.type_name)
    end

    private def lookup_field_byte_size(state_root : String) : Int32?
      if idx = state_root.index('#')
        owner = state_root[0...idx]
        norm = EscapeAnalyzer.normalize_ivar(state_root[(idx + 1)..])
        if td = @types_by_name[owner]?
          return td.fields.find { |f| EscapeAnalyzer.normalize_ivar(f.name) == norm }.try(&.byte_size)
        end
      elsif idx = state_root.index("::@@")
        owner = state_root[0...idx]
        cvar = state_root[(idx + 2)..]
        if td = @types_by_name[owner]?
          return td.class_fields.try &.find { |f| f.name == cvar }.try(&.byte_size)
        end
      end
      nil
    end

    private def resolve_expr_type(expr : CIR::Expr, var_types : Hash(String, String)) : String
      t = expr.type_name.strip
      return t if !t.empty? && t != "Unknown"
      if name = expr.name
        return var_types[name]? || t
      end
      t
    end

    private def normalize_file(path : String) : String
      return path unless root = @options.root_dir
      abs_root = File.expand_path(root).rstrip('/')
      abs_path = File.expand_path(path, abs_root)
      return abs_path[(abs_root.size + 1)..] if abs_path.starts_with?(abs_root + "/")
      path
    rescue
      path
    end

    private def extract_method_from_msg(msg : String) : String
      if m = msg.match(/\bin\s+([A-Za-z0-9_:]+#[A-Za-z0-9_?!]+)/)
        m[1].split('#').last
      elsif m = msg.match(/\bin\s+([A-Za-z0-9_:]+)/)
        m[1]
      else
        "<unknown>"
      end
    end

    private def extract_root_from_msg(msg : String, short_id : String) : String
      if m = msg.match(/([A-Za-z0-9_:]+#@[A-Za-z0-9_]+)/)
        m[1]
      elsif m = msg.match(/confined\s+([A-Za-z0-9_:]+#[A-Za-z0-9_?!]+)/)
        m[1]
      else
        short_id
      end
    end

    private def collect_fn_var_types_and_locals(fn : CIR::Function) : Tuple(Hash(String, String), Set(String))
      types = {} of String => String
      locals = Set(String).new
      fn.params.each do |p|
        locals << p.name unless p.name.starts_with?('@')
        types[p.name] = p.type_name unless p.type_name.empty? || p.type_name == "Unknown"
      end
      if td = @types_by_name[fn.owner]?
        td.fields.each do |f|
          types[EscapeAnalyzer.normalize_ivar(f.name)] = f.type_name unless f.type_name.empty? || f.type_name == "Unknown"
        end
        td.class_fields.try &.each do |f|
          types[f.name] = f.type_name unless f.type_name.empty? || f.type_name == "Unknown"
        end
      end
      scan_var_types(fn.body, types, locals)
      {types, locals}
    end

    private def collect_captured_collections(fn : CIR::Function, var_types : Hash(String, String)) : Set(String)
      outer_locals = Set(String).new
      fn.params.each do |p|
        outer_locals << p.name unless p.name.starts_with?('@') || p.name.starts_with?('%')
      end
      collect_outer_locals(fn.body, outer_locals)
      captured = Set(String).new
      return captured if outer_locals.empty?
      scan_captured_stmts(fn.body, var_types, outer_locals, Set(String).new, in_concurrent: false, captured: captured)
      captured
    end

    private def collect_outer_locals(stmts : Array(CIR::Stmt), outer_locals : Set(String)) : Nil
      stmts.each do |stmt|
        next if stmt.kind == "spawn"
        if stmt.kind == "assign" && (target = stmt.target)
          if !target.starts_with?('@') && !target.starts_with?('$') && !target.starts_with?('%') && !target.includes?('[')
            outer_locals << target
          end
        end
        collect_outer_locals_expr(stmt.cond.not_nil!, outer_locals) if stmt.cond
        collect_outer_locals_expr(stmt.expr.not_nil!, outer_locals) if stmt.expr
        collect_outer_locals(stmt.body, outer_locals)
        collect_outer_locals(stmt.else_body, outer_locals)
        collect_outer_locals(stmt.ensure_body, outer_locals)
      end
    end

    private def collect_outer_locals_expr(expr : CIR::Expr, outer_locals : Set(String)) : Nil
      if expr.kind == "call" && (expr.name == "spawn" || ExecutionContextAnalyzer::CONCURRENT_CALLBACK_METHODS.includes?(expr.name || ""))
        collect_outer_locals_expr(expr.target.not_nil!, outer_locals) if expr.target
        expr.args.each { |a| collect_outer_locals_expr(a, outer_locals) }
        return
      end
      collect_outer_locals_expr(expr.target.not_nil!, outer_locals) if expr.target
      expr.args.each { |a| collect_outer_locals_expr(a, outer_locals) }
      if blk = expr.inlined_block
        collect_outer_locals(blk, outer_locals) unless blk.size == 1 && blk.first.kind == "spawn"
      end
    end

    private def scan_captured_stmts(
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      outer_locals : Set(String),
      inner_locals : Set(String),
      in_concurrent : Bool,
      captured : Set(String),
    ) : Nil
      stmts.each do |stmt|
        if stmt.kind == "spawn"
          next_inner = in_concurrent ? inner_locals.dup : Set(String).new
          scan_captured_stmts(stmt.body, var_types, outer_locals, next_inner, in_concurrent: true, captured: captured)
          next
        end
        if in_concurrent && stmt.kind == "assign" && (target = stmt.target)
          if !target.starts_with?('@') && !target.starts_with?('$') && !target.includes?('[')
            inner_locals << target
          end
        end
        scan_captured_expr(stmt.cond.not_nil!, var_types, outer_locals, inner_locals, in_concurrent, captured) if stmt.cond
        scan_captured_expr(stmt.expr.not_nil!, var_types, outer_locals, inner_locals, in_concurrent, captured) if stmt.expr
        scan_captured_stmts(stmt.body, var_types, outer_locals, inner_locals, in_concurrent, captured)
        scan_captured_stmts(stmt.else_body, var_types, outer_locals, inner_locals, in_concurrent, captured)
        scan_captured_stmts(stmt.ensure_body, var_types, outer_locals, inner_locals, in_concurrent, captured)
      end
    end

    private def scan_captured_expr(
      expr : CIR::Expr,
      var_types : Hash(String, String),
      outer_locals : Set(String),
      inner_locals : Set(String),
      in_concurrent : Bool,
      captured : Set(String),
    ) : Nil
      if expr.kind == "call" && (ExecutionContextAnalyzer::CONCURRENT_CALLBACK_METHODS.includes?(expr.name || "") || expr.name == "spawn")
        scan_captured_expr(expr.target.not_nil!, var_types, outer_locals, inner_locals, in_concurrent, captured) if expr.target
        expr.args.each { |a| scan_captured_expr(a, var_types, outer_locals, inner_locals, in_concurrent, captured) }
        if blk = expr.inlined_block
          next_inner = in_concurrent ? inner_locals.dup : Set(String).new
          expr.block_params.try &.each { |bp| next_inner << bp }
          scan_captured_stmts(blk, var_types, outer_locals, next_inner, in_concurrent: true, captured: captured)
        end
        return
      end
      if in_concurrent && (expr.kind == "call" || (expr.kind == "prim" && expr.op == CIR::PrimOp::CrystalShl))
        if recv = expr.target || (expr.kind == "prim" ? expr.args.first? : nil)
          if recv.kind == "var" && (vname = recv.name) && !vname.starts_with?('%') && outer_locals.includes?(vname) && !inner_locals.includes?(vname)
            vt = resolve_expr_type(recv, var_types)
            if UNSAFE_COLLECTIONS.includes?(EscapeAnalyzer.base_type_name(vt))
              captured << vname
            end
          end
        end
      end
      scan_captured_expr(expr.target.not_nil!, var_types, outer_locals, inner_locals, in_concurrent, captured) if expr.target
      expr.args.each { |a| scan_captured_expr(a, var_types, outer_locals, inner_locals, in_concurrent, captured) }
      if blk = expr.inlined_block
        blk_inner = if in_concurrent && (bps = expr.block_params) && !bps.empty?
                      next_inner = inner_locals.dup
                      bps.each { |bp| next_inner << bp }
                      next_inner
                    else
                      inner_locals
                    end
        scan_captured_stmts(blk, var_types, outer_locals, blk_inner, in_concurrent, captured)
      end
    end

    private def scan_var_types(stmts : Array(CIR::Stmt), types : Hash(String, String), locals : Set(String)) : Nil
      stmts.each do |stmt|
        if target = stmt.target
          if stmt.kind == "assign" && !target.starts_with?('@') && !target.starts_with?('$')
            locals << target
          end
          if (expr = stmt.expr) && !expr.type_name.empty? && expr.type_name != "Unknown"
            types[target] ||= expr.type_name
          end
        end
        scan_expr_var_types(stmt.cond.not_nil!, types, locals) if stmt.cond
        scan_expr_var_types(stmt.expr.not_nil!, types, locals) if stmt.expr
        scan_var_types(stmt.body, types, locals)
        scan_var_types(stmt.else_body, types, locals)
        scan_var_types(stmt.ensure_body, types, locals)
      end
    end

    private def scan_expr_var_types(expr : CIR::Expr, types : Hash(String, String), locals : Set(String)) : Nil
      scan_expr_var_types(expr.target.not_nil!, types, locals) if expr.target
      expr.args.each { |a| scan_expr_var_types(a, types, locals) }
      scan_var_types(expr.inlined_block.not_nil!, types, locals) if expr.inlined_block
    end
  end
end
