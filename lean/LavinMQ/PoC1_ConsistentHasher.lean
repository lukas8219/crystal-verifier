import CrystalPrelude
import CrystalStd

/-!
PoC #1 — `RingConsistentHasher` wrap-around bug reproduction & fix verification.

Models `/home/antigravity/lukas8219/lavinmq/src/lavinmq/consistent_hasher.cr`
(`RingConsistentHasher(T)`):
  - `@ring : Hash(UInt32, T)` modeled as insertion-ordered `CrystalHash (BitVec 32) V`.
  - `@sorted_keys : Array(UInt32)` modeled as `List (BitVec 32)` with invariants:
    1. `StrictlyAscending sortedKeys` (strictly increasing `UInt32` order)
    2. `∀ k, k ∈ sortedKeys ↔ k ∈ ring.keys` (`elems sortedKeys = dom ring`)
  - Binary search modeled via `CrystalStd.Array`'s `bsearchIndexRange`.
  - **Baseline bug (`lukas8219/lavinmq#1` §A.1, `consistent_hasher.cr:38`):**
    On wrap-around (`bsearch` returns `none`), `getBuggy` returns `@ring.first.last`
    (the first-*inserted* entry in the insertion-ordered `CrystalHash`), NOT the entry
    with the smallest hash key (`@ring[@sorted_keys.first]`).
  - **Fix (`getFixed`):** returns `sortedKeys.head?.bind ring.get?`.
-/

namespace LavinMQ.PoC1.ConsistentHasher

open CrystalVerifier

/-- First-inserted entry of an insertion-ordered `CrystalHash`, modeling Crystal's
    `Hash#first?`. -/
def hashFirst? {K V : Type} (m : CrystalHash K V) : Option (K × V) :=
  m.entries.head?

/-- Strict ascending order on `UInt32` (`BitVec 32`) ring keys. -/
def StrictlyAscending : List (BitVec 32) → Prop
  | [] => True
  | [_] => True
  | a :: b :: rest => a.toNat < b.toNat ∧ StrictlyAscending (b :: rest)

/-- Insert `k` into a strictly ascending list while preserving strict ascending order
    and ignoring duplicates. -/
def insertSorted (k : BitVec 32) : List (BitVec 32) → List (BitVec 32)
  | [] => [k]
  | x :: xs =>
    if k.toNat < x.toNat then
      k :: x :: xs
    else if k.toNat = x.toNat then
      x :: xs
    else
      x :: insertSorted k xs

/-- Remove `k` from a list of ring keys. -/
def removeSorted (k : BitVec 32) (xs : List (BitVec 32)) : List (BitVec 32) :=
  xs.filter (fun x => decide (x ≠ k))

theorem mem_insertSorted (k y : BitVec 32) (xs : List (BitVec 32)) :
    y ∈ insertSorted k xs ↔ y = k ∨ y ∈ xs := by
  induction xs with
  | nil =>
    simp [insertSorted]
  | cons x rest ih =>
    unfold insertSorted
    by_cases hlt : k.toNat < x.toNat
    · simp only [hlt, ↓reduceIte, List.mem_cons]
    · by_cases heq : k.toNat = x.toNat
      · have hkx : k = x := BitVec.eq_of_toNat_eq heq
        simp only [heq, Nat.lt_irrefl, ↓reduceIte, List.mem_cons]
        constructor
        · intro hy; exact Or.inr hy
        · rintro (rfl | hy)
          · exact Or.inl hkx
          · exact hy
      · simp only [hlt, heq, ↓reduceIte, List.mem_cons, ih]
        constructor
        · rintro (rfl | rfl | hr)
          · exact Or.inr (Or.inl rfl)
          · exact Or.inl rfl
          · exact Or.inr (Or.inr hr)
        · rintro (rfl | rfl | hr)
          · exact Or.inr (Or.inl rfl)
          · exact Or.inl rfl
          · exact Or.inr (Or.inr hr)

