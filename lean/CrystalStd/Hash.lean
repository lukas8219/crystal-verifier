import CrystalPrelude.Basic

namespace CrystalVerifier

/-- Insert or update `(k, v)` in an association list while preserving exact insertion order:
    - If `k` is already present, updates its value **in-place** without moving it.
    - If `k` is absent, appends `(k, v)` to the tail. -/
def assocSet {K V : Type} [DecidableEq K] (xs : List (K × V)) (k : K) (v : V) : List (K × V) :=
  match xs with
  | [] => [(k, v)]
  | (k', v') :: rest =>
    if k' = k then
      (k, v) :: rest
    else
      (k', v') :: assocSet rest k v

/-- Delete key `k` from an association list while preserving relative order of remaining keys. -/
def assocDelete {K V : Type} [DecidableEq K] (xs : List (K × V)) (k : K) : List (K × V) :=
  xs.filter (fun p => decide (p.1 ≠ k))

/-- Lookup key `k` in an association list. -/
def assocGet? {K V : Type} [DecidableEq K] (xs : List (K × V)) (k : K) : Option V :=
  match xs with
  | [] => none
  | (k', v') :: rest => if k' = k then some v' else assocGet? rest k

theorem assocSet_keys_of_mem {K V : Type} [DecidableEq K]
    (xs : List (K × V)) (k : K) (v : V) (h : k ∈ xs.map Prod.fst) :
    (assocSet xs k v).map Prod.fst = xs.map Prod.fst := by
  induction xs with
  | nil => simp at h
  | cons p rest ih =>
    rcases p with ⟨k', v'⟩
    simp only [assocSet]
    by_cases heq : k' = k
    · simp [heq]
    · simp only [heq, ↓reduceIte, List.map_cons]
      have hrest : k ∈ rest.map Prod.fst := by
        simp only [List.map_cons, List.mem_cons] at h
        rcases h with rfl | hr
        · exact absurd rfl heq
        · exact hr
      rw [ih hrest]

theorem assocSet_keys_of_mem_nonvacuous :
    ∃ (xs : List (String × Nat)) (k : String), k ∈ xs.map Prod.fst :=
  ⟨[("a", 1), ("b", 2)], "a", by simp⟩

theorem assocSet_keys_of_not_mem {K V : Type} [DecidableEq K]
    (xs : List (K × V)) (k : K) (v : V) (h : k ∉ xs.map Prod.fst) :
    (assocSet xs k v).map Prod.fst = xs.map Prod.fst ++ [k] := by
  induction xs with
  | nil => simp [assocSet]
  | cons p rest ih =>
    rcases p with ⟨k', v'⟩
    simp only [List.map_cons, List.mem_cons, not_or] at h
    have hne : k' ≠ k := fun heq => h.1 heq.symm
    simp only [assocSet, hne, ↓reduceIte, List.map_cons, List.cons_append]
    rw [ih h.2]

theorem assocSet_keys_of_not_mem_nonvacuous :
    ∃ (xs : List (String × Nat)) (k : String), k ∉ xs.map Prod.fst :=
  ⟨[("a", 1)], "b", by simp⟩

private theorem nodup_append_singleton {α : Type} {xs : List α} {x : α}
    (hnd : xs.Nodup) (hnot : x ∉ xs) : (xs ++ [x]).Nodup := by
  induction xs with
  | nil => simp
  | cons y ys ih =>
    simp only [List.nodup_cons] at hnd
    simp only [List.mem_cons, not_or] at hnot
    simp only [List.cons_append, List.nodup_cons, List.mem_append, List.mem_singleton, not_or]
    exact ⟨⟨hnd.1, fun hyx => hnot.1 hyx.symm⟩, ih hnd.2 hnot.2⟩

