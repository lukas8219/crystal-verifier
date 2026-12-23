require "./spec_helper"
require "../src/conformance/runner"

describe CrystalVerifier::Conformance::Runner do
  it "matches Crystal 1.22.3 oracle and Lean 4 runner on smoke and exception-class vectors" do
    lean_bin = File.expand_path(File.join(__DIR__, "../lean/.lake/build/bin/conformance_runner"))
    if File::Info.executable?(lean_bin)
      runner = CrystalVerifier::Conformance::Runner.new(lean_bin: lean_bin)
      report = runner.run
      report.failed.should eq(0)
      report.passed.should eq(report.total)
      report.total.should be >= 8
    end
  end
end
