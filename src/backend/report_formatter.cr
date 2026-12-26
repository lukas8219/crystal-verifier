require "json"
require "./vcgen"

module CrystalVerifier::Backend
  # Renders VCGen GapReports in human, compact agent JSON, raw JSON, or SARIF 2.1.0 format.
  module ReportFormatter
    def self.format(
      report : VCGen::GapReport,
      gaps : Array(VCGen::GapEntry),
      mode : String = "human",
      repo_dir : String? = nil,
    ) : String
      case mode
      when "json"
        enriched = VCGen::GapReport.new(
          lean_file: report.lean_file,
          total_vcs: report.total_vcs,
          discharged_vcs: report.discharged_vcs,
          failed_vcs: gaps.size,
          exit_code: (gaps.empty? && report.lean_errors.empty?) ? 0 : 1,
          gaps: gaps,
          raw_output: report.raw_output,
          lean_errors: report.lean_errors,
        )
        enriched.to_pretty_json
      when "agent"
        format_agent(report, gaps, repo_dir)
      when "sarif"
        format_sarif(gaps, repo_dir)
      else
        format_human(report, gaps, repo_dir)
      end
    end

    def self.format_human(
      report : VCGen::GapReport,
      gaps : Array(VCGen::GapEntry),
      repo_dir : String? = nil,
    ) : String
      String.build do |io|
        gaps.each do |g|
          loc_file = normalize_display_path(g.file, repo_dir)
          io << "#{loc_file}:#{g.line}:#{g.column}: error [VC:#{g.op}] [#{g.tier}] #{g.fn_id}\n"
          if snippet = g.snippet
            io << "  #{g.line} | #{snippet}\n"
          end
          unless g.active_guards.empty?
            io << "  guards: [#{g.active_guards.join(", ")}]\n"
          end
          unless g.decoded_counterexample.empty?
            ce_str = g.decoded_counterexample.map(&.to_display).join(", ")
            io << "  counterexample: #{ce_str}\n"
          end
          if hint = g.hint
            io << "  hint: #{hint}\n"
          end
        end
        tier_a = gaps.count { |g| g.tier == "A_external" }
        tier_b = gaps.size - tier_a
        lean_err_suffix = report.lean_errors.empty? ? "" : ", lean_errors=#{report.lean_errors.size}"
        io << "Checked #{report.total_vcs} VCs (discharged=#{report.discharged_vcs}, gaps=#{gaps.size}, tier_a=#{tier_a}, tier_b=#{tier_b}#{lean_err_suffix})\n"
      end.rstrip
    end

    def self.format_agent(
      report : VCGen::GapReport,
      gaps : Array(VCGen::GapEntry),
      repo_dir : String? = nil,
    ) : String
      tier_a = gaps.count { |g| g.tier == "A_external" }
      tier_b = gaps.size - tier_a
      payload = {
        "summary" => {
          "total_vcs"   => report.total_vcs,
          "discharged"  => report.discharged_vcs,
          "gaps"        => gaps.size,
          "tier_a"      => tier_a,
          "tier_b"      => tier_b,
          "lean_errors" => report.lean_errors.size,
        },
        "gaps" => gaps.map do |g|
          loc_file = normalize_display_path(g.file, repo_dir)
          {
            "vc_id"          => g.vc_id,
            "fn_id"          => g.fn_id,
            "op"             => g.op,
            "tier"           => g.tier,
            "priority_hint"  => g.priority_hint,
            "location"       => "#{loc_file}:#{g.line}:#{g.column}",
            "snippet"        => g.snippet,
            "active_guards"  => g.active_guards,
            "counterexample" => g.decoded_counterexample.map do |b|
              {
                "name"    => b.name,
                "type"    => b.crystal_type,
                "crystal" => b.crystal_literal,
                "label"   => b.label,
              }
            end,
            "hint" => g.hint,
          }
        end,
        "lean_errors" => report.lean_errors.map do |e|
          loc_file = normalize_display_path(e.lean_file, repo_dir)
          {
            "vc_id"    => e.vc_id,
            "location" => "#{loc_file}:#{e.lean_line}:#{e.lean_column}",
            "message"  => e.message,
          }
        end,
      }
      payload.to_pretty_json
    end

    def self.format_sarif(
      gaps : Array(VCGen::GapEntry),
      repo_dir : String? = nil,
    ) : String
      rules_seen = Set(String).new
      rules = [] of Hash(String, JSON::Any)
      results = gaps.map do |g|
        rule_id = "VC/#{g.op}"
        unless rules_seen.includes?(rule_id)
          rules_seen << rule_id
          rules << {
            "id"               => JSON::Any.new(rule_id),
            "shortDescription" => JSON::Any.new({"text" => JSON::Any.new("Unproved #{g.op} obligation")}),
            "help"             => JSON::Any.new({"text" => JSON::Any.new(g.hint || CounterexampleDecoder.hint_for_op(g.op))}),
          }
        end
        msg = String.build do |io|
          io << "#{g.fn_id}: unproved #{g.op}"
          unless g.decoded_counterexample.empty?
            io << " (counterexample: #{g.decoded_counterexample.map(&.to_display).join(", ")})"
          end
        end
        {
          "ruleId"    => rule_id,
          "level"     => g.tier == "A_external" ? "error" : "warning",
          "message"   => {"text" => msg},
          "locations" => [
            {
              "physicalLocation" => {
                "artifactLocation" => {"uri" => normalize_display_path(g.file, repo_dir)},
                "region"           => {
                  "startLine"   => {g.line, 1}.max,
                  "startColumn" => {g.column, 1}.max,
                },
              },
            },
          ],
        }
      end

      sarif = {
        "$schema" => "https://json.schemastore.org/sarif-2.1.0.json",
        "version" => "2.1.0",
        "runs"    => [
          {
            "tool" => {
              "driver" => {
                "name"    => "crystal-verifier",
                "version" => "0.3.0",
                "rules"   => rules,
              },
            },
            "results" => results,
          },
        ],
      }
      sarif.to_pretty_json
    end

    def self.read_source_snippet(file : String, line : Int32) : String?
      return nil if file.empty? || line <= 0 || !File.exists?(file)
      idx = 0
      File.each_line(file) do |content|
        idx += 1
        return content.strip if idx == line
      end
      nil
    rescue
      nil
    end

    private def self.normalize_display_path(path : String, repo_dir : String?) : String
      return path unless repo = repo_dir
      abs_root = File.expand_path(repo).gsub('\\', '/').rstrip('/')
      abs_path = File.expand_path(path, abs_root).gsub('\\', '/')
      return abs_path[(abs_root.size + 1)..] if abs_path.starts_with?(abs_root + "/")
      path
    end
  end
end
