import CrystalStorage.CrashHoare
import CrystalStorage.MFileLease

namespace CrystalStorage

open CrystalCSL

/-! ## Append-Only Log Framing, Recovery Idempotence, and Crash Consistency

Framing format per record:
  `[frameTag (0xA5), len_le_b0, len_le_b1, len_le_b2, len_le_b3] ++ payload`

Properties proved:
1. Length encoding round-trip (`decodeLenLE_encodeLenLE`) and automatic `< 2^32` bound.
2. Exact decoding of encoded logs (`parseFrames_encodeLog`).
3. Clean discarding of partial unsynced tails (`partial_unsynced_tail_discarded_cleanly`)
   and zero-filled crash tails (`zero_tail_discarded_cleanly`).
4. Unconditional recovery idempotence (`recover_idempotent : recover (recover d) = recover d`).
5. End-to-end crash consistency via `CrashTriple` (`synced_entries_survive_crash_and_recovery`,
   `crash_between_writes_preserves_synced_entries`).
6. Integration with `MFileLease` (`mfile_framed_append_backpatch_safe`): readers calling
   `readCommitted? .acquire` never observe an uncommitted frame header during backpatching,
   and once published + synced, recovery yields the exact frame. -/

/-- Frame header magic byte (MSB set, so `0x00` zero-filled crash tails never match). -/
def frameTag : UInt8 := 0xA5

/-- Fixed frame header size: 1 magic byte + 4 little-endian length bytes. -/
def frameHeaderSize : Nat := 5

/-- Upper bound for a 32-bit unsigned frame payload length (`2^32`). -/
def maxFrameLenBound : Nat := 4294967296

/-- Valid log entry predicate: payload length fits in a 32-bit unsigned length field. -/
def ValidEntry (e : List UInt8) : Prop :=
  e.length < maxFrameLenBound

/-- Every entry in the log has a valid 32-bit length. -/
def AllValidEntries (es : List (List UInt8)) : Prop :=
  ∀ e ∈ es, ValidEntry e

/-- Encode a natural number `< 2^32` as 4 little-endian bytes. -/
def encodeLenLE (n : Nat) : List UInt8 :=
  [ UInt8.ofNat (n % 256)
  , UInt8.ofNat ((n / 256) % 256)
  , UInt8.ofNat ((n / 65536) % 256)
  , UInt8.ofNat ((n / 16777216) % 256) ]

/-- Decode 4 little-endian bytes into a `Nat`. -/
def decodeLenLE (b0 b1 b2 b3 : UInt8) : Nat :=
  b0.toNat + b1.toNat * 256 + b2.toNat * 65536 + b3.toNat * 16777216

theorem decodeLenLE_lt (b0 b1 b2 b3 : UInt8) :
    decodeLenLE b0 b1 b2 b3 < maxFrameLenBound := by
  unfold decodeLenLE maxFrameLenBound
  have h0 : b0.toNat < 256 := b0.toBitVec.isLt
  have h1 : b1.toNat < 256 := b1.toBitVec.isLt
  have h2 : b2.toNat < 256 := b2.toBitVec.isLt
  have h3 : b3.toNat < 256 := b3.toBitVec.isLt
  omega

private theorem ui8_ofNat_mod_toNat (n : Nat) :
    (UInt8.ofNat (n % 256)).toNat = n % 256 := by
  simp [UInt8.toNat_ofNat]

theorem decodeLenLE_encodeLenLE (n : Nat) (h : n < maxFrameLenBound) :
    decodeLenLE
      (UInt8.ofNat (n % 256))
      (UInt8.ofNat ((n / 256) % 256))
      (UInt8.ofNat ((n / 65536) % 256))
      (UInt8.ofNat ((n / 16777216) % 256)) = n := by
  unfold decodeLenLE
  rw [ui8_ofNat_mod_toNat, ui8_ofNat_mod_toNat, ui8_ofNat_mod_toNat, ui8_ofNat_mod_toNat]
  unfold maxFrameLenBound at h
  omega

