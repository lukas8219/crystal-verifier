namespace CrystalCSL

/-- Memory ordering annotations matching Crystal's `Atomic::Ordering` / C11 memory model. -/
inductive MemoryOrder where
  | relaxed
  | acquire
  | release
  | acqRel
  | seqCst
  deriving Repr, DecidableEq, BEq

namespace MemoryOrder

/-- True when the ordering provides an acquire barrier on reads. -/
def hasAcquire : MemoryOrder → Bool
  | .acquire => true
  | .acqRel  => true
  | .seqCst  => true
  | _        => false

/-- True when the ordering provides a release barrier on writes. -/
def hasRelease : MemoryOrder → Bool
  | .release => true
  | .acqRel  => true
  | .seqCst  => true
  | _        => false

/-- Numeric strength order for comparing memory orderings. -/
def strength : MemoryOrder → Nat
  | .relaxed => 0
  | .acquire => 1
  | .release => 1
  | .acqRel  => 2
  | .seqCst  => 3

/-- Ordering refinement: `o1` is at least as strong as `o2`. -/
def atLeast (o1 o2 : MemoryOrder) : Prop :=
  o2.strength ≤ o1.strength ∧
  (o2.hasAcquire = true → o1.hasAcquire = true) ∧
  (o2.hasRelease = true → o1.hasRelease = true)

theorem seqCst_atLeast_all (o : MemoryOrder) : atLeast .seqCst o := by
  cases o <;> simp [atLeast, strength, hasAcquire, hasRelease]

theorem atLeast_refl (o : MemoryOrder) : atLeast o o :=
  ⟨Nat.le_refl _, fun h => h, fun h => h⟩

theorem atLeast_trans (a b c : MemoryOrder) (hab : atLeast a b) (hbc : atLeast b c) :
    atLeast a c :=
  ⟨Nat.le_trans hbc.1 hab.1, fun hc => hab.2.1 (hbc.2.1 hc), fun hc => hab.2.2 (hbc.2.2 hc)⟩

theorem atLeast_trans_nonvacuous :
    ∃ a b c : MemoryOrder, atLeast a b ∧ atLeast b c :=
  ⟨.seqCst, .acqRel, .acquire, seqCst_atLeast_all .acqRel, by simp [atLeast, strength, hasAcquire, hasRelease]⟩

end MemoryOrder

/-- Primitive atomic operations over an `Atomic(Val)` cell with explicit memory orders. -/
inductive AtomicOp (Val : Type) where
  | load     (order : MemoryOrder)
  | store    (newVal : Val) (order : MemoryOrder)
  | cas      (expected newVal : Val) (succOrder failOrder : MemoryOrder)
  | fetchAdd (delta : Nat) (order : MemoryOrder)
  | fetchSub (delta : Nat) (order : MemoryOrder)
  deriving Repr

/-- Small-step semantics of atomic primitives on a `Nat` word.
    Note: `fetchSub` saturates at `0` unless guarded by the enclosing `TokenSM`. -/
