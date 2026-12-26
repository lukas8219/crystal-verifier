require "json"

module CrystalVerifier::Conformance
  # Differential trace replay engine comparing Lean 4 model JSONL event traces
  # against actual Crystal runtime implementations.
  #
  # Each JSONL line represents one transition step:
  #   {"step": 0, "op": "acquire", "args": [1], "expected": {"unacked": 1, "has_capacity": true}}
  module DiffTester
    struct TraceStep
      include JSON::Serializable

      property step : Int32
      property op : String
      property args : Array(JSON::Any) = [] of JSON::Any
      property expected : JSON::Any

      def initialize(@step : Int32, @op : String, @expected : JSON::Any, @args : Array(JSON::Any) = [] of JSON::Any)
      end
    end

    struct Divergence
      include JSON::Serializable

      property step : Int32
      property op : String
      property expected : String
      property actual : String

      def initialize(@step : Int32, @op : String, @expected : String, @actual : String)
      end
    end

    struct DiffReport
      include JSON::Serializable

      property total_steps : Int32
      property matched_steps : Int32
      property divergences : Array(Divergence)

      def initialize(@total_steps : Int32, @matched_steps : Int32, @divergences : Array(Divergence))
      end

      def pass? : Bool
        @divergences.empty?
      end
    end

    def self.load_traces(path : String) : Array(TraceStep)
      steps = [] of TraceStep
      File.each_line(path) do |line|
        stripped = line.strip
        next if stripped.empty?
        steps << TraceStep.from_json(stripped)
      end
      steps
    end

    def self.save_traces(path : String, steps : Array(TraceStep)) : Nil
      Dir.mkdir_p(File.dirname(path))
      File.open(path, "w") do |f|
        steps.each { |s| f.puts(s.to_json) }
      end
    end

    def self.compare(
      traces : Array(TraceStep),
      &executor : TraceStep -> JSON::Any
    ) : DiffReport
      divergences = [] of Divergence
      matched = 0
      traces.each do |step|
        actual = executor.call(step)
        if actual.to_json == step.expected.to_json
          matched += 1
        else
          divergences << Divergence.new(
            step: step.step,
            op: step.op,
            expected: step.expected.to_json,
            actual: actual.to_json,
          )
        end
      end
      DiffReport.new(total_steps: traces.size, matched_steps: matched, divergences: divergences)
    end

    # Generates a deterministic boundary-biased JSONL trace for a prefetch state machine
    # (mirrors `CrystalCSL.fixedPrefetchSM`), useful for differential replay against real code.
    def self.generate_prefetch_traces(prefetch : Int32, steps : Int32, seed : UInt64 = 42_u64) : Array(TraceStep)
      rng = Random::PCG32.new(seed)
      unacked = 0
      has_cap = prefetch > 0
      out_steps = [] of TraceStep

      steps.times do |i|
        roll = rng.rand(4)
        op = case roll
             when 0 then "deliver"
             when 1 then "ack"
             when 2 then "set_prefetch"
             else        "deliver"
             end
        args = [] of JSON::Any
        case op
        when "deliver"
          if has_cap && unacked < prefetch
            unacked += 1
            has_cap = unacked < prefetch
          end
        when "ack"
          if unacked > 0
            unacked -= 1
            has_cap = unacked < prefetch
          end
        when "set_prefetch"
          new_p = rng.rand(5)
          prefetch = new_p
          has_cap = prefetch == 0 ? true : (unacked < prefetch)
          args << JSON::Any.new(new_p.to_i64)
        end
        exp = JSON::Any.new({
          "unacked"      => JSON::Any.new(unacked.to_i64),
          "prefetch"     => JSON::Any.new(prefetch.to_i64),
          "has_capacity" => JSON::Any.new(has_cap),
        })
        out_steps << TraceStep.new(step: i, op: op, expected: exp, args: args)
      end
      out_steps
    end

    # Emits a Crystal spec driver that replays `traces_path` JSONL against a user-supplied harness.
    def self.generate_crystal_driver(traces_path : String, model_name : String = "Model") : String
      abs_traces = File.expand_path(traces_path)
      <<-CR
      # Auto-generated differential trace replay driver for #{model_name}
      require "spec"
      require "json"

      describe "#{model_name} differential trace replay" do
        it "matches every step in #{File.basename(abs_traces)}" do
          steps = File.read_lines(#{abs_traces.inspect}).reject(&.strip.empty?).map { |l| JSON.parse(l) }
          steps.each do |entry|
            step_num = entry["step"].as_i
            op = entry["op"].as_s
            args = entry["args"].as_a
            expected = entry["expected"]
            # Dispatch `op` with `args` against your implementation and compare `actual.to_json == expected.to_json`.
            _ = {step_num, op, args, expected}
          end
          pending "connect #{model_name} runtime adapter in this driver"
        end
      end
      CR
    end
  end
end
