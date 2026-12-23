namespace CrystalCSL

/-- Positive rational fractional permission `num / den` satisfying `0 < num ≤ den`.
    (Since `0 < num` and `num ≤ den`, `0 < den` follows automatically.) -/
structure FracPerm where
  num        : Nat
  den        : Nat
  num_pos    : 0 < num
  num_le_den : num ≤ den
  deriving Repr

namespace FracPerm

theorem den_pos (p : FracPerm) : 0 < p.den :=
  Nat.lt_of_lt_of_le p.num_pos p.num_le_den

/-- Full (exclusive) permission `1 = 1/1`. -/
def full : FracPerm :=
  { num := 1, den := 1, num_pos := by omega, num_le_den := by omega }

/-- Half permission `1/2`. -/
def half : FracPerm :=
  { num := 1, den := 2, num_pos := by omega, num_le_den := by omega }

/-- Construct a unit fractional permission `1 / n` for any `n > 0`. -/
def unit (n : Nat) (hn : 0 < n) : FracPerm :=
  { num := 1, den := n, num_pos := by omega, num_le_den := hn }

/-- Construct a dyadic permission `1 / 2^k`. -/
def dyadic (k : Nat) : FracPerm :=
  unit (2 ^ k) (Nat.pow_pos (by omega))

/-- Cross-multiplied rational equality `p = q`. -/
def valEq (p q : FracPerm) : Prop :=
  p.num * q.den = q.num * p.den

/-- Predicate asserting two permissions sum to at most `1` (`p + q ≤ 1`). -/
def sumLeOne (p q : FracPerm) : Prop :=
  p.num * q.den + q.num * p.den ≤ p.den * q.den

/-- Predicate asserting two permissions sum to strictly more than `1` (`p + q > 1`). -/
def sumGtOne (p q : FracPerm) : Prop :=
  p.den * q.den < p.num * q.den + q.num * p.den

/-- Predicate asserting a permission is full (`q = 1`). -/
def isFull (p : FracPerm) : Prop :=
  p.num = p.den

/-- Predicate asserting a permission is strictly positive (`0 < q`). -/
def isPos (p : FracPerm) : Prop :=
  0 < p.num

/-- Write/exclusive access requires full permission (`q = 1`). -/
def canWrite (p : FracPerm) : Prop :=
  valEq p full

/-- Read/shared access requires strictly positive permission (`0 < q`). -/
def canRead (p : FracPerm) : Prop :=
  0 < p.num

/-- Decidable check for whether two permissions can coexist (`p + q ≤ 1`). -/
def disjoint? (p q : FracPerm) : Bool :=
  decide (p.num * q.den + q.num * p.den ≤ p.den * q.den)

instance (p q : FracPerm) : Decidable (valEq p q) :=
  inferInstanceAs (Decidable (p.num * q.den = q.num * p.den))

instance (p q : FracPerm) : Decidable (sumLeOne p q) :=
  inferInstanceAs (Decidable (p.num * q.den + q.num * p.den ≤ p.den * q.den))

instance (p q : FracPerm) : Decidable (sumGtOne p q) :=
  inferInstanceAs (Decidable (p.den * q.den < p.num * q.den + q.num * p.den))

instance (p : FracPerm) : Decidable (isFull p) :=
  inferInstanceAs (Decidable (p.num = p.den))

instance (p : FracPerm) : Decidable (canWrite p) :=
  inferInstanceAs (Decidable (p.num * full.den = full.num * p.den))

/-- Split a fractional permission into two equal positive halves `(q/2, q/2)`. -/
def split (p : FracPerm) : FracPerm × FracPerm :=
  let h : FracPerm :=
    { num := p.num
      den := 2 * p.den
      num_pos := p.num_pos
      num_le_den := by
        have := p.num_le_den
        omega }
  (h, h)

/-- Merge two fractional permissions if their sum does not exceed `1`. -/
def merge (p q : FracPerm) : Option FracPerm :=
  let n := p.num * q.den + q.num * p.den
  let d := p.den * q.den
  if h : n ≤ d then
    some {
      num := n
      den := d
      num_pos := by
        have h1 : 0 < p.num * q.den := Nat.mul_pos p.num_pos q.den_pos
        omega
      num_le_den := h
    }
  else
    none

theorem valEq_refl (p : FracPerm) : valEq p p := rfl

theorem valEq_symm (p q : FracPerm) (h : valEq p q) : valEq q p :=
  h.symm

theorem valEq_symm_nonvacuous :
    ∃ p q : FracPerm, valEq p q :=
  ⟨half, half, rfl⟩

