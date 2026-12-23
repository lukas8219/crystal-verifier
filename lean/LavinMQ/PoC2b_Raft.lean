import CrystalPrelude
import CrystalStd

/-!
# PoC #2b: `LavinMQ::Clustering::Raft::Core` Election, Commit, ISR & Snapshot Safety

Models the deterministic, zero-I/O state machine of
`src/lavinmq/clustering/raft/core.cr` and `src/lavinmq/clustering/raft/messages.cr`:
- `Role`, `Entry`, `Snapshot`, `NodeState`, `ClusterState`
- `lastIndex`, `lastTerm`, `termAt`, `latestIsr`, `inIsr`, `quorum`
- `isLogUpToDate`, `logAhead`, `mayCampaign`
- `handleRequestVote`, `electLeader`, `advanceCommit`, `appendEntry`, `mergeEntry`,
  `truncateFrom`, `compactSnapshot`
- `handleAppendResponseBuggy` / `handleAppendResponseFixed` (modeling `core.cr:593-617`)

Proves 4 kernel-checked theorem groups (with `*_nonvacuous` witnesses for every
theorem taking `(h... : ...)`):
1. **Election Safety**: quorum intersection (`quorum_intersection`), single vote per
   term (`node_votes_at_most_once_per_term`), and at most one elected leader per term
   (`election_safety_at_most_one_leader_per_term`).
2. **Commit Monotonicity**: `commitIndex` never decreases across `advanceCommit` or
   step transitions, stays `≤ lastIndex`, and committed entries are never overwritten
   by `mergeEntry` / `truncateFrom`.
3. **ISR Promotion Safety**: `mayCampaign` rejects non-ISR and non-voter nodes;
   `isLogUpToDate` blocks stale terms and shorter logs; a non-ISR candidate with a
   stale log cannot win an election.
4. **Snapshot Compaction VC Safety**: `compactSnapshot` enforces
   `snapshot.lastIncludedIndex ≤ targetIdx ≤ commitIndex ≤ lastIndex` without
   `Nat` underflow or panics, preserving `lastIndex`, `termAt` above the snapshot,
   and `latestIsr`.

Also includes concrete baseline bug witnesses for `wave23-hunter` finding #1
(`core.cr:603-607, 614`: unclamped `match_index > last_index` advancing
`commit_index` prematurely / past `last_index`, and `Int64::MAX + 1` `OverflowError`)
and proves that the clamped version prevents all three failure modes.
-/

namespace CrystalVerifier.LavinMQ.Raft

open CrystalVerifier

/-- Mirrors `LavinMQ::Clustering::Raft::Role` (`core.cr:4-8`). -/
inductive Role where
  | follower
  | candidate
  | leader
  deriving DecidableEq, Repr

/-- Mirrors `LavinMQ::Clustering::Raft::Entry` (`messages.cr:28-30`). -/
structure Entry where
  term : Nat
  isr  : Option (List Nat) := none
  deriving DecidableEq, Repr

/-- Mirrors `LavinMQ::Clustering::Raft::Snapshot` (`messages.cr:33-36`). -/
structure Snapshot where
  lastIncludedIndex : Nat := 0
  lastIncludedTerm  : Nat := 0
  isr               : Option (List Nat) := none
  deriving DecidableEq, Repr

/-- Per-node state mirroring `LavinMQ::Clustering::Raft::Core` (`core.cr:105-142`).
    Node IDs, terms, and log indices are modeled as `Nat` directly so Lean 4.16's
    `omega` discharges arithmetic goals cleanly. -/
structure NodeState where
  id          : Nat
  role        : Role := .follower
  term        : Nat := 0
  votedFor    : Option Nat := none
  snapshot    : Snapshot := {}
  log         : List Entry := []
  commitIndex : Nat := 0
  voters      : List Nat := []
  votes       : List Nat := []
  matchIndex  : Nat → Nat := fun _ => 0
  nextIndex   : Nat → Nat := fun _ => 1

/-- Mirrors `Core#last_index` (`core.cr:188-190`). -/
def lastIndex (n : NodeState) : Nat :=
  n.snapshot.lastIncludedIndex + n.log.length

/-- Mirrors `Core#last_term` (`core.cr:192-194`). -/
def lastTerm (n : NodeState) : Nat :=
  match n.log.getLast? with
  | some e => e.term
  | none   => n.snapshot.lastIncludedTerm

/-- Mirrors `Core#term_at` (`core.cr:833-837`). -/
def termAt (n : NodeState) (idx : Nat) : Nat :=
  if idx == n.snapshot.lastIncludedIndex then
    n.snapshot.lastIncludedTerm
  else if idx < n.snapshot.lastIncludedIndex then
    0
  else
    let offset := idx - n.snapshot.lastIncludedIndex - 1
    match n.log[offset]? with
    | some e => e.term
    | none   => 0

/-- Fold ISR overrides forward across a list of entries (mirrors `commit_to`, `core.cr:823-826`). -/
def foldIsr (init : Option (List Nat)) (entries : List Entry) : Option (List Nat) :=
  entries.foldl (fun acc e => match e.isr with | some s => some s | none => acc) init

/-- Mirrors `Core#latest_isr` (`core.cr:197-200`). -/
def latestIsr (n : NodeState) : Option (List Nat) :=
  foldIsr n.snapshot.isr n.log

/-- Mirrors `Core#in_isr?` (`core.cr:737-739`). -/
def inIsr (isr : Option (List Nat)) (nodeId : Nat) : Bool :=
  match isr with
  | none   => true
  | some s => s.contains nodeId

/-- Mirrors `Core#quorum` (`core.cr:294-296`). -/
def quorum (voters : List Nat) : Nat :=
  voters.length / 2 + 1

/-- Mirrors `Core#log_up_to_date?` (`core.cr:741-743`). -/
def isLogUpToDate (voter : NodeState) (candLastIdx : Nat) (candLastTerm : Nat) : Bool :=
  decide (candLastTerm > lastTerm voter) ||
    (decide (candLastTerm == lastTerm voter) && decide (candLastIdx ≥ lastIndex voter))

/-- Mirrors `Core#log_ahead?` (`core.cr:745-747`). -/
def logAhead (voter : NodeState) (candLastIdx : Nat) (candLastTerm : Nat) : Bool :=
  decide (candLastTerm > lastTerm voter) ||
    (decide (candLastTerm == lastTerm voter) && decide (candLastIdx > lastIndex voter))

/-- Mirrors `Core#may_campaign?` (`core.cr:636-638`). -/
def mayCampaign (n : NodeState) : Bool :=
  n.voters.contains n.id && inIsr (latestIsr n) n.id

/-- Mirrors `Core#self_vote` (`core.cr:774-776`). -/
def selfVote (n : NodeState) : Nat :=
  if n.voters.contains n.id then 1 else 0

/-- Mirrors `Core#become_follower` (`core.cr:685-703`). -/
def becomeFollower (n : NodeState) (newTerm : Nat) : NodeState :=
  if newTerm > n.term then
    { n with term := newTerm, votedFor := none, role := .follower, votes := [] }
  else
    { n with role := .follower, votes := [] }

/-- Mirrors `Core#handle_request_vote` + `handle_vote` (`core.cr:457-492`).
    Returns `(nextState, granted)`. -/
def handleRequestVote
    (voter : NodeState)
    (candId : Nat)
    (candTerm : Nat)
    (candLastIdx : Nat)
    (candLastTerm : Nat)
    (preVote : Bool := false)
    (transfer : Bool := false)
    (sticky : Bool := false) : NodeState × Bool :=
  let upToDate := isLogUpToDate voter candLastIdx candLastTerm
  let candInIsr := inIsr (latestIsr voter) candId
  let vouched := candInIsr || logAhead voter candLastIdx candLastTerm
  let eligible := upToDate && vouched && voter.voters.contains candId
  let isSticky := !transfer && sticky
  if preVote then
    let granted := decide (candTerm > voter.term) && !isSticky && eligible
    (voter, granted)
  else
    if candTerm > voter.term then
      if isSticky then
        (voter, false)
      else
        let v1 := becomeFollower voter candTerm
        let granted := eligible
        let v2 := if granted then { v1 with votedFor := some candId } else v1
        (v2, granted)
    else
      let canVote := match voter.votedFor with
        | none   => true
        | some w => w == candId
      let granted := decide (candTerm == voter.term) && eligible && canVote
      let v2 := if granted then { voter with votedFor := some candId } else voter
      (v2, granted)

