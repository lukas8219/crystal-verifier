import CrystalPrelude
import CrystalStd

/-!
# PoC #1: Level-1 Regression Proofs (`lukas8219/lavinmq#1` §A.2 & §A.3)

Models and proves two bug regressions + fixes against `lavinmq`:
1. `src/lavinmq/deduplication.cr` (§A.2):
   - `Deduper#dedup_ttl`: negative `Int32` header value raises `OverflowError` on `.to_u32`.
     Fixed model guards `value >= 0` and falls back to `@default_ttl`.
   - `MemoryCache#insert`: calls `@store.shift` whenever `@store.size >= @size`, needlessly
     evicting an entry on a full-cache update of an existing key.
     Fixed model guards `!@store.has_key?(key) && @store.size >= @size`.
2. `src/lavinmq/amqp/stream/consumer_offsets.cr` (§A.3):
   - `ConsumerOffsets.trim_to_size`: `while total_size >= max_size` lacks a bounds check
     `drop_count < offsets.size`, raising `IndexError` when `max_size <= 0`.
     Fixed model guards `drop_count < offsets.size && total_size >= max_size` and is panic-free
     for all `max_size : Int`.
-/

namespace CrystalVerifier.LavinMQ.Regressions

-- ============================================================================
-- Part 1: `lukas8219/lavinmq#1` §A.2 — Deduplication (`dedup_ttl` & `MemoryCache#insert`)
-- ============================================================================

section Deduplication

/-- Models buggy `Deduper#dedup_ttl` (`src/lavinmq/deduplication.cr:61-70`):
    calls checked `Int32#to_u32` directly without guarding against negative values. -/
def dedupTtlBuggy (defaultTtl : Option (BitVec 32)) (headerVal : Option (BitVec 32)) :
    Except CrystalExn (Option (BitVec 32)) :=
  match headerVal with
  | none => .ok defaultTtl
  | some value =>
    match checkedUnsigned 32 value.toInt with
    | .ok u => .ok (some u)
    | .error e => .error e

/-- Models fixed `Deduper#dedup_ttl`: guards `value.toInt >= 0` before `.to_u32`,
    falling back to `defaultTtl` on negative values. -/
def dedupTtlFixed (defaultTtl : Option (BitVec 32)) (headerVal : Option (BitVec 32)) :
    Except CrystalExn (Option (BitVec 32)) :=
  match headerVal with
  | none => .ok defaultTtl
  | some value =>
    if value.toInt < 0 then
      .ok defaultTtl
    else
      match checkedUnsigned 32 value.toInt with
      | .ok u => .ok (some u)
      | .error e => .error e

/-- Any negative `Int32` header value causes `dedupTtlBuggy` to raise `OverflowError`. -/
theorem dedup_ttl_buggy_negative_overflows (defaultTtl : Option (BitVec 32)) (value : BitVec 32)
    (hneg : value.toInt < 0) :
    dedupTtlBuggy defaultTtl (some value) = .error .overflowError := by
  simp [dedupTtlBuggy, checkedUnsigned, hneg]

theorem dedup_ttl_buggy_negative_overflows_nonvacuous :
    ∃ (_defaultTtl : Option (BitVec 32)) (value : BitVec 32), value.toInt < 0 :=
  ⟨some 60000, BitVec.ofInt 32 (-1), by decide⟩

/-- Concrete regression witness reproducing `lukas8219/lavinmq#1` §A.2 (`dedup_ttl`). -/
theorem dedup_ttl_buggy_reproduced :
    ∃ (defaultTtl : Option (BitVec 32)) (value : BitVec 32),
      dedupTtlBuggy defaultTtl (some value) = .error .overflowError :=
  ⟨some 60000, BitVec.ofInt 32 (-1),
   dedup_ttl_buggy_negative_overflows (some 60000) (BitVec.ofInt 32 (-1)) (by decide)⟩

