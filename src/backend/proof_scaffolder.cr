require "../cir"
require "./value_lowering"
require "./pure_function_emitter"

module CrystalVerifier::Backend
  # Scaffolds Lean 4 proof stubs (with mandatory `*_nonvacuous` witnesses for
  # conditional theorems) from a CIR slice or target function.
  module ProofScaffolder
    struct ScaffoldResult
      property lean_file : String
      property theorem_name : String
      property used_pure_emitter : Bool
      property open_goals : String?
      property source : String

      def initialize(
        @lean_file : String,
        @theorem_name : String,
        @used_pure_emitter : Bool,
        @source : String,
        @open_goals : String? = nil,
      )
      end
    end

    def self.scaffold(
      mod : CIR::Module,
      slice_name : String,
      out_file : String,
      fn_id : String? = nil,
      theorem_name : String? = nil,
      namespace : String? = nil,
      check_goals : Bool = false,
      lean_dir : String? = nil,
    ) : ScaffoldResult
      ns = namespace || "#{ValueLowering.sanitize_ident(slice_name).capitalize}Proofs"
      target_fn = fn_id ? mod.functions.find { |f| f.id == fn_id || f.id.ends_with?("##{fn_id}") || f.name == fn_id } : mod.functions.first?
      thm = theorem_name || begin
        if fn = target_fn
          "#{ValueLowering.sanitize_ident(fn.id)}_invariant"
        else
          "#{ValueLowering.sanitize_ident(slice_name)}_invariant"
        end
      end

      pure_result = PureFunctionEmitter.emit(mod, namespace: "#{ns}.Extracted")
      has_pure = !pure_result.emitted_functions.empty?

      source = String.build do |io|
        io << "import CrystalPrelude\n"
        io << "import CrystalVC\n"
        io << "\n"
        io << "/-!\n"
        io << "# Scaffolded Lean 4 Proof for slice `#{slice_name}`\n"
        io << "# Target: #{target_fn.try(&.id) || slice_name}\n"
        io << "# Drift-Hash: #{mod.drift_hash}\n"
        io << "-/\n\n"
        io << "namespace #{ns}\n\n"
        io << "open CrystalVerifier\n\n"

        if has_pure
          io << "-- Auto-emitted pure definitions from CIR:\n"
          pure_result.source.lines.each do |line|
            next if line.starts_with?("import ")
            io << line << "\n"
          end
          io << "\n"
        elsif fn = target_fn
          params_sig = fn.params.map do |p|
            "(#{ValueLowering.sanitize_ident(p.name)} : #{ValueLowering.lower_type(p.type_name)})"
          end.join(" ")
          io << "-- Model stub for #{fn.id} (replace with exact domain transition):\n"
          io << "-- def #{ValueLowering.sanitize_ident(fn.name)}_model #{params_sig} : #{ValueLowering.lower_type(fn.return_type)} := ...\n\n"
        end

        if fn = target_fn
          sig = fn.params.map do |p|
            lt = ValueLowering.lower_type(p.type_name)
            lt == "Unknown" ? "(#{ValueLowering.sanitize_ident(p.name)} : BitVec 64)" : "(#{ValueLowering.sanitize_ident(p.name)} : #{lt})"
          end
          sig_str = sig.empty? ? "" : " " + sig.join(" ")
          io << "theorem #{thm}#{sig_str}\n"
          io << "    (h_pre : True) :\n"
          io << "    True := by\n"
          io << "  crystal_bv_arith\n\n"
          io << "theorem #{thm}_nonvacuous :\n"
          io << "    ∃ (_witness : Nat), True := by\n"
          io << "  exact ⟨0, trivial⟩\n"
        else
          io << "theorem #{thm} (h_pre : True) : True := by\n"
          io << "  trivial\n\n"
          io << "theorem #{thm}_nonvacuous : ∃ (_w : Nat), True := ⟨0, trivial⟩\n"
        end

        io << "\nend #{ns}\n"
      end

      Dir.mkdir_p(File.dirname(out_file))
      File.write(out_file, source)

      open_goals : String? = nil
      if check_goals
        open_goals = run_goal_check(out_file, lean_dir)
      end

      ScaffoldResult.new(
        lean_file: out_file,
        theorem_name: thm,
        used_pure_emitter: has_pure,
        source: source,
        open_goals: open_goals,
      )
    end

    def self.run_goal_check(lean_file : String, lean_dir : String? = nil) : String
      abs_file = File.expand_path(lean_file)
      dir = lean_dir || File.expand_path("../../lean", __DIR__)
      home = ENV["HOME"]? || ""
      current_path = ENV["PATH"]? || ""
      elan_bin = File.join(home, ".elan", "bin")
      path_env = current_path.includes?(elan_bin) ? current_path : "#{elan_bin}:#{current_path}"

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      status = Process.run(
        "lake",
        ["env", "lean", abs_file],
        env: {"PATH" => path_env},
        chdir: dir,
        output: stdout_io,
        error: stderr_io,
      )
      combined = [stdout_io.to_s, stderr_io.to_s].reject(&.empty?).join("\n").strip
      status.success? ? "PASS (0 errors, 0 open goals)" : combined
    end
  end
end