theorem insertSorted_preserves_strictlyAscending (k : BitVec 32) (xs : List (BitVec 32))
    (h : StrictlyAscending xs) : StrictlyAscending (insertSorted k xs) := by
  induction xs with
  | nil =>
    simp [insertSorted, StrictlyAscending]
  | cons x rest ih =>
    unfold insertSorted
    by_cases hlt : k.toNat < x.toNat
    · simp only [hlt, ↓reduceIte]
      exact ⟨hlt, h⟩
    · by_cases heq : k.toNat = x.toNat
      · simp only [heq, Nat.lt_irrefl, ↓reduceIte]
        exact h
      · simp only [hlt, heq, ↓reduceIte]
        have hgt : x.toNat < k.toNat := by omega
        cases rest with
        | nil =>
          simp only [insertSorted, StrictlyAscending]
          exact ⟨hgt, trivial⟩
        | cons y ys =>
          simp only [StrictlyAscending] at h
          have hxy : x.toNat < y.toNat := h.1
          have hrest : StrictlyAscending (y :: ys) := h.2
          have hins : StrictlyAscending (insertSorted k (y :: ys)) := ih hrest
          unfold insertSorted at hins ⊢
          by_cases hlt' : k.toNat < y.toNat
          · simp only [hlt', ↓reduceIte] at hins ⊢
            exact ⟨hgt, hins⟩
          · by_cases heq' : k.toNat = y.toNat
            · simp only [heq', Nat.lt_irrefl, ↓reduceIte] at hins ⊢
              exact ⟨hxy, hins⟩
            · simp only [hlt', heq', ↓reduceIte] at hins ⊢
              exact ⟨hxy, hins⟩

theorem insertSorted_preserves_strictlyAscending_nonvacuous :
    ∃ (_k : BitVec 32) (xs : List (BitVec 32)), StrictlyAscending xs ∧ xs ≠ [] :=
  ⟨(100 : BitVec 32), [(50 : BitVec 32), (200 : BitVec 32)],
    by simp [StrictlyAscending], by decide⟩

private theorem strictlyAscending_head_lt_mem (a : BitVec 32) (rest : List (BitVec 32))
    (h : StrictlyAscending (a :: rest)) :
    ∀ b ∈ rest, a.toNat < b.toNat := by
  induction rest generalizing a with
  | nil =>
    intro b hb
    simp at hb
  | cons y ys ih =>
    simp only [StrictlyAscending] at h
    intro b hb
    simp only [List.mem_cons] at hb
    rcases hb with rfl | hby
    · exact h.1
    · exact Nat.lt_trans h.1 (ih y h.2 b hby)

private theorem strictlyAscending_head_le_all (a : BitVec 32) (rest : List (BitVec 32))
    (h : StrictlyAscending (a :: rest)) :
    ∀ b ∈ a :: rest, a.toNat ≤ b.toNat := by
  intro b hb
  simp only [List.mem_cons] at hb
  rcases hb with rfl | hbr
  · exact Nat.le_refl _
  · exact Nat.le_of_lt (strictlyAscending_head_lt_mem a rest h b hbr)

private theorem strictlyAscending_filter (xs : List (BitVec 32)) (p : BitVec 32 → Bool)
    (h : StrictlyAscending xs) : StrictlyAscending (xs.filter p) := by
  induction xs with
  | nil =>
    simp [StrictlyAscending]
  | cons x rest ih =>
    cases hp : p x with
    | false =>
      simp only [List.filter_cons, hp, Bool.false_eq_true, ↓reduceIte]
      cases rest with
      | nil => simp [StrictlyAscending]
      | cons y ys => exact ih h.2
    | true =>
      simp only [List.filter_cons, hp, ↓reduceIte]
      have hall : ∀ b ∈ rest, x.toNat < b.toNat := strictlyAscending_head_lt_mem x rest h
      have hsub : StrictlyAscending (rest.filter p) := by
        cases rest with
        | nil => simp [StrictlyAscending]
        | cons y ys => exact ih h.2
      cases hrf : rest.filter p with
      | nil => simp [StrictlyAscending]
      | cons z zs =>
        rw [hrf] at hsub
        simp only [StrictlyAscending]
        have hzmem : z ∈ rest.filter p := by simp [hrf]
        exact ⟨hall z (List.mem_filter.mp hzmem).1, hsub⟩

/-- Model of LavinMQ's `RingConsistentHasher(V)` with its insertion-ordered `ring`
    hash, `sortedKeys` array, strict ascending invariant, and domain equivalence. -/
structure RingConsistentHasher (V : Type) where
  ring       : CrystalHash (BitVec 32) V
  sortedKeys : List (BitVec 32)
  sorted_inv : StrictlyAscending sortedKeys
  dom_inv    : ∀ k : BitVec 32, k ∈ sortedKeys ↔ k ∈ ring.keys

def RingConsistentHasher.empty {V : Type} : RingConsistentHasher V where
  ring       := CrystalHash.empty
  sortedKeys := []
  sorted_inv := trivial
  dom_inv    := by intro k; simp [CrystalHash.keys, CrystalHash.empty]

/-- Insert `(k, v)` into `h.ring` (preserving insertion order for existing keys or
    appending new keys to the tail) and update `h.sortedKeys` in strictly ascending order. -/
def RingConsistentHasher.insert {V : Type} (h : RingConsistentHasher V)
    (k : BitVec 32) (v : V) : RingConsistentHasher V where
  ring       := h.ring.set k v
  sortedKeys := insertSorted k h.sortedKeys
  sorted_inv := insertSorted_preserves_strictlyAscending k h.sortedKeys h.sorted_inv
  dom_inv    := by
    intro y
    rw [mem_insertSorted]
    by_cases hk : k ∈ h.ring.keys
    · rw [hash_set_existing_preserves_keys_order h.ring k v hk]
      constructor
      · rintro (rfl | hy)
        · exact hk
        · exact (h.dom_inv y).mp hy
      · intro hy
        exact Or.inr ((h.dom_inv y).mpr hy)
    · rw [hash_set_new_appends_to_tail h.ring k v hk, List.mem_append, List.mem_singleton]
      constructor
      · rintro (rfl | hy)
        · exact Or.inr rfl
        · exact Or.inl ((h.dom_inv y).mp hy)
      · rintro (hy | rfl)
        · exact Or.inr ((h.dom_inv y).mpr hy)
        · exact Or.inl rfl

/-- Remove key `k` from both `ring` and `sortedKeys`. -/
def RingConsistentHasher.remove {V : Type} (h : RingConsistentHasher V)
    (k : BitVec 32) : RingConsistentHasher V where
  ring       := h.ring.delete k
  sortedKeys := removeSorted k h.sortedKeys
  sorted_inv := strictlyAscending_filter h.sortedKeys (fun x => decide (x ≠ k)) h.sorted_inv
  dom_inv    := by
    intro y
    rw [hash_delete_preserves_order]
    simp [removeSorted, List.mem_filter, h.dom_inv]

/-- Explicit invariant preservation theorem for `RingConsistentHasher.insert`. -/
theorem insert_preserves_ring_inv {V : Type} (h : RingConsistentHasher V)
    (k : BitVec 32) (v : V) :
    let h' := h.insert k v
    StrictlyAscending h'.sortedKeys ∧
    (∀ y : BitVec 32, y ∈ h'.sortedKeys ↔ y ∈ h'.ring.keys) ∧
    h'.ring.entries = assocSet h.ring.entries k v ∧
    h'.sortedKeys = insertSorted k h.sortedKeys := by
  exact ⟨(h.insert k v).sorted_inv, (h.insert k v).dom_inv, rfl, rfl⟩

theorem insert_preserves_ring_inv_nonvacuous :
    ∃ (h : RingConsistentHasher String) (k : BitVec 32),
      h.ring.size ≥ 1 ∧ k ∉ h.ring.keys := by
  let h0 : RingConsistentHasher String := RingConsistentHasher.empty.insert 200 "node-200"
  exact ⟨h0, 50, by simp [h0, RingConsistentHasher.insert, RingConsistentHasher.empty,
      CrystalHash.size, CrystalHash.set, CrystalHash.empty, assocSet],
    by simp [h0, RingConsistentHasher.insert, RingConsistentHasher.empty,
      CrystalHash.keys, CrystalHash.set, CrystalHash.empty, assocSet]⟩

/-- Lower-bound binary search over `sortedKeys` using `CrystalStd.Array.bsearchIndexRange`,
    modeling `@sorted_keys.bsearch { |x| x >= key_hash }` in `consistent_hasher.cr:36`. -/
def bsearchGE (sortedKeys : List (BitVec 32)) (keyHash : BitVec 32) : Option (BitVec 32) :=
  match bsearchIndexRange sortedKeys (fun x => decide (x.toNat ≥ keyHash.toNat)) 0 sortedKeys.length with
  | none => none
  | some idx => sortedKeys[idx]?

private theorem bsearchIndexRange_none_of_all_false {α : Type}
    (elems : List α) (pred : α → Bool) (lo hi : Nat)
    (hall : ∀ x ∈ elems, pred x = false) :
    bsearchIndexRange elems pred lo hi = none := by
  unfold bsearchIndexRange
  split
  · next hlt =>
    dsimp only
    cases hmid : elems[lo + (hi - lo) / 2]? with
    | none => rfl
    | some v =>
      have hv : v ∈ elems := List.mem_of_getElem? hmid
      have hpf : pred v = false := hall v hv
      simp only [hpf, Bool.false_eq_true, ↓reduceIte]
      exact bsearchIndexRange_none_of_all_false elems pred (lo + (hi - lo) / 2 + 1) hi hall
  · split
    · cases hlo : elems[lo]? with
      | none => rfl
      | some v =>
        have hv : v ∈ elems := List.mem_of_getElem? hlo
        have hpf : pred v = false := hall v hv
        simp [hpf]
    · rfl
termination_by hi - lo

theorem bsearchGE_none_of_all_lt (sortedKeys : List (BitVec 32)) (keyHash : BitVec 32)
    (hwrap : ∀ k ∈ sortedKeys, k.toNat < keyHash.toNat) :
    bsearchGE sortedKeys keyHash = none := by
  unfold bsearchGE
  have hall : ∀ x ∈ sortedKeys, decide (x.toNat ≥ keyHash.toNat) = false := by
    intro x hx
    have hlt := hwrap x hx
    simp only [decide_eq_false_iff_not]
    omega
  rw [bsearchIndexRange_none_of_all_false sortedKeys _ 0 sortedKeys.length hall]

theorem bsearchGE_none_of_all_lt_nonvacuous :
    ∃ (xs : List (BitVec 32)) (keyHash : BitVec 32),
      xs ≠ [] ∧ ∀ k ∈ xs, k.toNat < keyHash.toNat := by
  refine ⟨[(50 : BitVec 32), (200 : BitVec 32)], (300 : BitVec 32), by decide, ?_⟩
  intro k hk
  simp only [List.mem_cons, List.not_mem_nil, or_false] at hk
  rcases hk with rfl | rfl <;> decide

/-- The true minimum-key entry value on the consistent hash ring. -/
def getExpectedMinKey {V : Type} (h : RingConsistentHasher V) : Option V :=
  h.sortedKeys.head?.bind h.ring.get?

/-- The head of `sortedKeys` really is in `ring.keys` and is `≤` every key in `ring.keys`. -/
theorem sortedKeys_head_is_min {V : Type} (h : RingConsistentHasher V)
    (kMin : BitVec 32) (hk : h.sortedKeys.head? = some kMin) :
    kMin ∈ h.ring.keys ∧ ∀ k ∈ h.ring.keys, kMin.toNat ≤ k.toNat := by
  cases hs : h.sortedKeys with
  | nil => simp [hs] at hk
  | cons a rest =>
    simp [hs] at hk
    subst hk
    have hmin : ∀ b ∈ a :: rest, a.toNat ≤ b.toNat :=
      strictlyAscending_head_le_all a rest (hs ▸ h.sorted_inv)
    constructor
    · exact (h.dom_inv a).mp (by simp [hs])
    · intro k hk'
      have hks : k ∈ h.sortedKeys := (h.dom_inv k).mpr hk'
      rw [hs] at hks
      exact hmin k hks

theorem sortedKeys_head_is_min_nonvacuous :
    ∃ (h : RingConsistentHasher String) (kMin : BitVec 32),
      h.sortedKeys.head? = some kMin ∧ h.ring.size ≥ 2 := by
  let hw : RingConsistentHasher String :=
    (RingConsistentHasher.empty.insert 200 "node-200").insert 50 "node-50"
  exact ⟨hw, 50,
    by simp [hw, RingConsistentHasher.insert, RingConsistentHasher.empty, insertSorted],
    by simp [hw, RingConsistentHasher.insert, RingConsistentHasher.empty,
      CrystalHash.size, CrystalHash.set, CrystalHash.empty, assocSet]⟩

/-- Baseline buggy lookup matching `consistent_hasher.cr:31-40` verbatim.
    Line 38 returns `@ring.first.last` (first-inserted entry) on wrap-around. -/
def getBuggy {V : Type} (h : RingConsistentHasher V) (keyHash : BitVec 32) : Option V :=
  if h.ring.size == 0 then none
  else if h.ring.size == 1 then (hashFirst? h.ring).map (·.2)
  else
    match bsearchGE h.sortedKeys keyHash with
    | none => (hashFirst? h.ring).map (·.2)
    | some ringHash => h.ring.get? ringHash

/-- Fixed lookup returning `@ring[@sorted_keys.first]` on wrap-around (and for size == 1). -/
def getFixed {V : Type} (h : RingConsistentHasher V) (keyHash : BitVec 32) : Option V :=
  if h.ring.size == 0 then none
  else if h.ring.size == 1 then h.sortedKeys.head?.bind h.ring.get?
  else
    match bsearchGE h.sortedKeys keyHash with
    | none => h.sortedKeys.head?.bind h.ring.get?
    | some ringHash => h.ring.get? ringHash

/-- Concrete witness ring: hash key `200` inserted BEFORE hash key `50`.
    Insertion order in `@ring` is `[200, 50]`, while `sortedKeys` is `[50, 200]`. -/
def witnessHasher : RingConsistentHasher String :=
  (RingConsistentHasher.empty.insert 200 "node-200").insert 50 "node-50"

theorem witness_all_lt_300 : ∀ k ∈ witnessHasher.sortedKeys, k.toNat < (300 : BitVec 32).toNat := by
  intro k hk
  simp [witnessHasher, RingConsistentHasher.insert, RingConsistentHasher.empty, insertSorted] at hk
  rcases hk with rfl | rfl <;> decide

theorem witness_bug_returns_200 : getBuggy witnessHasher 300 = some "node-200" := by
  unfold getBuggy
  rw [bsearchGE_none_of_all_lt witnessHasher.sortedKeys 300 witness_all_lt_300]
  simp [witnessHasher, RingConsistentHasher.insert, RingConsistentHasher.empty,
    CrystalHash.size, CrystalHash.set, CrystalHash.empty, assocSet, hashFirst?]

theorem witness_expected_returns_50 : getExpectedMinKey witnessHasher = some "node-50" := by
  simp [getExpectedMinKey, witnessHasher, RingConsistentHasher.insert, RingConsistentHasher.empty,
    insertSorted, CrystalHash.get?, CrystalHash.set, CrystalHash.empty, assocSet, assocGet?]

/-- Baseline bug reproduction (`lukas8219/lavinmq#1` §A.1, `consistent_hasher.cr:38`):
    on wrap-around, `getBuggy` returns the first-inserted entry (`200`) rather than
    the smallest hash key (`50`). -/
theorem wrap_around_bug_reproduced :
    ∃ (h : RingConsistentHasher String) (k : BitVec 32),
      getBuggy h k ≠ getExpectedMinKey h := by
  refine ⟨witnessHasher, 300, ?_⟩
  rw [witness_bug_returns_200, witness_expected_returns_50]
  decide

/-- Fixed implementation always returns the minimum-key entry value on wrap-around
    (for every valid `RingConsistentHasher`, including empty, singleton, and multi-node rings). -/
theorem get_fixed_wrap_around_matches_min_key {V : Type}
    (h : RingConsistentHasher V) (keyHash : BitVec 32)
    (hwrap : ∀ k ∈ h.sortedKeys, k.toNat < keyHash.toNat) :
    getFixed h keyHash = getExpectedMinKey h := by
  unfold getFixed getExpectedMinKey
  by_cases h0 : h.ring.size == 0
  · simp only [h0, ↓reduceIte]
    have hempty : h.ring.entries = [] := by
      simpa [CrystalHash.size] using h0
    have hs : h.sortedKeys = [] := by
      cases hsk : h.sortedKeys with
      | nil => rfl
      | cons a rest =>
        have ha : a ∈ h.ring.keys := (h.dom_inv a).mp (by simp [hsk])
        simp [CrystalHash.keys, hempty] at ha
    simp [hs]
  · by_cases h1 : h.ring.size == 1
    · simp [h0, h1]
    · simp [h0, h1, bsearchGE_none_of_all_lt h.sortedKeys keyHash hwrap]

theorem get_fixed_wrap_around_matches_min_key_nonvacuous :
    ∃ (h : RingConsistentHasher String) (k : BitVec 32),
      h.ring.size ≥ 2 ∧ ∀ x ∈ h.sortedKeys, x.toNat < k.toNat :=
  ⟨witnessHasher, 300,
    by simp [witnessHasher, RingConsistentHasher.insert, RingConsistentHasher.empty,
      CrystalHash.size, CrystalHash.set, CrystalHash.empty, assocSet],
    witness_all_lt_300⟩

/-- Soundness check on non-empty `sortedKeys`: `getFixed` on wrap-around returns `some v`
    for the exact minimum key in `h.ring`. -/
theorem get_fixed_wrap_around_returns_some_of_nonempty {V : Type}
    (h : RingConsistentHasher V) (keyHash : BitVec 32)
    (hwrap : ∀ k ∈ h.sortedKeys, k.toNat < keyHash.toNat)
    (hne : h.sortedKeys ≠ []) :
    ∃ (kMin : BitVec 32) (v : V),
      h.sortedKeys.head? = some kMin ∧
      h.ring.get? kMin = some v ∧
      getFixed h keyHash = some v := by
  rw [get_fixed_wrap_around_matches_min_key h keyHash hwrap]
  unfold getExpectedMinKey
  cases hs : h.sortedKeys with
  | nil => exact absurd hs hne
  | cons kMin rest =>
    have hmem : kMin ∈ h.ring.keys := (h.dom_inv kMin).mp (by simp [hs])
    have hex : ∃ v, h.ring.get? kMin = some v := by
      unfold CrystalHash.keys at hmem
      unfold CrystalHash.get?
      generalize h.ring.entries = entries at hmem ⊢
      induction entries with
      | nil => simp at hmem
      | cons p ps ih =>
        rcases p with ⟨k', v'⟩
        simp only [List.map_cons, List.mem_cons] at hmem
        simp only [assocGet?]
        by_cases heq : k' = kMin
        · exact ⟨v', by simp [heq]⟩
        · simp only [heq, ↓reduceIte]
          rcases hmem with rfl | hps
          · exact absurd rfl heq
          · exact ih hps
    rcases hex with ⟨v, hv⟩
    exact ⟨kMin, v, rfl, hv, by simp [hv]⟩

theorem get_fixed_wrap_around_returns_some_of_nonempty_nonvacuous :
    ∃ (h : RingConsistentHasher String) (k : BitVec 32),
      (∀ x ∈ h.sortedKeys, x.toNat < k.toNat) ∧ h.sortedKeys ≠ [] :=
  ⟨witnessHasher, 300, witness_all_lt_300,
    by simp [witnessHasher, RingConsistentHasher.insert, RingConsistentHasher.empty, insertSorted]⟩

end LavinMQ.PoC1.ConsistentHasher
