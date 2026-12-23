import CrystalPrelude
import CrystalCSL

namespace CrystalStorage

open CrystalCSL

/-! ## Part 1: Rational-Sum Helpers for Fractional Lifetime Permissions

These small helpers reuse `CrystalCSL.FracPerm` to maintain exact permission
conservation (`ownerPerm + sum(leasePerms) = 1`) across lease acquisition and release. -/

/-- Exact unreduced rational sum `(num, den)` of a list of fractional permissions. -/
def leaseRatSum : List FracPerm → Nat × Nat
  | []      => (0, 1)
  | p :: ps =>
    let r := leaseRatSum ps
    (p.num * r.2 + r.1 * p.den, p.den * r.2)

/-- Cross-multiplied rational equality over `(num, den)` pairs. -/
def leaseRatEq (a b : Nat × Nat) : Prop :=
  a.1 * b.2 = b.1 * a.2

/-- Total fractional permission equals `1`. -/
def leasePermSumEqOne (ps : List FracPerm) : Prop :=
  (leaseRatSum ps).1 = (leaseRatSum ps).2

private theorem leaseRatSum_den_pos (ps : List FracPerm) : 0 < (leaseRatSum ps).2 := by
  induction ps with
  | nil => exact Nat.zero_lt_one
  | cons p ps ih =>
    dsimp only [leaseRatSum]
    exact Nat.mul_pos p.den_pos ih

private theorem leaseRatEq_cons (p : FracPerm) {ps qs : List FracPerm}
    (h : leaseRatEq (leaseRatSum ps) (leaseRatSum qs)) :
    leaseRatEq (leaseRatSum (p :: ps)) (leaseRatSum (p :: qs)) := by
  unfold leaseRatEq at h ⊢
  dsimp only [leaseRatSum]
  have h1 : p.num * (leaseRatSum ps).2 * (p.den * (leaseRatSum qs).2) =
      p.num * (leaseRatSum qs).2 * (p.den * (leaseRatSum ps).2) := by
    simp only [Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc]
  have h2 : (leaseRatSum ps).1 * p.den * (p.den * (leaseRatSum qs).2) =
      (leaseRatSum qs).1 * p.den * (p.den * (leaseRatSum ps).2) := by
    calc (leaseRatSum ps).1 * p.den * (p.den * (leaseRatSum qs).2)
        = (leaseRatSum ps).1 * (leaseRatSum qs).2 * (p.den * p.den) := by
            simp only [Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc]
      _ = (leaseRatSum qs).1 * (leaseRatSum ps).2 * (p.den * p.den) := by rw [h]
      _ = (leaseRatSum qs).1 * p.den * (p.den * (leaseRatSum ps).2) := by
            simp only [Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc]
  rw [Nat.add_mul, Nat.add_mul, h1, h2]

private theorem leaseRatSum_swap_head (a b : FracPerm) (ps : List FracPerm) :
    leaseRatSum (a :: b :: ps) = leaseRatSum (b :: a :: ps) := by
  dsimp only [leaseRatSum]
  apply Prod.ext
  · simp only [Nat.mul_add, Nat.add_mul, Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc,
      Nat.add_left_comm, Nat.add_comm, Nat.add_assoc]
  · simp only [Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc]

private theorem leaseRatSum_move_to_front (before : List FracPerm) (q : FracPerm) (after : List FracPerm) :
    leaseRatEq (leaseRatSum (before ++ q :: after)) (leaseRatSum (q :: before ++ after)) := by
  induction before with
  | nil => exact rfl
  | cons b bs ih =>
    have h1 : leaseRatEq (leaseRatSum (b :: (bs ++ q :: after)))
        (leaseRatSum (b :: (q :: bs ++ after))) :=
      leaseRatEq_cons b ih
    have h2 : leaseRatSum (b :: (q :: bs ++ after)) = leaseRatSum (q :: (b :: bs ++ after)) := by
      simpa [List.cons_append] using leaseRatSum_swap_head b q (bs ++ after)
    rw [h2] at h1
    simpa [List.cons_append] using h1

private theorem leaseRatSum_split_eq (p : FracPerm) (ps : List FracPerm) :
    leaseRatEq (leaseRatSum ((FracPerm.split p).1 :: (FracPerm.split p).2 :: ps))
      (leaseRatSum (p :: ps)) := by
  unfold leaseRatEq
  dsimp only [leaseRatSum, FracPerm.split]
  have htwo : ∀ x : Nat, 2 * x = x + x := fun x => by omega
  simp only [htwo, Nat.mul_add, Nat.add_mul, Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc,
    Nat.add_left_comm, Nat.add_comm, Nat.add_assoc]

private theorem leaseRatSum_merge_eq (p q m : FracPerm) (ps : List FracPerm)
    (hm : FracPerm.merge p q = some m) :
    leaseRatEq (leaseRatSum (m :: ps)) (leaseRatSum (p :: q :: ps)) := by
  have hsum := FracPerm.merge_eq_sum p q m hm
  unfold leaseRatEq
  dsimp only [leaseRatSum]
  rw [hsum.1, hsum.2]
  simp only [Nat.mul_add, Nat.add_mul, Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc,
    Nat.add_left_comm, Nat.add_comm, Nat.add_assoc]

private theorem leasePermSumEqOne_of_ratEq {a b : Nat × Nat}
    (hb : 0 < b.2) (heq : leaseRatEq a b) (hone : b.1 = b.2) :
    a.1 = a.2 := by
  unfold leaseRatEq at heq
  rw [hone] at heq
  have : a.1 * b.2 = a.2 * b.2 := by
    rw [heq, Nat.mul_comm]
  exact Nat.eq_of_mul_eq_mul_right hb this

private theorem leaseRatSum_le_den (ps : List FracPerm) (h : leasePermSumEqOne ps) :
    (leaseRatSum ps).1 ≤ (leaseRatSum ps).2 :=
  Nat.le_of_eq h

