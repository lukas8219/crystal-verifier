import CrystalPrelude.Basic

namespace CrystalVerifier

/-- Resolve a Crystal signed index against container length `len`.
    Negative indices count from the end (`size + idx`). Out-of-bounds raises `IndexError`. -/
def resolveSignedIndex (len : Nat) (idx : Int) : Except CrystalExn Nat :=
  let resolved : Int := if idx < 0 then Int.ofNat len + idx else idx
  if resolved < 0 || resolved >= Int.ofNat len then
    .error .indexError
  else
    .ok resolved.toNat

/-- Lower-bound binary search returning the smallest index `i ∈ [lo, elems.length)`
    with `pred elems[i] = true`, assuming `pred` is monotone on `elems`. -/
def bsearchIndexRange {α : Type} (elems : List α) (pred : α → Bool) (lo hi : Nat) : Option Nat :=
  if _ : lo < hi then
    let mid := lo + (hi - lo) / 2
    match elems[mid]? with
    | none => none
    | some v =>
      if pred v then
        bsearchIndexRange elems pred lo mid
      else
        bsearchIndexRange elems pred (mid + 1) hi
  else if lo < elems.length then
    match elems[lo]? with
    | some v => if pred v then some lo else none
    | none => none
  else
    none
termination_by hi - lo
decreasing_by
  · omega
  · omega

/-- Model of Crystal `Array(T)` supporting signed negative indexing, `bsearch_index`,
    `shift?`, and `push`. -/
structure CrystalArray (α : Type) where
  elems : List α
  deriving DecidableEq, Repr

def CrystalArray.empty {α : Type} : CrystalArray α := ⟨[]⟩

def CrystalArray.ofList {α : Type} (xs : List α) : CrystalArray α := ⟨xs⟩

def CrystalArray.size {α : Type} (a : CrystalArray α) : Nat := a.elems.length

def CrystalArray.isEmpty {α : Type} (a : CrystalArray α) : Bool := a.elems.isEmpty

/-- Crystal `Array#[idx]` with signed negative indexing; raises `IndexError` when out of bounds. -/
def CrystalArray.get {α : Type} (a : CrystalArray α) (idx : Int) : Except CrystalExn α := do
  let i ← resolveSignedIndex a.elems.length idx
  match a.elems[i]? with
  | some v => .ok v
  | none   => .error .indexError

/-- Crystal `Array#[idx]?` returning `none` when out of bounds. -/
def CrystalArray.get? {α : Type} (a : CrystalArray α) (idx : Int) : Option α :=
  match a.get idx with
  | .ok v    => some v
  | .error _ => none

/-- Crystal `Array#push` appending to the tail. -/
def CrystalArray.push {α : Type} (a : CrystalArray α) (v : α) : CrystalArray α :=
  ⟨a.elems ++ [v]⟩

/-- Crystal `Array#shift?` removing and returning the head element. -/
def CrystalArray.shift? {α : Type} (a : CrystalArray α) : Option (α × CrystalArray α) :=
  match a.elems with
  | []      => none
  | x :: xs => some (x, ⟨xs⟩)

/-- Crystal `Array#bsearch_index` returning the first index satisfying a monotone predicate. -/
def CrystalArray.bsearch_index {α : Type} (a : CrystalArray α) (pred : α → Bool) : Option Nat :=
  bsearchIndexRange a.elems pred 0 a.elems.length

/-- Model of Crystal `Deque(T)` supporting signed negative indexing, `bsearch_index`,
    `shift?`, and `push`. -/
structure CrystalDeque (α : Type) where
  elems : List α
  deriving DecidableEq, Repr

def CrystalDeque.empty {α : Type} : CrystalDeque α := ⟨[]⟩

def CrystalDeque.ofList {α : Type} (xs : List α) : CrystalDeque α := ⟨xs⟩

def CrystalDeque.size {α : Type} (d : CrystalDeque α) : Nat := d.elems.length

def CrystalDeque.isEmpty {α : Type} (d : CrystalDeque α) : Bool := d.elems.isEmpty

/-- Crystal `Deque#[idx]` with signed negative indexing; raises `IndexError` when out of bounds. -/
def CrystalDeque.get {α : Type} (d : CrystalDeque α) (idx : Int) : Except CrystalExn α := do
  let i ← resolveSignedIndex d.elems.length idx
  match d.elems[i]? with
  | some v => .ok v
  | none   => .error .indexError

/-- Crystal `Deque#[idx]?` returning `none` when out of bounds. -/
def CrystalDeque.get? {α : Type} (d : CrystalDeque α) (idx : Int) : Option α :=
  match d.get idx with
  | .ok v    => some v
  | .error _ => none

/-- Crystal `Deque#push` appending to the back. -/
def CrystalDeque.push {α : Type} (d : CrystalDeque α) (v : α) : CrystalDeque α :=
  ⟨d.elems ++ [v]⟩

/-- Crystal `Deque#shift?` popping from the front. -/
def CrystalDeque.shift? {α : Type} (d : CrystalDeque α) : Option (α × CrystalDeque α) :=
  match d.elems with
  | []      => none
  | x :: xs => some (x, ⟨xs⟩)