private theorem bitvec32_toInt_le_unsignedMax (v : BitVec 32) :
    v.toInt ≤ unsignedMax 32 := by
  have hlt : v.toNat < 2 ^ 32 := v.isLt
  unfold BitVec.toInt unsignedMax
  by_cases h : v.toNat * 2 < 2 ^ 32
  · simp [h]; omega
  · simp [h]; omega

/-- `dedupTtlFixed` never raises `OverflowError` (or any exception) for any `Int32` input. -/
theorem dedup_ttl_fixed_never_overflows (defaultTtl : Option (BitVec 32))
    (headerVal : Option (BitVec 32)) :
    ∃ res, dedupTtlFixed defaultTtl headerVal = .ok res := by
  cases headerVal with
  | none => exact ⟨defaultTtl, rfl⟩
  | some value =>
    unfold dedupTtlFixed
    by_cases hneg : value.toInt < 0
    · exact ⟨defaultTtl, by simp [hneg]⟩
    · have hle : value.toInt ≤ unsignedMax 32 := bitvec32_toInt_le_unsignedMax value
      simp only [hneg, ↓reduceIte, checkedUnsigned,
        show ¬ (value.toInt > unsignedMax 32) from by omega, Bool.or_self, Bool.false_eq_true]
      exact ⟨some (BitVec.ofInt 32 value.toInt), rfl⟩

/-- When `value < 0`, `dedupTtlFixed` cleanly falls back to `defaultTtl`. -/
theorem dedup_ttl_fixed_negative_returns_default (defaultTtl : Option (BitVec 32))
    (value : BitVec 32) (hneg : value.toInt < 0) :
    dedupTtlFixed defaultTtl (some value) = .ok defaultTtl := by
  simp [dedupTtlFixed, hneg]

theorem dedup_ttl_fixed_negative_returns_default_nonvacuous :
    ∃ (_defaultTtl : Option (BitVec 32)) (value : BitVec 32), value.toInt < 0 :=
  ⟨some 5000, BitVec.ofInt 32 (-42), by decide⟩

/-- When `value ≥ 0`, `dedupTtlFixed` converts it accurately to `UInt32`. -/
theorem dedup_ttl_fixed_nonneg_converts (defaultTtl : Option (BitVec 32))
    (value : BitVec 32) (hnn : 0 ≤ value.toInt) :
    dedupTtlFixed defaultTtl (some value) = .ok (some (BitVec.ofInt 32 value.toInt)) := by
  have hnotneg : ¬ (value.toInt < 0) := by omega
  have hle : value.toInt ≤ unsignedMax 32 := bitvec32_toInt_le_unsignedMax value
  simp [dedupTtlFixed, checkedUnsigned, hnotneg, show ¬ (value.toInt > unsignedMax 32) from by omega]

theorem dedup_ttl_fixed_nonneg_converts_nonvacuous :
    ∃ (_defaultTtl : Option (BitVec 32)) (value : BitVec 32), 0 ≤ value.toInt :=
  ⟨none, BitVec.ofInt 32 1000, by decide⟩

/-- Model of `LavinMQ::Deduplication::MemoryCache(K, V)` using insertion-ordered `CrystalHash`. -/
structure MemoryCache (K V : Type) where
  cap   : Nat
  store : CrystalHash K V

/-- Models buggy `MemoryCache#insert` (`src/lavinmq/deduplication.cr:26-32`):
    unconditionally calls `shift` when `size >= cap`, even on an update of an existing key. -/
def MemoryCache.insertBuggy {K V : Type} [DecidableEq K]
    (c : MemoryCache K V) (key : K) (val : V) : MemoryCache K V :=
  let store :=
    if c.store.size ≥ c.cap then
      match c.store.shift? with
      | some (_, rest) => rest
      | none => c.store
    else
      c.store
  { c with store := store.set key val }

/-- Models fixed `MemoryCache#insert`:
    only evicts when `!store.has_key?(key) && store.size >= cap`. -/
