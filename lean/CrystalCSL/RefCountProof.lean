import CrystalCSL.FractionalPerm
import CrystalCSL.TokenizedAtomic

namespace CrystalCSL

/-! ## Part 1: Rational-Sum Helpers for Fractional Permissions -/

/-- Exact unreduced rational sum `(num, den)` of a list of fractional permissions. -/
def ratSum : List FracPerm → Nat × Nat
  | []      => (0, 1)
  | p :: ps =>
    let r := ratSum ps
    (p.num * r.2 + r.1 * p.den, p.den * r.2)

/-- Cross-multiplied rational equality. -/
def ratEq (a b : Nat × Nat) : Prop :=
  a.1 * b.2 = b.1 * a.2

/-- Total fractional permission equals `1`. -/
def permSumEqOne (ps : List FracPerm) : Prop :=
  (ratSum ps).1 = (ratSum ps).2

private theorem ratSum_den_pos (ps : List FracPerm) : 0 < (ratSum ps).2 := by
  induction ps with
  | nil => exact Nat.zero_lt_one
  | cons p ps ih =>
    dsimp only [ratSum]
    exact Nat.mul_pos p.den_pos ih

private theorem ratEq_refl (a : Nat × Nat) : ratEq a a := rfl

private theorem ratEq_symm {a b : Nat × Nat} (h : ratEq a b) : ratEq b a := h.symm

private theorem ratEq_trans {a b c : Nat × Nat} (hb : 0 < b.2)
    (hab : ratEq a b) (hbc : ratEq b c) : ratEq a c := by
  unfold ratEq at hab hbc ⊢
  have h1 : a.1 * c.2 * b.2 = c.1 * a.2 * b.2 := by
    calc a.1 * c.2 * b.2
        = a.1 * b.2 * c.2 := by rw [Nat.mul_assoc, Nat.mul_comm c.2 b.2, ← Nat.mul_assoc]
      _ = b.1 * a.2 * c.2 := by rw [hab]
      _ = b.1 * c.2 * a.2 := by rw [Nat.mul_assoc, Nat.mul_comm a.2 c.2, ← Nat.mul_assoc]
      _ = c.1 * b.2 * a.2 := by rw [hbc]
      _ = c.1 * a.2 * b.2 := by rw [Nat.mul_assoc, Nat.mul_comm b.2 a.2, ← Nat.mul_assoc]
  exact Nat.eq_of_mul_eq_mul_right hb h1

private theorem ratEq_cons (p : FracPerm) {ps qs : List FracPerm}
    (h : ratEq (ratSum ps) (ratSum qs)) :
    ratEq (ratSum (p :: ps)) (ratSum (p :: qs)) := by
  unfold ratEq at h ⊢
  dsimp only [ratSum]
  have h1 : p.num * (ratSum ps).2 * (p.den * (ratSum qs).2) =
      p.num * (ratSum qs).2 * (p.den * (ratSum ps).2) := by
    simp only [Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc]
  have h2 : (ratSum ps).1 * p.den * (p.den * (ratSum qs).2) =
      (ratSum qs).1 * p.den * (p.den * (ratSum ps).2) := by
    calc (ratSum ps).1 * p.den * (p.den * (ratSum qs).2)
        = (ratSum ps).1 * (ratSum qs).2 * (p.den * p.den) := by
            simp only [Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc]
      _ = (ratSum qs).1 * (ratSum ps).2 * (p.den * p.den) := by rw [h]
      _ = (ratSum qs).1 * p.den * (p.den * (ratSum ps).2) := by
            simp only [Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc]
  rw [Nat.add_mul, Nat.add_mul, h1, h2]

private theorem ratSum_swap_head (a b : FracPerm) (ps : List FracPerm) :
    ratSum (a :: b :: ps) = ratSum (b :: a :: ps) := by
  dsimp only [ratSum]
  apply Prod.ext
  · simp only [Nat.mul_add, Nat.add_mul, Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc,
      Nat.add_left_comm, Nat.add_comm, Nat.add_assoc]
  · simp only [Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc]

private theorem ratSum_move_to_front (before : List FracPerm) (q : FracPerm) (after : List FracPerm) :
    ratEq (ratSum (before ++ q :: after)) (ratSum (q :: before ++ after)) := by
  induction before with
  | nil => exact ratEq_refl _
  | cons b bs ih =>
    have h1 : ratEq (ratSum (b :: (bs ++ q :: after))) (ratSum (b :: (q :: bs ++ after))) :=
      ratEq_cons b ih
    have h2 : ratSum (b :: (q :: bs ++ after)) = ratSum (q :: (b :: bs ++ after)) := by
      simpa [List.cons_append] using ratSum_swap_head b q (bs ++ after)
    rw [h2] at h1
    simpa [List.cons_append] using h1