/-- Crystal `Deque#bsearch_index` returning the first index satisfying a monotone predicate. -/
def CrystalDeque.bsearch_index {α : Type} (d : CrystalDeque α) (pred : α → Bool) : Option Nat :=
  bsearchIndexRange d.elems pred 0 d.elems.length

private theorem length_pos_of_ne_nil' {α : Type} (xs : List α) (h : xs ≠ []) : 0 < xs.length := by
  cases xs with
  | nil => exact absurd rfl h
  | cons _ _ => simp

private theorem getElem?_pred_length_eq_getLast {α : Type} (xs : List α) (h : xs ≠ []) :
    xs[xs.length - 1]? = some (xs.getLast h) := by
  induction xs with
  | nil => exact absurd rfl h
  | cons x rest ih =>
    cases rest with
    | nil => simp
    | cons y ys =>
      have hne : y :: ys ≠ [] := List.cons_ne_nil y ys
      simpa [List.length_cons, List.getLast_cons hne] using ih hne

/-- Negative index `-1` on any non-empty `CrystalArray` resolves to its last element. -/
theorem array_neg_one_gets_last {α : Type} (a : CrystalArray α) (h : a.elems ≠ []) :
    a.get (-1) = .ok (a.elems.getLast h) := by
  unfold CrystalArray.get resolveSignedIndex
  have hpos : 0 < a.elems.length := length_pos_of_ne_nil' a.elems h
  have hres : (↑a.elems.length : Int) + (-1 : Int) = ↑(a.elems.length - 1) := by omega
  have hlt : ¬ ((↑(a.elems.length - 1) : Int) < 0) := by omega
  have hge : ¬ ((↑(a.elems.length - 1) : Int) ≥ ↑a.elems.length) := by omega
  simp only [show (-1 : Int) < 0 from by decide, ↓reduceIte, Int.ofNat_eq_coe, hres, hlt, hge,
    Bool.or_self, Bool.false_eq_true]
  change (match a.elems[(↑(a.elems.length - 1) : Int).toNat]? with
          | some v => Except.ok v
          | none   => Except.error CrystalExn.indexError) = Except.ok (a.elems.getLast h)
  have htn : (↑(a.elems.length - 1) : Int).toNat = a.elems.length - 1 := by omega
  rw [htn, getElem?_pred_length_eq_getLast a.elems h]

theorem array_neg_one_gets_last_nonvacuous :
    ∃ (a : CrystalArray Int), a.elems ≠ [] :=
  ⟨CrystalArray.ofList [10, 20, 30], by decide⟩

/-- Negative index `-1` on any non-empty `CrystalDeque` resolves to its last element. -/
theorem deque_neg_one_gets_last {α : Type} (d : CrystalDeque α) (h : d.elems ≠ []) :
    d.get (-1) = .ok (d.elems.getLast h) := by
  unfold CrystalDeque.get resolveSignedIndex
  have hpos : 0 < d.elems.length := length_pos_of_ne_nil' d.elems h
  have hres : (↑d.elems.length : Int) + (-1 : Int) = ↑(d.elems.length - 1) := by omega
  have hlt : ¬ ((↑(d.elems.length - 1) : Int) < 0) := by omega
  have hge : ¬ ((↑(d.elems.length - 1) : Int) ≥ ↑d.elems.length) := by omega
  simp only [show (-1 : Int) < 0 from by decide, ↓reduceIte, Int.ofNat_eq_coe, hres, hlt, hge,
    Bool.or_self, Bool.false_eq_true]
  change (match d.elems[(↑(d.elems.length - 1) : Int).toNat]? with
          | some v => Except.ok v
          | none   => Except.error CrystalExn.indexError) = Except.ok (d.elems.getLast h)
  have htn : (↑(d.elems.length - 1) : Int).toNat = d.elems.length - 1 := by omega
  rw [htn, getElem?_pred_length_eq_getLast d.elems h]

theorem deque_neg_one_gets_last_nonvacuous :
    ∃ (d : CrystalDeque Int), d.elems ≠ [] :=
  ⟨CrystalDeque.ofList [1, 2], by decide⟩

/-- Out-of-bounds negative index raises `IndexError`. -/
theorem array_neg_oob_raises_index_error {α : Type} (a : CrystalArray α) (idx : Int)
    (h : idx < -Int.ofNat a.elems.length) :
    a.get idx = .error .indexError := by
  unfold CrystalArray.get resolveSignedIndex
  simp only [Int.ofNat_eq_coe] at h ⊢
  have hneg : idx < 0 := by omega
  have hres : (↑a.elems.length : Int) + idx < 0 := by omega
  simp [hneg, hres]
  rfl

theorem array_neg_oob_raises_index_error_nonvacuous :
    ∃ (a : CrystalArray Int) (idx : Int), idx < -Int.ofNat a.elems.length :=
  ⟨CrystalArray.ofList [10, 20], -3, by decide⟩

end CrystalVerifier