def MemoryCache.insertFixed {K V : Type} [DecidableEq K]
    (c : MemoryCache K V) (key : K) (val : V) : MemoryCache K V :=
  let store :=
    if !(c.store.keys.contains key) && c.store.size ≥ c.cap then
      match c.store.shift? with
      | some (_, rest) => rest
      | none => c.store
    else
      c.store
  { c with store := store.set key val }

/-- Concrete regression witness reproducing `lukas8219/lavinmq#1` §A.2 (`MemoryCache#insert`):
    updating existing key `"b"` on a full cache of capacity 2 needlessly evicts `"a"`. -/
theorem memory_cache_buggy_evicts_on_full_update :
    ∃ (c : MemoryCache String Nat) (key : String) (val : Nat),
      key ∈ c.store.keys ∧
      c.store.size = c.cap ∧
      "a" ∈ c.store.keys ∧
      "a" ∉ (c.insertBuggy key val).store.keys := by
  let s0 : CrystalHash String Nat := (CrystalHash.empty.set "a" 1).set "b" 2
  refine ⟨⟨2, s0⟩, "b", 99, ?_, ?_, ?_, ?_⟩ <;>
    simp [s0, MemoryCache.insertBuggy, CrystalHash.keys, CrystalHash.size, CrystalHash.set,
          CrystalHash.empty, CrystalHash.shift?, assocSet]

/-- `insertFixed` never evicts or reorders keys when updating an already-present key. -/
theorem memory_cache_fixed_update_no_eviction {K V : Type} [DecidableEq K]
    (c : MemoryCache K V) (key : K) (val : V) (hmem : key ∈ c.store.keys) :
    (c.insertFixed key val).store.keys = c.store.keys := by
  unfold MemoryCache.insertFixed
  have hcontains : c.store.keys.contains key = true := List.contains_iff_mem.mpr hmem
  simp only [hcontains, Bool.not_true, Bool.false_and, Bool.false_eq_true, ↓reduceIte]
  exact hash_set_existing_preserves_keys_order c.store key val hmem

theorem memory_cache_fixed_update_no_eviction_nonvacuous :
    ∃ (c : MemoryCache String Nat) (key : String), key ∈ c.store.keys ∧ c.store.size = c.cap :=
  ⟨⟨2, (CrystalHash.empty.set "a" 1).set "b" 2⟩, "b",
   by simp [CrystalHash.keys, CrystalHash.set, CrystalHash.empty, assocSet],
   by simp [CrystalHash.size, CrystalHash.set, CrystalHash.empty, assocSet]⟩

private theorem assocGet?_assocSet_ne {K V : Type} [DecidableEq K]
    (xs : List (K × V)) (k other : K) (v : V) (hne : other ≠ k) :
    assocGet? (assocSet xs k v) other = assocGet? xs other := by
  induction xs with
  | nil =>
    simp [assocSet, assocGet?, hne.symm]
  | cons p rest ih =>
    rcases p with ⟨k', v'⟩
    simp only [assocSet]
    by_cases hk : k' = k
    · subst hk
      simp [assocGet?, hne.symm]
    · simp only [hk, ↓reduceIte, assocGet?]
      by_cases ho : k' = other
      · simp [ho]
      · simp only [ho, ↓reduceIte]
        exact ih

/-- Updating an existing key via `insertFixed` preserves every other key's value. -/
theorem memory_cache_fixed_update_preserves_other_keys {K V : Type} [DecidableEq K]
    (c : MemoryCache K V) (key other : K) (val : V)
    (hmem : key ∈ c.store.keys) (hne : other ≠ key) :
    (c.insertFixed key val).store.get? other = c.store.get? other := by
  unfold MemoryCache.insertFixed
  have hcontains : c.store.keys.contains key = true := List.contains_iff_mem.mpr hmem
  simp only [hcontains, Bool.not_true, Bool.false_and, Bool.false_eq_true, ↓reduceIte,
    CrystalHash.get?, CrystalHash.set]
  exact assocGet?_assocSet_ne c.store.entries key other val hne