theorem valEq_trans (p q r : FracPerm) (hpq : valEq p q) (hqr : valEq q r) : valEq p r := by
  unfold valEq at hpq hqr ⊢
  have hqd : 0 < q.den := q.den_pos
  have h1 : p.num * r.den * q.den = r.num * p.den * q.den := by
    calc p.num * r.den * q.den
        = p.num * q.den * r.den := by
            rw [Nat.mul_assoc, Nat.mul_comm r.den q.den, ← Nat.mul_assoc]
      _ = q.num * p.den * r.den := by rw [hpq]
      _ = q.num * r.den * p.den := by
            rw [Nat.mul_assoc, Nat.mul_comm p.den r.den, ← Nat.mul_assoc]
      _ = r.num * q.den * p.den := by rw [hqr]
      _ = r.num * p.den * q.den := by
            rw [Nat.mul_assoc, Nat.mul_comm q.den p.den, ← Nat.mul_assoc]
  exact Nat.eq_of_mul_eq_mul_right hqd h1

theorem valEq_trans_nonvacuous :
    ∃ p q r : FracPerm, valEq p q ∧ valEq q r :=
  ⟨half, { num := 2, den := 4, num_pos := by omega, num_le_den := by omega },
   { num := 3, den := 6, num_pos := by omega, num_le_den := by omega }, rfl, rfl⟩

theorem disjoint_iff_sumLeOne (p q : FracPerm) :
    disjoint? p q = true ↔ sumLeOne p q := by
  unfold disjoint? sumLeOne
  exact decide_eq_true_iff

theorem disjoint_comm (p q : FracPerm) : disjoint? p q = disjoint? q p := by
  unfold disjoint?
  have h1 : p.num * q.den + q.num * p.den = q.num * p.den + p.num * q.den :=
    Nat.add_comm _ _
  have h2 : p.den * q.den = q.den * p.den :=
    Nat.mul_comm _ _
  rw [h1, h2]

/-- Two valid fractional permissions cannot coexist if their sum exceeds `1`. -/
theorem sumLeOne_not_sumGtOne (p q : FracPerm) (h : sumLeOne p q) : ¬ sumGtOne p q := by
  unfold sumLeOne at h
  unfold sumGtOne
  omega

theorem sumLeOne_not_sumGtOne_nonvacuous :
    ∃ p q : FracPerm, sumLeOne p q :=
  ⟨half, half, by simp [sumLeOne, half]⟩

/-- Full permission is exclusive: no other valid positive permission can be held alongside it. -/
theorem full_perm_is_exclusive (p q : FracPerm) (hp : isFull p) : ¬ sumLeOne p q := by
  unfold isFull at hp
  unfold sumLeOne
  have hpos : 0 < q.num * p.den := Nat.mul_pos q.num_pos p.den_pos
  rw [hp]
  omega

theorem full_perm_is_exclusive_nonvacuous :
    ∃ (p _ : FracPerm), isFull p :=
  ⟨full, half, rfl⟩

theorem full_perm_sumGtOne (p q : FracPerm) (hp : isFull p) : sumGtOne p q := by
  unfold isFull at hp
  unfold sumGtOne
  have hpos : 0 < q.num * p.den := Nat.mul_pos q.num_pos p.den_pos
  rw [hp]
  omega

theorem full_perm_sumGtOne_nonvacuous :
    ∃ (p _ : FracPerm), isFull p :=
  ⟨full, half, rfl⟩

theorem full_perm_disjoint_false (p q : FracPerm) (hp : isFull p) : disjoint? p q = false := by
  unfold disjoint?
  have hne : ¬ (p.num * q.den + q.num * p.den ≤ p.den * q.den) :=
    full_perm_is_exclusive p q hp
  exact decide_eq_false hne

theorem full_perm_disjoint_false_nonvacuous :
    ∃ (p _ : FracPerm), isFull p :=
  ⟨full, half, rfl⟩

/-- Merging two permissions succeeds if and only if they are disjoint (`p + q ≤ 1`). -/
theorem merge_isSome_iff_disjoint (p q : FracPerm) :
    (merge p q).isSome = disjoint? p q := by
  unfold merge disjoint?
  by_cases h : p.num * q.den + q.num * p.den ≤ p.den * q.den
  · simp [h]
  · simp [h]

theorem split_is_disjoint (p : FracPerm) :
    disjoint? (split p).1 (split p).2 = true := by
  unfold disjoint? split
  dsimp only
  apply decide_eq_true
  have hle : p.num ≤ p.den := p.num_le_den
  have h1 : p.num * (2 * p.den) ≤ p.den * (2 * p.den) := Nat.mul_le_mul_right _ hle
  have h2 : p.num * (2 * p.den) + p.num * (2 * p.den) ≤
      p.den * (2 * p.den) + p.den * (2 * p.den) := Nat.add_le_add h1 h1
  have h3 : p.den * (2 * p.den) + p.den * (2 * p.den) = (2 * p.den) * (2 * p.den) := by
    rw [← Nat.add_mul]
    have : p.den + p.den = 2 * p.den := by omega
    rw [this]
  exact h3 ▸ h2

