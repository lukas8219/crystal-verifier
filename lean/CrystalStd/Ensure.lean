import CrystalPrelude.Basic

namespace CrystalVerifier

/-- Models Crystal's `begin ... ensure ... end` semantics over `Except CrystalExn α`.
    The `cleanup` callback runs on BOTH `.ok` and `.error` outcomes.
    If `cleanup` itself raises, its exception overrides the original outcome (matching Crystal). -/
def tryFinally {α β : Type}
    (body : Except CrystalExn α)
    (cleanup : Unit → Except CrystalExn β) :
    Except CrystalExn α :=
  match body with
  | .ok a =>
    match cleanup () with
    | .ok _    => .ok a
    | .error e => .error e
  | .error origErr =>
    match cleanup () with
    | .ok _    => .error origErr
    | .error e => .error e

/-- Stateful `begin ... ensure ... end` combinator over `ExceptT CrystalExn (StateM σ) α`.
    Runs `cleanup` in the state produced by `body` regardless of whether `body` returned
    `.ok` or `.error`. If `cleanup` raises, its error overrides `body`'s result while
    retaining `cleanup`'s final state. -/
def tryFinallyState {σ α β : Type}
    (body : ExceptT CrystalExn (StateM σ) α)
    (cleanup : ExceptT CrystalExn (StateM σ) β) :
    ExceptT CrystalExn (StateM σ) α :=
  ExceptT.mk fun s =>
    let (res, s1) := body.run.run s
    let (cres, s2) := cleanup.run.run s1
    match cres with
    | .error e => (.error e, s2)
    | .ok _    => (res, s2)

/-- When `body` raises an error and `cleanup` also raises, `tryFinally` runs `cleanup`
    and surfaces `cleanup`'s exception (proving the cleanup path executed on `.error`). -/
theorem tryFinally_runs_cleanup_on_error {α β : Type}
    (err : CrystalExn)
    (cleanup : Unit → Except CrystalExn β)
    (cleanupErr : CrystalExn)
    (h : cleanup () = .error cleanupErr) :
    tryFinally (α := α) (.error err) cleanup = .error cleanupErr := by
  simp [tryFinally, h]

theorem tryFinally_runs_cleanup_on_error_nonvacuous :
    ∃ (_ : CrystalExn) (cleanupErr : CrystalExn) (cleanup : Unit → Except CrystalExn Unit),
      cleanup () = .error cleanupErr :=
  ⟨.argumentError, .indexError, fun _ => .error .indexError, rfl⟩

/-- When `body` raises and `cleanup` succeeds, `tryFinally` preserves the original error. -/
theorem tryFinally_preserves_error_when_cleanup_ok {α β : Type}
    (err : CrystalExn)
    (cleanup : Unit → Except CrystalExn β)
    (val : β)
    (h : cleanup () = .ok val) :
    tryFinally (α := α) (.error err) cleanup = .error err := by
  simp [tryFinally, h]

theorem tryFinally_preserves_error_when_cleanup_ok_nonvacuous :
    ∃ (_ : CrystalExn) (cleanup : Unit → Except CrystalExn Unit) (val : Unit),
      cleanup () = .ok val :=
  ⟨.argumentError, fun _ => .ok (), (), rfl⟩

/-- When `body` succeeds and `cleanup` succeeds, `tryFinally` preserves the body value. -/
theorem tryFinally_preserves_ok_when_cleanup_ok {α β : Type}
    (a : α)
    (cleanup : Unit → Except CrystalExn β)
    (val : β)
    (h : cleanup () = .ok val) :
    tryFinally (.ok a) cleanup = .ok a := by
  simp [tryFinally, h]

theorem tryFinally_preserves_ok_when_cleanup_ok_nonvacuous :
    ∃ (_ : Nat) (cleanup : Unit → Except CrystalExn Unit) (val : Unit),
      cleanup () = .ok val :=
  ⟨42, fun _ => .ok (), (), rfl⟩

