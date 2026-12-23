import CrystalPrelude

namespace CrystalStorage

/-! ## Crash Hoare Logic Storage Monad

Separates volatile OS page-cache state (`volatileDisk`) from durable on-disk
state (`durableDisk`). Supports:
- `pwrite`: writes to `volatileDisk` only (leaving `durableDisk` unchanged).
- `fdatasync` / `msync`: commits `volatileDisk` into `durableDisk`.
- `crash`: drops `volatileDisk` back to `durableDisk`.
- `recover`: transforms `durableDisk` into a clean, synced image.

`CrashTriple Pre prog Post CrashCond` captures both normal termination (`EvalOk`)
and mid-execution power-loss crashes (`EvalCrash`) at any primitive boundary. -/

/-- Dual-layer disk state separating volatile OS page cache from durable storage. -/
structure DiskState where
  volatileDisk : List UInt8
  durableDisk  : List UInt8
  deriving Repr, DecidableEq

/-- Dropping volatile page cache on power loss restores `volatileDisk := durableDisk`. -/
def crashState (d : DiskState) : DiskState :=
  { volatileDisk := d.durableDisk, durableDisk := d.durableDisk }

/-- Update a single byte at offset `i`, zero-padding any gap past the end of `disk`. -/
def setByteAt : List UInt8 → Nat → UInt8 → List UInt8
  | [],      0,     b => [b]
  | [],      i + 1, b => 0 :: setByteAt [] i b
  | _ :: xs, 0,     b => b :: xs
  | x :: xs, i + 1, b => x :: setByteAt xs i b

/-- Write `data` starting at byte offset `off` into `disk`. -/
def writeBytesAt : List UInt8 → Nat → List UInt8 → List UInt8
  | disk, _,   []      => disk
  | disk, off, b :: bs => writeBytesAt (setByteAt disk off b) (off + 1) bs

theorem setByteAt_append_singleton (xs : List UInt8) (b : UInt8) :
    setByteAt xs xs.length b = xs ++ [b] := by
  induction xs with
  | nil => rfl
  | cons x xs ih =>
    simp [setByteAt, ih]

theorem writeBytesAt_append (xs bs : List UInt8) :
    writeBytesAt xs xs.length bs = xs ++ bs := by
  induction bs generalizing xs with
  | nil => simp [writeBytesAt]
  | cons b bs ih =>
    have hstep : setByteAt xs xs.length b = xs ++ [b] := setByteAt_append_singleton xs b
    have hlen : (xs ++ [b]).length = xs.length + 1 := by simp
    have h := ih (xs ++ [b])
    rw [hlen] at h
    dsimp only [writeBytesAt]
    rw [hstep, h]
    simp [List.append_assoc]

theorem setByteAt_length_ge (xs : List UInt8) (i : Nat) (b : UInt8) :
    xs.length ≤ (setByteAt xs i b).length := by
  induction xs generalizing i with
  | nil =>
    exact Nat.zero_le _
  | cons x xs ih =>
    cases i with
    | zero => simp [setByteAt]
    | succ i =>
      simp [setByteAt]
      exact ih i

theorem writeBytesAt_length_ge (xs : List UInt8) (off : Nat) (bs : List UInt8) :
    xs.length ≤ (writeBytesAt xs off bs).length := by
  induction bs generalizing xs off with
  | nil => exact Nat.le_refl _
  | cons b bs ih =>
    exact Nat.le_trans (setByteAt_length_ge xs off b) (ih (setByteAt xs off b) (off + 1))

/-- Deep-embedded Crash Hoare Logic storage program. -/
inductive DiskProg : Type → Type 1 where
  | pure        {α : Type} (a : α) : DiskProg α
  | getVolatile : DiskProg (List UInt8)
  | getDurable  : DiskProg (List UInt8)
  | pwrite      (offset : Nat) (data : List UInt8) : DiskProg Unit
  | fdatasync   : DiskProg Unit
  | msync       : DiskProg Unit
  | crash       : DiskProg Unit
  | recover     (f : List UInt8 → List UInt8) : DiskProg Unit
  | seq         {α β : Type} (p : DiskProg α) (q : α → DiskProg β) : DiskProg β

