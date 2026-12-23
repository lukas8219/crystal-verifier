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

module CrystalVerifier::CLI
  def self.run(args : Array(String)) : Int32
    if args.empty?
      print_usage
      return 1
    end

    cmd = args.first
    rest = args[1..]
    case cmd
    when "extract"
      run_extract(rest)
    when "check"
      run_check(rest)
    when "sweep"
      run_sweep(rest)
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
        crystal-verifier extract <entrypoint.cr> [--manifest <file.toml>] [--crystal-path <path>] [--output <out.cir.json>]
        crystal-verifier check <entrypoint.cr> [--manifest <file.toml>] [--crystal-path <path>] [--output <report.json>]
        crystal-verifier sweep <entrypoint.cr> [--manifest <file.toml>] [--crystal-path <path>] [--output <report.json>]
        crystal-verifier conformance [--all]
        crystal-verifier version
      USAGE
  end

  private def self.run_conformance(args : Array(String)) : Int32
    runner = CrystalVerifier::Conformance::Runner.new
    report = runner.run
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
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output GapReport JSON path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    if remaining.empty?
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end

    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
    analysis = CrystalVerifier::Frontend.analyze_closed_world(remaining.first, crystal_path: crystal_path, flags: flags)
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

    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, report.to_pretty_json + "\n")
    end
    puts "Checked #{obligations.size} VCs (code=#{emitted.code_lines}, proof=#{emitted.proof_lines}, ratio=#{emitted.ratio.round(2)}:1, gaps=#{report.gaps.size})"
    report.gaps.empty? ? 0 : 1
  end

  private def self.run_sweep(args : Array(String)) : Int32
    output_path : String? = nil
    manifest_path : String? = nil
    crystal_path : String? = nil
    flags = [] of String
    remaining = [] of String

    OptionParser.parse(args) do |p|
      p.on("-o PATH", "--output=PATH", "Output sweep report JSON path") { |v| output_path = v }
      p.on("-m PATH", "--manifest=PATH", "Target manifest (TOML/JSON)") { |v| manifest_path = v }
      p.on("--crystal-path=PATH", "Override CRYSTAL_PATH") { |v| crystal_path = v }
      p.on("-D FLAG", "Pass compile flag to Crystal::Compiler") { |v| flags << v }
      p.unknown_args { |before, after| remaining = before + after }
    end

    if remaining.empty?
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end

    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
    analysis = CrystalVerifier::Frontend.analyze_closed_world(remaining.first, crystal_path: crystal_path, flags: flags)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis, manifest: manifest).dump

    mt_diags = CrystalVerifier::Analysis::MTAuditor.new(mod).audit
    mon_diags = CrystalVerifier::Analysis::MonitorAnalyzer.audit(mod, manifest: manifest)
    lock_diags = CrystalVerifier::Analysis::LockGraph.analyze(mod)
    sg_diags = CrystalVerifier::Frontend::SubsetGate.check(mod)

    all_diags = (mod.diagnostics + mt_diags + mon_diags + lock_diags + sg_diags)
    by_code = Hash(String, Int32).new(0)
    all_diags.each { |d| by_code[d.code] += 1 }

    payload = {
      "entrypoint"        => mod.entrypoint,
      "crystal_version"   => mod.crystal_version,
      "drift_hash"        => mod.drift_hash,
      "types_scanned"     => mod.types.size,
      "functions_scanned" => mod.functions.size,
      "total_diagnostics" => all_diags.size,
      "counts_by_code"    => by_code,
      "diagnostics"       => all_diags,
    }
    json = payload.to_pretty_json

    if out_file = output_path
      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, json + "\n")
    end
    puts "Swept #{mod.types.size} types, #{mod.functions.size} functions -> #{all_diags.size} diagnostics #{by_code}"
    0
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

    if remaining.empty?
      STDERR.puts "Error: missing entrypoint .cr path"
      return 1
    end

    entrypoint = remaining.first
    manifest = manifest_path ? CrystalVerifier::Frontend::Manifest.load(manifest_path.not_nil!) : nil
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
end
