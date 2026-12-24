require "./spec_helper"
require "file_utils"
require "../src/frontend/manifest"
require "../src/analysis/escape_analyzer"
require "../src/analysis/mt_auditor"
require "../src/lifecycle"

describe "Universal lifecycle plumbing" do
  describe CrystalVerifier::Frontend::Manifest do
    it "parses shared_roots, baseline, drift_lock, and [slices] from TOML" do
      toml = <<-TOML
        name = "demo_app"
        entrypoint = "src/demo_app.cr"
        targets = ["Demo*"]
        shared_roots = ["Demo::Broker", "Demo::Registry"]
        baseline = "formal/mt_baseline.json"
        drift_lock = "formal/drift.lock"

        [guarded_by]
        "Demo::Store#@items" = "@lock"

        [invariants]
        "Demo::Store" = ["@items.size >= 0"]

        [slices]
        core = ["Demo::Core*"]
        raft = ["Demo::Raft*"]
        TOML

      m = CrystalVerifier::Frontend::Manifest.parse_toml(toml)
      m.name.should eq("demo_app")
      m.entrypoint.should eq("src/demo_app.cr")
      m.targets.should eq(["Demo*"])
      m.shared_roots.should eq(["Demo::Broker", "Demo::Registry"])
      m.baseline.should eq("formal/mt_baseline.json")
      m.drift_lock.should eq("formal/drift.lock")
      m.slices.should eq({"core" => ["Demo::Core*"], "raft" => ["Demo::Raft*"]})

      raft = m.for_slice("raft")
      raft.name.should eq("demo_app:raft")
      raft.targets.should eq(["Demo::Raft*"])
      raft.shared_roots.should eq(["Demo::Broker", "Demo::Registry"])
      raft.guarded_by.should eq({"Demo::Store#@items" => "@lock"})
      raft.audit_all_classes.should be_false

      expect_raises(KeyError) { m.for_slice("missing") }
    end
  end

  describe "decoupled shared_roots" do
    it "does not treat LavinMQ singletons as shared when use_default_shared_roots is false" do
      server_type = CIR::TypeDef.new(
        name: "Server",
        kind: CIR::TypeKind::Class,
        span: CIR::Span.new("src/server.cr", 1, 1),
        fields: [CIR::Field.new(name: "@state", type_name: "Int32")],
      )
      mod = CIR::Module.new(
        entrypoint: "src/app.cr",
        drift_hash: "abc",
        types: [server_type],
        functions: [] of CIR::Function,
      )

      default_res = CrystalVerifier::Analysis::EscapeAnalyzer.new(mod).analyze
      default_res.shared_type?("Server").should be_true

      custom_res = CrystalVerifier::Analysis::EscapeAnalyzer.new(
        mod,
        extra_shared_roots: ["CustomApp::Root"],
        use_default_shared_roots: false,
      ).analyze
      custom_res.shared_type?("Server").should be_false
      custom_res.escape_roots.should_not contain("singleton:Server")
    end
  end

  describe CrystalVerifier::Lifecycle::BaselineDiff do
    it "ratchets new findings, tolerates line shifts, and filters by changed_files" do
      repo = File.join(Dir.tempdir, "cv_baseline_test_#{Random.rand(1_000_000)}")
      Dir.mkdir_p(repo)
      begin
        bpath = File.join(repo, "mt_baseline.json")
        base_diags = [
          CIR::Diagnostic.new("MT002", "warning", "unsynced read", CIR::Span.new(File.join(repo, "src/a.cr"), 10, 1)),
          CIR::Diagnostic.new("MT001", "warning", "torn struct", CIR::Span.new(File.join(repo, "src/b.cr"), 20, 1)),
        ]
        CrystalVerifier::Lifecycle::BaselineDiff.save(bpath, base_diags, root_dir: repo)

        # Shifted line numbers in existing findings should pass cleanly.
        shifted = [
          CIR::Diagnostic.new("MT002", "warning", "unsynced read", CIR::Span.new(File.join(repo, "src/a.cr"), 42, 3)),
        ]
        r1 = CrystalVerifier::Lifecycle::BaselineDiff.diff(shifted, bpath, root_dir: repo)
        r1.clean?.should be_true
        r1.unchanged_count.should eq(1)
        r1.resolved_count.should eq(1)

        # New finding fails ratchet.
        regressed = shifted + [
          CIR::Diagnostic.new("MT007", "error", "new race", CIR::Span.new(File.join(repo, "src/c.cr"), 5, 1)),
        ]
        r2 = CrystalVerifier::Lifecycle::BaselineDiff.diff(regressed, bpath, root_dir: repo)
        r2.clean?.should be_false
        r2.new_findings.size.should eq(1)
        r2.new_findings.first.code.should eq("MT007")

        # Filtering by changed_files ignores findings outside the set.
        r3 = CrystalVerifier::Lifecycle::BaselineDiff.diff(
          regressed,
          bpath,
          root_dir: repo,
          changed_files: Set{"src/a.cr"},
        )
        r3.clean?.should be_true
        r3.filtered_by_changed_files.should eq(1)

        r4 = CrystalVerifier::Lifecycle::BaselineDiff.diff(
          regressed,
          bpath,
          root_dir: repo,
          changed_files: Set{"src/c.cr"},
        )
        r4.clean?.should be_false
        r4.new_findings.size.should eq(1)
      ensure
        FileUtils.rm_rf(repo)
      end
    end
  end

  describe CrystalVerifier::Lifecycle::DriftLock do
    it "reports clean, drifted, added, and removed slices" do
      expected = CrystalVerifier::Lifecycle::DriftLockFile.new(
        entrypoint: "src/app.cr",
        slices: {
          "core"    => CrystalVerifier::Lifecycle::SliceLockEntry.new("hash_a", 1, 2, ["App::Core*"]),
          "storage" => CrystalVerifier::Lifecycle::SliceLockEntry.new("hash_b", 2, 3, ["App::Storage*"]),
          "old"     => CrystalVerifier::Lifecycle::SliceLockEntry.new("hash_c", 1, 1, ["App::Old*"]),
        },
      )
      actual_clean = expected
      CrystalVerifier::Lifecycle::DriftLock.check(expected, actual_clean).clean?.should be_true

      actual_drifted = CrystalVerifier::Lifecycle::DriftLockFile.new(
        entrypoint: "src/app.cr",
        slices: {
          "core"    => CrystalVerifier::Lifecycle::SliceLockEntry.new("hash_a", 1, 2, ["App::Core*"]),
          "storage" => CrystalVerifier::Lifecycle::SliceLockEntry.new("hash_b_changed", 2, 4, ["App::Storage*"]),
          "raft"    => CrystalVerifier::Lifecycle::SliceLockEntry.new("hash_d", 3, 5, ["App::Raft*"]),
        },
      )
      report = CrystalVerifier::Lifecycle::DriftLock.check(expected, actual_drifted)
      report.clean?.should be_false
      report.drifted_slices.should eq(["storage"])
      report.added_slices.should eq(["raft"])
      report.removed_slices.should eq(["old"])
      report.unchanged_slices.should eq(["core"])
    end
  end

  describe CrystalVerifier::Lifecycle::ProjectInit do
    it "scaffolds formal/ directory without overwriting unless requested" do
      repo = File.join(Dir.tempdir, "cv_init_test_#{Random.rand(1_000_000)}")
      Dir.mkdir_p(File.join(repo, "src"))
      File.write(File.join(repo, "shard.yml"), "name: sample_mq\nversion: 0.1.0\n")
      File.write(File.join(repo, "src", "sample_mq.cr"), "module SampleMq\nend\n")
      begin
        created = CrystalVerifier::Lifecycle::ProjectInit.init(repo)
        created.size.should eq(4)
        File.exists?(File.join(repo, "formal", "verifier.toml")).should be_true
        File.exists?(File.join(repo, "formal", "mt_baseline.json")).should be_true
        File.exists?(File.join(repo, "formal", "drift.lock")).should be_true
        verify_sh = File.join(repo, "formal", "verify.sh")
        File.exists?(verify_sh).should be_true
        File.info(verify_sh).permissions.owner_execute?.should be_true

        m = CrystalVerifier::Frontend::Manifest.load(File.join(repo, "formal", "verifier.toml"))
        m.name.should eq("sample_mq")
        m.entrypoint.should eq("src/sample_mq.cr")
        m.targets.should eq(["SampleMq*"])

        second = CrystalVerifier::Lifecycle::ProjectInit.init(repo)
        second.should be_empty
      ensure
        FileUtils.rm_rf(repo)
      end
    end
  end
end
