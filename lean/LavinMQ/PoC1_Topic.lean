import CrystalPrelude
import CrystalStd

/-!
PoC #1 — AMQP 0-9-1 `TopicBindingKey` matcher equivalence & polynomial step bound.

Models `/home/antigravity/lukas8219/lavinmq/src/lavinmq/amqp/exchange/topic.cr`:
  - `RkIter` models Crystal's copy-by-value `struct RkIterator` over dot-separated bytes.
  - `Result` models `TopicBindingKey::Result` (`noMatch`, `match`, `abort`).
  - `Segment` models `HashSegment` (`#`), `StarSegment` (`*`), `StringSegment` (literal word).
  - `matchSegSteps` faithfully executes the segment matcher with `Result.abort`
    short-circuiting AND counts exact segment visits (steps).
  - `specMatch` is the declarative recursive AMQP 0-9-1 topic matching specification.
  - Proves:
    1. `match_iter_equiv_spec`: `matchSegSteps` matches `specMatch` on all patterns and word lists.
    2. `match_rkIter_equiv_spec`: lifted to `RkIter` over dot-separated byte routing keys.
    3. `match_bounded_steps`: step count is bounded by `p.length * (w.length + 1)`
       (hence `≤ (p.length + 1) * (w.length + 1)` — NO exponential backtracking!).
    4. `match_rkIter_bounded_steps`: lifted to `RkIter`.
    5. `match_bounded_with_fuel`: explicit fuel-bounded runner with budget
       `(p.length + 1) * (w.length + 1)` never aborts due to fuel exhaustion.
    6. `acts_as_fanout_matches_all`: single `#` matches every word list.
    7. Non-vacuity witnesses (`*_nonvacuous`) for every theorem with hypotheses.
-/

namespace LavinMQ.PoC1.Topic

open CrystalVerifier

/-- A routing-key or binding-key word (raw bytes, preserving arbitrary non-UTF-8 sequences). -/
abbrev Word := List UInt8

/-- Dot separator byte (ASCII `'.'`, `0x2E`). -/
def dotByte : UInt8 := 46

/-- Split a byte list at the first `'.'`, returning `(headWord, remainderAfterDot)`.
    If no `'.'` is present, returns `(raw, [])`. -/
def splitAtDot : List UInt8 → Word × List UInt8
  | [] => ([], [])
  | b :: rest =>
    if b == dotByte then
      ([], rest)
    else
      let (w, tail) := splitAtDot rest
      (b :: w, tail)

theorem splitAtDot_tail_length_lt (raw : List UInt8) (hne : raw ≠ []) :
    (splitAtDot raw).2.length < raw.length := by
  induction raw with
  | nil => exact absurd rfl hne
  | cons b rest ih =>
    unfold splitAtDot
    by_cases hdot : (b == dotByte) = true
    · simp [hdot]
    · simp only [hdot, Bool.false_eq_true, ↓reduceIte, List.length_cons]
      cases rest with
      | nil => simp [splitAtDot]
      | cons c cs =>
        have hlt := ih (List.cons_ne_nil c cs)
        omega

theorem splitAtDot_tail_length_lt_nonvacuous :
    ∃ raw : List UInt8, raw ≠ [] :=
  ⟨[97, dotByte, 98], by decide⟩

/-- Copy-by-value model of Crystal `struct RkIterator` (`topic.cr:5-21`). -/
structure RkIter where
  value : Word
  raw   : List UInt8
  deriving DecidableEq, Repr

/-- Initialize an `RkIter` from a raw byte sequence (`RkIterator.new`). -/
def RkIter.init (bytes : List UInt8) : RkIter :=
  let (v, rest) := splitAtDot bytes
  ⟨v, rest⟩

/-- Advance an `RkIter` by one word (`RkIterator#next`), returning `none` when `@raw.empty?`.
    Because `RkIter` is immutable (copy-by-value), callers retain their own prior iterator. -/
def RkIter.next? (it : RkIter) : Option RkIter :=
  if it.raw.isEmpty then none else some (RkIter.init it.raw)

/-- Decode the remaining word sequence produced by iterating `RkIter` to completion. -/
def RkIter.toWords (it : RkIter) : List Word :=
  if h : it.raw.isEmpty then
    [it.value]
  else
    have hne : it.raw ≠ [] := by
      intro heq
      simp [heq] at h
    have _ : (splitAtDot it.raw).2.length < it.raw.length := splitAtDot_tail_length_lt it.raw hne
    it.value :: (RkIter.init it.raw).toWords
