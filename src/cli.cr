require "option_parser"
require "./cir"
require "./frontend"
require "./frontend/subset_gate"
require "./conformance/runner"
require "./backend/vcgen"
require "./backend/lean_emitter"
require "./backend/report_formatter"
require "./backend/contract_parser"
require "./backend/proof_scaffolder"
require "./backend/repro_generator"
require "./conformance/diff_tester"
require "./frontend/cir_cache"
require "./analysis/boundary_taint"
require "./analysis/escape_analyzer"
require "./analysis/mt_auditor"
require "./analysis/monitor_analyzer"
require "./analysis/lock_graph"
require "./analysis/confinement_analyzer"
require "./analysis/unused_result_analyzer"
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
    when "verify"
      run_verify(rest)
    when "scaffold"
      run_scaffold(rest)
    when "repro"
      run_repro(rest)
    when "diff-test"
      run_diff_test(rest)
    when "gen-confinement-overlay"
      run_gen_confinement_overlay(rest)
    when "gen-contract-overlay"
      run_gen_contract_overlay(rest)
    when "emit-lean"
      run_emit_lean(rest)
    when "conformance"
      run_conformance(rest)
    when "version", "--version", "-v"
      puts "crystal-verifier 0.3.0 (crystal #{Crystal::VERSION})"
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
        crystal-verifier verify [--manifest <file.toml>] [--diff <ref>] [--force-lean] [--format <human|agent|json|sarif>] [--no-cache]
        crystal-verifier extract [entrypoint.cr] [--manifest <file.toml>] [--no-cache] [--crystal-path <path>] [--output <out.cir.json>]
        crystal-verifier check [entrypoint.cr] [--manifest <file.toml>] [--slice <name>] [--git-diff <ref>] [--only-external] [--baseline <file.json>] [--update-baseline] [--format <human|agent|json|sarif>] [--no-cache] [--crystal-path <path>] [--output <report.json>]
        crystal-verifier sweep [entrypoint.cr] [--manifest <file.toml>] [--slice <name>] [--baseline <file.json>] [--update-baseline] [--git-diff <ref>] [--changed-files <csv>] [--no-cache] [--crystal-path <path>] [--output <report.json>]
        crystal-verifier drift [entrypoint.cr] [--manifest <file.toml>] [--lock <drift.lock>] [--update | --check] [--no-cache] [--crystal-path <path>] [--output <report.json>]
        crystal-verifier scaffold --slice <name> [--fn <Type#method>] [--theorem <name>] [--out <file.lean>] [--check-goals] [--manifest <file.toml>]
        crystal-verifier repro --report <check.json> [--vc <vc_id>] [--entrypoint <file.cr>] [--manifest <file.toml>] [--slice <name>] [--out <spec.cr>] [--run] [--no-cache]
        crystal-verifier diff-test [--traces <file.jsonl>] [--builtin-prefetch] [--seed <N>] [--steps <K>] [--traces-out <out.jsonl>] [--driver-out <spec.cr>]
        crystal-verifier gen-confinement-overlay -m <file.toml> -o <out.cr> [--crystal-path <path>]
        crystal-verifier gen-contract-overlay -m <file.toml> -o <out.cr> [--crystal-path <path>]
        crystal-verifier emit-lean [entrypoint.cr] [-m <file.toml>] [--slice <name>] [--namespace <Name>] [--no-cache] [--crystal-path <path>] [-o <out.lean>]
        crystal-verifier conformance [--all] [--fuzz <N>]
        crystal-verifier version
      USAGE
  end

  private def self.merge_flags(manifest : CrystalVerifier::Frontend::Manifest?, cli_flags : Array(String)) : Array(String)
    merged = [] of String
    seen = Set(String).new
    if m = manifest
      m.flags.each do |raw|
        norm = raw.strip.lchop("-D")
        next if norm.empty? || seen.includes?(norm)
        seen << norm
        merged << norm
      end
    end
    cli_flags.each do |raw|
      norm = raw.strip.lchop("-D")
      next if norm.empty? || seen.includes?(norm)
      seen << norm
      merged << norm
    end
    merged
  end

  private def self.discover_manifest(start_dir : String = Dir.current) : String?
    dir = File.expand_path(start_dir)
    loop do
      ["formal/verifier.toml", "verifier.toml", "formal/verifier.json", "verifier.json"].each do |rel|
        candidate = File.join(dir, rel)
        return candidate if File.exists?(candidate)
      end
      parent = File.dirname(dir)
      break if parent == dir
      dir = parent
    end
    nil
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

  private def self.load_cir_cached(
    entrypoint : String,
    repo_dir : String,
    manifest : CrystalVerifier::Frontend::Manifest?,
    manifest_path : String?,
    crystal_path : String?,
    flags : Array(String),
    use_cache : Bool = true,
    slice_name : String? = nil,
  ) : CIR::Module
    effective_flags = merge_flags(manifest, flags)
    manifest_content = manifest_path && File.exists?(manifest_path) ? File.read(manifest_path) : (manifest.try(&.to_json) || "")
    targets = manifest.try(&.targets) || [] of String
    audit_all = manifest.try(&.audit_all_classes) || false
    key = if use_cache
            CrystalVerifier::Frontend::CirCache.compute_key(
              entrypoint,
              repo_dir,
              manifest_content,
              effective_flags,
              targets: targets,
              slice_name: slice_name || "",
              audit_all_classes: audit_all,
            )
          else
            ""
          end
    if use_cache
      if cached = CrystalVerifier::Frontend::CirCache.load(repo_dir, key)
        return cached
      end
    end
    analysis = CrystalVerifier::Frontend.analyze_closed_world(entrypoint, crystal_path: crystal_path, flags: effective_flags)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis, manifest: manifest).dump
    CrystalVerifier::Frontend::CirCache.save(repo_dir, key, mod) if use_cache
    mod
  end

  private def self.run_check(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    slice_name : String? = nil
    git_diff_ref : String? = nil
    baseline_arg : String? = nil
    update_baseline = false
    only_external = false
    use_cache = true
    crystal_path : String? = nil
    format_mode = "human"
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output GapReport JSON path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--slice=NAME", "Verify only the named [slices] entry from manifest") { |v| slice_name = v }
      p.on("--git-diff=REF", "Filter reported gaps to files changed vs git ref") { |v| git_diff_ref = v }
      p.on("--baseline=PATH", "VC baseline JSON file for regression ratchet") { |v| baseline_arg = v }
      p.on("--update-baseline", "Write current VC gaps to baseline JSON") { update_baseline = true }
      p.on("--only-external", "Only report Tier A (external boundary) gaps") { only_external = true }
      p.on("--no-cache", "Bypass .formal-cache/ CIR cache") { use_cache = false }
      p.on("--format=MODE", "Output format: human, agent, json, sarif") { |v| format_mode = v }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    if manifest_path.nil? && remaining.empty?
      manifest_path = discover_manifest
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
    mod = load_cir_cached(entrypoint, repo_dir, manifest, manifest_path, crystal_path, flags, use_cache: use_cache, slice_name: slice_name)

    extra_facts = CrystalVerifier::Backend::ContractParser.build_extra_facts(mod, manifest)
    obligations = CrystalVerifier::Backend::VCGen.generate(mod, extra_facts_by_fn: extra_facts)
    obligations.concat(CrystalVerifier::Backend::ContractParser.generate_callsite_obligations(mod, manifest))
    taint = CrystalVerifier::Analysis::BoundaryTaint.analyze(mod, manifest)
    CrystalVerifier::Analysis::BoundaryTaint.annotate!(obligations, taint)

    emitted = CrystalVerifier::Backend::LeanEmitter.emit(mod, obligations)

    tmp_lean = File.tempname("cv_check_", ".lean")
    begin
      File.write(tmp_lean, emitted.source)
      report = CrystalVerifier::Backend::VCGen.run_and_report(tmp_lean, obligations)
    ensure
      File.delete(tmp_lean) if File.exists?(tmp_lean)
    end

    gaps = CrystalVerifier::Analysis::BoundaryTaint.sort_gaps(report.gaps)
    gaps = gaps.select { |g| g.tier == "A_external" } if only_external
    changed_files = parse_changed_files(git_diff_ref, nil, repo_dir)
    if cf = changed_files
      gaps = gaps.select do |g|
        norm = CrystalVerifier::Lifecycle::BaselineDiff.normalize_path(g.file, repo_dir)
        cf.includes?(norm)
      end
    end

    raw_baseline = baseline_arg || (update_baseline ? manifest.try(&.vc_baseline) : nil)
    exit_code = gaps.empty? ? 0 : 1

    if update_baseline
      unless raw_baseline
        STDERR.puts "Error: --update-baseline requires --baseline or manifest 'vc_baseline'"
        return 1
      end
      bpath = resolve_project_file(raw_baseline, manifest_path, repo_dir, prefer_existing: false)
      entries = gaps.map { |g| {g.op, g.file, g.vc_signature.empty? ? g.vc_id : g.vc_signature} }
      saved = CrystalVerifier::Lifecycle::VCBaselineDiff.save(bpath, entries, root_dir: repo_dir)
      puts "Updated VC baseline #{bpath} (#{saved.entries.size} entries)"
      exit_code = 0
    elsif raw_baseline
      bpath = resolve_project_file(raw_baseline, manifest_path, repo_dir, prefer_existing: true)
      if File.exists?(bpath)
        tuples = gaps.map { |g| {g.op, g.file, g.vc_signature.empty? ? g.vc_id : g.vc_signature, g.line, g.column} }
        dr = CrystalVerifier::Lifecycle::VCBaselineDiff.diff(tuples, bpath, root_dir: repo_dir, changed_files: changed_files)
        if dr.clean?
          puts "VC baseline ratchet PASS: 0 new gaps (unchanged=#{dr.unchanged_count}, resolved=#{dr.resolved_count})"
          exit_code = 0
        else
          STDERR.puts "VC baseline ratchet FAIL: #{dr.new_findings.size} new gap(s) (unchanged=#{dr.unchanged_count}, resolved=#{dr.resolved_count})"
          exit_code = 1
        end
      end
    end

    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      out_body = CrystalVerifier::Backend::ReportFormatter.format(report, gaps, mode: format_mode == "human" ? "json" : format_mode, repo_dir: repo_dir)
      File.write(out_file, out_body + "\n")
    end

    puts CrystalVerifier::Backend::ReportFormatter.format(report, gaps, mode: format_mode, repo_dir: repo_dir)
    exit_code
  end

  private def self.run_sweep(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    slice_name : String? = nil
    baseline_arg : String? = nil
    update_baseline = false
    git_diff_ref : String? = nil
    changed_csv : String? = nil
    use_cache = true
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output sweep report JSON path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--slice=NAME", "Sweep only the named [slices] entry from manifest") { |v| slice_name = v }
      p.on("--baseline=PATH", "Baseline JSON file for regression ratchet") { |v| baseline_arg = v }
      p.on("--update-baseline", "Write current diagnostics to baseline JSON") { update_baseline = true }
      p.on("--git-diff=REF", "Only fail on new findings in files changed vs git ref") { |v| git_diff_ref = v }
      p.on("--changed-files=CSV", "Only fail on new findings in comma-separated files") { |v| changed_csv = v }
      p.on("--no-cache", "Bypass .formal-cache/ CIR cache") { use_cache = false }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    if manifest_path.nil? && remaining.empty?
      manifest_path = discover_manifest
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
    mod = load_cir_cached(entrypoint, repo_dir, manifest, manifest_path, crystal_path, flags, use_cache: use_cache, slice_name: slice_name)

    extra_roots = manifest ? manifest.shared_roots : [] of String
    use_defaults = manifest ? manifest.shared_roots.empty? : true
    mt_diags = CrystalVerifier::Analysis::MTAuditor.new(
      mod,
      extra_shared_roots: extra_roots,
      use_default_shared_roots: use_defaults,
      confined: manifest ? manifest.confined : {} of String => Array(String),
    ).audit
    mon_diags = CrystalVerifier::Analysis::MonitorAnalyzer.audit(mod, manifest: manifest)
    lock_diags = CrystalVerifier::Analysis::LockGraph.analyze(mod)
    sg_diags = CrystalVerifier::Frontend::SubsetGate.check(mod)
    proto_diags = CrystalVerifier::Analysis::UnusedResultAnalyzer.new(mod).audit

    all_diags = (mod.diagnostics + mt_diags + mon_diags + lock_diags + sg_diags + proto_diags)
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
    use_cache = true
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output drift report JSON path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--lock=PATH", "Path to drift.lock JSON file") { |v| lock_arg = v }
      p.on("--update", "Write updated slice drift hashes to lockfile") { do_update = true }
      p.on("--check", "Compare slice drift hashes against lockfile (exit 2 on drift)") { do_check = true }
      p.on("--no-cache", "Bypass .formal-cache/ CIR cache") { use_cache = false }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    if manifest_path.nil? && remaining.empty?
      manifest_path = discover_manifest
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
    _ = use_cache
    effective_flags = merge_flags(manifest, flags)
    analysis = CrystalVerifier::Frontend.analyze_closed_world(entrypoint, crystal_path: crystal_path, flags: effective_flags)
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
    use_cache = true
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output CIR JSON path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--no-cache", "Bypass .formal-cache/ CIR cache") { use_cache = false }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    if manifest_path.nil? && remaining.empty?
      manifest_path = discover_manifest
    end
    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
    entrypoint = resolve_entrypoint(manifest, manifest_path, remaining)
    unless entrypoint
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end

    repo_dir = infer_repo_dir(manifest_path, entrypoint)
    mod = load_cir_cached(entrypoint, repo_dir, manifest, manifest_path, crystal_path, flags, use_cache: use_cache)
    json = CIR.to_json_deep(mod, pretty: true)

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

    effective_flags = merge_flags(manifest, flags)
    analysis = CrystalVerifier::Frontend.analyze_closed_world(entrypoint, crystal_path: crystal_path, flags: effective_flags)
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
    use_cache = true
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output Lean 4 file path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--slice=NAME", "Emit only the named [slices] entry from manifest") { |v| slice_name = v }
      p.on("--namespace=NAME", "Lean 4 namespace for emitted definitions") { |v| namespace = v }
      p.on("--no-cache", "Bypass .formal-cache/ CIR cache") { use_cache = false }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    if manifest_path.nil? && remaining.empty?
      manifest_path = discover_manifest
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
    mod = load_cir_cached(entrypoint, repo_dir, manifest, manifest_path, crystal_path, flags, use_cache: use_cache, slice_name: slice_name)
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

  private def self.run_verify(args : Array(String)) : Int32
    manifest_path : String? = nil
    diff_ref : String? = nil
    force_lean = false
    use_cache = true
    format_mode = "human"
    crystal_path : String? = nil
    flags = [] of String

    OptionParser.parse(args) do |p|
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--diff=REF", "Only fail on new findings in files changed vs git ref") { |v| diff_ref = v }
      p.on("--force-lean", "Force Lean workspace build and axiom audit") { force_lean = true }
      p.on("--no-cache", "Bypass .formal-cache/ CIR cache") { use_cache = false }
      p.on("--format=MODE", "Output format: human, agent, json, sarif") { |v| format_mode = v }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
    end

    manifest_path ||= discover_manifest
    unless mp = manifest_path
      STDERR.puts "Error: verify could not find formal/verifier.toml (use -m <file>)"
      return 1
    end
    manifest = CrystalVerifier::Frontend::Manifest.load(mp)
    entrypoint = resolve_entrypoint(manifest, mp, [] of String)
    unless ep = entrypoint
      STDERR.puts "Error: manifest missing entrypoint"
      return 1
    end
    repo_dir = infer_repo_dir(mp, ep)

    # Single shared semantic pass / cache load
    mod = load_cir_cached(ep, repo_dir, manifest, mp, crystal_path, flags, use_cache: use_cache)
    changed = diff_ref ? parse_changed_files(diff_ref, nil, repo_dir) : nil
    rc = 0

    # 1. Sweep ratchet
    extra_roots = manifest.shared_roots
    use_defaults = extra_roots.empty?
    mt_diags = CrystalVerifier::Analysis::MTAuditor.new(
      mod,
      extra_shared_roots: extra_roots,
      use_default_shared_roots: use_defaults,
      confined: manifest.confined,
    ).audit
    mon_diags = CrystalVerifier::Analysis::MonitorAnalyzer.audit(mod, manifest: manifest)
    lock_diags = CrystalVerifier::Analysis::LockGraph.analyze(mod)
    sg_diags = CrystalVerifier::Frontend::SubsetGate.check(mod)
    proto_diags = CrystalVerifier::Analysis::UnusedResultAnalyzer.new(mod).audit
    all_diags = mod.diagnostics + mt_diags + mon_diags + lock_diags + sg_diags + proto_diags

    if raw_b = manifest.baseline
      bpath = resolve_project_file(raw_b, mp, repo_dir, prefer_existing: true)
      if File.exists?(bpath)
        dr = CrystalVerifier::Lifecycle::BaselineDiff.diff(all_diags, bpath, root_dir: repo_dir, changed_files: changed)
        if dr.clean?
          puts "[verify] sweep ratchet PASS (unchanged=#{dr.unchanged_count}, resolved=#{dr.resolved_count})"
        else
          STDERR.puts "[verify] sweep ratchet FAIL: #{dr.new_findings.size} new finding(s)"
          rc = 1
        end
      end
    end

    # 2. Check VC ratchet if configured
    if raw_vc = manifest.vc_baseline
      vc_path = resolve_project_file(raw_vc, mp, repo_dir, prefer_existing: true)
      if File.exists?(vc_path)
        extra_facts = CrystalVerifier::Backend::ContractParser.build_extra_facts(mod, manifest)
        obligations = CrystalVerifier::Backend::VCGen.generate(mod, extra_facts_by_fn: extra_facts)
        taint = CrystalVerifier::Analysis::BoundaryTaint.analyze(mod, manifest)
        CrystalVerifier::Analysis::BoundaryTaint.annotate!(obligations, taint)
        emitted = CrystalVerifier::Backend::LeanEmitter.emit(mod, obligations)
        tmp_lean = File.tempname("cv_verify_", ".lean")
        begin
          File.write(tmp_lean, emitted.source)
          report = CrystalVerifier::Backend::VCGen.run_and_report(tmp_lean, obligations)
        ensure
          File.delete(tmp_lean) if File.exists?(tmp_lean)
        end
        tuples = report.gaps.map { |g| {g.op, g.file, g.vc_signature.empty? ? g.vc_id : g.vc_signature, g.line, g.column} }
        vdr = CrystalVerifier::Lifecycle::VCBaselineDiff.diff(tuples, vc_path, root_dir: repo_dir, changed_files: changed)
        if vdr.clean?
          puts "[verify] VC ratchet PASS (unchanged=#{vdr.unchanged_count}, resolved=#{vdr.resolved_count})"
        else
          STDERR.puts "[verify] VC ratchet FAIL: #{vdr.new_findings.size} new gap(s)"
          puts CrystalVerifier::Backend::ReportFormatter.format(report, report.gaps, mode: format_mode, repo_dir: repo_dir)
          rc = 1
        end
      end
    end

    # 3. Lean build & axiom audit (when forced or formal/lean exists)
    lean_dir = File.join(repo_dir, "formal", "lean")
    if force_lean && Dir.exists?(lean_dir) && File.exists?(File.join(lean_dir, "lakefile.toml"))
      home = ENV["HOME"]? || ""
      current_path = ENV["PATH"]? || ""
      elan_bin = File.join(home, ".elan", "bin")
      path_env = current_path.includes?(elan_bin) ? current_path : "#{elan_bin}:#{current_path}"
      st = Process.run("lake", ["build"], env: {"PATH" => path_env}, chdir: lean_dir, output: STDOUT, error: STDERR)
      unless st.success?
        STDERR.puts "[verify] lake build FAILED"
        return 1
      end
      audit_script = File.expand_path("../scripts/audit_axioms.sh", __DIR__)
      if File.exists?(audit_script)
        ast = Process.run(audit_script, env: {"AUDIT_LEAN_DIR" => lean_dir, "PATH" => path_env}, output: STDOUT, error: STDERR)
        unless ast.success?
          STDERR.puts "[verify] audit_axioms.sh FAILED"
          return 1
        end
      end
    end

    rc
  end

  private def self.run_scaffold(args : Array(String)) : Int32
    slice_name : String? = nil
    fn_id : String? = nil
    theorem_name : String? = nil
    out_file : String? = nil
    manifest_path : String? = nil
    check_goals = false
    use_cache = true
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("--slice=NAME", "Slice name to scaffold") { |v| slice_name = v }
      p.on("--fn=ID", "Target function ID or method name") { |v| fn_id = v }
      p.on("--theorem=NAME", "Theorem name") { |v| theorem_name = v }
      p.on("-o PATH", "--out=PATH", "Output Lean file path") { |v| out_file = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--check-goals", "Run lake env lean and print open goals") { check_goals = true }
      p.on("--no-cache", "Bypass .formal-cache/ CIR cache") { use_cache = false }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    unless sn = slice_name
      STDERR.puts "Error: scaffold requires --slice <name>"
      return 1
    end
    manifest_path ||= discover_manifest if remaining.empty?
    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
    target_manifest = if manifest && manifest.slices.has_key?(sn)
                        manifest.for_slice(sn)
                      else
                        manifest
                      end
    entrypoint = resolve_entrypoint(target_manifest, manifest_path, remaining)
    unless ep = entrypoint
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end
    repo_dir = infer_repo_dir(manifest_path, ep)
    mod = load_cir_cached(ep, repo_dir, target_manifest, manifest_path, crystal_path, flags, use_cache: use_cache, slice_name: sn)
    lean_out = if of = out_file
                 of
               else
                 File.join(repo_dir, "formal", "lean", "#{CrystalVerifier::Backend::ValueLowering.sanitize_ident(sn).capitalize}Proofs.lean")
               end
    lean_dir = File.join(repo_dir, "formal", "lean")
    res = CrystalVerifier::Backend::ProofScaffolder.scaffold(
      mod,
      slice_name: sn,
      out_file: lean_out,
      fn_id: fn_id,
      theorem_name: theorem_name,
      check_goals: check_goals,
      lean_dir: Dir.exists?(lean_dir) ? lean_dir : nil,
    )
    puts "Scaffolded #{res.lean_file} (theorem=#{res.theorem_name}, pure_emitter=#{res.used_pure_emitter})"
    if goals = res.open_goals
      puts "Goals: #{goals}"
    end
    0
  end

  private def self.run_repro(args : Array(String)) : Int32
    report_path : String? = nil
    vc_id : String? = nil
    entrypoint : String? = nil
    manifest_path : String? = nil
    slice_name : String? = nil
    out_file : String? = nil
    do_run = false
    use_cache = true
    crystal_path : String? = nil
    flags = [] of String

    OptionParser.parse(args) do |p|
      p.on("--report=PATH", "Path to check JSON/agent report") { |v| report_path = v }
      p.on("--vc=ID", "Specific vc_id to reproduce") { |v| vc_id = v }
      p.on("--entrypoint=PATH", "Source entrypoint .cr file") { |v| entrypoint = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--slice=NAME", "Slice name for CIR lookup") { |v| slice_name = v }
      p.on("-o PATH", "--out=PATH", "Write reproducer Crystal file") { |v| out_file = v }
      p.on("--run", "Execute generated reproducers") { do_run = true }
      p.on("--no-cache", "Bypass .formal-cache/ CIR cache") { use_cache = false }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
    end

    unless rp = report_path
      STDERR.puts "Error: repro requires --report <check.json>"
      return 1
    end
    all_gaps = begin
      CrystalVerifier::Backend::ReproGenerator.load_gaps_from_report(File.read(rp))
    rescue ex
      STDERR.puts "Error: #{ex.message}"
      return 1
    end
    gaps = vc_id ? all_gaps.select { |g| g.vc_id == vc_id } : all_gaps

    manifest_path ||= discover_manifest if entrypoint.nil?
    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
    if sn = slice_name
      manifest = manifest.try(&.for_slice(sn))
    end
    ep = if e = entrypoint
           File.expand_path(e)
         elsif resolved = resolve_entrypoint(manifest, manifest_path, [] of String)
           resolved
         else
           ""
         end

    mod : CIR::Module? = nil
    resolved_cp : String? = crystal_path
    if !ep.empty? && File.exists?(ep)
      resolved_cp ||= CrystalVerifier::Frontend.resolve_crystal_path(ep, crystal_path)
      if manifest_path || slice_name
        repo_dir = infer_repo_dir(manifest_path, ep)
        begin
          mod = load_cir_cached(ep, repo_dir, manifest, manifest_path, resolved_cp, flags, use_cache: use_cache, slice_name: slice_name)
        rescue
          mod = nil
        end
      end
    end

    outcomes = gaps.map do |g|
      CrystalVerifier::Backend::ReproGenerator.evaluate(ep, g, mod, run: do_run, crystal_path: resolved_cp)
    end
    if ofile = out_file
      Dir.mkdir_p(File.dirname(ofile))
      File.write(ofile, outcomes.map(&.repro_code).join("\n\n") + "\n")
    end
    puts outcomes.to_pretty_json
    0
  end

  private def self.run_diff_test(args : Array(String)) : Int32
    traces_path : String? = nil
    traces_out : String? = nil
    driver_out : String? = nil
    builtin_prefetch = false
    seed = 42_u64
    steps = 100

    OptionParser.parse(args) do |p|
      p.on("--traces=PATH", "Input JSONL trace file") { |v| traces_path = v }
      p.on("--traces-out=PATH", "Write generated JSONL trace file") { |v| traces_out = v }
      p.on("--driver-out=PATH", "Write Crystal spec driver") { |v| driver_out = v }
      p.on("--builtin-prefetch", "Generate traces from built-in prefetch state machine") { builtin_prefetch = true }
      p.on("--seed=N", "PRNG seed") { |v| seed = v.to_u64 }
      p.on("--steps=K", "Number of steps") { |v| steps = v.to_i32 }
    end

    traces = if builtin_prefetch || traces_path.nil?
               CrystalVerifier::Conformance::DiffTester.generate_prefetch_traces(prefetch: 3, steps: steps, seed: seed)
             else
               CrystalVerifier::Conformance::DiffTester.load_traces(traces_path.not_nil!)
             end

    effective_traces = if to = traces_out
                         to
                       elsif tp = traces_path
                         tp
                       else
                         "tmp/diff_traces.jsonl"
                       end
    if tout = traces_out
      CrystalVerifier::Conformance::DiffTester.save_traces(tout, traces)
      puts "Wrote #{traces.size} trace step(s) to #{tout}"
    end
    if dout = driver_out
      Dir.mkdir_p(File.dirname(dout))
      File.write(dout, CrystalVerifier::Conformance::DiffTester.generate_crystal_driver(effective_traces))
      puts "Wrote differential driver to #{dout}"
    end
    0
  end

  private def self.run_gen_contract_overlay(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    use_cache = true
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output Crystal overlay path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--no-cache", "Bypass .formal-cache/ CIR cache") { use_cache = false }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    unless out_file = output_path
      STDERR.puts "Error: gen-contract-overlay requires -o/--output <out.cr>"
      return 1
    end
    manifest_path ||= discover_manifest if remaining.empty?
    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
    entrypoint = resolve_entrypoint(manifest, manifest_path, remaining)
    unless ep = entrypoint
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end
    repo_dir = infer_repo_dir(manifest_path, ep)
    mod = load_cir_cached(ep, repo_dir, manifest, manifest_path, crystal_path, flags, use_cache: use_cache)
    overlay = CrystalVerifier::Backend::ContractParser.generate_overlay(mod, manifest)
    Dir.mkdir_p(File.dirname(out_file))
    File.write(out_file, overlay)
    puts "Wrote contract overlay #{out_file}"
    0
  end
end
