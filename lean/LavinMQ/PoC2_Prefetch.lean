import CrystalPrelude
import CrystalStd

/-!
# PoC #2: `AMQP::Consumer` / `AMQP::Channel` Prefetch, `@has_capacity`, and `Deque` Monotonicity

Models:
1. `src/lavinmq/amqp/consumer.cr:215-264` (`wait_for_capacity`, `accepts?`, `deliver`, `ack`,
   `reject`):
   - Baseline two-step model separating `@unacked` atomic updates from `@has_capacity.set(...)`.
   - Proves `baseline_toctou_stall_trace` demonstrating a reachable quiescent stall state
     (`hasCapacity = false ∧ unacked < prefetchCount`, `lukas8219/lavinmq#1` item 6) where
     neither `ack` nor `reject` can run to signal `@has_capacity`.
2. Synchronized isolated state machine (`SyncPrefetchState`):
   - Fields: `prefetchCount`, `unacked`, `hasCapacity`, `delivered`, `acked`
     (where `acked` tracks settled deliveries: both `ack` and `reject`, matching
     `consumer.cr:256-264`).
   - Atomic `deliver`, `ack`, `reject` transitions preserving:
     `unacked ≤ prefetchCount ∧ (hasCapacity = true ↔ unacked < prefetchCount) ∧ delivered = acked + unacked`.
   - Proves `sync_deliver_preserves_inv`, `sync_ack_preserves_inv`, `sync_reject_preserves_inv`,
     `sync_step_preserves_inv`, `sync_run_trace_preserves_inv`, `sync_never_stalls`, and
     `sync_no_drop_no_double_count`.
3. `src/lavinmq/amqp/channel.cr:535-572, 714-729, 760-785, 892-942` (`@unacked` deque,
   `bsearch_index`, `restore_unacked`, `basic_recover`, `next_delivery_tag`):
   - Models `UnackedDeque` as `List Nat` with `StrictMonoTags := List.Pairwise (· < ·)`.
   - Models midpoint binary search (`bsearchIndex`) and proves it agrees with `firstGeIndex`
     and locates any member tag exactly on a strictly monotonic deque.
   - Proves `restore_one_preserves_strict_mono`, `restore_unacked_preserves_strict_mono`,
     `push_tag_preserves_strict_mono`, and `delete_at_preserves_strict_mono`.
   - Includes `restore_duplicate_breaks_strict_mono_witness` documenting why delivery tag
     uniqueness is required.
-/

namespace CrystalVerifier.LavinMQ.Prefetch

-- ============================================================================
-- Part 1: Baseline Two-Step `AMQP::Consumer` TOCTOU Stall Trace
-- ============================================================================

section BaselineConsumer

/-- Program counter for the two-step `Consumer#deliver` operation
    (`src/lavinmq/amqp/consumer.cr:235-236`):
    1. `unacked = @unacked.add(1, :relaxed)`
    2. `@has_capacity.set(false) if (unacked + 1) == @prefetch_count` -/
inductive DeliverPC where
  | idle
  | afterAdd (prevUnacked : Nat)
  deriving DecidableEq, Repr

/-- Program counter for the two-step `Consumer#ack` / `Consumer#reject` operation
    (`src/lavinmq/amqp/consumer.cr:257-258`, `262-263`):
    1. `unacked = @unacked.sub(1, :relaxed)`
    2. `@has_capacity.set(true) if unacked == @prefetch_count` -/
inductive AckPC where
  | idle
  | afterSub (prevUnacked : Nat)
  deriving DecidableEq, Repr

/-- Baseline non-atomic consumer state mirroring `@prefetch_count`, `@unacked`,
    and `@has_capacity` in `src/lavinmq/amqp/consumer.cr`. -/
structure BaselineState where
  prefetchCount : Nat
  unacked       : Nat
  hasCapacity   : Bool
  deliverPc     : DeliverPC
  ackPc         : AckPC
  deriving DecidableEq, Repr

/-- Initial consumer state before any delivery (`@unacked = 0`, `@has_capacity = true`
    when bounded prefetch is positive). -/
def BaselineState.init (prefetchCount : Nat) : BaselineState :=
  { prefetchCount := prefetchCount
  , unacked       := 0
  , hasCapacity   := decide (prefetchCount > 0)
  , deliverPc     := .idle
  , ackPc         := .idle }

/-- Atomic micro-steps of the baseline `Consumer` interleaving.
    `ack` and `reject` share the exact same update on `@unacked` and `@has_capacity`. -/
inductive BaselineOp where
  | deliverAdd
  | deliverSetCap
  | ackSub
  | ackSetCap
  | rejectSub
  | rejectSetCap
  deriving DecidableEq, Repr

/-- Single micro-step transition faithfully mirroring `consumer.cr:235-236, 257-258, 262-263`. -/
def BaselineState.step (s : BaselineState) (op : BaselineOp) : Option BaselineState :=
  match op with
  | .deliverAdd =>
    match s.deliverPc with
    | .idle =>
      if s.unacked < s.prefetchCount then
        some { s with unacked := s.unacked + 1, deliverPc := .afterAdd s.unacked }
      else
        none
    | .afterAdd _ => none
  | .deliverSetCap =>
    match s.deliverPc with
    | .afterAdd prev =>
      let cap := if prev + 1 == s.prefetchCount then false else s.hasCapacity
      some { s with hasCapacity := cap, deliverPc := .idle }
    | .idle => none
  | .ackSub | .rejectSub =>
    match s.ackPc with
    | .idle =>
      if s.unacked > 0 then
        some { s with unacked := s.unacked - 1, ackPc := .afterSub s.unacked }
      else
        none
    | .afterSub _ => none
  | .ackSetCap | .rejectSetCap =>
    match s.ackPc with
    | .afterSub prev =>
      let cap := if prev == s.prefetchCount then true else s.hasCapacity
      some { s with hasCapacity := cap, ackPc := .idle }
    | .idle => none