def atomicStepNat (s : Nat) (op : AtomicOp Nat) (s' : Nat) : Prop :=
  match op with
  | .load _ =>
    s' = s
  | .store v _ =>
    s' = v
  | .cas expected desired _ _ =>
    if s = expected then s' = desired else s' = s
  | .fetchAdd delta _ =>
    s' = s + delta
  | .fetchSub delta _ =>
    s' = s - delta

/-- Small-step semantics of CAS / load / store on an arbitrary value type with decidable equality. -/
def atomicStepGeneric {Val : Type} [DecidableEq Val]
    (add : Val → Nat → Val) (sub : Val → Nat → Val)
    (s : Val) (op : AtomicOp Val) (s' : Val) : Prop :=
  match op with
  | .load _ =>
    s' = s
  | .store v _ =>
    s' = v
  | .cas expected desired _ _ =>
    if s = expected then s' = desired else s' = s
  | .fetchAdd delta _ =>
    s' = add s delta
  | .fetchSub delta _ =>
    s' = sub s delta

/-- Tokenized State Machine abstraction with explicit initial state predicate,
    global invariant, per-operation guard, transition relation, and preservation proofs. -/
structure TokenSM (State Op : Type) where
  init               : State → Prop
  inv                : State → Prop
  guard              : State → Op → Prop
  step               : State → Op → State → Prop
  init_inv           : ∀ s, init s → inv s
  step_preserves_inv : ∀ s op s', inv s → guard s op → step s op s' → inv s'

/-- Inductive reachability relation over a `TokenSM`. -/
inductive Reachable {State Op : Type} (sm : TokenSM State Op) : State → Prop where
  | init {s : State} (h : sm.init s) : Reachable sm s
  | step {s s' : State} {op : Op}
      (hr : Reachable sm s)
      (hg : sm.guard s op)
      (hs : sm.step s op s') : Reachable sm s'

/-- Multi-step execution of a finite trace of operations. -/
def TraceStep {State Op : Type} (sm : TokenSM State Op) : List Op → State → State → Prop
  | [],        s, s' => s = s'
  | op :: ops, s, s' => ∃ sMid, sm.guard s op ∧ sm.step s op sMid ∧ TraceStep sm ops sMid s'

/-- A single guarded step preserves the state machine invariant. -/
theorem token_sm_step_preserves_inv {State Op : Type}
    (sm : TokenSM State Op)
    (s s' : State) (op : Op)
    (hInv : sm.inv s) (hGuard : sm.guard s op) (hStep : sm.step s op s') :
    sm.inv s' :=
  sm.step_preserves_inv s op s' hInv hGuard hStep

/-- Any finite trace of guarded operations preserves the state machine invariant. -/
theorem token_sm_trace_preserves_inv {State Op : Type}
    (sm : TokenSM State Op)
    (ops : List Op) (s s' : State)
    (hInv : sm.inv s) (hTrace : TraceStep sm ops s s') :
    sm.inv s' := by
  induction ops generalizing s with
  | nil =>
    cases hTrace
    exact hInv
  | cons op ops ih =>
    rcases hTrace with ⟨sMid, hg, hs, hRest⟩
    have hMid : sm.inv sMid := sm.step_preserves_inv s op sMid hInv hg hs
    exact ih sMid hMid hRest

/-- Inductive invariant preservation: every reachable state of `sm` satisfies `sm.inv`. -/
theorem token_sm_preserves_inv {State Op : Type}
    (sm : TokenSM State Op)
    (s : State) (hReach : Reachable sm s) :
    sm.inv s := by
  induction hReach with
  | init hInit =>
    exact sm.init_inv _ hInit
  | step _ hg hs ih =>
    exact sm.step_preserves_inv _ _ _ ih hg hs

/-- Example `TokenSM`: a bounded `Atomic(Nat)` counter with explicit CAS, fetch_add,
    fetch_sub, load, and store guards preserving `0 ≤ count ≤ maxVal`. -/
def boundedAtomicCounterSM (maxVal : Nat) : TokenSM Nat (AtomicOp Nat) where
  init s := s = 0
  inv s := s ≤ maxVal
  guard s op :=
    match op with
    | .load _ => True
    | .store v _ => v ≤ maxVal
    | .cas _ desired _ _ => desired ≤ maxVal
    | .fetchAdd delta _ => s + delta ≤ maxVal
    | .fetchSub delta _ => delta ≤ s
  step := atomicStepNat
  init_inv := by
    intro s hs
    subst hs
    exact Nat.zero_le _
  step_preserves_inv := by
    intro s op s' hInv hGuard hStep
    cases op with
    | load _ =>
      dsimp only [atomicStepNat] at hStep
      subst hStep
      exact hInv
    | store v _ =>
      dsimp only [atomicStepNat] at hStep
      subst hStep
      exact hGuard
    | cas expected desired _ _ =>
      dsimp only [atomicStepNat] at hStep
      by_cases heq : s = expected
      · simp [heq] at hStep
        subst hStep
        exact hGuard
      · simp [heq] at hStep
        subst hStep
        exact hInv
    | fetchAdd delta _ =>
      dsimp only [atomicStepNat] at hStep
      subst hStep
      exact hGuard
    | fetchSub delta _ =>
      dsimp only [atomicStepNat] at hStep
      subst hStep
      exact Nat.le_trans (Nat.sub_le s delta) hInv

theorem token_sm_step_preserves_inv_nonvacuous :
    ∃ (sm : TokenSM Nat (AtomicOp Nat)) (s s' : Nat) (op : AtomicOp Nat),
      sm.inv s ∧ sm.guard s op ∧ sm.step s op s' :=
  ⟨boundedAtomicCounterSM 4, 0, 1, .fetchAdd 1 .acqRel,
    by simp [boundedAtomicCounterSM], by simp [boundedAtomicCounterSM], rfl⟩

theorem token_sm_trace_preserves_inv_nonvacuous :
    ∃ (sm : TokenSM Nat (AtomicOp Nat)) (ops : List (AtomicOp Nat)) (s s' : Nat),
      sm.inv s ∧ TraceStep sm ops s s' := by
  refine ⟨boundedAtomicCounterSM 4, [.fetchAdd 2 .acqRel, .cas 2 3 .acqRel .relaxed, .fetchSub 1 .release], 0, 2, ?_, ?_⟩
  · simp [boundedAtomicCounterSM]
  · refine ⟨2, by simp [boundedAtomicCounterSM], rfl, ?_⟩
    refine ⟨3, by simp [boundedAtomicCounterSM], by simp [boundedAtomicCounterSM, atomicStepNat], ?_⟩
    exact ⟨2, by simp [boundedAtomicCounterSM], rfl, rfl⟩

theorem token_sm_preserves_inv_nonvacuous :
    ∃ (sm : TokenSM Nat (AtomicOp Nat)) (s : Nat),
      Reachable sm s := by
  refine ⟨boundedAtomicCounterSM 4, 2, ?_⟩
  have h0 : Reachable (boundedAtomicCounterSM 4) 0 := Reachable.init rfl
  have h1 : Reachable (boundedAtomicCounterSM 4) 2 :=
    Reachable.step h0 (op := .fetchAdd 2 .acqRel) (by dsimp [boundedAtomicCounterSM]; omega) rfl
  exact h1

end CrystalCSL