theorem memory_cache_fixed_update_preserves_other_keys_nonvacuous :
    ∃ (c : MemoryCache String Nat) (key other : String),
      key ∈ c.store.keys ∧ other ≠ key :=
  ⟨⟨2, (CrystalHash.empty.set "a" 1).set "b" 2⟩, "b", "a",
   by simp [CrystalHash.keys, CrystalHash.set, CrystalHash.empty, assocSet],
   by decide⟩

/-- `insertFixed` preserves the capacity bound `store.size ≤ cap` whenever `cap > 0`. -/
theorem memory_cache_fixed_preserves_cap_bound {K V : Type} [DecidableEq K]
    (c : MemoryCache K V) (key : K) (val : V)
    (hcap : 0 < c.cap) (hbound : c.store.size ≤ c.cap) :
    (c.insertFixed key val).store.size ≤ c.cap := by
  unfold MemoryCache.insertFixed
  by_cases hmem : key ∈ c.store.keys
  · have hc : c.store.keys.contains key = true := List.contains_iff_mem.mpr hmem
    simp only [hc, Bool.not_true, Bool.false_and, Bool.false_eq_true, ↓reduceIte]
    have hkeys := hash_set_existing_preserves_keys_order c.store key val hmem
    have hsize : (c.store.set key val).size = c.store.size := by
      have := congrArg List.length hkeys
      simpa [CrystalHash.keys, CrystalHash.size] using this
    omega
  · have hc : c.store.keys.contains key = false := by
      cases h : c.store.keys.contains key with
      | false => rfl
      | true => exact absurd (List.contains_iff_mem.mp h) hmem
    simp only [hc, Bool.not_false, Bool.true_and]
    by_cases hfull : c.store.size ≥ c.cap
    · simp only [hfull, decide_true, ↓reduceIte]
      rcases c with ⟨cap, ⟨entries, hnd⟩⟩
      simp only [CrystalHash.size, CrystalHash.keys, CrystalHash.shift?] at hcap hfull hbound hmem ⊢
      cases entries with
      | nil =>
        simp only [List.length_nil] at hfull
        omega
      | cons hd tl =>
        simp only
        have hnot_tl : key ∉ (⟨tl, (List.nodup_cons.mp hnd).2⟩ : CrystalHash K V).keys := by
          intro hkt
          apply hmem
          exact List.mem_cons_of_mem _ hkt
        have hkeys := hash_set_new_appends_to_tail ⟨tl, (List.nodup_cons.mp hnd).2⟩ key val hnot_tl
        have hsize : (CrystalHash.set ⟨tl, (List.nodup_cons.mp hnd).2⟩ key val).entries.length =
            tl.length + 1 := by
          have := congrArg List.length hkeys
          simpa [CrystalHash.keys, List.length_append] using this
        simp only [List.length_cons] at hbound
        change (CrystalHash.set ⟨tl, (List.nodup_cons.mp hnd).2⟩ key val).entries.length ≤ cap
        omega
    · simp only [hfull, decide_false, Bool.false_eq_true, ↓reduceIte]
      have hkeys := hash_set_new_appends_to_tail c.store key val hmem
      have hsize : (c.store.set key val).size = c.store.size + 1 := by
        have := congrArg List.length hkeys
        simpa [CrystalHash.keys, CrystalHash.size, List.length_append] using this
      omega

theorem memory_cache_fixed_preserves_cap_bound_nonvacuous :
    ∃ (c : MemoryCache String Nat), 0 < c.cap ∧ c.store.size ≤ c.cap :=
  ⟨⟨2, (CrystalHash.empty.set "a" 1).set "b" 2⟩, by decide,
   by simp [CrystalHash.size, CrystalHash.set, CrystalHash.empty, assocSet]⟩

end Deduplication

-- ============================================================================
-- Part 2: `lukas8219/lavinmq#1` §A.3 — `ConsumerOffsets.trim_to_size`
-- ============================================================================

