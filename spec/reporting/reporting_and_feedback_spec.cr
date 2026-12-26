require "../spec_helper"
require "file_utils"
require "json"
require "../../src/reporting/unified_finding"
require "../../src/reporting/formatters"
require "../../src/lifecycle/feedback_store"

private def sample_findings : Array(CrystalVerifier::Reporting::UnifiedFinding)
  [
    CrystalVerifier::Reporting::UnifiedFinding.new(
      tool: "verify-bugs",
      repo: "demo/repo",
      commit: "abc123",
      fingerprint: "fp_proven_1",
      rule_id: "MT001",
      severity: "error",
      tier: "Tier1_ParallelBreakage",
      verification_status: "PROVEN_BUG",
      bug_class: "PROVEN_LOST_UPDATE",
      state_root: "Store#<script>@count</script>",
      file: "src/store.cr",
      line: 12,
      method: "inc",
      conflict_file: "src/store.cr",
      conflict_line: 20,
      conflict_method: "dec",
      message: "Lost update with <b>unsafe</b> HTML",
      suggested_fix: "Use `Atomic(Int32)` for lock-free single-word atomic updates.",
      trace: [
        CrystalVerifier::Verification::TraceEvent.new(1, 0, "read", "@count", "src/store.cr:12", "read ver=0", "stale"),
        CrystalVerifier::Verification::TraceEvent.new(2, 0, "write", "@count", "src/store.cr:20", "write ver=1", "clobber"),
      ],
      recommended_action: "fix",
    ),
    CrystalVerifier::Reporting::UnifiedFinding.new(
      tool: "auto-verify",
      repo: "demo/repo",
      commit: "abc123",
      fingerprint: "fp_vc_1",
      rule_id: "VC_FLOORDIV",
      severity: "error",
      tier: "FormalVC",
      verification_status: "PROVEN_BUG",
      bug_class: "LEAN_COUNTEREXAMPLE",
      state_root: "Math.unsafe_div",
      file: "src/math.cr",
      line: 5,
      method: "unsafe_div",
      message: "Division by zero possible",
      suggested_fix: "Guard with `return if b == 0`.",
      counterexample: "a = 0#32, b = 0#32",
      recommended_action: "fix",
    ),
  ]
end

describe "Reporting Formatters & FeedbackStore" do
  it "emits valid SARIF 2.1.0 with rules, locations, relatedLocations, and partialFingerprints" do
    raw = CrystalVerifier::Reporting::Formatters.to_sarif(sample_findings)
    sarif = JSON.parse(raw)
    sarif["version"].as_s.should eq("2.1.0")
    sarif["$schema"].as_s.should contain("sarif-2.1.0")
    run = sarif["runs"][0]
    run["tool"]["driver"]["name"].as_s.should eq("Teinaguard")
    run["tool"]["driver"]["rules"].as_a.size.should eq(2)
    res0 = run["results"][0]
    res0["ruleId"].as_s.should eq("MT001")
    res0["partialFingerprints"]["teinaguard/v1"].as_s.should eq("fp_proven_1")
    res0["relatedLocations"].as_a.size.should eq(1)
  end

  it "escapes untrusted HTML inside self-contained HTML review dashboard" do
    html = CrystalVerifier::Reporting::Formatters.to_html(sample_findings, title: "Demo <Report>")
    html.should contain("<!doctype html>")
    html.should contain("Demo &lt;Report&gt;")
    html.should_not contain("<script>@count</script>")
    html.should contain("&lt;script&gt;@count&lt;/script&gt;")
    html.should_not contain("<b>unsafe</b>")
    html.should contain("a = 0#32, b = 0#32")
    html.should contain("crystal-verifier feedback record")
  end

  it "renders Markdown and agent-json summaries with next steps" do
    md = CrystalVerifier::Reporting::Formatters.to_markdown(sample_findings, title: "Daily Audit")
    md.should contain("# Daily Audit")
    md.should contain("Top Proven Bugs & Counterexamples")
    md.should contain("a = 0#32, b = 0#32")

    aj_raw = CrystalVerifier::Reporting::Formatters.to_agent_json(sample_findings, repo: "demo/repo", commit: "abc123")
    aj = JSON.parse(aj_raw)
    aj["schema_version"].as_s.should eq("1.0")
    aj["summary"]["total_findings"].as_i.should eq(2)
    aj["summary"]["proven_bugs"].as_i.should eq(2)
    aj["next_steps"].as_a.should_not be_empty
  end

  it "persists triage feedback verdicts, suppresses FPs, and emits learned improvements" do
    dir = File.tempname("cv_fb_")
    FileUtils.mkdir_p(dir)
    store_path = File.join(dir, ".teinaguard-feedback.json")
    begin
      store = CrystalVerifier::Lifecycle::FeedbackStore.load(store_path)
      store.record("fp_1", "tp", rule_id: "MT001", state_root: "S#@a", actor: "human")
      store.record("fp_2", "fp_boot", rule_id: "MT001", state_root: "Cfg#@x", actor: "agent", note: "startup only")
      store.record("fp_3", "fp_wrapper", rule_id: "MT002", state_root: "R#@m", actor: "human")
      store.save

      reloaded = CrystalVerifier::Lifecycle::FeedbackStore.load(store_path)
      reloaded.suppressed?("fp_1").should be_false
      reloaded.suppressed?("fp_2").should be_true
      reloaded.suppressed?("fp_3").should be_true

      st = reloaded.stats
      st.total_entries.should eq(3)
      st.tp_count.should eq(1)
      st.fp_count.should eq(2)
      st.top_fp_buckets.should_not be_empty
      st.learned_tool_improvements.any?(&.includes?("PreConcurrencyBoot")).should be_true
      st.learned_tool_improvements.any?(&.includes?("wrapper")).should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "runs scripts/daily_ci_audit.sh end-to-end on a temp fixture" do
    bin = File.expand_path("bin/crystal-verifier", Dir.current)
    next unless File::Info.executable?(bin)

    dir = File.tempname("cv_daily_")
    out_dir = File.join(dir, "reports")
    FileUtils.mkdir_p(dir)
    ep = File.join(dir, "app.cr")
    File.write(ep, <<-CR
      def unsafe_div(a : Int32, b : Int32) : Int32
        a // b
      end
      puts unsafe_div(10, 2)
      CR
    )
    begin
      script = File.expand_path("scripts/daily_ci_audit.sh", Dir.current)
      status = Process.run("bash", [script, "--out-dir", out_dir, "--repo", "demo", "--no-lean", "--library-mode", ep])
      status.success?.should be_true
      ["report.sarif", "report.md", "report.html", "agent.json", "agent_digest.json", "agent_digest.md", "auto_verify.json"].each do |fname|
        full = File.join(out_dir, fname)
        File.exists?(full).should be_true
        File.size(full).should be > 0
      end
      sarif = JSON.parse(File.read(File.join(out_dir, "report.sarif")))
      sarif["version"].as_s.should eq("2.1.0")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