termination_by it.raw.length

/-- Unfolding law relating `RkIter.next?` to `RkIter.toWords`. -/
theorem rkIter_next_toWords (it : RkIter) :
    it.toWords = it.value :: (match it.next? with | none => [] | some nxt => nxt.toWords) := by
  rw [RkIter.toWords]
  unfold RkIter.next?
  split
  · next h => simp [h]
  · next h => simp [h]

/-- `TopicBindingKey::Result` (`topic.cr:27-31`). -/
inductive Result where
  | noMatch
  | match
  | abort
  deriving DecidableEq, Repr

/-- Compiled binding-key segments (`topic.cr:33-78`). -/
inductive Segment where
  | hash
  | star
  | lit (s : Word)
  deriving DecidableEq, Repr

/-- Declarative recursive AMQP 0-9-1 topic matching specification.
    - `#` (`hash`) matches zero or more words.
    - `*` (`star`) matches exactly one word.
    - `lit s` matches exactly the word `s`. -/
def specMatch : List Segment → List Word → Bool
  | [], _ => false
  | [.hash], _ => true
  | .hash :: rest, [] => specMatch rest []
  | .hash :: rest, x :: xs => specMatch rest (x :: xs) || specMatch (.hash :: rest) xs
  | [.star], [_] => true
  | [.star], _ => false
  | .star :: rest, _ :: xs => specMatch rest xs
  | .star :: _, [] => false
  | [.lit s], [w] => s == w
  | [.lit _], _ => false
  | .lit s :: rest, w :: xs => (s == w) && specMatch rest xs
  | .lit _ :: _, [] => false

/-- Match `hash :: rest` across remaining suffixes of `w`, stopping immediately on
    `Result.match` or `Result.abort` and returning `Result.abort` when exhausted
    (`topic.cr:41-48`). Returns `(result, steps)`. -/
def hashLoopSteps (matchRest : List Word → Result × Nat) : List Word → Result × Nat
  | [] =>
    let (r, s) := matchRest []
    match r with
    | .noMatch => (.abort, s)
    | .match   => (.match, s)
    | .abort   => (.abort, s)
  | x :: xs =>
    let (r, s) := matchRest (x :: xs)
    match r with
    | .noMatch =>
      let (r', s') := hashLoopSteps matchRest xs
      (r', s + s')
    | .match => (.match, s)
    | .abort => (.abort, s)

/-- Faithful step-counting execution of `TopicBindingKey::Segment#match` (`topic.cr:33-78`).
    Counts one step per segment visit. -/
def matchSegSteps : List Segment → List Word → Result × Nat
  | [], _ => (.noMatch, 0)
  | [.hash], _ => (.match, 1)
  | .hash :: rest, w =>
    let (r, s) := hashLoopSteps (matchSegSteps rest) w
    (r, 1 + s)
  | [.star], [_] => (.match, 1)
  | [.star], _ => (.noMatch, 1)
  | .star :: rest, _ :: xs =>
    let (r, s) := matchSegSteps rest xs
    (r, 1 + s)
  | .star :: _, [] => (.noMatch, 1)
  | [.lit s], [w] => (if s == w then .match else .noMatch, 1)
  | [.lit _], _ => (.noMatch, 1)
  | .lit s :: rest, w :: xs =>
    if s == w then
      let (r, st) := matchSegSteps rest xs
      (r, 1 + st)
    else
      (.noMatch, 1)
  | .lit _ :: _, [] => (.noMatch, 1)

/-- `TopicBindingKey#matches?` lifted directly to the copy-by-value `RkIter` struct. -/
def matchIter (p : List Segment) : Option RkIter → Result × Nat
  | none => matchSegSteps p []
  | some it => matchSegSteps p it.toWords

/-- `TopicBindingKey#acts_as_fanout?` (`topic.cr:101-103`). -/
def actsAsFanout : List Segment → Bool
  | [.hash] => true
  | _ => false

/-- Exact suffix relation: `u` is a suffix of `w` (`∃ pref, w = pref ++ u`). -/
def IsSuffix {α : Type} (u w : List α) : Prop :=
  ∃ pref : List α, w = pref ++ u