/-- Splitting a permission into two halves and merging them back recovers an equal permission. -/
theorem split_merge_roundtrip (p : FracPerm) :
    let (a, b) := split p
    ∃ r : FracPerm, merge a b = some r ∧ valEq r p := by
  dsimp only [split]
  have hdisj : p.num * (2 * p.den) + p.num * (2 * p.den) ≤ (2 * p.den) * (2 * p.den) := by
    have hle : p.num ≤ p.den := p.num_le_den
    have h1 : p.num * (2 * p.den) ≤ p.den * (2 * p.den) := Nat.mul_le_mul_right _ hle
    have h2 : p.num * (2 * p.den) + p.num * (2 * p.den) ≤
        p.den * (2 * p.den) + p.den * (2 * p.den) := Nat.add_le_add h1 h1
    have h3 : p.den * (2 * p.den) + p.den * (2 * p.den) = (2 * p.den) * (2 * p.den) := by
      rw [← Nat.add_mul]
      have : p.den + p.den = 2 * p.den := by omega
      rw [this]
    exact h3 ▸ h2
  refine ⟨{
    num := p.num * (2 * p.den) + p.num * (2 * p.den)
    den := (2 * p.den) * (2 * p.den)
    num_pos := by
      have h1 : 0 < p.num * (2 * p.den) := Nat.mul_pos p.num_pos (by have := p.den_pos; omega)
      omega
    num_le_den := hdisj
  }, ?_, ?_⟩
  · unfold merge
    simp [hdisj]
  · unfold valEq
    dsimp only
    calc (p.num * (2 * p.den) + p.num * (2 * p.den)) * p.den
        = ((p.num + p.num) * (2 * p.den)) * p.den := by rw [← Nat.add_mul]
      _ = ((2 * p.num) * (2 * p.den)) * p.den := by
            have : p.num + p.num = 2 * p.num := by omega
            rw [this]
      _ = (2 * p.num) * ((2 * p.den) * p.den) := Nat.mul_assoc _ _ _
      _ = p.num * (2 * ((2 * p.den) * p.den)) := by
            rw [Nat.mul_comm 2 p.num, Nat.mul_assoc]
      _ = p.num * ((2 * p.den) * (2 * p.den)) := by
            congr 1
            calc 2 * ((2 * p.den) * p.den)
                = (2 * (2 * p.den)) * p.den := (Nat.mul_assoc _ _ _).symm
              _ = ((2 * p.den) * 2) * p.den := by rw [Nat.mul_comm 2 (2 * p.den)]
              _ = (2 * p.den) * (2 * p.den) := Nat.mul_assoc _ _ _

theorem can_write_iff_full (p : FracPerm) :
    canWrite p ↔ isFull p := by
  unfold canWrite valEq isFull full
  simp

theorem can_read_pos (p : FracPerm) :
    canRead p ∧ 0 < p.num ∧ 0 < p.den :=
  ⟨p.num_pos, p.num_pos, p.den_pos⟩

theorem split_preserves_canRead (p : FracPerm) :
    canRead (split p).1 ∧ canRead (split p).2 :=
  ⟨p.num_pos, p.num_pos⟩

/-- Merging `p` and `q` preserves the exact rational sum identity. -/
theorem merge_eq_sum (p q r : FracPerm) (h : merge p q = some r) :
    r.num = p.num * q.den + q.num * p.den ∧ r.den = p.den * q.den := by
  unfold merge at h
  by_cases hle : p.num * q.den + q.num * p.den ≤ p.den * q.den
  · simp [hle] at h
    subst h
    exact ⟨rfl, rfl⟩
  · simp [hle] at h

theorem merge_eq_sum_nonvacuous :
    ∃ p q r : FracPerm, merge p q = some r := by
  refine ⟨half, half, { num := 4, den := 4, num_pos := by omega, num_le_den := by omega }, ?_⟩
  simp [merge, half]

/-- Concrete check: `half + half = full`. -/
theorem half_merge_half_eq_full :
    ∃ r : FracPerm, merge half half = some r ∧ valEq r full := by
  refine ⟨{ num := 4, den := 4, num_pos := by omega, num_le_den := by omega }, ?_, rfl⟩
  simp [merge, half]

end FracPerm

end CrystalCSL
