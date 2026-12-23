import CrystalPrelude
import CrystalStd

/-!
# PoC #1: `LavinMQ::MQTT::PacketIdLog` Check Byte & Binary Record Framing

Models `src/lavinmq/mqtt/packet_id_log.cr`:
- `SCHEMA_VERSION = 1_u32`, `HEADER_SIZE = 4`, `RECORD_SIZE = 4`, `PUBLISH_SENT_SIZE = 12`
- `State` enum (`PublishReceived = 1`, `PubrelReceived = 2`, `PublishSent = 3`, `PubcompReceived = 4`)
- `check_byte(bytes)`: `0x80_u8 | (xor_fold(bytes) & 0x7F_u8)`
- `encode` / `scan` over `CrystalVerifier.BytesView`

Proves:
- `check_byte_msb_always_set`: bit 7 is always `1`, so `0x00` is never a valid check byte.
- `zero_filled_crash_tail_rejected`: all-zero records always fail check byte validation and `scan`
  stops cleanly at a zero-filled tail after valid records.
- `frame_decode_roundtrip_injective`: encoding then decoding a valid record (`id ≠ 0`) recovers
  the exact entry, so framing is injective (and `scan` roundtrips any log of valid entries).
- `check_byte_collision_witness`: concrete audit witnesses exhibiting distinct payloads sharing
  the same `checkByte` (both XOR commutativity and bit-7 masking), documenting why non-zero
  torn tails can collide.
-/

namespace CrystalVerifier.LavinMQ.PacketIdLog

/-- Matches `PacketIdLog::SCHEMA_VERSION`. -/
def schemaVersion : BitVec 32 := 1

/-- Matches `PacketIdLog::HEADER_SIZE`. -/
def headerSize : Nat := 4

/-- Matches `PacketIdLog::RECORD_SIZE`. -/
def recordSize : Nat := 4

/-- Matches `PacketIdLog::PUBLISH_SENT_SIZE`. -/
def publishSentSize : Nat := 12

/-- Matches `PacketIdLog::State : UInt8`. -/
inductive State where
  | publishReceived
  | pubrelReceived
  | publishSent
  | pubcompReceived
  deriving DecidableEq, Repr

def State.value : State → UInt8
  | .publishReceived => 1
  | .pubrelReceived  => 2
  | .publishSent     => 3
  | .pubcompReceived => 4

def State.fromValue? : UInt8 → Option State
  | 1 => some .publishReceived
  | 2 => some .pubrelReceived
  | 3 => some .publishSent
  | 4 => some .pubcompReceived
  | _ => none

def State.recordLen : State → Nat
  | .publishSent => publishSentSize
  | _            => recordSize

/-- Decoded log entry corresponding to one framed record in `PacketIdLog`. -/
inductive Entry where
  | publishReceived (id : BitVec 16)
  | pubrelReceived  (id : BitVec 16)
  | publishSent     (id : BitVec 16) (segment : BitVec 32) (position : BitVec 32)
  | pubcompReceived (id : BitVec 16)
  deriving DecidableEq, Repr

def Entry.state : Entry → State
  | .publishReceived _   => .publishReceived
  | .pubrelReceived _    => .pubrelReceived
  | .publishSent _ _ _   => .publishSent
  | .pubcompReceived _   => .pubcompReceived

def Entry.id : Entry → BitVec 16
  | .publishReceived id => id
  | .pubrelReceived id  => id
  | .publishSent id _ _ => id
  | .pubcompReceived id => id

/-- XOR reduction over bytes, matching `x = 0u8; bytes.each { |b| x ^= b }`. -/
def xorFold (bytes : List UInt8) : UInt8 :=
  bytes.foldl (fun acc b => acc ^^^ b) 0

/-- Matches `PacketIdLog#check_byte`: `0x80u8 | (x & 0x7Fu8)`. -/
def checkByte (bytes : List UInt8) : UInt8 :=
  0x80 ||| (xorFold bytes &&& 0x7F)

/-- Little-endian encoding of a 16-bit integer into 2 bytes. -/
def encodeU16LE (v : BitVec 16) : List UInt8 :=
  [ UInt8.ofNat (v.toNat % 256)
  , UInt8.ofNat ((v.toNat / 256) % 256) ]

/-- Little-endian encoding of a 32-bit integer into 4 bytes. -/
def encodeU32LE (v : BitVec 32) : List UInt8 :=
  [ UInt8.ofNat (v.toNat % 256)
  , UInt8.ofNat ((v.toNat / 256) % 256)
  , UInt8.ofNat ((v.toNat / 65536) % 256)
  , UInt8.ofNat ((v.toNat / 16777216) % 256) ]