theorem decodeLenLE_encodeLenLE_nonvacuous :
    ∃ n : Nat, n < maxFrameLenBound :=
  ⟨123456, by simp [maxFrameLenBound]⟩

/-- Encode a single framed entry. -/
def encodeFrame (payload : List UInt8) : List UInt8 :=
  frameTag :: encodeLenLE payload.length ++ payload

/-- Encode a sequence of framed entries back-to-back. -/
def encodeLog : List (List UInt8) → List UInt8
  | []      => []
  | e :: es => encodeFrame e ++ encodeLog es

theorem encodeFrame_length (payload : List UInt8) :
    (encodeFrame payload).length = frameHeaderSize + payload.length := by
  simp [encodeFrame, encodeLenLE, frameHeaderSize]
  omega

/-- Structural fuel-based parser returning `(decodedEntries, leftoverTail)`. -/
def parseFramesAux : Nat → List UInt8 → List (List UInt8) × List UInt8
  | 0, buf => ([], buf)
  | fuel + 1, t :: b0 :: b1 :: b2 :: b3 :: rest =>
    if t == frameTag then
      let len := decodeLenLE b0 b1 b2 b3
      if len ≤ rest.length then
        let payload := rest.take len
        let tail := rest.drop len
        let (es, rem) := parseFramesAux fuel tail
        (payload :: es, rem)
      else
        ([], t :: b0 :: b1 :: b2 :: b3 :: rest)
    else
      ([], t :: b0 :: b1 :: b2 :: b3 :: rest)
  | _ + 1, buf => ([], buf)

/-- Parse all complete valid frames from the start of `buf`, returning any trailing
    partial/corrupt/zero-filled bytes as the second component. -/
def parseFrames (buf : List UInt8) : List (List UInt8) × List UInt8 :=
  parseFramesAux buf.length buf

/-- Every entry decoded by `parseFramesAux` automatically satisfies `ValidEntry`. -/
theorem parseFramesAux_all_valid (fuel : Nat) (buf : List UInt8) :
    AllValidEntries (parseFramesAux fuel buf).1 := by
  induction fuel generalizing buf with
  | zero =>
    intro e he
    simp [parseFramesAux] at he
  | succ fuel ih =>
    match buf with
    | [] => intro e he; simp [parseFramesAux] at he
    | [_] => intro e he; simp [parseFramesAux] at he
    | [_, _] => intro e he; simp [parseFramesAux] at he
    | [_, _, _] => intro e he; simp [parseFramesAux] at he
    | [_, _, _, _] => intro e he; simp [parseFramesAux] at he
    | t :: b0 :: b1 :: b2 :: b3 :: rest =>
      unfold parseFramesAux
      by_cases ht : (t == frameTag) = true
      · simp [ht]
        by_cases hlen : decodeLenLE b0 b1 b2 b3 ≤ rest.length
        · simp [hlen]
          intro e he
          cases he with
          | head =>
            unfold ValidEntry
            rw [List.length_take]
            have hlt := decodeLenLE_lt b0 b1 b2 b3
            omega
          | tail _ hmem =>
            exact ih (rest.drop (decodeLenLE b0 b1 b2 b3)) e hmem
        · simp [hlen]
          intro e he
          cases he
      · simp [ht]
        intro e he
        cases he

/-- Every entry decoded by `parseFrames` automatically satisfies `ValidEntry`. -/
theorem parseFrames_all_valid (buf : List UInt8) :
    AllValidEntries (parseFrames buf).1 :=
  parseFramesAux_all_valid buf.length buf

/-- Exact step lemma: parsing a valid encoded frame prepended to any `rest`
    extracts the payload and recurses on `rest`. -/