section ConsumerOffsets

/-- Matches `ConsumerOffsets::ENTRY_OVERHEAD = 1 + 8`. -/
def entryOverhead : Nat := 9

/-- One tracked offset entry `{consumer_tag, offset, pos}`. -/
structure OffsetEntry where
  tag    : String
  offset : BitVec 64
  pos    : BitVec 64
  deriving DecidableEq, Repr

/-- Matches `ConsumerOffsets.entry_size(consumer_tag)`: `(tag.bytesize + 9).to_i64`. -/
def OffsetEntry.entrySize (e : OffsetEntry) : Int :=
  Int.ofNat (e.tag.utf8ByteSize + entryOverhead)

theorem entrySize_pos (e : OffsetEntry) : 0 < e.entrySize := by
  unfold OffsetEntry.entrySize entryOverhead
  simp only [Int.ofNat_eq_coe]
  omega

/-- Sum of encoded entry sizes for a list of offsets. -/
def totalEntrySize (xs : List OffsetEntry) : Int :=
  xs.foldl (fun acc e => acc + e.entrySize) 0

private theorem foldl_add_shift (xs : List OffsetEntry) (init : Int) :
    xs.foldl (fun acc e => acc + e.entrySize) init =
      init + xs.foldl (fun acc e => acc + e.entrySize) 0 := by
  induction xs generalizing init with
  | nil => simp
  | cons x rest ih =>
    simp only [List.foldl_cons, Int.zero_add]
    rw [ih (init + x.entrySize), ih x.entrySize, Int.add_assoc]

theorem totalEntrySize_cons (x : OffsetEntry) (xs : List OffsetEntry) :
    totalEntrySize (x :: xs) = x.entrySize + totalEntrySize xs := by
  unfold totalEntrySize
  simp only [List.foldl_cons, Int.zero_add]
  exact foldl_add_shift xs x.entrySize

theorem totalEntrySize_nonneg (xs : List OffsetEntry) : 0 ≤ totalEntrySize xs := by
  induction xs with
  | nil => simp [totalEntrySize]
  | cons x rest ih =>
    rw [totalEntrySize_cons]
    have hx := entrySize_pos x
    omega

/-- Insert an `OffsetEntry` into a list ordered by ascending `pos` (oldest first). -/
def insertByPos (e : OffsetEntry) : List OffsetEntry → List OffsetEntry
  | [] => [e]
  | x :: xs =>
    if e.pos.toInt ≤ x.pos.toInt then e :: x :: xs
    else x :: insertByPos e xs

/-- Sort offsets by ascending `pos`, matching `offsets.sort_by! { |_, _, pos| pos }`. -/
def sortByPos (xs : List OffsetEntry) : List OffsetEntry :=
  xs.foldr insertByPos []

/-- Fuel-bounded model of the BUGGY `trim_to_size` loop (`consumer_offsets.cr:159-162`):
    checks `total_size >= max_size` without checking `drop_count < offsets.size`.
    Uses `CrystalArray.get`, raising `.error .indexError` when out of bounds. -/
def trimLoopBuggy (offsets : CrystalArray OffsetEntry) (maxSize : Int)
    (totalSize : Int) (dropCount : Nat) (fuel : Nat) :
    Except CrystalExn (List OffsetEntry) :=
  match fuel with
  | 0 => .error (.userExn "outOfFuel")
  | f + 1 =>
    if totalSize ≥ maxSize then
      match offsets.get (Int.ofNat dropCount) with
      | .error e => .error e
      | .ok entry =>
        trimLoopBuggy offsets maxSize (totalSize - entry.entrySize) (dropCount + 1) f
    else
      .ok (offsets.elems.drop dropCount)

/-- Buggy `ConsumerOffsets.trim_to_size` with sufficient fuel (`sorted.length + 1`). -/
def trimToSizeBuggy (offsets : List OffsetEntry) (maxSize : Int) :
    Except CrystalExn (List OffsetEntry) :=
  let sorted := sortByPos offsets
  let arr := CrystalArray.ofList sorted
  trimLoopBuggy arr maxSize (totalEntrySize sorted) 0 (sorted.length + 1)

