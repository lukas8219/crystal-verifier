import Lean
import Std.Tactic.BVDecide
import CrystalPrelude

open Lean Elab Tactic

/-- Automated verification-condition tactic for panic-freedom obligations.
    Tries `simp`, `omega`, `bv_decide`, and `decide` in order, accepting only a
    tactic that completely closes the goal. If `bv_decide` reports a
    counterexample and `decide` also fails, re-throws the `bv_decide` error so
    the concrete counterexample is preserved in diagnostics. -/
syntax (name := crystalVc) "crystal_vc" : tactic

elab_rules : tactic
  | `(tactic| crystal_vc) => do
    let s0 ← saveState
    try
      evalTactic (← `(tactic| simp))
      if (← getGoals).isEmpty then return
    catch _ => pure ()
    restoreState s0
    try
      evalTactic (← `(tactic| omega))
      if (← getGoals).isEmpty then return
    catch _ => pure ()
    restoreState s0
    let mut bvErr : Option Exception := none
    try
      evalTactic (← `(tactic| bv_decide))
      if (← getGoals).isEmpty then return
    catch e =>
      bvErr := some e
    restoreState s0
    try
      evalTactic (← `(tactic| decide))
      if (← getGoals).isEmpty then return
    catch _ =>
      if let some e := bvErr then
        throw e
      else
        throwError "crystal_vc: failed to discharge verification condition"

/-- Ergonomic tactic for checked-arithmetic, clamping, and BitVec bounds goals.
    Unfolds `CrystalVerifier` checked helpers and delegates to `omega` / `bv_decide` / `simp`. -/
syntax (name := crystalBvArith) "crystal_bv_arith" : tactic

elab_rules : tactic
  | `(tactic| crystal_bv_arith) => do
    let s0 ← saveState
    try
      evalTactic (← `(tactic|
        simp only [CrystalVerifier.addSignedChecked, CrystalVerifier.subSignedChecked,
                   CrystalVerifier.mulSignedChecked, CrystalVerifier.checkedSigned,
                   CrystalVerifier.checkedUnsigned, CrystalVerifier.crystalClamp,
                   CrystalVerifier.signedMin, CrystalVerifier.signedMax,
                   CrystalVerifier.unsignedMax]))
    catch _ =>
      restoreState s0
    if (← getGoals).isEmpty then return
    evalTactic (← `(tactic| first | trivial | simp | omega | bv_decide | decide))

namespace CrystalVerifier

/-- Smoke VC theorem 1: adding zero to a 32-bit BitVec is the identity. -/
theorem smoke_vc_add_zero (a : BitVec 32) : a + 0#32 = a := by
  crystal_vc

/-- Smoke VC theorem 2: a strictly in-bounds index remains in bounds after growing the slice. -/
theorem smoke_vc_slice_bounds (len idx : Nat) (h : idx < len) : idx < len + 1 := by
  crystal_vc

/-- Non-vacuity witness for `smoke_vc_slice_bounds`. -/
theorem smoke_vc_slice_bounds_nonvacuous : ∃ (len idx : Nat), idx < len :=
  ⟨1, 0, by omega⟩

end CrystalVerifier
