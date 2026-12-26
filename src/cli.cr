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
require "./analysis/bug_hunter"
require "./verification/interleaving_simulator"
require "./verification/auto_formal_verifier"
require "./reporting/unified_finding"
require "./reporting/formatters"
require "./lifecycle"
require "./lifecycle/feedback_store"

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
    when "verify-bugs"
      run_verify_bugs(rest)
    when "bug-hunt"
      run_bug_hunt(rest)
    when "auto-verify"
      run_auto_verify(rest)
    when "feedback"
      run_feedback(rest)
    when "agent-digest"
      run_agent_digest(rest)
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
        crystal-verifier sweep [entrypoint.cr] [--manifest <file.toml|yml>] [--format json|jsonl|text|sarif|markdown|html|agent-json] [--feedback <file>] [--verbose] [--asymmetric-only] [--library-mode] [--init-baseline <file.json>] [--baseline <file.json>] [--update-baseline] [--no-cluster] [--no-region-decay] [--no-boot-filter] [--no-context-filter] [--ablation-raw] [--assume-parallel-default | --no-assume-parallel-default] [--repo <name>] [--commit <sha>] [--git-diff <ref>] [--changed-files <csv>] [--crystal-path <path>] [--output <report>]
        crystal-verifier verify-bugs [entrypoint.cr] [--manifest <file.toml|yml>] [--format json|jsonl|text|sarif|markdown|html|agent-json] [--feedback <file>] [--asymmetric-only] [--library-mode] [--repo <name>] [--commit <sha>] [--crystal-path <path>] [-D FLAG] [-o <out>]
        crystal-verifier bug-hunt [entrypoint.cr] [--manifest <file.toml|yml>] [--format json|jsonl|text|sarif|markdown|html|agent-json] [--feedback <file>] [--rules BUG001,...] [--library-mode] [--repo <name>] [--commit <sha>] [--crystal-path <path>] [-D FLAG] [-o <out>]
        crystal-verifier auto-verify [entrypoint.cr] [--manifest <file.toml|yml>] [--slice <name>] [--emit-dir <dir>] [--format json|jsonl|text|sarif|markdown|html|agent-json] [--max-fns N] [--max-vcs N] [--no-lean] [--library-mode] [--namespace <Name>] [--repo <name>] [--commit <sha>] [--crystal-path <path>] [-D FLAG] [-o <out>]
        crystal-verifier feedback <record|list|stats> --store <file.json> [options]
        crystal-verifier agent-digest --store <file.json> [--inputs <a.jsonl,b.jsonl>] [--coverage <auto_verify.json>] [--format json|markdown|sarif|html|agent-json] [--repo <name>] [--commit <sha>] [-o <out>]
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
    cur = edir
    loop do
      if Dir.exists?(File.join(cur, ".git")) || File.exists?(File.join(cur, "shard.yml"))
        return cur
      end
      parent = File.dirname(cur)
      break if parent == cur
      cur = parent
    end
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
    feedback_arg : String? = nil
    update_baseline = false
    git_diff_ref : String? = nil
    changed_csv : String? = nil
    crystal_path : String? = nil
    format = "json"
    verbose = false
    asymmetric_only = false
    library_mode = false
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
      p.on("--format=FMT", "Output format: json, jsonl, text, sarif, markdown, html, agent-json") { |v| format = v.downcase }
      p.on("--init-baseline=PATH", "Write line-insensitive SHA-256 fingerprint baseline JSON") { |v| init_baseline_arg = v }
      p.on("--baseline=PATH", "Baseline JSON file for regression ratchet") { |v| baseline_arg = v }
      p.on("--feedback=PATH", "Persistent feedback memory (.teinaguard-feedback.json)") { |v| feedback_arg = v }
      p.on("--update-baseline", "Write current diagnostics to baseline JSON") { update_baseline = true }
      p.on("--verbose", "Expand clustered findings to list all sites") { verbose = true }
      p.on("--asymmetric-only", "Show only asymmetric lock findings (locks_on_write > 0, locks_on_read == 0)") { asymmetric_only = true }
      p.on("--library-mode", "Disable closed-world dead-method pruning for auditing library gems") { library_mode = true }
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

    rich_fmt = format.in?("sarif", "markdown", "md", "html", "agent-json")
    if format == "jsonl" || format == "text" || rich_fmt || !init_baseline_arg.nil? || use_fp_baseline || !feedback_arg.nil?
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
        asymmetric_only: asymmetric_only,
        library_mode: library_mode,
        manifest: manifest,
      )
      findings = CrystalVerifier::Analysis::StToMtAuditor.new(mod, opts).audit
      fb_suppressed = 0
      if fb_arg = feedback_arg
        fb_store = CrystalVerifier::Lifecycle::FeedbackStore.load(fb_arg)
        sup_fps = fb_store.suppressed_fingerprints
        before_sz = findings.size
        findings.reject! { |f| sup_fps.includes?(f.fingerprint) }
        fb_suppressed = before_sz - findings.size
      end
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
        fb_note = fb_suppressed > 0 ? " (suppressed #{fb_suppressed} via feedback)" : ""
        summary_msg = "Swept #{mod.types.size} types, #{mod.functions.size} functions -> #{findings.size} findings#{fb_note}"
      end

      rendered = case format
                 when "jsonl"
                   findings.map(&.to_json).join("\n") + (findings.empty? ? "" : "\n")
                 when "text"
                   findings.map(&.to_human_text).join("\n\n") + (findings.empty? ? "" : "\n")
                 when "sarif", "markdown", "md", "html", "agent-json"
                   unified = findings.map { |f| CrystalVerifier::Reporting::UnifiedFinding.from_clustered(f, audit_root_dir) }
                   render_unified(unified, format, repo: repo_label, commit: commit_label, title: "Teinaguard Sweep: #{repo_label}")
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

  private def self.render_unified(
    findings : Array(CrystalVerifier::Reporting::UnifiedFinding),
    format : String,
    coverage : CrystalVerifier::Verification::FormalCoverageSummary? = nil,
    repo : String = "",
    commit : String = "",
    title : String = "Teinaguard Audit Report",
  ) : String
    case format
    when "sarif"
      CrystalVerifier::Reporting::Formatters.to_sarif(findings)
    when "markdown", "md"
      CrystalVerifier::Reporting::Formatters.to_markdown(findings, coverage: coverage, title: title)
    when "html"
      CrystalVerifier::Reporting::Formatters.to_html(findings, coverage: coverage, title: title)
    when "agent-json"
      CrystalVerifier::Reporting::Formatters.to_agent_json(findings, coverage: coverage, repo: repo, commit: commit)
    else
      findings.map(&.to_json).join("\n") + (findings.empty? ? "" : "\n")
    end
  end

  private def self.run_verify_bugs(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    crystal_path : String? = nil
    feedback_arg : String? = nil
    format = "jsonl"
    asymmetric_only = false
    library_mode = false
    repo_arg : String? = nil
    commit_arg : String? = nil
    fail_on_proven = false
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output verified findings path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/YAML/JSON)") { |v| manifest_path = v }
      p.on("--format=FMT", "Output format: json, jsonl, text, sarif, markdown, html, agent-json") { |v| format = v.downcase }
      p.on("--feedback=PATH", "Persistent feedback memory (.teinaguard-feedback.json)") { |v| feedback_arg = v }
      p.on("--asymmetric-only", "Verify only asymmetric lock findings") { asymmetric_only = true }
      p.on("--library-mode", "Disable closed-world dead-method pruning") { library_mode = true }
      p.on("--fail-on-proven", "Exit non-zero if any PROVEN_BUG is synthesized") { fail_on_proven = true }
      p.on("--repo=NAME", "Repository label") { |v| repo_arg = v }
      p.on("--commit=SHA", "Commit SHA label") { |v| commit_arg = v }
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

    opts = CrystalVerifier::Analysis::AuditOptions.new(
      repo: repo_label,
      commit: commit_label,
      root_dir: audit_root_dir,
      asymmetric_only: asymmetric_only,
      library_mode: library_mode,
      extra_shared_roots: extra_roots,
      use_default_shared_roots: use_defaults,
      manifest: manifest,
    )
    findings = CrystalVerifier::Analysis::StToMtAuditor.new(mod, opts).audit
    if fb_arg = feedback_arg
      sup_fps = CrystalVerifier::Lifecycle::FeedbackStore.load(fb_arg).suppressed_fingerprints
      findings.reject! { |f| sup_fps.includes?(f.fingerprint) }
    end
    verified = CrystalVerifier::Verification::InterleavingSimulator.new(mod).verify_all(findings)

    rendered = case format
               when "json"
                 verified.to_pretty_json + "\n"
               when "text"
                 verified.map(&.to_human_text).join("\n\n") + (verified.empty? ? "" : "\n")
               when "sarif", "markdown", "md", "html", "agent-json"
                 unified = verified.map { |v| CrystalVerifier::Reporting::UnifiedFinding.from_verified(v, audit_root_dir) }
                 render_unified(unified, format, repo: repo_label, commit: commit_label, title: "Teinaguard Verification: #{repo_label}")
               else
                 verified.map(&.to_json).join("\n") + (verified.empty? ? "" : "\n")
               end

    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, rendered)
    else
      print rendered
    end

    proven_count = verified.count { |v| v.verification_status == CrystalVerifier::Verification::InterleavingSimulator::STATUS_PROVEN }
    refuted_count = verified.count { |v| v.verification_status == CrystalVerifier::Verification::InterleavingSimulator::STATUS_REFUTED }
    triage_count = verified.count { |v| v.verification_status == CrystalVerifier::Verification::InterleavingSimulator::STATUS_TRIAGE }
    STDERR.puts "Verified #{verified.size} findings -> PROVEN_BUG=#{proven_count}, REFUTED_SAFE=#{refuted_count}, NEEDS_TRIAGE=#{triage_count}" if output_path.nil?
    puts "Verified #{verified.size} findings -> PROVEN_BUG=#{proven_count}, REFUTED_SAFE=#{refuted_count}, NEEDS_TRIAGE=#{triage_count}" unless output_path.nil?
    (fail_on_proven && proven_count > 0) ? 1 : 0
  end

  private def self.run_bug_hunt(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    crystal_path : String? = nil
    feedback_arg : String? = nil
    format = "jsonl"
    rules_arg : String? = nil
    library_mode = false
    repo_arg : String? = nil
    commit_arg : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output bug findings path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/YAML/JSON)") { |v| manifest_path = v }
      p.on("--format=FMT", "Output format: json, jsonl, text, sarif, markdown, html, agent-json") { |v| format = v.downcase }
      p.on("--feedback=PATH", "Persistent feedback memory (.teinaguard-feedback.json)") { |v| feedback_arg = v }
      p.on("--rules=LIST", "Comma-separated rule IDs (e.g. BUG001,BUG004)") { |v| rules_arg = v }
      p.on("--library-mode", "Disable closed-world dead-method pruning") { library_mode = true }
      p.on("--repo=NAME", "Repository label") { |v| repo_arg = v }
      p.on("--commit=SHA", "Commit SHA label") { |v| commit_arg = v }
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
    enabled_rules = rules_arg.try { |r| r.split(',').map(&.strip.upcase).reject(&.empty?).to_set }

    analysis = CrystalVerifier::Frontend.analyze_closed_world(entrypoint, crystal_path: crystal_path, flags: flags)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis, manifest: manifest).dump

    findings = CrystalVerifier::Analysis::BugHunter.new(
      mod,
      repo: repo_label,
      commit: commit_label,
      root_dir: audit_root_dir,
      library_mode: library_mode,
      enabled_rules: enabled_rules,
    ).hunt

    if fb_arg = feedback_arg
      sup_fps = CrystalVerifier::Lifecycle::FeedbackStore.load(fb_arg).suppressed_fingerprints
      findings.reject! { |f| sup_fps.includes?(f.fingerprint) }
    end

    rendered = case format
               when "json"
                 findings.to_pretty_json + "\n"
               when "text"
                 findings.map(&.to_human_text).join("\n\n") + (findings.empty? ? "" : "\n")
               when "sarif", "markdown", "md", "html", "agent-json"
                 unified = findings.map { |b| CrystalVerifier::Reporting::UnifiedFinding.from_bug(b, audit_root_dir) }
                 render_unified(unified, format, repo: repo_label, commit: commit_label, title: "Teinaguard Bug Hunt: #{repo_label}")
               else
                 findings.map(&.to_json).join("\n") + (findings.empty? ? "" : "\n")
               end

    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, rendered)
      puts "Bug hunt complete: #{findings.size} clustered findings -> #{out_file}"
    else
      print rendered
      STDERR.puts "Bug hunt complete: #{findings.size} clustered findings"
    end
    0
  end

  private def self.run_auto_verify(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    slice_name : String? = nil
    emit_dir : String? = nil
    crystal_path : String? = nil
    namespace : String? = nil
    format = "json"
    max_fns = 200
    max_vcs = 100
    verify_lean = true
    library_mode = false
    repo_arg : String? = nil
    commit_arg : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output coverage report path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/YAML/JSON)") { |v| manifest_path = v }
      p.on("--slice=NAME", "Verify a single named manifest slice") { |v| slice_name = v }
      p.on("--emit-dir=DIR", "Directory for generated Lean certificates (outside lean/)") { |v| emit_dir = v }
      p.on("--format=FMT", "Output format: json, jsonl, text, sarif, markdown, html, agent-json") { |v| format = v.downcase }
      p.on("--max-fns=N", "Maximum functions to analyze (default: 200)") { |v| max_fns = v.to_i32 }
      p.on("--max-vcs=N", "Maximum VCs to send to Lean (default: 100)") { |v| max_vcs = v.to_i32 }
      p.on("--no-lean", "Skip invoking lake env lean") { verify_lean = false }
      p.on("--library-mode", "Disable closed-world dead-method pruning") { library_mode = true }
      p.on("--namespace=NAME", "Lean namespace for emitted pure defs") { |v| namespace = v }
      p.on("--repo=NAME", "Repository label") { |v| repo_arg = v }
      p.on("--commit=SHA", "Commit SHA label") { |v| commit_arg = v }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
    if manifest && slice_name
      manifest = manifest.for_slice(slice_name.not_nil!)
    end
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

    summary = CrystalVerifier::Verification::AutoFormalVerifier.new(
      mod,
      repo: repo_label,
      commit: commit_label,
      root_dir: audit_root_dir,
      library_mode: library_mode,
      max_fns: max_fns,
      max_vcs: max_vcs,
      verify_lean: verify_lean,
      emit_dir: emit_dir,
      manifest: manifest,
      namespace: namespace,
    ).verify

    rendered = case format
               when "text"
                 summary.to_human_text + "\n"
               when "jsonl"
                 summary.functions.map(&.to_json).join("\n") + (summary.functions.empty? ? "" : "\n")
               when "sarif", "markdown", "md", "html", "agent-json"
                 unified = CrystalVerifier::Reporting::UnifiedFinding.from_coverage_gaps(summary, audit_root_dir)
                 render_unified(unified, format, coverage: summary, repo: repo_label, commit: commit_label, title: "Teinaguard Formal Coverage: #{repo_label}")
               else
                 summary.to_pretty_json + "\n"
               end

    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, rendered)
      puts "Auto-verify complete: #{summary.auto_covered_count}/#{summary.total_selected_fns} auto-covered, failed_vcs=#{summary.vcs_failed} -> #{out_file}"
    else
      print rendered
      STDERR.puts "Auto-verify complete: #{summary.auto_covered_count}/#{summary.total_selected_fns} auto-covered, failed_vcs=#{summary.vcs_failed}"
    end
    0
  end

  private def self.run_feedback(args : Array(String)) : Int32
    if args.empty?
      STDERR.puts "Usage: crystal-verifier feedback <record|list|stats> --store <file.json> [options]"
      return 1
    end
    action = args.first
    rest = args[1..]
    store_path = ".teinaguard-feedback.json"
    fp = ""
    verdict = ""
    rule_id = ""
    state_root = ""
    repo = ""
    actor = "human"
    note = ""
    filter_verdict : String? = nil
    filter_rule : String? = nil

    OptionParser.parse(rest) do |p|
      p.on("--store=PATH", "Feedback JSON file path") { |v| store_path = v }
      p.on("--fp=SHA256", "--fingerprint=SHA256", "Finding fingerprint") { |v| fp = v }
      p.on("--verdict=V", "Verdict: tp, fp_boot, fp_wrapper, fp_dead, fp_alias, wontfix, fixed") { |v| verdict = v; filter_verdict = v }
      p.on("--rule=ID", "Rule ID (e.g. MT001, BUG001)") { |v| rule_id = v; filter_rule = v }
      p.on("--root=STATE", "Canonical state root") { |v| state_root = v }
      p.on("--repo=NAME", "Repository label") { |v| repo = v }
      p.on("--actor=ACTOR", "Actor: human or agent") { |v| actor = v }
      p.on("--note=TEXT", "Optional triage note") { |v| note = v }
    end

    store = CrystalVerifier::Lifecycle::FeedbackStore.load(store_path)
    case action
    when "record"
      if fp.empty? || verdict.empty?
        STDERR.puts "Error: feedback record requires --fp and --verdict"
        return 1
      end
      entry = store.record(
        fingerprint: fp,
        verdict: verdict,
        rule_id: rule_id,
        state_root: state_root,
        repo: repo,
        actor: actor,
        note: note,
      )
      store.save
      puts entry.to_pretty_json
      0
    when "list"
      puts store.list(verdict: filter_verdict, rule_id: filter_rule).to_pretty_json
      0
    when "stats"
      puts store.stats.to_pretty_json
      0
    else
      STDERR.puts "Unknown feedback action: #{action} (expected record, list, or stats)"
      1
    end
  end

  private def self.run_agent_digest(args : Array(String)) : Int32
    store_path = ".teinaguard-feedback.json"
    inputs_csv : String? = nil
    coverage_path : String? = nil
    output_path : String? = nil
    format = "json"
    repo_label = ""
    commit_label = ""
    root_dir : String? = nil

    OptionParser.parse(args) do |p|
      p.on("--store=PATH", "Feedback JSON file path") { |v| store_path = v }
      p.on("--inputs=CSV", "Comma-separated JSONL/JSON finding files") { |v| inputs_csv = v }
      p.on("--coverage=PATH", "Auto-verify JSON coverage summary path") { |v| coverage_path = v }
      p.on("--format=FMT", "Output format: json, markdown, sarif, html, agent-json") { |v| format = v.downcase }
      p.on("--repo=NAME", "Repository label") { |v| repo_label = v }
      p.on("--commit=SHA", "Commit SHA label") { |v| commit_label = v }
      p.on("--root-dir=DIR", "Repository root for context snippets") { |v| root_dir = v }
      p.on("-o PATH", "--output=PATH", "Output report path") { |v| output_path = v }
    end

    store = CrystalVerifier::Lifecycle::FeedbackStore.load(store_path)
    sup_fps = store.suppressed_fingerprints
    stats = store.stats
    unified = [] of CrystalVerifier::Reporting::UnifiedFinding
    seen_fp = Set(String).new

    if csv = inputs_csv
      csv.split(',').map(&.strip).reject(&.empty?).each do |path|
        next unless File.exists?(path)
        File.each_line(path) do |raw_line|
          line = raw_line.strip
          next if line.empty?
          obj = JSON.parse(line)
          uf = parse_unified_json(obj, root_dir)
          next unless uf
          next if sup_fps.includes?(uf.fingerprint)
          next unless seen_fp.add?("#{uf.tool}|#{uf.fingerprint}")
          unified << uf
          repo_label = uf.repo if repo_label.empty? && !uf.repo.empty?
          commit_label = uf.commit if commit_label.empty? && !uf.commit.empty?
        end
      end
    end

    coverage : CrystalVerifier::Verification::FormalCoverageSummary? = nil
    if cp = coverage_path
      if File.exists?(cp)
        cov = CrystalVerifier::Verification::FormalCoverageSummary.from_json(File.read(cp))
        coverage = cov
        repo_label = cov.repo if repo_label.empty? && !cov.repo.empty?
        commit_label = cov.commit if commit_label.empty? && !cov.commit.empty?
        CrystalVerifier::Reporting::UnifiedFinding.from_coverage_gaps(cov, root_dir).each do |uf|
          next if sup_fps.includes?(uf.fingerprint)
          next unless seen_fp.add?("#{uf.tool}|#{uf.fingerprint}")
          unified << uf
        end
      end
    end

    unified.sort_by! do |f|
      prio = case f.verification_status
             when "PROVEN_BUG"      then 0
             when "STATIC_DETECTED" then 1
             when "UNVERIFIED"      then 2
             when "NEEDS_TRIAGE"    then 3
             else                        4
             end
      {prio, f.rule_id, f.file, f.line}
    end

    rendered = case format
               when "sarif", "markdown", "md", "html", "agent-json"
                 render_unified(unified, format, coverage: coverage, repo: repo_label, commit: commit_label, title: "Teinaguard Daily Report: #{repo_label}")
               else
                 priority_queue = unified.first(25).map do |f|
                   {
                     "fingerprint"        => JSON::Any.new(f.fingerprint),
                     "tool"               => JSON::Any.new(f.tool),
                     "rule_id"            => JSON::Any.new(f.rule_id),
                     "status"             => JSON::Any.new(f.verification_status),
                     "state_root"         => JSON::Any.new(f.state_root),
                     "location"           => JSON::Any.new("#{f.file}:#{f.line}"),
                     "recommended_action" => JSON::Any.new(f.recommended_action),
                     "suggested_fix"      => JSON::Any.new(f.suggested_fix),
                   }
                 end
                 digest = {
                   "schema_version"            => JSON::Any.new("1.0"),
                   "repo"                      => JSON::Any.new(repo_label),
                   "commit"                    => JSON::Any.new(commit_label),
                   "active_findings"           => JSON::Any.new(unified.size.to_i64),
                   "proven_bugs"               => JSON::Any.new(unified.count { |f| f.verification_status == "PROVEN_BUG" }.to_i64),
                   "feedback_stats"            => JSON.parse(stats.to_json),
                   "top_fp_buckets"            => JSON::Any.new(stats.top_fp_buckets.map { |b| JSON::Any.new(b) }),
                   "learned_tool_improvements" => JSON::Any.new(stats.learned_tool_improvements.map { |s| JSON::Any.new(s) }),
                   "priority_action_queue"     => JSON::Any.new(priority_queue.map { |q| JSON::Any.new(q) }),
                   "coverage_summary"          => coverage ? JSON.parse({
                     "total_selected_fns"     => coverage.total_selected_fns,
                     "auto_covered_count"     => coverage.auto_covered_count,
                     "auto_coverage_pct"      => coverage.auto_coverage_pct.round(1),
                     "auto_pure_lean"         => coverage.auto_pure_lean,
                     "auto_vc_discharged"     => coverage.auto_vc_discharged,
                     "auto_vc_failed"         => coverage.auto_vc_failed,
                     "auto_monitor_invariant" => coverage.auto_monitor_invariant,
                     "needs_manual_lean"      => coverage.needs_manual_lean,
                   }.to_json) : JSON::Any.new(nil),
                 }
                 JSON::Any.new(digest).to_pretty_json + "\n"
               end

    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, rendered)
      puts "Agent digest written -> #{out_file} (#{unified.size} active findings)"
    else
      print rendered
    end
    0
  end

  private def self.parse_unified_json(obj : JSON::Any, root_dir : String?) : CrystalVerifier::Reporting::UnifiedFinding?
    if obj["verification_status"]? && obj["finding"]?
      vf = CrystalVerifier::Verification::VerifiedFinding.from_json(obj.to_json)
      CrystalVerifier::Reporting::UnifiedFinding.from_verified(vf, root_dir)
    elsif obj["category"]? && obj["rule_id"]?
      bf = CrystalVerifier::Analysis::BugFinding.from_json(obj.to_json)
      CrystalVerifier::Reporting::UnifiedFinding.from_bug(bf, root_dir)
    elsif obj["witness_write"]? && obj["rule_id"]?
      cf = CrystalVerifier::Analysis::ClusteredFinding.from_json(obj.to_json)
      CrystalVerifier::Reporting::UnifiedFinding.from_clustered(cf, root_dir)
    else
      nil
    end
  rescue
    nil
  end
end
