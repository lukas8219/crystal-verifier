require "option_parser"
require "./cir"
require "./frontend"
require "./frontend/subset_gate"
require "./conformance/runner"
require "./backend/vcgen"
require "./backend/lean_emitter"
require "./analysis/escape_analyzer"
require "./analysis/mt_auditor"
require "./analysis/monitor_analyzer"
require "./analysis/lock_graph"
require "./analysis/confinement_analyzer"
require "./analysis/st_to_mt_auditor"
require "./lifecycle"

module CrystalVerifier::CLI
  def self.run(args : Array(String)) : Int32
    if args.empty?
      print_usage
      return 1
    end

    cmd = args.first
    rest = args[1..]
    case cmd
    when "init"
      run_init(rest)
    when "extract"
      run_extract(rest)
    when "check"
      run_check(rest)
    when "sweep"
      run_sweep(rest)
    when "drift"
      run_drift(rest)
    when "gen-confinement-overlay"
      run_gen_confinement_overlay(rest)
    when "emit-lean"
      run_emit_lean(rest)
    when "conformance"
      run_conformance(rest)
    when "version", "--version", "-v"
      puts "crystal-verifier 0.1.0 (crystal #{Crystal::VERSION})"
      0
    else
      STDERR.puts "Unknown command: #{cmd}"
      print_usage
      1
    end
  end

  private def self.print_usage : Nil
    puts <<-USAGE
      Usage:
        crystal-verifier init [dir] [--name <name>] [--entrypoint <file.cr>] [--targets <a,b>] [--shared-roots <a,b>] [--force]
        crystal-verifier extract [entrypoint.cr] [--manifest <file.toml|yml>] [--crystal-path <path>] [--output <out.cir.json>]
        crystal-verifier check [entrypoint.cr] [--manifest <file.toml|yml>] [--slice <name>] [--git-diff <ref>] [--crystal-path <path>] [--output <report.json>]
        crystal-verifier sweep [entrypoint.cr] [--manifest <file.toml|yml>] [--format json|jsonl|text] [--verbose] [--init-baseline <file.json>] [--baseline <file.json>] [--update-baseline] [--no-cluster] [--no-region-decay] [--no-boot-filter] [--no-context-filter] [--ablation-raw] [--assume-parallel-default | --no-assume-parallel-default] [--repo <name>] [--commit <sha>] [--git-diff <ref>] [--changed-files <csv>] [--crystal-path <path>] [--output <report>]
        crystal-verifier drift [entrypoint.cr] --manifest <file.toml|yml> [--lock <drift.lock>] [--update | --check] [--crystal-path <path>] [--output <report.json>]
        crystal-verifier gen-confinement-overlay -m <file.toml|yml> -o <out.cr> [--crystal-path <path>]
        crystal-verifier emit-lean [entrypoint.cr] -m <file.toml|yml> [--slice <name>] [--namespace <Name>] [--crystal-path <path>] [-o <out.lean>]
        crystal-verifier conformance [--all] [--fuzz <N>]
        crystal-verifier version
      USAGE
  end

  private def self.infer_repo_dir(manifest_path : String?, entrypoint : String) : String
    if mp = manifest_path
      mdir = File.dirname(File.expand_path(mp))
      return File.dirname(mdir) if File.basename(mdir) == "formal"
      return mdir
    end
    edir = File.dirname(File.expand_path(entrypoint))
    return File.dirname(edir) if File.basename(edir) == "src"
    edir
  end

  private def self.resolve_entrypoint(manifest : CrystalVerifier::Frontend::Manifest?, manifest_path : String?, remaining : Array(String)) : String?
    return File.expand_path(remaining.first) unless remaining.empty?
    return nil unless manifest && !manifest.entrypoint.empty?
    ep = manifest.entrypoint
    return ep if ep.starts_with?('/')
    if mp = manifest_path
      repo_dir = infer_repo_dir(mp, ep)
      from_repo = File.expand_path(ep, repo_dir)
      return from_repo if File.exists?(from_repo)
      from_mdir = File.expand_path(ep, File.dirname(File.expand_path(mp)))
      return from_mdir if File.exists?(from_mdir)
    end
    File.expand_path(ep)
  end

  private def self.resolve_project_file(path : String, manifest_path : String?, repo_dir : String, prefer_existing : Bool = true) : String
    return path if path.starts_with?('/')
    if prefer_existing
      return File.expand_path(path) if File.exists?(path)
      in_repo = File.expand_path(path, repo_dir)
      return in_repo if File.exists?(in_repo)
      if mp = manifest_path
        in_mdir = File.expand_path(path, File.dirname(File.expand_path(mp)))
        return in_mdir if File.exists?(in_mdir)
      end
    end
    return File.expand_path(path, repo_dir) if path.includes?('/')
    if mp = manifest_path
      File.expand_path(path, File.dirname(File.expand_path(mp)))
    else
      File.expand_path(path)
    end
  end

  private def self.parse_changed_files(git_diff_ref : String?, changed_csv : String?, repo_dir : String) : Set(String)?
    return nil unless git_diff_ref || changed_csv
    files = Set(String).new
    if ref = git_diff_ref
      CrystalVerifier::Lifecycle::BaselineDiff.git_changed_files(ref, repo_dir).each { |f| files << f }
    end
    if csv = changed_csv
      csv.split(',').each do |item|
        s = item.strip
        files << CrystalVerifier::Lifecycle::BaselineDiff.normalize_path(s, repo_dir) unless s.empty?
      end
    end
    files
  end

  private def self.run_init(args : Array(String)) : Int32
    name : String? = nil
    entrypoint : String? = nil
    targets : Array(String)? = nil
    shared_roots : Array(String)? = nil
    overwrite = false
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("--name=NAME", "Project name") { |v| name = v }
      p.on("--entrypoint=PATH", "Crystal entrypoint relative to repo root") { |v| entrypoint = v }
      p.on("--targets=LIST", "Comma-separated target patterns") { |v| targets = v.split(',').map(&.strip).reject(&.empty?) }
      p.on("--shared-roots=LIST", "Comma-separated shared root types") { |v| shared_roots = v.split(',').map(&.strip).reject(&.empty?) }
      p.on("--force", "Overwrite existing formal/ files") { overwrite = true }
      p.unknown_args { |before, after| remaining = before + after }
    end

    repo_dir = remaining.empty? ? Dir.current : remaining.first
    created = CrystalVerifier::Lifecycle::ProjectInit.init(
      repo_dir: repo_dir,
      name: name,
      entrypoint: entrypoint,
      targets: targets,
      shared_roots: shared_roots,
      overwrite: overwrite,
    )
    if created.empty?
      puts "formal/ already initialized in #{File.expand_path(repo_dir)} (use --force to overwrite)"
    else
      puts "Initialized #{created.size} file(s):"
      created.each { |f| puts "  #{f}" }
    end
    0
  end

  private def self.run_conformance(args : Array(String)) : Int32
    run_all = false
    fuzz_count : Int32? = nil

    OptionParser.parse(args) do |p|
      p.on("--all", "Run all built-in conformance vectors") { run_all = true }
      p.on("--fuzz=N", "Run N deterministic seeded fuzz vectors") { |v| fuzz_count = v.to_i32 }
    end

    runner = CrystalVerifier::Conformance::Runner.new
    vectors = if fc = fuzz_count
                base = run_all ? runner.default_vectors : [] of String
                base + runner.generate_fuzz_vectors(fc)
              else
                runner.default_vectors
              end

    report = runner.run(vectors)
    puts report.to_pretty_json
    if report.failed > 0
      STDERR.puts "Conformance FAILED: #{report.failed}/#{report.total} mismatches"
      1
    else
      puts "Conformance PASS: #{report.passed}/#{report.total} vectors matched (0% drift)"
      0
    end
  end

  private def self.run_check(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    slice_name : String? = nil
    git_diff_ref : String? = nil
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output GapReport JSON path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--slice=NAME", "Verify only the named [slices] entry from manifest") { |v| slice_name = v }
      p.on("--git-diff=REF", "Filter reported gaps to files changed vs git ref") { |v| git_diff_ref = v }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
    if sn = slice_name
      unless manifest
        STDERR.puts "Error: --slice requires --manifest"
        return 1
      end
      manifest = manifest.for_slice(sn)
    end

    entrypoint = resolve_entrypoint(manifest, manifest_path, remaining)
    unless entrypoint
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end

    repo_dir = infer_repo_dir(manifest_path, entrypoint)
    analysis = CrystalVerifier::Frontend.analyze_closed_world(entrypoint, crystal_path: crystal_path, flags: flags)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis, manifest: manifest).dump
    obligations = CrystalVerifier::Backend::VCGen.generate(mod)
    emitted = CrystalVerifier::Backend::LeanEmitter.emit(mod, obligations)

    tmp_lean = File.tempname("cv_check_", ".lean")
    begin
      File.write(tmp_lean, emitted.source)
      report = CrystalVerifier::Backend::VCGen.run_and_report(tmp_lean, obligations)
    ensure
      File.delete(tmp_lean) if File.exists?(tmp_lean)
    end

    gaps = report.gaps
    if cf = parse_changed_files(git_diff_ref, nil, repo_dir)
      gaps = gaps.select do |g|
        norm = CrystalVerifier::Lifecycle::BaselineDiff.normalize_path(g.file, repo_dir)
        cf.includes?(norm)
      end
    end

    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, report.to_pretty_json + "\n")
    end
    puts "Checked #{obligations.size} VCs (code=#{emitted.code_lines}, proof=#{emitted.proof_lines}, ratio=#{emitted.ratio.round(2)}:1, gaps=#{gaps.size})"
    gaps.empty? ? 0 : 1
  end

  private def self.detect_git_commit(repo_dir : String) : String
    stdout = IO::Memory.new
    stderr = IO::Memory.new
    status = Process.run("git", ["-C", repo_dir, "rev-parse", "--short", "HEAD"], output: stdout, error: stderr)
    status.success? ? stdout.to_s.strip : ""
  rescue
    ""
  end

  private def self.run_sweep(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    baseline_arg : String? = nil
    init_baseline_arg : String? = nil
    update_baseline = false
    git_diff_ref : String? = nil
    changed_csv : String? = nil
    crystal_path : String? = nil
    format = "json"
    verbose = false
    cluster = true
    region_decay = true
    boot_filter = true
    context_filter = true
    assume_parallel_default = true
    repo_arg : String? = nil
    commit_arg : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output sweep report path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/YAML/JSON)") { |v| manifest_path = v }
      p.on("--format=FMT", "Output format: json, jsonl, text") { |v| format = v.downcase }
      p.on("--init-baseline=PATH", "Write line-insensitive SHA-256 fingerprint baseline JSON") { |v| init_baseline_arg = v }
      p.on("--baseline=PATH", "Baseline JSON file for regression ratchet") { |v| baseline_arg = v }
      p.on("--update-baseline", "Write current diagnostics to baseline JSON") { update_baseline = true }
      p.on("--verbose", "Expand clustered findings to list all sites") { verbose = true }
      p.on("--no-cluster", "Disable state-root witness clustering") { cluster = false }
      p.on("--no-region-decay", "Disable Swift 6 SE-0414 region isolation decay") { region_decay = false }
      p.on("--no-boot-filter", "Disable PreConcurrencyBoot dominator filter") { boot_filter = false }
      p.on("--no-context-filter", "Disable ExecutionContext scoping matrix") { context_filter = false }
      p.on("--ablation-raw", "Disable clustering, region decay, boot filter, and context filter") do
        cluster = false
        region_decay = false
        boot_filter = false
        context_filter = false
      end
      p.on("--assume-parallel-default", "Evaluate ExecutionContext.default as Parallel") { assume_parallel_default = true }
      p.on("--no-assume-parallel-default", "Evaluate ExecutionContext.default as Concurrent unless resized") { assume_parallel_default = false }
      p.on("--repo=NAME", "Repository label for telemetry output") { |v| repo_arg = v }
      p.on("--commit=SHA", "Commit SHA label for telemetry output") { |v| commit_arg = v }
      p.on("--git-diff=REF", "Only fail on new findings in files changed vs git ref") { |v| git_diff_ref = v }
      p.on("--changed-files=CSV", "Only fail on new findings in comma-separated files") { |v| changed_csv = v }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
    if manifest && !manifest.crystal_flags.empty?
      flags = (manifest.crystal_flags + flags).uniq
    end
    entrypoint = resolve_entrypoint(manifest, manifest_path, remaining)
    unless entrypoint
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end

    repo_dir = infer_repo_dir(manifest_path, entrypoint)
    audit_root_dir = remaining.empty? ? repo_dir : infer_repo_dir(nil, entrypoint)
    repo_label = repo_arg || manifest.try(&.repo) || manifest.try(&.name) || File.basename(audit_root_dir)
    commit_label = commit_arg || manifest.try(&.commit) || detect_git_commit(audit_root_dir)

    analysis = CrystalVerifier::Frontend.analyze_closed_world(entrypoint, crystal_path: crystal_path, flags: flags)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis, manifest: manifest).dump

    extra_roots = manifest ? manifest.shared_roots : [] of String
    use_defaults = manifest ? manifest.shared_roots.empty? : true

    # New ST -> MT JSONL / text / fingerprint-baseline mode
    use_fp_baseline = baseline_arg.try do |ba|
      bp = resolve_project_file(ba, manifest_path, repo_dir, prefer_existing: true)
      CrystalVerifier::Analysis::FingerprintBaseline.is_fingerprint_baseline?(bp)
    end || false

    if format == "jsonl" || format == "text" || !init_baseline_arg.nil? || use_fp_baseline
      opts = CrystalVerifier::Analysis::AuditOptions.new(
        repo: repo_label,
        commit: commit_label,
        root_dir: audit_root_dir,
        cluster: cluster,
        verbose: verbose,
        region_decay: region_decay,
        boot_filter: boot_filter,
        context_filter: context_filter,
        assume_parallel_default: assume_parallel_default,
        extra_shared_roots: extra_roots,
        use_default_shared_roots: use_defaults,
        manifest: manifest,
      )
      findings = CrystalVerifier::Analysis::StToMtAuditor.new(mod, opts).audit
      exit_code = 0
      summary_msg : String? = nil

      if init_path_raw = init_baseline_arg
        bpath = resolve_project_file(init_path_raw, manifest_path, repo_dir, prefer_existing: false)
        saved = CrystalVerifier::Analysis::FingerprintBaseline.save(bpath, findings)
        summary_msg = "Initialized baseline #{bpath} (#{saved.entries.size} entries)"
      elsif ba = baseline_arg
        bpath = resolve_project_file(ba, manifest_path, repo_dir, prefer_existing: true)
        unless File.exists?(bpath)
          STDERR.puts "Error: baseline file not found: #{bpath}"
          return 1
        end
        dr = CrystalVerifier::Analysis::FingerprintBaseline.diff(findings, bpath)
        findings = dr.net_new_findings
        summary_msg = "Suppressed #{dr.suppressed_count} baselined findings; #{dr.net_new_findings.size} net-new findings"
        exit_code = 1 unless dr.net_new_findings.empty?
      else
        summary_msg = "Swept #{mod.types.size} types, #{mod.functions.size} functions -> #{findings.size} findings"
      end

      rendered = case format
                 when "jsonl"
                   findings.map(&.to_json).join("\n") + (findings.empty? ? "" : "\n")
                 when "text"
                   findings.map(&.to_human_text).join("\n\n") + (findings.empty? ? "" : "\n")
                 else
                   {
                     "repo"              => repo_label,
                     "commit"            => commit_label,
                     "entrypoint"        => mod.entrypoint,
                     "crystal_version"   => mod.crystal_version,
                     "drift_hash"        => mod.drift_hash,
                     "types_scanned"     => mod.types.size,
                     "functions_scanned" => mod.functions.size,
                     "total_findings"    => findings.size,
                     "findings"          => findings,
                   }.to_pretty_json + "\n"
                 end

      if out_file = output_path
        dir = File.dirname(out_file)
        Dir.mkdir_p(dir) unless dir.empty? || dir == "."
        File.write(out_file, rendered)
        puts summary_msg if summary_msg
      else
        print rendered
        STDERR.puts summary_msg if summary_msg
      end
      return exit_code
    end

    mt_diags = CrystalVerifier::Analysis::MTAuditor.new(
      mod,
      extra_shared_roots: extra_roots,
      use_default_shared_roots: use_defaults,
      confined: manifest ? manifest.confined : {} of String => Array(String),
    ).audit
    mon_diags = CrystalVerifier::Analysis::MonitorAnalyzer.audit(mod, manifest: manifest)
    lock_diags = CrystalVerifier::Analysis::LockGraph.analyze(mod)
    sg_diags = CrystalVerifier::Frontend::SubsetGate.check(mod)

    all_diags = (mod.diagnostics + mt_diags + mon_diags + lock_diags + sg_diags)
    by_code = Hash(String, Int32).new(0)
    all_diags.each { |d| by_code[d.code] += 1 }

    raw_baseline = baseline_arg || (update_baseline ? manifest.try(&.baseline) : nil)
    diff_result : CrystalVerifier::Lifecycle::DiffResult? = nil
    exit_code = 0

    if update_baseline
      unless raw_baseline
        STDERR.puts "Error: --update-baseline requires --baseline or manifest 'baseline'"
        return 1
      end
      bpath = resolve_project_file(raw_baseline, manifest_path, repo_dir, prefer_existing: false)
      saved = CrystalVerifier::Lifecycle::BaselineDiff.save(bpath, all_diags, root_dir: repo_dir)
      puts "Updated baseline #{bpath} (#{saved.entries.size} entries)"
    elsif raw_baseline
      bpath = resolve_project_file(raw_baseline, manifest_path, repo_dir, prefer_existing: true)
      unless File.exists?(bpath)
        STDERR.puts "Error: baseline file not found: #{bpath}"
        return 1
      end
      changed = parse_changed_files(git_diff_ref, changed_csv, repo_dir)
      dr = CrystalVerifier::Lifecycle::BaselineDiff.diff(all_diags, bpath, root_dir: repo_dir, changed_files: changed)
      diff_result = dr
      if dr.new_findings.empty?
        puts "Baseline ratchet PASS: 0 new findings (unchanged=#{dr.unchanged_count}, resolved=#{dr.resolved_count}, filtered=#{dr.filtered_by_changed_files})"
      else
        STDERR.puts "Baseline ratchet FAIL: #{dr.new_findings.size} new finding(s) (unchanged=#{dr.unchanged_count}, resolved=#{dr.resolved_count}, filtered=#{dr.filtered_by_changed_files})"
        dr.new_findings.first(20).each do |f|
          norm = CrystalVerifier::Lifecycle::BaselineDiff.normalize_path(f.span.file, repo_dir)
          STDERR.puts "  [#{f.code}] #{norm}:#{f.span.line}: #{f.message}"
        end
        exit_code = 1
      end
    end

    payload = {
      "entrypoint"        => mod.entrypoint,
      "crystal_version"   => mod.crystal_version,
      "drift_hash"        => mod.drift_hash,
      "types_scanned"     => mod.types.size,
      "functions_scanned" => mod.functions.size,
      "total_diagnostics" => all_diags.size,
      "counts_by_code"    => by_code,
      "diagnostics"       => all_diags,
      "baseline_diff"     => diff_result,
    }
    json = payload.to_pretty_json

    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, json + "\n")
    end
    puts "Swept #{mod.types.size} types, #{mod.functions.size} functions -> #{all_diags.size} diagnostics #{by_code}"
    exit_code
  end

  private def self.run_drift(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    lock_arg : String? = nil
    do_update = false
    do_check = false
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output drift report JSON path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--lock=PATH", "Path to drift.lock JSON file") { |v| lock_arg = v }
      p.on("--update", "Write updated slice drift hashes to lockfile") { do_update = true }
      p.on("--check", "Compare slice drift hashes against lockfile (exit 2 on drift)") { do_check = true }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    unless manifest_path
      STDERR.puts "Error: drift requires --manifest <file.toml>"
      return 1
    end
    manifest = CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!)
    if manifest.slices.empty?
      STDERR.puts "Error: manifest '#{manifest.name}' defines no [slices]"
      return 1
    end

    entrypoint = resolve_entrypoint(manifest, manifest_path, remaining)
    unless entrypoint
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end
    repo_dir = infer_repo_dir(manifest_path, entrypoint)

    raw_lock = lock_arg || manifest.drift_lock
    unless raw_lock
      STDERR.puts "Error: drift requires --lock or manifest 'drift_lock'"
      return 1
    end
    lock_path = resolve_project_file(raw_lock, manifest_path, repo_dir, prefer_existing: !do_update)

    # Single semantic pass shared across all slices.
    analysis = CrystalVerifier::Frontend.analyze_closed_world(entrypoint, crystal_path: crystal_path, flags: flags)
    actual_slices = {} of String => CrystalVerifier::Lifecycle::SliceLockEntry
    manifest.slices.keys.sort.each do |slice_name|
      slice_manifest = manifest.for_slice(slice_name)
      smod = CrystalVerifier::Frontend::CirDumper.new(analysis, manifest: slice_manifest).dump
      actual_slices[slice_name] = CrystalVerifier::Lifecycle::SliceLockEntry.new(
        drift_hash: smod.drift_hash,
        types_count: smod.types.size,
        functions_count: smod.functions.size,
        targets: manifest.slices[slice_name].dup,
      )
    end

    rel_ep = CrystalVerifier::Lifecycle::BaselineDiff.normalize_path(entrypoint, repo_dir)
    actual_lock = CrystalVerifier::Lifecycle::DriftLockFile.new(entrypoint: rel_ep, slices: actual_slices)

    if do_update && !do_check
      CrystalVerifier::Lifecycle::DriftLock.save(lock_path, actual_lock)
      puts "Updated drift lock #{lock_path} (#{actual_slices.size} slice(s)):"
      actual_slices.each do |name, entry|
        puts "  #{name}: #{entry.drift_hash[0, 12]} (#{entry.types_count} types, #{entry.functions_count} funcs)"
      end
      if out_file = output_path
        Dir.mkdir_p(File.dirname(out_file))
        File.write(out_file, actual_lock.to_pretty_json + "\n")
      end
      return 0
    end

    unless File.exists?(lock_path)
      STDERR.puts "Drift lock not found: #{lock_path} (run with --update to generate)"
      return 2
    end

    expected_lock = CrystalVerifier::Lifecycle::DriftLock.load(lock_path)
    report = CrystalVerifier::Lifecycle::DriftLock.check(expected_lock, actual_lock)
    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, report.to_pretty_json + "\n")
    end

    if report.clean?
      puts "Drift check PASS: #{report.unchanged_slices.size} slice(s) clean #{report.unchanged_slices}"
      0
    else
      puts "Drift detected: drifted=#{report.drifted_slices} added=#{report.added_slices} removed=#{report.removed_slices} unchanged=#{report.unchanged_slices}"
      2
    end
  end

  private def self.run_extract(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output CIR JSON path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
    entrypoint = resolve_entrypoint(manifest, manifest_path, remaining)
    unless entrypoint
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end

    analysis = CrystalVerifier::Frontend.analyze_closed_world(entrypoint, crystal_path: crystal_path, flags: flags)
    dumper = CrystalVerifier::Frontend::CirDumper.new(analysis, manifest: manifest)
    mod = dumper.dump
    json = mod.to_pretty_json

    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, json + "\n")
      puts "Wrote #{out_file} (#{mod.types.size} types, #{mod.functions.size} functions, #{mod.diagnostics.size} diagnostics, drift=#{mod.drift_hash[0, 12]})"
    else
      puts json
    end
    0
  end

  private def self.run_gen_confinement_overlay(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output Crystal overlay path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    unless manifest_path
      STDERR.puts "Error: gen-confinement-overlay requires --manifest <file.toml>"
      return 1
    end
    unless out_file = output_path
      STDERR.puts "Error: gen-confinement-overlay requires -o/--output <out.cr>"
      return 1
    end

    manifest = CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!)
    entrypoint = resolve_entrypoint(manifest, manifest_path, remaining)
    unless entrypoint
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end

    analysis = CrystalVerifier::Frontend.analyze_closed_world(entrypoint, crystal_path: crystal_path, flags: flags)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis, manifest: manifest).dump
    overlay = CrystalVerifier::Analysis::ConfinementAnalyzer.generate_overlay(manifest.confined, mod: mod)

    Dir.mkdir_p(File.dirname(out_file))
    File.write(out_file, overlay)
    puts "Wrote confinement overlay #{out_file} (#{manifest.confined.size} confined type(s))"
    0
  end

  private def self.run_emit_lean(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    slice_name : String? = nil
    namespace : String? = nil
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output Lean 4 file path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--slice=NAME", "Emit only the named [slices] entry from manifest") { |v| slice_name = v }
      p.on("--namespace=NAME", "Lean 4 namespace for emitted definitions") { |v| namespace = v }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
    if sn = slice_name
      unless manifest
        STDERR.puts "Error: --slice requires --manifest"
        return 1
      end
      manifest = manifest.for_slice(sn)
    end

    entrypoint = resolve_entrypoint(manifest, manifest_path, remaining)
    unless entrypoint
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end

    analysis = CrystalVerifier::Frontend.analyze_closed_world(entrypoint, crystal_path: crystal_path, flags: flags)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis, manifest: manifest).dump
    result = CrystalVerifier::Backend::LeanEmitter.emit_pure_module(mod, namespace: namespace)

    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, result.source)
      puts "Wrote Lean module #{out_file} (#{result.emitted_types.size} types, #{result.emitted_functions.size} funcs, #{result.skipped_types.size} skipped types, #{result.skipped_functions.size} skipped funcs, drift=#{mod.drift_hash[0, 12]})"
    else
      puts result.source
    end
    0
  end
end