private theorem lease_pair_sumLeOne (p q : FracPerm) (rest : List FracPerm)
    (h : leasePermSumEqOne (p :: q :: rest)) :
    FracPerm.sumLeOne p q := by
  unfold leasePermSumEqOne at h
  dsimp only [leaseRatSum] at h
  unfold FracPerm.sumLeOne
  have hrden : 0 < (leaseRatSum rest).2 := leaseRatSum_den_pos rest
  have heq :
      (p.num * q.den + q.num * p.den) * (leaseRatSum rest).2 +
        (leaseRatSum rest).1 * (p.den * q.den) =
      (p.den * q.den) * (leaseRatSum rest).2 := by
    have hL :
        p.num * (q.den * (leaseRatSum rest).2) +
          (q.num * (leaseRatSum rest).2 + (leaseRatSum rest).1 * q.den) * p.den =
        (p.num * q.den + q.num * p.den) * (leaseRatSum rest).2 +
          (leaseRatSum rest).1 * (p.den * q.den) := by
      simp only [Nat.mul_add, Nat.add_mul, Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc,
        Nat.add_left_comm, Nat.add_comm, Nat.add_assoc]
    have hR :
        p.den * (q.den * (leaseRatSum rest).2) =
        (p.den * q.den) * (leaseRatSum rest).2 := by
      simp only [Nat.mul_left_comm, Nat.mul_comm, Nat.mul_assoc]
    rw [← hL, ← hR]
    exact h
  have hmul :
      (p.num * q.den + q.num * p.den) * (leaseRatSum rest).2 ≤
      (p.den * q.den) * (leaseRatSum rest).2 := by
    omega
  exact Nat.le_of_not_lt fun hlt =>
    Nat.not_lt_of_ge hmul (Nat.mul_lt_mul_of_pos_right hlt hrden)

/-- When no leases are active, the owner holds full exclusive permission (`1`). -/
theorem owner_isFull_of_no_leases (owner : FracPerm) (h : leasePermSumEqOne [owner]) :
    FracPerm.isFull owner := by
  unfold leasePermSumEqOne at h
  dsimp only [leaseRatSum] at h
  unfold FracPerm.isFull
  omega

theorem owner_isFull_of_no_leases_nonvacuous :
    ∃ owner : FracPerm, leasePermSumEqOne [owner] :=
  ⟨FracPerm.full, by simp [leasePermSumEqOne, leaseRatSum, FracPerm.full]⟩

/-- When any lease is active, the owner cannot hold full permission (`1`). -/
theorem owner_not_isFull_of_active_lease (owner lp : FracPerm) (rest : List FracPerm)
    (h : leasePermSumEqOne (owner :: lp :: rest)) :
    ¬ FracPerm.isFull owner := by
  have hsum : FracPerm.sumLeOne owner lp := lease_pair_sumLeOne owner lp rest h
  intro hfull
  exact FracPerm.full_perm_is_exclusive owner lp hfull hsum

theorem owner_not_isFull_of_active_lease_nonvacuous :
    ∃ (owner lp : FracPerm) (rest : List FracPerm),
      leasePermSumEqOne (owner :: lp :: rest) :=
  ⟨FracPerm.half, FracPerm.half, [], by simp [leasePermSumEqOne, leaseRatSum, FracPerm.half]⟩

/-- Merging an active lease permission back into the owner permission always succeeds. -/
theorem owner_merge_lease_succeeds (owner lp : FracPerm) (rest : List FracPerm)
    (h : leasePermSumEqOne (owner :: lp :: rest)) :
    ∃ m : FracPerm, FracPerm.merge owner lp = some m ∧ leasePermSumEqOne (m :: rest) := by
  have hsum : FracPerm.sumLeOne owner lp := lease_pair_sumLeOne owner lp rest h
  have hdisj : FracPerm.disjoint? owner lp = true :=
    (FracPerm.disjoint_iff_sumLeOne owner lp).mpr hsum
  have hsome : (FracPerm.merge owner lp).isSome = true := by
    rw [FracPerm.merge_isSome_iff_disjoint]
    exact hdisj
  cases hm : FracPerm.merge owner lp with
  | none =>
    simp [hm] at hsome
  | some m =>
    refine ⟨m, rfl, ?_⟩
    exact leasePermSumEqOne_of_ratEq
      (leaseRatSum_den_pos (owner :: lp :: rest))
      (leaseRatSum_merge_eq owner lp m rest hm)
      h

theorem owner_merge_lease_succeeds_nonvacuous :
    ∃ (owner lp : FracPerm) (rest : List FracPerm),
      leasePermSumEqOne (owner :: lp :: rest) :=
  ⟨FracPerm.half, FracPerm.half, [], by simp [leasePermSumEqOne, leaseRatSum, FracPerm.half]⟩

/-! ## Part 2: Linear `mmap` Region Model (`LavinMQ::MFile`)

Models a memory-mapped byte buffer guarded by fractional lifetime permissions:
1. CAS-guarded `tryLease?` checking `!closeRequested && !closed` (contrasted
   with `blindLeaseBuggy`, matching `lavinmq/src/lavinmq/mfile.cr:177-180`).
2. Reclamation (`munmap?`) and in-place shrinking (`ftruncate?`, `shrinkMremap?`)
   require `leases = 0` and full permission `1`.
3. Write cursor `writePos` is separated from `:release`/`:acquire`-published
   `committedSize`, updated only after any in-place backpatch completes. -/

/-- State of a memory-mapped file region with explicit ownership and cursor separation. -/
structure MMapRegion where
  bytes             : List UInt8
  capacity          : Nat
  writePos          : Nat
  committedSize     : Nat
  committedSnapshot : List UInt8
  sizeOrder         : MemoryOrder
  backpatchPending  : Bool
  dirtyFrom         : Nat
  mapped            : Bool
  ownerPerm         : FracPerm
  leasePerms        : List FracPerm
  leases            : Nat
  closeRequested    : Bool
  closed            : Bool
  deriving Repr

/-- Core invariant of a well-formed `MMapRegion`. -/
def MMapInv (s : MMapRegion) : Prop :=
  s.bytes.length = s.capacity ∧
  s.writePos ≤ s.capacity ∧
  s.committedSize ≤ s.writePos ∧
  s.committedSnapshot = s.bytes.take s.committedSize ∧
  s.sizeOrder.hasRelease = true ∧
  (s.backpatchPending = true → s.committedSize ≤ s.dirtyFrom) ∧
  s.leases = s.leasePerms.length ∧
  s.mapped = !s.closed ∧
  (s.closed = true → s.leases = 0 ∧ s.leasePerms = [] ∧ s.closeRequested = true) ∧
  leasePermSumEqOne (s.ownerPerm :: s.leasePerms)

