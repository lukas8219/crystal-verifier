require "./spec_helper"
require "../src/frontend"
require "../src/frontend/cir_cache"
require "../src/backend/proof_scaffolder"
require "file_utils"

describe "F3 CIR cache, ProofScaffolder, and ArithLemmas" do
  it "caches CIR::Module and invalidates when source content changes" do
    tmp_dir = File.tempname("cv_f3_cache_")
    Dir.mkdir_p(File.join(tmp_dir, "src"))
    ep = File.join(tmp_dir, "src", "app.cr")
    begin
      File.write(ep, "class Foo\n  def bar : Int32\n    1\n  end\nend\nputs Foo.new.bar\n")
      key1 = CrystalVerifier::Frontend::CirCache.compute_key(ep, tmp_dir)
      CrystalVerifier::Frontend::CirCache.load(tmp_dir, key1).should be_nil

      mod = CIR::Module.new(entrypoint: ep, drift_hash: "abc123")
      CrystalVerifier::Frontend::CirCache.save(tmp_dir, key1, mod)
      loaded = CrystalVerifier::Frontend::CirCache.load(tmp_dir, key1)
      loaded.should_not be_nil
      loaded.not_nil!.drift_hash.should eq("abc123")

      # Editing source changes key -> cache miss
      File.write(ep, "class Foo\n  def bar : Int32\n    2\n  end\nend\nputs Foo.new.bar\n")
      key2 = CrystalVerifier::Frontend::CirCache.compute_key(ep, tmp_dir)
      key2.should_not eq(key1)
      CrystalVerifier::Frontend::CirCache.load(tmp_dir, key2).should be_nil
    ensure
      FileUtils.rm_rf(tmp_dir)
    end
  end

  it "scaffolds a compilable Lean 4 proof stub with *_nonvacuous witness" do
    tmp_lean = File.tempname("cv_f3_scaffold_", ".lean")
    begin
      fn = CIR::Function.new(
        id: "Counter#bump",
        owner: "Counter",
        name: "bump",
        params: [CIR::Param.new("n", "Int64")],
        return_type: "Int64",
        effects: [CIR::Effect::Pure],
        body: [] of CIR::Stmt,
        span: CIR::Span.new("counter.cr", 1, 1),
      )
      mod = CIR::Module.new(entrypoint: "counter.cr", drift_hash: "deadbeef", functions: [fn])
      res = CrystalVerifier::Backend::ProofScaffolder.scaffold(
        mod,
        slice_name: "counter",
        out_file: tmp_lean,
        fn_id: "Counter#bump",
        check_goals: true,
      )
      res.source.should contain("theorem Counter_bump_invariant")
      res.source.should contain("theorem Counter_bump_invariant_nonvacuous")
      res.source.should contain("crystal_bv_arith")
      res.open_goals.should eq("PASS (0 errors, 0 open goals)")
    ensure
      File.delete(tmp_lean) if File.exists?(tmp_lean)
    end
  end
end