/-- Count distinct voters whose `matchIndex ≥ idx` (plus self if a voter). -/
def replicatedCount (n : NodeState) (idx : Nat) : Nat :=
  n.voters.foldl (fun acc v =>
    if v == n.id || n.matchIndex v ≥ idx then acc + 1 else acc) 0

/-- Find the highest index `k` in `(commitIndex, lastIndex]` of `n.term` replicated
    on a quorum. Mirrors the loop in `Core#advance_commit` (`core.cr:804-815`). -/
def findCommitIndex (n : NodeState) : Nat → Nat
  | 0     => n.commitIndex
  | k + 1 =>
    let idx := k + 1
    if idx ≤ n.commitIndex then
      n.commitIndex
    else if termAt n idx ≠ n.term then
      n.commitIndex
    else if replicatedCount n idx ≥ quorum n.voters then
      idx
    else
      findCommitIndex n k

/-- Mirrors `Core#advance_commit` (`core.cr:804-815`).
    Unlike the in-place `commit_to` shortcut in `core.cr:818-831`, compaction into
    `snapshot` is factored into `compactSnapshot` below so commit monotonicity and
    snapshot compaction invariants can be stated cleanly and independently. -/
def advanceCommit (n : NodeState) : NodeState :=
  let newCommit := findCommitIndex n (lastIndex n)
  { n with commitIndex := max n.commitIndex newCommit }

/-- Append a single entry to the end of the log (mirrors `Core#append`, `core.cr:839-844`). -/
def appendEntry (n : NodeState) (e : Entry) : NodeState :=
  { n with log := n.log ++ [e] }

/-- Truncate log entries starting at `cutIdx` (mirrors `Core#truncate_from`, `core.cr:846-854`).
    Never truncates at or below `commitIndex` or `snapshot.lastIncludedIndex`. -/
def truncateFrom (n : NodeState) (cutIdx : Nat) : NodeState :=
  if cutIdx ≤ n.commitIndex || cutIdx ≤ n.snapshot.lastIncludedIndex then
    n
  else
    let keep := cutIdx - n.snapshot.lastIncludedIndex - 1
    if keep ≥ n.log.length then
      n
    else
      { n with log := n.log.take keep }

/-- Merge a single entry at `idx` (mirrors one iteration of `Core#merge_entries`, `core.cr:581-591`).
    Never modifies indices `≤ commitIndex` (or `≤ snapshot.lastIncludedIndex`). -/
def mergeEntry (n : NodeState) (idx : Nat) (e : Entry) : NodeState :=
  if idx ≤ n.snapshot.lastIncludedIndex || idx ≤ n.commitIndex then
    n
  else if idx ≤ lastIndex n then
    if termAt n idx == e.term then
      n
    else
      appendEntry (truncateFrom n idx) e
  else if idx == lastIndex n + 1 then
    appendEntry n e
  else
    n

/-- Snapshot compaction (`Core#commit_to` / `Core#install_snapshot` prefix folding,
    `core.cr:567-579, 818-831`) with explicit VC bounds checks so `targetIdx - lastIncludedIndex`
    cannot underflow and no out-of-bounds slice occurs. -/
def compactSnapshot (n : NodeState) (targetIdx : Nat) : Except CrystalExn NodeState :=
  if targetIdx < n.snapshot.lastIncludedIndex then
    .error .argumentError
  else if targetIdx > n.commitIndex then
    .error .argumentError
  else if targetIdx > lastIndex n then
    .error .indexError
  else
    let dropCount := targetIdx - n.snapshot.lastIncludedIndex
    let newSnap : Snapshot := {
      lastIncludedIndex := targetIdx
      lastIncludedTerm  := termAt n targetIdx
      isr               := foldIsr n.snapshot.isr (n.log.take dropCount)
    }
    .ok { n with
      snapshot := newSnap
      log      := n.log.drop dropCount
    }

/-- Record of an election outcome (a leader elected in `term` with its voter quorum). -/
structure LeaderCert where
  term   : Nat
  leader : Nat
  quorum : List Nat
  deriving DecidableEq, Repr

/-- Cluster-level state machine for election safety reasoning. -/
structure ClusterState where
  voters      : List Nat
  votersNodup : voters.Nodup
  voteLedger  : Nat → Nat → Option Nat
  leaders     : List LeaderCert

/-- Invariant tying every `LeaderCert` to distinct voter quorum grants and unique
    per-voter per-term ballots in `voteLedger`. -/
def ClusterInv (c : ClusterState) : Prop :=
  ∀ cert ∈ c.leaders,
    cert.quorum.Nodup ∧
    (∀ v ∈ cert.quorum, v ∈ c.voters) ∧
    cert.quorum.length ≥ quorum c.voters ∧
    (∀ v ∈ cert.quorum, c.voteLedger v cert.term = some cert.leader)

/-- Cast a single vote in `voteLedger` if `voter` has not already voted for a different
    candidate in `term`. Mirrors `Core#handle_vote` (`core.cr:485-489`). -/