/-- FIXED `ConsumerOffsets.trim_to_size` loop: guards `dropCount < offsets.size && totalSize >= maxSize`.
    Terminates structurally on `offsets.size - dropCount` (zero fuel needed). -/
def trimLoopFixed (offsets : CrystalArray OffsetEntry) (maxSize : Int)
    (totalSize : Int) (dropCount : Nat) :
    Except CrystalExn (List OffsetEntry) :=
  if _h : dropCount < offsets.size ∧ totalSize ≥ maxSize then
    match offsets.get (Int.ofNat dropCount) with
    | .error e => .error e
    | .ok entry =>
      trimLoopFixed offsets maxSize (totalSize - entry.entrySize) (dropCount + 1)
  else
    .ok (offsets.elems.drop dropCount)
termination_by offsets.size - dropCount
decreasing_by omega

/-- Fixed `ConsumerOffsets.trim_to_size`. -/
def trimToSizeFixed (offsets : List OffsetEntry) (maxSize : Int) :
    Except CrystalExn (List OffsetEntry) :=
  let sorted := sortByPos offsets
  let arr := CrystalArray.ofList sorted
  trimLoopFixed arr maxSize (totalEntrySize sorted) 0

private theorem array_get_ofNat_lt {α : Type} (xs : List α) (i : Nat) (h : i < xs.length) :
    (CrystalArray.ofList xs).get (Int.ofNat i) = .ok xs[i] := by
  unfold CrystalArray.get CrystalArray.ofList resolveSignedIndex
  simp only [Int.ofNat_eq_coe]
  have hnn : ¬ ((i : Int) < 0) := by omega
  have hge : ¬ ((i : Int) ≥ (xs.length : Int)) := by omega
  have htn : (i : Int).toNat = i := by omega
  simp only [hnn, ↓reduceIte, hge, Bool.or_self, Bool.false_eq_true, htn, bind, Except.bind]
  simp [List.getElem?_eq_getElem h]

private theorem array_get_ofNat_ge {α : Type} (xs : List α) (i : Nat) (h : i ≥ xs.length) :
    (CrystalArray.ofList xs).get (Int.ofNat i) = .error .indexError := by
  unfold CrystalArray.get CrystalArray.ofList resolveSignedIndex
  simp only [Int.ofNat_eq_coe]
  have hnn : ¬ ((i : Int) < 0) := by omega
  have hge : (i : Int) ≥ (xs.length : Int) := by omega
  simp [hnn, hge]
  rfl

private theorem trimLoopBuggy_panics_aux (offsets : List OffsetEntry) (maxSize : Int)
    (dropCount : Nat) (hdrop : dropCount ≤ offsets.length) (hmax : maxSize ≤ 0) :
    trimLoopBuggy (CrystalArray.ofList offsets) maxSize
      (totalEntrySize (offsets.drop dropCount)) dropCount (offsets.length - dropCount + 1) =
      .error .indexError := by
  by_cases hlt : dropCount < offsets.length
  · have hnn := totalEntrySize_nonneg (offsets.drop dropCount)
    have hcond : totalEntrySize (offsets.drop dropCount) ≥ maxSize := by omega
    have hfuel : offsets.length - dropCount + 1 = (offsets.length - (dropCount + 1) + 1) + 1 := by
      omega
    rw [hfuel]
    unfold trimLoopBuggy
    simp only [hcond, ↓reduceIte, array_get_ofNat_lt offsets dropCount hlt]
    have hdrop_eq : offsets.drop dropCount = offsets[dropCount] :: offsets.drop (dropCount + 1) :=
      List.drop_eq_getElem_cons hlt
    have hsub : totalEntrySize (offsets.drop dropCount) - offsets[dropCount].entrySize =
        totalEntrySize (offsets.drop (dropCount + 1)) := by
      rw [hdrop_eq, totalEntrySize_cons]; omega
    rw [hsub]
    exact trimLoopBuggy_panics_aux offsets maxSize (dropCount + 1) (by omega) hmax
  · have heq : dropCount = offsets.length := by omega
    subst heq
    unfold trimLoopBuggy
    have hdrop_nil : offsets.drop offsets.length = [] := List.drop_length offsets
    rw [hdrop_nil]
    have hzero : totalEntrySize [] = 0 := rfl
    rw [hzero]
    have hcond : (0 : Int) ≥ maxSize := by omega
    simp only [Nat.sub_self, hcond, ↓reduceIte, array_get_ofNat_ge offsets offsets.length (Nat.le_refl _)]
