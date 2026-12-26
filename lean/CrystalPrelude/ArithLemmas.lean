import CrystalPrelude.Int

/-!
# Reusable BitVec & Checked-Arithmetic Lemmas

Eliminates repeated boilerplate when proving Crystal overflow-freedom,
range-check, and clamping properties in domain Lean 4 workspaces.
-/

namespace CrystalVerifier

private theorem two_pow_split {w : Nat} (hw : 0 < w) :
    ((2 ^ w : Nat) : Int) = 2 * (2 : Int) ^ (w - 1) := by
  have hpow : 2 ^ w = 2 * 2 ^ (w - 1) := by
    cases w with
    | zero => omega
    | succ n => simp [Nat.pow_succ]; omega
  rw [hpow]
  push_cast
  rfl

/-- Every `w`-bit `BitVec` (for `w > 0`) satisfies `signedMin w ≤ v.toInt`. -/
theorem toInt_ge_signedMin {w : Nat} (hw : 0 < w) (v : BitVec w) :
    signedMin w ≤ v.toInt := by
  have hlt : (v.toNat : Int) < ((2 ^ w : Nat) : Int) := by exact_mod_cast v.isLt
  have hpow : ((2 ^ w : Nat) : Int) = 2 * (2 : Int) ^ (w - 1) := two_pow_split hw
  have hhalf : ((2 ^ (w - 1) : Nat) : Int) = (2 : Int) ^ (w - 1) := by push_cast; rfl
  unfold BitVec.toInt signedMin
  split <;> omega

theorem toInt_ge_signedMin_nonvacuous :
    ∃ (w : Nat) (_v : BitVec w), 0 < w :=
  ⟨32, 0#32, by omega⟩

/-- Every `w`-bit `BitVec` (for `w > 0`) satisfies `v.toInt ≤ signedMax w`. -/
theorem toInt_le_signedMax {w : Nat} (hw : 0 < w) (v : BitVec w) :
    v.toInt ≤ signedMax w := by
  have hlt : (v.toNat : Int) < ((2 ^ w : Nat) : Int) := by exact_mod_cast v.isLt
  have hpow : ((2 ^ w : Nat) : Int) = 2 * (2 : Int) ^ (w - 1) := two_pow_split hw
  have hhalf : ((2 ^ (w - 1) : Nat) : Int) = (2 : Int) ^ (w - 1) := by push_cast; rfl
  unfold BitVec.toInt signedMax
  split <;> omega

theorem toInt_le_signedMax_nonvacuous :
    ∃ (w : Nat) (_v : BitVec w), 0 < w :=
  ⟨32, 0#32, by omega⟩

/-- Round-trip: if `x` is within `[signedMin w, signedMax w]`, then
    `(BitVec.ofInt w x).toInt = x`. -/
theorem toInt_ofInt_eq {w : Nat} (hw : 0 < w) (x : Int)
    (hlo : signedMin w ≤ x) (hhi : x ≤ signedMax w) :
    (BitVec.ofInt w x).toInt = x := by
  have hpow : ((2 ^ w : Nat) : Int) = 2 * (2 : Int) ^ (w - 1) := two_pow_split hw
  have hdiv : (((2 ^ w : Nat) : Int) + 1) / 2 = (2 : Int) ^ (w - 1) := by omega
  simp only [signedMin, signedMax] at hlo hhi
  rw [BitVec.toInt_ofInt]
  unfold Int.bmod
  have hmod : x % ((2 ^ w : Nat) : Int) =
      if 0 ≤ x then x else x + ((2 ^ w : Nat) : Int) := by
    split
    · exact Int.emod_eq_of_lt (by assumption) (by omega)
    · have h1 : x % ((2 ^ w : Nat) : Int) = (x + ((2 ^ w : Nat) : Int)) % ((2 ^ w : Nat) : Int) := by
        simp [Int.add_emod]
      rw [h1]
      exact Int.emod_eq_of_lt (by omega) (by omega)
  rw [hmod]
  split <;> (dsimp only; split <;> omega)

theorem toInt_ofInt_eq_nonvacuous :
    ∃ (w : Nat) (x : Int), 0 < w ∧ signedMin w ≤ x ∧ x ≤ signedMax w :=
  ⟨64, 42, by omega, by decide, by decide⟩