/-- Normal execution semantics `EvalOk prog d a d'`. -/
def EvalOk : {α : Type} → DiskProg α → DiskState → α → DiskState → Prop
  | _, .pure a,           d, v, d' => v = a ∧ d' = d
  | _, .getVolatile,      d, v, d' => v = d.volatileDisk ∧ d' = d
  | _, .getDurable,       d, v, d' => v = d.durableDisk ∧ d' = d
  | _, .pwrite off data,  d, _, d' => d' = { d with volatileDisk := writeBytesAt d.volatileDisk off data }
  | _, .fdatasync,        d, _, d' => d' = { volatileDisk := d.volatileDisk, durableDisk := d.volatileDisk }
  | _, .msync,            d, _, d' => d' = { volatileDisk := d.volatileDisk, durableDisk := d.volatileDisk }
  | _, .crash,            d, _, d' => d' = crashState d
  | _, .recover f,        d, _, d' => d' = { volatileDisk := f d.durableDisk, durableDisk := f d.durableDisk }
  | _, .seq p q,          d, b, d' => ∃ a dMid, EvalOk p d a dMid ∧ EvalOk (q a) dMid b d'

/-- Crash execution semantics `EvalCrash prog d d'`: captures power loss occurring
    before or after any primitive step inside `prog`. -/
def EvalCrash : {α : Type} → DiskProg α → DiskState → DiskState → Prop
  | _, .pure _,          d, d' => d' = crashState d
  | _, .getVolatile,     d, d' => d' = crashState d
  | _, .getDurable,      d, d' => d' = crashState d
  | _, .pwrite _ _,      d, d' => d' = crashState d
  | _, .fdatasync,       d, d' => d' = crashState d ∨
                                  d' = { volatileDisk := d.volatileDisk, durableDisk := d.volatileDisk }
  | _, .msync,           d, d' => d' = crashState d ∨
                                  d' = { volatileDisk := d.volatileDisk, durableDisk := d.volatileDisk }
  | _, .crash,           d, d' => d' = crashState d
  | _, .recover f,       d, d' => d' = crashState d ∨
                                  d' = { volatileDisk := f d.durableDisk, durableDisk := f d.durableDisk }
  | _, .seq p q,         d, d' => EvalCrash p d d' ∨
                                  ∃ a dMid, EvalOk p d a dMid ∧ EvalCrash (q a) dMid d'

/-- Crash Hoare triple:
    - Under `Pre d`, normal execution ending at `(a, d')` satisfies `Post a d'`.
    - Under `Pre d`, any crash execution ending at `d'` satisfies `CrashCond d'`. -/