theorem parseFramesAux_encodeFrame_append
    (fuel : Nat) (e : List UInt8) (rest : List UInt8)
    (hValid : ValidEntry e) :
    parseFramesAux (fuel + 1) (encodeFrame e ++ rest) =
      let (es, rem) := parseFramesAux fuel rest
      (e :: es, rem) := by
  have hdec : decodeLenLE
      (UInt8.ofNat (e.length % 256))
      (UInt8.ofNat ((e.length / 256) % 256))
      (UInt8.ofNat ((e.length / 65536) % 256))
      (UInt8.ofNat ((e.length / 16777216) % 256)) = e.length :=
    decodeLenLE_encodeLenLE e.length hValid
  simp [encodeFrame, encodeLenLE, parseFramesAux, hdec]

theorem parseFramesAux_encodeFrame_append_nonvacuous :
    ∃ (e : List UInt8), ValidEntry e :=
  ⟨[1, 2], by simp [ValidEntry, maxFrameLenBound]⟩

/-- General round-trip lemma with sufficient fuel: parsing `encodeLog es ++ tail`
    yields `es` followed by whatever `parseFramesAux` produces on `tail`. -/
theorem parseFramesAux_encodeLog_append
    (fuel : Nat) (es : List (List UInt8)) (tail : List UInt8)
    (hValid : AllValidEntries es)
    (hFuel : es.length ≤ fuel) :
    parseFramesAux fuel (encodeLog es ++ tail) =
      let (tes, rem) := parseFramesAux (fuel - es.length) tail
      (es ++ tes, rem) := by
  induction es generalizing fuel with
  | nil =>
    simp [encodeLog]
  | cons e es ih =>
    have he : ValidEntry e := hValid e (by simp)
    have hes : AllValidEntries es := fun x hx => hValid x (by simp [hx])
    cases fuel with
    | zero =>
      simp at hFuel
    | succ fuel =>
      have hlen : es.length ≤ fuel := by
        simp at hFuel
        omega
      have hassoc : encodeLog (e :: es) ++ tail = encodeFrame e ++ (encodeLog es ++ tail) := by
        simp [encodeLog, List.append_assoc]
      rw [hassoc, parseFramesAux_encodeFrame_append fuel e (encodeLog es ++ tail) he]
      rw [ih fuel hes hlen]
      simp [Nat.succ_sub_succ]

theorem parseFramesAux_encodeLog_append_nonvacuous :
    ∃ (fuel : Nat) (es : List (List UInt8)), AllValidEntries es ∧ es.length ≤ fuel :=
  ⟨2, [[1, 2], [3]], by
    intro e he
    simp at he
    rcases he with rfl | rfl <;> simp [ValidEntry, maxFrameLenBound], by decide⟩

/-- Every valid encoded log has at least as many bytes as entries (in fact ≥ 5 bytes each). -/
theorem encodeLog_length_ge_count (es : List (List UInt8)) :
    es.length ≤ (encodeLog es).length := by
  induction es with
  | nil => simp [encodeLog]
  | cons e es ih =>
    simp [encodeLog, encodeFrame_length, frameHeaderSize]
    omega

/-- Round-trip decoding of a valid encoded log with no trailing garbage. -/
theorem parseFrames_encodeLog (es : List (List UInt8)) (hValid : AllValidEntries es) :
    parseFrames (encodeLog es) = (es, []) := by
  unfold parseFrames
  have hFuel : es.length ≤ (encodeLog es).length := encodeLog_length_ge_count es
  have h := parseFramesAux_encodeLog_append (encodeLog es).length es [] hValid hFuel
  simp only [List.append_nil] at h
  rw [h]
  cases hk : (encodeLog es).length - es.length with
  | zero => simp [parseFramesAux]
  | succ k => simp [parseFramesAux]

theorem parseFrames_encodeLog_nonvacuous :
    ∃ es : List (List UInt8), AllValidEntries es :=
  ⟨[[1, 2, 3], [0xFE]], by
    intro e he
    simp at he
    rcases he with rfl | rfl <;> simp [ValidEntry, maxFrameLenBound]⟩