theorem assocSet_nodup_keys {K V : Type} [DecidableEq K]
    (xs : List (K × V)) (k : K) (v : V) (hnd : (xs.map Prod.fst).Nodup) :
    ((assocSet xs k v).map Prod.fst).Nodup := by
  by_cases hmem : k ∈ xs.map Prod.fst
  · rw [assocSet_keys_of_mem xs k v hmem]
    exact hnd
  · rw [assocSet_keys_of_not_mem xs k v hmem]
    exact nodup_append_singleton hnd hmem

theorem assocSet_nodup_keys_nonvacuous :
    ∃ (xs : List (String × Nat)), (xs.map Prod.fst).Nodup :=
  ⟨[("a", 1), ("b", 2)], by decide⟩

theorem assocDelete_keys {K V : Type} [DecidableEq K]
    (xs : List (K × V)) (k : K) :
    (assocDelete xs k).map Prod.fst = (xs.map Prod.fst).filter (fun k' => decide (k' ≠ k)) := by
  induction xs with
  | nil => simp [assocDelete]
  | cons p rest ih =>
    rcases p with ⟨k', v'⟩
    unfold assocDelete at ih ⊢
    by_cases heq : k' = k
    · simp only [List.filter_cons, List.map_cons, heq, ne_eq, not_true_eq_false, decide_false,
        Bool.false_eq_true, ↓reduceIte]
      exact ih
    · simp only [List.filter_cons, List.map_cons, heq, ne_eq, not_false_eq_true, decide_true,
        ↓reduceIte]
      exact congrArg (List.cons k') ih

private theorem nodup_filter {α : Type} (xs : List α) (p : α → Bool) (hnd : xs.Nodup) :
    (xs.filter p).Nodup := by
  induction xs with
  | nil => simp
  | cons x rest ih =>
    simp only [List.nodup_cons] at hnd
    cases hp : p x with
    | false =>
      simp only [List.filter_cons, hp, Bool.false_eq_true, ↓reduceIte]
      exact ih hnd.2
    | true =>
      simp only [List.filter_cons, hp, ↓reduceIte, List.nodup_cons]
      exact ⟨fun hmem => hnd.1 (List.mem_filter.mp hmem).1, ih hnd.2⟩

theorem assocDelete_nodup_keys {K V : Type} [DecidableEq K]
    (xs : List (K × V)) (k : K) (hnd : (xs.map Prod.fst).Nodup) :
    ((assocDelete xs k).map Prod.fst).Nodup := by
  rw [assocDelete_keys]
  exact nodup_filter (xs.map Prod.fst) (fun k' => decide (k' ≠ k)) hnd

theorem assocDelete_nodup_keys_nonvacuous :
    ∃ (xs : List (String × Nat)), (xs.map Prod.fst).Nodup :=
  ⟨[("a", 1), ("b", 2)], by decide⟩

/-- Model of Crystal `Hash(K, V)` as a duplicate-free association list preserving
    exact insertion order (first-inserted entry at the head). -/
structure CrystalHash (K V : Type) where
  entries    : List (K × V)
  nodup_keys : (entries.map Prod.fst).Nodup

def CrystalHash.empty {K V : Type} : CrystalHash K V :=
  ⟨[], List.nodup_nil⟩

def CrystalHash.keys {K V : Type} (m : CrystalHash K V) : List K :=
  m.entries.map Prod.fst

def CrystalHash.size {K V : Type} (m : CrystalHash K V) : Nat :=
  m.entries.length

def CrystalHash.isEmpty {K V : Type} (m : CrystalHash K V) : Bool :=
  m.entries.isEmpty

def CrystalHash.get? {K V : Type} [DecidableEq K] (m : CrystalHash K V) (k : K) : Option V :=
  assocGet? m.entries k

def CrystalHash.get {K V : Type} [DecidableEq K] (m : CrystalHash K V) (k : K) :
    Except CrystalExn V :=
  match m.get? k with
  | some v => .ok v
  | none   => .error .keyError

/-- Set `k => v`: updates existing key in-place without reordering; appends new key to tail. -/
def CrystalHash.set {K V : Type} [DecidableEq K] (m : CrystalHash K V) (k : K) (v : V) :
    CrystalHash K V :=
  ⟨assocSet m.entries k v, assocSet_nodup_keys m.entries k v m.nodup_keys⟩