/-- Initial freshly-mapped, zero-initialized region of capacity `cap`. -/
def MMapRegion.init (cap : Nat) : MMapRegion :=
  { bytes             := List.replicate cap 0
    capacity          := cap
    writePos          := 0
    committedSize     := 0
    committedSnapshot := []
    sizeOrder         := .release
    backpatchPending  := false
    dirtyFrom         := 0
    mapped            := true
    ownerPerm         := FracPerm.full
    leasePerms        := []
    leases            := 0
    closeRequested    := false
    closed            := false }

theorem init_satisfies_inv (cap : Nat) : MMapInv (MMapRegion.init cap) := by
  simp [MMapInv, MMapRegion.init, leasePermSumEqOne, leaseRatSum, FracPerm.full,
    MemoryOrder.hasRelease]

/-- Helper: replace byte at index `i` without changing list length. -/
def setByteInBounds : List UInt8 → Nat → UInt8 → List UInt8
  | [],      _,     _ => []
  | _ :: xs, 0,     b => b :: xs
  | x :: xs, i + 1, b => x :: setByteInBounds xs i b

theorem setByteInBounds_length (xs : List UInt8) (i : Nat) (b : UInt8) :
    (setByteInBounds xs i b).length = xs.length := by
  induction xs generalizing i with
  | nil => rfl
  | cons x xs ih =>
    cases i with
    | zero => rfl
    | succ i =>
      simp [setByteInBounds, ih]

theorem setByteInBounds_take_of_le (xs : List UInt8) (i k : Nat) (b : UInt8)
    (hle : k ≤ i) :
    (setByteInBounds xs i b).take k = xs.take k := by
  induction xs generalizing i k with
  | nil => rfl
  | cons x xs ih =>
    cases k with
    | zero => rfl
    | succ k =>
      cases i with
      | zero => omega
      | succ i =>
        simp [setByteInBounds, List.take_succ_cons]
        exact ih i k (by omega)

theorem setByteInBounds_getElem?_of_lt (xs : List UInt8) (i j : Nat) (b : UInt8)
    (hlt : j < i) :
    (setByteInBounds xs i b)[j]? = xs[j]? := by
  induction xs generalizing i j with
  | nil => rfl
  | cons x xs ih =>
    cases i with
    | zero => omega
    | succ i =>
      cases j with
      | zero => simp [setByteInBounds]
      | succ j =>
        simp [setByteInBounds]
        exact ih i j (by omega)

theorem setByteInBounds_take_of_le_nonvacuous :
    ∃ (_xs : List UInt8) (i k : Nat), k ≤ i :=
  ⟨[1, 2, 3], 2, 1, by decide⟩

theorem setByteInBounds_getElem?_of_lt_nonvacuous :
    ∃ (_xs : List UInt8) (i j : Nat), j < i :=
  ⟨[1, 2, 3], 2, 0, by decide⟩

/-! ### Requirement 1: CAS-Guarded Lease Acquisition vs. Blind Lease Bug -/

/-- CAS-guarded lease acquisition: atomically checks `!closeRequested && !closed`,
    then splits `ownerPerm` and records the new active lease permission. -/
