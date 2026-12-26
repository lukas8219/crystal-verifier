require "json"
require "./vcgen"
require "./counterexample_decoder"

module CrystalVerifier::Backend
  # Generates minimal executable Crystal reproducer specs from VCGen GapEntries
  # and decoded counterexamples, classifying gaps as:
  #   - CONFIRMED_RUNTIME
  #   - BLOCKED_BY_CALLER_PRECONDITION
  #   - NEEDS_HARNESS
  module ReproGenerator
    struct ReproOutcome
      include JSON::Serializable

      property vc_id : String
      property fn_id : String
      property op : String
      property status : String
      property exception_class : String?
      property message : String?
      property repro_code : String

      def initialize(
        @vc_id : String,
        @fn_id : String,
        @op : String,
        @status : String,
        @repro_code : String,
        @exception_class : String? = nil,
        @message : String? = nil,
      )
      end
    end

    def self.load_gaps_from_report(json_str : String) : Array(VCGen::GapEntry)
      root = JSON.parse(json_str)
      obj = root.as_h?
      raise ArgumentError.new("Unsupported report JSON format: expected crystal-verifier --format=json or --format=agent output") unless obj

      if obj.has_key?("lean_file")
        return VCGen::GapReport.from_json(json_str).gaps
      end

      if gaps_any = obj["gaps"]?.try(&.as_a?)
        return gaps_any.map do |item|
          h = item.as_h?
          raise ArgumentError.new("Unsupported report JSON format: gap entry must be an object") unless h
          loc_file, loc_line, loc_col = parse_location(h["location"]?.try(&.as_s?) || "")
          decoded = [] of DecodedBinding
          if ce_arr = h["counterexample"]?.try(&.as_a?)
            ce_arr.each do |b_any|
              bh = b_any.as_h?
              next unless bh
              bname = bh["name"]?.try(&.as_s?) || ""
              btype = bh["type"]?.try(&.as_s?) || "Unknown"
              bcrystal = bh["crystal"]?.try(&.as_s?) || ""
              blabel = bh["label"]?.try(&.as_s?)
              next if bname.empty? || bcrystal.empty?
              decoded << DecodedBinding.new(
                name: bname,
                crystal_type: btype,
                raw_bv: bcrystal,
                crystal_literal: bcrystal,
                label: blabel,
              )
            end
          end
          guards = h["active_guards"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
          VCGen::GapEntry.new(
            vc_id: h["vc_id"]?.try(&.as_s?) || "unknown",
            fn_id: h["fn_id"]?.try(&.as_s?) || "unknown",
            op: h["op"]?.try(&.as_s?) || "unknown",
            file: loc_file,
            line: loc_line,
            column: loc_col,
            lean_file: "",
            lean_line: 0,
            lean_column: 0,
            message: h["hint"]?.try(&.as_s?) || "",
            active_guards: guards,
            decoded_counterexample: decoded,
            snippet: h["snippet"]?.try(&.as_s?),
            hint: h["hint"]?.try(&.as_s?),
            tier: h["tier"]?.try(&.as_s?) || "B_internal",
            priority_hint: h["priority_hint"]?.try(&.as_s?) || "P3-P4",
          )
        end
      end

      raise ArgumentError.new("Unsupported report JSON format: expected crystal-verifier --format=json or --format=agent output")
    end

    private def self.parse_location(loc : String) : Tuple(String, Int32, Int32)
      return {"", 0, 0} if loc.empty?
      last_colon = loc.rindex(':')
      return {loc, 0, 0} unless last_colon
      col_str = loc[(last_colon + 1)..]
      before_col = loc[0...last_colon]
      prev_colon = before_col.rindex(':')
      return {loc, 0, 0} unless prev_colon
      line_str = before_col[(prev_colon + 1)..]
      file = before_col[0...prev_colon]
      {file, line_str.to_i32? || 0, col_str.to_i32? || 0}
    end

    private def self.valid_param_ident?(name : String) : Bool
      return false if name.empty? || name.includes?('.') || name.includes?('#')
      /\A[a-z_][a-zA-Z0-9_]*\z/.matches?(name)
    end

    def self.generate_repro_code(
      entrypoint : String,
      gap : VCGen::GapEntry,
      mod : CIR::Module? = nil,
      target_dir : String? = nil,
    ) : String?
      return nil if entrypoint.empty? || gap.decoded_counterexample.empty?

      invoke : String? = nil
      if mod && (fn = mod.functions.find { |f| f.id == gap.fn_id })
        # Auto-invocable only when top-level / module-level function with primitive integer args
        is_top_level = fn.owner == "Program" || fn.owner.empty?
        is_class_method = fn.id.includes?(".")
        return nil unless is_top_level || is_class_method
        all_int = fn.params.all? { |p| ValueLowering::INT_WIDTHS.has_key?(p.type_name) }
        return nil unless all_int

        ce_by_name = {} of String => String
        gap.decoded_counterexample.each do |b|
          ce_by_name[b.name] = b.crystal_literal
        end

        args = fn.params.map do |p|
          ce_by_name[p.name]? || default_int_literal(p.type_name)
        end

        invoke = is_top_level ? "#{fn.name}(#{args.join(", ")})" : "#{fn.owner}.#{fn.name}(#{args.join(", ")})"
      else
        base_id = gap.fn_id.split('@', 2).first
        return nil if base_id.empty? || base_id == "unknown"

        bindings = gap.decoded_counterexample
        return nil unless bindings.all? do |b|
                            ValueLowering::INT_WIDTHS.has_key?(b.crystal_type) &&
                            !b.name.ends_with?(".size") &&
                            !b.name.ends_with?(".bytesize")
                          end

        call_target = if base_id.starts_with?("Program#")
                        base_id.sub("Program#", "")
                      elsif !base_id.includes?('#') && !base_id.includes?('.')
                        base_id
                      elsif !base_id.includes?('#') && (dot_idx = base_id.rindex('.'))
                        owner = base_id[0...dot_idx]
                        method_name = base_id[(dot_idx + 1)..]
                        "#{owner}.#{method_name}"
                      else
                        nil
                      end
        return nil unless call_target

        if bindings.size == 1
          invoke = "#{call_target}(#{bindings.first.crystal_literal})"
        elsif bindings.all? { |b| valid_param_ident?(b.name) }
          named_args = bindings.map { |b| "#{b.name}: #{b.crystal_literal}" }.join(", ")
          invoke = "#{call_target}(#{named_args})"
        else
          return nil
        end
      end

      return nil unless invoke
      expected_exn = expected_exception_for(gap.op)
      abs_ep = File.expand_path(entrypoint)
      req_path = if td = target_dir
                   rel = Path[abs_ep].relative_to(Path[File.expand_path(td)]).to_s
                   rel.starts_with?('.') ? rel : "./#{rel}"
                 else
                   abs_ep
                 end

      <<-CR
      # Auto-generated reproducer for #{gap.vc_id} (#{gap.fn_id} : #{gap.op})
      # Source: #{gap.file}:#{gap.line}:#{gap.column}
      require #{req_path.inspect}

      begin
        #{invoke}
        puts "REPRO_NO_EXCEPTION"
      rescue ex : #{expected_exn}
        puts "REPRO_CONFIRMED:\#{ex.class}:\#{ex.message}"
      rescue ex : Exception
        puts "REPRO_OTHER_EXCEPTION:\#{ex.class}:\#{ex.message}"
      end
      CR
    end

    def self.generate_spec_snippet(gap : VCGen::GapEntry) : String
      args_comment = gap.decoded_counterexample.map(&.to_display).join(", ")
      expected = expected_exception_for(gap.op)
      <<-CR
      it "reproduces #{gap.vc_id} (#{gap.fn_id} : #{gap.op})" do
        # Counterexample: #{args_comment}
        # Expected: raises #{expected}
        # Location: #{gap.file}:#{gap.line}:#{gap.column}
        pending "wire receiver/arguments for #{gap.fn_id}"
      end
      CR
    end

    def self.evaluate(
      entrypoint : String,
      gap : VCGen::GapEntry,
      mod : CIR::Module? = nil,
      run : Bool = false,
      crystal_path : String? = nil,
    ) : ReproOutcome
      tmp = run ? File.tempname("cv_repro_", ".cr") : nil
      target_dir = tmp ? File.dirname(tmp) : nil
      code = generate_repro_code(entrypoint, gap, mod, target_dir: target_dir)
      unless code
        File.delete(tmp) if tmp && File.exists?(tmp)
        snippet = generate_spec_snippet(gap)
        return ReproOutcome.new(
          vc_id: gap.vc_id,
          fn_id: gap.fn_id,
          op: gap.op,
          status: "NEEDS_HARNESS",
          repro_code: snippet,
          message: "Requires receiver/stateful setup to invoke #{gap.fn_id}",
        )
      end

      unless run && tmp
        return ReproOutcome.new(
          vc_id: gap.vc_id,
          fn_id: gap.fn_id,
          op: gap.op,
          status: "GENERATED",
          repro_code: code,
        )
      end

      begin
        File.write(tmp, code)
        env = crystal_path && !crystal_path.empty? ? {"CRYSTAL_PATH" => crystal_path} : nil
        stdout = IO::Memory.new
        stderr = IO::Memory.new
        st = Process.run("crystal", ["run", tmp], env: env, output: stdout, error: stderr)
        out_str = stdout.to_s.strip
        if st.success? && out_str.includes?("REPRO_CONFIRMED:")
          line = out_str.lines.find(&.starts_with?("REPRO_CONFIRMED:")).not_nil!
          parts = line.split(':', 3)
          ReproOutcome.new(
            vc_id: gap.vc_id,
            fn_id: gap.fn_id,
            op: gap.op,
            status: "CONFIRMED_RUNTIME",
            exception_class: parts[1]?,
            message: parts[2]?,
            repro_code: code,
          )
        elsif st.success? && out_str.includes?("REPRO_OTHER_EXCEPTION:")
          line = out_str.lines.find(&.starts_with?("REPRO_OTHER_EXCEPTION:")).not_nil!
          parts = line.split(':', 3)
          ReproOutcome.new(
            vc_id: gap.vc_id,
            fn_id: gap.fn_id,
            op: gap.op,
            status: "CONFIRMED_RUNTIME",
            exception_class: parts[1]?,
            message: parts[2]?,
            repro_code: code,
          )
        elsif st.success? && out_str.includes?("REPRO_NO_EXCEPTION")
          ReproOutcome.new(
            vc_id: gap.vc_id,
            fn_id: gap.fn_id,
            op: gap.op,
            status: "BLOCKED_BY_CALLER_PRECONDITION",
            message: "Counterexample did not raise at runtime",
            repro_code: code,
          )
        else
          ReproOutcome.new(
            vc_id: gap.vc_id,
            fn_id: gap.fn_id,
            op: gap.op,
            status: "NEEDS_HARNESS",
            message: stderr.to_s.strip,
            repro_code: code,
          )
        end
      ensure
        File.delete(tmp) if File.exists?(tmp)
      end
    end

    private def self.expected_exception_for(op : String) : String
      case op
      when "AddChecked", "SubChecked", "MulChecked", "NegChecked", "IntCastChecked"
        "OverflowError | ArgumentError"
      when "FloorDiv", "TruncDiv", "FloorMod", "TruncMod"
        "DivisionByZeroError | ArgumentError"
      when "SliceIndexChecked", "ArrayIndexSignedChecked"
        "IndexError | ArgumentError"
      when "NotNilChecked"
        "NilAssertionError"
      when "UnionDowncastChecked"
        "TypeCastError"
      else
        "Exception"
      end
    end

    private def self.default_int_literal(type_name : String) : String
      case type_name
      when "Int8"    then "0_i8"
      when "Int16"   then "0_i16"
      when "Int32"   then "0_i32"
      when "Int64"   then "0_i64"
      when "Int128"  then "0_i128"
      when "UInt8"   then "0_u8"
      when "UInt16"  then "0_u16"
      when "UInt32"  then "0_u32"
      when "UInt64"  then "0_u64"
      when "UInt128" then "0_u128"
      else                "0"
      end
    end
  end
end
