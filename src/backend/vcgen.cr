require "json"
require "../cir"
require "./value_lowering"

module CrystalVerifier::Backend
  # Automated spec-free verification condition generator for CIR modules.
  # Emits individual panic-freedom obligations for checked arithmetic,
  # division/modulo, slice/array indexing, checked casts, not-nil assertions,
  # and checked union downcasts, and parses `lake env lean` failures into
  # JSON-serializable GapReport entries with `bv_decide` counterexamples.
  module VCGen
    TARGET_OPS = Set{
      CIR::PrimOp::AddChecked,
      CIR::PrimOp::SubChecked,
      CIR::PrimOp::MulChecked,
      CIR::PrimOp::FloorDiv,
      CIR::PrimOp::FloorMod,
      CIR::PrimOp::TruncDiv,
      CIR::PrimOp::TruncMod,
      CIR::PrimOp::SliceIndexChecked,
      CIR::PrimOp::ArrayIndexSignedChecked,
      CIR::PrimOp::IntCastChecked,
      CIR::PrimOp::NotNilChecked,
      CIR::PrimOp::UnionDowncastChecked,
    }

    struct VCObligation
      include JSON::Serializable

      property id : String
      property fn_id : String
      property op : CIR::PrimOp
      property span : CIR::Span
      property lean_theorem : String

      def initialize(
        @id : String,
        @fn_id : String,
        @op : CIR::PrimOp,
        @span : CIR::Span,
        @lean_theorem : String,
      )
      end
    end

    struct GapEntry
      include JSON::Serializable

      property vc_id : String
      property fn_id : String
      property op : String
      property file : String
      property line : Int32
      property column : Int32
      property lean_file : String
      property lean_line : Int32
      property lean_column : Int32
      property counterexample : String?
      property message : String

      def initialize(
        @vc_id : String,
        @fn_id : String,
        @op : String,
        @file : String,
        @line : Int32,
        @column : Int32,
        @lean_file : String,
        @lean_line : Int32,
        @lean_column : Int32,
        @message : String,
        @counterexample : String? = nil,
      )
      end

      def location : String
        "#{@file}:#{@line}:#{@column}"
      end
    end

    struct GapReport
      include JSON::Serializable

      property lean_file : String
      property total_vcs : Int32
      property discharged_vcs : Int32
      property failed_vcs : Int32
      property exit_code : Int32
      property gaps : Array(GapEntry)
      property raw_output : String

      def initialize(
        @lean_file : String,
        @total_vcs : Int32,
        @discharged_vcs : Int32,
        @failed_vcs : Int32,
        @exit_code : Int32,
        @gaps : Array(GapEntry),
        @raw_output : String,
      )
      end
    end

    def self.generate(mod : CIR::Module) : Array(VCObligation)
      obligations = [] of VCObligation
      mod.functions.each do |fn|
        next if fn.id == "<main>" || fn.is_main == true
        obligations.concat(generate_for_function(fn))
      end
      obligations
    end

    def self.generate_for_function(fn : CIR::Function) : Array(VCObligation)
      obligations = [] of VCObligation
      counter = 0
      fn.body.each do |stmt|
        collect_from_stmt(fn, stmt, obligations) { counter += 1; counter - 1 }
      end
      obligations
    end

    private def self.collect_from_stmt(
      fn : CIR::Function,
      stmt : CIR::Stmt,
      obligations : Array(VCObligation),
      &next_idx : -> Int32
    ) : Nil
      if cond = stmt.cond
        collect_from_expr(fn, cond, obligations, &next_idx)
      end
      if expr = stmt.expr
        collect_from_expr(fn, expr, obligations, &next_idx)
      end
      stmt.body.each { |s| collect_from_stmt(fn, s, obligations, &next_idx) }
      stmt.else_body.each { |s| collect_from_stmt(fn, s, obligations, &next_idx) }
      stmt.ensure_body.each { |s| collect_from_stmt(fn, s, obligations, &next_idx) }
    end

    private def self.collect_from_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      obligations : Array(VCObligation),
      &next_idx : -> Int32
    ) : Nil
      if target = expr.target
        collect_from_expr(fn, target, obligations, &next_idx)
      end
      expr.args.each { |arg| collect_from_expr(fn, arg, obligations, &next_idx) }
      if block = expr.inlined_block
        block.each { |s| collect_from_stmt(fn, s, obligations, &next_idx) }
      end

      if expr.kind == "prim"
        if op = expr.op
          if TARGET_OPS.includes?(op)
            idx = next_idx.call
            vc_id = build_vc_id(fn.id, idx, op)
            theorem = build_theorem(vc_id, fn, expr, op)
            obligations << VCObligation.new(
              id: vc_id,
              fn_id: fn.id,
              op: op,
              span: expr.span,
              lean_theorem: theorem,
            )
          end
        end
      end
    end

    private def self.build_vc_id(fn_id : String, idx : Int32, op : CIR::PrimOp) : String
      "vc_#{ValueLowering.sanitize_ident(fn_id)}_#{idx}_#{op_slug(op)}"
    end

    private def self.op_slug(op : CIR::PrimOp) : String
      op.to_s.underscore
    end

    private def self.int_width_and_signed(type_name : String) : {Int32, Bool}
      ValueLowering::INT_WIDTHS[type_name]? || {32, true}
    end

    private def self.bv_int_min_hex(width : Int32) : String
      hex = (1_u128 << (width - 1)).to_s(16)
      "0x#{hex}##{width}"
    end

    private def self.bv_int_max_hex(width : Int32) : String
      hex = ((1_u128 << (width - 1)) - 1).to_s(16)
      "0x#{hex}##{width}"
    end

    private def self.bv_all_ones_hex(width : Int32) : String
      mask = width >= 128 ? UInt128::MAX : ((1_u128 << width) - 1)
      "0x#{mask.to_s(16)}##{width}"
    end

    private def self.bv_operand(
      expr : CIR::Expr?,
      fallback_name : String,
      width : Int32,
      params : Array(String),
      seen_params : Set(String),
    ) : String
      if e = expr
        case e.kind
        when "lit_int"
          if raw = e.value
            val = raw.as_i64? || raw.to_s.to_i64?
            if val
              if val >= 0
                return "#{val}##{width}"
              else
                return "(BitVec.ofInt #{width} (#{val}))"
              end
            end
          end
        when "var", "ivar"
          if raw_name = e.name
            ident = sanitize_lean_var(raw_name.lstrip('@'), fallback_name)
            unless seen_params.includes?(ident)
              seen_params << ident
              params << "(#{ident} : BitVec #{width})"
            end
            return ident
          end
        end
      end

      unless seen_params.includes?(fallback_name)
        seen_params << fallback_name
        params << "(#{fallback_name} : BitVec #{width})"
      end
      fallback_name
    end

    private def self.sanitize_lean_var(name : String, fallback : String) : String
      clean = ValueLowering.sanitize_ident(name)
      return fallback if clean.empty?
      return "v_#{clean}" if clean[0].ascii_number?
      clean
    end

    private def self.build_theorem(
      vc_id : String,
      fn : CIR::Function,
      expr : CIR::Expr,
      op : CIR::PrimOp,
    ) : String
      width, signed = int_width_and_signed(expr.type_name)
      params = [] of String
      seen = Set(String).new

      header = "-- Source: #{expr.span} (#{fn.id} : #{op})"
      prop = case op
             when CIR::PrimOp::AddChecked
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = bv_operand(lhs_expr, "a", width, params, seen)
               b = bv_operand(rhs_expr, "b", width, params, seen)
               if signed
                 "¬ ((#{a}).msb = (#{b}).msb ∧ (#{a} + #{b}).msb ≠ (#{a}).msb)"
               else
                 "BitVec.ule #{a} (#{a} + #{b})"
               end
             when CIR::PrimOp::SubChecked
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = bv_operand(lhs_expr, "a", width, params, seen)
               b = bv_operand(rhs_expr, "b", width, params, seen)
               if signed
                 "¬ ((#{a}).msb ≠ (#{b}).msb ∧ (#{a} - #{b}).msb ≠ (#{a}).msb)"
               else
                 "BitVec.ule #{b} #{a}"
               end
             when CIR::PrimOp::MulChecked
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = bv_operand(lhs_expr, "a", width, params, seen)
               b = bv_operand(rhs_expr, "b", width, params, seen)
               dw = width * 2
               if signed
                 "((#{a}).signExtend #{dw} * (#{b}).signExtend #{dw}) = (#{a} * #{b}).signExtend #{dw}"
               else
                 "((#{a}).zeroExtend #{dw} * (#{b}).zeroExtend #{dw}) = (#{a} * #{b}).zeroExtend #{dw}"
               end
             when CIR::PrimOp::FloorDiv, CIR::PrimOp::TruncDiv
               lhs_expr = expr.target || expr.args[0]?
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               a = bv_operand(lhs_expr, "a", width, params, seen)
               b = bv_operand(rhs_expr, "b", width, params, seen)
               if signed
                 "#{b} ≠ 0##{width} ∧ ¬ (#{a} = #{bv_int_min_hex(width)} ∧ #{b} = #{bv_all_ones_hex(width)})"
               else
                 "#{b} ≠ 0##{width}"
               end
             when CIR::PrimOp::FloorMod, CIR::PrimOp::TruncMod
               rhs_expr = expr.target ? expr.args[0]? : expr.args[1]?
               b = bv_operand(rhs_expr, "b", width, params, seen)
               "#{b} ≠ 0##{width}"
             when CIR::PrimOp::SliceIndexChecked
               idx_expr = expr.args[0]?
               len_expr = expr.args[1]?
               idx = bv_operand(idx_expr, "i", 32, params, seen)
               len = bv_operand(len_expr, "s_len", 32, params, seen)
               "BitVec.ult #{idx} #{len}"
             when CIR::PrimOp::ArrayIndexSignedChecked
               idx_expr = expr.args[0]?
               len_expr = expr.args[1]?
               idx = bv_operand(idx_expr, "i", 32, params, seen)
               len = bv_operand(len_expr, "a_len", 32, params, seen)
               "BitVec.sle 0#32 #{len} → (BitVec.sle (-#{len}) #{idx} ∧ BitVec.slt #{idx} #{len})"
             when CIR::PrimOp::IntCastChecked
               src_expr = expr.target || expr.args[0]?
               src_w, _src_signed = src_expr ? int_width_and_signed(src_expr.type_name) : {64, true}
               x = bv_operand(src_expr, "x", src_w, params, seen)
               if src_w > width
                 if signed
                   min_v = (1_u128 << (width - 1))
                   max_v = min_v - 1
                   "BitVec.sle (BitVec.ofInt #{src_w} (-#{min_v})) #{x} ∧ BitVec.sle #{x} (BitVec.ofInt #{src_w} #{max_v})"
                 else
                   max_v = ((1_u128 << width) - 1)
                   "BitVec.ule #{x} #{max_v}##{src_w}"
                 end
               else
                 "#{x} = #{x}"
               end
             when CIR::PrimOp::NotNilChecked
               params << "(opt_val : Option Unit)"
               "opt_val.isSome = true"
             when CIR::PrimOp::UnionDowncastChecked
               params << "(u : CrystalVerifier.Union2 Unit Unit)"
               "u.isLeft = true"
             else
               "True"
             end

      sig = params.empty? ? "" : " " + params.join(" ")
      "#{header}\ntheorem #{vc_id}#{sig} :\n    #{prop} := by\n  crystal_vc"
    end

    def self.run_and_report(
      lean_file : String,
      obligations : Array(VCObligation),
      lean_dir : String? = nil,
    ) : GapReport
      abs_lean_file = File.expand_path(lean_file)
      resolved_lean_dir = lean_dir || default_lean_dir
      lean_source = File.exists?(abs_lean_file) ? File.read(abs_lean_file) : ""

      home = ENV["HOME"]? || ""
      current_path = ENV["PATH"]? || ""
      elan_bin = File.join(home, ".elan", "bin")
      path_env = current_path.includes?(elan_bin) ? current_path : "#{elan_bin}:#{current_path}"

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      status = Process.run(
        "lake",
        ["env", "lean", abs_lean_file],
        env: {"PATH" => path_env},
        chdir: resolved_lean_dir,
        output: stdout_io,
        error: stderr_io,
      )

      combined = [stdout_io.to_s, stderr_io.to_s].reject(&.empty?).join("\n")
      parse_lean_output(abs_lean_file, lean_source, combined, obligations, status.exit_code)
    end

    def self.parse_lean_output(
      lean_file : String,
      lean_source : String,
      output : String,
      obligations : Array(VCObligation),
      exit_code : Int32,
    ) : GapReport
      by_id = {} of String => VCObligation
      obligations.each { |ob| by_id[ob.id] = ob }

      source_lines = lean_source.lines
      diag_header = /^(.+?):(\d+):(\d+):\s+(error|warning|info):\s*(.*)$/

      entries = [] of GapEntry
      lines = output.lines
      i = 0
      while i < lines.size
        line = lines[i]
        if m = diag_header.match(line)
          severity = m[4]
          if severity == "error"
            diag_file = m[1]
            lean_line = m[2].to_i32
            lean_col = m[3].to_i32
            msg_lines = [m[5]]

            j = i + 1
            while j < lines.size && !diag_header.matches?(lines[j])
              msg_lines << lines[j]
              j += 1
            end
            i = j

            full_msg = msg_lines.join("\n").strip
            counterexample = extract_counterexample(msg_lines)
            thm_name = find_enclosing_theorem(source_lines, lean_line)
            ob = thm_name ? by_id[thm_name]? : nil

            if ob
              entries << GapEntry.new(
                vc_id: ob.id,
                fn_id: ob.fn_id,
                op: ob.op.to_s,
                file: ob.span.file,
                line: ob.span.line,
                column: ob.span.column,
                lean_file: diag_file,
                lean_line: lean_line,
                lean_column: lean_col,
                message: full_msg,
                counterexample: counterexample,
              )
            else
              entries << GapEntry.new(
                vc_id: thm_name || "unknown",
                fn_id: "unknown",
                op: "unknown",
                file: diag_file,
                line: lean_line,
                column: lean_col,
                lean_file: diag_file,
                lean_line: lean_line,
                lean_column: lean_col,
                message: full_msg,
                counterexample: counterexample,
              )
            end
            next
          end
        end
        i += 1
      end

      failed_ids = entries.map(&.vc_id).uniq
      failed_count = entries.size
      total = obligations.size
      discharged = {total - failed_ids.count { |id| by_id.has_key?(id) }, 0}.max

      GapReport.new(
        lean_file: lean_file,
        total_vcs: total,
        discharged_vcs: discharged,
        failed_vcs: failed_count,
        exit_code: exit_code,
        gaps: entries,
        raw_output: output,
      )
    end

    private def self.extract_counterexample(msg_lines : Array(String)) : String?
      return nil unless msg_lines.any?(&.includes?("counterexample"))
      assign_lines = [] of String
      capture = false
      msg_lines.each do |l|
        if l.includes?("consider the following assignment:")
          capture = true
          next
        end
        if capture
          stripped = l.strip
          assign_lines << stripped unless stripped.empty?
        end
      end
      return assign_lines.join(", ") unless assign_lines.empty?
      msg_lines.join("\n").strip
    end

    private def self.find_enclosing_theorem(source_lines : Array(String), lean_line : Int32) : String?
      return nil if source_lines.empty? || lean_line <= 0
      start_idx = {lean_line - 1, source_lines.size - 1}.min
      start_idx.downto(0) do |idx|
        if m = /^\s*(?:private\s+)?theorem\s+([A-Za-z0-9_']+)/.match(source_lines[idx])
          return m[1]
        end
      end
      nil
    end

    private def self.default_lean_dir : String
      cwd_lean = File.expand_path("lean", Dir.current)
      return cwd_lean if Dir.exists?(cwd_lean)
      File.expand_path("../../lean", __DIR__)
    end
  end
end