def recordVote (c : ClusterState) (voter t cand : Nat) : ClusterState × Bool :=
  match c.voteLedger voter t with
  | none   =>
    let ledger' := fun v tm => if v = voter ∧ tm = t then some cand else c.voteLedger v tm
    ({ c with voteLedger := ledger' }, true)
  | some w =>
    if w = cand then (c, true) else (c, false)

/-- Attempt to elect `cand` in term `t` using a list of granting voters `qs`.
    Enforces `Nodup`, membership in `c.voters`, quorum size, and ledger agreement. -/
def electLeader (c : ClusterState) (t cand : Nat) (qs : List Nat) : ClusterState × Bool :=
  if qs.Nodup &&
     qs.all (fun v => c.voters.contains v) &&
     decide (qs.length ≥ quorum c.voters) &&
     qs.all (fun v => c.voteLedger v t == some cand) then
    ({ c with leaders := { term := t, leader := cand, quorum := qs } :: c.leaders }, true)
  else
    (c, false)

/-! ## Elementary list helpers for quorum intersection (pure Lean 4, no Mathlib) -/

private theorem length_erase_of_mem [DecidableEq α] {x : α} :
    ∀ {l : List α}, x ∈ l → (l.erase x).length + 1 = l.length
  | [], h => by cases h
  | a :: as, h => by
    simp only [List.erase_cons]
    by_cases hxa : x = a
    · subst hxa; simp
    · have hmem : x ∈ as := by
        cases h with
        | head => exact absurd rfl hxa
        | tail _ ht => exact ht
      have hbeq : (a == x) = false := by
        simp [beq_eq_false_iff_ne, Ne.symm hxa]
      simp [hbeq]
      have ih := length_erase_of_mem hmem
      omega

private theorem mem_erase_of_ne [DecidableEq α] {x y : α} (hne : y ≠ x) :
    ∀ {l : List α}, y ∈ l → y ∈ l.erase x
  | [], h => by cases h
  | a :: as, h => by
    simp only [List.erase_cons]
    by_cases hxa : a = x
    · subst hxa
      simp only [beq_self_eq_true, ite_true]
      cases h with
      | head => exact absurd rfl hne
      | tail _ ht => exact ht
    · have hbeq : (a == x) = false := by
        simp [beq_eq_false_iff_ne, hxa]
      simp only [hbeq, Bool.false_eq_true, ite_false]
      cases h with
      | head => exact List.Mem.head _
      | tail _ ht => exact List.Mem.tail _ (mem_erase_of_ne hne ht)

private theorem nodup_subset_length_le [DecidableEq α] :
    ∀ (l₁ l₂ : List α), l₁.Nodup → (∀ x ∈ l₁, x ∈ l₂) → l₁.length ≤ l₂.length
  | [], _, _, _ => Nat.zero_le _
  | a :: as, l₂, hnd, hsub => by
    have ⟨hna, hnd_as⟩ := List.nodup_cons.mp hnd
    have ha_in : a ∈ l₂ := hsub a (List.Mem.head _)
    have hsub_as : ∀ x ∈ as, x ∈ l₂.erase a := by
      intro x hx
      have hx_ne : x ≠ a := fun h => hna (h ▸ hx)
      exact mem_erase_of_ne hx_ne (hsub x (List.Mem.tail _ hx))
    have ih := nodup_subset_length_le as (l₂.erase a) hnd_as hsub_as
    have her := length_erase_of_mem ha_in
    simp only [List.length_cons]
    omega

private theorem nodup_append_of_disjoint {α : Type} :
    ∀ {l₁ l₂ : List α}, l₁.Nodup → l₂.Nodup → (∀ x ∈ l₁, x ∉ l₂) → (l₁ ++ l₂).Nodup
  | [], l₂, _, h2, _ => by simpa using h2
  | a :: as, l₂, h1, h2, hdisj => by
    have ⟨hna, h1'⟩ := List.nodup_cons.mp h1
    rw [List.cons_append, List.nodup_cons]
    constructor
    · intro hmem
      rcases List.mem_append.mp hmem with ha_as | ha_l2
      · exact hna ha_as
      · exact hdisj a (List.Mem.head _) ha_l2
    · exact nodup_append_of_disjoint h1' h2 (fun x hx => hdisj x (List.Mem.tail _ hx))

private theorem list_contains_false_of_not_mem (l : List Nat) (x : Nat) (h : x ∉ l) :
    l.contains x = false := by
  cases hc : l.contains x with
  | false => rfl
  | true  => exact absurd ((List.contains_iff_mem).mp hc) h

/-! ## Theorem Group 1: Election Safety -/

/-- Two quorums drawn from the same voter set always share at least one voter. -/
theorem quorum_intersection
    (voters q1 q2 : List Nat)
    (hnd1 : q1.Nodup)
    (hnd2 : q2.Nodup)
    (hsub1 : ∀ v ∈ q1, v ∈ voters)
    (hsub2 : ∀ v ∈ q2, v ∈ voters)
    (hq1 : q1.length ≥ quorum voters)
    (hq2 : q2.length ≥ quorum voters) :
    ∃ v ∈ q1, v ∈ q2 := by
  by_cases h : ∃ v ∈ q1, v ∈ q2
  · exact h
  · exfalso
    have hdisj : ∀ v ∈ q1, v ∉ q2 := fun v hv1 hv2 => h ⟨v, hv1, hv2⟩
    have hnd_app : (q1 ++ q2).Nodup := nodup_append_of_disjoint hnd1 hnd2 hdisj
    have hsub_app : ∀ v ∈ q1 ++ q2, v ∈ voters := by
      intro v hv
      rcases List.mem_append.mp hv with hv1 | hv2
      · exact hsub1 v hv1
      · exact hsub2 v hv2
    have hle : (q1 ++ q2).length ≤ voters.length :=
      nodup_subset_length_le (q1 ++ q2) voters hnd_app hsub_app
    simp only [List.length_append, quorum] at hle hq1 hq2
    omega

theorem quorum_intersection_nonvacuous :
    ∃ (voters q1 q2 : List Nat),
      q1.Nodup ∧ q2.Nodup ∧
      (∀ v ∈ q1, v ∈ voters) ∧ (∀ v ∈ q2, v ∈ voters) ∧
      q1.length ≥ quorum voters ∧ q2.length ≥ quorum voters := by
  refine ⟨[1, 2, 3], [1, 2], [2, 3], by decide, by decide, ?_, ?_, by decide, by decide⟩
  · intro v hv; simp at hv ⊢; rcases hv with rfl | rfl <;> simp
  · intro v hv; simp at hv ⊢; rcases hv with rfl | rfl <;> simp

/-- Once `handleRequestVote` grants a real vote at term `t` to `c1`, a subsequent
    real vote at the same term `t` can only be granted to `c1` itself. -/
theorem node_votes_at_most_once_per_term
    (v v1 v2 : NodeState) (t c1 c2 idx1 idx2 lt1 lt2 : Nat)
    (tr1 tr2 st1 st2 : Bool)
    (hg1 : handleRequestVote v c1 t idx1 lt1 false tr1 st1 = (v1, true))
    (hg2 : handleRequestVote v1 c2 t idx2 lt2 false tr2 st2 = (v2, true)) :
    c1 = c2 := by
  have hv1 : v1.term = t ∧ v1.votedFor = some c1 := by
    unfold handleRequestVote at hg1
    simp only [Bool.false_eq_true, ↓reduceIte] at hg1
    by_cases hgt : t > v.term
    · rw [if_pos hgt] at hg1
      by_cases hs : (!tr1 && st1) = true
      · rw [if_pos hs] at hg1
        exact absurd (Prod.mk.inj hg1).2 Bool.false_ne_true
      · rw [if_neg hs] at hg1
        by_cases hel : (isLogUpToDate v idx1 lt1 &&
            (inIsr (latestIsr v) c1 || logAhead v idx1 lt1) &&
            v.voters.contains c1) = true
        · rw [if_pos hel] at hg1
          have hst := (Prod.mk.inj hg1).1
          subst hst
          simp [becomeFollower, hgt]
        · rw [if_neg hel] at hg1
          exact absurd (Prod.mk.inj hg1).2 hel
    · rw [if_neg hgt] at hg1
      by_cases hgr : (decide (t == v.term) &&
          (isLogUpToDate v idx1 lt1 &&
            (inIsr (latestIsr v) c1 || logAhead v idx1 lt1) &&
            v.voters.contains c1) &&
          match v.votedFor with | none => true | some w => w == c1) = true
      · rw [if_pos hgr] at hg1
        have hst := (Prod.mk.inj hg1).1
        subst hst
        simp only [Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at hgr
        exact ⟨hgr.1.1.symm, rfl⟩
      · rw [if_neg hgr] at hg1
        exact absurd (Prod.mk.inj hg1).2 hgr
  rcases hv1 with ⟨hv1_term, hv1_vote⟩
  unfold handleRequestVote at hg2
  simp only [Bool.false_eq_true, ↓reduceIte, hv1_term, Nat.lt_irrefl, hv1_vote] at hg2
  by_cases hgr2 : (decide (t == t) &&
      (isLogUpToDate v1 idx2 lt2 &&
        (inIsr (latestIsr v1) c2 || logAhead v1 idx2 lt2) &&
        v1.voters.contains c2) &&
      (c1 == c2)) = true
  · simp only [Bool.and_eq_true, beq_iff_eq] at hgr2
    exact hgr2.2
  · rw [if_neg hgr2] at hg2
    exact absurd (Prod.mk.inj hg2).2 hgr2

theorem node_votes_at_most_once_per_term_nonvacuous :
    ∃ (v v1 v2 : NodeState) (t c1 c2 idx1 idx2 lt1 lt2 : Nat)
      (tr1 tr2 st1 st2 : Bool),
      handleRequestVote v c1 t idx1 lt1 false tr1 st1 = (v1, true) ∧
      handleRequestVote v1 c2 t idx2 lt2 false tr2 st2 = (v2, true) := by
  let v : NodeState := { id := 1, term := 0, voters := [1, 2, 3] }
  let v1 : NodeState := { id := 1, role := .follower, term := 1, votedFor := some 2,
                          voters := [1, 2, 3], votes := [] }
  refine ⟨v, v1, v1, 1, 2, 2, 0, 0, 0, 0, false, false, false, false, ?_, ?_⟩
  · simp [handleRequestVote, becomeFollower, isLogUpToDate, inIsr, latestIsr, foldIsr,
          lastTerm, lastIndex, v, v1]
  · simp [handleRequestVote, isLogUpToDate, inIsr, latestIsr, foldIsr,
          lastTerm, lastIndex, v1]

/-- `recordVote` never overwrites an existing vote in the same term. -/
theorem recordVote_preserves_existing
    (c c' : ClusterState) (voter t cand existing : Nat) (ok : Bool)
    (hrec : recordVote c voter t cand = (c', ok))
    (hex : c.voteLedger voter t = some existing) :
    c'.voteLedger voter t = some existing ∧ (ok = true → cand = existing) := by
  unfold recordVote at hrec
  rw [hex] at hrec
  by_cases h : existing = cand
  · subst h
    simp at hrec
    rcases hrec with ⟨rfl, rfl⟩
    exact ⟨hex, fun _ => rfl⟩
  · simp [h] at hrec
    rcases hrec with ⟨rfl, rfl⟩
    exact ⟨hex, fun htrue => by cases htrue⟩

theorem recordVote_preserves_existing_nonvacuous :
    ∃ (c c' : ClusterState) (voter t cand existing : Nat) (ok : Bool),
      recordVote c voter t cand = (c', ok) ∧ c.voteLedger voter t = some existing := by
  let c : ClusterState := {
    voters := [1, 2, 3]
    votersNodup := by decide
    voteLedger := fun v t => if v = 1 ∧ t = 1 then some 2 else none
    leaders := []
  }
  refine ⟨c, c, 1, 1, 2, 2, true, ?_, ?_⟩ <;> simp [recordVote, c]

/-- `electLeader` preserves `ClusterInv`. -/
theorem electLeader_preserves_inv
    (c c' : ClusterState) (t cand : Nat) (qs : List Nat) (ok : Bool)
    (hinv : ClusterInv c)
    (helec : electLeader c t cand qs = (c', ok)) :
    ClusterInv c' := by
  unfold electLeader at helec
  by_cases hcond : (qs.Nodup &&
      qs.all (fun v => c.voters.contains v) &&
      decide (qs.length ≥ quorum c.voters) &&
      qs.all (fun v => c.voteLedger v t == some cand)) = true
  · rw [if_pos hcond] at helec
    cases helec
    simp only [Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true,
               List.contains_iff_mem, beq_iff_eq] at hcond
    rcases hcond with ⟨⟨⟨hnd, hsub⟩, hq⟩, hled⟩
    intro cert hcert
    rcases List.mem_cons.mp hcert with rfl | hmem
    · exact ⟨hnd, hsub, hq, hled⟩
    · exact hinv cert hmem
  · rw [if_neg hcond] at helec
    cases helec
    exact hinv

theorem electLeader_preserves_inv_nonvacuous :
    ∃ (c c' : ClusterState) (t cand : Nat) (qs : List Nat) (ok : Bool),
      ClusterInv c ∧ electLeader c t cand qs = (c', ok) := by
  let c : ClusterState := {
    voters := [1, 2, 3]
    votersNodup := by decide
    voteLedger := fun v t => if (v = 1 ∨ v = 2) ∧ t = 1 then some 1 else none
    leaders := []
  }
  refine ⟨c, { c with leaders := [{ term := 1, leader := 1, quorum := [1, 2] }] },
          1, 1, [1, 2], true, ?_, ?_⟩
  · intro cert h; cases h
  · simp [electLeader, c, quorum]

/-- **Election Safety**: in any cluster state satisfying `ClusterInv`, at most one
    leader can be elected in any given term `t`. -/
theorem election_safety_at_most_one_leader_per_term
    (c : ClusterState) (cert1 cert2 : LeaderCert)
    (hinv : ClusterInv c)
    (h1 : cert1 ∈ c.leaders)
    (h2 : cert2 ∈ c.leaders)
    (hterm : cert1.term = cert2.term) :
    cert1.leader = cert2.leader := by
  have ⟨hnd1, hsub1, hq1, hv1⟩ := hinv cert1 h1
  have ⟨hnd2, hsub2, hq2, hv2⟩ := hinv cert2 h2
  have ⟨w, hw1, hw2⟩ := quorum_intersection c.voters cert1.quorum cert2.quorum
    hnd1 hnd2 hsub1 hsub2 hq1 hq2
  have hl1 : c.voteLedger w cert1.term = some cert1.leader := hv1 w hw1
  have hl2 : c.voteLedger w cert1.term = some cert2.leader := hterm ▸ hv2 w hw2
  rw [hl1] at hl2
  exact Option.some.inj hl2

theorem election_safety_at_most_one_leader_per_term_nonvacuous :
    ∃ (c : ClusterState) (cert1 cert2 : LeaderCert),
      ClusterInv c ∧ cert1 ∈ c.leaders ∧ cert2 ∈ c.leaders ∧ cert1.term = cert2.term := by
  let cert1 : LeaderCert := { term := 1, leader := 1, quorum := [1, 2] }
  let cert2 : LeaderCert := { term := 1, leader := 1, quorum := [2, 3] }
  let c : ClusterState := {
    voters := [1, 2, 3]
    votersNodup := by decide
    voteLedger := fun _ t => if t = 1 then some 1 else none
    leaders := [cert1, cert2]
  }
  refine ⟨c, cert1, cert2, ?_, by simp [c], by simp [c], rfl⟩
  intro cert hc
  rcases List.mem_cons.mp hc with rfl | hc'
  · refine ⟨by decide, ?_, by decide, by intro v _; simp [c, cert1]⟩
    intro v hv; simp [c, cert1] at hv ⊢; rcases hv with rfl | rfl <;> simp
  · rcases List.mem_cons.mp hc' with rfl | hc''
    · refine ⟨by decide, ?_, by decide, by intro v _; simp [c, cert2]⟩
      intro v hv; simp [c, cert2] at hv ⊢; rcases hv with rfl | rfl <;> simp
    · cases hc''

/-! ## Theorem Group 2: Commit Monotonicity -/

private theorem findCommitIndex_le_max (n : NodeState) :
    ∀ k : Nat, findCommitIndex n k ≤ max n.commitIndex k
  | 0     => by simp [findCommitIndex]
  | k + 1 => by
    unfold findCommitIndex
    by_cases h1 : k + 1 ≤ n.commitIndex
    · rw [if_pos h1]; omega
    · rw [if_neg h1]
      by_cases h2 : termAt n (k + 1) ≠ n.term
      · rw [if_pos h2]; omega
      · rw [if_neg h2]
        by_cases h3 : replicatedCount n (k + 1) ≥ quorum n.voters
        · rw [if_pos h3]; omega
        · rw [if_neg h3]
          have ih := findCommitIndex_le_max n k
          omega

/-- `advanceCommit` never decreases `commitIndex`. -/
theorem advanceCommit_mono (n : NodeState) :
    (advanceCommit n).commitIndex ≥ n.commitIndex := by
  simp only [advanceCommit]
  exact Nat.le_max_left _ _

/-- `advanceCommit` never moves `commitIndex` past `lastIndex`. -/
theorem advanceCommit_le_lastIndex (n : NodeState) (h : n.commitIndex ≤ lastIndex n) :
    (advanceCommit n).commitIndex ≤ lastIndex n := by
  simp only [advanceCommit]
  have hf := findCommitIndex_le_max n (lastIndex n)
  omega

theorem advanceCommit_le_lastIndex_nonvacuous :
    ∃ n : NodeState, n.commitIndex ≤ lastIndex n := by
  refine ⟨{ id := 1, term := 1, log := [{ term := 1 }], commitIndex := 0, voters := [1] }, ?_⟩
  simp [lastIndex]

/-- `advanceCommit` leaves the log and snapshot completely untouched. -/
theorem advanceCommit_preserves_termAt (n : NodeState) (idx : Nat) :
    termAt (advanceCommit n) idx = termAt n idx :=
  rfl

/-- Appending an entry never overwrites any existing entry's term. -/
theorem appendEntry_preserves_termAt
    (n : NodeState) (e : Entry) (idx : Nat) (h : idx ≤ lastIndex n) :
    termAt (appendEntry n e) idx = termAt n idx := by
  unfold termAt appendEntry
  dsimp only
  split
  · rfl
  · rename_i hne
    split
    · rfl
    · rename_i hnotlt
      have hoff : idx - n.snapshot.lastIncludedIndex - 1 < n.log.length := by
        unfold lastIndex at h
        have hne' : idx ≠ n.snapshot.lastIncludedIndex := by simpa using hne
        omega
      rw [List.getElem?_append_left hoff]

theorem appendEntry_preserves_termAt_nonvacuous :
    ∃ (n : NodeState) (idx : Nat), idx ≤ lastIndex n := by
  refine ⟨{ id := 1, term := 1, log := [{ term := 1 }], commitIndex := 1 }, 1, ?_⟩
  simp [lastIndex]

/-- `truncateFrom` never alters the term of any committed entry (`idx ≤ commitIndex`). -/
theorem truncateFrom_preserves_committed
    (n : NodeState) (cutIdx idx : Nat) (h : idx ≤ n.commitIndex) :
    termAt (truncateFrom n cutIdx) idx = termAt n idx := by
  unfold truncateFrom
  by_cases hskip : (cutIdx ≤ n.commitIndex || cutIdx ≤ n.snapshot.lastIncludedIndex) = true
  · rw [if_pos hskip]
  · rw [if_neg hskip]
    simp only [Bool.or_eq_true, decide_eq_true_eq, not_or, Nat.not_le] at hskip
    by_cases hge : cutIdx - n.snapshot.lastIncludedIndex - 1 ≥ n.log.length
    · rw [if_pos hge]
    · rw [if_neg hge]
      unfold termAt
      dsimp only
      split
      · rfl
      · rename_i hne
        split
        · rfl
        · rename_i hnotlt
          have hne' : idx ≠ n.snapshot.lastIncludedIndex := by simpa using hne
          have hlt : idx - n.snapshot.lastIncludedIndex - 1 <
                     cutIdx - n.snapshot.lastIncludedIndex - 1 := by
            omega
          rw [List.getElem?_take_of_lt hlt]

theorem truncateFrom_preserves_committed_nonvacuous :
    ∃ (n : NodeState) (_cutIdx idx : Nat), idx ≤ n.commitIndex := by
  refine ⟨{ id := 1, term := 1, log := [{ term := 1 }, { term := 1 }], commitIndex := 1 }, 2, 1,
          Nat.le_refl 1⟩

/-- `mergeEntry` never overwrites any committed entry (`idx ≤ commitIndex`). -/
theorem mergeEntry_preserves_committed
    (n : NodeState) (writeIdx idx : Nat) (e : Entry)
    (hcomm : n.commitIndex ≤ lastIndex n)
    (hidx : idx ≤ n.commitIndex) :
    termAt (mergeEntry n writeIdx e) idx = termAt n idx := by
  unfold mergeEntry
  by_cases h1 : (writeIdx ≤ n.snapshot.lastIncludedIndex || writeIdx ≤ n.commitIndex) = true
  · rw [if_pos h1]
  · rw [if_neg h1]
    simp only [Bool.or_eq_true, decide_eq_true_eq, not_or, Nat.not_le] at h1
    by_cases h2 : writeIdx ≤ lastIndex n
    · rw [if_pos h2]
      by_cases h3 : (termAt n writeIdx == e.term) = true
      · rw [if_pos h3]
      · rw [if_neg h3]
        have htrunc_last : idx ≤ lastIndex (truncateFrom n writeIdx) := by
          unfold truncateFrom
          have hskip : ¬ ((writeIdx ≤ n.commitIndex ||
                           writeIdx ≤ n.snapshot.lastIncludedIndex) = true) := by
            simp only [Bool.or_eq_true, decide_eq_true_eq, not_or, Nat.not_le]
            exact ⟨h1.2, h1.1⟩
          rw [if_neg hskip]
          by_cases hge : writeIdx - n.snapshot.lastIncludedIndex - 1 ≥ n.log.length
          · rw [if_pos hge]; exact Nat.le_trans hidx hcomm
          · rw [if_neg hge]
            unfold lastIndex
            dsimp only
            rw [List.length_take]
            have hmin : min (writeIdx - n.snapshot.lastIncludedIndex - 1) n.log.length =
                        writeIdx - n.snapshot.lastIncludedIndex - 1 := Nat.min_eq_left (by omega)
            rw [hmin]
            omega
        rw [appendEntry_preserves_termAt (truncateFrom n writeIdx) e idx htrunc_last]
        exact truncateFrom_preserves_committed n writeIdx idx hidx
    · rw [if_neg h2]
      by_cases h4 : (writeIdx == lastIndex n + 1) = true
      · rw [if_pos h4]
        exact appendEntry_preserves_termAt n e idx (Nat.le_trans hidx hcomm)
      · rw [if_neg h4]

theorem mergeEntry_preserves_committed_nonvacuous :
    ∃ (n : NodeState) (_writeIdx idx : Nat),
      n.commitIndex ≤ lastIndex n ∧ idx ≤ n.commitIndex := by
  refine ⟨{ id := 1, term := 1, log := [{ term := 1 }, { term := 1 }], commitIndex := 1 },
          2, 1, by simp [lastIndex], Nat.le_refl 1⟩

/-- `appendEntry`, `truncateFrom`, and `mergeEntry` never decrease `commitIndex`. -/
theorem commit_mono_append (n : NodeState) (e : Entry) :
    (appendEntry n e).commitIndex ≥ n.commitIndex := Nat.le_refl _

theorem commit_mono_truncate (n : NodeState) (cutIdx : Nat) :
    (truncateFrom n cutIdx).commitIndex ≥ n.commitIndex := by
  unfold truncateFrom
  by_cases h1 : (cutIdx ≤ n.commitIndex || cutIdx ≤ n.snapshot.lastIncludedIndex) = true
  · rw [if_pos h1]; exact Nat.le_refl _
  · rw [if_neg h1]
    by_cases h2 : cutIdx - n.snapshot.lastIncludedIndex - 1 ≥ n.log.length
    · rw [if_pos h2]; exact Nat.le_refl _
    · rw [if_neg h2]; exact Nat.le_refl _

theorem commit_mono_merge (n : NodeState) (writeIdx : Nat) (e : Entry) :
    (mergeEntry n writeIdx e).commitIndex ≥ n.commitIndex := by
  unfold mergeEntry
  split
  · exact Nat.le_refl _
  · split
    · split
      · exact Nat.le_refl _
      · exact commit_mono_truncate n writeIdx
    · split <;> exact Nat.le_refl _

/-! ## Theorem Group 3: ISR Promotion Safety -/

/-- `mayCampaign` rejects any node missing from `latestIsr`. -/
theorem mayCampaign_rejects_non_isr
    (n : NodeState) (isr : List Nat)
    (hisr : latestIsr n = some isr)
    (hnot : n.id ∉ isr) :
    mayCampaign n = false := by
  unfold mayCampaign inIsr
  rw [hisr]
  simp only [list_contains_false_of_not_mem isr n.id hnot, Bool.and_false]

theorem mayCampaign_rejects_non_isr_nonvacuous :
    ∃ (n : NodeState) (isr : List Nat), latestIsr n = some isr ∧ n.id ∉ isr := by
  refine ⟨{ id := 3, voters := [1, 2, 3], snapshot := { isr := some [1, 2] } }, [1, 2],
          rfl, by decide⟩

/-- `mayCampaign` rejects any non-voter (learner / removed node). -/
theorem mayCampaign_rejects_non_voter (n : NodeState) (hnot : n.id ∉ n.voters) :
    mayCampaign n = false := by
  unfold mayCampaign
  simp only [list_contains_false_of_not_mem n.voters n.id hnot, Bool.false_and]

theorem mayCampaign_rejects_non_voter_nonvacuous :
    ∃ n : NodeState, n.id ∉ n.voters := by
  refine ⟨{ id := 4, voters := [1, 2, 3] }, by decide⟩

/-- `isLogUpToDate` rejects a candidate with a strictly smaller last log term. -/
theorem isLogUpToDate_blocks_stale_term
    (voter : NodeState) (candLastIdx candLastTerm : Nat)
    (h : candLastTerm < lastTerm voter) :
    isLogUpToDate voter candLastIdx candLastTerm = false := by
  unfold isLogUpToDate
  have h1 : ¬ (candLastTerm > lastTerm voter) := by omega
  have h2 : ¬ (candLastTerm = lastTerm voter) := by omega
  simp [h1, h2]

theorem isLogUpToDate_blocks_stale_term_nonvacuous :
    ∃ (voter : NodeState) (_candLastIdx candLastTerm : Nat),
      candLastTerm < lastTerm voter := by
  refine ⟨{ id := 1, log := [{ term := 2 }] }, 10, 1, by simp [lastTerm]⟩

/-- `isLogUpToDate` rejects a candidate in the same last term with a shorter log. -/
theorem isLogUpToDate_blocks_stale_index
    (voter : NodeState) (candLastIdx candLastTerm : Nat)
    (ht : candLastTerm = lastTerm voter)
    (hi : candLastIdx < lastIndex voter) :
    isLogUpToDate voter candLastIdx candLastTerm = false := by
  unfold isLogUpToDate
  subst ht
  have h1 : ¬ (lastTerm voter > lastTerm voter) := by omega
  have h2 : ¬ (candLastIdx ≥ lastIndex voter) := by omega
  simp [h1, h2]

theorem isLogUpToDate_blocks_stale_index_nonvacuous :
    ∃ (voter : NodeState) (candLastIdx candLastTerm : Nat),
      candLastTerm = lastTerm voter ∧ candLastIdx < lastIndex voter := by
  refine ⟨{ id := 1, log := [{ term := 2 }, { term := 2 }] }, 1, 2, by simp [lastTerm],
          by simp [lastIndex]⟩

/-- `handleRequestVote` never grants a vote (or pre-vote) when `isLogUpToDate` is false. -/
theorem handleRequestVote_rejects_stale_log
    (voter : NodeState) (candId candTerm candLastIdx candLastTerm : Nat)
    (preVote transfer sticky : Bool)
    (hstale : isLogUpToDate voter candLastIdx candLastTerm = false) :
    (handleRequestVote voter candId candTerm candLastIdx candLastTerm preVote transfer sticky).2 =
      false := by
  unfold handleRequestVote
  simp only [hstale, Bool.false_and]
  split
  · simp
  · split
    · split <;> simp
    · simp

theorem handleRequestVote_rejects_stale_log_nonvacuous :
    ∃ (voter : NodeState) (candLastIdx candLastTerm : Nat),
      isLogUpToDate voter candLastIdx candLastTerm = false := by
  refine ⟨{ id := 1, log := [{ term := 2 }] }, 0, 1, by decide⟩

/-- `handleRequestVote` rejects a candidate outside `voter`'s `latestIsr` when its log
    is not strictly ahead of the voter's log. -/
theorem handleRequestVote_rejects_non_isr_non_ahead
    (voter : NodeState) (candId candTerm candLastIdx candLastTerm : Nat)
    (preVote transfer sticky : Bool) (isr : List Nat)
    (hisr : latestIsr voter = some isr)
    (hnot : candId ∉ isr)
    (hna : logAhead voter candLastIdx candLastTerm = false) :
    (handleRequestVote voter candId candTerm candLastIdx candLastTerm preVote transfer sticky).2 =
      false := by
  unfold handleRequestVote
  have hc : inIsr (latestIsr voter) candId = false := by
    unfold inIsr
    rw [hisr]
    exact list_contains_false_of_not_mem isr candId hnot
  simp only [hc, hna, Bool.or_self, Bool.and_false, Bool.false_and]
  split
  · simp
  · split
    · split <;> simp
    · simp

theorem handleRequestVote_rejects_non_isr_non_ahead_nonvacuous :
    ∃ (voter : NodeState) (candId candLastIdx candLastTerm : Nat) (isr : List Nat),
      latestIsr voter = some isr ∧ candId ∉ isr ∧
      logAhead voter candLastIdx candLastTerm = false := by
  refine ⟨{ id := 1, snapshot := { isr := some [1, 2] }, log := [{ term := 2 }] },
          3, 1, 2, [1, 2], rfl, by decide, by decide⟩

/-- **ISR Promotion Safety**: a candidate outside `latestIsr` with a stale log cannot
    start a campaign (`mayCampaign = false`), AND even if it sends `RequestVote`
    directly, no voter whose log is strictly more up-to-date grants it a vote. -/
theorem non_isr_stale_candidate_cannot_win_election
    (cand : NodeState) (isr : List Nat)
    (voters : List NodeState)
    (hcandIsr : latestIsr cand = some isr)
    (hnotInIsr : cand.id ∉ isr)
    (hstale : ∀ v ∈ voters, isLogUpToDate v (lastIndex cand) (lastTerm cand) = false) :
    mayCampaign cand = false ∧
    ∀ v ∈ voters, ∀ t : Nat, ∀ preVote transfer sticky : Bool,
      (handleRequestVote v cand.id t (lastIndex cand) (lastTerm cand) preVote transfer sticky).2 =
        false := by
  constructor
  · exact mayCampaign_rejects_non_isr cand isr hcandIsr hnotInIsr
  · intro v hv t preVote transfer sticky
    exact handleRequestVote_rejects_stale_log v cand.id t (lastIndex cand) (lastTerm cand)
      preVote transfer sticky (hstale v hv)

theorem non_isr_stale_candidate_cannot_win_election_nonvacuous :
    ∃ (cand : NodeState) (isr : List Nat) (voters : List NodeState),
      latestIsr cand = some isr ∧ cand.id ∉ isr ∧
      (∀ v ∈ voters, isLogUpToDate v (lastIndex cand) (lastTerm cand) = false) := by
  let cand : NodeState := { id := 3, voters := [1, 2, 3],
                            snapshot := { isr := some [1, 2] },
                            log := [{ term := 1 }] }
  let v1 : NodeState := { id := 1, voters := [1, 2, 3],
                          snapshot := { isr := some [1, 2] },
                          log := [{ term := 1 }, { term := 2 }] }
  let v2 : NodeState := { id := 2, voters := [1, 2, 3],
                          snapshot := { isr := some [1, 2] },
                          log := [{ term := 1 }, { term := 2 }] }
  refine ⟨cand, [1, 2], [v1, v2], rfl, by decide, ?_⟩
  intro v hv
  rcases List.mem_cons.mp hv with rfl | hv'
  · decide
  · rcases List.mem_cons.mp hv' with rfl | hv''
    · decide
    · cases hv''

/-! ## Theorem Group 4: Snapshot Compaction VC Safety -/

/-- Exact precondition characterization: `compactSnapshot` succeeds iff
    `snapshot.lastIncludedIndex ≤ targetIdx ≤ commitIndex` and `targetIdx ≤ lastIndex`. -/
theorem compactSnapshot_ok_iff_valid_bounds (n : NodeState) (targetIdx : Nat) :
    (∃ n', compactSnapshot n targetIdx = .ok n') ↔
      n.snapshot.lastIncludedIndex ≤ targetIdx ∧
      targetIdx ≤ n.commitIndex ∧
      targetIdx ≤ lastIndex n := by
  unfold compactSnapshot
  constructor
  · intro ⟨n', hok⟩
    by_cases h1 : targetIdx < n.snapshot.lastIncludedIndex
    · rw [if_pos h1] at hok; cases hok
    · rw [if_neg h1] at hok
      by_cases h2 : targetIdx > n.commitIndex
      · rw [if_pos h2] at hok; cases hok
      · rw [if_neg h2] at hok
        by_cases h3 : targetIdx > lastIndex n
        · rw [if_pos h3] at hok; cases hok
        · omega
  · intro ⟨h1, h2, h3⟩
    have hn1 : ¬ (targetIdx < n.snapshot.lastIncludedIndex) := by omega
    have hn2 : ¬ (targetIdx > n.commitIndex) := by omega
    have hn3 : ¬ (targetIdx > lastIndex n) := by omega
    rw [if_neg hn1, if_neg hn2, if_neg hn3]
    exact ⟨_, rfl⟩

/-- `compactSnapshot` rejects indices strictly below `snapshot.lastIncludedIndex`
    without panicking or underflowing. -/
theorem compactSnapshot_rejects_below_snapshot
    (n : NodeState) (targetIdx : Nat)
    (h : targetIdx < n.snapshot.lastIncludedIndex) :
    compactSnapshot n targetIdx = .error .argumentError := by
  unfold compactSnapshot
  rw [if_pos h]

theorem compactSnapshot_rejects_below_snapshot_nonvacuous :
    ∃ (n : NodeState) (targetIdx : Nat), targetIdx < n.snapshot.lastIncludedIndex := by
  refine ⟨{ id := 1, snapshot := { lastIncludedIndex := 5 }, commitIndex := 5 }, 3, by dsimp; omega⟩

/-- On success, `compactSnapshot` preserves index ordering, exact non-underflowing
    `dropCount`, `lastIndex`, and `commitIndex`. -/
theorem compactSnapshot_preserves_index_bounds
    (n n' : NodeState) (targetIdx : Nat)
    (hok : compactSnapshot n targetIdx = .ok n') :
    targetIdx ≥ n.snapshot.lastIncludedIndex ∧
    n'.snapshot.lastIncludedIndex = targetIdx ∧
    n'.snapshot.lastIncludedIndex ≤ n'.commitIndex ∧
    n'.commitIndex = n.commitIndex ∧
    (targetIdx - n.snapshot.lastIncludedIndex) + n.snapshot.lastIncludedIndex = targetIdx ∧
    targetIdx - n.snapshot.lastIncludedIndex ≤ n.log.length ∧
    lastIndex n' = lastIndex n := by
  unfold compactSnapshot at hok
  by_cases h1 : targetIdx < n.snapshot.lastIncludedIndex
  · rw [if_pos h1] at hok; cases hok
  · rw [if_neg h1] at hok
    by_cases h2 : targetIdx > n.commitIndex
    · rw [if_pos h2] at hok; cases hok
    · rw [if_neg h2] at hok
      by_cases h3 : targetIdx > lastIndex n
      · rw [if_pos h3] at hok; cases hok
      · rw [if_neg h3] at hok
        cases hok
        have hdrop : targetIdx - n.snapshot.lastIncludedIndex ≤ n.log.length := by
          unfold lastIndex at h3; omega
        refine ⟨by omega, rfl, by dsimp only; omega, rfl, by omega, hdrop, ?_⟩
        simp only [lastIndex, List.length_drop]
        omega

theorem compactSnapshot_preserves_index_bounds_nonvacuous :
    ∃ (n n' : NodeState) (targetIdx : Nat), compactSnapshot n targetIdx = .ok n' := by
  let n : NodeState := {
    id := 1, term := 2,
    snapshot := { lastIncludedIndex := 1, lastIncludedTerm := 1, isr := some [1, 2] },
    log := [{ term := 1, isr := some [1, 2, 3] }, { term := 2 }],
    commitIndex := 2
  }
  refine ⟨n, { n with
    snapshot := { lastIncludedIndex := 2, lastIncludedTerm := 1, isr := some [1, 2, 3] }
    log := [{ term := 2 }]
  }, 2, rfl⟩

/-- `compactSnapshot` preserves `termAt` for every index `≥ targetIdx`. -/
theorem compactSnapshot_preserves_termAt
    (n n' : NodeState) (targetIdx idx : Nat)
    (hok : compactSnapshot n targetIdx = .ok n')
    (hidx : idx ≥ targetIdx) :
    termAt n' idx = termAt n idx := by
  unfold compactSnapshot at hok
  by_cases h1 : targetIdx < n.snapshot.lastIncludedIndex
  · rw [if_pos h1] at hok; cases hok
  · rw [if_neg h1] at hok
    by_cases h2 : targetIdx > n.commitIndex
    · rw [if_pos h2] at hok; cases hok
    · rw [if_neg h2] at hok
      by_cases h3 : targetIdx > lastIndex n
      · rw [if_pos h3] at hok; cases hok
      · rw [if_neg h3] at hok
        cases hok
        unfold termAt
        dsimp only
        by_cases heq : idx = targetIdx
        · subst heq; simp [termAt]
        · have hbeq : (idx == targetIdx) = false := by simp [beq_eq_false_iff_ne, heq]
          have hbeq0 : (idx == n.snapshot.lastIncludedIndex) = false := by
            simp [beq_eq_false_iff_ne]; omega
          have hlt : ¬ (idx < targetIdx) := by omega
          have hlt0 : ¬ (idx < n.snapshot.lastIncludedIndex) := by omega
          simp only [hbeq, hlt, hbeq0, hlt0, Bool.false_eq_true, ↓reduceIte]
          rw [List.getElem?_drop]
          have hoff : targetIdx - n.snapshot.lastIncludedIndex + (idx - targetIdx - 1) =
                      idx - n.snapshot.lastIncludedIndex - 1 := by omega
          rw [hoff]

theorem compactSnapshot_preserves_termAt_nonvacuous :
    ∃ (n n' : NodeState) (targetIdx idx : Nat),
      compactSnapshot n targetIdx = .ok n' ∧ idx ≥ targetIdx := by
  let n : NodeState := {
    id := 1, term := 2,
    snapshot := { lastIncludedIndex := 1, lastIncludedTerm := 1 },
    log := [{ term := 1 }, { term := 2 }],
    commitIndex := 2
  }
  refine ⟨n, { n with snapshot := { lastIncludedIndex := 2, lastIncludedTerm := 1 },
                      log := [{ term := 2 }] }, 2, 3, rfl, by omega⟩

private theorem foldIsr_append (init : Option (List Nat)) (xs ys : List Entry) :
    foldIsr init (xs ++ ys) = foldIsr (foldIsr init xs) ys := by
  simp [foldIsr, List.foldl_append]

/-- `compactSnapshot` preserves `latestIsr` identically. -/
theorem compactSnapshot_preserves_latestIsr
    (n n' : NodeState) (targetIdx : Nat)
    (hok : compactSnapshot n targetIdx = .ok n') :
    latestIsr n' = latestIsr n := by
  unfold compactSnapshot at hok
  by_cases h1 : targetIdx < n.snapshot.lastIncludedIndex
  · rw [if_pos h1] at hok; cases hok
  · rw [if_neg h1] at hok
    by_cases h2 : targetIdx > n.commitIndex
    · rw [if_pos h2] at hok; cases hok
    · rw [if_neg h2] at hok
      by_cases h3 : targetIdx > lastIndex n
      · rw [if_pos h3] at hok; cases hok
      · rw [if_neg h3] at hok
        cases hok
        unfold latestIsr
        dsimp only
        rw [← foldIsr_append, List.take_append_drop]

theorem compactSnapshot_preserves_latestIsr_nonvacuous :
    ∃ (n n' : NodeState) (targetIdx : Nat), compactSnapshot n targetIdx = .ok n' :=
  compactSnapshot_preserves_index_bounds_nonvacuous

/-! ## Baseline Bug Witness (`wave23-hunter` #1) & Clamped Fix

Models `src/lavinmq/clustering/raft/core.cr:593-617` (`handle_append_response`):
- On `success = true`, `core.cr:603-607` accepts an unclamped `msg.match_index`
  (even `> last_index` or `Int64::MAX`), setting `progress.match_index = msg.match_index`,
  calling `advance_commit`, and computing `msg.match_index + 1` (checked `Int64` addition).
- On `msg.match_index = last_index + 10`, `progress.match_index` exceeds `last_index` and
  `advance_commit` prematurely commits an entry that was never sent to the follower.
- On `msg.match_index = Int64::MAX`, `msg.match_index + 1` raises `OverflowError`.
-/

/-- Unclamped `handle_append_response` mirroring `core.cr:593-607`. -/
def handleAppendResponseBuggy
    (n : NodeState) (fromId msgTerm : Nat) (success : Bool)
    (msgMatchIndex : Nat) : NodeState :=
  if n.role ≠ .leader || msgTerm ≠ n.term then
    n
  else if success then
    let newMatch := max (n.matchIndex fromId) msgMatchIndex
    let n1 := { n with
      matchIndex := fun p => if p = fromId then newMatch else n.matchIndex p
      nextIndex  := fun p => if p = fromId then max (n.nextIndex p) (msgMatchIndex + 1)
                             else n.nextIndex p
    }
    advanceCommit n1
  else
    n

/-- Unclamped `Int64` `next_index = msg.match_index + 1` calculation (`core.cr:607, 614`). -/
def computeNextIndexBuggy (msgMatchIndex : BitVec 64) : Except CrystalExn (BitVec 64) :=
  addSignedChecked msgMatchIndex 1

/-- Clamped `Int64` `next_index` calculation guarding against `Int64::MAX` overflow
    and clamping `match_index ≤ last_index`. -/
def computeNextIndexFixed (msgMatchIndex : BitVec 64) (lastIdx : BitVec 64) :
    Except CrystalExn (BitVec 64) :=
  let clamped := if msgMatchIndex.toInt < 0 then 0 else min msgMatchIndex.toInt lastIdx.toInt
  if clamped ≥ signedMax 64 then
    .ok (BitVec.ofInt 64 (signedMax 64))
  else
    addSignedChecked (BitVec.ofInt 64 clamped) 1

/-- Clamped `handle_append_response`: clamps `msgMatchIndex` to both `lastIndex n`
    and `maxSent` (the highest index actually transmitted to `fromId`), preventing
    `matchIndex > lastIndex` and premature commits of unsent entries. -/
def handleAppendResponseFixed
    (n : NodeState) (fromId msgTerm : Nat) (success : Bool)
    (msgMatchIndex maxSent : Nat) : NodeState :=
  if n.role ≠ .leader || msgTerm ≠ n.term then
    n
  else if success then
    let clamped := min msgMatchIndex (min (lastIndex n) maxSent)
    let newMatch := max (n.matchIndex fromId) clamped
    let n1 := { n with
      matchIndex := fun p => if p = fromId then newMatch else n.matchIndex p
      nextIndex  := fun p => if p = fromId then max (n.nextIndex p) (clamped + 1)
                             else n.nextIndex p
    }
    advanceCommit n1
  else
    n

/-- Exact 2-node leader state matching the `wave23-hunter` #1 reproducer:
    `lastIndex = 5`, `commitIndex = 4`, follower `2` has `matchIndex = 4` and has
    only been sent entries through `4` (`maxSent = 4`). -/
def bugWitnessLeader : NodeState := {
  id          := 1
  role        := .leader
  term        := 1
  snapshot    := { lastIncludedIndex := 4, lastIncludedTerm := 1, isr := some [1, 2] }
  log         := [{ term := 1 }]
  commitIndex := 4
  voters      := [1, 2]
  matchIndex  := fun _ => 4
  nextIndex   := fun _ => 5
}

/-- **Baseline Bug Witness 1a**: bogus `match_index = 15` (`last_index + 10`) pushes
    `progress.match_index(2)` past `last_index = 5`. -/
theorem buggy_match_index_exceeds_last_index :
    let n' := handleAppendResponseBuggy bugWitnessLeader 2 1 true 15
    n'.matchIndex 2 = 15 ∧ n'.matchIndex 2 > lastIndex n' := by
  decide +revert

/-- **Baseline Bug Witness 1b**: bogus `match_index = 15` prematurely advances
    `commitIndex` from `4` to `5` even though entry `5` was never sent to follower `2`. -/
theorem buggy_premature_commit_on_unsent_entry :
    let n' := handleAppendResponseBuggy bugWitnessLeader 2 1 true 15
    bugWitnessLeader.commitIndex = 4 ∧ n'.commitIndex = 5 := by
  decide +revert

/-- **Baseline Bug Witness 1c**: `msg.match_index = Int64::MAX` raises `OverflowError`
    in `core.cr:607` (`msg.match_index + 1`). -/
theorem buggy_int64_max_overflow :
    computeNextIndexBuggy (BitVec.ofInt 64 (signedMax 64)) = .error .overflowError := by
  simp [computeNextIndexBuggy, addSignedChecked, checkedSigned, signedMax, signedMin]

/-- **Fix Witness 1a/1b**: on the exact same bogus input (`msg_match_index = 15`,
    `maxSent = 4`), `handleAppendResponseFixed` clamps `matchIndex 2` to `4` and
    leaves `commitIndex` at `4`. -/
theorem fixed_prevents_bogus_match_and_premature_commit :
    let n' := handleAppendResponseFixed bugWitnessLeader 2 1 true 15 4
    n'.matchIndex 2 = 4 ∧ n'.matchIndex 2 ≤ lastIndex n' ∧ n'.commitIndex = 4 := by
  decide +revert

/-- **Fix Witness 1c**: `computeNextIndexFixed` never raises `OverflowError` on `Int64::MAX`. -/
theorem fixed_prevents_int64_max_overflow :
    computeNextIndexFixed (BitVec.ofInt 64 (signedMax 64)) (BitVec.ofInt 64 5) =
      .ok (BitVec.ofInt 64 6) := by
  simp [computeNextIndexFixed, addSignedChecked, checkedSigned, signedMax, signedMin, Int.bmod,
        Int.min_def]

/-- General invariant: `handleAppendResponseFixed` preserves `∀ p, matchIndex p ≤ lastIndex n`
    and `commitIndex ≤ lastIndex n`. -/
theorem handleAppendResponseFixed_preserves_bounds
    (n : NodeState) (fromId msgTerm : Nat) (success : Bool)
    (msgMatchIndex maxSent : Nat)
    (hmatch : ∀ p, n.matchIndex p ≤ lastIndex n)
    (hcomm : n.commitIndex ≤ lastIndex n) :
    let n' := handleAppendResponseFixed n fromId msgTerm success msgMatchIndex maxSent
    (∀ p, n'.matchIndex p ≤ lastIndex n') ∧ n'.commitIndex ≤ lastIndex n' := by
  unfold handleAppendResponseFixed
  dsimp only
  split
  · exact ⟨hmatch, hcomm⟩
  · split
    · constructor
      · intro p
        simp only [advanceCommit, lastIndex]
        by_cases hp : p = fromId
        · subst hp
          simp only [ite_true]
          have hm := hmatch p
          unfold lastIndex at hm
          omega
        · simp only [hp, ite_false]
          exact hmatch p
      · exact advanceCommit_le_lastIndex _ hcomm
    · exact ⟨hmatch, hcomm⟩

theorem handleAppendResponseFixed_preserves_bounds_nonvacuous :
    ∃ n : NodeState, (∀ p, n.matchIndex p ≤ lastIndex n) ∧ n.commitIndex ≤ lastIndex n := by
  refine ⟨bugWitnessLeader, ?_, by decide⟩
  intro _; simp [bugWitnessLeader, lastIndex]

/-- General overflow-freedom theorem for `computeNextIndexFixed`:
    for all `msgMatchIndex : BitVec 64` and `lastIdx : BitVec 64` with `0 ≤ lastIdx.toInt`,
    `computeNextIndexFixed` always returns `.ok _`. -/
theorem computeNextIndexFixed_never_overflows
    (msgMatchIndex lastIdx : BitVec 64)
    (hlast : 0 ≤ lastIdx.toInt) :
    ∃ r, computeNextIndexFixed msgMatchIndex lastIdx = .ok r := by
  unfold computeNextIndexFixed
  dsimp only
  let clamped := if msgMatchIndex.toInt < 0 then 0 else min msgMatchIndex.toInt lastIdx.toInt
  have hcl_nonneg : 0 ≤ clamped := by
    dsimp [clamped]
    split <;> omega
  have hcl_le : clamped ≤ signedMax 64 := by
    have hmax : lastIdx.toInt < 2 ^ 63 := by
      unfold BitVec.toInt
      have := lastIdx.isLt
      split <;> omega
    dsimp [clamped, signedMax]
    split <;> omega
  by_cases hge : clamped ≥ signedMax 64
  · rw [if_pos hge]
    exact ⟨_, rfl⟩
  · rw [if_neg hge]
    unfold addSignedChecked checkedSigned
    have hbv : (BitVec.ofInt 64 clamped).toInt = clamped := by
      rw [BitVec.toInt_ofInt]
      have hlo : 0 ≤ clamped := hcl_nonneg
      have hhi : clamped < 2 ^ 63 := by dsimp [signedMax] at hcl_le hge; omega
      unfold Int.bmod
      dsimp only
      have hmod : clamped % (2 ^ 64 : Nat) = clamped :=
        Int.emod_eq_of_lt hlo (by omega)
      rw [hmod]
      split <;> omega
    rw [hbv]
    have hno_ovf : ¬ (clamped + 1 < signedMin 64 || clamped + 1 > signedMax 64) := by
      dsimp [signedMin, signedMax] at *
      simp only [Bool.or_eq_true, decide_eq_true_eq, not_or]
      constructor <;> omega
    rw [if_neg hno_ovf]
    exact ⟨_, rfl⟩

theorem computeNextIndexFixed_never_overflows_nonvacuous :
    ∃ lastIdx : BitVec 64, 0 ≤ lastIdx.toInt :=
  ⟨BitVec.ofInt 64 5, by decide⟩

end CrystalVerifier.LavinMQ.Raft