/-- Payload bytes of an entry (before appending the trailing check byte). -/
def entryPayload : Entry → List UInt8
  | .publishReceived id =>
    [State.publishReceived.value] ++ encodeU16LE id
  | .pubrelReceived id =>
    [State.pubrelReceived.value] ++ encodeU16LE id
  | .publishSent id seg pos =>
    [State.publishSent.value] ++ encodeU16LE id ++ encodeU32LE seg ++ encodeU32LE pos
  | .pubcompReceived id =>
    [State.pubcompReceived.value] ++ encodeU16LE id

/-- Full binary record encoding, matching `PacketIdLog#encode`. -/
def encodeEntry (e : Entry) : List UInt8 :=
  let payload := entryPayload e
  payload ++ [checkByte payload]

/-- Header + encoded records, matching the on-disk format produced by `write_live` + `append`. -/
def encodeLog (entries : List Entry) : List UInt8 :=
  encodeU32LE schemaVersion ++ entries.flatMap encodeEntry

/-- Read `count` consecutive bytes starting at `pos` from a `BytesView`. -/
def readBytes (s : BytesView) (pos count : Nat) : Except CrystalExn (List UInt8) :=
  match count with
  | 0 => .ok []
  | n + 1 => do
    let b ← s.get pos
    let rest ← readBytes s (pos + 1) n
    pure (b :: rest)

/-- Decode a single record at offset `pos`, matching the loop body of `PacketIdLog#scan`. -/
def decodeRecordAt (s : BytesView) (pos : Nat) : Option (Entry × Nat) :=
  match s.get pos with
  | .error _ => none
  | .ok stateByte =>
    match State.fromValue? stateByte with
    | none => none
    | some state =>
      let len := state.recordLen
      if pos + len > s.size then
        none
      else
        match readBytes s pos (len - 1), s.get (pos + len - 1) with
        | .ok payload, .ok chk =>
          if chk != checkByte payload then
            none
          else
            match s.readU16 (pos + 1) .little with
            | .error _ => none
            | .ok id =>
              if id == 0 then
                none
              else
                match state with
                | .publishReceived => some (.publishReceived id, pos + len)
                | .pubrelReceived  => some (.pubrelReceived id, pos + len)
                | .pubcompReceived => some (.pubcompReceived id, pos + len)
                | .publishSent =>
                  match s.readU32 (pos + 3) .little, s.readU32 (pos + 7) .little with
                  | .ok seg, .ok pos32 => some (.publishSent id seg pos32, pos + len)
                  | _, _ => none
        | _, _ => none

/-- Helper loop for `PacketIdLog#scan`, terminating structurally on `s.size - pos`. -/
def scanLoop (s : BytesView) (pos : Nat) (acc : List Entry) : Nat × List Entry :=
  if _h : pos < s.size then
    match decodeRecordAt s pos with
    | none => (pos, acc.reverse)
    | some (entry, nextPos) =>
      if _hp : pos < nextPos ∧ nextPos ≤ s.size then
        scanLoop s nextPos (entry :: acc)
      else
        (pos, acc.reverse)
  else
    (pos, acc.reverse)
termination_by s.size - pos
decreasing_by omega

/-- Models `PacketIdLog#scan`: checks header length and schema version, then parses records
    until EOF or the first invalid record. Returns `(validEndPos, decodedEntries)`. -/
def scan (s : BytesView) : Option (Nat × List Entry) :=
  if s.size < headerSize then
    none
  else
    match s.readU32 0 .little with
    | .error _ => none
    | .ok version =>
      if version != schemaVersion then
        none
      else
        some (scanLoop s headerSize [])

/-- Abstract live state updated by `scan`, mirroring `@awaiting_pubrel` and `@publish_sent`. -/
structure LogState where
  awaitingPubrel : List (BitVec 16)
  publishSent    : CrystalHash (BitVec 16) (BitVec 32 × BitVec 32)

def LogState.empty : LogState :=
  ⟨[], CrystalHash.empty⟩

def LogState.apply (st : LogState) : Entry → LogState
  | .publishReceived id =>
    if st.awaitingPubrel.contains id then st
    else { st with awaitingPubrel := st.awaitingPubrel ++ [id] }
  | .pubrelReceived id =>
    { st with awaitingPubrel := st.awaitingPubrel.filter (fun x => decide (x ≠ id)) }
  | .publishSent id seg pos =>
    { st with publishSent := st.publishSent.set id (seg, pos) }
  | .pubcompReceived id =>
    { st with publishSent := st.publishSent.delete id }