private theorem ratSum_split_eq (p : FracPerm) (ps : List FracPerm) :
    ratEq (ratSum ((FracPerm.split p).1 :: (FracPerm.split p).2 :: ps)) (ratSum (p :: ps)) := by
  unfold ratEq
  dsimp only [ratSum, FracPerm.split]
  simp only [Nat.mul_add, Nat.add_mul, Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc,
    Nat.add_left_comm, Nat.add_comm, Nat.add_assoc]
  have htwo : ∀ x : Nat, 2 * x = x + x := fun x => by omega
  simp only [htwo, Nat.mul_add, Nat.add_mul, Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc,
    Nat.add_left_comm, Nat.add_comm, Nat.add_assoc]

private theorem ratSum_merge_eq (p q m : FracPerm) (ps : List FracPerm)
    (hm : FracPerm.merge p q = some m) :
    ratEq (ratSum (m :: ps)) (ratSum (p :: q :: ps)) := by
  have hsum := FracPerm.merge_eq_sum p q m hm
  unfold ratEq
  dsimp only [ratSum]
  rw [hsum.1, hsum.2]
  simp only [Nat.mul_add, Nat.add_mul, Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc,
    Nat.add_left_comm, Nat.add_comm, Nat.add_assoc]

private theorem permSumEqOne_of_ratEq {a b : Nat × Nat}
    (_ha : 0 < a.2) (hb : 0 < b.2) (heq : ratEq a b) (hone : b.1 = b.2) :
    a.1 = a.2 := by
  unfold ratEq at heq
  rw [hone] at heq
  have : a.1 * b.2 = a.2 * b.2 := by
    rw [heq, Nat.mul_comm]
  exact Nat.eq_of_mul_eq_mul_right hb this

private theorem pair_sumLeOne_of_permSumEqOne (p q : FracPerm) (rest : List FracPerm)
    (h : permSumEqOne (p :: q :: rest)) :
    FracPerm.sumLeOne p q := by
  unfold permSumEqOne at h
  dsimp only [ratSum] at h
  unfold FracPerm.sumLeOne
  have hrden : 0 < (ratSum rest).2 := ratSum_den_pos rest
  have heq : (p.num * q.den + q.num * p.den) * (ratSum rest).2 + (ratSum rest).1 * (p.den * q.den) =
      p.den * q.den * (ratSum rest).2 := by
    calc (p.num * q.den + q.num * p.den) * (ratSum rest).2 + (ratSum rest).1 * (p.den * q.den)
        = p.num * (q.den * (ratSum rest).2) + (q.num * (ratSum rest).2 + (ratSum rest).1 * q.den) * p.den := by
            simp only [Nat.mul_add, Nat.add_mul, Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc,
              Nat.add_left_comm, Nat.add_comm, Nat.add_assoc]
      _ = p.den * (q.den * (ratSum rest).2) := h
      _ = p.den * q.den * (ratSum rest).2 := (Nat.mul_assoc _ _ _).symm
  have hle : (p.num * q.den + q.num * p.den) * (ratSum rest).2 ≤
      p.den * q.den * (ratSum rest).2 := by
    omega
  exact Nat.le_of_not_lt fun hgt =>
    Nat.not_lt_of_ge hle (Nat.mul_lt_mul_of_pos_right hgt hrden)

private theorem mem_split {α : Type} {x : α} {xs : List α} (h : x ∈ xs) :
    ∃ before after, xs = before ++ x :: after := by
  induction xs with
  | nil => cases h
  | cons y ys ih =>
    cases h with
    | head => exact ⟨[], ys, rfl⟩
    | tail _ hmem =>
      rcases ih hmem with ⟨before, after, heq⟩
      exact ⟨y :: before, after, by simp [heq]⟩

private theorem permSumEqOne_pair_sumLeOne_mem (p q : FracPerm) (ps : List FracPerm)
    (hone : permSumEqOne (p :: ps)) (hmem : q ∈ ps) :
    FracPerm.sumLeOne p q := by
  rcases mem_split hmem with ⟨before, after, rfl⟩
  have hmove : ratEq (ratSum (p :: (before ++ q :: after)))
      (ratSum (p :: q :: (before ++ after))) :=
    ratEq_cons p (ratSum_move_to_front before q after)
  have hone' : permSumEqOne (p :: q :: (before ++ after)) :=
    permSumEqOne_of_ratEq (ratSum_den_pos _) (ratSum_den_pos _) (ratEq_symm hmove) hone
  exact pair_sumLeOne_of_permSumEqOne p q (before ++ after) hone'

/-! ## Part 2: Lock-Free Atomic Reference-Counting / Reader-Lease Protocol -/

/-- State of the lock-free reference-counted resource.
    `ownerPerm` and every entry of `leasePool` are positive `FracPerm` shares
    whose rational sum is identically `1`. -/
structure RefState where
  leases    : Nat
  freed     : Bool
  ownerPerm : FracPerm
  leasePool : List FracPerm
  deriving Repr

/-- Atomic operations on the reader-lease state machine. -/
inductive RefOp where
  | acquire (order : MemoryOrder)
  | release (before : List FracPerm) (share : FracPerm) (after : List FracPerm) (order : MemoryOrder)
  | reclaim (perm : FracPerm) (order : MemoryOrder)
  | read    (share : FracPerm) (order : MemoryOrder)
  deriving Repr