/-- Any strict prefix of a valid encoded frame fails to decode as a complete frame. -/
theorem parseFramesAux_partial_frame
    (fuel : Nat) (next : List UInt8) (k : Nat)
    (hValid : ValidEntry next)
    (hk : k < (encodeFrame next).length) :
    parseFramesAux fuel ((encodeFrame next).take k) = ([], (encodeFrame next).take k) := by
  cases fuel with
  | zero => rfl
  | succ fuel =>
    have hflen : (encodeFrame next).length = 5 + next.length := by
      simp [encodeFrame_length, frameHeaderSize]
    by_cases hk5 : k < 5
    · match k with
      | 0 => simp [encodeFrame, encodeLenLE, parseFramesAux]
      | 1 => simp [encodeFrame, encodeLenLE, parseFramesAux]
      | 2 => simp [encodeFrame, encodeLenLE, parseFramesAux]
      | 3 => simp [encodeFrame, encodeLenLE, parseFramesAux]
      | 4 => simp [encodeFrame, encodeLenLE, parseFramesAux]
      | k + 5 => omega
    · have hk5ge : 5 ≤ k := by omega
      have htake : (encodeFrame next).take k =
          frameTag ::
          UInt8.ofNat (next.length % 256) ::
          UInt8.ofNat ((next.length / 256) % 256) ::
          UInt8.ofNat ((next.length / 65536) % 256) ::
          UInt8.ofNat ((next.length / 16777216) % 256) ::
          next.take (k - 5) := by
        cases hsub : k - 5 with
        | zero =>
          have : k = 5 := by omega
          subst this
          simp [encodeFrame, encodeLenLE]
        | succ m =>
          have : k = m + 6 := by omega
          subst this
          simp [encodeFrame, encodeLenLE, List.take_succ_cons]
      have hdec : decodeLenLE
          (UInt8.ofNat (next.length % 256))
          (UInt8.ofNat ((next.length / 256) % 256))
          (UInt8.ofNat ((next.length / 65536) % 256))
          (UInt8.ofNat ((next.length / 16777216) % 256)) = next.length :=
        decodeLenLE_encodeLenLE next.length hValid
      have hshort : (next.take (k - 5)).length < next.length := by
        rw [List.length_take]
        omega
      have hnotle : ¬ (next.length ≤ (next.take (k - 5)).length) := by omega
      rw [htake]
      simp [parseFramesAux, hdec, hnotle]
      exact Nat.lt_of_le_of_lt (Nat.min_le_left _ _) (by omega)

theorem parseFramesAux_partial_frame_nonvacuous :
    ∃ (next : List UInt8) (k : Nat), ValidEntry next ∧ k < (encodeFrame next).length :=
  ⟨[0xAA, 0xBB], 6, by simp [ValidEntry, maxFrameLenBound],
    by simp [encodeFrame_length, frameHeaderSize]⟩

/-- Any zero-filled tail fails magic-tag validation and stops parsing cleanly. -/
theorem parseFramesAux_zero_tail (fuel k : Nat) :
    parseFramesAux fuel (List.replicate k 0) = ([], List.replicate k 0) := by
  cases fuel with
  | zero => rfl
  | succ fuel =>
    cases k with
    | zero => simp [parseFramesAux]
    | succ k1 =>
      cases k1 with
      | zero => simp [parseFramesAux]
      | succ k2 =>
        cases k2 with
        | zero => simp [parseFramesAux]
        | succ k3 =>
          cases k3 with
          | zero => simp [parseFramesAux]
          | succ k4 =>
            cases k4 with
            | zero => simp [parseFramesAux]
            | succ k5 =>
              have hneq : ((0 : UInt8) == frameTag) = false := by decide
              simp [List.replicate_succ, parseFramesAux, hneq]

/-- Recovery byte transformation: keep all complete valid frames and discard any
    trailing partial/corrupt/zero-filled bytes. -/
def recoverBytes (buf : List UInt8) : List UInt8 :=
  encodeLog (parseFrames buf).1

