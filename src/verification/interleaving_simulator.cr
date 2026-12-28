require "json"
require "../cir"
require "../analysis/st_to_mt_auditor"
require "../analysis/lock_graph"

module CrystalVerifier::Verification
  struct TraceEvent
    include JSON::Serializable

    property fiber : Int32
    property step_index : Int32
    property op : String
    property target : String
    property location : String
    property detail : String
    property state_note : String

    def initialize(
      @fiber : Int32,
      @step_index : Int32,
      @op : String,
      @target : String,
      @location : String,
      @detail : String,
      @state_note : String = "",
    )
    end
  end

  struct VerifiedFinding
    include JSON::Serializable

    property fingerprint : String = ""
    property finding : Analysis::ClusteredFinding
    property verification_status : String
    property bug_class : String
    property summary : String
    property states_explored : Int32
    property trace : Array(TraceEvent)

    def initialize(
      @finding : Analysis::ClusteredFinding,
      @verification_status : String,
      @bug_class : String,
      @summary : String,
      @states_explored : Int32,
      @trace : Array(TraceEvent),
      fingerprint : String = "",
    )
      @fingerprint = fingerprint.empty? ? @finding.fingerprint : fingerprint
    end

    def to_human_text : String
      String.build do |io|
        io << "[#{@verification_status}"
        io << ": #{@bug_class}" unless @bug_class.empty?
        io << "] (#{@states_explored} states) #{@finding.rule_id} `#{@finding.state_root}`\n"
        io << "  #{@summary}\n"
        unless @trace.empty?
          io << "  Interleaving trace:\n"
          @trace.each_with_index do |ev, idx|
            note = ev.state_note.empty? ? "" : " [#{ev.state_note}]"
            io << "    #{idx + 1}. [F#{ev.fiber}] #{ev.op}(#{ev.target}) @ #{ev.location} — #{ev.detail}#{note}\n"
          end
        end
        io << "  Suggested fix: #{@finding.suggested_fix}"
      end
    end
  end

  # Bounded deterministic 2-fiber interleaving simulator over CIR.
  #
  # Explores reachable schedules (up to `MAX_STATES`) for each candidate finding's
  # write/conflict witness pair to synthesize the shortest concrete witness trace
  # for lost updates, collection corruption, TOCTOU yield reentrancy, AB-BA
  # deadlocks, and concurrent data races — or refute protected pairs.
  class InterleavingSimulator
    STATUS_PROVEN  = "PROVEN_BUG"
    STATUS_REFUTED = "REFUTED_SAFE"
    STATUS_TRIAGE  = "NEEDS_TRIAGE"

    MAX_STEPS_PER_FIBER =   24
    MAX_STATES          = 4096

    COLLECTION_MUTATING = Analysis::StToMtAuditor::COLLECTION_MUTATING_METHODS
    COLLECTION_READ     = Analysis::StToMtAuditor::COLLECTION_READ_METHODS
    YIELD_CALL_NAMES    = Set{"sleep", "receive", "receive?", "flush", "sync", "wait"}

    private enum OpKind
      AcquireLock
      ReleaseLock
      Read
      WriteAssign
      WriteRmw
      WriteCollection
      ReadCollection
      Yield
    end

    private record SimStep,
      kind : OpKind,
      target : String,
      location : String,
      detail : String

    private struct SimState
      property pc1 : Int32
      property pc2 : Int32
      property locks1 : UInt32
      property locks2 : UInt32
      property ver : Int32
      property f1_read_ver : Int32
      property f2_read_ver : Int32
      property f1_yielded : Bool
      property f2_yielded : Bool
      property f1_pre_yield_acc : Bool
      property f2_pre_yield_acc : Bool
      property f1_post_yield_mod : Bool
      property f2_post_yield_mod : Bool

      def initialize(
        @pc1 : Int32 = 0,
        @pc2 : Int32 = 0,
        @locks1 : UInt32 = 0_u32,
        @locks2 : UInt32 = 0_u32,
        @ver : Int32 = 0,
        @f1_read_ver : Int32 = -1,
        @f2_read_ver : Int32 = -1,
        @f1_yielded : Bool = false,
        @f2_yielded : Bool = false,
        @f1_pre_yield_acc : Bool = false,
        @f2_pre_yield_acc : Bool = false,
        @f1_post_yield_mod : Bool = false,
        @f2_post_yield_mod : Bool = false,
      )
      end
    end

    private record QueueNode,
      state : SimState,
      parent_idx : Int32,
      event : TraceEvent?

    @funcs_by_name : Hash(String, Array(CIR::Function))

    def initialize(@mod : CIR::Module)
      @funcs_by_name = {} of String => Array(CIR::Function)
      @mod.functions.each do |fn|
        (@funcs_by_name[fn.name] ||= [] of CIR::Function) << fn
      end
    end

    def verify_all(findings : Array(Analysis::ClusteredFinding)) : Array(VerifiedFinding)
      findings.map { |f| verify_one(f) }
    end

    def verify_one(finding : Analysis::ClusteredFinding) : VerifiedFinding
      if finding.rule_id == "MT006"
        return verify_lock_cycle(finding)
      end

      target_token = extract_root_token(finding.state_root)
      f1_fn = find_matching_function(finding.witness_write)
      f2_fn = find_matching_function(finding.witness_conflict)

      used_synthetic = f1_fn.nil? || f2_fn.nil?

      same_fn_distinct_line = !!(finding.rule_id != "MT005" && f1_fn && f2_fn && f1_fn.id == f2_fn.id && finding.witness_write.line != finding.witness_conflict.line)

      steps1 = if fn = f1_fn
                 extract_fiber_steps(fn, finding.witness_write.line, target_token, finding.locks_on_write, is_write_fallback: true, is_mt005: finding.rule_id == "MT005", state_root: finding.state_root, anchor_line: same_fn_distinct_line ? finding.witness_write.line : nil)
               else
                 synthetic_steps(finding.witness_write, finding.state_root, finding.locks_on_write, finding.rule_id, is_writer: true)
               end

      steps2 = if fn = f2_fn
                 extract_fiber_steps(fn, finding.witness_conflict.line, target_token, finding.locks_on_read, is_write_fallback: false, is_mt005: finding.rule_id == "MT005", state_root: finding.state_root, anchor_line: same_fn_distinct_line ? finding.witness_conflict.line : nil)
               else
                 synthetic_steps(finding.witness_conflict, finding.state_root, finding.locks_on_read, finding.rule_id, is_writer: false)
               end

      if finding.rule_id == "MT007" && f1_fn && steps1.none? { |s| write_op?(s.kind) }
        return VerifiedFinding.new(
          finding: finding,
          verification_status: STATUS_TRIAGE,
          bug_class: "",
          summary: "Monitor contract violation: field accessed without declared @[GuardedBy] lock (read-only site).",
          states_explored: 0,
          trace: [] of TraceEvent,
        )
      end

      if steps1.none? { |s| access_op?(s.kind) }
        steps1 = synthetic_steps(finding.witness_write, finding.state_root, finding.locks_on_write, finding.rule_id, is_writer: true)
        used_synthetic = true
      end
      if steps2.none? { |s| access_op?(s.kind) }
        steps2 = synthetic_steps(finding.witness_conflict, finding.state_root, finding.locks_on_read, finding.rule_id, is_writer: false)
        used_synthetic = true
      end

      steps1 = cap_steps(steps1, MAX_STEPS_PER_FIBER)
      steps2 = cap_steps(steps2, MAX_STEPS_PER_FIBER)

      cooperative = finding.context_mode == "Concurrent"
      is_parallel = !cooperative && finding.context_mode != "Isolated"

      status, bug_class, summary, explored, trace = run_bfs(
        finding: finding,
        steps1: steps1,
        steps2: steps2,
        is_parallel: is_parallel,
        cooperative_mode: cooperative,
        check_deadlock: false,
      )

      if status == STATUS_REFUTED && used_synthetic
        status = STATUS_TRIAGE
        summary = "Insufficient CIR witness body to prove or refute schedule safety."
      elsif status == STATUS_REFUTED && is_parallel &&
            finding.locks_on_write.empty? && finding.locks_on_read.empty? &&
            !both_sides_acquire_common_lock?(steps1, steps2)
        status = STATUS_TRIAGE
        summary = "Unsynchronized parallel finding cannot be refuted safe without a common lock protecting both accesses (#{explored} states explored)."
      end

      VerifiedFinding.new(
        finding: finding,
        verification_status: status,
        bug_class: bug_class,
        summary: summary,
        states_explored: explored,
        trace: trace,
      )
    end

    private def both_sides_acquire_common_lock?(steps1 : Array(SimStep), steps2 : Array(SimStep)) : Bool
      locks1 = steps1.select { |s| s.kind == OpKind::AcquireLock }.map(&.target).to_set
      return false if locks1.empty?
      steps2.any? { |s| s.kind == OpKind::AcquireLock && locks1.includes?(s.target) }
    end

    private def verify_lock_cycle(finding : Analysis::ClusteredFinding) : VerifiedFinding
      parts = finding.state_root.split('#', 2).last.split("->").map(&.strip)
      lock_a = parts[0]? || "@lock_a"
      lock_b = parts[1]? || "@lock_b"

      f1_fn = find_matching_function(finding.witness_write)
      f2_fn = find_matching_function(finding.witness_conflict)

      steps1 = f1_fn ? extract_lock_steps(f1_fn) : [] of SimStep
      steps2 = f2_fn ? extract_lock_steps(f2_fn) : [] of SimStep

      # Ensure we actually have a lock-order witness; fall back cleanly to NEEDS_TRIAGE if one side
      # was broken across spawn (e.g., false positive cycle).
      if !contains_pair_order?(steps1, lock_a, lock_b) && !contains_pair_order?(steps1, lock_b, lock_a)
        return VerifiedFinding.new(
          finding: finding,
          verification_status: STATUS_TRIAGE,
          bug_class: "",
          summary: "Could not confirm same-fiber acquisition of `#{lock_a}` and `#{lock_b}` in `#{finding.witness_write.method}`.",
          states_explored: 0,
          trace: [] of TraceEvent,
        )
      end
      if !contains_pair_order?(steps2, lock_a, lock_b) && !contains_pair_order?(steps2, lock_b, lock_a)
        return VerifiedFinding.new(
          finding: finding,
          verification_status: STATUS_TRIAGE,
          bug_class: "",
          summary: "Could not confirm same-fiber acquisition of `#{lock_a}` and `#{lock_b}` in `#{finding.witness_conflict.method}`.",
          states_explored: 0,
          trace: [] of TraceEvent,
        )
      end

      status, bug_class, summary, explored, trace = run_bfs(
        finding: finding,
        steps1: cap_steps(steps1, MAX_STEPS_PER_FIBER),
        steps2: cap_steps(steps2, MAX_STEPS_PER_FIBER),
        is_parallel: true,
        cooperative_mode: false,
        check_deadlock: true,
      )

      VerifiedFinding.new(
        finding: finding,
        verification_status: status,
        bug_class: bug_class,
        summary: summary,
        states_explored: explored,
        trace: trace,
      )
    end

    private def contains_pair_order?(steps : Array(SimStep), first : String, second : String) : Bool
      held = [] of String
      steps.each do |s|
        if s.kind == OpKind::AcquireLock
          return true if s.target == second && held.includes?(first)
          held << s.target
        elsif s.kind == OpKind::ReleaseLock
          idx = held.rindex(s.target)
          held.delete_at(idx) if idx
        end
      end
      false
    end

    private def extract_lock_steps(fn : CIR::Function) : Array(SimStep)
      acc = [] of SimStep
      walk_lock_stmts(fn, fn.body, acc)
      acc
    end

    private def walk_lock_stmts(fn : CIR::Function, stmts : Array(CIR::Stmt), acc : Array(SimStep)) : Nil
      stmts.each do |s|
        if s.kind == "spawn"
          # Spawned fiber runs independently and cannot induce same-fiber nested lock edges.
          next
        end
        if s.kind == "sync"
          lock = Analysis::LockGraph.normalize_lock_name(s.lock_name || "@lock")
          loc = "#{short_file(s.span.file)}:#{s.span.line}"
          acc << SimStep.new(OpKind::AcquireLock, lock, loc, "acquire `#{lock}` in `#{fn.name}`")
          walk_lock_stmts(fn, s.body, acc)
          acc << SimStep.new(OpKind::ReleaseLock, lock, loc, "release `#{lock}` in `#{fn.name}`")
          next
        end
        walk_lock_expr(fn, s.cond.not_nil!, acc) if s.cond
        walk_lock_expr(fn, s.expr.not_nil!, acc) if s.expr
        walk_lock_stmts(fn, s.body, acc)
        walk_lock_stmts(fn, s.else_body, acc)
        walk_lock_stmts(fn, s.ensure_body, acc)
      end
    end

    private def walk_lock_expr(fn : CIR::Function, expr : CIR::Expr, acc : Array(SimStep)) : Nil
      return if expr.kind == "call" && expr.name == "spawn"
      walk_lock_expr(fn, expr.target.not_nil!, acc) if expr.target
      expr.args.each { |a| walk_lock_expr(fn, a, acc) }
      walk_lock_stmts(fn, expr.inlined_block.not_nil!, acc) if expr.inlined_block
    end

    private def run_bfs(
      finding : Analysis::ClusteredFinding,
      steps1 : Array(SimStep),
      steps2 : Array(SimStep),
      is_parallel : Bool,
      cooperative_mode : Bool,
      check_deadlock : Bool,
    ) : Tuple(String, String, String, Int32, Array(TraceEvent))
      lock_names = [] of String
      (steps1 + steps2).each do |s|
        if (s.kind == OpKind::AcquireLock || s.kind == OpKind::ReleaseLock) && !lock_names.includes?(s.target)
          lock_names << s.target if lock_names.size < 31
        end
      end
      lock_bit = {} of String => UInt32
      lock_names.each_with_index { |n, i| lock_bit[n] = (1_u32 << i) }

      init = SimState.new
      queue = [QueueNode.new(init, -1, nil)]
      visited = Set(SimState).new
      visited << init
      head = 0
      explored = 0

      both_rmw = steps1.any? { |s| s.kind == OpKind::WriteRmw } && steps2.any? { |s| s.kind == OpKind::WriteRmw }

      while head < queue.size && explored < MAX_STATES
        node = queue[head]
        cur = node.state
        explored += 1

        # 1. Check immediate parallel race between next pending steps of F1 and F2.
        if is_parallel && !check_deadlock && cur.pc1 < steps1.size && cur.pc2 < steps2.size
          s1 = steps1[cur.pc1]
          s2 = steps2[cur.pc2]
          if race = classify_simultaneous_race(s1, s2, cur.locks1, cur.locks2, finding.state_root, both_rmw)
            bug_class, detail = race
            trace = reconstruct_trace(queue, head)
            trace << TraceEvent.new(1, cur.pc1, s1.kind.to_s, s1.target, s1.location, s1.detail, "CONFLICT")
            trace << TraceEvent.new(2, cur.pc2, s2.kind.to_s, s2.target, s2.location, s2.detail, bug_class)
            return {STATUS_PROVEN, bug_class, detail, explored, trace}
          end
        end

        # 2. Check AB-BA deadlock (both fibers still have work and both are blocked on AcquireLock).
        f1_can, f1_blocked_on = can_step?(steps1, cur.pc1, cur.locks2, lock_bit)
        f2_can, f2_blocked_on = can_step?(steps2, cur.pc2, cur.locks1, lock_bit)
        if check_deadlock && cur.pc1 < steps1.size && cur.pc2 < steps2.size && !f1_can && !f2_can && f1_blocked_on && f2_blocked_on
          trace = reconstruct_trace(queue, head)
          s1 = steps1[cur.pc1]
          s2 = steps2[cur.pc2]
          trace << TraceEvent.new(1, cur.pc1, "WaitLock", f1_blocked_on, s1.location, "blocked waiting for `#{f1_blocked_on}` held by F2", "DEADLOCK")
          trace << TraceEvent.new(2, cur.pc2, "WaitLock", f2_blocked_on, s2.location, "blocked waiting for `#{f2_blocked_on}` held by F1", "DEADLOCK")
          return {STATUS_PROVEN, "PROVEN_ABBA_DEADLOCK", "F1 waits on `#{f1_blocked_on}` while F2 waits on `#{f2_blocked_on}` — circular deadlock.", explored, trace}
        end

        # In cooperative mode, only switch fibers at Yield or completion (unless blocked on a lock).
        allow_f1 = f1_can
        allow_f2 = f2_can
        if cooperative_mode && !check_deadlock
          # Always allow scheduling whichever fiber can advance; yield/unlock transitions create switches naturally.
          # Restrict preemption only when neither fiber has yielded yet isn't needed if we allow switches right after Yield.
          if cur.pc1 > 0 && cur.pc1 < steps1.size && steps1[cur.pc1 - 1].kind != OpKind::Yield && f1_can && cur.pc2 == 0
            allow_f2 = false
          end
        end

        [{1, allow_f1}, {2, allow_f2}].each do |fiber, allowed|
          next unless allowed
          pc = fiber == 1 ? cur.pc1 : cur.pc2
          steps = fiber == 1 ? steps1 : steps2
          next if pc >= steps.size
          step = steps[pc]
          next_state, note, proven = advance_state(cur, fiber, step, lock_bit, finding.state_root)
          ev = TraceEvent.new(fiber, pc, step.kind.to_s, step.target, step.location, step.detail, note)
          if proven
            bug_class, detail = proven
            trace = reconstruct_trace(queue, head)
            trace << ev
            return {STATUS_PROVEN, bug_class, detail, explored, trace}
          end
          if visited.add?(next_state)
            queue << QueueNode.new(next_state, head, ev)
          end
        end

        head += 1
      end

      if head < queue.size
        {STATUS_TRIAGE, "", "State budget (#{MAX_STATES}) exhausted before proving or refuting all schedules.", explored, [] of TraceEvent}
      elsif check_deadlock
        {STATUS_REFUTED, "", "No AB-BA deadlock reachable within extracted lock order traces.", explored, [] of TraceEvent}
      else
        {STATUS_REFUTED, "", "All #{explored} reachable 2-fiber interleavings preserved mutual exclusion on `#{finding.state_root}`.", explored, [] of TraceEvent}
      end
    end

    private def can_step?(steps : Array(SimStep), pc : Int32, other_locks : UInt32, lock_bit : Hash(String, UInt32)) : Tuple(Bool, String?)
      return {false, nil} if pc >= steps.size
      s = steps[pc]
      if s.kind == OpKind::AcquireLock
        bit = lock_bit[s.target]? || 0_u32
        return {false, s.target} if bit != 0_u32 && (other_locks & bit) != 0_u32
      end
      {true, nil}
    end

    private def advance_state(
      cur : SimState,
      fiber : Int32,
      step : SimStep,
      lock_bit : Hash(String, UInt32),
      state_root : String,
    ) : Tuple(SimState, String, Tuple(String, String)?)
      ns = cur
      note = ""
      proven : Tuple(String, String)? = nil

      if fiber == 1
        ns.pc1 += 1
      else
        ns.pc2 += 1
      end

      case step.kind
      when OpKind::AcquireLock
        bit = lock_bit[step.target]? || 0_u32
        if fiber == 1
          ns.locks1 |= bit
        else
          ns.locks2 |= bit
        end
        note = "holds #{step.target}"
      when OpKind::ReleaseLock
        bit = lock_bit[step.target]? || 0_u32
        if fiber == 1
          ns.locks1 &= ~bit
        else
          ns.locks2 &= ~bit
        end
        note = "released #{step.target}"
      when OpKind::Yield
        if fiber == 1
          ns.f1_yielded = true
        else
          ns.f2_yielded = true
        end
        note = "yield point"
      when OpKind::Read, OpKind::ReadCollection
        if fiber == 1
          ns.f1_read_ver = ns.ver
          if ns.f1_yielded && ns.f1_post_yield_mod
            proven = {"PROVEN_TOCTOU_YIELD_REENTRANCY", "F1 suspended at a yield point while F2 mutated `#{state_root}`, then F1 resumed with stale state."}
            note = "TOCTOU stale read"
          else
            ns.f1_pre_yield_acc = true unless ns.f1_yielded
            note = "read v#{ns.ver}"
          end
        else
          ns.f2_read_ver = ns.ver
          if ns.f2_yielded && ns.f2_post_yield_mod
            proven = {"PROVEN_TOCTOU_YIELD_REENTRANCY", "F2 suspended at a yield point while F1 mutated `#{state_root}`, then F2 resumed with stale state."}
            note = "TOCTOU stale read"
          else
            ns.f2_pre_yield_acc = true unless ns.f2_yielded
            note = "read v#{ns.ver}"
          end
        end
      when OpKind::WriteRmw
        old_ver = ns.ver
        read_ver = fiber == 1 ? ns.f1_read_ver : ns.f2_read_ver
        other_read_ver = fiber == 1 ? ns.f2_read_ver : ns.f1_read_ver
        if other_read_ver >= 0 && other_read_ver == old_ver
          # Wait until the other fiber also commits RMW — mark stale via version bump.
        end
        if read_ver >= 0 && read_ver < old_ver
          proven = {"PROVEN_LOST_UPDATE", "F#{fiber} committed a read-modify-write based on stale version v#{read_ver} (current v#{old_ver}) on `#{state_root}`."}
          note = "LOST UPDATE (read v#{read_ver}, now v#{old_ver})"
        else
          ns.ver += 1
          if fiber == 1
            ns.f1_read_ver = -1
            ns.f2_post_yield_mod = true if ns.f2_pre_yield_acc && ns.f2_yielded
          else
            ns.f2_read_ver = -1
            ns.f1_post_yield_mod = true if ns.f1_pre_yield_acc && ns.f1_yielded
          end
          note = "rmw v#{old_ver}->v#{ns.ver}"
        end
      when OpKind::WriteAssign, OpKind::WriteCollection
        old_ver = ns.ver
        ns.ver += 1
        if fiber == 1
          if ns.f1_yielded && ns.f1_post_yield_mod
            proven = {"PROVEN_TOCTOU_YIELD_REENTRANCY", "F1 suspended at a yield point while F2 mutated `#{state_root}`, then F1 overwrote/mutated `#{state_root}`."}
            note = "TOCTOU overwrite"
          else
            ns.f1_pre_yield_acc = true unless ns.f1_yielded
            ns.f2_post_yield_mod = true if ns.f2_pre_yield_acc && ns.f2_yielded
            note = "write v#{old_ver}->v#{ns.ver}"
          end
        else
          if ns.f2_yielded && ns.f2_post_yield_mod
            proven = {"PROVEN_TOCTOU_YIELD_REENTRANCY", "F2 suspended at a yield point while F1 mutated `#{state_root}`, then F2 overwrote/mutated `#{state_root}`."}
            note = "TOCTOU overwrite"
          else
            ns.f2_pre_yield_acc = true unless ns.f2_yielded
            ns.f1_post_yield_mod = true if ns.f1_pre_yield_acc && ns.f1_yielded
            note = "write v#{old_ver}->v#{ns.ver}"
          end
        end
      end

      {ns, note, proven}
    end

    private def classify_simultaneous_race(
      s1 : SimStep,
      s2 : SimStep,
      locks1 : UInt32,
      locks2 : UInt32,
      state_root : String,
      both_rmw : Bool = false,
    ) : Tuple(String, String)?
      return nil unless access_op?(s1.kind) && access_op?(s2.kind)
      return nil if s1.target != s2.target
      return nil unless (locks1 & locks2) == 0_u32
      w1 = write_op?(s1.kind)
      w2 = write_op?(s2.kind)
      return nil unless w1 || w2

      if s1.kind == OpKind::WriteCollection || s2.kind == OpKind::WriteCollection
        {"PROVEN_COLLECTION_CORRUPTION", "Concurrent unsynchronized mutation and access on collection `#{state_root}` with no common lock held."}
      elsif s1.kind == OpKind::WriteRmw && s2.kind == OpKind::WriteRmw
        {"PROVEN_LOST_UPDATE", "Concurrent unsynchronized read-modify-write on `#{state_root}` can lose updates under parallel execution."}
      elsif both_rmw && ((s1.kind == OpKind::Read && s2.kind == OpKind::WriteRmw) || (s1.kind == OpKind::WriteRmw && s2.kind == OpKind::Read))
        nil
      else
        {"PROVEN_CONCURRENT_DATA_RACE", "Simultaneous conflicting access on `#{state_root}` with disjoint lock sets under parallel execution."}
      end
    end

    private def access_op?(k : OpKind) : Bool
      k.in?(OpKind::Read, OpKind::WriteAssign, OpKind::WriteRmw, OpKind::WriteCollection, OpKind::ReadCollection)
    end

    private def write_op?(k : OpKind) : Bool
      k.in?(OpKind::WriteAssign, OpKind::WriteRmw, OpKind::WriteCollection)
    end

    private def reconstruct_trace(queue : Array(QueueNode), idx : Int32) : Array(TraceEvent)
      events = [] of TraceEvent
      cur = idx
      while cur >= 0
        if ev = queue[cur].event
          events << ev
        end
        cur = queue[cur].parent_idx
      end
      events.reverse
    end

    private def extract_root_token(state_root : String) : String
      if idx = state_root.index('#')
        state_root[(idx + 1)..]
      elsif idx = state_root.index("::@@")
        state_root[(idx + 2)..]
      elsif idx = state_root.rindex(':')
        state_root[(idx + 1)..]
      else
        state_root
      end
    end

    private def find_matching_function(site : Analysis::WitnessSite) : CIR::Function?
      cands = @funcs_by_name[site.method]?
      return nil unless cands && !cands.empty?
      return cands.first if cands.size == 1

      site_base = File.basename(site.file)
      same_file = cands.select do |fn|
        fn.span.file.ends_with?(site.file) || File.basename(fn.span.file) == site_base
      end
      pool = same_file.empty? ? cands : same_file
      pool.min_by { |fn| (fn.span.line - site.line).abs }
    end

    private def extract_fiber_steps(
      fn : CIR::Function,
      target_line : Int32,
      token : String,
      inherited_locks : Array(String),
      is_write_fallback : Bool,
      is_mt005 : Bool,
      state_root : String = "",
      anchor_line : Int32? = nil,
    ) : Array(SimStep)
      raw = [] of SimStep
      explicit_locks = Set(String).new
      only_in_callbacks = fn.id == "<main>" && state_root.starts_with?("<main>:")
      walk_sim_stmts(fn, fn.body, token, raw, explicit_locks, is_mt005, in_callback: !only_in_callbacks)

      if al = anchor_line
        anchored_suffix = ":#{al}"
        has_anchored_access = raw.any? { |s| access_op?(s.kind) && s.location.ends_with?(anchored_suffix) }
        if has_anchored_access
          raw = raw.select do |s|
            s.kind.in?(OpKind::AcquireLock, OpKind::ReleaseLock) ||
              (is_mt005 && s.kind == OpKind::Yield) ||
              s.location.ends_with?(anchored_suffix)
          end
        end
      end

      # Wrap with inherited locks that weren't already explicitly acquired in fn.body.
      missing = inherited_locks.map { |l| Analysis::LockGraph.normalize_lock_name(l) }.reject { |l| explicit_locks.includes?(l) }.uniq
      unless missing.empty?
        loc = "#{short_file(fn.span.file)}:#{target_line}"
        prefix = missing.map { |l| SimStep.new(OpKind::AcquireLock, l, loc, "inherited lock `#{l}`") }
        suffix = missing.reverse.map { |l| SimStep.new(OpKind::ReleaseLock, l, loc, "release inherited `#{l}`") }
        raw = prefix + raw + suffix
      end

      # Remove redundant consecutive yields.
      compacted = [] of SimStep
      raw.each do |s|
        next if s.kind == OpKind::Yield && compacted.last?.try(&.kind) == OpKind::Yield
        compacted << s
      end
      compacted
    end

    private def walk_sim_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      token : String,
      acc : Array(SimStep),
      explicit_locks : Set(String),
      is_mt005 : Bool,
      in_callback : Bool = true,
    ) : Nil
      stmts.each do |s|
        case s.kind
        when "sync"
          lock = Analysis::LockGraph.normalize_lock_name(s.lock_name || "@lock")
          explicit_locks << lock
          loc = "#{short_file(s.span.file)}:#{s.span.line}"
          acc << SimStep.new(OpKind::AcquireLock, lock, loc, "acquire `#{lock}`") if in_callback
          walk_sim_stmts(fn, s.body, token, acc, explicit_locks, is_mt005, in_callback: in_callback)
          acc << SimStep.new(OpKind::ReleaseLock, lock, loc, "release `#{lock}`") if in_callback
          next
        when "spawn"
          walk_sim_stmts(fn, s.body, token, acc, explicit_locks, is_mt005, in_callback: true)
          next
        when "assign", "ivar_assign"
          if in_callback && (t = s.target) && matches_token?(t, token)
            loc = "#{short_file(s.span.file)}:#{s.span.line}"
            if expr_references_token?(s.expr, token)
              acc << SimStep.new(OpKind::Read, token, loc, "read `#{token}` for update in `#{fn.name}`")
              acc << SimStep.new(OpKind::WriteRmw, token, loc, "commit RMW on `#{token}` in `#{fn.name}`")
            else
              acc << SimStep.new(OpKind::WriteAssign, token, loc, "write `#{token}` in `#{fn.name}`")
            end
          elsif e = s.expr
            walk_sim_expr(fn, e, token, acc, explicit_locks, is_mt005, in_callback: in_callback)
          end
          next
        end

        walk_sim_expr(fn, s.cond.not_nil!, token, acc, explicit_locks, is_mt005, in_callback: in_callback) if s.cond
        walk_sim_expr(fn, s.expr.not_nil!, token, acc, explicit_locks, is_mt005, in_callback: in_callback) if s.expr
        walk_sim_stmts(fn, s.body, token, acc, explicit_locks, is_mt005, in_callback: in_callback)
        walk_sim_stmts(fn, s.else_body, token, acc, explicit_locks, is_mt005, in_callback: in_callback)
        walk_sim_stmts(fn, s.ensure_body, token, acc, explicit_locks, is_mt005, in_callback: in_callback)
      end
    end

    private def walk_sim_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      token : String,
      acc : Array(SimStep),
      explicit_locks : Set(String),
      is_mt005 : Bool,
      in_callback : Bool = true,
    ) : Nil
      loc = "#{short_file(expr.span.file)}:#{expr.span.line}"
      case expr.kind
      when "ivar", "cvar", "global", "var"
        if in_callback && (n = expr.name) && matches_token?(n, token)
          acc << SimStep.new(OpKind::Read, token, loc, "read `#{token}` in `#{fn.name}`")
        end
        return
      when "proc_literal"
        if blk = expr.inlined_block
          walk_sim_stmts(fn, blk, token, acc, explicit_locks, is_mt005, in_callback: true)
        end
        return
      when "call", "prim"
        mname = expr.name || ""
        recv = expr.target || (expr.kind == "prim" ? expr.args.first? : nil)
        is_shl_mut = mname == "<<" || expr.op == CIR::PrimOp::CrystalShl
        recv_matches = recv && (
          ((rn = recv.name) && matches_token?(rn, token)) ||
          (is_shl_mut && recv.kind == "call" && recv.args.empty? && (rn = recv.name) && rn.lstrip('@') == token.lstrip('@'))
        )
        if in_callback && recv_matches
          if COLLECTION_MUTATING.includes?(mname) || is_shl_mut
            acc << SimStep.new(OpKind::WriteCollection, token, loc, "`#{token}.#{mname}` in `#{fn.name}`")
          elsif COLLECTION_READ.includes?(mname)
            acc << SimStep.new(OpKind::ReadCollection, token, loc, "`#{token}.#{mname}` in `#{fn.name}`")
          end
        elsif recv
          walk_sim_expr(fn, recv, token, acc, explicit_locks, is_mt005, in_callback: in_callback)
        end
        arg_list = (expr.kind == "prim" && expr.target.nil? && recv) ? expr.args[1..] : expr.args
        arg_list.each { |a| walk_sim_expr(fn, a, token, acc, explicit_locks, is_mt005, in_callback: in_callback) }
        if blk = expr.inlined_block
          cb_entered = in_callback || (expr.kind == "call" && (mname == "spawn" || Analysis::ExecutionContextAnalyzer::CONCURRENT_CALLBACK_METHODS.includes?(mname)))
          walk_sim_stmts(fn, blk, token, acc, explicit_locks, is_mt005, in_callback: cb_entered)
        end
        if in_callback && expr.kind == "call" &&
           (YIELD_CALL_NAMES.includes?(mname) ||
           (mname == "yield" && recv.try(&.name) == "Fiber") ||
           (mname == "send" && (recv.try(&.type_name) || "").includes?("Channel")))
          acc << SimStep.new(OpKind::Yield, mname, loc, "call `#{mname}` may yield")
        end
        return
      end

      walk_sim_expr(fn, expr.target.not_nil!, token, acc, explicit_locks, is_mt005, in_callback: in_callback) if expr.target
      expr.args.each { |a| walk_sim_expr(fn, a, token, acc, explicit_locks, is_mt005, in_callback: in_callback) }
      walk_sim_stmts(fn, expr.inlined_block.not_nil!, token, acc, explicit_locks, is_mt005, in_callback: in_callback) if expr.inlined_block
    end

    private def matches_token?(name : String, token : String) : Bool
      return true if name == token
      return true if name.lstrip('@') == token.lstrip('@') && name.starts_with?('@') == token.starts_with?('@')
      false
    end

    private def expr_references_token?(expr : CIR::Expr?, token : String) : Bool
      return false unless e = expr
      return true if (n = e.name) && matches_token?(n, token) && e.kind.in?("ivar", "cvar", "global", "var")
      return true if expr_references_token?(e.target, token)
      return true if e.args.any? { |a| expr_references_token?(a, token) }
      if blk = e.inlined_block
        return true if blk.any? { |s| expr_references_token?(s.expr, token) || expr_references_token?(s.cond, token) }
      end
      false
    end

    private def synthetic_steps(
      site : Analysis::WitnessSite,
      state_root : String,
      locks : Array(String),
      rule_id : String,
      is_writer : Bool,
    ) : Array(SimStep)
      token = extract_root_token(state_root)
      loc = "#{short_file(site.file)}:#{site.line}"
      steps = [] of SimStep
      locks.each do |l|
        nl = Analysis::LockGraph.normalize_lock_name(l)
        steps << SimStep.new(OpKind::AcquireLock, nl, loc, "acquire `#{nl}`")
      end
      if rule_id == "MT002"
        kind = is_writer ? OpKind::WriteCollection : OpKind::ReadCollection
        steps << SimStep.new(kind, token, loc, "#{is_writer ? "mutate" : "read"} collection `#{token}` in `#{site.method}`")
      elsif rule_id == "MT005"
        steps << SimStep.new(is_writer ? OpKind::WriteAssign : OpKind::Read, token, loc, "access `#{token}` in `#{site.method}`")
        steps << SimStep.new(OpKind::Yield, "fiber", loc, "intervening yield") if is_writer
        steps << SimStep.new(OpKind::WriteAssign, token, loc, "re-access `#{token}` after yield") if is_writer
      else
        steps << SimStep.new(is_writer ? OpKind::WriteAssign : OpKind::Read, token, loc, "#{is_writer ? "write" : "read"} `#{token}` in `#{site.method}`")
      end
      locks.reverse.each do |l|
        nl = Analysis::LockGraph.normalize_lock_name(l)
        steps << SimStep.new(OpKind::ReleaseLock, nl, loc, "release `#{nl}`")
      end
      steps
    end

    private def cap_steps(steps : Array(SimStep), limit : Int32) : Array(SimStep)
      return steps if steps.size <= limit
      steps[0...limit]
    end

    private def short_file(path : String) : String
      return path if path.size <= 64
      File.basename(path)
    end
  end
end
