require "json"
require "./cir"

module CrystalVerifier::Lifecycle
  struct BaselineEntry
    include JSON::Serializable

    property code : String
    property file : String
    property message : String

    def initialize(@code : String, @file : String, @message : String)
    end

    def key : Tuple(String, String, String)
      {@code, @file, @message}
    end
  end

  struct BaselineFile
    include JSON::Serializable

    property version : String
    property crystal_version : String
    property entries : Array(BaselineEntry)

    def initialize(
      @entries : Array(BaselineEntry),
      @version : String = "0.1",
      @crystal_version : String = Crystal::VERSION,
    )
    end
  end

  struct DiffResult
    include JSON::Serializable

    property total_current : Int32
    property baseline_count : Int32
    property new_findings : Array(CIR::Diagnostic)
    property resolved_count : Int32
    property unchanged_count : Int32
    property filtered_by_changed_files : Int32

    def initialize(
      @total_current : Int32,
      @baseline_count : Int32,
      @new_findings : Array(CIR::Diagnostic),
      @resolved_count : Int32,
      @unchanged_count : Int32,
      @filtered_by_changed_files : Int32 = 0,
    )
    end

    def clean? : Bool
      @new_findings.empty?
    end
  end

  # Line-number-resilient multiset baseline ratchet for MT/monitor/lock/subset diagnostics.
  module BaselineDiff
    def self.normalize_path(path : String, root_dir : String? = nil) : String
      return "" if path.empty?
      clean = path.gsub('\\', '/')
      if root = root_dir
        abs_root = File.expand_path(root).gsub('\\', '/').rstrip('/')
        abs_path = File.expand_path(clean, abs_root).gsub('\\', '/')
        if abs_path == abs_root
          return "."
        elsif abs_path.starts_with?(abs_root + "/")
          return abs_path[(abs_root.size + 1)..]
        end
      end
      clean = clean.sub(%r{\A\./+}, "")
      clean
    end

    def self.fingerprint(diag : CIR::Diagnostic, root_dir : String? = nil) : Tuple(String, String, String)
      {diag.code, normalize_path(diag.span.file, root_dir), diag.message}
    end

    def self.save(path : String, diagnostics : Array(CIR::Diagnostic), root_dir : String? = nil) : BaselineFile
      entries = diagnostics.map do |d|
        BaselineEntry.new(
          code: d.code,
          file: normalize_path(d.span.file, root_dir),
          message: d.message,
        )
      end
      entries.sort_by!(&.key)
      baseline = BaselineFile.new(entries: entries)
      Dir.mkdir_p(File.dirname(path))
      File.write(path, baseline.to_pretty_json + "\n")
      baseline
    end

    def self.load(path : String) : BaselineFile
      BaselineFile.from_json(File.read(path))
    end

    def self.diff(
      diagnostics : Array(CIR::Diagnostic),
      baseline_path : String,
      root_dir : String? = nil,
      changed_files : Set(String)? = nil,
    ) : DiffResult
      baseline = load(baseline_path)
      diff_against(diagnostics, baseline, root_dir: root_dir, changed_files: changed_files)
    end

    def self.diff_against(
      diagnostics : Array(CIR::Diagnostic),
      baseline : BaselineFile,
      root_dir : String? = nil,
      changed_files : Set(String)? = nil,
    ) : DiffResult
      base_counts = Hash(Tuple(String, String, String), Int32).new(0)
      baseline.entries.each { |e| base_counts[e.key] += 1 }

      normalized_changed : Set(String)? = nil
      if cf = changed_files
        set = Set(String).new
        cf.each { |f| set << normalize_path(f, root_dir) }
        normalized_changed = set
      end

      remaining_base = base_counts.dup
      new_findings = [] of CIR::Diagnostic
      unchanged_count = 0
      filtered_count = 0

      diagnostics.each do |d|
        norm_file = normalize_path(d.span.file, root_dir)
        fp = {d.code, norm_file, d.message}
        if cf = normalized_changed
          unless cf.includes?(norm_file)
            filtered_count += 1
            if (cnt = remaining_base[fp]? || 0) > 0
              remaining_base[fp] = cnt - 1
              unchanged_count += 1
            end
            next
          end
        end

        if (cnt = remaining_base[fp]? || 0) > 0
          remaining_base[fp] = cnt - 1
          unchanged_count += 1
        else
          new_findings << d
        end
      end

      resolved_count = normalized_changed ? 0 : remaining_base.values.sum
      DiffResult.new(
        total_current: diagnostics.size,
        baseline_count: baseline.entries.size,
        new_findings: new_findings,
        resolved_count: resolved_count,
        unchanged_count: unchanged_count,
        filtered_by_changed_files: filtered_count,
      )
    end

    def self.git_changed_files(git_ref : String, repo_dir : String) : Set(String)
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      status = Process.run(
        "git",
        ["-C", repo_dir, "diff", "--name-only", git_ref],
        output: stdout,
        error: stderr,
      )
      unless status.success?
        raise "git diff --name-only #{git_ref} failed in #{repo_dir}: #{stderr.to_s.strip}"
      end
      files = Set(String).new
      stdout.to_s.each_line do |line|
        stripped = line.strip
        files << normalize_path(stripped) unless stripped.empty?
      end
      files
    end
  end

  # Line-number-resilient baseline ratchet for VCGen gaps, keyed by `(op, file, vc_signature)`.
  module VCBaselineDiff
    def self.save(
      path : String,
      gaps : Array(Tuple(String, String, String)),
      root_dir : String? = nil,
    ) : BaselineFile
      entries = gaps.map do |(op, file, vc_sig)|
        BaselineEntry.new(
          code: "VC:#{op}",
          file: BaselineDiff.normalize_path(file, root_dir),
          message: vc_sig,
        )
      end
      entries.sort_by!(&.key)
      baseline = BaselineFile.new(entries: entries)
      Dir.mkdir_p(File.dirname(path))
      File.write(path, baseline.to_pretty_json + "\n")
      baseline
    end

    def self.diff(
      gaps : Array(Tuple(String, String, String, Int32, Int32)),
      baseline_path : String,
      root_dir : String? = nil,
      changed_files : Set(String)? = nil,
    ) : DiffResult
      diags = gaps.map do |(op, file, vc_sig, line, col)|
        CIR::Diagnostic.new(
          code: "VC:#{op}",
          severity: "error",
          message: vc_sig,
          span: CIR::Span.new(file, line, col),
        )
      end
      BaselineDiff.diff(diags, baseline_path, root_dir: root_dir, changed_files: changed_files)
    end
  end

  struct SliceLockEntry
    include JSON::Serializable

    property drift_hash : String
    property types_count : Int32
    property functions_count : Int32
    property targets : Array(String)

    def initialize(
      @drift_hash : String,
      @types_count : Int32,
      @functions_count : Int32,
      @targets : Array(String),
    )
    end
  end

  struct DriftLockFile
    include JSON::Serializable

    property version : String
    property entrypoint : String
    property crystal_version : String
    property slices : Hash(String, SliceLockEntry)

    def initialize(
      @entrypoint : String,
      @slices : Hash(String, SliceLockEntry),
      @version : String = "0.1",
      @crystal_version : String = Crystal::VERSION,
    )
    end
  end

  struct DriftReport
    include JSON::Serializable

    property drifted_slices : Array(String)
    property added_slices : Array(String)
    property removed_slices : Array(String)
    property unchanged_slices : Array(String)
    property clean : Bool

    def initialize(
      @drifted_slices : Array(String),
      @added_slices : Array(String),
      @removed_slices : Array(String),
      @unchanged_slices : Array(String),
    )
      @clean = @drifted_slices.empty? && @added_slices.empty? && @removed_slices.empty?
    end

    def clean? : Bool
      @clean
    end
  end

  # JSON lockfile and per-slice drift comparator for decoupling fast static sweeps
  # from slower Lean 4 proof re-verification.
  module DriftLock
    def self.save(path : String, lock : DriftLockFile) : Nil
      sorted = {} of String => SliceLockEntry
      lock.slices.keys.sort.each { |k| sorted[k] = lock.slices[k] }
      canonical = DriftLockFile.new(
        entrypoint: lock.entrypoint,
        slices: sorted,
        version: lock.version,
        crystal_version: lock.crystal_version,
      )
      Dir.mkdir_p(File.dirname(path))
      File.write(path, canonical.to_pretty_json + "\n")
    end

    def self.load(path : String) : DriftLockFile
      DriftLockFile.from_json(File.read(path))
    end

    def self.check(expected : DriftLockFile, actual : DriftLockFile) : DriftReport
      drifted = [] of String
      added = [] of String
      removed = [] of String
      unchanged = [] of String

      all_keys = (expected.slices.keys + actual.slices.keys).uniq.sort
      all_keys.each do |name|
        exp = expected.slices[name]?
        act = actual.slices[name]?
        if exp && act
          if exp.drift_hash == act.drift_hash
            unchanged << name
          else
            drifted << name
          end
        elsif act && !exp
          added << name
        elsif exp && !act
          removed << name
        end
      end

      DriftReport.new(
        drifted_slices: drifted,
        added_slices: added,
        removed_slices: removed,
        unchanged_slices: unchanged,
      )
    end
  end

  # Scaffolds a repo-agnostic `formal/` directory for any Crystal project.
  module ProjectInit
    def self.init(
      repo_dir : String,
      name : String? = nil,
      entrypoint : String? = nil,
      targets : Array(String)? = nil,
      shared_roots : Array(String)? = nil,
      overwrite : Bool = false,
    ) : Array(String)
      abs_repo = File.expand_path(repo_dir)
      formal_dir = File.join(abs_repo, "formal")
      Dir.mkdir_p(formal_dir)

      proj_name = name || detect_project_name(abs_repo)
      entry = entrypoint || detect_entrypoint(abs_repo, proj_name)
      target_list = targets || [derive_target_glob(proj_name)]
      roots = shared_roots || [] of String

      created = [] of String

      manifest_path = File.join(formal_dir, "verifier.toml")
      if overwrite || !File.exists?(manifest_path)
        File.write(manifest_path, render_manifest(proj_name, entry, target_list, roots))
        created << manifest_path
      end

      baseline_path = File.join(formal_dir, "mt_baseline.json")
      if overwrite || !File.exists?(baseline_path)
        File.write(baseline_path, BaselineFile.new(entries: [] of BaselineEntry).to_pretty_json + "\n")
        created << baseline_path
      end

      drift_path = File.join(formal_dir, "drift.lock")
      if overwrite || !File.exists?(drift_path)
        File.write(drift_path, DriftLockFile.new(entrypoint: entry, slices: {} of String => SliceLockEntry).to_pretty_json + "\n")
        created << drift_path
      end

      verify_path = File.join(formal_dir, "verify.sh")
      if overwrite || !File.exists?(verify_path)
        File.write(verify_path, render_verify_script)
        File.chmod(verify_path, 0o755)
        created << verify_path
      end

      created
    end

    private def self.detect_project_name(repo_dir : String) : String
      shard_path = File.join(repo_dir, "shard.yml")
      if File.exists?(shard_path)
        File.each_line(shard_path) do |line|
          if m = line.match(/^\s*name:\s*["']?([A-Za-z0-9_\-]+)["']?\s*$/)
            return m[1]
          end
        end
      end
      File.basename(repo_dir)
    end

    private def self.detect_entrypoint(repo_dir : String, proj_name : String) : String
      candidate = File.join("src", "#{proj_name}.cr")
      return candidate if File.exists?(File.join(repo_dir, candidate))
      src_dir = File.join(repo_dir, "src")
      if Dir.exists?(src_dir)
        crs = Dir.glob(File.join(src_dir, "*.cr")).sort
        return "src/#{File.basename(crs.first)}" unless crs.empty?
      end
      candidate
    end

    private def self.derive_target_glob(proj_name : String) : String
      camel = proj_name.split(/[_-]/).reject(&.empty?).map(&.capitalize).join
      camel.empty? ? "*" : "#{camel}*"
    end

    private def self.format_toml_array(items : Array(String)) : String
      "[" + items.map { |i| %("#{i}") }.join(", ") + "]"
    end

    private def self.render_manifest(
      name : String,
      entrypoint : String,
      targets : Array(String),
      shared_roots : Array(String),
    ) : String
      <<-TOML
      name = "#{name}"
      entrypoint = "#{entrypoint}"
      targets = #{format_toml_array(targets)}
      shared_roots = #{format_toml_array(shared_roots)}
      baseline = "formal/mt_baseline.json"
      vc_baseline = "formal/vc_baseline.json"
      drift_lock = "formal/drift.lock"
      # flags = ["skip_videojs_download"]

      [guarded_by]
      # "MyApp::Store#@items" = "@items_lock"

      [boundaries]
      # external_types = ["HTTP::Server::Context", "JSON::Any"]
      # external_methods = ["*#parse*"]

      [contracts]
      # "MyApp::Math#safe_div" = ["requires: b != 0"]

      [invariants]
      # "MyApp::Queue" = ["@size >= 0"]

      [slices]
      core = #{format_toml_array(targets)}
      TOML
    end

    private def self.render_verify_script : String
      <<-'SH'
      #!/usr/bin/env bash
      set -euo pipefail

      REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
      VERIFIER="${CRYSTAL_VERIFIER:-crystal-verifier}"
      FORCE_LEAN=0
      if [[ "${1:-}" == "--force-lean" ]]; then
        FORCE_LEAN=1
      fi

      CRYSTAL_PATH_ARG="${REPO_ROOT}/lib:$(crystal env CRYSTAL_PATH)"

      echo "[verify] Running static sweep ratchet ..."
      "$VERIFIER" sweep -m "${REPO_ROOT}/formal/verifier.toml" \
        --baseline "${REPO_ROOT}/formal/mt_baseline.json" \
        --crystal-path "$CRYSTAL_PATH_ARG"

      echo "[verify] Checking verified-slice drift lock ..."
      DRIFT_RC=0
      "$VERIFIER" drift -m "${REPO_ROOT}/formal/verifier.toml" \
        --check \
        --crystal-path "$CRYSTAL_PATH_ARG" || DRIFT_RC=$?

      if [[ "$DRIFT_RC" -ne 0 && "$DRIFT_RC" -ne 2 ]]; then
        exit "$DRIFT_RC"
      fi

      if [[ "$FORCE_LEAN" -eq 1 || "$DRIFT_RC" -eq 2 ]]; then
        if [[ -f "${REPO_ROOT}/formal/lean/lakefile.toml" ]]; then
          echo "[verify] Building and auditing formal/lean ..."
          (cd "${REPO_ROOT}/formal/lean" && lake build)
          if [[ -n "${AUDIT_AXIOMS_SCRIPT:-}" && -x "${AUDIT_AXIOMS_SCRIPT}" ]]; then
            AUDIT_LEAN_DIR="${REPO_ROOT}/formal/lean" "${AUDIT_AXIOMS_SCRIPT}"
          fi
        else
          echo "[verify] Slice drift detected (exit 2). Update proofs or run: $VERIFIER drift -m formal/verifier.toml --update"
          exit "$DRIFT_RC"
        fi
      else
        echo "[verify] Drift lock clean; skipping Lean rebuild (use --force-lean to override)."
      fi
      SH
    end
  end
end
