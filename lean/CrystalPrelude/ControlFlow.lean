import CrystalPrelude.Basic

namespace CrystalVerifier

/-- Structured loop control signal preserving `break`, `next`, and early `return`. -/
inductive LoopSignal (σ α : Type) where
  | cont (s : σ)
  | brk (s : σ)
  | ret (s : σ) (val : α)
  deriving Repr

/-- Auditable fuel-bounded `while` loop combinator supporting `break`, `next`,
    and early `return` (`LoopSignal.ret`) with explicit `Except CrystalExn` propagation. -/
def whileFuel {σ α : Type} (fuel : Nat) (state : σ) (cond : σ → Bool)
    (step : σ → Except CrystalExn (LoopSignal σ α)) :
    Except CrystalExn (Sum σ (σ × α)) :=
  match fuel with
  | 0 => .error (.userExn "FuelExhausted")
  | fuel' + 1 =>
    if cond state then
      match step state with
      | .error e           => .error e
      | .ok (.cont s')     => whileFuel fuel' s' cond step
      | .ok (.brk s')      => .ok (.inl s')
      | .ok (.ret s' val)  => .ok (.inr (s', val))
    else
      .ok (.inl state)

/-- Copy-on-pass mutable struct iterator lookahead example (modeling `rest = filter; rest.next`). -/
structure TokenIter where
  tokens : List String
  pos    : Nat
  deriving DecidableEq, Repr

def TokenIter.next? (it : TokenIter) : Option (String × TokenIter) :=
  match it.tokens.drop it.pos with
  | []      => none
  | t :: _  => some (t, { it with pos := it.pos + 1 })

/-- Demonstrates copy-on-pass semantics: advancing `rest` does NOT mutate `orig`. -/
theorem copy_on_pass_preserves_orig :
    let orig : TokenIter := ⟨["a", "b"], 0⟩
    let rest := orig
    match rest.next? with
    | some (tok, rest') => tok = "a" ∧ orig.pos = 0 ∧ rest'.pos = 1
    | none              => False := by
  simp [TokenIter.next?]

/-- Verified `whileFuel` example finding the first value `>= target` or returning `none`. -/
def findFirstGe (fuel : Nat) (limit target : Nat) : Except CrystalExn (Option Nat) :=
  match whileFuel (α := Nat) fuel 0 (fun i => i < limit) (fun i =>
    if i >= target then .ok (.ret i i)
    else .ok (.cont (i + 1))) with
  | .error e          => .error e
  | .ok (.inl _)      => .ok none
  | .ok (.inr (_, v)) => .ok (some v)

theorem while_fuel_early_return_ok :
    findFirstGe 10 5 3 = .ok (some 3) := by
  simp [findFirstGe, whileFuel]

end CrystalVerifier