def CrashTriple {α : Type}
    (Pre : DiskState → Prop)
    (prog : DiskProg α)
    (Post : α → DiskState → Prop)
    (CrashCond : DiskState → Prop) : Prop :=
  (∀ d a d', Pre d → EvalOk prog d a d' → Post a d') ∧
  (∀ d d', Pre d → EvalCrash prog d d' → CrashCond d')

/-- Every crash state has identical volatile and durable disks. -/
theorem crashState_synced (d : DiskState) :
    (crashState d).volatileDisk = (crashState d).durableDisk := rfl

/-- Crashing is idempotent: `crashState (crashState d) = crashState d`. -/
theorem crashState_idempotent (d : DiskState) :
    crashState (crashState d) = crashState d := rfl

/-- Every `EvalCrash` outcome leaves the disk in a synced state (`volatileDisk = durableDisk`). -/
theorem evalCrash_always_synced {α : Type} {prog : DiskProg α} {d d' : DiskState}
    (hCrash : EvalCrash prog d d') :
    d'.volatileDisk = d'.durableDisk := by
  induction prog generalizing d d' with
  | pure => subst hCrash; rfl
  | getVolatile => subst hCrash; rfl
  | getDurable => subst hCrash; rfl
  | pwrite => subst hCrash; rfl
  | fdatasync => rcases hCrash with rfl | rfl <;> rfl
  | msync => rcases hCrash with rfl | rfl <;> rfl
  | crash => subst hCrash; rfl
  | recover => rcases hCrash with rfl | rfl <;> rfl
  | seq _ _ ihp ihq =>
    rcases hCrash with hP | ⟨a, dMid, _, hQ⟩
    · exact ihp hP
    · exact ihq a hQ

theorem evalCrash_always_synced_nonvacuous :
    ∃ (d d' : DiskState), EvalCrash .fdatasync d d' :=
  ⟨⟨[1], []⟩, ⟨[1], [1]⟩, Or.inr rfl⟩

/-- Sequential composition rule for Crash Hoare Logic. -/
theorem crash_triple_seq {α β : Type}
    (Pre : DiskState → Prop)
    (p : DiskProg α)
    (q : α → DiskProg β)
    (Mid : α → DiskState → Prop)
    (Post : β → DiskState → Prop)
    (CrashCond : DiskState → Prop)
    (hp : CrashTriple Pre p Mid CrashCond)
    (hq : ∀ a, CrashTriple (Mid a) (q a) Post CrashCond) :
    CrashTriple Pre (.seq p q) Post CrashCond := by
  refine ⟨?_, ?_⟩
  · intro d b d' hPre hEval
    rcases hEval with ⟨a, dMid, hEvP, hEvQ⟩
    have hMid := hp.1 d a dMid hPre hEvP
    exact (hq a).1 dMid b d' hMid hEvQ
  · intro d d' hPre hCrash
    rcases hCrash with hCrashP | ⟨a, dMid, hEvP, hCrashQ⟩
    · exact hp.2 d d' hPre hCrashP
    · have hMid := hp.1 d a dMid hPre hEvP
      exact (hq a).2 dMid d' hMid hCrashQ

theorem crash_triple_seq_nonvacuous :
    ∃ (Pre : DiskState → Prop) (p : DiskProg Unit) (q : Unit → DiskProg Unit)
      (Mid Post : Unit → DiskState → Prop) (CrashCond : DiskState → Prop),
      CrashTriple Pre p Mid CrashCond ∧ (∀ a, CrashTriple (Mid a) (q a) Post CrashCond) := by
  refine ⟨fun d => d.volatileDisk = [0xAA], .fdatasync, fun _ => .crash,
    fun _ d => d.volatileDisk = [0xAA] ∧ d.durableDisk = [0xAA],
    fun _ d => d.volatileDisk = [0xAA] ∧ d.durableDisk = [0xAA],
    fun d => d.volatileDisk = d.durableDisk, ?_, ?_⟩
  · refine ⟨?_, fun _ _ _ hCr => evalCrash_always_synced hCr⟩
    intro d _ d' hPre hEv
    dsimp only [EvalOk] at hEv
    subst hEv
    exact ⟨hPre, hPre⟩
  · intro _
    refine ⟨?_, fun _ _ _ hCr => evalCrash_always_synced hCr⟩
    intro d _ d' hMid hEv
    dsimp only [EvalOk] at hEv
    subst hEv
    exact ⟨hMid.2, hMid.2⟩

/-- Rule of consequence for `CrashTriple`. -/
theorem crash_triple_conseq {α : Type}
    {Pre Pre' : DiskState → Prop}
    {prog : DiskProg α}
    {Post Post' : α → DiskState → Prop}
    {CrashCond CrashCond' : DiskState → Prop}
    (hPre : ∀ d, Pre' d → Pre d)
    (hPost : ∀ a d, Post a d → Post' a d)
    (hCrash : ∀ d, CrashCond d → CrashCond' d)
    (hT : CrashTriple Pre prog Post CrashCond) :
    CrashTriple Pre' prog Post' CrashCond' :=
  ⟨fun d a d' hP hEv => hPost a d' (hT.1 d a d' (hPre d hP) hEv),
   fun d d' hP hCr => hCrash d' (hT.2 d d' (hPre d hP) hCr)⟩

theorem crash_triple_conseq_nonvacuous :
    ∃ (Pre Pre' : DiskState → Prop) (prog : DiskProg Unit)
      (Post Post' : Unit → DiskState → Prop) (CrashCond CrashCond' : DiskState → Prop),
      (∀ d, Pre' d → Pre d) ∧
      (∀ a d, Post a d → Post' a d) ∧
      (∀ d, CrashCond d → CrashCond' d) ∧
      CrashTriple Pre prog Post CrashCond := by
  refine ⟨fun _ => True, fun d => d.durableDisk = [], .pure (),
    fun _ _ => True, fun _ _ => True,
    fun d => d.volatileDisk = d.durableDisk, fun _ => True,
    fun _ _ => trivial, fun _ _ _ => trivial, fun _ _ => trivial, ?_⟩
  exact ⟨fun _ _ _ _ _ => trivial, fun _ _ _ hCr => evalCrash_always_synced hCr⟩

/-- `pwrite` updates `volatileDisk` only; `durableDisk` is preserved on both normal
    termination and crashes. -/
theorem pwrite_volatile_only (offset : Nat) (data : List UInt8) (oldDurable : List UInt8) :
    CrashTriple
      (fun d => d.durableDisk = oldDurable)
      (.pwrite offset data)
      (fun _ d' => d'.durableDisk = oldDurable)
      (fun d' => d'.volatileDisk = oldDurable ∧ d'.durableDisk = oldDurable) := by
  refine ⟨?_, ?_⟩
  · intro d _ d' hPre hEv
    dsimp only [EvalOk] at hEv
    subst hEv
    exact hPre
  · intro d d' hPre hCr
    dsimp only [EvalCrash] at hCr
    subst hCr
    exact ⟨hPre, hPre⟩

/-- Exact postcondition for `pwrite`. -/
theorem pwrite_exact (offset : Nat) (data : List UInt8) (oldVol oldDurable : List UInt8) :
    CrashTriple
      (fun d => d.volatileDisk = oldVol ∧ d.durableDisk = oldDurable)
      (.pwrite offset data)
      (fun _ d' => d'.volatileDisk = writeBytesAt oldVol offset data ∧ d'.durableDisk = oldDurable)
      (fun d' => d'.volatileDisk = oldDurable ∧ d'.durableDisk = oldDurable) := by
  refine ⟨?_, ?_⟩
  · intro d _ d' hPre hEv
    dsimp only [EvalOk] at hEv
    subst hEv
    exact ⟨by rw [hPre.1], hPre.2⟩
  · intro d d' hPre hCr
    dsimp only [EvalCrash] at hCr
    subst hCr
    exact ⟨hPre.2, hPre.2⟩

/-- `fdatasync` commits `volatileDisk` into `durableDisk`; a crash during `fdatasync`
    yields either the previous durable image or the newly committed image (atomic wrt sync). -/
theorem fdatasync_makes_durable (target oldDurable : List UInt8) :
    CrashTriple
      (fun d => d.volatileDisk = target ∧ d.durableDisk = oldDurable)
      .fdatasync
      (fun _ d' => d'.volatileDisk = target ∧ d'.durableDisk = target)
      (fun d' => d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = oldDurable ∨ d'.durableDisk = target)) := by
  refine ⟨?_, ?_⟩
  · intro d _ d' hPre hEv
    dsimp only [EvalOk] at hEv
    subst hEv
    exact ⟨hPre.1, hPre.1⟩
  · intro d d' hPre hCr
    dsimp only [EvalCrash] at hCr
    rcases hCr with rfl | rfl
    · exact ⟨rfl, Or.inl hPre.2⟩
    · exact ⟨rfl, Or.inr hPre.1⟩

/-- `msync` has the same durability specification as `fdatasync`. -/
theorem msync_makes_durable (target oldDurable : List UInt8) :
    CrashTriple
      (fun d => d.volatileDisk = target ∧ d.durableDisk = oldDurable)
      .msync
      (fun _ d' => d'.volatileDisk = target ∧ d'.durableDisk = target)
      (fun d' => d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = oldDurable ∨ d'.durableDisk = target)) := by
  refine ⟨?_, ?_⟩
  · intro d _ d' hPre hEv
    dsimp only [EvalOk] at hEv
    subst hEv
    exact ⟨hPre.1, hPre.1⟩
  · intro d d' hPre hCr
    dsimp only [EvalCrash] at hCr
    rcases hCr with rfl | rfl
    · exact ⟨rfl, Or.inl hPre.2⟩
    · exact ⟨rfl, Or.inr hPre.1⟩

/-- Dropping volatile page cache via `crash` immediately after `fdatasync` preserves
    the synced image in both `volatileDisk` and `durableDisk`. -/
theorem crash_after_fdatasync_preserves_data (target : List UInt8) :
    CrashTriple
      (fun d => d.volatileDisk = target)
      (.seq .fdatasync (fun _ => .crash))
      (fun _ d' => d'.volatileDisk = target ∧ d'.durableDisk = target)
      (fun d' => d'.volatileDisk = d'.durableDisk) := by
  refine crash_triple_seq
    (Pre := fun d => d.volatileDisk = target)
    (p := .fdatasync)
    (q := fun _ => .crash)
    (Mid := fun _ d => d.volatileDisk = target ∧ d.durableDisk = target)
    (Post := fun _ d' => d'.volatileDisk = target ∧ d'.durableDisk = target)
    (CrashCond := fun d' => d'.volatileDisk = d'.durableDisk)
    ?_ ?_
  · refine ⟨?_, fun _ _ _ hCr => evalCrash_always_synced hCr⟩
    intro d _ d' hPre hEv
    dsimp only [EvalOk] at hEv
    subst hEv
    exact ⟨hPre, hPre⟩
  · intro _
    refine ⟨?_, fun _ _ _ hCr => evalCrash_always_synced hCr⟩
    intro d _ d' hMid hEv
    dsimp only [EvalOk] at hEv
    subst hEv
    exact ⟨hMid.2, hMid.2⟩

/-- Stronger crash-after-`fdatasync` guarantee: when `oldDurable` is known, even a crash
    during `fdatasync` itself can only produce `oldDurable` or `target`. -/
theorem crash_after_fdatasync_atomic_data (target oldDurable : List UInt8) :
    CrashTriple
      (fun d => d.volatileDisk = target ∧ d.durableDisk = oldDurable)
      (.seq .fdatasync (fun _ => .crash))
      (fun _ d' => d'.volatileDisk = target ∧ d'.durableDisk = target)
      (fun d' => d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = oldDurable ∨ d'.durableDisk = target)) := by
  refine crash_triple_seq
    (Pre := fun d => d.volatileDisk = target ∧ d.durableDisk = oldDurable)
    (p := .fdatasync)
    (q := fun _ => .crash)
    (Mid := fun _ d => d.volatileDisk = target ∧ d.durableDisk = target)
    (Post := fun _ d' => d'.volatileDisk = target ∧ d'.durableDisk = target)
    (CrashCond := fun d' => d'.volatileDisk = d'.durableDisk ∧
      (d'.durableDisk = oldDurable ∨ d'.durableDisk = target))
    (fdatasync_makes_durable target oldDurable) ?_
  intro _
  refine ⟨?_, ?_⟩
  · intro d _ d' hMid hEv
    dsimp only [EvalOk] at hEv
    subst hEv
    exact ⟨hMid.2, hMid.2⟩
  · intro d d' hMid hCr
    dsimp only [EvalCrash] at hCr
    subst hCr
    exact ⟨rfl, Or.inr hMid.2⟩

/-- Unsynced `pwrite` followed by `crash` discards the uncommitted write and restores `oldDurable`. -/
theorem crash_after_unsynced_pwrite_discards_write
    (offset : Nat) (data oldDurable : List UInt8) :
    CrashTriple
      (fun d => d.durableDisk = oldDurable)
      (.seq (.pwrite offset data) (fun _ => .crash))
      (fun _ d' => d'.volatileDisk = oldDurable ∧ d'.durableDisk = oldDurable)
      (fun d' => d'.volatileDisk = oldDurable ∧ d'.durableDisk = oldDurable) := by
  refine crash_triple_seq
    (Pre := fun d => d.durableDisk = oldDurable)
    (p := .pwrite offset data)
    (q := fun _ => .crash)
    (Mid := fun _ d => d.durableDisk = oldDurable)
    (Post := fun _ d' => d'.volatileDisk = oldDurable ∧ d'.durableDisk = oldDurable)
    (CrashCond := fun d' => d'.volatileDisk = oldDurable ∧ d'.durableDisk = oldDurable)
    (pwrite_volatile_only offset data oldDurable) ?_
  intro _
  refine ⟨?_, ?_⟩
  · intro d _ d' hMid hEv
    dsimp only [EvalOk] at hEv
    subst hEv
    exact ⟨hMid, hMid⟩
  · intro d d' hMid hCr
    dsimp only [EvalCrash] at hCr
    subst hCr
    exact ⟨hMid, hMid⟩

/-- `pwrite` followed by `fdatasync` and a subsequent unsynced `pwrite` + `crash` preserves
    the exact synced prefix and drops only the unsynced tail. -/
theorem synced_pwrite_survives_later_unsynced_crash
    (syncedData unsyncedData : List UInt8) :
    CrashTriple
      (fun d => d.volatileDisk = [] ∧ d.durableDisk = [])
      (.seq (.pwrite 0 syncedData) fun _ =>
        .seq .fdatasync fun _ =>
          .seq (.pwrite syncedData.length unsyncedData) fun _ =>
            .crash)
      (fun _ d' => d'.volatileDisk = syncedData ∧ d'.durableDisk = syncedData)
      (fun d' => d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = [] ∨ d'.durableDisk = syncedData)) := by
  refine crash_triple_seq
    (Pre := fun d => d.volatileDisk = [] ∧ d.durableDisk = [])
    (p := .pwrite 0 syncedData)
    (q := fun _ => .seq .fdatasync fun _ =>
      .seq (.pwrite syncedData.length unsyncedData) fun _ => .crash)
    (Mid := fun _ d => d.volatileDisk = syncedData ∧ d.durableDisk = [])
    (Post := fun _ d' => d'.volatileDisk = syncedData ∧ d'.durableDisk = syncedData)
    (CrashCond := fun d' => d'.volatileDisk = d'.durableDisk ∧
      (d'.durableDisk = [] ∨ d'.durableDisk = syncedData))
    ?_ ?_
  · refine ⟨?_, ?_⟩
    · intro d _ d' hPre hEv
      dsimp only [EvalOk] at hEv
      subst hEv
      have hwr : writeBytesAt [] 0 syncedData = syncedData := by
        simpa using writeBytesAt_append [] syncedData
      exact ⟨by rw [hPre.1, hwr], hPre.2⟩
    · intro d d' hPre hCr
      dsimp only [EvalCrash] at hCr
      subst hCr
      exact ⟨rfl, Or.inl hPre.2⟩
  · intro _
    refine crash_triple_seq
      (Pre := fun d => d.volatileDisk = syncedData ∧ d.durableDisk = [])
      (p := .fdatasync)
      (q := fun _ => .seq (.pwrite syncedData.length unsyncedData) fun _ => .crash)
      (Mid := fun _ d => d.volatileDisk = syncedData ∧ d.durableDisk = syncedData)
      (Post := fun _ d' => d'.volatileDisk = syncedData ∧ d'.durableDisk = syncedData)
      (CrashCond := fun d' => d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = [] ∨ d'.durableDisk = syncedData))
      (fdatasync_makes_durable syncedData []) ?_
    intro _
    refine crash_triple_seq
      (Pre := fun d => d.volatileDisk = syncedData ∧ d.durableDisk = syncedData)
      (p := .pwrite syncedData.length unsyncedData)
      (q := fun _ => .crash)
      (Mid := fun _ d => d.durableDisk = syncedData)
      (Post := fun _ d' => d'.volatileDisk = syncedData ∧ d'.durableDisk = syncedData)
      (CrashCond := fun d' => d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = [] ∨ d'.durableDisk = syncedData))
      ?_ ?_
    · refine ⟨?_, ?_⟩
      · intro d _ d' hMid hEv
        dsimp only [EvalOk] at hEv
        subst hEv
        exact hMid.2
      · intro d d' hMid hCr
        dsimp only [EvalCrash] at hCr
        subst hCr
        exact ⟨rfl, Or.inr hMid.2⟩
    · intro _
      refine ⟨?_, ?_⟩
      · intro d _ d' hDur hEv
        dsimp only [EvalOk] at hEv
        subst hEv
        exact ⟨hDur, hDur⟩
      · intro d d' hDur hCr
        dsimp only [EvalCrash] at hCr
        subst hCr
        exact ⟨rfl, Or.inr hDur⟩

end CrystalStorage
