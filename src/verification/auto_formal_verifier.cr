require "file_utils"
require "json"
require "../cir"
require "../backend/vcgen"
require "../backend/pure_function_emitter"
require "../analysis/execution_context_analyzer"
require "../analysis/monitor_analyzer"
require "../frontend/manifest"

module CrystalVerifier::Verification
  struct FormalFunctionStatus
    include JSON::Serializable

    property fn_id : String
    property owner : String
    property name : String
    property file : String
    property line : Int32
    property status : String # "auto_pure_lean" | "auto_vc_discharged" | "auto_vc_failed" | "auto_monitor_invariant" | "needs_manual_lean"
    property rationale : String
    property pure_emitted : Bool
    property vcs_total : Int32
    property vcs_discharged : Int32
    property vcs_failed : Int32
    property counterexamples : Array(String)
    property effects : Array(String)

    def initialize(
      @fn_id : String,
      @owner : String,
      @name : String,
      @file : String,
      @line : Int32,
      @status : String,
      @rationale : String,
      @pure_emitted : Bool = false,
      @vcs_total : Int32 = 0,
      @vcs_discharged : Int32 = 0,
      @vcs_failed : Int32 = 0,
      @counterexamples : Array(String) = [] of String,
      @effects : Array(String) = [] of String,
    )
    end
  end

  struct DischargedVCSite
    include JSON::Serializable

    property op : String
    property file : String
    property line : Int32

    def initialize(@op : String, @file : String, @line : Int32)
    end
  end

  struct FormalCoverageSummary
    include JSON::Serializable

    property repo : String
    property commit : String
    property total_live_fns : Int32 = 0
    property total_selected_fns : Int32
    property auto_pure_lean : Int32
    property auto_vc_discharged : Int32
    property auto_vc_failed : Int32
    property auto_monitor_invariant : Int32
    property needs_manual_lean : Int32
    property pure_lean_emitted_count : Int32
    property pure_lean_kernel_checked : Bool
    property pure_lean_kernel_ok : Bool
    property pure_lean_error : String?
    property vcs_total : Int32
    property vcs_discharged : Int32
    property vcs_failed : Int32
    property vc_lean_kernel_checked : Bool
    property emitted_pure_file : String?
    property emitted_vc_file : String?
    property gaps : Array(Backend::VCGen::GapEntry)
    property functions : Array(FormalFunctionStatus)
    property discharged_sites : Array(DischargedVCSite) = [] of DischargedVCSite

    def initialize(
      @repo : String,
      @commit : String,
      @total_selected_fns : Int32,
      @auto_pure_lean : Int32,
      @auto_vc_discharged : Int32,
      @auto_vc_failed : Int32,
      @auto_monitor_invariant : Int32,
      @needs_manual_lean : Int32,
      @pure_lean_emitted_count : Int32,
      @pure_lean_kernel_checked : Bool,
      @pure_lean_kernel_ok : Bool,
      @vcs_total : Int32,
      @vcs_discharged : Int32,
      @vcs_failed : Int32,
      @vc_lean_kernel_checked : Bool,
      @gaps : Array(Backend::VCGen::GapEntry),
      @functions : Array(FormalFunctionStatus),
      @total_live_fns : Int32 = total_selected_fns,
      @pure_lean_error : String? = nil,
      @emitted_pure_file : String? = nil,
      @emitted_vc_file : String? = nil,
      @discharged_sites : Array(DischargedVCSite) = [] of DischargedVCSite,
    )
    end

    def auto_covered_count : Int32
      @auto_pure_lean + @auto_vc_discharged + @auto_monitor_invariant
    end

    def auto_coverage_pct : Float64
      return 0.0 if @total_selected_fns == 0
      (auto_covered_count.to_f64 / @total_selected_fns.to_f64) * 100.0
    end

    def to_human_text : String
      String.build do |io|
        io << "=== Auto Formal Verification Summary"
        io << " (#{@repo})" unless @repo.empty?
        io << " ===\n"
        io << "Live functions     : #{@total_live_fns}\n"
        io << "Selected functions : #{@total_selected_fns}\n"
        io << "  auto_pure_lean         : #{@auto_pure_lean} (emitted=#{@pure_lean_emitted_count}, kernel_checked=#{@pure_lean_kernel_checked}, kernel_ok=#{@pure_lean_kernel_ok})\n"
        io << "  auto_vc_discharged     : #{@auto_vc_discharged}\n"
        io << "  auto_vc_failed         : #{@auto_vc_failed}\n"
        io << "  auto_monitor_invariant : #{@auto_monitor_invariant}\n"
        io << "  needs_manual_lean      : #{@needs_manual_lean}\n"
        io << "VCs: total=#{@vcs_total}, discharged=#{@vcs_discharged}, failed=#{@vcs_failed} (lean_checked=#{@vc_lean_kernel_checked})\n"
        io << "Auto-covered ratio : #{auto_coverage_pct.round(1)}% (#{auto_covered_count}/#{@total_selected_fns})\n"
        if err = @pure_lean_error
          io << "Pure Lean kernel error: #{err.lines.first(5).join("\n  ")}\n" unless err.empty?
        end
        unless @gaps.empty?
          io << "\nFailed VCs / Counterexamples:\n"
          @gaps.each do |g|
            ce = g.counterexample ? " | counterexample: #{g.counterexample}" : ""
            io << "  - [#{g.op}] #{g.location} in `#{g.fn_id}`#{ce}\n"
          end
        end
        unless @emitted_pure_file.nil? && @emitted_vc_file.nil?
          io << "\nEmitted certificates:\n"
          io << "  pure: #{@emitted_pure_file}\n" if @emitted_pure_file
          io << "  vcs : #{@emitted_vc_file}\n" if @emitted_vc_file
        end
      end
    end
  end

  # Zero-manual-Lean automated formal verification engine.
  #
  # Classifies live Crystal functions into:
  # - `auto_pure_lean` (total Lean 4 defs via PureFunctionEmitter, optionally kernel-checked)
  # - `auto_vc_discharged` / `auto_vc_failed` (path-sensitive VCGen checked with `bv_decide`)
  # - `auto_monitor_invariant` (`@[GuardedBy]` / `@[Invariant]` monitor obligations)
  # - `needs_manual_lean` (stateful / concurrent / unsafe-ptr / FFI functions with rationale)
  #
  # NEVER writes generated `.lean` files under `lean/`. All emitted files go to
  # `emit_dir` or a temporary directory and are checked via `lake env lean <abs_path>`.
  class AutoFormalVerifier
    STATUS_PURE      = "auto_pure_lean"
    STATUS_VC_OK     = "auto_vc_discharged"
    STATUS_VC_FAILED = "auto_vc_failed"
    STATUS_MONITOR   = "auto_monitor_invariant"
    STATUS_MANUAL    = "needs_manual_lean"

    HIGH_PRIORITY_OPS = Set{
      CIR::PrimOp::FloorDiv,
      CIR::PrimOp::TruncDiv,
      CIR::PrimOp::FloorMod,
      CIR::PrimOp::TruncMod,
      CIR::PrimOp::IntCastChecked,
      CIR::PrimOp::SliceIndexChecked,
      CIR::PrimOp::ArrayIndexSignedChecked,
    }

    def initialize(
      @mod : CIR::Module,
      @repo : String = "",
      @commit : String = "",
      @root_dir : String? = nil,
      @library_mode : Bool = false,
      @max_fns : Int32 = 200,
      @max_vcs : Int32 = 100,
      @verify_lean : Bool = true,
      @emit_dir : String? = nil,
      @lean_dir : String? = nil,
      @manifest : Frontend::Manifest? = nil,
      @namespace : String? = nil,
      @include_deps : Bool = false,
    )
    end

    def verify : FormalCoverageSummary
      all_live = collect_live_functions
      all_live_mod = slice_module(all_live)

      # Pre-scan VCs, pure candidates, and monitor obligations across all live functions
      # so @max_fns prioritizes formally verifiable and high-risk functions first.
      types_by_name = {} of String => CIR::TypeDef
      @mod.types.each { |td| types_by_name[td.name] = td }
      obs_by_fn = {} of String => Array(Backend::VCGen::VCObligation)
      all_live.each do |fn|
        fn_obs = Backend::VCGen.generate_for_function(fn, owner_type: types_by_name[fn.owner]?).reject(&.is_unit_step_counter)
        obs_by_fn[fn.id] = fn_obs unless fn_obs.empty?
      end
      pure_candidates = Backend::PureFunctionEmitter.emit(all_live_mod, namespace: @namespace).emitted_functions.to_set
      all_monitor_fns = detect_monitor_functions(all_live_mod)

      selected = rank_and_cap_functions(all_live, obs_by_fn, pure_candidates, all_monitor_fns, @max_fns)
      sliced_mod = slice_module(selected)

      # Ensure emitted files NEVER land under the repository's lean/ directory.
      resolved_lean_dir = @lean_dir || Backend::VCGen.default_lean_dir
      temp_dir : String? = nil
      out_dir = if ed = @emit_dir
                  abs_ed = File.expand_path(ed)
                  abs_ld = File.expand_path(resolved_lean_dir)
                  if abs_ed == abs_ld || abs_ed.starts_with?(abs_ld + "/")
                    raise "Refusing to emit generated Lean files into protected lean/ directory: #{abs_ed}"
                  end
                  FileUtils.mkdir_p(abs_ed)
                  abs_ed
                else
                  td = File.tempname("cv_autoverify_")
                  FileUtils.mkdir_p(td)
                  temp_dir = td
                  td
                end

      begin
        # 1. Pure total Lean 4 emission (zero manual Lean) on the capped selected set.
        pure_result = Backend::PureFunctionEmitter.emit(sliced_mod, namespace: @namespace)
        emitted_pure_ids = pure_result.emitted_functions.to_set
        pure_lean_path : String? = nil
        pure_checked = false
        pure_ok = false
        pure_err : String? = nil

        unless pure_result.emitted_functions.empty?
          p_path = File.join(out_dir, "AutoPure.lean")
          File.write(p_path, pure_result.source)
          pure_lean_path = p_path if @emit_dir
          if @verify_lean
            pure_checked = true
            ok, err = run_lean_check(p_path, resolved_lean_dir)
            pure_ok = ok
            pure_err = ok ? nil : err
          end
        end

        # 2. Path-sensitive VCGen (zero manual Lean) emitting VC theorems only (no unrelated structs).
        all_obs = [] of Backend::VCGen::VCObligation
        selected.each do |fn|
          if fn_obs = obs_by_fn[fn.id]?
            all_obs.concat(fn_obs)
          end
        end

        selected_obs = prioritize_and_cap_vcs(all_obs, @max_vcs)
        selected_obs_by_fn = {} of String => Array(Backend::VCGen::VCObligation)
        selected_obs.each do |ob|
          (selected_obs_by_fn[ob.fn_id] ||= [] of Backend::VCGen::VCObligation) << ob
        end

        vc_lean_path : String? = nil
        vc_checked = false
        gaps = [] of Backend::VCGen::GapEntry
        failed_vc_ids = Set(String).new
        gaps_by_fn = {} of String => Array(Backend::VCGen::GapEntry)
        errored_by_fn = Hash(String, Set(String)).new

        unless selected_obs.empty?
          vc_source = emit_vc_only_source(selected_obs)
          v_path = File.join(out_dir, "AutoVCs.lean")
          File.write(v_path, vc_source)
          vc_lean_path = v_path if @emit_dir
          if @verify_lean
            vc_checked = true
            report = Backend::VCGen.run_and_report(v_path, selected_obs, lean_dir: resolved_lean_dir)
            gaps = report.gaps.map do |g|
              g.file = normalize_file(g.file)
              g
            end
            gaps.each do |g|
              failed_vc_ids << g.vc_id
              (gaps_by_fn[g.fn_id] ||= [] of Backend::VCGen::GapEntry) << g
            end
            report.lean_errors.each do |le|
              if vid = le.vc_id
                failed_vc_ids << vid
                if ob = selected_obs.find { |o| o.id == vid }
                  (errored_by_fn[ob.fn_id] ||= Set(String).new) << vid
                end
              end
            end
          end
        end

        # 3. Classify every selected function.
        fn_statuses = [] of FormalFunctionStatus
        cnt_pure = 0
        cnt_vc_ok = 0
        cnt_vc_fail = 0
        cnt_mon = 0
        cnt_manual = 0

        selected.each do |fn|
          file = normalize_file(fn.span.file)
          effs = fn.effects.map(&.to_s)
          fn_obs = selected_obs_by_fn[fn.id]? || [] of Backend::VCGen::VCObligation
          fn_gaps = gaps_by_fn[fn.id]? || [] of Backend::VCGen::GapEntry
          fn_errored = errored_by_fn[fn.id]? || Set(String).new
          pure_hit = emitted_pure_ids.includes?(fn.id)

          vcs_total = fn_obs.size
          gap_vc_ids = fn_gaps.map(&.vc_id).to_set
          unproved_ids = gap_vc_ids | fn_errored
          vcs_fail = gap_vc_ids.size
          vcs_ok = vc_checked ? {vcs_total - unproved_ids.size, 0}.max : 0
          ces = fn_gaps.compact_map(&.counterexample).uniq

          status, rationale = classify_function(
            fn: fn,
            pure_hit: pure_hit,
            pure_checked: pure_checked,
            pure_ok: pure_ok,
            vcs_total: vcs_total,
            vcs_fail: vcs_fail,
            fn_gaps: fn_gaps,
            vc_checked: vc_checked,
            monitor_hit: all_monitor_fns.includes?(fn.id),
            skip_reason: pure_result.skipped_functions[fn.id]?,
            has_uncapped_vcs: obs_by_fn.has_key?(fn.id) && fn_obs.empty?,
          )

          case status
          when STATUS_PURE      then cnt_pure += 1
          when STATUS_VC_OK     then cnt_vc_ok += 1
          when STATUS_VC_FAILED then cnt_vc_fail += 1
          when STATUS_MONITOR   then cnt_mon += 1
          else                       cnt_manual += 1
          end

          fn_statuses << FormalFunctionStatus.new(
            fn_id: fn.id,
            owner: fn.owner,
            name: fn.name,
            file: file,
            line: fn.span.line,
            status: status,
            rationale: rationale,
            pure_emitted: pure_hit,
            vcs_total: vcs_total,
            vcs_discharged: vcs_ok,
            vcs_failed: vcs_fail,
            counterexamples: ces,
            effects: effs,
          )
        end

        total_vcs = selected_obs.size
        matched_failed_ids = failed_vc_ids.count { |id| selected_obs.any? { |o| o.id == id } }
        discharged_vcs = vc_checked ? {total_vcs - matched_failed_ids, 0}.max : 0
        failed_vcs = matched_failed_ids
        discharged_sites = if vc_checked
                             selected_obs
                               .reject { |ob| failed_vc_ids.includes?(ob.id) }
                               .map { |ob| DischargedVCSite.new(ob.op.to_s, normalize_file(ob.span.file), ob.span.line) }
                           else
                             [] of DischargedVCSite
                           end

        FormalCoverageSummary.new(
          repo: @repo,
          commit: @commit,
          total_live_fns: all_live.size,
          total_selected_fns: selected.size,
          auto_pure_lean: cnt_pure,
          auto_vc_discharged: cnt_vc_ok,
          auto_vc_failed: cnt_vc_fail,
          auto_monitor_invariant: cnt_mon,
          needs_manual_lean: cnt_manual,
          pure_lean_emitted_count: pure_result.emitted_functions.size,
          pure_lean_kernel_checked: pure_checked,
          pure_lean_kernel_ok: pure_ok,
          pure_lean_error: pure_err,
          vcs_total: total_vcs,
          vcs_discharged: discharged_vcs,
          vcs_failed: failed_vcs,
          vc_lean_kernel_checked: vc_checked,
          emitted_pure_file: pure_lean_path,
          emitted_vc_file: vc_lean_path,
          gaps: gaps,
          functions: fn_statuses,
          discharged_sites: discharged_sites,
        )
      ensure
        if td = temp_dir
          FileUtils.rm_rf(td)
        end
      end
    end

    private def emit_vc_only_source(obligations : Array(Backend::VCGen::VCObligation)) : String
      String.build do |io|
        io << "import Std.Tactic.BVDecide\n"
        io << "import CrystalPrelude\n"
        io << "import CrystalVC\n\n"
        io << "open CrystalVerifier\n\n"
        io << "-- Generated by CrystalVerifier::Verification::AutoFormalVerifier\n"
        io << "-- Entrypoint: #{@mod.entrypoint}\n"
        io << "-- Drift-Hash: #{@mod.drift_hash}\n\n"
        obligations.each_with_index do |ob, idx|
          io << "\n\n" if idx > 0
          io << ob.lean_theorem
        end
        io << "\n"
      end
    end

    private def collect_live_functions : Array(CIR::Function)
      exec_ctx = Analysis::ExecutionContextAnalyzer.new(@mod).analyze
      @mod.functions.select do |fn|
        next false if fn.id == "<main>" || fn.is_main == true
        next false if fn.name == "allocate" || (fn.span.file.empty? && fn.span.line == 0)
        next false if skip_file?(fn.span.file)
        is_targeted_manifest = (m = @manifest) && !m.targets.empty?
        if !@library_mode && !is_targeted_manifest && exec_ctx.has_closed_world_main && !exec_ctx.live_fns.includes?(fn.id)
          next false
        end
        true
      end
    end

    private def rank_and_cap_functions(
      all_live : Array(CIR::Function),
      obs_by_fn : Hash(String, Array(Backend::VCGen::VCObligation)),
      pure_candidates : Set(String),
      monitor_fns : Set(String),
      cap : Int32,
    ) : Array(CIR::Function)
      ranked = all_live.sort_by do |fn|
        fn_obs = obs_by_fn[fn.id]?
        prio = if fn_obs && fn_obs.any? { |ob| HIGH_PRIORITY_OPS.includes?(ob.op) }
                 0
               elsif pure_candidates.includes?(fn.id)
                 1
               elsif monitor_fns.includes?(fn.id)
                 2
               elsif fn_obs && !fn_obs.empty?
                 3
               else
                 4
               end
        {prio, normalize_file(fn.span.file), fn.span.line, fn.id}
      end
      return ranked if cap <= 0 || ranked.size <= cap
      ranked[0...cap]
    end

    private def slice_module(selected : Array(CIR::Function)) : CIR::Module
      owners = selected.map(&.owner).reject(&.empty?).to_set
      types = @mod.types.select { |td| owners.includes?(td.name) || td.annotations.includes?("Invariant") || td.fields.any? { |f| !f.guarded_by.nil? } }
      CIR::Module.new(
        entrypoint: @mod.entrypoint,
        drift_hash: @mod.drift_hash,
        types: types,
        functions: selected,
      )
    end

    private def prioritize_and_cap_vcs(obs : Array(Backend::VCGen::VCObligation), cap : Int32) : Array(Backend::VCGen::VCObligation)
      sorted = obs.sort_by do |ob|
        prio = case ob.op
               when .floor_div?, .trunc_div?, .floor_mod?, .trunc_mod?  then 0
               when .int_cast_checked?                                  then 1
               when .slice_index_checked?, .array_index_signed_checked? then 2
               when .not_nil_checked?                                   then 3
               when .add_checked?, .sub_checked?                        then 4
               else                                                          5
               end
        {prio, normalize_file(ob.span.file), ob.span.line, ob.id}
      end
      return sorted if cap <= 0 || sorted.size <= cap
      sorted[0...cap]
    end

    private def detect_monitor_functions(mod : CIR::Module) : Set(String)
      has_monitors = mod.types.any? do |td|
        !td.invariants.empty? || td.fields.any? { |f| !f.guarded_by.nil? }
      end
      if m = @manifest
        has_monitors = true if !m.guarded_by.empty? || !m.invariants.empty?
      end
      return Set(String).new unless has_monitors

      analyzer = Analysis::MonitorAnalyzer.new(mod, manifest: @manifest)
      analyzer.emit_monitor_invariant_vcs
      fns = analyzer.unlock_obligations.map(&.function_id).to_set
      mod.types.each do |td|
        guarded = td.fields.any? { |f| !f.guarded_by.nil? }
        next unless guarded
        mod.functions.each do |fn|
          fns << fn.id if fn.owner == td.name
        end
      end
      fns
    end

    private def classify_function(
      fn : CIR::Function,
      pure_hit : Bool,
      pure_checked : Bool,
      pure_ok : Bool,
      vcs_total : Int32,
      vcs_fail : Int32,
      fn_gaps : Array(Backend::VCGen::GapEntry),
      vc_checked : Bool,
      monitor_hit : Bool,
      skip_reason : String?,
      has_uncapped_vcs : Bool,
    ) : {String, String}
      if vc_checked && vcs_fail > 0
        ce_count = fn_gaps.count { |g| g.kind == "counterexample" }
        op_count = fn_gaps.count { |g| g.kind == "opaque_abstraction" }
        err_count = fn_gaps.count { |g| g.kind == "tool_error" }
        parts = [] of String
        parts << "#{ce_count} refuted with Lean 4 `bv_decide` counterexample(s)" if ce_count > 0
        parts << "#{op_count} opaque abstraction(s) needing triage" if op_count > 0
        parts << "#{err_count} Lean tool error(s)" if err_count > 0
        detail = parts.empty? ? "verification condition(s) failed" : parts.join(", ")
        return {STATUS_VC_FAILED, "#{vcs_fail}/#{vcs_total} VC(s) failed: #{detail}."}
      end
      if pure_hit && (!pure_checked || pure_ok)
        note = pure_checked ? "Lowered to total Lean 4 def and kernel-checked cleanly." : "Lowered to total Lean 4 def (Lean check skipped via --no-lean)."
        return {STATUS_PURE, note}
      end
      if vc_checked && vcs_total > 0 && vcs_fail == 0
        return {STATUS_VC_OK, "All #{vcs_total} path-sensitive panic-freedom VC(s) discharged automatically by Lean 4 `crystal_vc`."}
      end
      if monitor_hit
        return {STATUS_MONITOR, "Covered by `@[GuardedBy]`/`@[Invariant]` monitor obligations."}
      end

      reasons = [] of String
      reasons << "UnsafePtr (raw memory/mmap requires manual separation logic)" if fn.effects.includes?(CIR::Effect::UnsafePtr)
      reasons << "CanYield (cooperative suspension/protocol interleaving)" if fn.effects.includes?(CIR::Effect::CanYield)
      reasons << "SharedMut (shared mutable state across fibers)" if fn.effects.includes?(CIR::Effect::SharedMut)
      reasons << "VCs exceeded --max-vcs cap" if has_uncapped_vcs
      if sr = skip_reason
        reasons << "Pure emitter skipped: #{sr}"
      end
      if reasons.empty?
        reasons << (vcs_total > 0 ? "#{vcs_total} VC(s) generated (--no-lean)" : "No pure lowering or panic-freedom VC obligations emitted")
      end
      {STATUS_MANUAL, reasons.join("; ")}
    end

    private def run_lean_check(abs_lean_file : String, lean_dir : String) : {Bool, String}
      home = ENV["HOME"]? || ""
      current_path = ENV["PATH"]? || ""
      elan_bin = File.join(home, ".elan", "bin")
      path_env = current_path.includes?(elan_bin) ? current_path : "#{elan_bin}:#{current_path}"

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      status = Process.run(
        "lake",
        ["env", "lean", File.expand_path(abs_lean_file)],
        env: {"PATH" => path_env},
        chdir: lean_dir,
        output: stdout_io,
        error: stderr_io,
      )
      combined = [stdout_io.to_s, stderr_io.to_s].reject(&.empty?).join("\n")
      {status.success?, combined}
    end

    private def skip_file?(path : String) : Bool
      return true if path.includes?("/spec/") || path.starts_with?("spec/")
      return false if @include_deps
      path.includes?("/lib/") || path.starts_with?("lib/")
    end

    private def normalize_file(path : String) : String
      if rd = @root_dir
        prefix = rd.ends_with?('/') ? rd : "#{rd}/"
        return path[prefix.size..] if path.starts_with?(prefix)
      end
      path
    end
  end
end
