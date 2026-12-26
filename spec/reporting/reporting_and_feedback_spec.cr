require "../spec_helper"
require "file_utils"
require "json"
require "../../src/reporting/unified_finding"
require "../../src/reporting/formatters"
require "../../src/lifecycle/feedback_store"
require "../../src/cli"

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

  it "P13: populates location, preserves per-VC lines, maps tool/opaque gaps to NEEDS_TRIAGE, supports fp_vc, --help, and signal-density digest ranking" do
    sp = CIR::Span.new("src/q.cr", 10, 1)
    gaps = [
      CrystalVerifier::Backend::VCGen::GapEntry.new("vc_q_0", "Q#cfg", "AddChecked", "src/q.cr", 704, 1, "AutoVCs.lean", 10, 1, "ce", "a = 1#32", kind: "counterexample"),
      CrystalVerifier::Backend::VCGen::GapEntry.new("vc_q_1", "Q#cfg", "AddChecked", "src/q.cr", 726, 1, "AutoVCs.lean", 20, 1, "ce", "a = 2#32", kind: "counterexample"),
      CrystalVerifier::Backend::VCGen::GapEntry.new("vc_q_2", "Q#cfg", "NotNilChecked", "src/q.cr", 730, 1, "AutoVCs.lean", 30, 1, "opt_val.isSome", "opt_val.isSome = false", kind: "opaque_abstraction"),
      CrystalVerifier::Backend::VCGen::GapEntry.new("vc_q_3", "Q#cfg", "SubChecked", "src/q.cr", 740, 1, "AutoVCs.lean", 40, 1, "unexpected token 'from'", nil, kind: "tool_error"),
    ]
    cov = CrystalVerifier::Verification::FormalCoverageSummary.new(
      repo: "demo/repo",
      commit: "abc",
      total_selected_fns: 1,
      auto_pure_lean: 0,
      auto_vc_discharged: 0,
      auto_vc_failed: 1,
      auto_monitor_invariant: 0,
      needs_manual_lean: 0,
      pure_lean_emitted_count: 0,
      pure_lean_kernel_checked: false,
      pure_lean_kernel_ok: false,
      vcs_total: 4,
      vcs_discharged: 0,
      vcs_failed: 4,
      vc_lean_kernel_checked: true,
      gaps: gaps,
      functions: [] of CrystalVerifier::Verification::FormalFunctionStatus,
    )
    ufs = CrystalVerifier::Reporting::UnifiedFinding.from_coverage_gaps(cov)
    ufs.size.should eq(4)
    ufs[0].location.should eq("src/q.cr:704:1")
    ufs[1].location.should eq("src/q.cr:726:1")
    ufs[0].fingerprint.should_not eq(ufs[1].fingerprint)
    ufs[0].verification_status.should eq("PROVEN_BUG")
    ufs[2].verification_status.should eq("NEEDS_TRIAGE")
    ufs[2].bug_class.should eq("LEAN_OPAQUE_VC")
    ufs[3].verification_status.should eq("NEEDS_TRIAGE")
    ufs[3].rule_id.should eq("VC_TOOL_ERROR")

    # Help exits 0
    CrystalVerifier::CLI.run(["--help"]).should eq(0)
    CrystalVerifier::CLI.run(["feedback", "--help"]).should eq(0)

    dir = File.tempname("cv_p13_")
    FileUtils.mkdir_p(dir)
    begin
      # fp_vc verdict & tailored learned_tool_improvements
      fb_path = File.join(dir, "fb.json")
      store = CrystalVerifier::Lifecycle::FeedbackStore.load(fb_path)
      store.record("fp_vc_1", "fp_vc", rule_id: "VC_ADDCHECKED", state_root: "Q#cfg", actor: "agent")
      store.record("fp_b2_1", "fp_wrapper", rule_id: "BUG002", state_root: "X#q", actor: "agent")
      store.save
      reloaded = CrystalVerifier::Lifecycle::FeedbackStore.load(fb_path)
      reloaded.suppressed?("fp_vc_1").should be_true
      st = reloaded.stats
      st.learned_tool_improvements.any?(&.includes?("VCGen bitwidth")).should be_true
      st.learned_tool_improvements.any?(&.includes?("nil-guard")).should be_true

      # agent-digest excludes REFUTED_SAFE, truncates by --queue-limit, and ranks asymmetric lock above @_stats_ and NEEDS_TRIAGE
      mk_vf = ->(fp : String, root : String, status : String, bug_cls : String, w_locks : Array(String), r_locks : Array(String)) {
        cf = CrystalVerifier::Analysis::ClusteredFinding.new(
          repo: "demo",
          commit: "abc",
          fingerprint: fp,
          rule_id: "MT001",
          migration_tier: "Tier1_ParallelBreakage",
          state_root: root,
          context_mode: "Parallel",
          locks_on_write: w_locks,
          locks_on_read: r_locks,
          effects: ["SharedRead", "SharedMut"],
          witness_write: CrystalVerifier::Analysis::WitnessSite.new("a.cr", 1, "w"),
          witness_conflict: CrystalVerifier::Analysis::WitnessSite.new("a.cr", 2, "r"),
          suppressed_sites_count: 0,
          suggested_fix: "fix",
        )
        CrystalVerifier::Verification::VerifiedFinding.new(cf, status, bug_cls, "sum", 1, [] of CrystalVerifier::Verification::TraceEvent)
      }
      inputs_path = File.join(dir, "verified.jsonl")
      rows = [
        mk_vf.call("fp_safe", "S#@safe", "REFUTED_SAFE", "", ["@mu"], ["@mu"]),
        mk_vf.call("fp_stats", "S#@_stats_count", "PROVEN_BUG", "PROVEN_LOST_UPDATE", [] of String, [] of String),
        mk_vf.call("fp_triage", "S#@triage", "NEEDS_TRIAGE", "", [] of String, [] of String),
        mk_vf.call("fp_asym", "S#@size", "PROVEN_BUG", "PROVEN_CONCURRENT_DATA_RACE", ["@lock"], [] of String),
      ]
      File.write(inputs_path, rows.map(&.to_json).join("\n") + "\n")
      digest_path = File.join(dir, "digest.json")
      rc = CrystalVerifier::CLI.run(["agent-digest", "--store=#{fb_path}", "--inputs=#{inputs_path}", "--queue-limit=2", "-o", digest_path])
      rc.should eq(0)
      dg = JSON.parse(File.read(digest_path))
      dg["active_findings"].as_i.should eq(3)
      dg["refuted_safe_count"].as_i.should eq(1)
      dg["total_queue_items"].as_i.should eq(3)
      dg["queue_truncated"].as_bool.should be_true
      q = dg["priority_action_queue"].as_a
      q.size.should eq(2)
      q[0]["state_root"].as_s.should eq("S#@size")
      q[0]["asymmetric_lock"].as_bool.should be_true
      q[1]["state_root"].as_s.should eq("S#@_stats_count")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "P14: supports fp_move, clean CLI help/error exit, signal ranking, cross-tool dedup, enriched queue, and top-level fingerprint" do
    dir = File.tempname("cv_p14_rep_")
    FileUtils.mkdir_p(dir)
    begin
      fb_path = File.join(dir, "fb.json")
      store = CrystalVerifier::Lifecycle::FeedbackStore.load(fb_path)
      store.record("fp_m1", "fp_move", rule_id: "MT001", state_root: "Job#@jid", actor: "agent")
      store.save
      reloaded = CrystalVerifier::Lifecycle::FeedbackStore.load(fb_path)
      reloaded.suppressed?("fp_m1").should be_true
      reloaded.stats.fp_count.should eq(1)
      reloaded.stats.learned_tool_improvements.any?(&.includes?("linear moves")).should be_true

      CrystalVerifier::CLI.run(["agent-digest", "--help"]).should eq(0)
      CrystalVerifier::CLI.run(["feedback", "record", "--help"]).should eq(0)
      CrystalVerifier::CLI.run(["agent-digest", "--bogus-flag"]).should eq(1)

      cf = CrystalVerifier::Analysis::ClusteredFinding.new(
        repo: "demo",
        commit: "abc",
        fingerprint: "fp_mt1",
        rule_id: "MT001",
        migration_tier: "Tier1_ParallelBreakage",
        state_root: "S#@x",
        context_mode: "Parallel",
        locks_on_write: [] of String,
        locks_on_read: [] of String,
        effects: ["SharedRead", "SharedMut"],
        witness_write: CrystalVerifier::Analysis::WitnessSite.new("a.cr", 10, "w"),
        witness_conflict: CrystalVerifier::Analysis::WitnessSite.new("a.cr", 20, "r"),
        suppressed_sites_count: 3,
        suggested_fix: "fix",
      )
      vf = CrystalVerifier::Verification::VerifiedFinding.new(cf, "PROVEN_BUG", "PROVEN_CONCURRENT_DATA_RACE", "race", 2, [] of CrystalVerifier::Verification::TraceEvent)
      JSON.parse(vf.to_json)["fingerprint"].as_s.should eq("fp_mt1")

      inputs_path = File.join(dir, "in.jsonl")
      b1 = CrystalVerifier::Analysis::BugFinding.new("demo", "abc", "fp_b1_dup", "BUG001", "high", "DivByZero", "d", "src/a.cr", 42, "m", "div0", "guard")
      b2 = CrystalVerifier::Analysis::BugFinding.new("demo", "abc", "fp_b1_keep", "BUG001", "high", "DivByZero", "d2", "src/a.cr", 99, "m2", "div0", "guard")
      File.write(inputs_path, [vf.to_json, b1.to_json, b2.to_json].join("\n") + "\n")

      cov = CrystalVerifier::Verification::FormalCoverageSummary.new(
        repo: "demo",
        commit: "abc",
        total_selected_fns: 2,
        auto_pure_lean: 0,
        auto_vc_discharged: 0,
        auto_vc_failed: 2,
        auto_monitor_invariant: 0,
        needs_manual_lean: 0,
        pure_lean_emitted_count: 0,
        pure_lean_kernel_checked: false,
        pure_lean_kernel_ok: false,
        vcs_total: 2,
        vcs_discharged: 0,
        vcs_failed: 2,
        vc_lean_kernel_checked: true,
        gaps: [
          CrystalVerifier::Backend::VCGen::GapEntry.new("vc_mod", "A#m", "FloorMod", "src/a.cr", 42, 7, "AutoVCs.lean", 12, 1, "ce", "b = 0#32", kind: "counterexample"),
          CrystalVerifier::Backend::VCGen::GapEntry.new("vc_add", "A#k", "AddChecked", "src/a.cr", 50, 9, "AutoVCs.lean", 22, 1, "ce", "a = 0x7fffffff#32", kind: "counterexample"),
        ],
        functions: [] of CrystalVerifier::Verification::FormalFunctionStatus,
      )
      cov_path = File.join(dir, "cov.json")
      File.write(cov_path, cov.to_json)

      digest_path = File.join(dir, "digest.json")
      CrystalVerifier::CLI.run(["agent-digest", "--store=#{fb_path}", "--inputs=#{inputs_path}", "--coverage=#{cov_path}", "--queue-limit=10", "-o", digest_path]).should eq(0)
      dg = JSON.parse(File.read(digest_path))
      q = dg["priority_action_queue"].as_a
      # BUG001 at src/a.cr:42 deduplicated against VC_FLOORMOD at same line; remaining = 4 items
      q.size.should eq(4)
      q.map(&.["rule_id"].as_s).should eq(["MT001", "VC_FLOORMOD", "BUG001", "VC_ADDCHECKED"])
      q[0]["conflict_location"].as_s.should eq("a.cr:20")
      q[0]["conflict_method"].as_s.should eq("r")
      q[0]["suppressed_sites_count"].as_i.should eq(3)
      q[1]["location"].as_s.should eq("src/a.cr:42:7")
      q[1]["vc_id"].as_s.should eq("vc_mod")
      q[1]["lean_location"].as_s.should eq("AutoVCs.lean:12")
      q[1]["counterexample"].as_s.should eq("b = 0#32")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "P15: supports fp_other, clean ArgumentError exit, --quiet, rule_id backfill, discharged+suppressed dedup, lock fields, and blast-radius sort" do
    dir = File.tempname("cv_p15_rep_")
    FileUtils.mkdir_p(dir)
    begin
      fb_path = File.join(dir, "fb.json")
      CrystalVerifier::CLI.run(["feedback", "record", "--store=#{fb_path}", "--fp=fp_other_1", "--verdict=fp_other", "--quiet"]).should eq(0)
      CrystalVerifier::CLI.run(["feedback", "record", "--store=#{fb_path}", "--fp=fp_bad", "--verdict=not_a_real_verdict"]).should eq(1)

      # Omit --rule when recording suppression for VC_INTCASTCHECKED and verify rule_id backfill + no BUG003 resurrection.
      vc_cast_fp = Digest::SHA256.hexdigest("VC|vc_cast_suppressed")
      CrystalVerifier::CLI.run(["feedback", "record", "--store=#{fb_path}", "--fp=#{vc_cast_fp}", "--verdict=fp_vc", "--quiet"]).should eq(0)

      mk_vf = ->(fp : String, root : String, sup : Int32, file : String, w_locks : Array(String), r_locks : Array(String)) {
        cf = CrystalVerifier::Analysis::ClusteredFinding.new(
          repo: "demo",
          commit: "abc",
          fingerprint: fp,
          rule_id: "MT001",
          migration_tier: "Tier1_ParallelBreakage",
          state_root: root,
          context_mode: "Parallel",
          locks_on_write: w_locks,
          locks_on_read: r_locks,
          effects: ["SharedRead", "SharedMut"],
          witness_write: CrystalVerifier::Analysis::WitnessSite.new(file, 10, "write_m"),
          witness_conflict: CrystalVerifier::Analysis::WitnessSite.new(file, 20, "read_m"),
          suppressed_sites_count: sup,
          suggested_fix: "fix",
        )
        CrystalVerifier::Verification::VerifiedFinding.new(cf, "PROVEN_BUG", "PROVEN_CONCURRENT_DATA_RACE", "race", 2, [] of CrystalVerifier::Verification::TraceEvent)
      }

      inputs_path = File.join(dir, "in.jsonl")
      rows = [
        mk_vf.call("fp_other_1", "S#@other", 0, "a.cr", [] of String, [] of String).to_json,
        mk_vf.call("fp_small", "S#@small", 1, "a.cr", ["@mu"], [] of String).to_json,
        mk_vf.call("fp_big", "S#@big", 29, "z.cr", ["@mu"], [] of String).to_json,
        CrystalVerifier::Analysis::BugFinding.new("demo", "abc", "fp_b3_sup", "BUG003", "medium", "NarrowingCast", "c1", "src/x.cr", 10, "m", "cast", "fix").to_json,
        CrystalVerifier::Analysis::BugFinding.new("demo", "abc", "fp_b3_dis", "BUG003", "medium", "NarrowingCast", "c2", "src/x.cr", 20, "m", "cast", "fix").to_json,
        CrystalVerifier::Analysis::BugFinding.new("demo", "abc", "fp_b2_dis", "BUG002", "medium", "NotNil", "n1", "src/x.cr", 30, "m", "nn", "fix").to_json,
        CrystalVerifier::Analysis::BugFinding.new("demo", "abc", "fp_b3_keep", "BUG003", "medium", "NarrowingCast", "c3", "src/x.cr", 40, "m", "cast", "fix").to_json,
      ]
      File.write(inputs_path, rows.join("\n") + "\n")

      cov = CrystalVerifier::Verification::FormalCoverageSummary.new(
        repo: "demo",
        commit: "abc",
        total_selected_fns: 2,
        auto_pure_lean: 0,
        auto_vc_discharged: 1,
        auto_vc_failed: 1,
        auto_monitor_invariant: 0,
        needs_manual_lean: 0,
        pure_lean_emitted_count: 0,
        pure_lean_kernel_checked: false,
        pure_lean_kernel_ok: false,
        vcs_total: 3,
        vcs_discharged: 2,
        vcs_failed: 1,
        vc_lean_kernel_checked: true,
        gaps: [
          CrystalVerifier::Backend::VCGen::GapEntry.new("vc_cast_suppressed", "X#m", "IntCastChecked", "src/x.cr", 10, 5, "AutoVCs.lean", 12, 1, "ce", "x = -1#64", kind: "counterexample"),
        ],
        functions: [] of CrystalVerifier::Verification::FormalFunctionStatus,
        discharged_sites: [
          CrystalVerifier::Verification::DischargedVCSite.new("IntCastChecked", "src/x.cr", 20),
          CrystalVerifier::Verification::DischargedVCSite.new("NotNilChecked", "src/x.cr", 30),
        ],
      )
      cov_path = File.join(dir, "cov.json")
      File.write(cov_path, cov.to_json)

      digest_path = File.join(dir, "digest.json")
      CrystalVerifier::CLI.run(["agent-digest", "--store=#{fb_path}", "--inputs=#{inputs_path}", "--coverage=#{cov_path}", "-o", digest_path]).should eq(0)
      dg = JSON.parse(File.read(digest_path))

      # Backfilled rules (never UNKNOWN when present in inputs/coverage)
      by_rule = dg["feedback_stats"]["by_rule"]
      by_rule["MT001"].as_i.should eq(1)
      by_rule["VC_INTCASTCHECKED"].as_i.should eq(1)
      by_rule["UNKNOWN"]?.should be_nil
      dg["learned_tool_improvements"].as_a.any?(&.as_s.includes?("fp_other")).should be_true

      # BUG003@10 (suppressed VC), BUG003@20 (discharged VC), BUG002@30 (discharged VC) all dropped; only fp_big, fp_small, fp_b3_keep remain.
      q = dg["priority_action_queue"].as_a
      q.size.should eq(3)
      q.map(&.["state_root"].as_s).should eq(["S#@big", "S#@small", "c3"])
      q[0]["migration_tier"].as_s.should eq("Tier1_ParallelBreakage")
      q[0]["witness_write_method"].as_s.should eq("write_m")
      q[0]["locks_on_write"].as_a.map(&.as_s).should eq(["@mu"])
      q[0]["locks_on_read"].as_a.should be_empty

      # UnionDowncastChecked hint uses runtime branch check rather than overflow advice
      CrystalVerifier::Reporting::UnifiedFinding.vc_fix_hint("UnionDowncastChecked").should contain("is_a?")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