termination_by offsets.length - dropCount
decreasing_by omega

/-- Regression theorem (`lukas8219/lavinmq#1` §A.3):
    For ALL `offsets` and ALL `maxSize ≤ 0`, `trimToSizeBuggy` raises `IndexError`! -/
theorem trim_to_size_buggy_panics_on_nonpos_max_size
    (offsets : List OffsetEntry) (maxSize : Int) (hmax : maxSize ≤ 0) :
    trimToSizeBuggy offsets maxSize = .error .indexError := by
  unfold trimToSizeBuggy
  have h := trimLoopBuggy_panics_aux (sortByPos offsets) maxSize 0 (Nat.zero_le _) hmax
  simpa using h

theorem trim_to_size_buggy_panics_on_nonpos_max_size_nonvacuous :
    ∃ (_offsets : List OffsetEntry) (maxSize : Int), maxSize ≤ 0 :=
  ⟨[⟨"c1", 10, 0⟩], 0, by omega⟩

/-- Concrete regression witness reproducing `lukas8219/lavinmq#1` §A.3 (both empty and non-empty). -/
theorem trim_to_size_buggy_reproduced :
    trimToSizeBuggy [] 0 = .error .indexError ∧
    trimToSizeBuggy [⟨"consumer-1", 42, 100⟩] (-1) = .error .indexError :=
  ⟨trim_to_size_buggy_panics_on_nonpos_max_size [] 0 (by omega),
   trim_to_size_buggy_panics_on_nonpos_max_size [⟨"consumer-1", 42, 100⟩] (-1) (by omega)⟩