/-- Global invariant of the reader-lease state machine. -/
def refInv (s : RefState) : Prop :=
  s.leases = s.leasePool.length ∧
  (s.freed = true → s.leases = 0 ∧ FracPerm.isFull s.ownerPerm) ∧
  permSumEqOne (s.ownerPerm :: s.leasePool)

/-- Tokenized State Machine for lock-free reference-counted reader leases. -/
def refCountSM : TokenSM RefState RefOp where
  init s :=
    s.leases = 0 ∧
    s.freed = false ∧
    FracPerm.isFull s.ownerPerm ∧
    s.leasePool = []
  inv := refInv
  guard s op :=
    match op with
    | .acquire _ =>
      s.freed = false
    | .release before share after _ =>
      s.freed = false ∧ s.leasePool = before ++ share :: after
    | .reclaim perm _ =>
      s.freed = false ∧ s.leases = 0 ∧ FracPerm.isFull perm ∧ FracPerm.isFull s.ownerPerm
    | .read share _ =>
      share ∈ s.leasePool ∧ FracPerm.canRead share
  step s op s' :=
    match op with
    | .acquire _ =>
      let (keep, share) := FracPerm.split s.ownerPerm
      s' = {
        leases    := s.leases + 1
        freed     := false
        ownerPerm := keep
        leasePool := share :: s.leasePool
      }
    | .release before share after _ =>
      match FracPerm.merge s.ownerPerm share with
      | some merged =>
        s' = {
          leases    := s.leases - 1
          freed     := false
          ownerPerm := merged
          leasePool := before ++ after
        }
      | none => False
    | .reclaim _ _ =>
      s' = { s with freed := true }
    | .read _ _ =>
      s' = s
  init_inv := by
    intro s ⟨hL, hF, hFull, hPool⟩
    refine ⟨by simp [hL, hPool], ?_, ?_⟩
    · intro hft
      rw [hF] at hft
      cases hft
    · unfold permSumEqOne
      rw [hPool]
      dsimp only [ratSum]
      unfold FracPerm.isFull at hFull
      omega
  step_preserves_inv := by
    intro s op s' ⟨hLen, hFreed, hSum⟩ hGuard hStep
    cases op with
    | acquire _ =>
      dsimp only at hStep
      subst hStep
      refine ⟨by dsimp only [List.length]; omega, ?_, ?_⟩
      · intro hft; cases hft
      · have heq := ratSum_split_eq s.ownerPerm s.leasePool
        exact permSumEqOne_of_ratEq (ratSum_den_pos _) (ratSum_den_pos _) heq hSum
    | release before share after _ =>
      dsimp only at hGuard hStep
      rcases hGuard with ⟨_, hPool⟩
      cases hMerge : FracPerm.merge s.ownerPerm share with
      | none => simp [hMerge] at hStep
      | some merged =>
        simp [hMerge] at hStep
        subst hStep
        refine ⟨?_, ?_, ?_⟩
        · rw [hPool] at hLen
          simp only [List.length_append, List.length_cons] at hLen ⊢
          omega
        · intro hft; cases hft
        · have hmove : ratEq (ratSum (s.ownerPerm :: (before ++ share :: after)))
              (ratSum (s.ownerPerm :: share :: (before ++ after))) :=
            ratEq_cons s.ownerPerm (ratSum_move_to_front before share after)
          have hSumPair : permSumEqOne (s.ownerPerm :: share :: (before ++ after)) :=
            permSumEqOne_of_ratEq (ratSum_den_pos _) (ratSum_den_pos _)
              (ratEq_symm hmove) (by simpa [hPool] using hSum)
          have hMergeEq : ratEq (ratSum (merged :: (before ++ after)))
              (ratSum (s.ownerPerm :: share :: (before ++ after))) :=
            ratSum_merge_eq s.ownerPerm share merged (before ++ after) hMerge
          exact permSumEqOne_of_ratEq (ratSum_den_pos _) (ratSum_den_pos _) hMergeEq hSumPair
    | reclaim perm _ =>
      dsimp only at hGuard hStep
      rcases hGuard with ⟨_, hZero, _, hOwnerFull⟩
      subst hStep
      exact ⟨hLen, fun _ => ⟨hZero, hOwnerFull⟩, hSum⟩
    | read _ _ =>
      dsimp only at hStep
      subst hStep
      exact ⟨hLen, hFreed, hSum⟩

/-- Any reachable state of `refCountSM` satisfies `refInv`. -/
theorem refcount_preserves_inv (s : RefState) (hReach : Reachable refCountSM s) :
    refInv s :=
  token_sm_preserves_inv refCountSM s hReach

theorem refcount_preserves_inv_nonvacuous :
    ∃ s : RefState, Reachable refCountSM s := by
  let s0 : RefState := { leases := 0, freed := false, ownerPerm := FracPerm.full, leasePool := [] }
  exact ⟨s0, Reachable.init ⟨rfl, rfl, rfl, rfl⟩⟩

/-- **Absence of use-after-release**: in any reachable state, a reader holding any active
    positive lease share cannot observe `freed = true` (discharged via `full_perm_is_exclusive`). -/