/-- On `.ok`, if `cleanup` raises, `tryFinally` surfaces `cleanup`'s exception. -/
theorem tryFinally_runs_cleanup_on_ok {α β : Type}
    (a : α)
    (cleanup : Unit → Except CrystalExn β)
    (cleanupErr : CrystalExn)
    (h : cleanup () = .error cleanupErr) :
    tryFinally (.ok a) cleanup = .error cleanupErr := by
  simp [tryFinally, h]

theorem tryFinally_runs_cleanup_on_ok_nonvacuous :
    ∃ (_ : Nat) (cleanupErr : CrystalExn) (cleanup : Unit → Except CrystalExn Unit),
      cleanup () = .error cleanupErr :=
  ⟨42, .keyError, fun _ => .error .keyError, rfl⟩

/-- Stateful theorem: even when `body` returns `.error err`, `tryFinallyState` executes
    `cleanup` starting from the post-body state `s1`. -/
theorem tryFinallyState_runs_cleanup_on_error {σ α β : Type}
    (body : ExceptT CrystalExn (StateM σ) α)
    (cleanup : ExceptT CrystalExn (StateM σ) β)
    (s s1 : σ)
    (err : CrystalExn)
    (h : body.run.run s = (.error err, s1)) :
    (tryFinallyState body cleanup).run.run s =
      match cleanup.run.run s1 with
      | (.error e, s2) => (.error e, s2)
      | (.ok _, s2)    => (.error err, s2) := by
  simp only [tryFinallyState, ExceptT.run, StateT.run] at h ⊢
  dsimp only [ExceptT.mk]
  rw [h]
  dsimp only
  cases hclean : cleanup s1 with
  | mk cres s2 =>
    cases cres <;> rfl

theorem tryFinallyState_runs_cleanup_on_error_nonvacuous :
    ∃ (body : ExceptT CrystalExn (StateM Bool) Unit) (s s1 : Bool) (err : CrystalExn),
      body.run.run s = (.error err, s1) :=
  ⟨ExceptT.mk fun _ => (.error .argumentError, false), false, false, .argumentError, rfl⟩

/-- Stateful theorem: when `body` returns `.ok a`, `tryFinallyState` still executes
    `cleanup` starting from the post-body state `s1`. -/
theorem tryFinallyState_runs_cleanup_on_ok {σ α β : Type}
    (body : ExceptT CrystalExn (StateM σ) α)
    (cleanup : ExceptT CrystalExn (StateM σ) β)
    (s s1 : σ)
    (a : α)
    (h : body.run.run s = (.ok a, s1)) :
    (tryFinallyState body cleanup).run.run s =
      match cleanup.run.run s1 with
      | (.error e, s2) => (.error e, s2)
      | (.ok _, s2)    => (.ok a, s2) := by
  simp only [tryFinallyState, ExceptT.run, StateT.run] at h ⊢
  dsimp only [ExceptT.mk]
  rw [h]
  dsimp only
  cases hclean : cleanup s1 with
  | mk cres s2 =>
    cases cres <;> rfl

theorem tryFinallyState_runs_cleanup_on_ok_nonvacuous :
    ∃ (body : ExceptT CrystalExn (StateM Bool) Nat) (s s1 : Bool) (a : Nat),
      body.run.run s = (.ok a, s1) :=
  ⟨ExceptT.mk fun _ => (.ok 7, false), false, false, 7, rfl⟩

/-- Concrete witness: a `cleanup` that marks a `Bool` flag `true` always sets the flag
    even when `body` fails with `.argumentError`. -/
theorem tryFinallyState_sets_flag_on_error :
    let body : ExceptT CrystalExn (StateM Bool) Nat :=
      ExceptT.mk fun s => (.error .argumentError, s)
    let cleanup : ExceptT CrystalExn (StateM Bool) Unit :=
      ExceptT.mk fun _ => (.ok (), true)
    (tryFinallyState body cleanup).run.run false = (.error .argumentError, true) := by
  rfl

end CrystalVerifier