private theorem trimLoopFixed_ok_and_spec (offsets : List OffsetEntry) (maxSize : Int)
    (dropCount : Nat) (hdrop : dropCount ≤ offsets.length) :
    ∃ k, dropCount ≤ k ∧ k ≤ offsets.length ∧
      trimLoopFixed (CrystalArray.ofList offsets) maxSize
        (totalEntrySize (offsets.drop dropCount)) dropCount = .ok (offsets.drop k) ∧
      (k = offsets.length ∨ totalEntrySize (offsets.drop k) < maxSize) := by
  unfold trimLoopFixed
  by_cases hcond : dropCount < offsets.length ∧ totalEntrySize (offsets.drop dropCount) ≥ maxSize
  · have hlt : dropCount < (CrystalArray.ofList offsets).size := by
      simpa [CrystalArray.size, CrystalArray.ofList] using hcond.1
    rw [dif_pos ⟨hlt, hcond.2⟩, array_get_ofNat_lt offsets dropCount hcond.1]
    dsimp only
    have hdrop_eq : offsets.drop dropCount = offsets[dropCount] :: offsets.drop (dropCount + 1) :=
      List.drop_eq_getElem_cons hcond.1
    have hsub : totalEntrySize (offsets.drop dropCount) - offsets[dropCount].entrySize =
        totalEntrySize (offsets.drop (dropCount + 1)) := by
      rw [hdrop_eq, totalEntrySize_cons]; omega
    rw [hsub]
    obtain ⟨k, hk1, hk2, hres, hpost⟩ :=
      trimLoopFixed_ok_and_spec offsets maxSize (dropCount + 1) (by omega)
    exact ⟨k, by omega, hk2, hres, hpost⟩
  · have hcond' : ¬ (dropCount < (CrystalArray.ofList offsets).size ∧
        totalEntrySize (offsets.drop dropCount) ≥ maxSize) := by
      simpa [CrystalArray.size, CrystalArray.ofList] using hcond
    rw [dif_neg hcond']
    refine ⟨dropCount, Nat.le_refl _, hdrop, rfl, ?_⟩
    by_cases hlt : dropCount < offsets.length
    · right
      have hng : ¬ (totalEntrySize (offsets.drop dropCount) ≥ maxSize) :=
        fun hg => hcond ⟨hlt, hg⟩
      omega
    · left; omega
termination_by offsets.length - dropCount
decreasing_by omega

/-- `trimToSizeFixed` is completely panic-free for ALL `offsets` and ALL `maxSize : Int`
    (negative, zero, or positive), returning a suffix `sorted.drop k` of the sorted offsets. -/
theorem trim_to_size_fixed_panic_free (offsets : List OffsetEntry) (maxSize : Int) :
    ∃ k, k ≤ (sortByPos offsets).length ∧
      trimToSizeFixed offsets maxSize = .ok ((sortByPos offsets).drop k) := by
  obtain ⟨k, _, hk, hres, _⟩ :=
    trimLoopFixed_ok_and_spec (sortByPos offsets) maxSize 0 (Nat.zero_le _)
  exact ⟨k, hk, by simpa [trimToSizeFixed] using hres⟩

/-- When `maxSize > 0`, `trimToSizeFixed` succeeds AND the kept set stays strictly below `maxSize`. -/
theorem trim_to_size_fixed_respects_budget_when_pos (offsets : List OffsetEntry) (maxSize : Int)
    (hpos : 0 < maxSize) :
    ∃ res, trimToSizeFixed offsets maxSize = .ok res ∧ totalEntrySize res < maxSize := by
  obtain ⟨k, _, _, hres, hpost⟩ :=
    trimLoopFixed_ok_and_spec (sortByPos offsets) maxSize 0 (Nat.zero_le _)
  refine ⟨(sortByPos offsets).drop k, by simpa [trimToSizeFixed] using hres, ?_⟩
  rcases hpost with rfl | hlt
  · rw [List.drop_length]
    change (0 : Int) < maxSize
    omega
  · exact hlt

theorem trim_to_size_fixed_respects_budget_when_pos_nonvacuous :
    ∃ (_offsets : List OffsetEntry) (maxSize : Int), 0 < maxSize :=
  ⟨[⟨"c1", 1, 0⟩, ⟨"c2", 2, 1⟩], 15, by omega⟩

/-- When `maxSize ≤ 0`, `trimToSizeFixed` safely drops everything and returns `.ok []`. -/
theorem trim_to_size_fixed_empty_when_nonpos (offsets : List OffsetEntry) (maxSize : Int)
    (hmax : maxSize ≤ 0) :
    trimToSizeFixed offsets maxSize = .ok [] := by
  obtain ⟨k, _, hk, hres, hpost⟩ :=
    trimLoopFixed_ok_and_spec (sortByPos offsets) maxSize 0 (Nat.zero_le _)
  have hres' : trimToSizeFixed offsets maxSize = .ok ((sortByPos offsets).drop k) := by
    simpa [trimToSizeFixed] using hres
  rcases hpost with rfl | hlt
  · rw [List.drop_length] at hres'
    exact hres'
  · have hnn := totalEntrySize_nonneg ((sortByPos offsets).drop k)
    omega

theorem trim_to_size_fixed_empty_when_nonpos_nonvacuous :
    ∃ (_offsets : List OffsetEntry) (maxSize : Int), maxSize ≤ 0 :=
  ⟨[⟨"c1", 1, 0⟩], 0, by omega⟩

end ConsumerOffsets

end CrystalVerifier.LavinMQ.Regressions