theorem no_use_after_release (s : RefState) (share : FracPerm)
    (hReach : Reachable refCountSM s)
    (hShare : share ∈ s.leasePool)
    (hPos : FracPerm.canRead share) :
    s.freed = false := by
  have _ := hPos
  have ⟨_, hFreed, hSum⟩ := refcount_preserves_inv s hReach
  cases hF : s.freed with
  | false => rfl
  | true =>
    have ⟨_, hOwnerFull⟩ := hFreed hF
    have hLe : FracPerm.sumLeOne s.ownerPerm share :=
      permSumEqOne_pair_sumLeOne_mem s.ownerPerm share s.leasePool hSum hShare
    exact absurd hLe (FracPerm.full_perm_is_exclusive s.ownerPerm share hOwnerFull)

theorem no_use_after_release_nonvacuous :
    ∃ (s : RefState) (share : FracPerm),
      Reachable refCountSM s ∧ share ∈ s.leasePool ∧ FracPerm.canRead share := by
  let s0 : RefState := { leases := 0, freed := false, ownerPerm := FracPerm.full, leasePool := [] }
  have h0 : Reachable refCountSM s0 := Reachable.init ⟨rfl, rfl, rfl, rfl⟩
  let sp := FracPerm.split FracPerm.full
  let s1 : RefState := { leases := 1, freed := false, ownerPerm := sp.1, leasePool := [sp.2] }
  have h1 : Reachable refCountSM s1 :=
    Reachable.step h0 (op := .acquire .acquire) rfl rfl
  exact ⟨s1, sp.2, h1, by simp [s1], (FracPerm.can_read_pos sp.2).1⟩

/-- Reclamation is only enabled when `leases = 0` and the caller holds full permission (`1`). -/
theorem reclaim_requires_zero_leases_and_full_perm (s s' : RefState) (perm : FracPerm)
    (order : MemoryOrder)
    (hGuard : refCountSM.guard s (.reclaim perm order))
    (hStep : refCountSM.step s (.reclaim perm order) s') :
    s.leases = 0 ∧ FracPerm.isFull perm ∧ FracPerm.canWrite perm ∧ s'.freed = true := by
  dsimp only [refCountSM] at hGuard hStep
  subst hStep
  exact ⟨hGuard.2.1, hGuard.2.2.1, (FracPerm.can_write_iff_full perm).mpr hGuard.2.2.1, rfl⟩

theorem reclaim_requires_zero_leases_and_full_perm_nonvacuous :
    ∃ (s s' : RefState) (perm : FracPerm) (order : MemoryOrder),
      refCountSM.guard s (.reclaim perm order) ∧
      refCountSM.step s (.reclaim perm order) s' := by
  let s0 : RefState := { leases := 0, freed := false, ownerPerm := FracPerm.full, leasePool := [] }
  let s1 : RefState := { s0 with freed := true }
  exact ⟨s0, s1, FracPerm.full, .acqRel, ⟨rfl, rfl, rfl, rfl⟩, rfl⟩

/-- Releasing an active lease share always succeeds in merging it back into `ownerPerm`. -/
theorem release_merge_succeeds (s : RefState) (before : List FracPerm)
    (share : FracPerm) (after : List FracPerm)
    (hReach : Reachable refCountSM s)
    (hPool : s.leasePool = before ++ share :: after) :
    (FracPerm.merge s.ownerPerm share).isSome = true := by
  have ⟨_, _, hSum⟩ := refcount_preserves_inv s hReach
  have hmem : share ∈ s.leasePool := by
    rw [hPool]
    simp
  have hLe : FracPerm.sumLeOne s.ownerPerm share :=
    permSumEqOne_pair_sumLeOne_mem s.ownerPerm share s.leasePool hSum hmem
  rw [FracPerm.merge_isSome_iff_disjoint]
  exact (FracPerm.disjoint_iff_sumLeOne s.ownerPerm share).mpr hLe

theorem release_merge_succeeds_nonvacuous :
    ∃ (s : RefState) (before : List FracPerm) (share : FracPerm) (after : List FracPerm),
      Reachable refCountSM s ∧ s.leasePool = before ++ share :: after := by
  let s0 : RefState := { leases := 0, freed := false, ownerPerm := FracPerm.full, leasePool := [] }
  have h0 : Reachable refCountSM s0 := Reachable.init ⟨rfl, rfl, rfl, rfl⟩
  let sp := FracPerm.split FracPerm.full
  let s1 : RefState := { leases := 1, freed := false, ownerPerm := sp.1, leasePool := [sp.2] }
  have h1 : Reachable refCountSM s1 :=
    Reachable.step h0 (op := .acquire .acquire) rfl rfl
  exact ⟨s1, [], sp.2, [], h1, rfl⟩

/-! ## Part 3(a): Baseline Two-Step TOCTOU Permanent-Stall Bug (`AMQP::Consumer`)

    Models `lavinmq/src/lavinmq/amqp/consumer.cr` lines 235–236 and 257–258:
    ```crystal
    # deliver:
    unacked = @unacked.add(1, :relaxed)
    @has_capacity.set(false) if (unacked + 1) == @prefetch_count

    # ack / reject:
    unacked = @unacked.sub(1, :relaxed)
    @has_capacity.set(true) if unacked == @prefetch_count
    ```
    Because updating `@unacked` and `@has_capacity` are two separate operations,
    an `ack` can interleave between `deliver`'s `add(1)` and `set(false)`,
    leaving `hasCapacity = false` while `unacked < prefetchCount` with zero
    pending notifications — a permanent stall. -/

structure ConsumerBugState where
  prefetchCount   : Nat
  unacked         : Nat
  hasCapacity     : Bool
  pendingSetFalse : Nat
  pendingSetTrue  : Nat
  deriving Repr, DecidableEq

inductive ConsumerBugOp where
  | deliverFetchAdd
  | deliverSetFalse
  | ackFetchSub
  | ackSetTrue
  deriving Repr, DecidableEq

def consumerBugStep (s : ConsumerBugState) (op : ConsumerBugOp) (s' : ConsumerBugState) : Prop :=
  match op with
  | .deliverFetchAdd =>
    s.unacked < s.prefetchCount ∧
    s' = {
      s with
      unacked := s.unacked + 1
      pendingSetFalse :=
        if s.unacked + 1 == s.prefetchCount then s.pendingSetFalse + 1 else s.pendingSetFalse
    }
  | .deliverSetFalse =>
    0 < s.pendingSetFalse ∧
    s' = {
      s with
      hasCapacity := false
      pendingSetFalse := s.pendingSetFalse - 1
    }
  | .ackFetchSub =>
    0 < s.unacked ∧
    s' = {
      s with
      unacked := s.unacked - 1
      pendingSetTrue :=
        if s.unacked == s.prefetchCount then s.pendingSetTrue + 1 else s.pendingSetTrue
    }
  | .ackSetTrue =>
    0 < s.pendingSetTrue ∧
    s' = {
      s with
      hasCapacity := true
      pendingSetTrue := s.pendingSetTrue - 1
    }