private theorem isSuffix_refl {α : Type} (w : List α) : IsSuffix w w :=
  ⟨[], rfl⟩

private theorem isSuffix_tail_of_isSuffix {α : Type} {u xs : List α} {x : α}
    (h : IsSuffix u (x :: xs)) : u = x :: xs ∨ IsSuffix u xs := by
  rcases h with ⟨pref, hpref⟩
  cases pref with
  | nil =>
    simp at hpref
    exact Or.inl hpref.symm
  | cons p ps =>
    simp at hpref
    exact Or.inr ⟨ps, hpref.2⟩

private theorem isSuffix_of_tail_suffix {α : Type} {u xs : List α} {x : α}
    (h : IsSuffix u xs) : IsSuffix u (x :: xs) := by
  rcases h with ⟨pref, hpref⟩
  exact ⟨x :: pref, by simp [hpref]⟩

private theorem isSuffix_cons_tail {α : Type} {v xs : List α} {x y : α}
    (h : IsSuffix (y :: v) (x :: xs)) : IsSuffix v xs := by
  rcases h with ⟨pref, hpref⟩
  cases pref with
  | nil =>
    simp at hpref
    exact ⟨[], hpref.2⟩
  | cons p ps =>
    simp at hpref
    have hvs : IsSuffix (y :: v) xs := ⟨ps, hpref.2⟩
    rcases hvs with ⟨q, hq⟩
    exact ⟨q ++ [y], by simp [hq]⟩

/-- Three-valued soundness invariant for `matchSegSteps`:
    1. `.match`  ⟹ `specMatch p w = true`
    2. `.noMatch` ⟹ `specMatch p w = false`
    3. `.abort`  ⟹ `specMatch p w' = false` for EVERY suffix `w'` of `w`. -/
private def ResultSound (p : List Segment) (w : List Word) (r : Result) : Prop :=
  match r with
  | .match   => specMatch p w = true
  | .noMatch => specMatch p w = false
  | .abort   => ∀ w' : List Word, IsSuffix w' w → specMatch p w' = false

private theorem specMatch_hash_cons_of_suffix (rest : List Segment) (u w : List Word)
    (hsuf : IsSuffix u w) (hm : specMatch rest u = true) :
    specMatch (.hash :: rest) w = true := by
  cases rest with
  | nil =>
    simp [specMatch] at hm
  | cons r rs =>
    rcases hsuf with ⟨pref, hpref⟩
    subst hpref
    induction pref with
    | nil =>
      cases u with
      | nil => simpa [specMatch] using hm
      | cons x xs =>
        simp [specMatch, hm]
    | cons p ps ih =>
      simp only [List.cons_append, specMatch, ih, Bool.or_true]

private theorem specMatch_hash_cons_false_of_all_suffixes (rest : List Segment) (w : List Word)
    (hne : rest ≠ [])
    (hall : ∀ u : List Word, IsSuffix u w → specMatch rest u = false) :
    specMatch (.hash :: rest) w = false := by
  cases rest with
  | nil => exact absurd rfl hne
  | cons r rs =>
    induction w with
    | nil =>
      simpa [specMatch] using hall [] (isSuffix_refl [])
    | cons x xs ih =>
      have hhead : specMatch (r :: rs) (x :: xs) = false := hall (x :: xs) (isSuffix_refl _)
      have htail : specMatch (.hash :: r :: rs) xs = false :=
        ih (fun u hu => hall u (isSuffix_of_tail_suffix hu))
      simp [specMatch, hhead, htail]

