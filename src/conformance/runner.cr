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
  # against the compiled Lean 4 conformance_runner executable on pipe-delimited vectors.
  class Runner
    def initialize(
      @lean_bin : String = File.expand_path("lean/.lake/build/bin/conformance_runner"),
      @oracle_dir : String = "/tmp/cv_oracle",
    )
    end

    def default_vectors : Array(String)
      [
        # M0 smoke & exact exception classes
        "smoke_ok|41",
        "smoke_exn|OverflowError",
        "smoke_exn|ArgumentError",
        "smoke_exn|DivisionByZeroError",
        "smoke_exn|IndexError",
        "smoke_exn|KeyError",
        "smoke_exn|NilAssertionError",
        "smoke_exn|TypeCastError",
        # M1 Rule #2: floored // and %, truncated tdiv and remainder, MIN // -1 -> ArgumentError, MIN % -1 -> 0
        "fdiv_i32|5|3",
        "fdiv_i32|-5|3",
        "fdiv_i32|5|-3",
        "fdiv_i32|-5|-3",
        "fdiv_i32|-2147483648|-1",
        "fdiv_i32|5|0",
        "fmod_i32|5|3",
        "fmod_i32|-5|3",
        "fmod_i32|5|-3",
        "fmod_i32|-5|-3",
        "fmod_i32|-2147483648|-1",
        "fmod_i32|5|0",
        "tdiv_i32|-5|3",
        "tdiv_i32|5|-3",
        "tdiv_i32|-2147483648|-1",
        "tdiv_i32|5|0",
        "tmod_i32|-5|3",
        "tmod_i32|5|-3",
        "tmod_i32|-2147483648|-1",
        "tmod_i32|5|0",
        # M1 Rule #3: shifts (negative count reverses, MIN raises OverflowError, >= bitwidth returns 0)
        "shr_i32|8000|1",
        "shr_i32|-8000|1",
        "shr_i32|-1|32",
        "shr_i32|-1|31",
        "shr_i32|8000|-1",
        "shr_i32|1|-2147483648",
        "shl_i32|1|31",
        "shl_i32|1|32",
        "shl_i32|-8000|-1",
        "shl_i32|1|-2147483648",
        "shr_u32|4294967295|32",
        "shr_u32|4294967295|1",
        # M1 Rule #4: checked vs wrapping, receiver-width mixed ops, mixed signed/unsigned comparison
        "add_i32|2147483647|1",
        "add_i32|-2147483648|-1",
        "add_i32|100|-50",
        "add_wrap_u8|255|1",
        "add_wrap_u8|10|-20",
        "add_checked_u8|255|1",
        "add_checked_u8|10|-20",
        "add_checked_u8|10|20",
        "cast_u32|-1",
        "cast_u32|4294967295",
        "cast_u32|4294967296",
        "lt_i64_u64|-1|0",
        "lt_i64_u64|-9223372036854775808|0",
        "lt_i64_u64|5|18446744073709551615",
        "lt_i64_u64|10|5",
        # Unions, not_nil!, raw Comparable
        "union_as_left|L|7",
        "union_as_left|R|7",
        "not_nil|S|9",
        "not_nil|N|0",
        "raw_cmp_prio|1|10|0|1|10|5",
        "raw_cmp_prio|1|10|0|2|0|0",
        # M1 #5: BytesView endianness, subslice, OOB IndexError, whileFuel early return
        "bytes_u32_le|1|2|3|4",
        "bytes_u32_be|1|2|3|4",
        "bytes_sub_get|1|3|2",
        "bytes_sub_get|1|3|3",
        "bytes_sub_get|4|2|0",
        "find_first_ge|5|3",
        "find_first_ge|5|9",
        # M1 #10: Array/Deque negative indices, insertion-ordered Hash, non-UTF-8 String, ensure
        "arr_neg|-1",
        "arr_neg|-3",
        "arr_neg|-4",
        "arr_neg|3",
        "deque_neg|-1",
        "deque_neg|-4",
        "hash_inplace_order",
        "hash_del_reinsert",
        "str_raw_eq|255|254",
        "str_raw_eq|255|255",
        "ensure_raise",
        # M2 #16: SimCluster Raft quorum & match_index clamping trace vectors
        "raft_quorum|1",
        "raft_quorum|2",
        "raft_quorum|3",
        "raft_quorum|5",
        "raft_next_idx_buggy|5",
        "raft_next_idx_buggy|9223372036854775807",
        "raft_next_idx_fixed|15|5",
        "raft_next_idx_fixed|9223372036854775807|5",
        # M4 #14: schema v4 u64 LE roundtrip & Follower#already_synced failover skip vectors
        "v4_u64_le_rt|0",
        "v4_u64_le_rt|1700000000000",
        "v4_u64_le_rt|18446744073709551615",
        "repl_already_synced|100|0|100",
        "repl_already_synced|100|80|40",
        "repl_already_synced|100|100|20",
        "repl_already_synced|none|0|50",
      ]
    end

    def generate_fuzz_vectors(count : Int32, seed : UInt64 = 0xC4157A1_u64) : Array(String)
      rng = Random::PCG32.new(seed)
      i32_edge = [Int32::MIN, Int32::MIN + 1, -1000, -5, -1, 0, 1, 3, 5, 31, 32, 1000, Int32::MAX - 1, Int32::MAX]
      i64_edge = [Int64::MIN, -1_i64, 0_i64, 1_i64, 100_i64, Int64::MAX - 1, Int64::MAX]
      u64_edge = [0_u64, 1_u64, 42_u64, 1_700_000_000_000_u64, UInt64::MAX - 1, UInt64::MAX]
      shift_edge = [Int32::MIN, -40, -32, -31, -1, 0, 1, 7, 31, 32, 40, Int32::MAX]

      ops = [
        "fdiv_i32", "fmod_i32", "tdiv_i32", "tmod_i32",
        "shr_i32", "shl_i32", "shr_u32",
        "add_i32", "add_wrap_u8", "add_checked_u8",
        "cast_u32", "lt_i64_u64", "union_as_left", "not_nil",
        "raw_cmp_prio", "bytes_u32_le", "bytes_u32_be", "bytes_sub_get",
        "find_first_ge", "arr_neg", "deque_neg", "str_raw_eq",
        "raft_quorum", "raft_next_idx_buggy", "raft_next_idx_fixed",
        "v4_u64_le_rt", "repl_already_synced",
      ]

      vectors = Array(String).new(Math.max(0, count))
      count.times do
        op = ops[rng.rand(ops.size)]
        vec = case op
              when "fdiv_i32", "fmod_i32", "tdiv_i32", "tmod_i32", "add_i32"
                a = rng.rand(2) == 0 ? i32_edge[rng.rand(i32_edge.size)] : rng.next_u.to_i32!
                b = rng.rand(2) == 0 ? i32_edge[rng.rand(i32_edge.size)] : rng.next_u.to_i32!
                "#{op}|#{a}|#{b}"
              when "shr_i32", "shl_i32"
                a = rng.rand(2) == 0 ? i32_edge[rng.rand(i32_edge.size)] : rng.next_u.to_i32!
                c = rng.rand(2) == 0 ? shift_edge[rng.rand(shift_edge.size)] : rng.rand(-40..40)
                "#{op}|#{a}|#{c}"
              when "shr_u32"
                a = rng.next_u
                c = rng.rand(2) == 0 ? shift_edge[rng.rand(shift_edge.size)] : rng.rand(-40..40)
                "shr_u32|#{a}|#{c}"
              when "add_wrap_u8", "add_checked_u8"
                a = rng.rand(0..255)
                b = rng.rand(-300..300)
                "#{op}|#{a}|#{b}"
              when "cast_u32"
                a = rng.rand(2) == 0 ? i64_edge[rng.rand(i64_edge.size)] : rng.rand(-100_000_i64..5_000_000_000_i64)
                "cast_u32|#{a}"
              when "lt_i64_u64"
                u1 = (rng.next_u.to_u64 << 32) | rng.next_u.to_u64
                u2 = (rng.next_u.to_u64 << 32) | rng.next_u.to_u64
                a = rng.rand(2) == 0 ? i64_edge[rng.rand(i64_edge.size)] : u1.to_i64!
                b = rng.rand(2) == 0 ? u64_edge[rng.rand(u64_edge.size)] : u2
                "lt_i64_u64|#{a}|#{b}"
              when "union_as_left"
                tag = rng.rand(2) == 0 ? "L" : "R"
                "union_as_left|#{tag}|#{rng.rand(-1000..1000)}"
              when "not_nil"
                tag = rng.rand(2) == 0 ? "S" : "N"
                "not_nil|#{tag}|#{rng.rand(-1000..1000)}"
              when "raw_cmp_prio"
                "raw_cmp_prio|#{rng.rand(0..10)}|#{rng.rand(0..20)}|#{rng.rand(0..255)}|#{rng.rand(0..10)}|#{rng.rand(0..20)}|#{rng.rand(0..255)}"
              when "bytes_u32_le", "bytes_u32_be"
                "#{op}|#{rng.rand(0..255)}|#{rng.rand(0..255)}|#{rng.rand(0..255)}|#{rng.rand(0..255)}"
              when "bytes_sub_get"
                "bytes_sub_get|#{rng.rand(0..6)}|#{rng.rand(0..6)}|#{rng.rand(0..5)}"
              when "find_first_ge"
                "find_first_ge|#{rng.rand(0..64)}|#{rng.rand(0..70)}"
              when "arr_neg", "deque_neg"
                "#{op}|#{rng.rand(-6..6)}"
              when "str_raw_eq"
                "str_raw_eq|#{rng.rand(0..255)}|#{rng.rand(0..255)}"
              when "raft_quorum"
                "raft_quorum|#{rng.rand(1..15)}"
              when "raft_next_idx_buggy"
                m = rng.rand(2) == 0 ? Int64::MAX : rng.rand(0_i64..100_000_i64)
                "raft_next_idx_buggy|#{m}"
              when "raft_next_idx_fixed"
                m = rng.rand(2) == 0 ? Int64::MAX : rng.rand(0_i64..100_000_i64)
                last = rng.rand(0_i64..100_000_i64)
                "raft_next_idx_fixed|#{m}|#{last}"
              when "v4_u64_le_rt"
                val = rng.rand(2) == 0 ? u64_edge[rng.rand(u64_edge.size)] : rng.next_u
                "v4_u64_le_rt|#{val}"
              when "repl_already_synced"
                base = rng.rand(4) == 0 ? "none" : rng.rand(0..200).to_s
                "repl_already_synced|#{base}|#{rng.rand(0..250)}|#{rng.rand(0..150)}"
              else
                "smoke_ok|41"
              end
        vectors << vec
      end
      vectors
    end

    def run(vectors : Array(String) = default_vectors) : Report
      Dir.mkdir_p(@oracle_dir)
      oracle_src = File.join(@oracle_dir, "oracle.cr")
      oracle_bin = File.join(@oracle_dir, "oracle")
      File.write(oracle_src, crystal_oracle_source)

      build_status = Process.run("crystal", ["build", oracle_src, "-o", oracle_bin], error: STDERR)
      raise "Failed to compile Crystal conformance oracle" unless build_status.success?

      input_data = vectors.join("\n") + "\n"
      crystal_out = run_binary(oracle_bin, input_data)
      lean_out = run_binary(@lean_bin, input_data)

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
      def fmt_ok(json_val : String) : String
        "{\\"ok\\":true,\\"value\\":" + json_val + "}"
      end

      def fmt_exn(ex : Exception) : String
        "{\\"ok\\":false,\\"exception\\":\\"" + ex.class.name + "\\"}"
      end

      def raw_cmp_prio(s1 : UInt32, p1 : UInt32, r1 : UInt8, s2 : UInt32, p2 : UInt32, r2 : UInt8) : Int32
        if s1 != s2
          s1 > s2 ? 1 : -1
        else
          p1 > p2 ? 1 : (p1 < p2 ? -1 : 0)
        end
      end

      STDIN.each_line do |line|
        s = line.strip
        next if s.empty?
        begin
          parts = s.split('|')
          case parts[0]
          when "smoke_ok"
            puts fmt_ok((parts[1].to_i32 + 1).to_s)
          when "smoke_exn"
            case parts[1]
            when "OverflowError"       then raise OverflowError.new("overflow")
            when "ArgumentError"       then raise ArgumentError.new("arg")
            when "DivisionByZeroError" then raise DivisionByZeroError.new("div0")
            when "IndexError"          then raise IndexError.new("idx")
            when "KeyError"            then raise KeyError.new("key")
            when "NilAssertionError"   then raise NilAssertionError.new("nil")
            when "TypeCastError"       then raise TypeCastError.new("cast")
            else                            raise "UnknownVector"
            end
          when "fdiv_i32"
            puts fmt_ok((parts[1].to_i32 // parts[2].to_i32).to_s)
          when "fmod_i32"
            puts fmt_ok((parts[1].to_i32 % parts[2].to_i32).to_s)
          when "tdiv_i32"
            puts fmt_ok((parts[1].to_i32.tdiv(parts[2].to_i32)).to_s)
          when "tmod_i32"
            puts fmt_ok((parts[1].to_i32.remainder(parts[2].to_i32)).to_s)
          when "shr_i32"
            puts fmt_ok((parts[1].to_i32 >> parts[2].to_i32).to_s)
          when "shl_i32"
            puts fmt_ok((parts[1].to_i32 << parts[2].to_i32).to_s)
          when "shr_u32"
            puts fmt_ok((parts[1].to_u32 >> parts[2].to_i32).to_s)
          when "add_i32"
            puts fmt_ok((parts[1].to_i32 + parts[2].to_i32).to_s)
          when "add_wrap_u8"
            puts fmt_ok((parts[1].to_u8 &+ parts[2].to_i32).to_s)
          when "add_checked_u8"
            puts fmt_ok((parts[1].to_u8 + parts[2].to_i32).to_s)
          when "cast_u32"
            puts fmt_ok((parts[1].to_i64.to_u32).to_s)
          when "lt_i64_u64"
            puts fmt_ok((parts[1].to_i64 < parts[2].to_u64).to_s)
          when "union_as_left"
            v : Int32 | String = parts[1] == "L" ? parts[2].to_i32 : parts[2]
            puts fmt_ok(v.as(Int32).to_s)
          when "not_nil"
            ov : Int32? = parts[1] == "S" ? parts[2].to_i32 : nil
            puts fmt_ok(ov.not_nil!.to_s)
          when "raw_cmp_prio"
            puts fmt_ok(raw_cmp_prio(parts[1].to_u32, parts[2].to_u32, parts[3].to_u8, parts[4].to_u32, parts[5].to_u32, parts[6].to_u8).to_s)
          when "bytes_u32_le"
            bs = Bytes[parts[1].to_u8, parts[2].to_u8, parts[3].to_u8, parts[4].to_u8]
            puts fmt_ok(IO::ByteFormat::LittleEndian.decode(UInt32, bs).to_s)
          when "bytes_u32_be"
            bs = Bytes[parts[1].to_u8, parts[2].to_u8, parts[3].to_u8, parts[4].to_u8]
            puts fmt_ok(IO::ByteFormat::NetworkEndian.decode(UInt32, bs).to_s)
          when "bytes_sub_get"
            bs = Bytes[10_u8, 20_u8, 30_u8, 40_u8, 50_u8]
            sub = bs[parts[1].to_i32, parts[2].to_i32]
            puts fmt_ok(sub[parts[3].to_i32].to_s)
          when "find_first_ge"
            limit = parts[1].to_i32
            target = parts[2].to_i32
            found : Int32? = nil
            i = 0
            while i < limit
              if i >= target
                found = i
                break
              end
              i += 1
            end
            puts fmt_ok(found ? found.to_s : "null")
          when "arr_neg"
            a = [10, 20, 30]
            puts fmt_ok(a[parts[1].to_i32].to_s)
          when "deque_neg"
            d = Deque{100, 200, 300}
            puts fmt_ok(d[parts[1].to_i32].to_s)
          when "hash_inplace_order"
            h = {} of String => Int32
            h["a"] = 1
            h["b"] = 2
            h["a"] = 99
            k, v = h.shift
            puts fmt_ok("\\"" + k + ":" + v.to_s + ":" + h.keys.join(",") + "\\"")
          when "hash_del_reinsert"
            h = {} of String => Int32
            h["a"] = 1
            h["b"] = 2
            h.delete("a")
            h["a"] = 3
            puts fmt_ok("\\"" + h.keys.join(",") + "\\"")
          when "str_raw_eq"
            s1 = String.new(Bytes[parts[1].to_u8])
            s2 = String.new(Bytes[parts[2].to_u8])
            puts fmt_ok((s1 == s2).to_s)
          when "ensure_raise"
            ran = false
            ex_name = ""
            begin
              begin
                raise ArgumentError.new("boom")
              ensure
                ran = true
              end
            rescue ex
              ex_name = ex.class.name
            end
            puts fmt_ok("\\"" + ex_name + ":" + ran.to_s + "\\"")
          when "raft_quorum"
            puts fmt_ok((parts[1].to_i32 // 2 + 1).to_s)
          when "raft_next_idx_buggy"
            puts fmt_ok((parts[1].to_i64 + 1).to_s)
          when "raft_next_idx_fixed"
            m = parts[1].to_i64
            last = parts[2].to_i64
            clamped = m > last ? last : m
            puts fmt_ok((clamped + 1).to_s)
          when "v4_u64_le_rt"
            val = parts[1].to_u64
            io = IO::Memory.new
            IO::ByteFormat::LittleEndian.encode(val, io)
            io.rewind
            puts fmt_ok(IO::ByteFormat::LittleEndian.decode(UInt64, io).to_s)
          when "repl_already_synced"
            base = parts[1] == "none" ? nil : parts[1].to_i64
            off = parts[2].to_i64
            len = parts[3].to_i64
            skip = 0_i64
            next_base = base
            if b = base
              if off + len <= b
                skip = len
              elsif off < b
                skip = b - off
              else
                next_base = nil
              end
            end
            nb_str = next_base ? next_base.to_s : "none"
            puts fmt_ok("\\"" + skip.to_s + ":" + nb_str + "\\"")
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
