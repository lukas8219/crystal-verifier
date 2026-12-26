require "html"
require "json"
require "./unified_finding"
require "../verification/auto_formal_verifier"

module CrystalVerifier::Reporting
  # Unified human-friendly (SARIF 2.1.0, Markdown, self-contained HTML dashboard)
  # and AI-agent-friendly (`agent-json`) report formatters.
  module Formatters
    def self.to_sarif(findings : Array(UnifiedFinding), tool_version : String = "0.1.0") : String
      rules_map = {} of String => Hash(String, JSON::Any)
      results = [] of Hash(String, JSON::Any)

      findings.each do |f|
        rules_map[f.rule_id] ||= {
          "id"                   => JSON::Any.new(f.rule_id),
          "name"                 => JSON::Any.new(f.tier.empty? ? f.rule_id : f.tier),
          "shortDescription"     => JSON::Any.new({"text" => JSON::Any.new("#{f.rule_id} (#{f.tool})")}),
          "help"                 => JSON::Any.new({"text" => JSON::Any.new(f.suggested_fix)}),
          "defaultConfiguration" => JSON::Any.new({"level" => JSON::Any.new(f.severity)}),
        }

        loc = {
          "physicalLocation" => JSON::Any.new({
            "artifactLocation" => JSON::Any.new({"uri" => JSON::Any.new(f.file)}),
            "region"           => JSON::Any.new({"startLine" => JSON::Any.new({f.line, 1}.max.to_i64)}),
          }),
        }

        result = {
          "ruleId"              => JSON::Any.new(f.rule_id),
          "level"               => JSON::Any.new(f.severity),
          "message"             => JSON::Any.new({"text" => JSON::Any.new("#{f.message}\nSuggested fix: #{f.suggested_fix}")}),
          "locations"           => JSON::Any.new([JSON::Any.new(loc)]),
          "partialFingerprints" => JSON::Any.new({
            "teinaguard/v1" => JSON::Any.new(f.fingerprint),
          }),
          "properties" => JSON::Any.new({
            "tool"                => JSON::Any.new(f.tool),
            "tier"                => JSON::Any.new(f.tier),
            "verification_status" => JSON::Any.new(f.verification_status),
            "bug_class"           => JSON::Any.new(f.bug_class),
            "state_root"          => JSON::Any.new(f.state_root),
            "recommended_action"  => JSON::Any.new(f.recommended_action),
            "counterexample"      => f.counterexample ? JSON::Any.new(f.counterexample.not_nil!) : JSON::Any.new(nil),
            "trace_length"        => JSON::Any.new(f.trace.size.to_i64),
          }),
        }

        if (cf = f.conflict_file) && (cl = f.conflict_line) && !cf.empty?
          rel = {
            "id"               => JSON::Any.new(1_i64),
            "message"          => JSON::Any.new({"text" => JSON::Any.new("Conflicting access in `#{f.conflict_method || "unknown"}`")}),
            "physicalLocation" => JSON::Any.new({
              "artifactLocation" => JSON::Any.new({"uri" => JSON::Any.new(cf)}),
              "region"           => JSON::Any.new({"startLine" => JSON::Any.new({cl, 1}.max.to_i64)}),
            }),
          }
          result["relatedLocations"] = JSON::Any.new([JSON::Any.new(rel)])
        end

        results << result
      end

      rules_arr = rules_map.keys.sort.map { |k| JSON::Any.new(rules_map[k]) }
      results_arr = results.map { |r| JSON::Any.new(r) }

      sarif = {
        "$schema" => JSON::Any.new("https://json.schemastore.org/sarif-2.1.0.json"),
        "version" => JSON::Any.new("2.1.0"),
        "runs"    => JSON::Any.new([
          JSON::Any.new({
            "tool" => JSON::Any.new({
              "driver" => JSON::Any.new({
                "name"           => JSON::Any.new("Teinaguard"),
                "version"        => JSON::Any.new(tool_version),
                "informationUri" => JSON::Any.new("https://github.com/lukas8219/crystal-verifier"),
                "rules"          => JSON::Any.new(rules_arr),
              }),
            }),
            "results" => JSON::Any.new(results_arr),
          }),
        ]),
      }
      JSON::Any.new(sarif).to_pretty_json + "\n"
    end

    def self.to_markdown(
      findings : Array(UnifiedFinding),
      coverage : Verification::FormalCoverageSummary? = nil,
      title : String = "Teinaguard Audit Report",
    ) : String
      by_tool = Hash(String, Int32).new(0)
      by_status = Hash(String, Int32).new(0)
      findings.each do |f|
        by_tool[f.tool] += 1
        by_status[f.verification_status] += 1
      end

      String.build do |io|
        io << "# #{title}\n\n"
        io << "## Summary\n\n"
        io << "- Total findings: **#{findings.size}**\n"
        unless by_tool.empty?
          io << "- By tool: " << by_tool.to_a.sort_by(&.[0]).map { |k, v| "`#{k}=#{v}`" }.join(", ") << "\n"
        end
        unless by_status.empty?
          io << "- By verification status: " << by_status.to_a.sort_by(&.[0]).map { |k, v| "`#{k}=#{v}`" }.join(", ") << "\n"
        end
        io << "\n"

        if cov = coverage
          io << "## Formal Verification Coverage Matrix (Zero Manual Lean)\n\n"
          io << "| Category | Functions | Notes |\n"
          io << "|---|---:|---|\n"
          io << "| `auto_pure_lean` | #{cov.auto_pure_lean} | emitted=#{cov.pure_lean_emitted_count}, kernel_ok=#{cov.pure_lean_kernel_ok} |\n"
          io << "| `auto_vc_discharged` | #{cov.auto_vc_discharged} | path-sensitive VCs discharged by `crystal_vc` |\n"
          io << "| `auto_vc_failed` | #{cov.auto_vc_failed} | refuted with Lean 4 `bv_decide` counterexamples |\n"
          io << "| `auto_monitor_invariant` | #{cov.auto_monitor_invariant} | `@[GuardedBy]`/`@[Invariant]` monitor obligations |\n"
          io << "| `needs_manual_lean` | #{cov.needs_manual_lean} | stateful/FFI/unsafe-ptr/protocol logic |\n"
          io << "| **Auto-covered ratio** | **#{cov.auto_coverage_pct.round(1)}%** | #{cov.auto_covered_count}/#{cov.total_selected_fns} selected functions |\n\n"
        end

        if findings.empty?
          io << "_No findings reported._\n"
        else
          io << "## Findings\n\n"
          io << "| Tool | Rule | Status | Location | State Root | Action |\n"
          io << "|---|---|---|---|---|---|\n"
          findings.first(50).each do |f|
            io << "| `#{f.tool}` | `#{f.rule_id}` | `#{f.verification_status}` | `#{f.file}:#{f.line}` | `#{f.state_root}` | `#{f.recommended_action}` |\n"
          end
          if findings.size > 50
            io << "\n_Showing first 50 of #{findings.size} findings. See JSON/SARIF/HTML output for full details._\n"
          end

          top_proven = findings.select { |f| f.verification_status == "PROVEN_BUG" || !f.counterexample.nil? || !f.trace.empty? }.first(15)
          unless top_proven.empty?
            io << "\n## Top Proven Bugs & Counterexamples\n\n"
            top_proven.each do |f|
              io << "### [#{f.rule_id}] `#{f.state_root}` (`#{f.file}:#{f.line}`)\n\n"
              io << "- **Status:** `#{f.verification_status}`"
              io << " (`#{f.bug_class}`)" unless f.bug_class.empty?
              io << "\n"
              io << "- **Message:** #{f.message}\n"
              if ce = f.counterexample
                io << "- **Lean `bv_decide` counterexample:** `#{ce}`\n"
              end
              unless f.trace.empty?
                io << "- **Interleaving trace (#{f.trace.size} steps):**\n"
                f.trace.first(8).each_with_index do |ev, idx|
                  io << "  #{idx + 1}. `[F#{ev.fiber}]` `#{ev.op}(#{ev.target})` @ `#{ev.location}` — #{ev.detail}\n"
                end
              end
              io << "- **Suggested fix:** #{f.suggested_fix}\n\n"
            end
          end
        end
      end
    end

    def self.to_agent_json(
      findings : Array(UnifiedFinding),
      coverage : Verification::FormalCoverageSummary? = nil,
      repo : String = "",
      commit : String = "",
    ) : String
      by_tool = Hash(String, Int32).new(0)
      by_action = Hash(String, Int32).new(0)
      proven_count = 0
      findings.each do |f|
        by_tool[f.tool] += 1
        by_action[f.recommended_action] += 1
        proven_count += 1 if f.verification_status == "PROVEN_BUG"
      end

      next_steps = [] of String
      next_steps << "Fix #{proven_count} PROVEN_BUG finding(s) first (interleaving traces or Lean counterexamples attached)." if proven_count > 0
      if (cnt = by_action["annotate"]? || 0) > 0
        next_steps << "Add `@[GuardedBy]` annotations for #{cnt} monitor finding(s)."
      end
      if (cnt = by_action["write_lean_theorem"]? || 0) > 0
        next_steps << "Review #{cnt} complex finding(s) recommended for targeted manual Lean theorems."
      end
      if (cnt = by_action["suppress"]? || 0) > 0
        next_steps << "Record feedback verdicts for #{cnt} REFUTED_SAFE finding(s) via `crystal-verifier feedback record`."
      end

      payload = {
        "schema_version" => JSON::Any.new("1.0"),
        "repo"           => JSON::Any.new(repo),
        "commit"         => JSON::Any.new(commit),
        "summary"        => JSON::Any.new({
          "total_findings" => JSON::Any.new(findings.size.to_i64),
          "proven_bugs"    => JSON::Any.new(proven_count.to_i64),
          "by_tool"        => JSON::Any.new(by_tool.transform_values { |v| JSON::Any.new(v.to_i64) }),
          "by_action"      => JSON::Any.new(by_action.transform_values { |v| JSON::Any.new(v.to_i64) }),
        }),
        "coverage"   => coverage ? JSON.parse(coverage.to_json) : JSON::Any.new(nil),
        "findings"   => JSON.parse(findings.to_json),
        "next_steps" => JSON::Any.new(next_steps.map { |s| JSON::Any.new(s) }),
      }
      JSON::Any.new(payload).to_pretty_json + "\n"
    end

    def self.to_html(
      findings : Array(UnifiedFinding),
      coverage : Verification::FormalCoverageSummary? = nil,
      title : String = "Teinaguard Review Dashboard",
    ) : String
      esc_title = HTML.escape(title)
      tools = findings.map(&.tool).uniq.sort
      statuses = findings.map(&.verification_status).uniq.sort
      proven_count = findings.count { |f| f.verification_status == "PROVEN_BUG" }
      err_count = findings.count { |f| f.severity == "error" }

      rows_html = String.build do |io|
        findings.each do |f|
          trace_html = if f.trace.empty?
                         ""
                       else
                         items = f.trace.map_with_index do |ev, idx|
                           note = ev.state_note.empty? ? "" : " <span class=\"muted\">[#{HTML.escape(ev.state_note)}]</span>"
                           "<li><code>[F#{ev.fiber}]</code> <strong>#{HTML.escape(ev.op)}</strong>(#{HTML.escape(ev.target)}) @ <code>#{HTML.escape(ev.location)}</code> — #{HTML.escape(ev.detail)}#{note}</li>"
                         end.join("\n")
                         "<div class=\"block\"><h4>Interleaving Trace</h4><ol>#{items}</ol></div>"
                       end

          ce_html = if ce = f.counterexample
                      "<div class=\"block\"><h4>Lean 4 <code>bv_decide</code> Counterexample</h4><pre class=\"code\">#{HTML.escape(ce)}</pre></div>"
                    else
                      ""
                    end

          snip_html = if sn = f.context_snippet
                        "<div class=\"block\"><h4>Source Context</h4><pre class=\"code\">#{HTML.escape(sn)}</pre></div>"
                      else
                        ""
                      end

          conflict_html = if (cf = f.conflict_file) && (cl = f.conflict_line) && !cf.empty?
                            "<p><strong>Conflict site:</strong> <code>#{HTML.escape(cf)}:#{cl}</code> (#{HTML.escape(f.conflict_method || "")})</p>"
                          else
                            ""
                          end

          fb_cmd = "crystal-verifier feedback record --store .teinaguard-feedback.json --fp #{HTML.escape(f.fingerprint)} --rule #{HTML.escape(f.rule_id)} --root #{HTML.escape(f.state_root)} --verdict fp_alias --actor human"

          io << <<-HTML
            <details class="card sev-#{HTML.escape(f.severity)}" data-tool="#{HTML.escape(f.tool)}" data-status="#{HTML.escape(f.verification_status)}" data-rule="#{HTML.escape(f.rule_id)}" data-search="#{HTML.escape((f.rule_id + " " + f.state_root + " " + f.file + " " + f.message).downcase)}">
              <summary>
                <span class="badge tool">#{HTML.escape(f.tool)}</span>
                <span class="badge rule">#{HTML.escape(f.rule_id)}</span>
                <span class="badge status-#{HTML.escape(f.verification_status.downcase)}">#{HTML.escape(f.verification_status)}</span>
                <span class="root">#{HTML.escape(f.state_root)}</span>
                <span class="loc">#{HTML.escape(f.file)}:#{f.line}</span>
                <span class="action">#{HTML.escape(f.recommended_action)}</span>
              </summary>
              <div class="details-body">
                <p>#{HTML.escape(f.message)}</p>
                #{conflict_html}
                <p><strong>Suggested fix:</strong> #{HTML.escape(f.suggested_fix)}</p>
                #{ce_html}
                #{trace_html}
                #{snip_html}
                <div class="block">
                  <h4>Record Feedback (Human / Agent)</h4>
                  <pre class="code">#{fb_cmd}</pre>
                </div>
              </div>
            </details>
          HTML
        end
      end

      cov_html = if cov = coverage
                   <<-HTML
                   <section class="coverage">
                     <h2>Formal Verification Coverage (Zero Manual Lean)</h2>
                     <div class="stats">
                       <div class="stat"><div class="num">#{cov.auto_coverage_pct.round(1)}%</div><div class="lbl">Auto-Covered</div></div>
                       <div class="stat"><div class="num">#{cov.auto_pure_lean}</div><div class="lbl">Pure Lean (ok=#{cov.pure_lean_kernel_ok})</div></div>
                       <div class="stat"><div class="num">#{cov.auto_vc_discharged}</div><div class="lbl">VC Discharged</div></div>
                       <div class="stat"><div class="num">#{cov.auto_vc_failed}</div><div class="lbl">VC Failed</div></div>
                       <div class="stat"><div class="num">#{cov.needs_manual_lean}</div><div class="lbl">Needs Manual Lean</div></div>
                     </div>
                   </section>
                   HTML
                 else
                   ""
                 end

      tool_opts = tools.map { |t| %(<option value="#{HTML.escape(t)}">#{HTML.escape(t)}</option>) }.join
      status_opts = statuses.map { |s| %(<option value="#{HTML.escape(s)}">#{HTML.escape(s)}</option>) }.join

      <<-HTML
      <!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>#{esc_title}</title>
        <style>
          :root { color-scheme: dark; --bg:#0d1117; --card:#161b22; --border:#30363d; --text:#e6edf3; --muted:#8b949e; --err:#f85149; --warn:#d29922; --ok:#3fb950; --accent:#58a6ff; }
          body { font-family: system-ui, -apple-system, sans-serif; background: var(--bg); color: var(--text); margin: 0; padding: 24px; }
          h1 { margin: 0 0 8px 0; font-size: 24px; }
          h2 { font-size: 16px; color: var(--accent); margin: 16px 0 8px 0; }
          h4 { margin: 8px 0 4px 0; font-size: 13px; color: var(--muted); }
          .stats { display: flex; flex-wrap: wrap; gap: 12px; margin: 16px 0; }
          .stat { background: var(--card); border: 1px solid var(--border); border-radius: 8px; padding: 12px 16px; min-width: 120px; }
          .stat .num { font-size: 22px; font-weight: 700; }
          .stat .lbl { font-size: 12px; color: var(--muted); }
          .filters { display: flex; flex-wrap: wrap; gap: 8px; margin: 16px 0; }
          input, select { background: var(--card); color: var(--text); border: 1px solid var(--border); border-radius: 6px; padding: 8px 10px; font-size: 13px; }
          input { flex: 1; min-width: 220px; }
          .card { background: var(--card); border: 1px solid var(--border); border-left: 4px solid var(--border); border-radius: 8px; margin-bottom: 10px; }
          .card.sev-error { border-left-color: var(--err); }
          .card.sev-warning { border-left-color: var(--warn); }
          .card.sev-note { border-left-color: var(--ok); }
          summary { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; padding: 10px 14px; cursor: pointer; list-style: none; }
          summary::-webkit-details-marker { display: none; }
          .badge { font-size: 11px; padding: 2px 7px; border-radius: 999px; border: 1px solid var(--border); background: #21262d; }
          .badge.tool { color: var(--accent); }
          .badge.status-proven_bug { color: var(--err); border-color: var(--err); }
          .badge.status-refuted_safe { color: var(--ok); border-color: var(--ok); }
          .root { font-family: ui-monospace, monospace; font-weight: 600; font-size: 13px; }
          .loc { font-family: ui-monospace, monospace; font-size: 12px; color: var(--muted); margin-left: auto; }
          .action { font-size: 11px; color: var(--muted); border: 1px dashed var(--border); border-radius: 4px; padding: 1px 6px; }
          .details-body { border-top: 1px solid var(--border); padding: 12px 16px; font-size: 13px; }
          .code { background: #010409; border: 1px solid var(--border); border-radius: 6px; padding: 8px 10px; overflow-x: auto; font-size: 12px; }
          .muted { color: var(--muted); }
          .hidden { display: none; }
        </style>
      </head>
      <body>
        <h1>#{esc_title}</h1>
        <div class="stats">
          <div class="stat"><div class="num">#{findings.size}</div><div class="lbl">Total Findings</div></div>
          <div class="stat"><div class="num">#{proven_count}</div><div class="lbl">PROVEN_BUG</div></div>
          <div class="stat"><div class="num">#{err_count}</div><div class="lbl">Errors</div></div>
          <div class="stat"><div class="num" id="visible-count">#{findings.size}</div><div class="lbl">Visible</div></div>
        </div>
        #{cov_html}
        <div class="filters">
          <input id="q" type="search" placeholder="Filter by rule, state root, file, or message..." />
          <select id="toolFilter"><option value="">All tools</option>#{tool_opts}</select>
          <select id="statusFilter"><option value="">All statuses</option>#{status_opts}</select>
        </div>
        <main id="list">
          #{findings.empty? ? %(<p class="muted">No findings reported.</p>) : rows_html}
        </main>
        <script>
          (function () {
            const q = document.getElementById('q');
            const tf = document.getElementById('toolFilter');
            const sf = document.getElementById('statusFilter');
            const vc = document.getElementById('visible-count');
            const cards = Array.from(document.querySelectorAll('#list .card'));
            function apply() {
              const needle = (q.value || '').trim().toLowerCase();
              const t = tf.value;
              const s = sf.value;
              let shown = 0;
              for (const c of cards) {
                const ok = (!t || c.dataset.tool === t) &&
                           (!s || c.dataset.status === s) &&
                           (!needle || (c.dataset.search || '').includes(needle));
                c.classList.toggle('hidden', !ok);
                if (ok) shown++;
              }
              vc.textContent = String(shown);
            }
            q.addEventListener('input', apply);
            tf.addEventListener('change', apply);
            sf.addEventListener('change', apply);
          })();
        </script>
      </body>
      </html>
      HTML
    end
  end
end