/-- Reflexive-transitive reachability under baseline micro-steps. -/
inductive BaselineReachable : BaselineState → BaselineState → Prop where
  | refl (s : BaselineState) : BaselineReachable s s
  | step {s s' s'' : BaselineState} (op : BaselineOp) :
      s.step op = some s' → BaselineReachable s' s'' → BaselineReachable s s''

/-- Concrete 4-step TOCTOU interleaving for `prefetchCount = 1`:
    1. `deliverAdd`: `@unacked` 0 → 1, captures `prev = 0`.
    2. `ackSub`:     `@unacked` 1 → 0, captures `prev = 1`.
    3. `ackSetCap`:  `1 == 1`, sets `@has_capacity := true`.
    4. `deliverSetCap`: `0 + 1 == 1`, overwrites `@has_capacity := false`.

    The resulting state is quiescent (`deliverPc = .idle ∧ ackPc = .idle`), satisfies
    `hasCapacity = false ∧ unacked < prefetchCount`, and has `unacked = 0` so no ack/reject
    can run to restore `@has_capacity`. -/
def toctouStallTrace : List BaselineOp :=
  [.deliverAdd, .ackSub, .ackSetCap, .deliverSetCap]

/-- Demonstrates a reachable permanent-stall state under the baseline two-step `Consumer`
    (`lukas8219/lavinmq#1` item 6). -/
theorem baseline_toctou_stall_trace :
    ∃ s : BaselineState,
      BaselineReachable (BaselineState.init 1) s ∧
      s.hasCapacity = false ∧
      s.unacked < s.prefetchCount ∧
      s.deliverPc = .idle ∧
      s.ackPc = .idle ∧
      s.unacked = 0 := by
  refine ⟨{ prefetchCount := 1
          , unacked       := 0
          , hasCapacity   := false
          , deliverPc     := .idle
          , ackPc         := .idle }, ?_, rfl, by decide, rfl, rfl, rfl⟩
  apply BaselineReachable.step .deliverAdd (s' := { prefetchCount := 1, unacked := 1, hasCapacity := true, deliverPc := .afterAdd 0, ackPc := .idle }) rfl
  apply BaselineReachable.step .ackSub (s' := { prefetchCount := 1, unacked := 0, hasCapacity := true, deliverPc := .afterAdd 0, ackPc := .afterSub 1 }) rfl
  apply BaselineReachable.step .ackSetCap (s' := { prefetchCount := 1, unacked := 0, hasCapacity := true, deliverPc := .afterAdd 0, ackPc := .idle }) rfl
  apply BaselineReachable.step .deliverSetCap rfl
  exact BaselineReachable.refl _

/-- From the stalled state reached by `baseline_toctou_stall_trace`, neither `ack` nor `reject`
    can fire to wake a fiber blocked on `@has_capacity.when_true.receive`. -/
theorem baseline_stall_blocks_ack_wake :
    let stalled : BaselineState :=
      { prefetchCount := 1
      , unacked       := 0
      , hasCapacity   := false
      , deliverPc     := .idle
      , ackPc         := .idle }
    stalled.step .ackSub = none ∧
    stalled.step .ackSetCap = none ∧
    stalled.step .rejectSub = none ∧
    stalled.step .rejectSetCap = none := by
  decide

/-- Helper: reach `unacked = n` from `BaselineState.init pc` via `n` completed deliveries. -/
private theorem baseline_reach_unacked_aux (pc : Nat) (k n : Nat) (hbound : k + n ≤ pc) :
    BaselineReachable
      { prefetchCount := pc
      , unacked       := k
      , hasCapacity   := decide (k < pc)
      , deliverPc     := .idle
      , ackPc         := .idle }
      { prefetchCount := pc
      , unacked       := k + n
      , hasCapacity   := decide (k + n < pc)
      , deliverPc     := .idle
      , ackPc         := .idle } := by
  induction n generalizing k with
  | zero =>
    simpa using BaselineReachable.refl _
  | succ n ih =>
    have hlt : k < pc := by omega
    have hstep1 :
        ({ prefetchCount := pc, unacked := k, hasCapacity := decide (k < pc),
           deliverPc := .idle, ackPc := .idle } : BaselineState).step .deliverAdd =
        some { prefetchCount := pc, unacked := k + 1, hasCapacity := decide (k < pc),
               deliverPc := .afterAdd k, ackPc := .idle } := by
      simp [BaselineState.step, hlt]
    have hstep2 :
        ({ prefetchCount := pc, unacked := k + 1, hasCapacity := decide (k < pc),
           deliverPc := .afterAdd k, ackPc := .idle } : BaselineState).step .deliverSetCap =
        some { prefetchCount := pc, unacked := k + 1, hasCapacity := decide (k + 1 < pc),
               deliverPc := .idle, ackPc := .idle } := by
      simp [BaselineState.step]
      by_cases h : k + 1 = pc
      · simp [h]
      · have hlt' : k + 1 < pc := by omega
        simp [h, hlt, hlt']
    apply BaselineReachable.step .deliverAdd hstep1
    apply BaselineReachable.step .deliverSetCap hstep2
    have hrest := ih (k + 1) (by omega)
    have hadd : k + 1 + n = k + (n + 1) := by omega
    rwa [hadd] at hrest

/-- General TOCTOU stall trace: for every positive `prefetchCount`, a quiescent state with
    `hasCapacity = false ∧ unacked < prefetchCount` is reachable from `BaselineState.init pc`. -/
theorem baseline_toctou_stall_of_pos (pc : Nat) (hpc : pc > 0) :
    ∃ s : BaselineState,
      BaselineReachable (BaselineState.init pc) s ∧
      s.prefetchCount = pc ∧
      s.hasCapacity = false ∧
      s.unacked < s.prefetchCount ∧
      s.deliverPc = .idle ∧
      s.ackPc = .idle := by
  let sMid : BaselineState :=
    { prefetchCount := pc
    , unacked       := pc - 1
    , hasCapacity   := true
    , deliverPc     := .idle
    , ackPc         := .idle }
  let sFinal : BaselineState :=
    { prefetchCount := pc
    , unacked       := pc - 1
    , hasCapacity   := false
    , deliverPc     := .idle
    , ackPc         := .idle }
  have hreach1 : BaselineReachable (BaselineState.init pc) sMid := by
    have h := baseline_reach_unacked_aux pc 0 (pc - 1) (by omega)
    have hcap0 : decide (0 < pc) = true := decide_eq_true hpc
    have hcapm : decide (pc - 1 < pc) = true := decide_eq_true (by omega)
    simpa [BaselineState.init, sMid, hcap0, hcapm, hpc] using h
  have hreach2 : BaselineReachable sMid sFinal := by
    have hlt : pc - 1 < pc := by omega
    have hsub_add : pc - 1 + 1 = pc := by omega
    have h1 : sMid.step .deliverAdd =
        some { prefetchCount := pc, unacked := pc, hasCapacity := true,
               deliverPc := .afterAdd (pc - 1), ackPc := .idle } := by
      simp [BaselineState.step, sMid, hlt, hsub_add]
    have h2 :
        ({ prefetchCount := pc, unacked := pc, hasCapacity := true,
           deliverPc := .afterAdd (pc - 1), ackPc := .idle } : BaselineState).step .ackSub =
        some { prefetchCount := pc, unacked := pc - 1, hasCapacity := true,
               deliverPc := .afterAdd (pc - 1), ackPc := .afterSub pc } := by
      simp [BaselineState.step, hpc]
    have h3 :
        ({ prefetchCount := pc, unacked := pc - 1, hasCapacity := true,
           deliverPc := .afterAdd (pc - 1), ackPc := .afterSub pc } : BaselineState).step .ackSetCap =
        some { prefetchCount := pc, unacked := pc - 1, hasCapacity := true,
               deliverPc := .afterAdd (pc - 1), ackPc := .idle } := by
      simp [BaselineState.step]
    have h4 :
        ({ prefetchCount := pc, unacked := pc - 1, hasCapacity := true,
           deliverPc := .afterAdd (pc - 1), ackPc := .idle } : BaselineState).step .deliverSetCap =
        some sFinal := by
      simp [BaselineState.step, sFinal, hsub_add]
    apply BaselineReachable.step .deliverAdd h1
    apply BaselineReachable.step .ackSub h2
    apply BaselineReachable.step .ackSetCap h3
    apply BaselineReachable.step .deliverSetCap h4
    exact BaselineReachable.refl _
  have htrans : ∀ {a b c}, BaselineReachable a b → BaselineReachable b c → BaselineReachable a c := by
    intro a b c hab hbc
    induction hab with
    | refl _ => exact hbc
    | step op hst _ ih => exact BaselineReachable.step op hst (ih hbc)
  exact ⟨sFinal, htrans hreach1 hreach2, rfl, rfl, by dsimp [sFinal]; omega, rfl, rfl⟩

theorem baseline_toctou_stall_of_pos_nonvacuous : ∃ pc : Nat, pc > 0 :=
  ⟨2, by omega⟩

end BaselineConsumer

-- ============================================================================
-- Part 2: Synchronized Isolated State Machine (`SyncPrefetchState`)
-- ============================================================================

section SyncPrefetch

/-- Synchronized prefetch state machine where `@unacked` and `@has_capacity` are updated
    atomically together with delivery accounting.
    `acked` counts settled (acknowledged or rejected) deliveries, matching
    `src/lavinmq/amqp/consumer.cr:256-264` where `ack` and `reject` perform the same
    consumer-side transition. -/
structure SyncPrefetchState where
  prefetchCount : Nat
  unacked       : Nat
  hasCapacity   : Bool
  delivered     : Nat
  acked         : Nat
  deriving DecidableEq, Repr

/-- Initial synchronized state for a given `prefetchCount`. -/
def SyncPrefetchState.init (prefetchCount : Nat) : SyncPrefetchState :=
  { prefetchCount := prefetchCount
  , unacked       := 0
  , hasCapacity   := decide (0 < prefetchCount)
  , delivered     := 0
  , acked         := 0 }

/-- Atomic `deliver` transition: succeeds only when `unacked < prefetchCount`. -/
def SyncPrefetchState.deliver (s : SyncPrefetchState) : Option SyncPrefetchState :=
  if s.unacked < s.prefetchCount then
    let unacked' := s.unacked + 1
    some { s with
           unacked     := unacked'
           hasCapacity := decide (unacked' < s.prefetchCount)
           delivered   := s.delivered + 1 }
  else
    none

/-- Atomic `ack` transition: succeeds only when `unacked > 0`. -/
def SyncPrefetchState.ack (s : SyncPrefetchState) : Option SyncPrefetchState :=
  if s.unacked > 0 then
    let unacked' := s.unacked - 1
    some { s with
           unacked     := unacked'
           hasCapacity := decide (unacked' < s.prefetchCount)
           acked       := s.acked + 1 }
  else
    none

/-- Atomic `reject` transition: settles one unacked delivery atomically, matching
    `Consumer#reject` in `src/lavinmq/amqp/consumer.cr:261-264`. -/
def SyncPrefetchState.reject (s : SyncPrefetchState) : Option SyncPrefetchState :=
  if s.unacked > 0 then
    let unacked' := s.unacked - 1
    some { s with
           unacked     := unacked'
           hasCapacity := decide (unacked' < s.prefetchCount)
           acked       := s.acked + 1 }
  else
    none

/-- Operations supported by `SyncPrefetchState`. -/
inductive SyncOp where
  | deliver
  | ack
  | reject
  deriving DecidableEq, Repr

/-- Single atomic step on `SyncPrefetchState`. -/
def SyncPrefetchState.step (s : SyncPrefetchState) : SyncOp → Option SyncPrefetchState
  | .deliver => s.deliver
  | .ack     => s.ack
  | .reject  => s.reject

/-- Executes a trace of atomic operations, keeping the state unchanged on disabled steps. -/
def SyncPrefetchState.runTrace (s : SyncPrefetchState) (ops : List SyncOp) : SyncPrefetchState :=
  ops.foldl (fun st op => (st.step op).getD st) s

/-- Core safety invariant for `SyncPrefetchState`:
    1. `unacked` never exceeds `prefetchCount`.
    2. `hasCapacity` is `true` iff `unacked < prefetchCount`.
    3. Conservation law (no drop, no double-count): `delivered = acked + unacked`. -/
def SyncInv (s : SyncPrefetchState) : Prop :=
  s.unacked ≤ s.prefetchCount ∧
  (s.hasCapacity = true ↔ s.unacked < s.prefetchCount) ∧
  s.delivered = s.acked + s.unacked

/-- Every initial state satisfies `SyncInv`. -/
theorem sync_init_inv (prefetchCount : Nat) : SyncInv (SyncPrefetchState.init prefetchCount) := by
  refine ⟨Nat.zero_le _, ?_, by simp [SyncPrefetchState.init]⟩
  simp [SyncPrefetchState.init]

/-- Atomic `deliver` preserves `SyncInv`. -/
theorem sync_deliver_preserves_inv (s s' : SyncPrefetchState)
    (hinv : SyncInv s) (hstep : s.deliver = some s') :
    SyncInv s' := by
  rcases hinv with ⟨hbound, _, hcons⟩
  unfold SyncPrefetchState.deliver at hstep
  split at hstep
  · next hlt =>
    injection hstep with hs'
    subst hs'
    refine ⟨by dsimp; omega, ?_, by dsimp; omega⟩
    simp
  · contradiction

theorem sync_deliver_preserves_inv_nonvacuous :
    ∃ s s' : SyncPrefetchState, SyncInv s ∧ s.deliver = some s' := by
  refine ⟨SyncPrefetchState.init 2,
          { prefetchCount := 2, unacked := 1, hasCapacity := true, delivered := 1, acked := 0 },
          sync_init_inv 2, rfl⟩

/-- Atomic `ack` preserves `SyncInv`. -/
theorem sync_ack_preserves_inv (s s' : SyncPrefetchState)
    (hinv : SyncInv s) (hstep : s.ack = some s') :
    SyncInv s' := by
  rcases hinv with ⟨hbound, _, hcons⟩
  unfold SyncPrefetchState.ack at hstep
  split at hstep
  · next hpos =>
    injection hstep with hs'
    subst hs'
    refine ⟨by dsimp; omega, ?_, by dsimp; omega⟩
    simp
  · contradiction

theorem sync_ack_preserves_inv_nonvacuous :
    ∃ s s' : SyncPrefetchState, SyncInv s ∧ s.ack = some s' := by
  let s : SyncPrefetchState :=
    { prefetchCount := 2, unacked := 1, hasCapacity := true, delivered := 1, acked := 0 }
  let s' : SyncPrefetchState :=
    { prefetchCount := 2, unacked := 0, hasCapacity := true, delivered := 1, acked := 1 }
  exact ⟨s, s', ⟨by decide, by simp [s], by decide⟩, rfl⟩

/-- Atomic `reject` preserves `SyncInv`. -/
theorem sync_reject_preserves_inv (s s' : SyncPrefetchState)
    (hinv : SyncInv s) (hstep : s.reject = some s') :
    SyncInv s' := by
  rcases hinv with ⟨hbound, _, hcons⟩
  unfold SyncPrefetchState.reject at hstep
  split at hstep
  · next hpos =>
    injection hstep with hs'
    subst hs'
    refine ⟨by dsimp; omega, ?_, by dsimp; omega⟩
    simp
  · contradiction

theorem sync_reject_preserves_inv_nonvacuous :
    ∃ s s' : SyncPrefetchState, SyncInv s ∧ s.reject = some s' := by
  let s : SyncPrefetchState :=
    { prefetchCount := 2, unacked := 1, hasCapacity := true, delivered := 1, acked := 0 }
  let s' : SyncPrefetchState :=
    { prefetchCount := 2, unacked := 0, hasCapacity := true, delivered := 1, acked := 1 }
  exact ⟨s, s', ⟨by decide, by simp [s], by decide⟩, rfl⟩

/-- Every atomic step (`deliver`, `ack`, or `reject`) preserves `SyncInv`. -/
theorem sync_step_preserves_inv (s s' : SyncPrefetchState) (op : SyncOp)
    (hinv : SyncInv s) (hstep : s.step op = some s') :
    SyncInv s' := by
  cases op with
  | deliver => exact sync_deliver_preserves_inv s s' hinv hstep
  | ack     => exact sync_ack_preserves_inv s s' hinv hstep
  | reject  => exact sync_reject_preserves_inv s s' hinv hstep

theorem sync_step_preserves_inv_nonvacuous :
    ∃ (s s' : SyncPrefetchState) (op : SyncOp), SyncInv s ∧ s.step op = some s' := by
  rcases sync_deliver_preserves_inv_nonvacuous with ⟨s, s', hinv, hstep⟩
  exact ⟨s, s', .deliver, hinv, hstep⟩

/-- Any arbitrary sequence of `deliver`, `ack`, and `reject` operations preserves `SyncInv`. -/
theorem sync_run_trace_preserves_inv (s : SyncPrefetchState) (ops : List SyncOp)
    (hinv : SyncInv s) :
    SyncInv (s.runTrace ops) := by
  induction ops generalizing s with
  | nil => exact hinv
  | cons op rest ih =>
    unfold SyncPrefetchState.runTrace
    simp only [List.foldl_cons]
    cases hst : s.step op with
    | none =>
      simpa [Option.getD] using ih s hinv
    | some s' =>
      simpa [Option.getD] using ih s' (sync_step_preserves_inv s s' op hinv hst)

theorem sync_run_trace_preserves_inv_nonvacuous :
    ∃ (s : SyncPrefetchState) (ops : List SyncOp),
      SyncInv s ∧ ops.length > 0 ∧ s.runTrace ops ≠ s := by
  refine ⟨SyncPrefetchState.init 2, [.deliver, .deliver, .ack, .reject],
          sync_init_inv 2, by decide, ?_⟩
  decide

/-- No-stall property: under `SyncInv`, whenever `unacked < prefetchCount`,
    `hasCapacity` is guaranteed to be `true`. -/
theorem sync_never_stalls (s : SyncPrefetchState)
    (hinv : SyncInv s) (hlt : s.unacked < s.prefetchCount) :
    s.hasCapacity = true :=
  hinv.2.1.mpr hlt

theorem sync_never_stalls_nonvacuous :
    ∃ s : SyncPrefetchState, SyncInv s ∧ s.unacked < s.prefetchCount :=
  ⟨SyncPrefetchState.init 2, sync_init_inv 2, by decide⟩

/-- No-drop, no-double-count conservation law: under `SyncInv`,
    `delivered = acked + unacked` holds unconditionally. -/
theorem sync_no_drop_no_double_count (s : SyncPrefetchState) (hinv : SyncInv s) :
    s.delivered = s.acked + s.unacked :=
  hinv.2.2

theorem sync_no_drop_no_double_count_nonvacuous :
    ∃ s : SyncPrefetchState, SyncInv s ∧ s.delivered > 0 := by
  let s : SyncPrefetchState :=
    { prefetchCount := 2, unacked := 1, hasCapacity := true, delivered := 2, acked := 1 }
  exact ⟨s, ⟨by decide, by simp [s], by decide⟩, by decide⟩

/-- Concrete trace verifying `deliver`, `deliver` (hits capacity), `ack` (restores capacity),
    `reject` (empties unacked) on `prefetchCount = 2`. -/
theorem sync_deliver_ack_reject_concrete :
    (SyncPrefetchState.init 2).runTrace [.deliver, .deliver, .ack, .reject] =
      { prefetchCount := 2, unacked := 0, hasCapacity := true, delivered := 2, acked := 2 } := by
  decide

end SyncPrefetch

-- ============================================================================
-- Part 3: `UnackedDeque` Strict Monotonicity & `bsearch_index`
-- ============================================================================

section UnackedDeque

/-- Models `@unacked` delivery tags (`Array/Deque` of `UInt64` tags) in
    `src/lavinmq/amqp/channel.cr`. -/
abbrev UnackedDeque := List Nat

/-- Strict monotonicity of delivery tags (`tags[i] < tags[j]` for all `i < j`),
    required for `@unacked.bsearch_index` in `channel.cr:542, 561, 724, 1007`. -/
abbrev StrictMonoTags (tags : UnackedDeque) : Prop :=
  tags.Pairwise (· < ·)

/-- Linear specification of the first index `i` where `tags[i] ≥ tag` (or `tags.length` if none),
    matching Crystal's `Deque#bsearch_index { |u, _| u.tag >= tag } || size`. -/
def firstGeIndex (tags : UnackedDeque) (tag : Nat) : Nat :=
  match tags with
  | []     => 0
  | h :: t => if h >= tag then 0 else firstGeIndex t tag + 1

/-- Midpoint binary search loop matching Crystal's `bsearch_index` on `[lo, hi)`. -/
def bsearchLoop (tags : UnackedDeque) (tag lo hi : Nat) : Nat :=
  if _ : lo < hi then
    let mid := lo + (hi - lo) / 2
    match tags[mid]? with
    | some v =>
      if v >= tag then bsearchLoop tags tag lo mid
      else bsearchLoop tags tag (mid + 1) hi
    | none => bsearchLoop tags tag lo mid
  else
    lo
termination_by hi - lo
decreasing_by all_goals omega

/-- Binary search returning the insertion/lookup index for `tag` in `tags`. -/
def bsearchIndex (tags : UnackedDeque) (tag : Nat) : Nat :=
  bsearchLoop tags tag 0 tags.length

/-- Inserts `tag` at index `idx` in `tags`, clamping to the tail if `idx ≥ tags.length`
    (matching `Deque#insert(idx, unack)` when `idx` is `0..size`). -/
def insertAt (tags : UnackedDeque) (idx : Nat) (tag : Nat) : UnackedDeque :=
  match tags, idx with
  | _, 0            => tag :: tags
  | [], _ + 1       => [tag]
  | h :: t, n + 1   => h :: insertAt t n tag

/-- Deletes the element at `idx`, if in bounds (matching `Deque#delete_at(idx)`). -/
def deleteAt (tags : UnackedDeque) (idx : Nat) : UnackedDeque :=
  match tags, idx with
  | [], _           => []
  | _ :: t, 0       => t
  | h :: t, n + 1   => h :: deleteAt t n

/-- Models restoring a single unacked delivery tag into `@unacked`
    (`src/lavinmq/amqp/channel.cr:724-725`). -/
def restoreOne (tags : UnackedDeque) (tag : Nat) : UnackedDeque :=
  insertAt tags (firstGeIndex tags tag) tag

/-- Models restoring a batch of unacked delivery tags (`restore_unacked` in
    `src/lavinmq/amqp/channel.cr:714-729`). -/
def restoreUnacked (tags : UnackedDeque) (toRestore : List Nat) : UnackedDeque :=
  toRestore.foldl restoreOne tags

/-- Models appending a newly allocated delivery tag from `@delivery_tag.add(1, :relaxed)`
    (`src/lavinmq/amqp/channel.cr:893-897`). -/
def pushTag (tags : UnackedDeque) (tag : Nat) : UnackedDeque :=
  tags ++ [tag]

/-- Unfolded characterization of `StrictMonoTags` as index ordering. -/
private theorem strict_mono_lt_of_idx_lt {tags : UnackedDeque} (hmono : StrictMonoTags tags)
    {i j vi vj : Nat} (hij : i < j)
    (hi : tags[i]? = some vi) (hj : tags[j]? = some vj) :
    vi < vj := by
  induction tags generalizing i j with
  | nil => simp at hi
  | cons h t ih =>
    rw [StrictMonoTags, List.pairwise_cons] at hmono
    rcases hmono with ⟨hhead, htail⟩
    cases i with
    | zero =>
      cases j with
      | zero => omega
      | succ j' =>
        simp only [List.getElem?_cons_zero, Option.some.injEq] at hi
        simp only [List.getElem?_cons_succ] at hj
        subst hi
        exact hhead vj (List.mem_of_getElem? hj)
    | succ i' =>
      cases j with
      | zero => omega
      | succ j' =>
        simp only [List.getElem?_cons_succ] at hi hj
        exact ih htail (by omega) hi hj

/-- `bsearchLoop` finds a boundary `res ∈ [lo, hi]` with every element before `res` strictly `< tag`
    and the element at `res` (if `< hi` and in bounds) `≥ tag`. -/
theorem bsearchLoop_spec (tags : UnackedDeque) (tag lo hi : Nat)
    (hmono : StrictMonoTags tags)
    (hle : lo ≤ hi)
    (hhi : hi ≤ tags.length)
    (hleft : ∀ i v, i < lo → tags[i]? = some v → v < tag)
    (hright : ∀ v, tags[hi]? = some v → v ≥ tag) :
    let res := bsearchLoop tags tag lo hi
    lo ≤ res ∧ res ≤ hi ∧
    (∀ i v, i < res → tags[i]? = some v → v < tag) ∧
    (∀ v, tags[res]? = some v → v ≥ tag) := by
  unfold bsearchLoop
  split
  · next hlt =>
    have hmid_lt : lo + (hi - lo) / 2 < tags.length := by omega
    have hsome : ∃ v, tags[lo + (hi - lo) / 2]? = some v := by
      exact ⟨tags[lo + (hi - lo) / 2], by simp [List.getElem?_eq_getElem hmid_lt]⟩
    rcases hsome with ⟨vmid, hvmid⟩
    simp only [hvmid]
    split
    · next hge =>
      have hrec := bsearchLoop_spec tags tag lo (lo + (hi - lo) / 2) hmono
        (by omega) (by omega) hleft
        (by intro v hv; rw [hvmid] at hv; injection hv with heq; subst heq; exact hge)
      rcases hrec with ⟨h1, h2, h3, h4⟩
      exact ⟨h1, by omega, h3, h4⟩
    · next hnotge =>
      have hlt_mid : vmid < tag := by omega
      have hleft' : ∀ i v, i < lo + (hi - lo) / 2 + 1 → tags[i]? = some v → v < tag := by
        intro i v hi_lt hv
        by_cases heq : i = lo + (hi - lo) / 2
        · subst heq; rw [hvmid] at hv; injection hv with hveq; subst hveq; exact hlt_mid
        · by_cases hlt' : i < lo + (hi - lo) / 2
          · have hlt_v := strict_mono_lt_of_idx_lt hmono hlt' hv hvmid
            omega
          · omega
      have hrec := bsearchLoop_spec tags tag (lo + (hi - lo) / 2 + 1) hi hmono
        (by omega) hhi hleft' hright
      rcases hrec with ⟨h1, h2, h3, h4⟩
      exact ⟨by omega, h2, h3, h4⟩
  · next hnotlt =>
    have heq : lo = hi := by omega
    subst heq
    exact ⟨Nat.le_refl _, Nat.le_refl _, hleft, hright⟩
termination_by hi - lo
decreasing_by all_goals omega

theorem bsearchLoop_spec_nonvacuous :
    ∃ (tags : UnackedDeque) (tag lo hi : Nat),
      StrictMonoTags tags ∧ lo ≤ hi ∧ hi ≤ tags.length ∧
      (∀ i v, i < lo → tags[i]? = some v → v < tag) ∧
      (∀ v, tags[hi]? = some v → v ≥ tag) := by
  refine ⟨[1, 3, 5, 7], 5, 0, 4, ?_, by decide, by decide, ?_, ?_⟩
  · decide
  · intro i v h; omega
  · intro v hv; simp at hv

/-- Specification of `firstGeIndex`: satisfies the exact same partition property. -/
private theorem firstGeIndex_spec (tags : UnackedDeque) (tag : Nat) :
    firstGeIndex tags tag ≤ tags.length ∧
    (∀ i v, i < firstGeIndex tags tag → tags[i]? = some v → v < tag) ∧
    (∀ v, tags[firstGeIndex tags tag]? = some v → v ≥ tag) := by
  induction tags with
  | nil =>
    refine ⟨Nat.le_refl 0, ?_, ?_⟩
    · intro i v h; simp [firstGeIndex] at h
    · intro v hv; simp at hv
  | cons h t ih =>
    unfold firstGeIndex
    split
    · next hge =>
      refine ⟨Nat.zero_le _, ?_, ?_⟩
      · intro i v hi; omega
      · intro v hv; simp at hv; subst hv; exact hge
    · next hnotge =>
      have hlt : h < tag := by omega
      rcases ih with ⟨hlen, hleft, hright⟩
      refine ⟨by simp; omega, ?_, ?_⟩
      · intro i v hi hv
        cases i with
        | zero => simp at hv; subst hv; exact hlt
        | succ i' =>
          simp only [List.getElem?_cons_succ] at hv
          exact hleft i' v (by omega) hv
      · intro v hv
        simp only [List.getElem?_cons_succ] at hv
        exact hright v hv

/-- On any `StrictMonoTags` deque, midpoint binary search `bsearchIndex` agrees exactly
    with `firstGeIndex`. -/
theorem bsearch_index_eq_first_ge (tags : UnackedDeque) (tag : Nat)
    (hmono : StrictMonoTags tags) :
    bsearchIndex tags tag = firstGeIndex tags tag := by
  have hb := bsearchLoop_spec tags tag 0 tags.length hmono (Nat.zero_le _) (Nat.le_refl _)
    (fun i _ h => by omega)
    (fun v hv => by simp [List.getElem?_eq_none (Nat.le_refl _)] at hv)
  rcases hb with ⟨_, hble, hbl, hbr⟩
  have hf := firstGeIndex_spec tags tag
  rcases hf with ⟨hfle, hfl, hfr⟩
  unfold bsearchIndex
  by_cases hlt : bsearchLoop tags tag 0 tags.length < firstGeIndex tags tag
  · exfalso
    have hb_lt : bsearchLoop tags tag 0 tags.length < tags.length := by omega
    have hsome : ∃ v, tags[bsearchLoop tags tag 0 tags.length]? = some v :=
      ⟨tags[bsearchLoop tags tag 0 tags.length], by simp [List.getElem?_eq_getElem hb_lt]⟩
    rcases hsome with ⟨v, hv⟩
    have h1 := hbr v hv
    have h2 := hfl _ v hlt hv
    omega
  · by_cases hgt : firstGeIndex tags tag < bsearchLoop tags tag 0 tags.length
    · exfalso
      have hf_lt : firstGeIndex tags tag < tags.length := by omega
      have hsome : ∃ v, tags[firstGeIndex tags tag]? = some v :=
        ⟨tags[firstGeIndex tags tag], by simp [List.getElem?_eq_getElem hf_lt]⟩
      rcases hsome with ⟨v, hv⟩
      have h1 := hfr v hv
      have h2 := hbl _ v hgt hv
      omega
    · omega

theorem bsearch_index_eq_first_ge_nonvacuous :
    ∃ (tags : UnackedDeque) (tag : Nat), StrictMonoTags tags ∧ tag ∈ tags :=
  ⟨[1, 3, 5, 7], 5, by decide, by decide⟩

/-- On any `StrictMonoTags` deque, `bsearchIndex` finds the exact index of any present tag. -/
theorem bsearch_index_finds_member (tags : UnackedDeque) (tag : Nat)
    (hmono : StrictMonoTags tags) (hmem : tag ∈ tags) :
    tags[bsearchIndex tags tag]? = some tag := by
  rw [bsearch_index_eq_first_ge tags tag hmono]
  induction tags with
  | nil => contradiction
  | cons h t ih =>
    rw [StrictMonoTags, List.pairwise_cons] at hmono
    rcases hmono with ⟨hhead, htail⟩
    simp only [List.mem_cons] at hmem
    unfold firstGeIndex
    rcases hmem with rfl | hmem_t
    · simp
    · have hlt : h < tag := hhead tag hmem_t
      have hnotge : ¬ h ≥ tag := by omega
      simp [hnotge, ih htail hmem_t]

theorem bsearch_index_finds_member_nonvacuous :
    ∃ (tags : UnackedDeque) (tag : Nat), StrictMonoTags tags ∧ tag ∈ tags :=
  ⟨[2, 4, 8, 16], 8, by decide, by decide⟩

/-- Structural recursion equation for `restoreOne`. -/
theorem restoreOne_cons (h : Nat) (t : UnackedDeque) (tag : Nat) :
    restoreOne (h :: t) tag =
      if h >= tag then tag :: h :: t else h :: restoreOne t tag := by
  unfold restoreOne firstGeIndex
  by_cases hge : h >= tag
  · simp [hge, insertAt]
  · simp [hge, insertAt]
    cases t <;> rfl

/-- On any `StrictMonoTags` deque, `restoreOne` inserts at the exact `bsearchIndex` position
    (`src/lavinmq/amqp/channel.cr:724-725`). -/
theorem restoreOne_eq_insert_bsearch (tags : UnackedDeque) (tag : Nat)
    (hmono : StrictMonoTags tags) :
    insertAt tags (bsearchIndex tags tag) tag = restoreOne tags tag := by
  rw [bsearch_index_eq_first_ge tags tag hmono]
  rfl

theorem restoreOne_eq_insert_bsearch_nonvacuous :
    ∃ (tags : UnackedDeque) (tag : Nat), StrictMonoTags tags ∧ tag ∉ tags :=
  ⟨[1, 3, 5], 4, by decide, by decide⟩

/-- Membership characterization for `restoreOne`. -/
theorem mem_restoreOne_iff (tags : UnackedDeque) (tag x : Nat) :
    x ∈ restoreOne tags tag ↔ x = tag ∨ x ∈ tags := by
  induction tags with
  | nil =>
    simp [restoreOne, firstGeIndex, insertAt]
  | cons h t ih =>
    rw [restoreOne_cons]
    by_cases hge : h >= tag
    · simp [hge, or_left_comm, or_comm]
    · simp [hge, ih, or_left_comm]

/-- `restoreOne` increases deque length by exactly `1`. -/
theorem length_restoreOne (tags : UnackedDeque) (tag : Nat) :
    (restoreOne tags tag).length = tags.length + 1 := by
  induction tags with
  | nil => rfl
  | cons h t ih =>
    rw [restoreOne_cons]
    by_cases hge : h >= tag
    · simp [hge]
    · simp [hge, ih]

/-- Restoring a fresh delivery tag in sorted `bsearch_index` position preserves strict monotonicity
    (`src/lavinmq/amqp/channel.cr:724-725`). -/
theorem restore_one_preserves_strict_mono (tags : UnackedDeque) (tag : Nat)
    (hmono : StrictMonoTags tags) (hfresh : tag ∉ tags) :
    StrictMonoTags (restoreOne tags tag) := by
  induction tags with
  | nil =>
    simp [StrictMonoTags, restoreOne, firstGeIndex, insertAt]
  | cons h t ih =>
    rw [StrictMonoTags, List.pairwise_cons] at hmono
    rcases hmono with ⟨hhead, htail⟩
    have hne : tag ≠ h := fun heq => hfresh (by simp [heq])
    have hfresh_t : tag ∉ t := fun hm => hfresh (by simp [hm])
    rw [restoreOne_cons]
    by_cases hge : h >= tag
    · simp only [hge, if_true]
      have hlt : tag < h := by omega
      rw [StrictMonoTags, List.pairwise_cons]
      refine ⟨?_, ?_⟩
      · intro y hy
        simp only [List.mem_cons] at hy
        rcases hy with rfl | hyt
        · exact hlt
        · exact Nat.lt_trans hlt (hhead y hyt)
      · rw [List.pairwise_cons]
        exact ⟨hhead, htail⟩
    · simp only [hge, if_false]
      have hlt : h < tag := by omega
      rw [StrictMonoTags, List.pairwise_cons]
      refine ⟨?_, ih htail hfresh_t⟩
      intro y hy
      rw [mem_restoreOne_iff] at hy
      rcases hy with rfl | hyt
      · exact hlt
      · exact hhead y hyt

theorem restore_one_preserves_strict_mono_nonvacuous :
    ∃ (tags : UnackedDeque) (tag : Nat), StrictMonoTags tags ∧ tag ∉ tags :=
  ⟨[1, 3, 5], 4, by decide, by decide⟩

/-- Restoring any batch of pairwise distinct delivery tags disjoint from `@unacked`
    preserves strict monotonicity (`restore_unacked` in `src/lavinmq/amqp/channel.cr:714-729`). -/
theorem restore_unacked_preserves_strict_mono (tags : UnackedDeque) (toRestore : List Nat)
    (hmono : StrictMonoTags tags)
    (hdistinct : toRestore.Nodup)
    (hdisjoint : ∀ x, x ∈ toRestore → x ∉ tags) :
    StrictMonoTags (restoreUnacked tags toRestore) := by
  induction toRestore generalizing tags with
  | nil => exact hmono
  | cons r rs ih =>
    rw [List.nodup_cons] at hdistinct
    rcases hdistinct with ⟨hr_not_in_rs, hrs_nodup⟩
    unfold restoreUnacked
    simp only [List.foldl_cons]
    have hfresh_r : r ∉ tags := hdisjoint r (by simp)
    have hmono' : StrictMonoTags (restoreOne tags r) :=
      restore_one_preserves_strict_mono tags r hmono hfresh_r
    have hdisjoint' : ∀ x, x ∈ rs → x ∉ restoreOne tags r := by
      intro x hx_rs hx_mem
      rw [mem_restoreOne_iff] at hx_mem
      rcases hx_mem with rfl | hx_tags
      · exact hr_not_in_rs hx_rs
      · exact hdisjoint x (by simp [hx_rs]) hx_tags
    exact ih (restoreOne tags r) hmono' hrs_nodup hdisjoint'

theorem restore_unacked_preserves_strict_mono_nonvacuous :
    ∃ (tags : UnackedDeque) (toRestore : List Nat),
      StrictMonoTags tags ∧ toRestore.Nodup ∧ (∀ x, x ∈ toRestore → x ∉ tags) ∧
      toRestore.length > 0 := by
  refine ⟨[1, 5, 9], [7, 3], by decide, by decide, ?_, by decide⟩
  intro x hx
  simp only [List.mem_cons, List.not_mem_nil, or_false] at hx
  rcases hx with rfl | rfl <;> decide

/-- Appending a new strictly greater delivery tag (`@delivery_tag.add(1, :relaxed)`)
    preserves strict monotonicity (`src/lavinmq/amqp/channel.cr:893-897`). -/
theorem push_tag_preserves_strict_mono (tags : UnackedDeque) (tag : Nat)
    (hmono : StrictMonoTags tags) (hgt : ∀ x, x ∈ tags → x < tag) :
    StrictMonoTags (pushTag tags tag) := by
  induction tags with
  | nil =>
    simp [StrictMonoTags, pushTag]
  | cons h t ih =>
    rw [StrictMonoTags, List.pairwise_cons] at hmono
    rcases hmono with ⟨hhead, htail⟩
    simp only [pushTag, List.cons_append]
    rw [StrictMonoTags, List.pairwise_cons]
    refine ⟨?_, ih htail (fun x hx => hgt x (by simp [hx]))⟩
    intro y hy
    simp only [List.mem_append, List.mem_singleton] at hy
    rcases hy with hyt | rfl
    · exact hhead y hyt
    · exact hgt h (by simp)

theorem push_tag_preserves_strict_mono_nonvacuous :
    ∃ (tags : UnackedDeque) (tag : Nat), StrictMonoTags tags ∧ (∀ x, x ∈ tags → x < tag) := by
  refine ⟨[1, 2, 4], 5, by decide, ?_⟩
  intro x hx
  simp only [List.mem_cons, List.not_mem_nil, or_false] at hx
  rcases hx with rfl | rfl | rfl <;> omega

/-- Deleting any element by index (e.g. `delete_unacked` on ack/reject) preserves
    strict monotonicity (`src/lavinmq/amqp/channel.cr:541-545`). -/
theorem delete_at_preserves_strict_mono (tags : UnackedDeque) (idx : Nat)
    (hmono : StrictMonoTags tags) :
    StrictMonoTags (deleteAt tags idx) := by
  induction tags generalizing idx with
  | nil => exact hmono
  | cons h t ih =>
    rw [StrictMonoTags, List.pairwise_cons] at hmono
    rcases hmono with ⟨hhead, htail⟩
    cases idx with
    | zero => exact htail
    | succ n =>
      unfold deleteAt
      rw [StrictMonoTags, List.pairwise_cons]
      refine ⟨?_, ih n htail⟩
      intro y hy
      have hmem : y ∈ t := by
        clear hhead htail ih
        induction t generalizing n with
        | nil => simp [deleteAt] at hy
        | cons a as iha =>
          cases n with
          | zero => simp [deleteAt] at hy; simp [hy]
          | succ m =>
            simp only [deleteAt, List.mem_cons] at hy ⊢
            rcases hy with rfl | hrest
            · exact Or.inl rfl
            · exact Or.inr (iha m hrest)
      exact hhead y hmem

theorem delete_at_preserves_strict_mono_nonvacuous :
    ∃ (tags : UnackedDeque) (idx : Nat), StrictMonoTags tags ∧ idx < tags.length :=
  ⟨[1, 3, 5], 1, by decide, by decide⟩

/-- Audit witness: restoring a duplicate tag already present in `@unacked` breaks
    `StrictMonoTags`, demonstrating why the uniqueness hypothesis `hfresh` is necessary. -/
theorem restore_duplicate_breaks_strict_mono_witness :
    StrictMonoTags [1, 3, 5] ∧ ¬ StrictMonoTags (restoreOne [1, 3, 5] 3) := by
  decide

end UnackedDeque

end CrystalVerifier.LavinMQ.Prefetch