def scanState (s : BytesView) : Option (Nat × LogState) :=
  (scan s).map fun (pos, entries) => (pos, entries.foldl LogState.apply LogState.empty)

-- ============================================================================
-- Theorem 1: Check byte MSB is always set (so 0x00 is never valid)
-- ============================================================================

/-- `checkByte` always has bit 7 set (`0x80`), hence is always `≥ 128` and never `0x00`. -/
theorem check_byte_msb_always_set (bytes : List UInt8) :
    (checkByte bytes &&& 0x80) = 0x80 ∧
    (checkByte bytes).toNat ≥ 128 ∧
    checkByte bytes ≠ 0 := by
  unfold checkByte
  have hand_nat : ∀ a : Nat, ((128 ||| (a &&& 127)) &&& 128) = 128 := by
    intro a
    apply Nat.eq_of_testBit_eq
    intro i
    simp only [Nat.testBit_and, Nat.testBit_or]
    cases Nat.testBit 128 i <;> simp
  let hx := xorFold bytes
  have hnat_eq : ((0x80 ||| (hx &&& 0x7F)) &&& 0x80).toNat = 128 := by
    simp only [UInt8.toNat_and, UInt8.toNat_or]
    exact hand_nat hx.toNat
  have hge128 : (0x80 ||| (hx &&& 0x7F)).toNat ≥ 128 := by
    have hle : ((128 ||| (hx.toNat &&& 127)) &&& 128) ≤ (128 ||| (hx.toNat &&& 127)) :=
      Nat.and_le_left
    simp only [UInt8.toNat_or, UInt8.toNat_and]
    rw [hand_nat] at hle
    exact hle
  refine ⟨?_, hge128, ?_⟩
  · apply UInt8.eq_of_toBitVec_eq
    apply BitVec.eq_of_toNat_eq
    simpa [UInt8.toNat] using hnat_eq
  · intro hzero
    have h0 : (0x80 ||| (hx &&& 0x7F)).toNat = 0 := congrArg UInt8.toNat hzero
    omega

/-- Corollary: `0x00` is never equal to `checkByte bytes` for any byte list. -/
theorem zero_never_valid_check_byte (bytes : List UInt8) :
    checkByte bytes ≠ 0 :=
  (check_byte_msb_always_set bytes).2.2

-- ============================================================================
-- Theorem 2: All-zero crash tail is always rejected
-- ============================================================================

/-- Any all-zero record of length `n ≥ 1` fails check byte validation (its trailing byte is
    `0x00`, which can never match `checkByte`). -/
theorem zero_filled_crash_tail_rejected (n : Nat) :
    (0 : UInt8) ≠ checkByte (List.replicate n 0) :=
  (check_byte_msb_always_set (List.replicate n 0)).2.2.symm

/-- Decoding a record starting at a zero byte always returns `none` (since `0` is not a valid
    `State` discriminant and `0` is never a valid check byte). -/
theorem decode_zero_byte_rejected (s : BytesView) (pos : Nat) (h : s.get pos = .ok 0) :
    decodeRecordAt s pos = none := by
  simp [decodeRecordAt, h, State.fromValue?]

theorem decode_zero_byte_rejected_nonvacuous :
    ∃ (s : BytesView) (pos : Nat), s.get pos = .ok 0 :=
  ⟨BytesView.ofArray (List.replicate recordSize 0), 0, by rfl⟩

/-- Concrete witness: an all-zero 4-byte `RECORD_SIZE` record fails check byte validation. -/
theorem zero_record_4_rejected :
    (0 : UInt8) ≠ checkByte (List.replicate (recordSize - 1) 0) :=
  zero_filled_crash_tail_rejected (recordSize - 1)

/-- Concrete witness: an all-zero 12-byte `PUBLISH_SENT_SIZE` record fails check byte validation. -/
theorem zero_record_12_rejected :
    (0 : UInt8) ≠ checkByte (List.replicate (publishSentSize - 1) 0) :=
  zero_filled_crash_tail_rejected (publishSentSize - 1)

/-- When `scanLoop` encounters a zero-filled tail at `pos < s.size`, it stops immediately
    at `pos` and preserves all previously decoded entries. -/
theorem scan_stops_at_zero_tail (s : BytesView) (pos : Nat) (acc : List Entry)
    (hpos : pos < s.size) (hzero : s.get pos = .ok 0) :
    scanLoop s pos acc = (pos, acc.reverse) := by
  unfold scanLoop
  rw [dif_pos hpos, decode_zero_byte_rejected s pos hzero]

