require "json"

module CrystalVerifier::Conformance
  struct VectorResult
    include JSON::Serializable

    property id : String
    property input : String
    property crystal_output : String
    property lean_output : String
    property matched : Bool

    def initialize(
      @id : String,
      @input : String,
      @crystal_output : String,
      @lean_output : String,
      @matched : Bool,
    )
    end
  end

  struct Report
    include JSON::Serializable

    property total : Int32
    property passed : Int32
    property failed : Int32
    property mismatches : Array(VectorResult)

    def initialize(
      @total : Int32,
      @passed : Int32,
      @failed : Int32,
      @mismatches : Array(VectorResult),
    )
    end
  end

  # Differential conformance runner comparing a compiled Crystal 1.22.3 binary
  # against the compiled Lean 4 conformance_runner executable on JSONL vectors.
  class Runner
    def initialize(
      @lean_bin : String = File.expand_path("lean/.lake/build/bin/conformance_runner"),
      @oracle_dir : String = "/tmp/cv_oracle",
    )
    end

    def default_vectors : Array(String)
      [
        %({"op":"smoke_ok","x":41}),
        %({"op":"smoke_exn","kind":"OverflowError"}),
        %({"op":"smoke_exn","kind":"ArgumentError"}),
        %({"op":"smoke_exn","kind":"DivisionByZeroError"}),
        %({"op":"smoke_exn","kind":"IndexError"}),
        %({"op":"smoke_exn","kind":"KeyError"}),
        %({"op":"smoke_exn","kind":"NilAssertionError"}),
        %({"op":"smoke_exn","kind":"TypeCastError"}),
      ]
    end

    def run(vectors : Array(String) = default_vectors) : Report
      Dir.mkdir_p(@oracle_dir)
      oracle_src = File.join(@oracle_dir, "oracle.cr")
      oracle_bin = File.join(@oracle_dir, "oracle")
      File.write(oracle_src, crystal_oracle_source)

      build_status = Process.run("crystal", ["build", oracle_src, "-o", oracle_bin], error: STDERR)
      raise "Failed to compile Crystal conformance oracle" unless build_status.success?

      input_jsonl = vectors.join("\n") + "\n"
      crystal_out = run_binary(oracle_bin, input_jsonl)
      lean_out = run_binary(@lean_bin, input_jsonl)

      c_lines = crystal_out.lines.reject(&.empty?)
      l_lines = lean_out.lines.reject(&.empty?)
      unless c_lines.size == vectors.size && l_lines.size == vectors.size
        raise "Conformance line-count mismatch: vectors=#{vectors.size} crystal=#{c_lines.size} lean=#{l_lines.size}"
      end

      passed = 0
      mismatches = [] of VectorResult
      vectors.each_with_index do |vec, idx|
        c = c_lines[idx].strip
        l = l_lines[idx].strip
        if c == l
          passed += 1
        else
          mismatches << VectorResult.new(
            id: "vec_#{idx}",
            input: vec,
            crystal_output: c,
            lean_output: l,
            matched: false,
          )
        end
      end

      Report.new(
        total: vectors.size,
        passed: passed,
        failed: mismatches.size,
        mismatches: mismatches,
      )
    end

    private def run_binary(bin : String, stdin_data : String) : String
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      status = Process.run(bin, input: IO::Memory.new(stdin_data), output: stdout, error: stderr)
      unless status.success?
        raise "Conformance runner failed (#{bin}): #{stderr}"
      end
      stdout.to_s
    end

    private def crystal_oracle_source : String
      <<-CRYSTAL
      require "json"

      def fmt_ok(json_val : String) : String
        "{\\"ok\\":true,\\"value\\":" + json_val + "}"
      end

      def fmt_exn(ex : Exception) : String
        "{\\"ok\\":false,\\"exception\\":\\"" + ex.class.name + "\\"}"
      end

      STDIN.each_line do |line|
        s = line.strip
        next if s.empty?
        begin
          req = JSON.parse(s)
          case req["op"].as_s
          when "smoke_ok"
            x = req["x"].as_i
            puts fmt_ok((x + 1).to_s)
          when "smoke_exn"
            case req["kind"].as_s
            when "OverflowError"       then raise OverflowError.new("overflow")
            when "ArgumentError"       then raise ArgumentError.new("arg")
            when "DivisionByZeroError" then raise DivisionByZeroError.new("div0")
            when "IndexError"          then raise IndexError.new("idx")
            when "KeyError"            then raise KeyError.new("key")
            when "NilAssertionError"   then raise NilAssertionError.new("nil")
            when "TypeCastError"       then raise TypeCastError.new("cast")
            else                            raise "UnknownVector"
            end
          else
            raise "UnknownVector"
          end
        rescue ex
          puts fmt_exn(ex)
        end
      end
      CRYSTAL
    end
  end
end
