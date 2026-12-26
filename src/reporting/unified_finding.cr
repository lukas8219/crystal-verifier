require "digest/sha256"
require "json"
require "../analysis/st_to_mt_auditor"
require "../analysis/bug_hunter"
require "../verification/interleaving_simulator"
require "../verification/auto_formal_verifier"

module CrystalVerifier::Reporting
  struct UnifiedFinding
    include JSON::Serializable

    property tool : String # "sweep" | "verify-bugs" | "bug-hunt" | "auto-verify"
    property repo : String
    property commit : String
    property fingerprint : String
    property rule_id : String
    property severity : String # "error" | "warning" | "note"
    property tier : String
    property verification_status : String
    property bug_class : String
    property state_root : String
    property file : String
    property line : Int32
    property column : Int32? = nil
    property location : String
    property method : String
    property conflict_file : String?
    property conflict_line : Int32?
    property conflict_method : String?
    property message : String
    property suggested_fix : String
    property suppressed_sites_count : Int32
    property asymmetric_lock : Bool
    property locks_on_write : Array(String) = [] of String
    property locks_on_read : Array(String) = [] of String
    property trace : Array(Verification::TraceEvent)
    property counterexample : String?
    property vc_id : String? = nil
    property lean_location : String? = nil
    property context_snippet : String?
    property recommended_action : String # "fix" | "annotate" | "suppress" | "triage" | "report_tool_bug" | "write_lean_theorem"

    def initialize(
      @tool : String,
      @repo : String,
      @commit : String,
      @fingerprint : String,
      @rule_id : String,
      @severity : String,
      @tier : String,
      @verification_status : String,
      @bug_class : String,
      @state_root : String,
      @file : String,
      @line : Int32,
      @method : String,
      @message : String,
      @suggested_fix : String,
      @recommended_action : String,
      location : String = "",
      @column : Int32? = nil,
      @conflict_file : String? = nil,
      @conflict_line : Int32? = nil,
      @conflict_method : String? = nil,
      @suppressed_sites_count : Int32 = 0,
      @asymmetric_lock : Bool = false,
      @locks_on_write : Array(String) = [] of String,
      @locks_on_read : Array(String) = [] of String,
      @trace : Array(Verification::TraceEvent) = [] of Verification::TraceEvent,
      @counterexample : String? = nil,
      @vc_id : String? = nil,
      @lean_location : String? = nil,
      @context_snippet : String? = nil,
    )
      @location = location.empty? ? "#{@file}:#{@line}" : location
    end

    def self.from_clustered(f : Analysis::ClusteredFinding, root_dir : String? = nil) : UnifiedFinding
      sev = case f.migration_tier
            when "Tier1_ParallelBreakage" then "error"
            when "Tier2_ThreadAffinity"   then "warning"
            else                               "warning"
            end
      msg = "Unprotected shared state `#{f.state_root}` (#{f.rule_id}, #{f.context_mode})"
      if f.suppressed_sites_count > 0
        msg += " (+#{f.suppressed_sites_count} additional sites)"
      end
      new(
        tool: "sweep",
        repo: f.repo,
        commit: f.commit,
        fingerprint: f.fingerprint,
        rule_id: f.rule_id,
        severity: sev,
        tier: f.migration_tier,
        verification_status: "UNVERIFIED",
        bug_class: "",
        state_root: f.state_root,
        file: f.witness_write.file,
        line: f.witness_write.line,
        method: f.witness_write.method,
        conflict_file: f.witness_conflict.file,
        conflict_line: f.witness_conflict.line,
        conflict_method: f.witness_conflict.method,
        message: msg,
        suggested_fix: f.suggested_fix,
        suppressed_sites_count: f.suppressed_sites_count,
        asymmetric_lock: !f.locks_on_write.empty? && f.locks_on_read.empty?,
        locks_on_write: f.locks_on_write,
        locks_on_read: f.locks_on_read,
        context_snippet: read_snippet(f.witness_write.file, f.witness_write.line, root_dir),
        recommended_action: recommend_for_rule(f.rule_id, "UNVERIFIED"),
      )
    end

    def self.from_verified(v : Verification::VerifiedFinding, root_dir : String? = nil) : UnifiedFinding
      f = v.finding
      sev = case v.verification_status
            when "PROVEN_BUG"   then "error"
            when "REFUTED_SAFE" then "note"
            else                     "warning"
            end
      new(
        tool: "verify-bugs",
        repo: f.repo,
        commit: f.commit,
        fingerprint: f.fingerprint,
        rule_id: f.rule_id,
        severity: sev,
        tier: f.migration_tier,
        verification_status: v.verification_status,
        bug_class: v.bug_class,
        state_root: f.state_root,
        file: f.witness_write.file,
        line: f.witness_write.line,
        method: f.witness_write.method,
        conflict_file: f.witness_conflict.file,
        conflict_line: f.witness_conflict.line,
        conflict_method: f.witness_conflict.method,
        message: v.summary,
        suggested_fix: f.suggested_fix,
        suppressed_sites_count: f.suppressed_sites_count,
        asymmetric_lock: !f.locks_on_write.empty? && f.locks_on_read.empty?,
        locks_on_write: f.locks_on_write,
        locks_on_read: f.locks_on_read,
        trace: v.trace,
        context_snippet: read_snippet(f.witness_write.file, f.witness_write.line, root_dir),
        recommended_action: recommend_for_rule(f.rule_id, v.verification_status),
      )
    end

    def self.from_bug(b : Analysis::BugFinding, root_dir : String? = nil) : UnifiedFinding
      sev = b.severity == "high" ? "error" : "warning"
      new(
        tool: "bug-hunt",
        repo: b.repo,
        commit: b.commit,
        fingerprint: b.fingerprint,
        rule_id: b.rule_id,
        severity: sev,
        tier: b.category,
        verification_status: "STATIC_DETECTED",
        bug_class: b.category,
        state_root: b.state_root,
        file: b.file,
        line: b.line,
        method: b.method,
        message: b.message,
        suggested_fix: b.suggested_fix,
        suppressed_sites_count: b.suppressed_sites_count,
        context_snippet: read_snippet(b.file, b.line, root_dir),
        recommended_action: "fix",
      )
    end

    def self.from_coverage_gaps(cov : Verification::FormalCoverageSummary, root_dir : String? = nil) : Array(UnifiedFinding)
      cov.gaps.map do |g|
        rel_file = normalize_path(g.file, root_dir)
        fp = Digest::SHA256.hexdigest("VC|#{g.vc_id}")
        method_name = g.fn_id.split('#').last.split('.').last
        col_val = g.column > 0 ? g.column : nil
        loc_str = col_val ? "#{rel_file}:#{g.line}:#{col_val}" : "#{rel_file}:#{g.line}"
        lean_loc = "#{g.lean_file}:#{g.lean_line}"

        case g.kind
        when "opaque_abstraction"
          new(
            tool: "auto-verify",
            repo: cov.repo,
            commit: cov.commit,
            fingerprint: fp,
            rule_id: "VC_#{g.op.upcase}",
            severity: "warning",
            tier: "FormalVC",
            verification_status: "NEEDS_TRIAGE",
            bug_class: "LEAN_OPAQUE_VC",
            state_root: g.fn_id,
            file: rel_file,
            line: g.line,
            column: col_val,
            location: loc_str,
            method: method_name,
            message: "Opaque Lean abstraction for `#{g.op}` in `#{g.fn_id}` could not be automatically discharged (manual nil/tag check needed).",
            suggested_fix: vc_fix_hint(g.op),
            counterexample: g.counterexample,
            vc_id: g.vc_id,
            lean_location: lean_loc,
            context_snippet: read_snippet(rel_file, g.line, root_dir),
            recommended_action: "triage",
          )
        when "tool_error"
          first_err = g.message.lines.first?.try(&.strip) || "Lean verification error"
          new(
            tool: "auto-verify",
            repo: cov.repo,
            commit: cov.commit,
            fingerprint: fp,
            rule_id: "VC_TOOL_ERROR",
            severity: "note",
            tier: "FormalVC",
            verification_status: "NEEDS_TRIAGE",
            bug_class: "VC_TOOL_ERROR",
            state_root: g.fn_id,
            file: rel_file,
            line: g.line,
            column: col_val,
            location: loc_str,
            method: method_name,
            message: "Lean tool error while checking `#{g.op}` in `#{g.fn_id}`: #{first_err}",
            suggested_fix: "Inspect the emitted Lean VC file (`#{g.lean_file}:#{g.lean_line}`) — this is a verifier lowering/tool error, not a proven target bug.",
            counterexample: nil,
            vc_id: g.vc_id,
            lean_location: lean_loc,
            context_snippet: read_snippet(rel_file, g.line, root_dir),
            recommended_action: "report_tool_bug",
          )
        else
          ce_suffix = g.counterexample ? " Counterexample: #{g.counterexample}" : ""
          new(
            tool: "auto-verify",
            repo: cov.repo,
            commit: cov.commit,
            fingerprint: fp,
            rule_id: "VC_#{g.op.upcase}",
            severity: "error",
            tier: "FormalVC",
            verification_status: "PROVEN_BUG",
            bug_class: "LEAN_COUNTEREXAMPLE",
            state_root: g.fn_id,
            file: rel_file,
            line: g.line,
            column: col_val,
            location: loc_str,
            method: method_name,
            message: "Lean 4 `bv_decide` refuted panic-freedom VC for `#{g.op}` in `#{g.fn_id}`.#{ce_suffix}",
            suggested_fix: vc_fix_hint(g.op),
            counterexample: g.counterexample,
            vc_id: g.vc_id,
            lean_location: lean_loc,
            context_snippet: read_snippet(rel_file, g.line, root_dir),
            recommended_action: "fix",
          )
        end
      end
    end

    def self.recommend_for_rule(rule_id : String, status : String) : String
      return "suppress" if status == "REFUTED_SAFE"
      return "annotate" if rule_id == "MT007"
      return "fix" if status == "PROVEN_BUG"
      return "write_lean_theorem" if rule_id == "MT006" && status == "NEEDS_TRIAGE"
      "fix"
    end

    def self.vc_fix_hint(op : String) : String
      case op
      when "FloorDiv", "TruncDiv", "FloorMod", "TruncMod"
        "Add a dominating non-zero guard (e.g., `return if denom == 0`) before dividing."
      when "IntCastChecked"
        "Validate the integer range (e.g., `return if x < 0 || x > Target::MAX`) before narrowing."
      when "SliceIndexChecked", "ArrayIndexSignedChecked"
        "Verify index bounds (`0 <= i && i < len`) before indexing."
      when "NotNilChecked"
        "Replace `.not_nil!` with a dominating nil check (`if val = expr`)."
      when "UnionDowncastChecked"
        "Verify the runtime union branch with `if val.is_a?(TargetType)` or `case val` before downcasting."
      else
        "Guard operand bounds or use explicit overflow-safe logic."
      end
    end

    def self.normalize_path(path : String, root_dir : String?) : String
      if rd = root_dir
        prefix = rd.ends_with?('/') ? rd : "#{rd}/"
        return path[prefix.size..] if path.starts_with?(prefix)
      end
      path
    end

    def self.read_snippet(file : String, line : Int32, root_dir : String? = nil, radius : Int32 = 2) : String?
      return nil if file.empty? || line <= 0
      candidate = if file.starts_with?('/')
                    file
                  elsif rd = root_dir
                    File.join(rd, file)
                  else
                    file
                  end
      return nil unless File.exists?(candidate) && File.file?(candidate)
      lines = File.read_lines(candidate)
      return nil if lines.empty?
      lo = {line - radius - 1, 0}.max
      hi = {line + radius - 1, lines.size - 1}.min
      String.build do |io|
        (lo..hi).each do |idx|
          marker = (idx + 1 == line) ? ">" : " "
          io << "#{marker} #{(idx + 1).to_s.rjust(4)} | #{lines[idx]}\n"
        end
      end.rstrip
    rescue
      nil
    end
  end
end