/-- `checkedSigned w n` succeeds whenever `signedMin w ≤ n ≤ signedMax w`. -/
theorem checkedSigned_ok_of_bounds {w : Nat} (hw : 0 < w) (n : Int)
    (hlo : signedMin w ≤ n) (hhi : n ≤ signedMax w) :
    ∃ r : BitVec w, checkedSigned w n = .ok r ∧ r.toInt = n := by
  unfold checkedSigned
  have hnot_lt : ¬ (n < signedMin w) := by omega
  have hnot_gt : ¬ (n > signedMax w) := by omega
  simp only [hnot_lt, hnot_gt, decide_false, Bool.false_or, Bool.false_eq_true, ↓reduceIte]
  exact ⟨BitVec.ofInt w n, rfl, toInt_ofInt_eq hw n hlo hhi⟩

theorem checkedSigned_ok_of_bounds_nonvacuous :
    ∃ (w : Nat) (n : Int), 0 < w ∧ signedMin w ≤ n ∧ n ≤ signedMax w :=
  ⟨64, 1, by omega, by decide, by decide⟩

/-- `addSignedChecked a b` succeeds whenever `a.toInt + b` stays in signed bounds. -/
theorem addSignedChecked_ok_of_bounds {w : Nat} (hw : 0 < w) (a : BitVec w) (b : Int)
    (hlo : signedMin w ≤ a.toInt + b) (hhi : a.toInt + b ≤ signedMax w) :
    ∃ r : BitVec w, addSignedChecked a b = .ok r ∧ r.toInt = a.toInt + b := by
  unfold addSignedChecked
  exact checkedSigned_ok_of_bounds hw (a.toInt + b) hlo hhi

theorem addSignedChecked_ok_of_bounds_nonvacuous :
    ∃ (a : BitVec 64) (b : Int),
      0 < 64 ∧ signedMin 64 ≤ a.toInt + b ∧ a.toInt + b ≤ signedMax 64 :=
  ⟨BitVec.ofInt 64 10, 1, by omega, by decide, by decide⟩

/-- `subSignedChecked a b` succeeds whenever `a.toInt - b` stays in signed bounds. -/
theorem subSignedChecked_ok_of_bounds {w : Nat} (hw : 0 < w) (a : BitVec w) (b : Int)
    (hlo : signedMin w ≤ a.toInt - b) (hhi : a.toInt - b ≤ signedMax w) :
    ∃ r : BitVec w, subSignedChecked a b = .ok r ∧ r.toInt = a.toInt - b := by
  unfold subSignedChecked
  exact checkedSigned_ok_of_bounds hw (a.toInt - b) hlo hhi

theorem subSignedChecked_ok_of_bounds_nonvacuous :
    ∃ (a : BitVec 64) (b : Int),
      0 < 64 ∧ signedMin 64 ≤ a.toInt - b ∧ a.toInt - b ≤ signedMax 64 :=
  ⟨BitVec.ofInt 64 10, 1, by omega, by decide, by decide⟩

/-- `checkedUnsigned w n` succeeds whenever `0 ≤ n ≤ unsignedMax w`. -/
theorem checkedUnsigned_ok_of_bounds (w : Nat) (n : Int)
    (hlo : 0 ≤ n) (hhi : n ≤ unsignedMax w) :
    ∃ r : BitVec w, checkedUnsigned w n = .ok r := by
  unfold checkedUnsigned
  have hnot_lt : ¬ (n < 0) := by omega
  have hnot_gt : ¬ (n > unsignedMax w) := by omega
  simp only [hnot_lt, hnot_gt, decide_false, Bool.false_or, Bool.false_eq_true, ↓reduceIte]
  exact ⟨BitVec.ofInt w n, rfl⟩

theorem checkedUnsigned_ok_of_bounds_nonvacuous :
    ∃ (w : Nat) (n : Int), 0 ≤ n ∧ n ≤ unsignedMax w :=
  ⟨16, 8080, by omega, by decide⟩

/-- Pure integer clamp matching Crystal `Int#clamp(lo, hi)`. -/
def crystalClamp (x lo hi : Int) : Int :=
  if x < lo then lo else if x > hi then hi else x

/-- Clamping guarantees the result lies within `[lo, hi]` whenever `lo ≤ hi`. -/
theorem clamp_in_bounds (x lo hi : Int) (h : lo ≤ hi) :
    lo ≤ crystalClamp x lo hi ∧ crystalClamp x lo hi ≤ hi := by
  unfold crystalClamp
  split
  · exact ⟨by omega, h⟩
  · split
    · exact ⟨h, by omega⟩
    · omega

theorem clamp_in_bounds_nonvacuous :
    ∃ (_x lo hi : Int), lo ≤ hi :=
  ⟨500, 0, 255, by omega⟩

end CrystalVerifier