private theorem hashLoop_never_noMatch (f : List Word → Result × Nat) (ys : List Word) :
    (hashLoopSteps f ys).1 ≠ .noMatch := by
  induction ys with
  | nil =>
    unfold hashLoopSteps
    dsimp only
    cases hf : (f []).1 <;> simp
  | cons y ys' ihy =>
    unfold hashLoopSteps
    dsimp only
    cases hf : (f (y :: ys')).1 <;> simp [ihy]

private theorem hashLoop_sound (rest : List Segment) (w : List Word) (hne : rest ≠ [])
    (hih : ∀ u : List Word, ResultSound rest u (matchSegSteps rest u).1) :
    ResultSound (.hash :: rest) w (hashLoopSteps (matchSegSteps rest) w).1 := by
  induction w with
  | nil =>
    unfold hashLoopSteps
    dsimp only
    have hu := hih []
    cases hr : (matchSegSteps rest []).1 with
    | noMatch =>
      rw [hr] at hu
      simp only [ResultSound]
      intro w' hw'
      rcases hw' with ⟨pref, hpref⟩
      have hp : w' = [] := by
        cases pref <;> simp at hpref
        exact hpref
      rw [hp]
      exact specMatch_hash_cons_false_of_all_suffixes rest [] hne (by
        intro u hsu
        rcases hsu with ⟨q, hq⟩
        have : u = [] := by cases q <;> simp at hq; exact hq
        rw [this]; exact hu)
    | «match» =>
      rw [hr] at hu
      simp only [ResultSound]
      exact specMatch_hash_cons_of_suffix rest [] [] (isSuffix_refl []) hu
    | «abort» =>
      rw [hr] at hu
      simp only [ResultSound]
      intro w' hw'
      exact specMatch_hash_cons_false_of_all_suffixes rest w' hne (by
        intro u hsu
        have : u = [] := by
          rcases hw' with ⟨p1, hp1⟩
          rcases hsu with ⟨p2, hp2⟩
          cases p1 with
          | nil =>
            simp at hp1
            rw [hp1] at hp2
            cases p2 <;> simp at hp2
            exact hp2
          | cons _ _ =>
            simp at hp1
        rw [this]
        exact hu [] (isSuffix_refl []))
  | cons x xs ih =>
    unfold hashLoopSteps
    dsimp only
    have hhead := hih (x :: xs)
    cases hr : (matchSegSteps rest (x :: xs)).1 with
    | noMatch =>
      rw [hr] at hhead
      simp only
      cases hr' : (hashLoopSteps (matchSegSteps rest) xs).1 with
      | noMatch =>
        exact absurd hr' (hashLoop_never_noMatch (matchSegSteps rest) xs)
      | «match» =>
        rw [hr'] at ih
        simp only [ResultSound] at ih ⊢
        cases rest with
        | nil => exact absurd rfl hne
        | cons r rs => simp [specMatch, ih]
      | «abort» =>
        rw [hr'] at ih
        simp only [ResultSound] at hhead ih ⊢
        intro w' hw'
        rcases isSuffix_tail_of_isSuffix hw' with rfl | hsuf
        · cases rest with
          | nil => exact absurd rfl hne
          | cons r rs =>
            simp [specMatch, hhead, ih xs (isSuffix_refl xs)]
        · exact ih w' hsuf
    | «match» =>
      rw [hr] at hhead
      simp only [ResultSound]
      exact specMatch_hash_cons_of_suffix rest (x :: xs) (x :: xs) (isSuffix_refl _) hhead
    | «abort» =>
      rw [hr] at hhead
      simp only [ResultSound]
      intro w' hw'
      exact specMatch_hash_cons_false_of_all_suffixes rest w' hne (by
        intro u hsu
        have hux : IsSuffix u (x :: xs) := by
          rcases hw' with ⟨p1, hp1⟩
          rcases hsu with ⟨p2, hp2⟩
          exact ⟨p1 ++ p2, by simp [hp1, hp2, List.append_assoc]⟩
        exact hhead u hux)

/-- Full three-valued soundness theorem for `matchSegSteps`. -/
theorem matchSeg_sound (p : List Segment) (w : List Word) :
    ResultSound p w (matchSegSteps p w).1 := by
  induction p generalizing w with
  | nil =>
    simp [matchSegSteps, ResultSound, specMatch]
  | cons seg rest ih =>
    cases seg with
    | hash =>
      cases rest with
      | nil =>
        simp [matchSegSteps, ResultSound, specMatch]
      | cons r rs =>
        unfold matchSegSteps
        exact hashLoop_sound (r :: rs) w (List.cons_ne_nil r rs) ih
    | star =>
      cases rest with
      | nil =>
        cases w with
        | nil => simp [matchSegSteps, ResultSound, specMatch]
        | cons x xs =>
          cases xs <;> simp [matchSegSteps, ResultSound, specMatch]
      | cons r rs =>
        cases w with
        | nil => simp [matchSegSteps, ResultSound, specMatch]
        | cons x xs =>
          unfold matchSegSteps
          have hsub := ih xs
          cases hr : (matchSegSteps (r :: rs) xs).1 with
          | noMatch =>
            rw [hr] at hsub
            simpa [ResultSound, specMatch] using hsub
          | «match» =>
            rw [hr] at hsub
            simpa [ResultSound, specMatch] using hsub
          | «abort» =>
            rw [hr] at hsub
            simp only [ResultSound]
            intro w' hw'
            cases w' with
            | nil => simp [specMatch]
            | cons y ys =>
              simp only [specMatch]
              exact hsub ys (isSuffix_cons_tail hw')
    | lit s =>
      cases rest with
      | nil =>
        cases w with
        | nil => simp [matchSegSteps, ResultSound, specMatch]
        | cons x xs =>
          cases xs with
          | nil =>
            by_cases heq : (s == x) = true <;> simp [matchSegSteps, ResultSound, specMatch, heq]
          | cons y ys =>
            simp [matchSegSteps, ResultSound, specMatch]
      | cons r rs =>
        cases w with
        | nil => simp [matchSegSteps, ResultSound, specMatch]
        | cons x xs =>
          unfold matchSegSteps
          by_cases heq : (s == x) = true
          · simp only [heq, ↓reduceIte]
            have hsub := ih xs
            cases hr : (matchSegSteps (r :: rs) xs).1 with
            | noMatch =>
              rw [hr] at hsub
              simp only [ResultSound] at hsub ⊢
              simp [specMatch, heq, hsub]
            | «match» =>
              rw [hr] at hsub
              simp only [ResultSound] at hsub ⊢
              simp [specMatch, heq, hsub]
            | «abort» =>
              rw [hr] at hsub
              simp only [ResultSound] at hsub ⊢
              intro w' hw'
              cases w' with
              | nil => simp [specMatch]
              | cons y ys =>
                simp only [specMatch]
                by_cases hsy : (s == y) = true
                · simp [hsy, hsub ys (isSuffix_cons_tail hw')]
                · simp [hsy]
          · simp [heq, ResultSound, specMatch]

/-- **Equivalence theorem (`match_iter_equiv_spec`):**
    The `Result.abort`-optimized matcher agrees with the declarative AMQP 0-9-1
    topic matching specification on ALL patterns and ALL word lists. -/
theorem match_iter_equiv_spec (p : List Segment) (w : List Word) :
    (matchSegSteps p w).1 = .match ↔ specMatch p w = true := by
  have hs := matchSeg_sound p w
  cases hr : (matchSegSteps p w).1 with
  | noMatch =>
    rw [hr] at hs
    simp only [ResultSound] at hs
    simp [hs]
  | «match» =>
    rw [hr] at hs
    simp only [ResultSound] at hs
    simp [hs]
  | «abort» =>
    rw [hr] at hs
    simp only [ResultSound] at hs
    simp [hs w (isSuffix_refl w)]

/-- Equivalence lifted directly to the copy-by-value `RkIter` struct. -/
theorem match_rkIter_equiv_spec (p : List Segment) (it : RkIter) :
    (matchIter p (some it)).1 = .match ↔ specMatch p it.toWords = true :=
  match_iter_equiv_spec p it.toWords

/-- Length of the hash-free prefix of a pattern before the first `#` segment. -/
def litPrefixLen : List Segment → Nat
  | [] => 0
  | .hash :: _ => 0
  | _ :: rest => 1 + litPrefixLen rest

/-- Length of the suffix of a pattern starting at (and including) the first `#` segment. -/
def afterHashLen : List Segment → Nat
  | [] => 0
  | .hash :: rest => 1 + rest.length
  | _ :: rest => afterHashLen rest

theorem prefix_add_afterHash (p : List Segment) :
    litPrefixLen p + afterHashLen p = p.length := by
  induction p with
  | nil => simp [litPrefixLen, afterHashLen]
  | cons seg rest ih =>
    cases seg with
    | hash => simp [litPrefixLen, afterHashLen]; omega
    | star => simp [litPrefixLen, afterHashLen, List.length_cons]; omega
    | lit _ => simp [litPrefixLen, afterHashLen, List.length_cons]; omega

/-- Any call returning `Result.noMatch` never entered a `#` segment, so it executes
    at most `litPrefixLen p` steps. -/
private theorem matchSeg_noMatch_le_litPrefixLen (p : List Segment) (w : List Word)
    (hnm : (matchSegSteps p w).1 = .noMatch) :
    (matchSegSteps p w).2 ≤ litPrefixLen p := by
  induction p generalizing w with
  | nil => simp [matchSegSteps, litPrefixLen]
  | cons seg rest ih =>
    cases seg with
    | hash =>
      cases rest with
      | nil => simp [matchSegSteps] at hnm
      | cons r rs =>
        unfold matchSegSteps at hnm
        exact absurd hnm (hashLoop_never_noMatch (matchSegSteps (r :: rs)) w)
    | star =>
      cases rest with
      | nil =>
        cases w with
        | nil => simp [matchSegSteps, litPrefixLen]
        | cons x xs => cases xs <;> simp [matchSegSteps, litPrefixLen]
      | cons r rs =>
        cases w with
        | nil => simp [matchSegSteps, litPrefixLen]
        | cons x xs =>
          unfold matchSegSteps at hnm ⊢
          have hsub := ih xs hnm
          simp only [litPrefixLen]
          omega
    | lit s =>
      cases rest with
      | nil =>
        cases w with
        | nil => simp [matchSegSteps, litPrefixLen]
        | cons x xs =>
          cases xs with
          | nil =>
            by_cases heq : (s == x) = true <;> simp [matchSegSteps, litPrefixLen, heq]
          | cons y ys =>
            simp [matchSegSteps, litPrefixLen]
      | cons r rs =>
        cases w with
        | nil => simp [matchSegSteps, litPrefixLen]
        | cons x xs =>
          unfold matchSegSteps at hnm ⊢
          by_cases heq : (s == x) = true
          · simp only [heq, ↓reduceIte] at hnm ⊢
            have hsub := ih xs hnm
            simp only [litPrefixLen]
            omega
          · simp [heq, litPrefixLen]

private theorem hashLoop_steps_bound (rest : List Segment) (w : List Word)
    (hih : ∀ u : List Word,
      (matchSegSteps rest u).2 ≤ litPrefixLen rest + afterHashLen rest * (u.length + 1)) :
    (hashLoopSteps (matchSegSteps rest) w).2 ≤
      (litPrefixLen rest + afterHashLen rest) * (w.length + 1) := by
  induction w with
  | nil =>
    unfold hashLoopSteps
    dsimp only
    have hu := hih []
    cases (matchSegSteps rest []).1 <;> simpa [Nat.mul_one] using hu
  | cons x xs ih =>
    unfold hashLoopSteps
    dsimp only
    have hhead := hih (x :: xs)
    cases hr : (matchSegSteps rest (x :: xs)).1 with
    | noMatch =>
      have hnm := matchSeg_noMatch_le_litPrefixLen rest (x :: xs) hr
      simp only [List.length_cons]
      have hmul :
          (litPrefixLen rest + afterHashLen rest) * (xs.length + 1 + 1) =
          (litPrefixLen rest + afterHashLen rest) * (xs.length + 1) +
            (litPrefixLen rest + afterHashLen rest) := by
        rw [Nat.mul_succ]
      omega
    | «match» =>
      simp only [List.length_cons] at hhead ⊢
      calc (matchSegSteps rest (x :: xs)).2
          ≤ litPrefixLen rest + afterHashLen rest * (xs.length + 2) := hhead
        _ ≤ litPrefixLen rest * (xs.length + 2) + afterHashLen rest * (xs.length + 2) := by
            have : litPrefixLen rest * 1 ≤ litPrefixLen rest * (xs.length + 2) :=
              Nat.mul_le_mul_left _ (by omega)
            omega
        _ = (litPrefixLen rest + afterHashLen rest) * (xs.length + 2) := by
            rw [Nat.add_mul]
    | «abort» =>
      simp only [List.length_cons] at hhead ⊢
      calc (matchSegSteps rest (x :: xs)).2
          ≤ litPrefixLen rest + afterHashLen rest * (xs.length + 2) := hhead
        _ ≤ litPrefixLen rest * (xs.length + 2) + afterHashLen rest * (xs.length + 2) := by
            have : litPrefixLen rest * 1 ≤ litPrefixLen rest * (xs.length + 2) :=
              Nat.mul_le_mul_left _ (by omega)
            omega
        _ = (litPrefixLen rest + afterHashLen rest) * (xs.length + 2) := by
            rw [Nat.add_mul]

/-- Tight step-count bound in terms of `litPrefixLen` and `afterHashLen`. -/
theorem matchSeg_steps_bound_tight (p : List Segment) (w : List Word) :
    (matchSegSteps p w).2 ≤ litPrefixLen p + afterHashLen p * (w.length + 1) := by
  induction p generalizing w with
  | nil => simp [matchSegSteps, litPrefixLen, afterHashLen]
  | cons seg rest ih =>
    cases seg with
    | hash =>
      cases rest with
      | nil =>
        simp [matchSegSteps, litPrefixLen, afterHashLen]
      | cons r rs =>
        unfold matchSegSteps
        have hl := hashLoop_steps_bound (r :: rs) w ih
        have hlen := prefix_add_afterHash (r :: rs)
        rw [hlen] at hl
        simp only [litPrefixLen, afterHashLen, Nat.zero_add]
        have hmul : (1 + (r :: rs).length) * (w.length + 1) =
            (w.length + 1) + (r :: rs).length * (w.length + 1) := by
          rw [Nat.add_mul, Nat.one_mul]
        omega
    | star =>
      cases rest with
      | nil =>
        cases w with
        | nil => simp [matchSegSteps, litPrefixLen, afterHashLen]
        | cons x xs => cases xs <;> simp [matchSegSteps, litPrefixLen, afterHashLen]
      | cons r rs =>
        cases w with
        | nil =>
          simp [matchSegSteps, litPrefixLen, afterHashLen]
          omega
        | cons x xs =>
          unfold matchSegSteps
          have hsub := ih xs
          have hmono : afterHashLen (r :: rs) * (xs.length + 1) ≤
              afterHashLen (r :: rs) * ((x :: xs).length + 1) :=
            Nat.mul_le_mul_left _ (by simp)
          simp only [litPrefixLen, afterHashLen]
          omega
    | lit s =>
      cases rest with
      | nil =>
        cases w with
        | nil => simp [matchSegSteps, litPrefixLen, afterHashLen]
        | cons x xs =>
          cases xs with
          | nil =>
            by_cases heq : (s == x) = true <;> simp [matchSegSteps, litPrefixLen, afterHashLen, heq]
          | cons y ys =>
            simp [matchSegSteps, litPrefixLen, afterHashLen]
      | cons r rs =>
        cases w with
        | nil =>
          simp [matchSegSteps, litPrefixLen, afterHashLen]
          omega
        | cons x xs =>
          unfold matchSegSteps
          by_cases heq : (s == x) = true
          · simp only [heq, ↓reduceIte]
            have hsub := ih xs
            have hmono : afterHashLen (r :: rs) * (xs.length + 1) ≤
                afterHashLen (r :: rs) * ((x :: xs).length + 1) :=
              Nat.mul_le_mul_left _ (by simp)
            simp only [litPrefixLen, afterHashLen]
            omega
          · simp only [heq, Bool.false_eq_true, ↓reduceIte, litPrefixLen, afterHashLen]
            omega

/-- Sharp polynomial step bound: `steps ≤ p.length * (w.length + 1)`. -/
theorem match_bounded_steps_sharp (p : List Segment) (w : List Word) :
    (matchSegSteps p w).2 ≤ p.length * (w.length + 1) := by
  have ht := matchSeg_steps_bound_tight p w
  have hlen := prefix_add_afterHash p
  have h1 : litPrefixLen p ≤ litPrefixLen p * (w.length + 1) := by
    simpa [Nat.mul_one] using Nat.mul_le_mul_left (litPrefixLen p) (show 1 ≤ w.length + 1 by omega)
  calc (matchSegSteps p w).2
      ≤ litPrefixLen p + afterHashLen p * (w.length + 1) := ht
    _ ≤ litPrefixLen p * (w.length + 1) + afterHashLen p * (w.length + 1) := Nat.add_le_add_right h1 _
    _ = (litPrefixLen p + afterHashLen p) * (w.length + 1) := by rw [Nat.add_mul]
    _ = p.length * (w.length + 1) := by rw [hlen]

/-- **Polynomial step-bound theorem (`match_bounded_steps`):**
    No matter how many `#` wildcards appear in the binding key, matching never takes
    more than `(p.length + 1) * (w.length + 1)` segment visits (no exponential backtracking). -/
theorem match_bounded_steps (p : List Segment) (w : List Word) :
    (matchSegSteps p w).2 ≤ (p.length + 1) * (w.length + 1) := by
  have hs := match_bounded_steps_sharp p w
  have hmono : p.length * (w.length + 1) ≤ (p.length + 1) * (w.length + 1) :=
    Nat.mul_le_mul_right _ (by omega)
  exact Nat.le_trans hs hmono

/-- Step bound lifted directly to the copy-by-value `RkIter` struct. -/
theorem match_rkIter_bounded_steps (p : List Segment) (it : RkIter) :
    (matchIter p (some it)).2 ≤ (p.length + 1) * (it.toWords.length + 1) :=
  match_bounded_steps p it.toWords

/-- Explicit fuel-bounded matcher wrapper: returns `none` on fuel exhaustion, `some res` otherwise. -/
def matchWithBudget (fuel : Nat) (p : List Segment) (w : List Word) : Option Result :=
  let (r, steps) := matchSegSteps p w
  if steps ≤ fuel then some r else none

/-- With budget `(p.length + 1) * (w.length + 1)`, `matchWithBudget` never runs out of fuel
    and returns the exact `Result` of `matchSegSteps`. -/
theorem matchWithBudget_never_exhausts (p : List Segment) (w : List Word) :
    matchWithBudget ((p.length + 1) * (w.length + 1)) p w = some (matchSegSteps p w).1 := by
  unfold matchWithBudget
  simp [match_bounded_steps p w]

/-- Concrete multi-`#` abort witness demonstrating linear/polynomial short-circuiting:
    `#.a.#.a.#.b` vs `a.a.a.a.a` returns `.abort` well within `(6 + 1) * (5 + 1) = 42` steps. -/
def wordA : Word := [97]
def wordB : Word := [98]

def multiHashPattern : List Segment :=
  [.hash, .lit wordA, .hash, .lit wordA, .hash, .lit wordB]

def multiHashWords : List Word :=
  [wordA, wordA, wordA, wordA, wordA]

theorem multi_hash_aborts_within_bound :
    (matchSegSteps multiHashPattern multiHashWords).1 = .abort ∧
    (matchSegSteps multiHashPattern multiHashWords).2 ≤
      (multiHashPattern.length + 1) * (multiHashWords.length + 1) := by
  constructor
  · decide
  · exact match_bounded_steps multiHashPattern multiHashWords

/-- Single `#` acts as fanout and matches every word list (`topic.cr:101-103`). -/
theorem acts_as_fanout_matches_all (p : List Segment) (w : List Word)
    (hf : actsAsFanout p = true) :
    (matchSegSteps p w).1 = .match := by
  cases p with
  | nil => simp [actsAsFanout] at hf
  | cons seg rest =>
    cases seg with
    | hash =>
      cases rest with
      | nil => simp [matchSegSteps]
      | cons _ _ => simp [actsAsFanout] at hf
    | star => simp [actsAsFanout] at hf
    | lit _ => simp [actsAsFanout] at hf

theorem acts_as_fanout_matches_all_nonvacuous :
    ∃ (p : List Segment) (w : List Word), actsAsFanout p = true ∧ w ≠ [] :=
  ⟨[.hash], [wordA, wordB], by decide, by decide⟩

/-- Non-vacuity witness for `matchSeg_noMatch_le_litPrefixLen`. -/
theorem matchSeg_noMatch_le_litPrefixLen_nonvacuous :
    ∃ (p : List Segment) (w : List Word), (matchSegSteps p w).1 = .noMatch :=
  ⟨[.lit wordA, .lit wordB], [wordA, wordA], by decide⟩

/-- Non-vacuity witness for `Result.abort` soundness (`specMatch` false on all suffixes). -/
theorem matchSeg_abort_nonvacuous :
    ∃ (p : List Segment) (w : List Word), (matchSegSteps p w).1 = .abort :=
  ⟨multiHashPattern, multiHashWords, by decide⟩

/-- Non-vacuity witness for `match_iter_equiv_spec` positive case (`Result.match`). -/
theorem matchSeg_match_nonvacuous :
    ∃ (p : List Segment) (w : List Word),
      (matchSegSteps p w).1 = .match ∧ specMatch p w = true :=
  ⟨[.hash, .star, .lit wordB], [wordA, wordA, wordB], by decide, by simp [specMatch, wordA, wordB]⟩

end LavinMQ.PoC1.Topic