/-- Delete `k` while preserving exact order of all remaining entries. -/
def CrystalHash.delete {K V : Type} [DecidableEq K] (m : CrystalHash K V) (k : K) :
    CrystalHash K V :=
  ⟨assocDelete m.entries k, assocDelete_nodup_keys m.entries k m.nodup_keys⟩

/-- Remove and return the HEAD (first-inserted) entry, matching Crystal `Hash#shift?`. -/
def CrystalHash.shift? {K V : Type} (m : CrystalHash K V) :
    Option ((K × V) × CrystalHash K V) :=
  match m.entries, m.nodup_keys with
  | [], _ => none
  | entry :: rest, hnd =>
    have hrest : (rest.map Prod.fst).Nodup := (List.nodup_cons.mp hnd).2
    some (entry, ⟨rest, hrest⟩)

/-- Updating an existing key via `CrystalHash.set` preserves the exact key insertion order. -/
theorem hash_set_existing_preserves_keys_order {K V : Type} [DecidableEq K]
    (m : CrystalHash K V) (k : K) (v : V) (h : k ∈ m.keys) :
    (m.set k v).keys = m.keys :=
  assocSet_keys_of_mem m.entries k v h

theorem hash_set_existing_preserves_keys_order_nonvacuous :
    ∃ (m : CrystalHash String Nat) (k : String), k ∈ m.keys :=
  let m0 : CrystalHash String Nat := (CrystalHash.empty.set "first" 1).set "second" 2
  ⟨m0, "first", by simp [m0, CrystalHash.keys, CrystalHash.set, CrystalHash.empty, assocSet]⟩

/-- Inserting a new key via `CrystalHash.set` appends it to the tail. -/
theorem hash_set_new_appends_to_tail {K V : Type} [DecidableEq K]
    (m : CrystalHash K V) (k : K) (v : V) (h : k ∉ m.keys) :
    (m.set k v).keys = m.keys ++ [k] :=
  assocSet_keys_of_not_mem m.entries k v h

theorem hash_set_new_appends_to_tail_nonvacuous :
    ∃ (m : CrystalHash String Nat) (k : String), k ∉ m.keys :=
  let m0 : CrystalHash String Nat := CrystalHash.empty.set "first" 1
  ⟨m0, "second", by simp [m0, CrystalHash.keys, CrystalHash.set, CrystalHash.empty, assocSet]⟩

/-- `CrystalHash.shift?` always removes the HEAD (first-inserted) entry. -/
theorem hash_shift_removes_head {K V : Type}
    (m : CrystalHash K V) (entry : K × V) (rest : List (K × V))
    (h : m.entries = entry :: rest) :
    ∃ m' : CrystalHash K V, m.shift? = some (entry, m') ∧ m'.entries = rest := by
  cases m with
  | mk entries hnd =>
    simp only at h
    subst h
    refine ⟨⟨rest, (List.nodup_cons.mp hnd).2⟩, ?_, rfl⟩
    simp [CrystalHash.shift?]

theorem hash_shift_removes_head_nonvacuous :
    ∃ (m : CrystalHash String Nat) (entry : String × Nat) (rest : List (String × Nat)),
      m.entries = entry :: rest :=
  let m0 : CrystalHash String Nat := (CrystalHash.empty.set "a" 1).set "b" 2
  ⟨m0, ("a", 1), [("b", 2)], by simp [m0, CrystalHash.set, CrystalHash.empty, assocSet]⟩

/-- `CrystalHash.delete` removes `k` while preserving relative order of remaining keys. -/
theorem hash_delete_preserves_order {K V : Type} [DecidableEq K]
    (m : CrystalHash K V) (k : K) :
    (m.delete k).keys = m.keys.filter (fun k' => decide (k' ≠ k)) :=
  assocDelete_keys m.entries k

end CrystalVerifier