inductive BugReachable (prefetch : Nat) : ConsumerBugState → Prop where
  | init : BugReachable prefetch {
      prefetchCount := prefetch
      unacked := 0
      hasCapacity := decide (0 < prefetch)
      pendingSetFalse := 0
      pendingSetTrue := 0
    }
  | step {s s' : ConsumerBugState} (op : ConsumerBugOp)
      (hr : BugReachable prefetch s)
      (hs : consumerBugStep s op s') :
      BugReachable prefetch s'

/-- Explicit 4-step TOCTOU interleaving witness (`prefetchCount = 1`):
    1. `deliverFetchAdd`: `unacked: 0 → 1`, schedules `set(false)`.
    2. `ackFetchSub`:     `unacked: 1 → 0`, schedules `set(true)`.
    3. `ackSetTrue`:      `hasCapacity := true` (`pendingSetTrue: 1 → 0`).
    4. `deliverSetFalse`: `hasCapacity := false` (`pendingSetFalse: 1 → 0`).
    Result: `hasCapacity = false ∧ unacked < prefetchCount` with no pending wakeups. -/
theorem consumer_toctou_stall_counterexample :
    ∃ s : ConsumerBugState,
      BugReachable 1 s ∧
      s.hasCapacity = false ∧
      s.unacked < s.prefetchCount ∧
      s.pendingSetFalse = 0 ∧
      s.pendingSetTrue = 0 := by
  let s0 : ConsumerBugState :=
    { prefetchCount := 1, unacked := 0, hasCapacity := true, pendingSetFalse := 0, pendingSetTrue := 0 }
  let s1 : ConsumerBugState :=
    { prefetchCount := 1, unacked := 1, hasCapacity := true, pendingSetFalse := 1, pendingSetTrue := 0 }
  let s2 : ConsumerBugState :=
    { prefetchCount := 1, unacked := 0, hasCapacity := true, pendingSetFalse := 1, pendingSetTrue := 1 }
  let s3 : ConsumerBugState :=
    { prefetchCount := 1, unacked := 0, hasCapacity := true, pendingSetFalse := 1, pendingSetTrue := 0 }
  let s4 : ConsumerBugState :=
    { prefetchCount := 1, unacked := 0, hasCapacity := false, pendingSetFalse := 0, pendingSetTrue := 0 }
  have h0 : BugReachable 1 s0 := BugReachable.init
  have h1 : BugReachable 1 s1 := BugReachable.step .deliverFetchAdd h0 ⟨by dsimp [s0]; omega, rfl⟩
  have h2 : BugReachable 1 s2 := BugReachable.step .ackFetchSub h1 ⟨by dsimp [s1]; omega, rfl⟩
  have h3 : BugReachable 1 s3 := BugReachable.step .ackSetTrue h2 ⟨by dsimp [s2]; omega, rfl⟩
  have h4 : BugReachable 1 s4 := BugReachable.step .deliverSetFalse h3 ⟨by dsimp [s3]; omega, rfl⟩
  exact ⟨s4, h4, rfl, by dsimp [s4]; omega, rfl, rfl⟩

/-- The TOCTOU permanent stall is reachable for every positive `prefetchCount`. -/
theorem consumer_toctou_stall_general (p : Nat) (hp : 0 < p) :
    ∃ s : ConsumerBugState,
      BugReachable p s ∧
      s.hasCapacity = false ∧
      s.unacked < s.prefetchCount ∧
      s.pendingSetFalse = 0 ∧
      s.pendingSetTrue = 0 := by
  have hfill : ∀ k : Nat, k < p →
      BugReachable p {
        prefetchCount := p
        unacked := k
        hasCapacity := true
        pendingSetFalse := 0
        pendingSetTrue := 0
      } := by
    intro k hk
    induction k with
    | zero =>
      have : decide (0 < p) = true := decide_eq_true hp
      simpa [this] using (BugReachable.init (prefetch := p))
    | succ k ih =>
      have hprev := ih (by omega)
      have hstep : consumerBugStep
          { prefetchCount := p, unacked := k, hasCapacity := true, pendingSetFalse := 0, pendingSetTrue := 0 }
          .deliverFetchAdd
          { prefetchCount := p, unacked := k + 1, hasCapacity := true, pendingSetFalse := 0, pendingSetTrue := 0 } := by
        refine ⟨by dsimp only; omega, ?_⟩
        have hne : (k + 1 == p) = false := by
          apply beq_false_of_ne
          omega
        simp [hne]
      exact BugReachable.step .deliverFetchAdd hprev hstep
  have hpre := hfill (p - 1) (by omega)
  have h1 : BugReachable p {
      prefetchCount := p, unacked := p, hasCapacity := true, pendingSetFalse := 1, pendingSetTrue := 0
    } := by
    refine BugReachable.step .deliverFetchAdd hpre ⟨by dsimp only; omega, ?_⟩
    have hsucc : p - 1 + 1 = p := by omega
    simp [hsucc]
  have h2 : BugReachable p {
      prefetchCount := p, unacked := p - 1, hasCapacity := true, pendingSetFalse := 1, pendingSetTrue := 1
    } := by
    exact BugReachable.step .ackFetchSub h1 ⟨hp, by simp⟩
  have h3 : BugReachable p {
      prefetchCount := p, unacked := p - 1, hasCapacity := true, pendingSetFalse := 1, pendingSetTrue := 0
    } := by
    exact BugReachable.step .ackSetTrue h2 ⟨by dsimp only; omega, rfl⟩
  have h4 : BugReachable p {
      prefetchCount := p, unacked := p - 1, hasCapacity := false, pendingSetFalse := 0, pendingSetTrue := 0
    } := by
    exact BugReachable.step .deliverSetFalse h3 ⟨by dsimp only; omega, rfl⟩
  exact ⟨_, h4, rfl, by dsimp only; omega, rfl, rfl⟩

theorem consumer_toctou_stall_general_nonvacuous :
    ∃ p : Nat, 0 < p :=
  ⟨1, Nat.zero_lt_one⟩

/-! ## Part 3(b): Fixed Single-CAS Packed-State Atomic Model

    Packing `(unacked, hasCapacity)` into a single atomic word (`Atomic(UInt64)`)
    eliminates the TOCTOU window: every CAS transition atomically computes
    `hasCapacity' = decide (unacked' < prefetchCount')`. -/

/-- Pack `(unacked, hasCapacity)` into a single 64-bit word for `Atomic(UInt64)` CAS. -/
def packPrefetchWord (unacked : UInt32) (hasCapacity : Bool) : UInt64 :=
  (unacked.toUInt64 <<< 1) ||| (if hasCapacity then 1 else 0)

def unpackHasCapacity (word : UInt64) : Bool :=
  (word &&& 1) == 1

def unpackUnacked (word : UInt64) : UInt32 :=
  (word >>> 1).toUInt32

private theorem nat_mul_two_or_one (n : Nat) : (n * 2) ||| 1 = n * 2 + 1 := by
  apply Nat.eq_of_testBit_eq
  intro i
  cases i with
  | zero =>
    simp [Nat.testBit_or, Nat.testBit_zero]
  | succ i =>
    have h1 : (n * 2).testBit (i + 1) = n.testBit i := by
      have : n * 2 = 2 * n := Nat.mul_comm n 2
      rw [this, Nat.testBit_succ]
      simp
    have h2 : (n * 2 + 1).testBit (i + 1) = n.testBit i := by
      rw [Nat.testBit_succ]
      have hd : (n * 2 + 1) / 2 = n := by omega
      rw [hd]
    have h3 : (1 : Nat).testBit (i + 1) = false := by
      rw [Nat.testBit_succ]
      simp
    rw [Nat.testBit_or, h1, h2, h3, Bool.or_false]

theorem unpackHasCapacity_packWord (unacked : UInt32) (hasCapacity : Bool) :
    unpackHasCapacity (packPrefetchWord unacked hasCapacity) = hasCapacity := by
  unfold unpackHasCapacity packPrefetchWord
  have hlt : unacked.toNat < 2 ^ 32 := unacked.toBitVec.isLt
  have hshift : (unacked.toUInt64 <<< 1).toNat = unacked.toNat * 2 := by
    simp [UInt64.toNat_shiftLeft, UInt32.toNat_toUInt64, Nat.shiftLeft_eq]
    omega
  have h0 : (0 : UInt64).toNat = 0 := rfl
  have h1 : (1 : UInt64).toNat = 1 := rfl
  cases hasCapacity
  · change (((unacked.toUInt64 <<< 1) ||| 0) &&& 1 == 1) = false
    rw [beq_eq_false_iff_ne]
    intro heq
    have hval := congrArg UInt64.toNat heq
    simp only [UInt64.toNat_and, UInt64.toNat_or, hshift, h0, h1, Nat.or_zero,
      Nat.and_one_is_mod] at hval
    omega
  · change (((unacked.toUInt64 <<< 1) ||| 1) &&& 1 == 1) = true
    rw [beq_iff_eq]
    apply UInt64.toNat_inj.mp
    simp only [UInt64.toNat_and, UInt64.toNat_or, hshift, h1, nat_mul_two_or_one,
      Nat.and_one_is_mod]
    omega

theorem unpackUnacked_packWord (unacked : UInt32) (hasCapacity : Bool) :
    unpackUnacked (packPrefetchWord unacked hasCapacity) = unacked := by
  unfold unpackUnacked packPrefetchWord
  apply UInt32.toNat_inj.mp
  have hlt : unacked.toNat < 2 ^ 32 := unacked.toBitVec.isLt
  have hshift : (unacked.toUInt64 <<< 1).toNat = unacked.toNat * 2 := by
    simp [UInt64.toNat_shiftLeft, UInt32.toNat_toUInt64, Nat.shiftLeft_eq]
    omega
  have h0 : (0 : UInt64).toNat = 0 := rfl
  have h1 : (1 : UInt64).toNat = 1 := rfl
  have hpow : 2 ^ (1 % 64) = 2 := by decide
  cases hasCapacity
  · simp only [Bool.false_eq_true, ↓reduceIte, UInt64.toNat_toUInt32, UInt64.toNat_shiftRight,
      UInt64.toNat_or, hshift, h0, h1, Nat.shiftRight_eq_div_pow, Nat.or_zero, hpow]
    omega
  · simp only [↓reduceIte, UInt64.toNat_toUInt32, UInt64.toNat_shiftRight,
      UInt64.toNat_or, hshift, h1, Nat.shiftRight_eq_div_pow, nat_mul_two_or_one, hpow]
    omega

theorem unpackHasCapacity_packWord_nonvacuous :
    ∃ (unacked : UInt32) (hasCapacity : Bool),
      unpackHasCapacity (packPrefetchWord unacked hasCapacity) = hasCapacity :=
  ⟨1, true, by decide⟩

theorem unpackUnacked_packWord_nonvacuous :
    ∃ (unacked : UInt32) (hasCapacity : Bool),
      unpackUnacked (packPrefetchWord unacked hasCapacity) = unacked :=
  ⟨1, true, by decide⟩

/-- Logical state of the packed-word atomic prefetch controller. -/
structure PackedPrefetchState where
  prefetchCount : Nat
  unacked       : Nat
  hasCapacity   : Bool
  deriving Repr, DecidableEq

/-- Single-CAS atomic operations updating `(unacked, hasCapacity)` together. -/
inductive PackedPrefetchOp where
  | casDeliver     (expectedUnacked : Nat) (expectedCap : Bool) (order : MemoryOrder)
  | casAck         (expectedUnacked : Nat) (expectedCap : Bool) (order : MemoryOrder)
  | casReject      (expectedUnacked : Nat) (expectedCap : Bool) (order : MemoryOrder)
  | casSetPrefetch (expectedUnacked : Nat) (expectedCap : Bool) (newPrefetch : Nat) (order : MemoryOrder)
  | load           (order : MemoryOrder)
  deriving Repr

/-- Exact invariant: `hasCapacity` is never stale with respect to `unacked < prefetchCount`. -/
def packedPrefetchInv (s : PackedPrefetchState) : Prop :=
  s.hasCapacity = true ↔ s.unacked < s.prefetchCount

/-- Tokenized State Machine for the fixed single-CAS packed-state prefetch protocol. -/
def fixedPrefetchSM (prefetch : Nat) : TokenSM PackedPrefetchState PackedPrefetchOp where
  init s :=
    s.prefetchCount = prefetch ∧
    s.unacked = 0 ∧
    s.hasCapacity = decide (0 < prefetch)
  inv := packedPrefetchInv
  guard s op :=
    match op with
    | .casDeliver _ _ _ => s.unacked < s.prefetchCount
    | .casAck _ _ _     => 0 < s.unacked
    | .casReject _ _ _  => 0 < s.unacked
    | .casSetPrefetch _ _ _ _ => True
    | .load _           => True
  step s op s' :=
    match op with
    | .casDeliver expU expC _ =>
      if s.unacked = expU ∧ s.hasCapacity = expC then
        let u' := s.unacked + 1
        s' = { s with unacked := u', hasCapacity := decide (u' < s.prefetchCount) }
      else
        s' = s
    | .casAck expU expC _ =>
      if s.unacked = expU ∧ s.hasCapacity = expC then
        let u' := s.unacked - 1
        s' = { s with unacked := u', hasCapacity := decide (u' < s.prefetchCount) }
      else
        s' = s
    | .casReject expU expC _ =>
      if s.unacked = expU ∧ s.hasCapacity = expC then
        let u' := s.unacked - 1
        s' = { s with unacked := u', hasCapacity := decide (u' < s.prefetchCount) }
      else
        s' = s
    | .casSetPrefetch expU expC newPrefetch _ =>
      if s.unacked = expU ∧ s.hasCapacity = expC then
        s' = { s with prefetchCount := newPrefetch, hasCapacity := decide (s.unacked < newPrefetch) }
      else
        s' = s
    | .load _ =>
      s' = s
  init_inv := by
    intro s ⟨hP, hU, hC⟩
    unfold packedPrefetchInv
    rw [hP, hU, hC]
    exact decide_eq_true_iff
  step_preserves_inv := by
    intro s op s' hInv _ hStep
    cases op with
    | casDeliver expU expC _ =>
      dsimp only at hStep
      by_cases hmatch : s.unacked = expU ∧ s.hasCapacity = expC
      · simp [hmatch] at hStep
        subst hStep
        exact decide_eq_true_iff
      · simp [hmatch] at hStep
        subst hStep
        exact hInv
    | casAck expU expC _ =>
      dsimp only at hStep
      by_cases hmatch : s.unacked = expU ∧ s.hasCapacity = expC
      · simp [hmatch] at hStep
        subst hStep
        exact decide_eq_true_iff
      · simp [hmatch] at hStep
        subst hStep
        exact hInv
    | casReject expU expC _ =>
      dsimp only at hStep
      by_cases hmatch : s.unacked = expU ∧ s.hasCapacity = expC
      · simp [hmatch] at hStep
        subst hStep
        exact decide_eq_true_iff
      · simp [hmatch] at hStep
        subst hStep
        exact hInv
    | casSetPrefetch expU expC newPrefetch _ =>
      dsimp only at hStep
      by_cases hmatch : s.unacked = expU ∧ s.hasCapacity = expC
      · simp [hmatch] at hStep
        subst hStep
        exact decide_eq_true_iff
      · simp [hmatch] at hStep
        subst hStep
        exact hInv
    | load _ =>
      dsimp only at hStep
      subst hStep
      exact hInv

/-- **Fixed single-CAS invariant**: `hasCapacity = true ↔ unacked < prefetchCount`
    holds on every reachable state (including failed CAS retries and dynamic `basic.qos`). -/
theorem fixed_prefetch_preserves_inv (prefetch : Nat) (s : PackedPrefetchState)
    (hReach : Reachable (fixedPrefetchSM prefetch) s) :
    s.hasCapacity = true ↔ s.unacked < s.prefetchCount :=
  token_sm_preserves_inv (fixedPrefetchSM prefetch) s hReach

theorem fixed_prefetch_preserves_inv_nonvacuous :
    ∃ (prefetch : Nat) (s : PackedPrefetchState),
      Reachable (fixedPrefetchSM prefetch) s := by
  let s0 : PackedPrefetchState := { prefetchCount := 2, unacked := 0, hasCapacity := true }
  let s1 : PackedPrefetchState := { prefetchCount := 2, unacked := 1, hasCapacity := true }
  have h0 : Reachable (fixedPrefetchSM 2) s0 := Reachable.init ⟨rfl, rfl, rfl⟩
  have h1 : Reachable (fixedPrefetchSM 2) s1 :=
    Reachable.step h0 (op := .casDeliver 0 true .acqRel) (by dsimp [fixedPrefetchSM, s0]; omega)
      (by simp [fixedPrefetchSM, s0, s1])
  exact ⟨2, s1, h1⟩

/-- Direct corollary: the permanent-stall state `hasCapacity = false ∧ unacked < prefetchCount`
    is unreachable in the fixed single-CAS packed-state model. -/
theorem fixed_prefetch_no_stall (prefetch : Nat) (s : PackedPrefetchState)
    (hReach : Reachable (fixedPrefetchSM prefetch) s) :
    ¬ (s.hasCapacity = false ∧ s.unacked < s.prefetchCount) := by
  have hInv := fixed_prefetch_preserves_inv prefetch s hReach
  intro ⟨hFalse, hLt⟩
  have hTrue : s.hasCapacity = true := hInv.mpr hLt
  rw [hFalse] at hTrue
  cases hTrue

theorem fixed_prefetch_no_stall_nonvacuous :
    ∃ (prefetch : Nat) (s : PackedPrefetchState),
      Reachable (fixedPrefetchSM prefetch) s :=
  fixed_prefetch_preserves_inv_nonvacuous

end CrystalCSL