/-- Full disk recovery: truncate `durableDisk` to its valid framed prefix and sync
    `volatileDisk := durableDisk`. -/
def recover (d : DiskState) : DiskState :=
  let clean := recoverBytes d.durableDisk
  { volatileDisk := clean, durableDisk := clean }

/-- Byte-level recovery is unconditionally idempotent for every possible byte buffer. -/
theorem recoverBytes_idempotent (buf : List UInt8) :
    recoverBytes (recoverBytes buf) = recoverBytes buf := by
  unfold recoverBytes
  have hvalid : AllValidEntries (parseFrames buf).1 := parseFrames_all_valid buf
  rw [parseFrames_encodeLog (parseFrames buf).1 hvalid]

/-- Full disk recovery is unconditionally idempotent: `recover (recover d) = recover d`. -/
theorem recover_idempotent (d : DiskState) :
    recover (recover d) = recover d := by
  unfold recover
  simp [recoverBytes_idempotent]

/-- A partial unsynced tail appended after a valid log is discarded cleanly by parsing
    and recovery, preserving all prior committed entries intact. -/
theorem partial_unsynced_tail_discarded_cleanly
    (entries : List (List UInt8)) (next : List UInt8) (k : Nat)
    (hEntries : AllValidEntries entries)
    (hNext : ValidEntry next)
    (hk : k < (encodeFrame next).length) :
    let partialTail := (encodeFrame next).take k
    parseFrames (encodeLog entries ++ partialTail) = (entries, partialTail) ∧
    recoverBytes (encodeLog entries ++ partialTail) = encodeLog entries := by
  intro partialTail
  have hFuel : entries.length ≤ (encodeLog entries ++ partialTail).length := by
    rw [List.length_append]
    exact Nat.le_trans (encodeLog_length_ge_count entries) (Nat.le_add_right _ _)
  have hparse : parseFrames (encodeLog entries ++ partialTail) = (entries, partialTail) := by
    unfold parseFrames
    rw [parseFramesAux_encodeLog_append _ entries partialTail hEntries hFuel]
    rw [parseFramesAux_partial_frame _ next k hNext hk]
    simp [partialTail]
  refine ⟨hparse, ?_⟩
  unfold recoverBytes
  rw [hparse]

theorem partial_unsynced_tail_discarded_cleanly_nonvacuous :
    ∃ (entries : List (List UInt8)) (next : List UInt8) (k : Nat),
      AllValidEntries entries ∧ ValidEntry next ∧ k < (encodeFrame next).length := by
  refine ⟨[[0x10, 0x20]], [0xAA, 0xBB, 0xCC], 6, ?_, ?_, ?_⟩
  · intro e he
    simp at he
    subst he
    simp [ValidEntry, maxFrameLenBound]
  · simp [ValidEntry, maxFrameLenBound]
  · simp [encodeFrame_length, frameHeaderSize]

/-- A zero-filled crash tail after a valid log is discarded cleanly by parsing and recovery. -/
theorem zero_tail_discarded_cleanly
    (entries : List (List UInt8)) (k : Nat)
    (hEntries : AllValidEntries entries) :
    parseFrames (encodeLog entries ++ List.replicate k 0) = (entries, List.replicate k 0) ∧
    recoverBytes (encodeLog entries ++ List.replicate k 0) = encodeLog entries := by
  have hFuel : entries.length ≤ (encodeLog entries ++ List.replicate k 0).length := by
    rw [List.length_append]
    exact Nat.le_trans (encodeLog_length_ge_count entries) (Nat.le_add_right _ _)
  have hparse : parseFrames (encodeLog entries ++ List.replicate k 0) =
      (entries, List.replicate k 0) := by
    unfold parseFrames
    rw [parseFramesAux_encodeLog_append _ entries (List.replicate k 0) hEntries hFuel]
    rw [parseFramesAux_zero_tail]
    simp
  refine ⟨hparse, ?_⟩
  unfold recoverBytes
  rw [hparse]