def tryLease? (s : MMapRegion) : Option (MMapRegion × FracPerm) :=
  if s.closeRequested || s.closed then
    none
  else
    let (owner', lp) := FracPerm.split s.ownerPerm
    let s' :=
      { s with
        ownerPerm  := owner'
        leasePerms := lp :: s.leasePerms
        leases     := s.leases + 1 }
    some (s', lp)

/-- Request graceful close of the mapping (prevents new CAS-guarded leases). -/
def requestClose (s : MMapRegion) : MMapRegion :=
  { s with closeRequested := true }

/-- Buggy unguarded lease acquisition modeling `lavinmq/src/lavinmq/mfile.cr:177-180`
    (`@leases.add(1)` without checking `@close_requested` or `@closed`). -/
def blindLeaseBuggy (s : MMapRegion) : MMapRegion :=
  { s with leases := s.leases + 1 }

/-- Release a previously acquired lease by merging its permission back into `ownerPerm`. -/
def releaseLease? (s : MMapRegion) (lp : FracPerm) : Option MMapRegion :=
  match s.leasePerms with
  | [] => none
  | head :: rest =>
    if FracPerm.valEq head lp then
      match FracPerm.merge s.ownerPerm head with
      | none => none
      | some owner' =>
        some { s with
          ownerPerm  := owner'
          leasePerms := rest
          leases     := s.leases - 1 }
    else
      none

/-- Release the head active lease (guaranteed to succeed under `MMapInv`). -/
def releaseHeadLease? (s : MMapRegion) : Option MMapRegion :=
  match s.leasePerms with
  | [] => none
  | head :: rest =>
    match FracPerm.merge s.ownerPerm head with
    | none => none
    | some owner' =>
      some { s with
        ownerPerm  := owner'
        leasePerms := rest
        leases     := s.leases - 1 }

theorem tryLease_preserves_inv (s s' : MMapRegion) (lp : FracPerm)
    (hInv : MMapInv s) (hStep : tryLease? s = some (s', lp)) :
    MMapInv s' := by
  unfold tryLease? at hStep
  by_cases hc : s.closeRequested || s.closed
  · simp [hc] at hStep
  · simp [hc] at hStep
    rcases hStep with ⟨rfl, rfl⟩
    rcases hInv with ⟨hlen, hwp, hcs, hsnap, hord, hbp, hlcnt, hmap, hcl, hsum⟩
    have hnotcl : s.closed = false := by
      cases h : s.closed <;> simp [h] at hc ⊢
    refine ⟨hlen, hwp, hcs, hsnap, hord, hbp, by simp [hlcnt], hmap, ?_, ?_⟩
    · intro hct
      simp [hnotcl] at hct
    · have heq := leaseRatSum_split_eq s.ownerPerm s.leasePerms
      exact leasePermSumEqOne_of_ratEq (leaseRatSum_den_pos _) heq hsum

theorem tryLease_preserves_inv_nonvacuous :
    ∃ (s s' : MMapRegion) (lp : FracPerm),
      MMapInv s ∧ tryLease? s = some (s', lp) := by
  let s0 := MMapRegion.init 16
  refine ⟨s0, { s0 with ownerPerm := FracPerm.half, leasePerms := [FracPerm.half], leases := 1 },
    FracPerm.half, init_satisfies_inv 16, ?_⟩
  simp [tryLease?, s0, MMapRegion.init, FracPerm.split, FracPerm.full, FracPerm.half]

theorem tryLease_blocked_when_close_requested (s : MMapRegion)
    (hClose : s.closeRequested = true) :
    tryLease? s = none := by
  simp [tryLease?, hClose]

theorem tryLease_blocked_when_close_requested_nonvacuous :
    ∃ s : MMapRegion, s.closeRequested = true :=
  ⟨requestClose (MMapRegion.init 16), rfl⟩

theorem tryLease_blocked_when_closed (s : MMapRegion)
    (hClosed : s.closed = true) :
    tryLease? s = none := by
  simp [tryLease?, hClosed]

theorem tryLease_blocked_when_closed_nonvacuous :
    ∃ s : MMapRegion, s.closed = true :=
  ⟨{ requestClose (MMapRegion.init 16) with mapped := false, closed := true }, rfl⟩

theorem releaseHeadLease_preserves_inv (s s' : MMapRegion)
    (hInv : MMapInv s) (hStep : releaseHeadLease? s = some s') :
    MMapInv s' := by
  rcases hInv with ⟨hlen, hwp, hcs, hsnap, hord, hbp, hlcnt, hmap, hcl, hsum⟩
  unfold releaseHeadLease? at hStep
  cases hps : s.leasePerms with
  | nil => simp [hps] at hStep
  | cons head rest =>
    rw [hps] at hStep hsum hlcnt
    cases hm : FracPerm.merge s.ownerPerm head with
    | none => simp [hm] at hStep
    | some owner' =>
      simp [hm] at hStep
      subst hStep
      have hnotcl : s.closed = false := by
        cases h : s.closed
        · rfl
        · have := (hcl h).2.1
          simp [hps] at this
      have hlcnt' : s.leases - 1 = rest.length := by
        simp at hlcnt
        omega
      refine ⟨hlen, hwp, hcs, hsnap, hord, hbp, hlcnt', hmap, ?_, ?_⟩
      · intro hct
        simp [hnotcl] at hct
      · have heq := leaseRatSum_merge_eq s.ownerPerm head owner' rest hm
        exact leasePermSumEqOne_of_ratEq (leaseRatSum_den_pos _) heq hsum

theorem releaseHeadLease_preserves_inv_nonvacuous :
    ∃ (s s' : MMapRegion), MMapInv s ∧ releaseHeadLease? s = some s' := by
  let s1 : MMapRegion :=
    { (MMapRegion.init 16) with
      ownerPerm := FracPerm.half
      leasePerms := [FracPerm.half]
      leases := 1 }
  rcases owner_merge_lease_succeeds FracPerm.half FracPerm.half []
    (by simp [leasePermSumEqOne, leaseRatSum, FracPerm.half]) with ⟨m, hm, _⟩
  refine ⟨s1, { s1 with ownerPerm := m, leasePerms := [], leases := 0 }, ?_, ?_⟩
  · simp [MMapInv, s1, MMapRegion.init, leasePermSumEqOne, leaseRatSum, FracPerm.half,
      MemoryOrder.hasRelease]
  · simp [releaseHeadLease?, s1, hm]

/-- Concrete race witness matching `lavinmq/src/lavinmq/mfile.cr:170-180`:
    1. Start from a valid open region `s0` with `leases = 0`.
    2. Closer sets `closeRequested = true` and unmaps (`s2.closed = true, s2.mapped = false`).
    3. Concurrent reader executes `blindLeaseBuggy` (no check on `closeRequested`/`closed`),
       obtaining `s3` with `s3.leases = 1` on an unmapped (`s3.mapped = false`) region! -/
theorem blind_lease_races_with_close :
    ∃ s0 s1 s2 s3 : MMapRegion,
      MMapInv s0 ∧
      s1 = requestClose s0 ∧
      s2 = { s1 with mapped := false, closed := true } ∧
      MMapInv s2 ∧
      s3 = blindLeaseBuggy s2 ∧
      s3.leases = 1 ∧
      s3.closeRequested = true ∧
      s3.closed = true ∧
      s3.mapped = false ∧
      tryLease? s2 = none := by
  let s0 := MMapRegion.init 16
  let s1 := requestClose s0
  let s2 := { s1 with mapped := false, closed := true }
  let s3 := blindLeaseBuggy s2
  refine ⟨s0, s1, s2, s3, init_satisfies_inv 16, rfl, rfl, ?_, rfl, rfl, rfl, rfl, rfl, ?_⟩
  · simp [MMapInv, s2, s1, s0, requestClose, MMapRegion.init, leasePermSumEqOne, leaseRatSum,
      FracPerm.full, MemoryOrder.hasRelease]
  · simp [tryLease?, s2, s1, requestClose]

/-! ### Requirement 2: No Reclamation or In-Place Shrinking Under Active Leases -/

/-- Unmap the entire region. Requires `mapped`, `closeRequested`, `leases = 0`,
    and full exclusive permission `1` (`FracPerm.isFull callerPerm`). -/
def munmap? (s : MMapRegion) (callerPerm : FracPerm) : Option MMapRegion :=
  if s.mapped && s.closeRequested && s.leases == 0 && decide (FracPerm.isFull callerPerm) then
    some { s with mapped := false, closed := true }
  else
    none

/-- Contract the file and mapping to `newCap < s.capacity` via `ftruncate`.
    Requires `mapped`, `leases = 0`, and full exclusive permission `1`. -/
def ftruncate? (s : MMapRegion) (callerPerm : FracPerm) (newCap : Nat) : Option MMapRegion :=
  if s.mapped && decide (newCap < s.capacity) && s.leases == 0 && decide (FracPerm.isFull callerPerm) then
    let newWrite := Nat.min s.writePos newCap
    let newCommit := Nat.min s.committedSize newCap
    let newBytes := s.bytes.take newCap
    some { s with
      bytes             := newBytes
      capacity          := newCap
      writePos          := newWrite
      committedSize     := newCommit
      committedSnapshot := newBytes.take newCommit
      dirtyFrom         := Nat.min s.dirtyFrom newCap }
  else
    none

/-- Shrink the mapping in place via `mremap`.
    Requires `mapped`, `newCap < s.capacity`, `leases = 0`, and full exclusive permission `1`. -/
def shrinkMremap? (s : MMapRegion) (callerPerm : FracPerm) (newCap : Nat) : Option MMapRegion :=
  if s.mapped && decide (newCap < s.capacity) && s.leases == 0 && decide (FracPerm.isFull callerPerm) then
    let newWrite := Nat.min s.writePos newCap
    let newCommit := Nat.min s.committedSize newCap
    let newBytes := s.bytes.take newCap
    some { s with
      bytes             := newBytes
      capacity          := newCap
      writePos          := newWrite
      committedSize     := newCommit
      committedSnapshot := newBytes.take newCommit
      dirtyFrom         := Nat.min s.dirtyFrom newCap }
  else
    none

theorem munmap_blocked_with_active_lease (s : MMapRegion) (callerPerm : FracPerm)
    (hLease : 0 < s.leases) :
    munmap? s callerPerm = none := by
  have hne : (s.leases == 0) = false := by
    cases h : s.leases with
    | zero => omega
    | succ _ => rfl
  simp [munmap?, hne]

theorem munmap_blocked_with_active_lease_nonvacuous :
    ∃ (s : MMapRegion) (_p : FracPerm), 0 < s.leases ∧ MMapInv s := by
  refine ⟨{ (MMapRegion.init 16) with
    ownerPerm := FracPerm.half
    leasePerms := [FracPerm.half]
    leases := 1 }, FracPerm.full, by decide, ?_⟩
  simp [MMapInv, MMapRegion.init, leasePermSumEqOne, leaseRatSum, FracPerm.half,
    MemoryOrder.hasRelease]

theorem ftruncate_blocked_with_active_lease (s : MMapRegion) (callerPerm : FracPerm) (newCap : Nat)
    (hLease : 0 < s.leases) :
    ftruncate? s callerPerm newCap = none := by
  have hne : (s.leases == 0) = false := by
    cases h : s.leases with
    | zero => omega
    | succ _ => rfl
  simp [ftruncate?, hne]

theorem ftruncate_blocked_with_active_lease_nonvacuous :
    ∃ (s : MMapRegion) (_p : FracPerm) (newCap : Nat), 0 < s.leases ∧ newCap < s.capacity ∧ MMapInv s := by
  refine ⟨{ (MMapRegion.init 16) with
    ownerPerm := FracPerm.half
    leasePerms := [FracPerm.half]
    leases := 1 }, FracPerm.full, 8, by decide, by simp [MMapRegion.init], ?_⟩
  simp [MMapInv, MMapRegion.init, leasePermSumEqOne, leaseRatSum, FracPerm.half,
    MemoryOrder.hasRelease]

theorem shrink_mremap_blocked_with_active_lease (s : MMapRegion) (callerPerm : FracPerm) (newCap : Nat)
    (hLease : 0 < s.leases) :
    shrinkMremap? s callerPerm newCap = none := by
  have hne : (s.leases == 0) = false := by
    cases h : s.leases with
    | zero => omega
    | succ _ => rfl
  simp [shrinkMremap?, hne]

theorem shrink_mremap_blocked_with_active_lease_nonvacuous :
    ∃ (s : MMapRegion) (_p : FracPerm) (newCap : Nat), 0 < s.leases ∧ newCap < s.capacity ∧ MMapInv s := by
  refine ⟨{ (MMapRegion.init 16) with
    ownerPerm := FracPerm.half
    leasePerms := [FracPerm.half]
    leases := 1 }, FracPerm.full, 8, by decide, by simp [MMapRegion.init], ?_⟩
  simp [MMapInv, MMapRegion.init, leasePermSumEqOne, leaseRatSum, FracPerm.half,
    MemoryOrder.hasRelease]

/-- Core lifetime safety theorem: whenever any active lease exists in a valid `MMapRegion`,
    (1) the mapping is still live (`mapped = true ∧ closed = false`),
    (2) the owner does NOT hold full exclusive permission (via `FracPerm.full_perm_is_exclusive`),
    (3) `munmap?`, `ftruncate?`, and `shrinkMremap?` are ALL blocked for every caller permission. -/
theorem no_uaf_with_active_lease (s : MMapRegion) (lp : FracPerm) (rest : List FracPerm)
    (callerPerm : FracPerm) (newCap : Nat)
    (hInv : MMapInv s)
    (hActive : s.leasePerms = lp :: rest) :
    s.mapped = true ∧
    s.closed = false ∧
    ¬ FracPerm.isFull s.ownerPerm ∧
    munmap? s callerPerm = none ∧
    ftruncate? s callerPerm newCap = none ∧
    shrinkMremap? s callerPerm newCap = none := by
  rcases hInv with ⟨_, _, _, _, _, _, hlcnt, hmap, hcl, hsum⟩
  have hpos : 0 < s.leases := by
    rw [hlcnt, hActive]
    simp
  have hnotcl : s.closed = false := by
    cases h : s.closed
    · rfl
    · have := (hcl h).2.1
      rw [hActive] at this
      cases this
  have hmapped : s.mapped = true := by
    simp [hmap, hnotcl]
  have hnotfull : ¬ FracPerm.isFull s.ownerPerm := by
    rw [hActive] at hsum
    exact owner_not_isFull_of_active_lease s.ownerPerm lp rest hsum
  exact ⟨hmapped, hnotcl, hnotfull,
    munmap_blocked_with_active_lease s callerPerm hpos,
    ftruncate_blocked_with_active_lease s callerPerm newCap hpos,
    shrink_mremap_blocked_with_active_lease s callerPerm newCap hpos⟩

theorem no_uaf_with_active_lease_nonvacuous :
    ∃ (s : MMapRegion) (lp : FracPerm) (rest : List FracPerm) (_callerPerm : FracPerm) (_newCap : Nat),
      MMapInv s ∧ s.leasePerms = lp :: rest := by
  refine ⟨{ (MMapRegion.init 16) with
    ownerPerm := FracPerm.half
    leasePerms := [FracPerm.half]
    leases := 1 }, FracPerm.half, [], FracPerm.full, 8, ?_, rfl⟩
  simp [MMapInv, MMapRegion.init, leasePermSumEqOne, leaseRatSum, FracPerm.half,
    MemoryOrder.hasRelease]

theorem munmap_preserves_inv (s s' : MMapRegion) (callerPerm : FracPerm)
    (hInv : MMapInv s) (hStep : munmap? s callerPerm = some s') :
    MMapInv s' := by
  unfold munmap? at hStep
  cases hcond : (s.mapped && s.closeRequested && s.leases == 0 && decide (FracPerm.isFull callerPerm)) with
  | false => simp [hcond] at hStep
  | true =>
    simp [hcond] at hStep
    subst hStep
    rcases hInv with ⟨hlen, hwp, hcs, hsnap, hord, hbp, hlcnt, _, _, hsum⟩
    have hcr : s.closeRequested = true := by
      cases h : s.closeRequested <;> simp [h] at hcond ⊢
    have hz : s.leases = 0 := by
      cases h : s.leases with
      | zero => rfl
      | succ n => simp [h] at hcond
    have hnil : s.leasePerms = [] := by
      cases h : s.leasePerms with
      | nil => rfl
      | cons _ _ =>
        rw [h] at hlcnt
        simp at hlcnt
        omega
    refine ⟨hlen, hwp, hcs, hsnap, hord, hbp, hlcnt, rfl, ?_, hsum⟩
    intro _
    exact ⟨hz, hnil, hcr⟩

theorem munmap_preserves_inv_nonvacuous :
    ∃ (s s' : MMapRegion) (p : FracPerm),
      MMapInv s ∧ munmap? s p = some s' := by
  let s := requestClose (MMapRegion.init 16)
  refine ⟨s, { s with mapped := false, closed := true }, FracPerm.full, ?_, ?_⟩
  · simp [MMapInv, s, requestClose, MMapRegion.init, leasePermSumEqOne, leaseRatSum,
      FracPerm.full, MemoryOrder.hasRelease]
  · simp [munmap?, s, requestClose, MMapRegion.init, FracPerm.isFull, FracPerm.full]

theorem ftruncate_preserves_inv (s s' : MMapRegion) (callerPerm : FracPerm) (newCap : Nat)
    (hInv : MMapInv s) (hStep : ftruncate? s callerPerm newCap = some s') :
    MMapInv s' := by
  unfold ftruncate? at hStep
  by_cases hcond : s.mapped && decide (newCap < s.capacity) && s.leases == 0 && decide (FracPerm.isFull callerPerm)
  · simp [hcond] at hStep
    subst hStep
    rcases hInv with ⟨hlen, hwp, hcs, _, hord, hbp, hlcnt, hmap, hcl, hsum⟩
    have hlt : newCap < s.capacity := by
      by_cases h : newCap < s.capacity
      · exact h
      · simp [h] at hcond
    have hnewlen : (s.bytes.take newCap).length = newCap := by
      rw [List.length_take, hlen]
      omega
    refine ⟨hnewlen, Nat.min_le_right _ _, ?_, rfl, hord, ?_, hlcnt, hmap, hcl, hsum⟩
    · dsimp only
      exact Nat.le_min.mpr ⟨Nat.le_trans (Nat.min_le_left _ _) hcs, Nat.min_le_right _ _⟩
    · intro hpending
      dsimp only
      have hle := hbp hpending
      exact Nat.le_min.mpr ⟨Nat.le_trans (Nat.min_le_left _ _) hle, Nat.min_le_right _ _⟩
  · simp [hcond] at hStep

theorem ftruncate_preserves_inv_nonvacuous :
    ∃ (s s' : MMapRegion) (p : FracPerm) (newCap : Nat),
      MMapInv s ∧ ftruncate? s p newCap = some s' := by
  let s := MMapRegion.init 16
  refine ⟨s, { s with
    bytes := s.bytes.take 8
    capacity := 8
    writePos := 0
    committedSize := 0
    committedSnapshot := (s.bytes.take 8).take 0
    dirtyFrom := 0 }, FracPerm.full, 8, init_satisfies_inv 16, ?_⟩
  simp [ftruncate?, s, MMapRegion.init, FracPerm.isFull, FracPerm.full]

theorem shrinkMremap_preserves_inv (s s' : MMapRegion) (callerPerm : FracPerm) (newCap : Nat)
    (hInv : MMapInv s) (hStep : shrinkMremap? s callerPerm newCap = some s') :
    MMapInv s' := by
  have heq : shrinkMremap? s callerPerm newCap = ftruncate? s callerPerm newCap := rfl
  rw [heq] at hStep
  exact ftruncate_preserves_inv s s' callerPerm newCap hInv hStep

theorem shrinkMremap_preserves_inv_nonvacuous :
    ∃ (s s' : MMapRegion) (p : FracPerm) (newCap : Nat),
      MMapInv s ∧ shrinkMremap? s p newCap = some s' :=
  ftruncate_preserves_inv_nonvacuous

/-! ### Requirement 3: Write Cursor vs. Atomic `:release`/`:acquire` `committedSize` -/

/-- Append a byte at `writePos`, leaving `committedSize` and `committedSnapshot` untouched. -/
def appendByte? (s : MMapRegion) (b : UInt8) : Option MMapRegion :=
  if s.mapped && decide (s.writePos < s.capacity) then
    some { s with
      bytes    := setByteInBounds s.bytes s.writePos b
      writePos := s.writePos + 1 }
  else
    none

/-- In-place backpatch in the uncommitted tail `[committedSize, writePos)`.
    Marks `backpatchPending := true` and records the earliest dirty offset `dirtyFrom`. -/
def backpatchByte? (s : MMapRegion) (off : Nat) (b : UInt8) : Option MMapRegion :=
  if s.mapped && decide (s.committedSize ≤ off) && decide (off < s.writePos) then
    let newDirty := if s.backpatchPending then Nat.min s.dirtyFrom off else off
    some { s with
      bytes            := setByteInBounds s.bytes off b
      backpatchPending := true
      dirtyFrom        := newDirty }
  else
    none

/-- Complete an in-place backpatch phase so `committedSize` may be published. -/
def finishBackpatch (s : MMapRegion) : MMapRegion :=
  { s with backpatchPending := false }

/-- Atomically publish `writePos` as the new `committedSize`.
    Requires `mapped`, `!backpatchPending`, and at least `:release` ordering. -/
def publishCommitted? (s : MMapRegion) (order : MemoryOrder) : Option MMapRegion :=
  if s.mapped && !s.backpatchPending && order.hasRelease then
    some { s with
      committedSize     := s.writePos
      committedSnapshot := s.bytes.take s.writePos
      sizeOrder         := order }
  else
    none

/-- Reader access through `:acquire`-ordered `committedSize`.
    Only indices strictly below `committedSize` are readable. -/
def readCommitted? (s : MMapRegion) (order : MemoryOrder) (i : Nat) : Option UInt8 :=
  if s.mapped && order.hasAcquire && decide (i < s.committedSize) then
    s.bytes[i]?
  else
    none

theorem appendByte_preserves_inv (s s' : MMapRegion) (b : UInt8)
    (hInv : MMapInv s) (hStep : appendByte? s b = some s') :
    MMapInv s' := by
  unfold appendByte? at hStep
  by_cases hcond : s.mapped && decide (s.writePos < s.capacity)
  · simp [hcond] at hStep
    subst hStep
    rcases hInv with ⟨hlen, hwp, hcs, hsnap, hord, hbp, hlcnt, hmap, hcl, hsum⟩
    have hlt : s.writePos < s.capacity := by
      by_cases h : s.writePos < s.capacity
      · exact h
      · simp [h] at hcond
    have htake : (setByteInBounds s.bytes s.writePos b).take s.committedSize = s.bytes.take s.committedSize :=
      setByteInBounds_take_of_le s.bytes s.writePos s.committedSize b hcs
    refine ⟨by rw [setByteInBounds_length, hlen], by dsimp only; omega, by dsimp only; omega,
      by rw [htake, hsnap], hord, hbp, hlcnt, hmap, hcl, hsum⟩
  · simp [hcond] at hStep

theorem appendByte_preserves_inv_nonvacuous :
    ∃ (s s' : MMapRegion) (b : UInt8), MMapInv s ∧ appendByte? s b = some s' := by
  let s0 := MMapRegion.init 16
  refine ⟨s0, { s0 with bytes := setByteInBounds s0.bytes 0 0x42, writePos := 1 }, 0x42,
    init_satisfies_inv 16, rfl⟩

theorem backpatchByte_preserves_inv (s s' : MMapRegion) (off : Nat) (b : UInt8)
    (hInv : MMapInv s) (hStep : backpatchByte? s off b = some s') :
    MMapInv s' := by
  unfold backpatchByte? at hStep
  by_cases hcond : s.mapped && decide (s.committedSize ≤ off) && decide (off < s.writePos)
  · simp [hcond] at hStep
    subst hStep
    rcases hInv with ⟨hlen, hwp, hcs, hsnap, hord, hbp, hlcnt, hmap, hcl, hsum⟩
    have hge : s.committedSize ≤ off := by
      by_cases h : s.committedSize ≤ off
      · exact h
      · simp [h] at hcond
    have htake : (setByteInBounds s.bytes off b).take s.committedSize = s.bytes.take s.committedSize :=
      setByteInBounds_take_of_le s.bytes off s.committedSize b hge
    refine ⟨by rw [setByteInBounds_length, hlen], hwp, hcs,
      by rw [htake, hsnap], hord, ?_, hlcnt, hmap, hcl, hsum⟩
    intro _
    dsimp only
    by_cases hp : s.backpatchPending = true
    · simp [hp]
      have hold := hbp hp
      exact Nat.le_min.mpr ⟨hold, hge⟩
    · have hf : s.backpatchPending = false := by
        cases h : s.backpatchPending <;> simp [h] at hp ⊢
      simp [hf, hge]
  · simp [hcond] at hStep

theorem backpatchByte_preserves_inv_nonvacuous :
    ∃ (s s' : MMapRegion) (off : Nat) (b : UInt8),
      MMapInv s ∧ backpatchByte? s off b = some s' := by
  let s0 := MMapRegion.init 16
  let s1 := { s0 with writePos := 4 }
  let s2 := { s1 with bytes := setByteInBounds s1.bytes 0 0x7F, backpatchPending := true, dirtyFrom := 0 }
  refine ⟨s1, s2, 0, 0x7F, ?_, rfl⟩
  simp [MMapInv, s1, s0, MMapRegion.init, leasePermSumEqOne, leaseRatSum, FracPerm.full,
    MemoryOrder.hasRelease]

theorem publishCommitted_preserves_inv (s s' : MMapRegion) (order : MemoryOrder)
    (hInv : MMapInv s) (hStep : publishCommitted? s order = some s') :
    MMapInv s' := by
  unfold publishCommitted? at hStep
  by_cases hcond : s.mapped && !s.backpatchPending && order.hasRelease
  · simp [hcond] at hStep
    subst hStep
    rcases hInv with ⟨hlen, hwp, _, _, _, _, hlcnt, hmap, hcl, hsum⟩
    have hrel : order.hasRelease = true := by
      cases h : order.hasRelease <;> simp [h] at hcond ⊢
    refine ⟨hlen, hwp, Nat.le_refl _, rfl, hrel, ?_, hlcnt, hmap, hcl, hsum⟩
    intro hbp
    cases h : s.backpatchPending <;> simp [h] at hcond hbp
  · simp [hcond] at hStep

theorem publishCommitted_preserves_inv_nonvacuous :
    ∃ (s s' : MMapRegion) (order : MemoryOrder),
      MMapInv s ∧ publishCommitted? s order = some s' := by
  let s1 := { MMapRegion.init 16 with writePos := 4 }
  refine ⟨s1, { s1 with committedSize := 4, committedSnapshot := s1.bytes.take 4, sizeOrder := .release },
    .release, ?_, rfl⟩
  simp [MMapInv, s1, MMapRegion.init, leasePermSumEqOne, leaseRatSum, FracPerm.full,
    MemoryOrder.hasRelease]

theorem publish_blocked_while_backpatch_pending (s : MMapRegion) (order : MemoryOrder)
    (hPending : s.backpatchPending = true) :
    publishCommitted? s order = none := by
  simp [publishCommitted?, hPending]

theorem publish_blocked_while_backpatch_pending_nonvacuous :
    ∃ (s : MMapRegion) (_order : MemoryOrder), s.backpatchPending = true :=
  ⟨{ MMapRegion.init 16 with writePos := 4, backpatchPending := true, dirtyFrom := 0 }, .release, rfl⟩

theorem publish_requires_release_order (s : MMapRegion) (order : MemoryOrder)
    (hNoRel : order.hasRelease = false) :
    publishCommitted? s order = none := by
  simp [publishCommitted?, hNoRel]

theorem publish_requires_release_order_nonvacuous :
    ∃ (_s : MMapRegion) (order : MemoryOrder), order.hasRelease = false :=
  ⟨MMapRegion.init 16, .relaxed, rfl⟩

theorem read_requires_acquire_order (s : MMapRegion) (order : MemoryOrder) (i : Nat)
    (hNoAcq : order.hasAcquire = false) :
    readCommitted? s order i = none := by
  simp [readCommitted?, hNoAcq]

theorem read_requires_acquire_order_nonvacuous :
    ∃ (_s : MMapRegion) (order : MemoryOrder) (_i : Nat), order.hasAcquire = false :=
  ⟨MMapRegion.init 16, .relaxed, 0, rfl⟩

/-- Key cursor-separation theorem: while an in-place backpatch is pending in a valid
    `MMapRegion`, (1) `publishCommitted?` is blocked for every memory ordering,
    (2) any byte read via `:acquire`-ordered `readCommitted?` lies strictly below both
        `committedSize` and `dirtyFrom` and equals the previously committed snapshot,
    (3) reading at any offset `≥ committedSize` (including `dirtyFrom`) returns `none`. -/
theorem reader_never_observes_uncommitted_backpatch
    (s : MMapRegion) (acqOrder relOrder : MemoryOrder) (i : Nat) (b : UInt8)
    (hInv : MMapInv s)
    (hPending : s.backpatchPending = true)
    (hRead : readCommitted? s acqOrder i = some b) :
    i < s.committedSize ∧
    i < s.dirtyFrom ∧
    s.committedSnapshot[i]? = some b ∧
    publishCommitted? s relOrder = none ∧
    readCommitted? s acqOrder s.dirtyFrom = none := by
  rcases hInv with ⟨_, _, _, hsnap, _, hbp, _, _, _, _⟩
  have hdirty : s.committedSize ≤ s.dirtyFrom := hbp hPending
  unfold readCommitted? at hRead
  by_cases hcond : s.mapped && acqOrder.hasAcquire && decide (i < s.committedSize)
  · simp [hcond] at hRead
    have hlt : i < s.committedSize := by
      by_cases h : i < s.committedSize
      · exact h
      · simp [h] at hcond
    have hltDirty : i < s.dirtyFrom := Nat.lt_of_lt_of_le hlt hdirty
    have hsnapGet : s.committedSnapshot[i]? = some b := by
      rw [hsnap, List.getElem?_take_of_lt hlt]
      exact hRead
    have hpub : publishCommitted? s relOrder = none :=
      publish_blocked_while_backpatch_pending s relOrder hPending
    have hreadDirty : readCommitted? s acqOrder s.dirtyFrom = none := by
      have hnotlt : ¬ (s.dirtyFrom < s.committedSize) := by omega
      simp [readCommitted?, hnotlt]
    exact ⟨hlt, hltDirty, hsnapGet, hpub, hreadDirty⟩
  · simp [hcond] at hRead

theorem reader_never_observes_uncommitted_backpatch_nonvacuous :
    ∃ (s : MMapRegion) (acqOrder _relOrder : MemoryOrder) (i : Nat) (b : UInt8),
      MMapInv s ∧ s.backpatchPending = true ∧ readCommitted? s acqOrder i = some b := by
  let s0 : MMapRegion :=
    { (MMapRegion.init 16) with
      bytes             := setByteInBounds (List.replicate 16 0) 0 0xAA
      writePos          := 4
      committedSize     := 2
      committedSnapshot := (setByteInBounds (List.replicate 16 0) 0 0xAA).take 2
      backpatchPending  := true
      dirtyFrom         := 2 }
  refine ⟨s0, .acquire, .release, 0, 0xAA, ?_, rfl, ?_⟩
  · simp [MMapInv, s0, MMapRegion.init, setByteInBounds, leasePermSumEqOne, leaseRatSum,
      FracPerm.full, MemoryOrder.hasRelease]
  · simp [readCommitted?, s0, MMapRegion.init, setByteInBounds, MemoryOrder.hasAcquire]

/-- Both `appendByte?` and `backpatchByte?` leave every `:acquire` reader observation
    identically unchanged. -/
theorem append_and_backpatch_preserve_committed_reads
    (s s1 s2 : MMapRegion) (appB bpB : UInt8) (off : Nat) (order : MemoryOrder) (i : Nat)
    (hInv : MMapInv s)
    (hApp : appendByte? s appB = some s1)
    (hBp : backpatchByte? s1 off bpB = some s2) :
    s2.committedSize = s.committedSize ∧
    s2.committedSnapshot = s.committedSnapshot ∧
    readCommitted? s2 order i = readCommitted? s order i := by
  have hcs : s.committedSize ≤ s.writePos := hInv.2.2.1
  unfold appendByte? at hApp
  by_cases ha : s.mapped && decide (s.writePos < s.capacity)
  · simp [ha] at hApp
    subst hApp
    unfold backpatchByte? at hBp
    by_cases hb : s.mapped && decide (s.committedSize ≤ off) && decide (off < s.writePos + 1)
    · simp [hb] at hBp
      subst hBp
      have hge : s.committedSize ≤ off := by
        by_cases h : s.committedSize ≤ off
        · exact h
        · simp [h] at hb
      refine ⟨rfl, rfl, ?_⟩
      unfold readCommitted?
      by_cases hi : i < s.committedSize
      · have h1 : i < off := Nat.lt_of_lt_of_le hi hge
        have hwp : i < s.writePos := Nat.lt_of_lt_of_le hi hcs
        simp [hi, setByteInBounds_getElem?_of_lt _ _ _ _ h1,
          setByteInBounds_getElem?_of_lt _ _ _ _ hwp]
      · simp [hi]
    · simp [hb] at hBp
  · simp [ha] at hApp

theorem append_and_backpatch_preserve_committed_reads_nonvacuous :
    ∃ (s s1 s2 : MMapRegion) (appB bpB : UInt8) (off : Nat),
      MMapInv s ∧ appendByte? s appB = some s1 ∧ backpatchByte? s1 off bpB = some s2 := by
  let s := MMapRegion.init 16
  let s1 : MMapRegion :=
    { s with bytes := setByteInBounds s.bytes 0 0x11, writePos := 1 }
  let s2 : MMapRegion :=
    { s1 with bytes := setByteInBounds s1.bytes 0 0x22, backpatchPending := true, dirtyFrom := 0 }
  exact ⟨s, s1, s2, 0x11, 0x22, 0, init_satisfies_inv 16, rfl, rfl⟩

end CrystalStorage