-- ============================================================================
-- Theorem 3: Encode/Decode Roundtrip and Injectivity
-- ============================================================================

private theorem byteArray_get_ofList_append (xs ys zs : List UInt8) (i : Nat)
    (hi : i < ys.length) :
    (BytesView.ofArray (xs ++ ys ++ zs)).get (xs.length + i) = .ok (ys[i]) := by
  unfold BytesView.get BytesView.ofArray
  have hlen : (ByteArray.mk (xs ++ ys ++ zs).toArray).size = xs.length + ys.length + zs.length := by
    simp [ByteArray.size, List.length_append]
    omega
  have hge1 : ¬ (xs.length + i ≥ (ByteArray.mk (xs ++ ys ++ zs).toArray).size) := by omega
  have hge2 : ¬ (0 + (xs.length + i) ≥ (ByteArray.mk (xs ++ ys ++ zs).toArray).size) := by omega
  have hlt : xs.length + i < (xs ++ ys ++ zs).length := by
    simp [List.length_append]; omega
  simp only [hge1, hge2, Bool.or_self, decide_false, Bool.false_eq_true, ↓reduceIte, Nat.zero_add]
  congr 1
  have hget : (ByteArray.mk (xs ++ ys ++ zs).toArray).get! (xs.length + i) =
      (xs ++ ys ++ zs)[xs.length + i]'hlt := by
    have hlt' : xs.length + i < (xs ++ ys ++ zs).toArray.size := by
      simpa using hlt
    simp [ByteArray.get!, Array.get!, hlt', List.getElem?_eq_getElem (by simp [List.length_append]; omega : xs.length + i < (xs ++ (ys ++ zs)).length)]
  rw [hget]
  have hlt1 : xs.length + i < (xs ++ ys).length := by simp [List.length_append]; omega
  rw [List.getElem_append_left hlt1]
  rw [List.getElem_append_right (Nat.le_add_right xs.length i)]
  simp only [Nat.add_sub_cancel_left]

theorem scan_stops_at_zero_tail_nonvacuous :
    ∃ (s : BytesView) (pos : Nat), pos < s.size ∧ s.get pos = .ok 0 := by
  refine ⟨BytesView.ofArray (encodeLog [.publishReceived 1] ++ List.replicate 4 0), 8, ?_, ?_⟩
  · simp [encodeLog, encodeEntry, entryPayload, encodeU16LE, encodeU32LE, BytesView.ofArray,
          BytesView.size, ByteArray.size]
  · have h := byteArray_get_ofList_append (encodeLog [.publishReceived 1]) (List.replicate 4 0) [] 0
      (by decide)
    simpa [encodeLog, encodeEntry, entryPayload, encodeU16LE, encodeU32LE] using h

private theorem readBytes_ofArray_slice (xs ys zs : List UInt8) (start count : Nat)
    (h : start + count ≤ ys.length) :
    readBytes (BytesView.ofArray (xs ++ ys ++ zs)) (xs.length + start) count =
      .ok ((ys.drop start).take count) := by
  induction count generalizing start with
  | zero => simp [readBytes]
  | succ n ih =>
    have hlt : start < ys.length := by omega
    unfold readBytes
    rw [byteArray_get_ofList_append xs ys zs start hlt]
    change (do
      let rest ← readBytes (BytesView.ofArray (xs ++ ys ++ zs)) (xs.length + start + 1) n
      pure (ys[start] :: rest)) = .ok ((ys.drop start).take (n + 1))
    have hadd : xs.length + start + 1 = xs.length + (start + 1) := by omega
    rw [hadd, ih (start + 1) (by omega)]
    simp only [bind, Except.bind, pure, Except.pure]
    congr 1
    rw [List.drop_eq_getElem_cons hlt, List.take_succ_cons]

private theorem readU16_ofArray_encode (xs ys zs : List UInt8) (v : BitVec 16)
    (pos : Nat) (h : pos + 2 ≤ ys.length)
    (hb0 : ys[pos]'(by omega) = UInt8.ofNat (v.toNat % 256))
    (hb1 : ys[pos + 1]'(by omega) = UInt8.ofNat ((v.toNat / 256) % 256)) :
    (BytesView.ofArray (xs ++ ys ++ zs)).readU16 (xs.length + pos) .little = .ok v := by
  unfold BytesView.readU16
  rw [byteArray_get_ofList_append xs ys zs pos (by omega)]
  have hadd : xs.length + pos + 1 = xs.length + (pos + 1) := by omega
  rw [hadd, byteArray_get_ofList_append xs ys zs (pos + 1) (by omega)]
  rw [hb0, hb1]
  simp only [bind, Except.bind, pure, Except.pure]
  congr 1
  apply BitVec.eq_of_toNat_eq
  have hv : v.toNat < 65536 := v.isLt
  simp [BitVec.toNat_ofNat, UInt8.toNat_ofNat]
  omega

private theorem readU32_ofArray_encode (xs ys zs : List UInt8) (v : BitVec 32)
    (pos : Nat) (h : pos + 4 ≤ ys.length)
    (hb0 : ys[pos]'(by omega) = UInt8.ofNat (v.toNat % 256))
    (hb1 : ys[pos + 1]'(by omega) = UInt8.ofNat ((v.toNat / 256) % 256))
    (hb2 : ys[pos + 2]'(by omega) = UInt8.ofNat ((v.toNat / 65536) % 256))
    (hb3 : ys[pos + 3]'(by omega) = UInt8.ofNat ((v.toNat / 16777216) % 256)) :
    (BytesView.ofArray (xs ++ ys ++ zs)).readU32 (xs.length + pos) .little = .ok v := by
  unfold BytesView.readU32
  have h1 : xs.length + pos + 1 = xs.length + (pos + 1) := by omega
  have h2 : xs.length + pos + 2 = xs.length + (pos + 2) := by omega
  have h3 : xs.length + pos + 3 = xs.length + (pos + 3) := by omega
  rw [byteArray_get_ofList_append xs ys zs pos (by omega)]
  rw [h1, byteArray_get_ofList_append xs ys zs (pos + 1) (by omega)]
  rw [h2, byteArray_get_ofList_append xs ys zs (pos + 2) (by omega)]
  rw [h3, byteArray_get_ofList_append xs ys zs (pos + 3) (by omega)]
  rw [hb0, hb1, hb2, hb3]
  simp only [bind, Except.bind, pure, Except.pure]
  congr 1
  apply BitVec.eq_of_toNat_eq
  have hv : v.toNat < 4294967296 := v.isLt
  simp [BitVec.toNat_ofNat, UInt8.toNat_ofNat]
  omega

theorem encodeEntry_length (e : Entry) :
    (encodeEntry e).length = e.state.recordLen := by
  cases e <;> rfl

theorem entryPayload_length (e : Entry) :
    (entryPayload e).length = e.state.recordLen - 1 := by
  cases e <;> rfl

private theorem decode_short_entry_in_context (pre suf : List UInt8)
    (state : State) (id : BitVec 16) (mkEntry : BitVec 16 → Entry)
    (hstate_ne : state ≠ .publishSent)
    (hmk : mkEntry id = match state with
      | .publishReceived => .publishReceived id
      | .pubrelReceived  => .pubrelReceived id
      | .pubcompReceived => .pubcompReceived id
      | .publishSent     => mkEntry id)
    (henc : encodeEntry (mkEntry id) =
      [state.value, UInt8.ofNat (id.toNat % 256), UInt8.ofNat ((id.toNat / 256) % 256),
       checkByte [state.value, UInt8.ofNat (id.toNat % 256), UInt8.ofNat ((id.toNat / 256) % 256)]])
    (hfrom : State.fromValue? state.value = some state)
    (hrecLen : state.recordLen = 4)
    (hid : id ≠ 0) :
    decodeRecordAt (BytesView.ofArray (pre ++ encodeEntry (mkEntry id) ++ suf)) pre.length =
      some (mkEntry id, pre.length + (encodeEntry (mkEntry id)).length) := by
  let payload : List UInt8 :=
    [state.value, UInt8.ofNat (id.toNat % 256), UInt8.ofNat ((id.toNat / 256) % 256)]
  let recBytes : List UInt8 := payload ++ [checkByte payload]
  have hrec : encodeEntry (mkEntry id) = recBytes := by simpa [recBytes, payload] using henc
  have hlen_rec : recBytes.length = 4 := by simp [recBytes, payload]
  have hfit : ¬ (pre.length + 4 > (BytesView.ofArray (pre ++ recBytes ++ suf)).size) := by
    simp [BytesView.ofArray, BytesView.size, ByteArray.size, List.length_append, hlen_rec]
  have h0 := byteArray_get_ofList_append pre recBytes suf 0 (by omega)
  have hrb := readBytes_ofArray_slice pre recBytes suf 0 3 (by omega)
  have hchk := byteArray_get_ofList_append pre recBytes suf 3 (by omega)
  have hread := readU16_ofArray_encode pre recBytes suf id 1 (by omega) rfl rfl
  have hid_beq : (id == 0) = false := beq_false_of_ne hid
  have htake : (recBytes.drop 0).take 3 = payload := by simp [recBytes, payload]
  have hlast : recBytes[3]'(by omega) = checkByte payload := by simp [recBytes, payload]
  have h0val : recBytes[0]'(by omega) = state.value := by simp [recBytes, payload]
  have hchk_pos : pre.length + 4 - 1 = pre.length + 3 := by omega
  simp only [Nat.add_zero] at hrb h0
  rw [hrec]
  unfold decodeRecordAt
  rw [h0, h0val]
  dsimp only
  rw [hfrom]
  dsimp only
  rw [hrecLen]
  simp only [hfit, ↓reduceIte]
  rw [show (4 : Nat) - 1 = 3 from rfl, hrb, hchk_pos, hchk, hread, htake, hlast, hlen_rec]
  simp only [bne_self_eq_false, Bool.false_eq_true, ↓reduceIte, hid_beq]
  cases state with
  | publishReceived => simpa using hmk.symm
  | pubrelReceived  => simpa using hmk.symm
  | pubcompReceived => simpa using hmk.symm
  | publishSent     => exact absurd rfl hstate_ne

/-- Encoding any valid entry (`e.id ≠ 0`) into a buffer `pre ++ encodeEntry e ++ suf` and
    decoding at `pre.length` recovers the exact entry and advances by `(encodeEntry e).length`. -/
theorem decode_encode_entry_in_context (pre suf : List UInt8) (e : Entry) (hid : e.id ≠ 0) :
    decodeRecordAt (BytesView.ofArray (pre ++ encodeEntry e ++ suf)) pre.length =
      some (e, pre.length + (encodeEntry e).length) := by
  cases e with
  | publishReceived id =>
    exact decode_short_entry_in_context pre suf .publishReceived id .publishReceived
      (by decide) rfl (by simp [encodeEntry, entryPayload, encodeU16LE, State.value])
      rfl rfl hid
  | pubrelReceived id =>
    exact decode_short_entry_in_context pre suf .pubrelReceived id .pubrelReceived
      (by decide) rfl (by simp [encodeEntry, entryPayload, encodeU16LE, State.value])
      rfl rfl hid
  | pubcompReceived id =>
    exact decode_short_entry_in_context pre suf .pubcompReceived id .pubcompReceived
      (by decide) rfl (by simp [encodeEntry, entryPayload, encodeU16LE, State.value])
      rfl rfl hid
  | publishSent id seg pos =>
    let payload : List UInt8 :=
      [ 3
      , UInt8.ofNat (id.toNat % 256), UInt8.ofNat ((id.toNat / 256) % 256)
      , UInt8.ofNat (seg.toNat % 256), UInt8.ofNat ((seg.toNat / 256) % 256)
      , UInt8.ofNat ((seg.toNat / 65536) % 256), UInt8.ofNat ((seg.toNat / 16777216) % 256)
      , UInt8.ofNat (pos.toNat % 256), UInt8.ofNat ((pos.toNat / 256) % 256)
      , UInt8.ofNat ((pos.toNat / 65536) % 256), UInt8.ofNat ((pos.toNat / 16777216) % 256) ]
    let recBytes : List UInt8 := payload ++ [checkByte payload]
    have hrec : encodeEntry (.publishSent id seg pos) = recBytes := by
      simp [encodeEntry, entryPayload, encodeU16LE, encodeU32LE, State.value, recBytes, payload]
    have hlen_rec : recBytes.length = 12 := by simp [recBytes, payload]
    have hfit : ¬ (pre.length + 12 > (BytesView.ofArray (pre ++ recBytes ++ suf)).size) := by
      simp [BytesView.ofArray, BytesView.size, ByteArray.size, List.length_append, hlen_rec]
    have h0 := byteArray_get_ofList_append pre recBytes suf 0 (by omega)
    have hrb := readBytes_ofArray_slice pre recBytes suf 0 11 (by omega)
    have hchk := byteArray_get_ofList_append pre recBytes suf 11 (by omega)
    have hreadId := readU16_ofArray_encode pre recBytes suf id 1 (by omega) rfl rfl
    have hreadSeg := readU32_ofArray_encode pre recBytes suf seg 3 (by omega) rfl rfl rfl rfl
    have hreadPos := readU32_ofArray_encode pre recBytes suf pos 7 (by omega) rfl rfl rfl rfl
    have htake : (recBytes.drop 0).take 11 = payload := by simp [recBytes, payload]
    have hlast : recBytes[11]'(by omega) = checkByte payload := by simp [recBytes, payload]
    have h0val : recBytes[0]'(by omega) = 3 := by simp [recBytes, payload]
    have hid_beq : (id == 0) = false := beq_false_of_ne hid
    have hchk_pos : pre.length + 12 - 1 = pre.length + 11 := by omega
    simp only [Nat.add_zero] at h0 hrb
    rw [hrec]
    unfold decodeRecordAt
    rw [h0, h0val]
    simp only [State.fromValue?, State.recordLen, publishSentSize, hfit, ↓reduceIte]
    rw [show (12 : Nat) - 1 = 11 from rfl, hrb, hchk_pos, hchk, hreadId, hreadSeg, hreadPos,
        htake, hlast, hlen_rec]
    simp only [bne_self_eq_false, Bool.false_eq_true, ↓reduceIte, hid_beq]

theorem decode_encode_entry_in_context_nonvacuous :
    ∃ (_pre _suf : List UInt8) (e : Entry), e.id ≠ 0 :=
  ⟨encodeU32LE schemaVersion, [], .publishSent 42 7 1024, by decide⟩

/-- Standalone record roundtrip: encoding then decoding recovers the exact entry. -/
theorem decode_encode_entry (e : Entry) (hid : e.id ≠ 0) :
    decodeRecordAt (BytesView.ofArray (encodeEntry e)) 0 =
      some (e, (encodeEntry e).length) := by
  have h := decode_encode_entry_in_context [] [] e hid
  simpa using h

theorem decode_encode_entry_nonvacuous :
    ∃ e : Entry, e.id ≠ 0 :=
  ⟨.publishReceived 1, by decide⟩

/-- Framing is injective on valid entries (`id ≠ 0`): equal encodings imply equal entries. -/
theorem frame_decode_roundtrip_injective (e1 e2 : Entry)
    (h1 : e1.id ≠ 0) (h2 : e2.id ≠ 0)
    (henc : encodeEntry e1 = encodeEntry e2) :
    e1 = e2 := by
  have hd1 := decode_encode_entry e1 h1
  have hd2 := decode_encode_entry e2 h2
  rw [henc] at hd1
  rw [hd1] at hd2
  exact (Prod.mk.inj (Option.some.inj hd2)).1

theorem frame_decode_roundtrip_injective_nonvacuous :
    ∃ (e1 e2 : Entry), e1.id ≠ 0 ∧ e2.id ≠ 0 ∧ encodeEntry e1 = encodeEntry e2 :=
  ⟨.pubrelReceived 7, .pubrelReceived 7, by decide, by decide, rfl⟩

/-- `scanLoop` over a prefix, a list of valid entries, and EOF decodes every entry in order. -/
private theorem scanLoop_encoded_entries (pre : List UInt8) (entries : List Entry) (acc : List Entry)
    (hvalid : ∀ e ∈ entries, e.id ≠ 0) :
    scanLoop (BytesView.ofArray (pre ++ entries.flatMap encodeEntry)) pre.length acc =
      (pre.length + (entries.flatMap encodeEntry).length, acc.reverse ++ entries) := by
  induction entries generalizing pre acc with
  | nil =>
    unfold scanLoop
    have hnotlt : ¬ (pre.length < (BytesView.ofArray pre).size) := by
      simp [BytesView.ofArray, BytesView.size, ByteArray.size]
    simp only [List.flatMap_nil, List.append_nil, List.length_nil, Nat.add_zero]
    rw [dif_neg hnotlt]
  | cons e rest ih =>
    have he : e.id ≠ 0 := hvalid e (List.mem_cons_self _ _)
    have hrest : ∀ e' ∈ rest, e'.id ≠ 0 := fun e' hm => hvalid e' (List.mem_cons_of_mem _ hm)
    have he_pos : 0 < (encodeEntry e).length := by
      rw [encodeEntry_length]
      cases e <;> simp [Entry.state, State.recordLen, recordSize, publishSentSize]
    have hs_eq : pre ++ (e :: rest).flatMap encodeEntry =
        pre ++ encodeEntry e ++ rest.flatMap encodeEntry := by
      simp [List.flatMap_cons, List.append_assoc]
    have hs_size : (BytesView.ofArray (pre ++ (e :: rest).flatMap encodeEntry)).size =
        pre.length + (encodeEntry e).length + (rest.flatMap encodeEntry).length := by
      simp [BytesView.ofArray, BytesView.size, ByteArray.size, List.flatMap_cons, List.length_append]
      omega
    have hlt : pre.length < (BytesView.ofArray (pre ++ (e :: rest).flatMap encodeEntry)).size := by
      omega
    have hle : pre.length + (encodeEntry e).length ≤
        (BytesView.ofArray (pre ++ (e :: rest).flatMap encodeEntry)).size := by
      omega
    have hdec : decodeRecordAt (BytesView.ofArray (pre ++ (e :: rest).flatMap encodeEntry)) pre.length =
        some (e, pre.length + (encodeEntry e).length) := by
      simpa [hs_eq] using
        decode_encode_entry_in_context pre (rest.flatMap encodeEntry) e he
    unfold scanLoop
    rw [dif_pos hlt, hdec]
    simp only [show pre.length < pre.length + (encodeEntry e).length ∧
                    pre.length + (encodeEntry e).length ≤
                      (BytesView.ofArray (pre ++ (e :: rest).flatMap encodeEntry)).size
               from ⟨by omega, hle⟩, ↓reduceDIte]
    have hih := ih (pre ++ encodeEntry e) (e :: acc) hrest
    have hbuf : (pre ++ encodeEntry e) ++ rest.flatMap encodeEntry =
        pre ++ (e :: rest).flatMap encodeEntry := hs_eq.symm
    have hlen_pre : (pre ++ encodeEntry e).length = pre.length + (encodeEntry e).length :=
      List.length_append ..
    rw [hbuf, hlen_pre] at hih
    rw [hih]
    simp [List.reverse_cons, List.append_assoc, List.flatMap_cons, Nat.add_assoc]

/-- Full-log roundtrip: `scan (encodeLog entries)` recovers the exact list of entries and final
    byte offset for any list of valid entries (`id ≠ 0`). -/
theorem scan_encode_log_roundtrip (entries : List Entry)
    (hvalid : ∀ e ∈ entries, e.id ≠ 0) :
    scan (BytesView.ofArray (encodeLog entries)) =
      some ((encodeLog entries).length, entries) := by
  unfold scan encodeLog
  have hge : ¬ ((BytesView.ofArray (encodeU32LE schemaVersion ++ entries.flatMap encodeEntry)).size < headerSize) := by
    simp [BytesView.ofArray, BytesView.size, ByteArray.size, List.length_append, encodeU32LE, headerSize]
  rw [if_neg hge]
  have hver : (BytesView.ofArray (encodeU32LE schemaVersion ++ entries.flatMap encodeEntry)).readU32 0 .little =
      .ok schemaVersion := by
    have h := readU32_ofArray_encode [] (encodeU32LE schemaVersion) (entries.flatMap encodeEntry)
      schemaVersion 0 (by simp [encodeU32LE]) rfl rfl rfl rfl
    simpa using h
  rw [hver]
  simp only [bne_self_eq_false, Bool.false_eq_true, ↓reduceIte]
  have hloop := scanLoop_encoded_entries (encodeU32LE schemaVersion) entries [] hvalid
  have hlen : (encodeU32LE schemaVersion).length = headerSize := rfl
  rw [hlen] at hloop
  rw [hloop]
  simp [List.length_append, headerSize, encodeU32LE]
  omega

theorem scan_encode_log_roundtrip_nonvacuous :
    ∃ entries : List Entry, ∀ e ∈ entries, e.id ≠ 0 :=
  ⟨[.publishReceived 1, .publishSent 2 10 2048, .pubrelReceived 1, .pubcompReceived 2], by decide⟩

-- ============================================================================
-- Theorem 4: Audit Witness — `checkByte` Has Collisions on Non-Zero Tails
-- ============================================================================

/-- Audit theorem: two distinct payloads share the exact same `checkByte` via XOR commutativity,
    so a non-zero torn/reordered tail is NOT cryptographically protected by `checkByte`. -/
theorem check_byte_collision_witness :
    ∃ (p1 p2 : List UInt8), p1 ≠ p2 ∧ p1.length = p2.length ∧ checkByte p1 = checkByte p2 :=
  ⟨[1, 2, 3], [1, 3, 2], by decide, rfl, by decide⟩

/-- Second audit witness: `checkByte` masks bit 7 (`& 0x7F`), so payloads differing only in the
    MSB of a byte produce the exact same `checkByte` even without reordering. -/
theorem check_byte_msb_mask_collision_witness :
    ∃ (p1 p2 : List UInt8), p1 ≠ p2 ∧ p1.length = p2.length ∧ checkByte p1 = checkByte p2 :=
  ⟨[3, 0x01, 0x00], [3, 0x81, 0x00], by decide, rfl, by decide⟩

end CrystalVerifier.LavinMQ.PacketIdLog