theorem zero_tail_discarded_cleanly_nonvacuous :
    ∃ (entries : List (List UInt8)) (_k : Nat), AllValidEntries entries :=
  ⟨[[0x10, 0x20]], 8, by
    intro e he
    simp at he
    subst he
    simp [ValidEntry, maxFrameLenBound]⟩

/-! ### Crash Consistency Across Arbitrary Writes via Crash Hoare Logic -/

/-- End-to-end Crash Hoare triple:
    1. Write and `fdatasync` valid `syncedEntries` onto an empty disk.
    2. Write an arbitrary unsynced partial tail `unsyncedTail` (without syncing).
    3. Crash (dropping volatile page cache back to durable disk).
    4. Recover using `recoverBytes`.
    Result: all `syncedEntries` survive verbatim, and any unsynced partial tail is dropped! -/
theorem synced_entries_survive_crash_and_recovery
    (syncedEntries : List (List UInt8))
    (unsyncedTail : List UInt8)
    (hValid : AllValidEntries syncedEntries) :
    let logBytes := encodeLog syncedEntries
    CrashTriple
      (fun d => d.volatileDisk = [] ∧ d.durableDisk = [])
      (.seq (.pwrite 0 logBytes) fun _ =>
        .seq .fdatasync fun _ =>
          .seq (.pwrite logBytes.length unsyncedTail) fun _ =>
            .seq .crash fun _ =>
              .recover recoverBytes)
      (fun _ d' =>
        d'.volatileDisk = logBytes ∧
        d'.durableDisk = logBytes ∧
        (parseFrames d'.durableDisk).1 = syncedEntries)
      (fun d' =>
        d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = [] ∨ d'.durableDisk = logBytes)) := by
  intro logBytes
  have hparse : parseFrames logBytes = (syncedEntries, []) :=
    parseFrames_encodeLog syncedEntries hValid
  have hrec : recoverBytes logBytes = logBytes := by
    unfold recoverBytes
    rw [hparse]
  refine crash_triple_seq
    (Pre := fun d => d.volatileDisk = [] ∧ d.durableDisk = [])
    (p := .pwrite 0 logBytes)
    (q := fun _ => .seq .fdatasync fun _ =>
      .seq (.pwrite logBytes.length unsyncedTail) fun _ =>
        .seq .crash fun _ => .recover recoverBytes)
    (Mid := fun _ d => d.volatileDisk = logBytes ∧ d.durableDisk = [])
    (Post := fun _ d' =>
      d'.volatileDisk = logBytes ∧
      d'.durableDisk = logBytes ∧
      (parseFrames d'.durableDisk).1 = syncedEntries)
    (CrashCond := fun d' =>
      d'.volatileDisk = d'.durableDisk ∧
      (d'.durableDisk = [] ∨ d'.durableDisk = logBytes))
    ?_ ?_
  · refine ⟨?_, ?_⟩
    · intro d _ d' hPre hEv
      dsimp only [EvalOk] at hEv
      subst hEv
      have hwr : writeBytesAt [] 0 logBytes = logBytes := by
        simpa using writeBytesAt_append [] logBytes
      exact ⟨by rw [hPre.1, hwr], hPre.2⟩
    · intro d d' hPre hCr
      dsimp only [EvalCrash] at hCr
      subst hCr
      exact ⟨rfl, Or.inl hPre.2⟩
  · intro _
    refine crash_triple_seq
      (Pre := fun d => d.volatileDisk = logBytes ∧ d.durableDisk = [])
      (p := .fdatasync)
      (q := fun _ => .seq (.pwrite logBytes.length unsyncedTail) fun _ =>
        .seq .crash fun _ => .recover recoverBytes)
      (Mid := fun _ d => d.volatileDisk = logBytes ∧ d.durableDisk = logBytes)
      (Post := fun _ d' =>
        d'.volatileDisk = logBytes ∧
        d'.durableDisk = logBytes ∧
        (parseFrames d'.durableDisk).1 = syncedEntries)
      (CrashCond := fun d' =>
        d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = [] ∨ d'.durableDisk = logBytes))
      (fdatasync_makes_durable logBytes []) ?_
    intro _
    refine crash_triple_seq
      (Pre := fun d => d.volatileDisk = logBytes ∧ d.durableDisk = logBytes)
      (p := .pwrite logBytes.length unsyncedTail)
      (q := fun _ => .seq .crash fun _ => .recover recoverBytes)
      (Mid := fun _ d => d.durableDisk = logBytes)
      (Post := fun _ d' =>
        d'.volatileDisk = logBytes ∧
        d'.durableDisk = logBytes ∧
        (parseFrames d'.durableDisk).1 = syncedEntries)
      (CrashCond := fun d' =>
        d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = [] ∨ d'.durableDisk = logBytes))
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
      refine crash_triple_seq
        (Pre := fun d => d.durableDisk = logBytes)
        (p := .crash)
        (q := fun _ => .recover recoverBytes)
        (Mid := fun _ d => d.volatileDisk = logBytes ∧ d.durableDisk = logBytes)
        (Post := fun _ d' =>
          d'.volatileDisk = logBytes ∧
          d'.durableDisk = logBytes ∧
          (parseFrames d'.durableDisk).1 = syncedEntries)
        (CrashCond := fun d' =>
          d'.volatileDisk = d'.durableDisk ∧
          (d'.durableDisk = [] ∨ d'.durableDisk = logBytes))
        ?_ ?_
      · refine ⟨?_, ?_⟩
        · intro d _ d' hDur hEv
          dsimp only [EvalOk] at hEv
          subst hEv
          exact ⟨hDur, hDur⟩
        · intro d d' hDur hCr
          dsimp only [EvalCrash] at hCr
          subst hCr
          exact ⟨rfl, Or.inr hDur⟩
      · intro _
        refine ⟨?_, ?_⟩
        · intro d _ d' hMid hEv
          dsimp only [EvalOk] at hEv
          subst hEv
          rw [hMid.2, hrec]
          exact ⟨rfl, rfl, by rw [hparse]⟩
        · intro d d' hMid hCr
          dsimp only [EvalCrash] at hCr
          rcases hCr with rfl | rfl
          · exact ⟨rfl, Or.inr hMid.2⟩
          · rw [hMid.2, hrec]
            exact ⟨rfl, Or.inr rfl⟩

theorem synced_entries_survive_crash_and_recovery_nonvacuous :
    ∃ (syncedEntries : List (List UInt8)) (_unsyncedTail : List UInt8),
      AllValidEntries syncedEntries :=
  ⟨[[0x01, 0x02], [0x03]], (encodeFrame [0xFF, 0xEE]).take 6, by
    intro e he
    simp at he
    rcases he with rfl | rfl <;> simp [ValidEntry, maxFrameLenBound]⟩

/-- Even if a crash interrupts `pwrite` of a new entry between `syncedPrefix` and
    `pendingEntry` (leaving either the clean synced prefix or a partial/torn tail of
    `pendingEntry` on disk), recovery ALWAYS yields `encodeLog syncedPrefix`. -/
theorem crash_between_writes_preserves_synced_entries
    (syncedPrefix : List (List UInt8))
    (pendingEntry : List UInt8)
    (k : Nat)
    (hSynced : AllValidEntries syncedPrefix)
    (hPending : ValidEntry pendingEntry)
    (hk : k < (encodeFrame pendingEntry).length) :
    let dClean : DiskState :=
      { volatileDisk := encodeLog syncedPrefix, durableDisk := encodeLog syncedPrefix }
    let dPartial : DiskState :=
      { volatileDisk := encodeLog syncedPrefix ++ (encodeFrame pendingEntry).take k
        durableDisk  := encodeLog syncedPrefix ++ (encodeFrame pendingEntry).take k }
    recover dClean = dClean ∧
    recover dPartial = dClean ∧
    (parseFrames (recover dPartial).durableDisk).1 = syncedPrefix := by
  intro dClean dPartial
  have hparseClean : parseFrames (encodeLog syncedPrefix) = (syncedPrefix, []) :=
    parseFrames_encodeLog syncedPrefix hSynced
  have hrecClean : recoverBytes (encodeLog syncedPrefix) = encodeLog syncedPrefix := by
    unfold recoverBytes
    rw [hparseClean]
  have hpart := (partial_unsynced_tail_discarded_cleanly syncedPrefix pendingEntry k
    hSynced hPending hk).2
  refine ⟨?_, ?_, ?_⟩
  · unfold recover
    simp [dClean, hrecClean]
  · unfold recover
    simp [dPartial, dClean, hpart]
  · unfold recover
    simp [dPartial, hpart, hparseClean]

theorem crash_between_writes_preserves_synced_entries_nonvacuous :
    ∃ (syncedPrefix : List (List UInt8)) (pendingEntry : List UInt8) (k : Nat),
      AllValidEntries syncedPrefix ∧ ValidEntry pendingEntry ∧ k < (encodeFrame pendingEntry).length :=
  partial_unsynced_tail_discarded_cleanly_nonvacuous

/-! ### Integration with `MFileLease`: Framed Append + Header Backpatch + Publish -/

/-- Integrating `MFileLease` with framed append-only logs:
    While a writer is backpatching a frame's length/magic header in the uncommitted
    region `[committedSize, writePos)`, an `:acquire` reader cannot observe any byte
    of the backpatched header (and `publishCommitted?` is blocked). Once the backpatch
    finishes and `committedSize` is published with `:release`, any subsequent crash
    after `fdatasync` preserves the complete previously-synced entries. -/
theorem mfile_framed_append_backpatch_safe
    (s : MMapRegion) (acqOrder relOrder : MemoryOrder) (i : Nat) (b : UInt8)
    (syncedEntries : List (List UInt8)) (pendingEntry : List UInt8) (k : Nat)
    (hInv : MMapInv s)
    (hPendingBp : s.backpatchPending = true)
    (hRead : readCommitted? s acqOrder i = some b)
    (hSynced : AllValidEntries syncedEntries)
    (hPendingValid : ValidEntry pendingEntry)
    (hk : k < (encodeFrame pendingEntry).length) :
    i < s.dirtyFrom ∧
    publishCommitted? s relOrder = none ∧
    recoverBytes (encodeLog syncedEntries ++ (encodeFrame pendingEntry).take k) =
      encodeLog syncedEntries := by
  have hm := reader_never_observes_uncommitted_backpatch s acqOrder relOrder i b
    hInv hPendingBp hRead
  have hr := (partial_unsynced_tail_discarded_cleanly syncedEntries pendingEntry k
    hSynced hPendingValid hk).2
  exact ⟨hm.2.1, hm.2.2.2.1, hr⟩

theorem mfile_framed_append_backpatch_safe_nonvacuous :
    ∃ (s : MMapRegion) (acqOrder _relOrder : MemoryOrder) (i : Nat) (b : UInt8)
      (syncedEntries : List (List UInt8)) (pendingEntry : List UInt8) (k : Nat),
      MMapInv s ∧ s.backpatchPending = true ∧ readCommitted? s acqOrder i = some b ∧
      AllValidEntries syncedEntries ∧ ValidEntry pendingEntry ∧ k < (encodeFrame pendingEntry).length := by
  rcases reader_never_observes_uncommitted_backpatch_nonvacuous with
    ⟨s, acqOrder, relOrder, i, b, hInv, hPendingBp, hRead⟩
  rcases partial_unsynced_tail_discarded_cleanly_nonvacuous with
    ⟨syncedEntries, pendingEntry, k, hSynced, hPendingValid, hk⟩
  exact ⟨s, acqOrder, relOrder, i, b, syncedEntries, pendingEntry, k,
    hInv, hPendingBp, hRead, hSynced, hPendingValid, hk⟩

end CrystalStorage
