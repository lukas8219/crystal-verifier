import CrystalPrelude
import CrystalStd
import CrystalCSL
import CrystalStorage

/-!
# PoC #3: LavinMQ Concurrent Segment Lifecycle and Crash-Safety Verification (Schema v4)

Verifies Issue #14 against the baseline LavinMQ source (`lukas8219/lavinmq`):
- `src/lavinmq/message.cr:155-185` (`Message#to_io(MFile)`: `0i64` placeholder → body → `write_at(pos, @timestamp)`)
- `src/lavinmq/clustering/replication/server.cr:120-160,306-322,426-450` (`#replace_file`, `#append`, `#snapshot_sizes`, `#sync_and_serve`)
- `src/lavinmq/clustering/replication/follower.cr:525-545` (`Follower#already_synced`, `#forget_baseline`)
- `src/lavinmq/message_store.cr:975-1041` (`MessageStore#produce_metadata`, `#end_of_messages`, `#drop_incomplete_message`)
- `src/lavinmq/mfile.cr:166-230` (`MFile#close`, `#lease`, `#release_lease`, `#truncate`)
- `src/lavinmq/amqp/stream/consumer_offsets.cr:11-90` (`ConsumerOffsets`)
- `src/lavinmq/mqtt/packet_id_log.cr:17-244` (`PacketIdLog`)

## Contents
1. **Schema v4 Segment Triple** (`msgs.<10d>`, `meta.<10d>`, `acks.<10d>`) alongside `PacketIdLog` and
   `ConsumerOffsets`, plus exact byte-level encoding/decoding of `Message#to_io(MFile)` records and
   `MessageStore#produce_metadata`.
2. **Baseline Failover Silent Message Loss (`lukas8219/lavinmq#1` §B.4):** concrete reachable trace
   where `snapshot_sizes` captures `cut = pos + len` before `write_at(pos, @timestamp)`, `full_sync`
   ships `timestamp = 0`, `Follower#already_synced` returns `skip = len`, and `produce_metadata` sees
   `ts.zero?` and truncates the segment — silently dropping a committed message.
3. **Baseline Missing-Lease `SIGSEGV` Hazard (`Replication::Server#append` / `#replace_file`):**
   proves unleased `mfile.to_slice` reads can overlap `munmap` / `close`.
4. **Fixed Isolated Protocol — Concurrent Memory Safety under `preview_mt`:** acquiring an `MFile`
   `tryLease?` (`FracPerm` positive share) blocks `munmap`, `ftruncate`, and shrinking `mremap`
   throughout replication reads.
5. **Fixed Isolated Protocol — Crash & Failover Consistency:** publishing `committedSize`
   (`:release`/`:acquire`) ONLY after `@timestamp` backpatch completes ensures
   `snapshot_sizes ≤ committedSize`, every synced message has `timestamp > 0`, `produce_metadata`
   never truncates synced messages, recovery is unconditionally idempotent, and recovery across
   arbitrary crashes between writes preserves all durable synced messages without silent loss or
   phantom redelivery.

Reuses `CrystalCSL` (`FracPerm`, `MemoryOrder`, `TokenSM`, `Reachable`, `TraceStep`) and
`CrystalStorage` (`MMapRegion`, `MMapInv`, `tryLease?`, `releaseHeadLease?`, `requestClose`,
`munmap?`, `ftruncate?`, `shrinkMremap?`, `appendByte?`, `backpatchByte?`, `finishBackpatch`,
`publishCommitted?`, `readCommitted?`, `no_uaf_with_active_lease`, `DiskState`, `CrashTriple`,
`DiskProg`, `evalCrash_always_synced`, `crash_triple_seq`, `fdatasync_makes_durable`,
`encodeLenLE`, `decodeLenLE`, `decodeLenLE_encodeLenLE`, `decodeLenLE_lt`, `maxFrameLenBound`).
-/

namespace CrystalVerifier.LavinMQ.Storage

open CrystalCSL
open CrystalStorage

/-! ## Part 1: Schema v4 Segment Triple, `PacketIdLog`, and `ConsumerOffsets` -/

/-- LavinMQ schema version 4 (`src/lavinmq/schema.cr:6`). -/
def schemaVersionV4 : Nat := 4

/-- Leading 4-byte schema version header in every `msgs.<10d>` segment (`message_store.cr:983`). -/
def schemaHeaderSize : Nat := 4

/-- Leading 8-byte `Int64` timestamp field per message (`message.cr:156,171,173`). -/
def timestampSize : Nat := 8

/-- 4-byte payload length field used in our binary message record framing model. -/
def msgLenFieldSize : Nat := 4

/-- Fixed overhead per serialized message record (`timestamp` + `payloadLen`). -/
def msgHeaderSize : Nat := timestampSize + msgLenFieldSize

/-- Upper bound for unsigned 64-bit timestamps (`2^64`). -/
def u64Bound : Nat := 18446744073709551616

/-- Zero-pad a decimal string on the left to width 10 (`seg.to_s.rjust(10, '0')`). -/
def rjust10 (s : String) : String :=
  if s.length ≥ 10 then s
  else String.mk (List.replicate (10 - s.length) '0') ++ s

/-- Schema v4 segment filenames matching `msgs.<10d>`, `meta.<10d>`, `acks.<10d>`. -/
def msgsFileName (seg : Nat) : String := "msgs." ++ rjust10 (toString seg)
def metaFileName (seg : Nat) : String := "meta." ++ rjust10 (toString seg)
def acksFileName (seg : Nat) : String := "acks." ++ rjust10 (toString seg)

/-- Little-endian 64-bit encoding (used for `Message#timestamp` placeholder/backpatch). -/
def encodeU64LE (n : Nat) : List UInt8 :=
  [ UInt8.ofNat (n % 256)
  , UInt8.ofNat ((n / 256) % 256)
  , UInt8.ofNat ((n / 65536) % 256)
  , UInt8.ofNat ((n / 16777216) % 256)
  , UInt8.ofNat ((n / 4294967296) % 256)
  , UInt8.ofNat ((n / 1099511627776) % 256)
  , UInt8.ofNat ((n / 281474976710656) % 256)
  , UInt8.ofNat ((n / 72057594037927936) % 256) ]

/-- Little-endian 64-bit decoding. -/
def decodeU64LE (b0 b1 b2 b3 b4 b5 b6 b7 : UInt8) : Nat :=
  b0.toNat +
  b1.toNat * 256 +
  b2.toNat * 65536 +
  b3.toNat * 16777216 +
  b4.toNat * 4294967296 +
  b5.toNat * 1099511627776 +
  b6.toNat * 281474976710656 +
  b7.toNat * 72057594037927936

private theorem ui8_ofNat_mod_toNat (n : Nat) :
    (UInt8.ofNat (n % 256)).toNat = n % 256 := by
  simp [UInt8.toNat_ofNat]

theorem decodeU64LE_lt (b0 b1 b2 b3 b4 b5 b6 b7 : UInt8) :
    decodeU64LE b0 b1 b2 b3 b4 b5 b6 b7 < u64Bound := by
  unfold decodeU64LE u64Bound
  have h0 : b0.toNat < 256 := b0.toBitVec.isLt
  have h1 : b1.toNat < 256 := b1.toBitVec.isLt
  have h2 : b2.toNat < 256 := b2.toBitVec.isLt
  have h3 : b3.toNat < 256 := b3.toBitVec.isLt
  have h4 : b4.toNat < 256 := b4.toBitVec.isLt
  have h5 : b5.toNat < 256 := b5.toBitVec.isLt
  have h6 : b6.toNat < 256 := b6.toBitVec.isLt
  have h7 : b7.toNat < 256 := b7.toBitVec.isLt
  omega

theorem decodeU64LE_encodeU64LE (n : Nat) (h : n < u64Bound) :
    decodeU64LE
      (UInt8.ofNat (n % 256))
      (UInt8.ofNat ((n / 256) % 256))
      (UInt8.ofNat ((n / 65536) % 256))
      (UInt8.ofNat ((n / 16777216) % 256))
      (UInt8.ofNat ((n / 4294967296) % 256))
      (UInt8.ofNat ((n / 1099511627776) % 256))
      (UInt8.ofNat ((n / 281474976710656) % 256))
      (UInt8.ofNat ((n / 72057594037927936) % 256)) = n := by
  unfold decodeU64LE
  simp only [ui8_ofNat_mod_toNat]
  unfold u64Bound at h
  omega

theorem decodeU64LE_encodeU64LE_nonvacuous :
    ∃ n : Nat, n < u64Bound :=
  ⟨1700000001, by simp [u64Bound]⟩

theorem encodeU64LE_length (n : Nat) : (encodeU64LE n).length = timestampSize := rfl

theorem encodeU64LE_zero :
    encodeU64LE 0 = [0, 0, 0, 0, 0, 0, 0, 0] := rfl

/-- Serialized message record in a schema v4 `msgs.<10d>` segment. -/
structure MsgRecord where
  timestamp : Nat
  payload   : List UInt8
  deriving Repr, DecidableEq

/-- A complete, well-formed message record has a nonzero 64-bit timestamp
    (matching the completion sentinel in `message.cr:165-174`) and a 32-bit payload length. -/
def ValidMsgRecord (r : MsgRecord) : Prop :=
  0 < r.timestamp ∧ r.timestamp < u64Bound ∧ r.payload.length < maxFrameLenBound

/-- Every record in a list satisfies `ValidMsgRecord`. -/
def AllValidMsgRecords (rs : List MsgRecord) : Prop :=
  ∀ r ∈ rs, ValidMsgRecord r

/-- Encode the portion written by `Message#write_after_timestamp` (`message.cr:176-192`). -/
def encodeAfterTimestamp (payload : List UInt8) : List UInt8 :=
  encodeLenLE payload.length ++ payload

/-- Encode a full message record (`timestamp` followed by length-prefixed payload). -/
def encodeMsgRecord (r : MsgRecord) : List UInt8 :=
  encodeU64LE r.timestamp ++ encodeAfterTimestamp r.payload

/-- Encode a placeholder record as written before `io.write_at(pos, @timestamp)` (`message.cr:171-172`). -/
def encodePlaceholderRecord (payload : List UInt8) : List UInt8 :=
  encodeU64LE 0 ++ encodeAfterTimestamp payload

/-- Encode a sequence of message records back-to-back. -/
def encodeMsgRecords : List MsgRecord → List UInt8
  | []      => []
  | r :: rs => encodeMsgRecord r ++ encodeMsgRecords rs

/-- Encode a complete schema v4 `msgs.<10d>` segment (`schemaVersionV4` header + records). -/
def encodeMsgsSegment (rs : List MsgRecord) : List UInt8 :=
  encodeLenLE schemaVersionV4 ++ encodeMsgRecords rs

theorem encodeMsgRecord_length (r : MsgRecord) :
    (encodeMsgRecord r).length = msgHeaderSize + r.payload.length := by
  simp [encodeMsgRecord, encodeAfterTimestamp, encodeU64LE, encodeLenLE,
    msgHeaderSize, timestampSize, msgLenFieldSize]
  omega

theorem encodePlaceholderRecord_length (payload : List UInt8) :
    (encodePlaceholderRecord payload).length = msgHeaderSize + payload.length := by
  simp [encodePlaceholderRecord, encodeAfterTimestamp, encodeU64LE, encodeLenLE,
    msgHeaderSize, timestampSize, msgLenFieldSize]
  omega

theorem encodeMsgRecords_length_ge_count (rs : List MsgRecord) :
    rs.length ≤ (encodeMsgRecords rs).length := by
  induction rs with
  | nil => simp [encodeMsgRecords]
  | cons r rs ih =>
    simp [encodeMsgRecords, encodeMsgRecord_length, msgHeaderSize, timestampSize, msgLenFieldSize]
    omega

/-- Fuel-based parser matching `MessageStore#produce_metadata` (`message_store.cr:981-1010`):
    - Reads 8-byte `Int64` timestamp.
    - If `ts == 0`, immediately stops and returns the remaining tail (`end_of_messages`).
    - Reads 4-byte payload length and slices payload; on short/EOF tail, stops (`IO::EOFError`). -/
def parseMsgRecordsAux : Nat → List UInt8 → List MsgRecord × List UInt8
  | 0, buf => ([], buf)
  | fuel + 1, t0 :: t1 :: t2 :: t3 :: t4 :: t5 :: t6 :: t7 :: l0 :: l1 :: l2 :: l3 :: rest =>
    let ts := decodeU64LE t0 t1 t2 t3 t4 t5 t6 t7
    if ts == 0 then
      ([], t0 :: t1 :: t2 :: t3 :: t4 :: t5 :: t6 :: t7 :: l0 :: l1 :: l2 :: l3 :: rest)
    else
      let len := decodeLenLE l0 l1 l2 l3
      if len ≤ rest.length then
        let payload := rest.take len
        let tail := rest.drop len
        let (rs, rem) := parseMsgRecordsAux fuel tail
        ({ timestamp := ts, payload := payload } :: rs, rem)
      else
        ([], t0 :: t1 :: t2 :: t3 :: t4 :: t5 :: t6 :: t7 :: l0 :: l1 :: l2 :: l3 :: rest)
  | _ + 1, buf => ([], buf)

/-- `MessageStore#produce_metadata` over a schema v4 `msgs.<10d>` segment image. -/
def produceMetadata (segBytes : List UInt8) : List MsgRecord × List UInt8 :=
  match segBytes with
  | v0 :: v1 :: v2 :: v3 :: body =>
    if decodeLenLE v0 v1 v2 v3 == schemaVersionV4 then
      parseMsgRecordsAux body.length body
    else
      ([], segBytes)
  | _ => ([], segBytes)

/-- Recovery transformation: retain only schema v4 header + complete nonzero-timestamp records. -/
def recoverMsgsSegment (segBytes : List UInt8) : List UInt8 :=
  encodeMsgsSegment (produceMetadata segBytes).1

/-- Every record decoded by `parseMsgRecordsAux` automatically satisfies `ValidMsgRecord`. -/
theorem parseMsgRecordsAux_all_valid (fuel : Nat) (buf : List UInt8) :
    AllValidMsgRecords (parseMsgRecordsAux fuel buf).1 := by
  induction fuel generalizing buf with
  | zero =>
    intro r hr
    simp [parseMsgRecordsAux] at hr
  | succ fuel ih =>
    match buf with
    | t0 :: t1 :: t2 :: t3 :: t4 :: t5 :: t6 :: t7 :: l0 :: l1 :: l2 :: l3 :: rest =>
      unfold parseMsgRecordsAux
      by_cases hts : (decodeU64LE t0 t1 t2 t3 t4 t5 t6 t7 == 0) = true
      · simp [hts]; intro r hr; cases hr
      · simp [hts]
        by_cases hlen : decodeLenLE l0 l1 l2 l3 ≤ rest.length
        · simp [hlen]
          intro r hr
          cases hr with
          | head =>
            have hne : decodeU64LE t0 t1 t2 t3 t4 t5 t6 t7 ≠ 0 := by
              intro hz
              apply hts
              simp [hz]
            refine ⟨Nat.pos_of_ne_zero hne, decodeU64LE_lt t0 t1 t2 t3 t4 t5 t6 t7, ?_⟩
            rw [List.length_take]
            have hlt := decodeLenLE_lt l0 l1 l2 l3
            omega
          | tail _ hmem =>
            exact ih (rest.drop (decodeLenLE l0 l1 l2 l3)) r hmem
        · simp [hlen]; intro r hr; cases hr
    | [] | [_] | [_,_] | [_,_,_] | [_,_,_,_] | [_,_,_,_,_] | [_,_,_,_,_,_]
    | [_,_,_,_,_,_,_] | [_,_,_,_,_,_,_,_] | [_,_,_,_,_,_,_,_,_]
    | [_,_,_,_,_,_,_,_,_,_] | [_,_,_,_,_,_,_,_,_,_,_] =>
      intro r hr
      simp [parseMsgRecordsAux] at hr

theorem produceMetadata_all_valid (segBytes : List UInt8) :
    AllValidMsgRecords (produceMetadata segBytes).1 := by
  unfold produceMetadata
  match segBytes with
  | v0 :: v1 :: v2 :: v3 :: body =>
    dsimp only
    by_cases hv : (decodeLenLE v0 v1 v2 v3 == schemaVersionV4) = true
    · simp [hv]
      exact parseMsgRecordsAux_all_valid body.length body
    · simp [hv]
      intro r hr; cases hr
  | [] | [_] | [_,_] | [_,_,_] =>
    intro r hr; cases hr

/-- Parsing a single valid encoded message record prepended to `rest`. -/
theorem parseMsgRecordsAux_encodeMsgRecord_append
    (fuel : Nat) (r : MsgRecord) (rest : List UInt8)
    (hValid : ValidMsgRecord r) :
    parseMsgRecordsAux (fuel + 1) (encodeMsgRecord r ++ rest) =
      let (rs, rem) := parseMsgRecordsAux fuel rest
      (r :: rs, rem) := by
  have hts : decodeU64LE
      (UInt8.ofNat (r.timestamp % 256))
      (UInt8.ofNat ((r.timestamp / 256) % 256))
      (UInt8.ofNat ((r.timestamp / 65536) % 256))
      (UInt8.ofNat ((r.timestamp / 16777216) % 256))
      (UInt8.ofNat ((r.timestamp / 4294967296) % 256))
      (UInt8.ofNat ((r.timestamp / 1099511627776) % 256))
      (UInt8.ofNat ((r.timestamp / 281474976710656) % 256))
      (UInt8.ofNat ((r.timestamp / 72057594037927936) % 256)) = r.timestamp :=
    decodeU64LE_encodeU64LE r.timestamp hValid.2.1
  have hne : (r.timestamp == 0) = false := by
    have : r.timestamp ≠ 0 := Nat.ne_of_gt hValid.1
    cases h : (r.timestamp == 0)
    · rfl
    · simp at h; exact absurd h this
  have hlen : decodeLenLE
      (UInt8.ofNat (r.payload.length % 256))
      (UInt8.ofNat ((r.payload.length / 256) % 256))
      (UInt8.ofNat ((r.payload.length / 65536) % 256))
      (UInt8.ofNat ((r.payload.length / 16777216) % 256)) = r.payload.length :=
    decodeLenLE_encodeLenLE r.payload.length hValid.2.2
  simp [encodeMsgRecord, encodeAfterTimestamp, encodeU64LE, encodeLenLE,
    parseMsgRecordsAux, hts, hne, hlen]

theorem parseMsgRecordsAux_encodeMsgRecord_append_nonvacuous :
    ∃ r : MsgRecord, ValidMsgRecord r :=
  ⟨{ timestamp := 1700000001, payload := [0xDE, 0xAD] },
    by simp [ValidMsgRecord, u64Bound, maxFrameLenBound]⟩

/-- Parsing a sequence of valid encoded records followed by an arbitrary tail. -/
theorem parseMsgRecordsAux_encodeMsgRecords_append
    (fuel : Nat) (rs : List MsgRecord) (tail : List UInt8)
    (hValid : AllValidMsgRecords rs)
    (hFuel : rs.length ≤ fuel) :
    parseMsgRecordsAux fuel (encodeMsgRecords rs ++ tail) =
      let (trs, rem) := parseMsgRecordsAux (fuel - rs.length) tail
      (rs ++ trs, rem) := by
  induction rs generalizing fuel with
  | nil => simp [encodeMsgRecords]
  | cons r rs ih =>
    have hr : ValidMsgRecord r := hValid r (by simp)
    have hrs : AllValidMsgRecords rs := fun x hx => hValid x (by simp [hx])
    cases fuel with
    | zero => simp at hFuel
    | succ fuel =>
      have hlen : rs.length ≤ fuel := by simp at hFuel; omega
      have hassoc : encodeMsgRecords (r :: rs) ++ tail =
          encodeMsgRecord r ++ (encodeMsgRecords rs ++ tail) := by
        simp [encodeMsgRecords, List.append_assoc]
      rw [hassoc, parseMsgRecordsAux_encodeMsgRecord_append fuel r (encodeMsgRecords rs ++ tail) hr]
      rw [ih fuel hrs hlen]
      simp [Nat.succ_sub_succ]

theorem parseMsgRecordsAux_encodeMsgRecords_append_nonvacuous :
    ∃ (fuel : Nat) (rs : List MsgRecord), AllValidMsgRecords rs ∧ rs.length ≤ fuel :=
  ⟨1, [{ timestamp := 100, payload := [0x01, 0x02] }],
    by intro r hr; simp at hr; subst hr; simp [ValidMsgRecord, u64Bound, maxFrameLenBound],
    by decide⟩

/-- A zero-timestamp placeholder record (even with its FULL payload written) stops
    `produce_metadata` immediately and is truncated (`end_of_messages`). -/
theorem parseMsgRecordsAux_zero_timestamp_stops
    (fuel : Nat) (payload tail : List UInt8) :
    parseMsgRecordsAux fuel (encodePlaceholderRecord payload ++ tail) =
      ([], encodePlaceholderRecord payload ++ tail) := by
  cases fuel with
  | zero => rfl
  | succ fuel =>
    have hz : decodeU64LE 0 0 0 0 0 0 0 0 = 0 := rfl
    simp [encodePlaceholderRecord, encodeAfterTimestamp, encodeU64LE, encodeLenLE,
      parseMsgRecordsAux, hz]

/-- Any strict prefix of a valid message record fails to parse as a complete record. -/
theorem parseMsgRecordsAux_partial_record
    (fuel : Nat) (next : MsgRecord) (k : Nat)
    (hValid : ValidMsgRecord next)
    (hk : k < (encodeMsgRecord next).length) :
    parseMsgRecordsAux fuel ((encodeMsgRecord next).take k) =
      ([], (encodeMsgRecord next).take k) := by
  cases fuel with
  | zero => rfl
  | succ fuel =>
    have hlen : (encodeMsgRecord next).length = 12 + next.payload.length := by
      simp [encodeMsgRecord_length, msgHeaderSize, timestampSize, msgLenFieldSize]
    by_cases hk12 : k < 12
    · match k with
      | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 =>
        simp [encodeMsgRecord, encodeAfterTimestamp, encodeU64LE, encodeLenLE, parseMsgRecordsAux]
      | k + 12 => omega
    · have hk12ge : 12 ≤ k := by omega
      have htake : (encodeMsgRecord next).take k =
          UInt8.ofNat (next.timestamp % 256) ::
          UInt8.ofNat ((next.timestamp / 256) % 256) ::
          UInt8.ofNat ((next.timestamp / 65536) % 256) ::
          UInt8.ofNat ((next.timestamp / 16777216) % 256) ::
          UInt8.ofNat ((next.timestamp / 4294967296) % 256) ::
          UInt8.ofNat ((next.timestamp / 1099511627776) % 256) ::
          UInt8.ofNat ((next.timestamp / 281474976710656) % 256) ::
          UInt8.ofNat ((next.timestamp / 72057594037927936) % 256) ::
          UInt8.ofNat (next.payload.length % 256) ::
          UInt8.ofNat ((next.payload.length / 256) % 256) ::
          UInt8.ofNat ((next.payload.length / 65536) % 256) ::
          UInt8.ofNat ((next.payload.length / 16777216) % 256) ::
          next.payload.take (k - 12) := by
        cases hsub : k - 12 with
        | zero =>
          have : k = 12 := by omega
          subst this
          simp [encodeMsgRecord, encodeAfterTimestamp, encodeU64LE, encodeLenLE]
        | succ m =>
          have : k = m + 13 := by omega
          subst this
          simp [encodeMsgRecord, encodeAfterTimestamp, encodeU64LE, encodeLenLE,
            List.take_succ_cons]
      have hts := decodeU64LE_encodeU64LE next.timestamp hValid.2.1
      have hne : (next.timestamp == 0) = false := by
        have : next.timestamp ≠ 0 := Nat.ne_of_gt hValid.1
        cases h : (next.timestamp == 0)
        · rfl
        · simp at h; exact absurd h this
      have hdec := decodeLenLE_encodeLenLE next.payload.length hValid.2.2
      have hshort : (next.payload.take (k - 12)).length < next.payload.length := by
        rw [List.length_take]; omega
      have hnotle : ¬ (next.payload.length ≤ (next.payload.take (k - 12)).length) := by omega
      rw [htake]
      simp [parseMsgRecordsAux, hts, hne, hdec, hnotle]
      exact Nat.lt_of_le_of_lt (Nat.min_le_left _ _) (by omega)

theorem parseMsgRecordsAux_partial_record_nonvacuous :
    ∃ (next : MsgRecord) (k : Nat), ValidMsgRecord next ∧ k < (encodeMsgRecord next).length :=
  ⟨{ timestamp := 42, payload := [0xAA, 0xBB] }, 13,
    by simp [ValidMsgRecord, u64Bound, maxFrameLenBound],
    by simp [encodeMsgRecord_length, msgHeaderSize, timestampSize, msgLenFieldSize]⟩

/-- Any zero-filled tail fails `ts == 0` and stops parsing cleanly. -/
theorem parseMsgRecordsAux_zero_tail (fuel k : Nat) :
    parseMsgRecordsAux fuel (List.replicate k 0) = ([], List.replicate k 0) := by
  cases fuel with
  | zero => rfl
  | succ fuel =>
    match k with
    | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 =>
      simp [parseMsgRecordsAux]
    | k + 12 =>
      have hz : decodeU64LE 0 0 0 0 0 0 0 0 = 0 := rfl
      simp [List.replicate_succ, parseMsgRecordsAux, hz]

/-- `produceMetadata` on a valid schema v4 segment returns all records with NO truncation. -/
theorem produceMetadata_encodeMsgsSegment (rs : List MsgRecord) (hValid : AllValidMsgRecords rs) :
    produceMetadata (encodeMsgsSegment rs) = (rs, []) := by
  unfold produceMetadata encodeMsgsSegment
  have hver : decodeLenLE
      (UInt8.ofNat (schemaVersionV4 % 256))
      (UInt8.ofNat ((schemaVersionV4 / 256) % 256))
      (UInt8.ofNat ((schemaVersionV4 / 65536) % 256))
      (UInt8.ofNat ((schemaVersionV4 / 16777216) % 256)) = schemaVersionV4 := rfl
  simp only [encodeLenLE, List.cons_append, List.nil_append, hver, beq_self_eq_true, ↓reduceIte]
  have hFuel : rs.length ≤ (encodeMsgRecords rs).length := encodeMsgRecords_length_ge_count rs
  have h := parseMsgRecordsAux_encodeMsgRecords_append (encodeMsgRecords rs).length rs [] hValid hFuel
  simp only [List.append_nil] at h
  rw [h]
  cases hk : (encodeMsgRecords rs).length - rs.length with
  | zero => simp [parseMsgRecordsAux]
  | succ _ => simp [parseMsgRecordsAux]

theorem produceMetadata_encodeMsgsSegment_nonvacuous :
    ∃ rs : List MsgRecord, AllValidMsgRecords rs :=
  ⟨[{ timestamp := 1700000001, payload := [0x11, 0x22] }],
    by intro r hr; simp at hr; subst hr; simp [ValidMsgRecord, u64Bound, maxFrameLenBound]⟩

/-- Recovery of schema v4 message segments is unconditionally idempotent. -/
theorem recoverMsgsSegment_idempotent (segBytes : List UInt8) :
    recoverMsgsSegment (recoverMsgsSegment segBytes) = recoverMsgsSegment segBytes := by
  unfold recoverMsgsSegment
  rw [produceMetadata_encodeMsgsSegment (produceMetadata segBytes).1 (produceMetadata_all_valid segBytes)]

/-- Metadata entry modeling `meta.<10d>` (per-segment message count + byte offsets). -/
structure MetaEntry where
  msgCount  : Nat
  positions : List Nat
  deriving Repr, DecidableEq

/-- `PacketIdLog` record summary (`src/lavinmq/mqtt/packet_id_log.cr`, schema version 1). -/
structure PacketIdEntry where
  packetId  : Nat
  state     : UInt8
  segId     : Nat
  pos       : Nat
  checkByte : UInt8
  deriving Repr, DecidableEq

/-- Check byte MSB invariant mirroring `PacketIdLog#check_byte`. -/
def validPacketIdCheckByte (e : PacketIdEntry) : Prop :=
  e.checkByte &&& 0x80 = 0x80

/-- Stream `ConsumerOffsets` record (`src/lavinmq/amqp/stream/consumer_offsets.cr`). -/
structure ConsumerOffsetEntry where
  consumerTag : String
  offset      : Nat
  filePos     : Nat
  deriving Repr, DecidableEq

/-- Complete schema v4 segment triple (`msgs.<10d>`, `meta.<10d>`, `acks.<10d>`). -/
structure SegmentTriple where
  segId     : Nat
  msgs      : MMapRegion
  metaFile  : MMapRegion
  acks      : MMapRegion
  metaEntry : MetaEntry
  ackList   : List Nat
  deriving Repr

/-- Unified queue storage state combining schema v4 segment triple with `PacketIdLog`
    and stream `ConsumerOffsets`. -/
structure QueueStorageState where
  segment         : SegmentTriple
  packetIdLog     : List PacketIdEntry
  consumerOffsets : List ConsumerOffsetEntry
  deriving Repr

/-- Structural invariant for a live schema v4 segment triple. -/
def SegmentTripleInv (t : SegmentTriple) : Prop :=
  MMapInv t.msgs ∧
  MMapInv t.metaFile ∧
  MMapInv t.acks ∧
  schemaHeaderSize ≤ t.msgs.writePos ∧
  schemaHeaderSize ≤ t.msgs.committedSize

/-- Construct an initialized schema v4 segment triple with header version `4`. -/
def SegmentTriple.init (segId cap : Nat) (_hCap : schemaHeaderSize ≤ cap) : SegmentTriple :=
  let hdr := encodeLenLE schemaVersionV4
  let msgsBytes := hdr ++ List.replicate (cap - schemaHeaderSize) 0
  { segId := segId
    msgs := {
      bytes := msgsBytes
      capacity := cap
      writePos := schemaHeaderSize
      committedSize := schemaHeaderSize
      committedSnapshot := hdr
      sizeOrder := .release
      backpatchPending := false
      dirtyFrom := schemaHeaderSize
      mapped := true
      ownerPerm := FracPerm.full
      leasePerms := []
      leases := 0
      closeRequested := false
      closed := false
    }
    metaFile := MMapRegion.init cap
    acks := MMapRegion.init cap
    metaEntry := { msgCount := 0, positions := [] }
    ackList := [] }

theorem segmentTriple_init_inv (segId cap : Nat) (hCap : schemaHeaderSize ≤ cap) :
    SegmentTripleInv (SegmentTriple.init segId cap hCap) := by
  refine ⟨?_, init_satisfies_inv cap, init_satisfies_inv cap, Nat.le_refl _, Nat.le_refl _⟩
  unfold MMapInv SegmentTriple.init
  refine ⟨?_, hCap, Nat.le_refl _, ?_, rfl, ?_, rfl, rfl, ?_, ?_⟩
  · simp [encodeLenLE]
    unfold schemaHeaderSize at hCap ⊢
    omega
  · simp [encodeLenLE, schemaHeaderSize]
  · intro h; cases h
  · intro h; cases h
  · simp [leasePermSumEqOne, leaseRatSum, FracPerm.full]

theorem segmentTriple_init_inv_nonvacuous :
    ∃ (_segId cap : Nat), schemaHeaderSize ≤ cap :=
  ⟨0, 128, by decide⟩

/-- Filter recovered `(offset, record)` pairs by durable `acks.<10d>` positions to compute
    live messages (preventing phantom redelivery of already-acked messages). -/
def liveMessages (recs : List (Nat × MsgRecord)) (durableAcks : List Nat) : List (Nat × MsgRecord) :=
  recs.filter (fun p => !durableAcks.contains p.1)

/-- Attach byte positions starting at `off` to a list of records. -/
def indexMsgRecords : Nat → List MsgRecord → List (Nat × MsgRecord)
  | _,   []      => []
  | off, r :: rs => (off, r) :: indexMsgRecords (off + (encodeMsgRecord r).length) rs

/-- No silent loss & no phantom redelivery for durable acked vs unacked messages. -/
theorem liveMessages_exact_iff (recs : List (Nat × MsgRecord)) (durableAcks : List Nat)
    (p : Nat × MsgRecord) :
    p ∈ liveMessages recs durableAcks ↔ p ∈ recs ∧ durableAcks.contains p.1 = false := by
  unfold liveMessages
  simp [List.mem_filter]

/-! ## Part 2: Exact Model of `Follower#already_synced` (`follower.cr:530-538`) -/

/-- Exact model of `Follower#already_synced(path, offset, length)` returning
    `(skip, updatedBaseline)`. -/
def alreadySynced (baseline : Option Nat) (offset len : Nat) : Nat × Option Nat :=
  match baseline with
  | none   => (0, none)
  | some b =>
    if offset + len ≤ b then
      (len, some b)           -- entirely in full_sync snapshot
    else if offset < b then
      (b - offset, some b)    -- straddles the cut: follower has the head
    else
      (0, none)               -- caught up: baseline entry dropped

theorem alreadySynced_skips_when_covered (b offset len : Nat) (hCov : offset + len ≤ b) :
    alreadySynced (some b) offset len = (len, some b) := by
  simp [alreadySynced, hCov]

theorem alreadySynced_skips_when_covered_nonvacuous :
    ∃ (b offset len : Nat), offset + len ≤ b :=
  ⟨20, 4, 16, by decide⟩

theorem alreadySynced_zero_when_past_cut (b offset len : Nat) (hPast : b ≤ offset) (hLen : 0 < len) :
    alreadySynced (some b) offset len = (0, none) := by
  have h1 : ¬ (offset + len ≤ b) := by omega
  have h2 : ¬ (offset < b) := by omega
  simp [alreadySynced, h1, h2]

theorem alreadySynced_zero_when_past_cut_nonvacuous :
    ∃ (b offset len : Nat), b ≤ offset ∧ 0 < len :=
  ⟨4, 4, 16, by decide, by decide⟩

theorem alreadySynced_straddle (b offset len : Nat) (hLt : offset < b) (hGt : b < offset + len) :
    alreadySynced (some b) offset len = (b - offset, some b) := by
  have h1 : ¬ (offset + len ≤ b) := by omega
  simp [alreadySynced, h1, hLt]

theorem alreadySynced_straddle_nonvacuous :
    ∃ (b offset len : Nat), offset < b ∧ b < offset + len :=
  ⟨10, 4, 16, by decide, by decide⟩

/-! ## Part 3: Baseline Bug #1 — Failover Silent Message Loss (`lukas8219/lavinmq#1` §B.4)

Models the exact interleaving of:
1. `Message#to_io(MFile)` writing `0i64` placeholder + body (advancing live `mfile.size`).
2. `Replication::Server#snapshot_sizes` capturing live `cut = mfile.size = pos + len` BEFORE
   `io.write_at(pos, @timestamp)` runs.
3. `follower.full_sync(cut)` copying `[0, pos + len)` containing `timestamp = 0`.
4. `io.write_at(pos, @timestamp)` completing on the leader.
5. `Replication::Server#append(path, pos, len)` querying `Follower#already_synced(path, pos, len)`,
   receiving `skip = len`, and sending NO bytes.
6. Failover calling `MessageStore#produce_metadata`, seeing `ts.zero?` at `pos`, and truncating
   the committed message silently! -/

/-- Phase of the baseline 3-step `Message#to_io(MFile)` write sequence. -/
inductive WriterPhase where
  | idle
  | wrotePlaceholder (pos : Nat)
  | wroteBody        (pos len : Nat)
  | backpatched      (pos len : Nat)
  deriving Repr, DecidableEq

/-- Joint leader × follower state in the baseline (unfixed) protocol. -/
structure JointBaselineState where
  leaderDisk       : List UInt8
  writerPhase      : WriterPhase
  pendingMsg       : MsgRecord
  followerDisk     : List UInt8
  followerBaseline : Option Nat
  capturedCut      : Option Nat
  lastSkip         : Option Nat
  deriving Repr

/-- Single atomic transition in the baseline leader × follower protocol. -/
inductive BaselineStep : JointBaselineState → JointBaselineState → Prop where
  /-- Step 1 of `Message#to_io(MFile)` (`message.cr:170-171`): write `0i64` placeholder. -/
  | writePlaceholder (s : JointBaselineState) (hIdle : s.writerPhase = .idle) :
      BaselineStep s { s with
        leaderDisk  := s.leaderDisk ++ encodeU64LE 0
        writerPhase := .wrotePlaceholder s.leaderDisk.length }
  /-- Step 2 of `Message#to_io(MFile)` (`message.cr:172`): write payload length + body. -/
  | writeBody (s : JointBaselineState) (pos : Nat)
      (hPhase : s.writerPhase = .wrotePlaceholder pos) :
      BaselineStep s { s with
        leaderDisk  := s.leaderDisk ++ encodeAfterTimestamp s.pendingMsg.payload
        writerPhase := .wroteBody pos (timestampSize + (encodeAfterTimestamp s.pendingMsg.payload).length) }
  /-- `Replication::Server#snapshot_sizes` + `full_sync(cut)` (`server.cr:306-322,440-442`):
      reads LIVE `mfile.size` (= `leaderDisk.length`), NOT a published `committedSize`! -/
  | snapshotAndFullSync (s : JointBaselineState) :
      BaselineStep s { s with
        followerDisk     := s.leaderDisk.take s.leaderDisk.length
        followerBaseline := some s.leaderDisk.length
        capturedCut      := some s.leaderDisk.length }
  /-- Step 3 of `Message#to_io(MFile)` (`message.cr:173`): `io.write_at(pos, @timestamp)`. -/
  | backpatchTimestamp (s : JointBaselineState) (pos len : Nat)
      (hPhase : s.writerPhase = .wroteBody pos len) :
      BaselineStep s { s with
        leaderDisk  := writeBytesAt s.leaderDisk pos (encodeU64LE s.pendingMsg.timestamp)
        writerPhase := .backpatched pos len }
  /-- `Replication::Server#append` (`server.cr:140-153`): queries `Follower#already_synced`
      and only sends `bytes[skip..]` if `skip < len`. -/
  | replicateAppend (s : JointBaselineState) (pos len : Nat)
      (hPhase : s.writerPhase = .backpatched pos len) :
      BaselineStep s { s with
        followerDisk     := s.followerDisk ++
          (if (alreadySynced s.followerBaseline pos len).1 < len
           then ((s.leaderDisk.drop pos).take len).drop (alreadySynced s.followerBaseline pos len).1
           else [])
        followerBaseline := (alreadySynced s.followerBaseline pos len).2
        lastSkip         := some (alreadySynced s.followerBaseline pos len).1 }

/-- Multi-step reachability in the baseline joint protocol. -/
inductive BaselineReachable : JointBaselineState → JointBaselineState → Prop where
  | refl (s : JointBaselineState) : BaselineReachable s s
  | step {s1 s2 s3 : JointBaselineState} :
      BaselineReachable s1 s2 → BaselineStep s2 s3 → BaselineReachable s1 s3

/-- Helper: overwriting the leading 8 bytes of `encodeU64LE 0 ++ rest` at offset `xs.length`
    with `encodeU64LE ts` produces `xs ++ encodeU64LE ts ++ rest`. -/
private theorem setByteAt_get_prefix (xs ys : List UInt8) (i : Nat) (b : UInt8) :
    setByteAt (xs ++ ys) (xs.length + i) b = xs ++ setByteAt ys i b := by
  induction xs with
  | nil =>
    simp
  | cons x xs ih =>
    simp only [List.cons_append, List.length_cons]
    have hidx : xs.length + 1 + i = (xs.length + i) + 1 := by omega
    rw [hidx]
    simp [setByteAt, ih]

private theorem writeBytesAt_prefix (xs ys bs : List UInt8) (i : Nat)
    (hfit : i + bs.length ≤ ys.length) :
    writeBytesAt (xs ++ ys) (xs.length + i) bs = xs ++ writeBytesAt ys i bs := by
  induction bs generalizing ys i with
  | nil => simp [writeBytesAt]
  | cons b bs ih =>
    have hi : i < ys.length := by simp at hfit; omega
    dsimp only [writeBytesAt]
    rw [setByteAt_get_prefix xs ys i b]
    have hlen : (setByteAt ys i b).length = ys.length := by
      -- Since i < ys.length, setByteAt preserves length.
      clear ih hfit
      induction ys generalizing i with
      | nil => cases hi
      | cons y ys' ihy =>
        cases i with
        | zero => simp [setByteAt]
        | succ i =>
          simp only [List.length_cons] at hi
          simp [setByteAt, ihy i (by omega)]
    have hidx : xs.length + i + 1 = xs.length + (i + 1) := by omega
    rw [hidx]
    exact ih (setByteAt ys i b) (i + 1) (by rw [hlen]; simp at hfit; omega)

private theorem writeBytesAt_overwrite_zero_u64 (ts : Nat) (after : List UInt8) :
    writeBytesAt (encodeU64LE 0 ++ after) 0 (encodeU64LE ts) = encodeU64LE ts ++ after := by
  simp [encodeU64LE, writeBytesAt, setByteAt]

/-- **Theorem 1 (Baseline Failover Silent Message Loss — `lukas8219/lavinmq#1` §B.4):**
    Concrete reachable trace starting from a valid schema v4 segment:
    1. Writer appends `0i64` placeholder + body for `msg` (`ts = 1700000001`, payload `[0xDE, 0xAD, 0xBE, 0xEF]`).
    2. `snapshot_sizes` captures `cut = pos + len` before `write_at(pos, @timestamp)` and `full_sync`
       ships `timestamp = 0` to the follower.
    3. Leader completes `write_at(pos, @timestamp)` (so leader's `produce_metadata` sees `[msg]`).
    4. `Follower#already_synced(path, pos, len)` returns `skip = len`, so `append` skips sending `msg`!
    5. On failover, follower's `produce_metadata` sees `ts.zero?` at `pos` and truncates the entire
       message record, yielding `[]` — **silently dropping the committed message!** -/
theorem baseline_failover_silent_message_loss :
    let msg : MsgRecord := { timestamp := 1700000001, payload := [0xDE, 0xAD, 0xBE, 0xEF] }
    let initHdr := encodeLenLE schemaVersionV4
    let s0 : JointBaselineState := {
      leaderDisk       := initHdr
      writerPhase      := .idle
      pendingMsg       := msg
      followerDisk     := []
      followerBaseline := none
      capturedCut      := none
      lastSkip         := none
    }
    let pos := initHdr.length
    let len := (encodeMsgRecord msg).length
    ∃ sFinal : JointBaselineState,
      BaselineReachable s0 sFinal ∧
      sFinal.capturedCut = some (pos + len) ∧
      sFinal.lastSkip = some len ∧
      produceMetadata sFinal.leaderDisk = ([msg], []) ∧
      produceMetadata sFinal.followerDisk = ([], encodePlaceholderRecord msg.payload) := by
  intro msg initHdr s0 pos len
  have hvalid : ValidMsgRecord msg := by
    simp [msg, ValidMsgRecord, u64Bound, maxFrameLenBound]
  -- Step 1: writePlaceholder
  let s1 : JointBaselineState := { s0 with
    leaderDisk  := initHdr ++ encodeU64LE 0
    writerPhase := .wrotePlaceholder pos }
  have h01 : BaselineStep s0 s1 := BaselineStep.writePlaceholder s0 rfl
  -- Step 2: writeBody
  let s2 : JointBaselineState := { s1 with
    leaderDisk  := initHdr ++ encodeU64LE 0 ++ encodeAfterTimestamp msg.payload
    writerPhase := .wroteBody pos len }
  have h12 : BaselineStep s1 s2 := by
    have hlen_eq : timestampSize + (encodeAfterTimestamp msg.payload).length = len := by
      simp [len, encodeMsgRecord_length, encodeAfterTimestamp, encodeLenLE,
        msgHeaderSize, timestampSize, msgLenFieldSize]
      omega
    have h := BaselineStep.writeBody s1 pos rfl
    simp only [s1, hlen_eq, List.append_assoc] at h ⊢
    exact h
  -- Step 3: snapshotAndFullSync (captures cut = pos + len with ts = 0!)
  have hs2_len : s2.leaderDisk.length = pos + len := by
    simp [s2, s1, pos, len, encodeMsgRecord_length, encodeAfterTimestamp, encodeU64LE, encodeLenLE,
      msgHeaderSize, timestampSize, msgLenFieldSize]
    omega
  let s3 : JointBaselineState := { s2 with
    followerDisk     := s2.leaderDisk
    followerBaseline := some (pos + len)
    capturedCut      := some (pos + len) }
  have h23 : BaselineStep s2 s3 := by
    have h := BaselineStep.snapshotAndFullSync s2
    rw [hs2_len, show s2.leaderDisk.take (pos + len) = s2.leaderDisk from by
      rw [← hs2_len]; simp] at h
    exact h
  -- Step 4: backpatchTimestamp on leader only
  let s4 : JointBaselineState := { s3 with
    leaderDisk  := initHdr ++ encodeMsgRecord msg
    writerPhase := .backpatched pos len }
  have h34 : BaselineStep s3 s4 := by
    have h := BaselineStep.backpatchTimestamp s3 pos len rfl
    have hwr : writeBytesAt s3.leaderDisk pos (encodeU64LE msg.timestamp) =
        initHdr ++ encodeMsgRecord msg := by
      have hdisk : s3.leaderDisk = initHdr ++ (encodeU64LE 0 ++ encodeAfterTimestamp msg.payload) := by
        simp [s3, s2, s1, List.append_assoc]
      rw [hdisk]
      have hfit : 0 + (encodeU64LE msg.timestamp).length ≤
          (encodeU64LE 0 ++ encodeAfterTimestamp msg.payload).length := by
        simp [encodeU64LE]
      have hp := writeBytesAt_prefix initHdr
        (encodeU64LE 0 ++ encodeAfterTimestamp msg.payload)
        (encodeU64LE msg.timestamp) 0 hfit
      simp only [Nat.add_zero] at hp
      rw [show pos = initHdr.length from rfl, hp, writeBytesAt_overwrite_zero_u64]
      rfl
    simpa [s4, hwr] using h
  -- Step 5: replicateAppend — alreadySynced returns skip = len, so NOTHING is sent!
  let s5 : JointBaselineState := { s4 with
    followerDisk     := s4.followerDisk
    followerBaseline := some (pos + len)
    lastSkip         := some len }
  have h45 : BaselineStep s4 s5 := by
    have h := BaselineStep.replicateAppend s4 pos len rfl
    have hskip : alreadySynced s4.followerBaseline pos len = (len, some (pos + len)) :=
      alreadySynced_skips_when_covered (pos + len) pos len (Nat.le_refl _)
    simpa [s5, hskip] using h
  -- Build reachability witness
  have hReach : BaselineReachable s0 s5 :=
    BaselineReachable.step
      (BaselineReachable.step
        (BaselineReachable.step
          (BaselineReachable.step
            (BaselineReachable.step (BaselineReachable.refl s0) h01)
            h12)
          h23)
        h34)
      h45
  refine ⟨s5, hReach, rfl, rfl, ?_, ?_⟩
  · -- Leader has the complete committed message `msg`
    have hldr : s5.leaderDisk = encodeMsgsSegment [msg] := by
      simp [s5, s4, initHdr, encodeMsgsSegment, encodeMsgRecords]
    rw [hldr]
    exact produceMetadata_encodeMsgsSegment [msg] (by
      intro r hr; simp at hr; subst hr; exact hvalid)
  · -- Follower sees `ts = 0`, truncates `msg` silently, and recovers `[]`!
    have hflw : s5.followerDisk = encodeLenLE schemaVersionV4 ++ encodePlaceholderRecord msg.payload := by
      simp [s5, s4, s3, s2, s1, initHdr, encodePlaceholderRecord, List.append_assoc]
    rw [hflw]
    unfold produceMetadata
    have hver : decodeLenLE
        (UInt8.ofNat (schemaVersionV4 % 256))
        (UInt8.ofNat ((schemaVersionV4 / 256) % 256))
        (UInt8.ofNat ((schemaVersionV4 / 65536) % 256))
        (UInt8.ofNat ((schemaVersionV4 / 16777216) % 256)) = schemaVersionV4 := rfl
    simp only [encodeLenLE, List.cons_append, List.nil_append, hver, beq_self_eq_true, ↓reduceIte]
    have := parseMsgRecordsAux_zero_timestamp_stops
      (encodePlaceholderRecord msg.payload).length msg.payload []
    simpa using this

/-- General form: whenever `cut = pos + len` is captured before `write_at(pos, @timestamp)`,
    `alreadySynced` skips the entire record (`skip = len`) and `produceMetadata` drops it. -/
theorem baseline_already_synced_skips_backpatch
    (syncedPrefix : List MsgRecord) (pending : MsgRecord)
    (hPrefix : AllValidMsgRecords syncedPrefix)
    (hPending : ValidMsgRecord pending) :
    let pos := (encodeMsgsSegment syncedPrefix).length
    let len := (encodeMsgRecord pending).length
    let cut := pos + len
    let followerBytes := encodeMsgsSegment syncedPrefix ++ encodePlaceholderRecord pending.payload
    alreadySynced (some cut) pos len = (len, some cut) ∧
    produceMetadata (encodeMsgsSegment (syncedPrefix ++ [pending])) =
      (syncedPrefix ++ [pending], []) ∧
    produceMetadata followerBytes =
      (syncedPrefix, encodePlaceholderRecord pending.payload) := by
  intro pos len cut followerBytes
  refine ⟨alreadySynced_skips_when_covered cut pos len (Nat.le_refl _), ?_, ?_⟩
  · apply produceMetadata_encodeMsgsSegment
    intro r hr
    rw [List.mem_append] at hr
    rcases hr with h | h
    · exact hPrefix r h
    · simp at h; subst h; exact hPending
  · unfold followerBytes encodeMsgsSegment produceMetadata
    have hver : decodeLenLE
        (UInt8.ofNat (schemaVersionV4 % 256))
        (UInt8.ofNat ((schemaVersionV4 / 256) % 256))
        (UInt8.ofNat ((schemaVersionV4 / 65536) % 256))
        (UInt8.ofNat ((schemaVersionV4 / 16777216) % 256)) = schemaVersionV4 := rfl
    simp only [encodeLenLE, List.cons_append, List.nil_append, List.append_assoc,
      hver, beq_self_eq_true, ↓reduceIte]
    have hFuel : syncedPrefix.length ≤
        (encodeMsgRecords syncedPrefix ++ encodePlaceholderRecord pending.payload).length := by
      rw [List.length_append]
      exact Nat.le_trans (encodeMsgRecords_length_ge_count syncedPrefix) (Nat.le_add_right _ _)
    have hparse := parseMsgRecordsAux_encodeMsgRecords_append
      (encodeMsgRecords syncedPrefix ++ encodePlaceholderRecord pending.payload).length
      syncedPrefix (encodePlaceholderRecord pending.payload) hPrefix hFuel
    have hstop := parseMsgRecordsAux_zero_timestamp_stops
      ((encodeMsgRecords syncedPrefix ++ encodePlaceholderRecord pending.payload).length -
        syncedPrefix.length) pending.payload []
    simp only [List.append_nil] at hstop
    rw [hstop] at hparse
    simpa [produceMetadata] using hparse

theorem baseline_already_synced_skips_backpatch_nonvacuous :
    ∃ (syncedPrefix : List MsgRecord) (pending : MsgRecord),
      AllValidMsgRecords syncedPrefix ∧ ValidMsgRecord pending :=
  ⟨[{ timestamp := 100, payload := [0x01] }],
   { timestamp := 200, payload := [0x02, 0x03] },
   by intro r hr; simp at hr; subst hr; simp [ValidMsgRecord, u64Bound, maxFrameLenBound],
   by simp [ValidMsgRecord, u64Bound, maxFrameLenBound]⟩

/-! ## Part 4: Baseline Bug #2 — Missing-Lease `SIGSEGV` Hazard (`#append` / `#replace_file`)

Both `Replication::Server#append` (`server.cr:140-153`) and `Replication::Server#replace_file`
(`server.cr:123-134`) call `mfile.to_slice` directly without acquiring an `MFile` lease.
Because `leases = 0` and the owner retains `FracPerm.full`, `MFile#close` / `munmap` succeeds
while the unleased reader is still dereferencing the raw mmap pointer. -/

/-- Identifies which unleased replication read path obtained the raw slice pointer. -/
inductive UnleasedReadSite where
  | serverAppend
  | serverReplaceFile
  deriving Repr, DecidableEq

/-- State tracking an unleased `mfile.to_slice` reader racing against `munmap` / `close`. -/
structure UnleasedReadState where
  region       : MMapRegion
  activeRead   : Option (UnleasedReadSite × Nat)
  segfaultHit  : Bool
  deriving Repr

/-- Unleased `to_slice` capture (does NOT call `tryLease?`, leaving `region.leases = 0`). -/
def beginUnleasedSlice (s : UnleasedReadState) (site : UnleasedReadSite) (offset : Nat) :
    Option UnleasedReadState :=
  if s.region.mapped && decide (offset < s.region.capacity) then
    some { s with activeRead := some (site, offset) }
  else
    none

/-- Unleased slice dereference: triggers `SIGSEGV` if the backing region has been unmapped! -/
def derefUnleasedSlice (s : UnleasedReadState) : UnleasedReadState :=
  match s.activeRead with
  | none => s
  | some _ =>
    if s.region.mapped then s
    else { s with segfaultHit := true }

/-- **Theorem 2a (Baseline `Replication::Server#append` Missing-Lease `SIGSEGV`):**
    `append` calls `mfile.to_slice(pos, length)` with `leases = 0`, allowing concurrent
    `requestClose` + `munmap?` to unmap the backing pages before the slice is sent to followers. -/
theorem baseline_append_missing_lease_sigsegv :
    ∃ s0 s1 s2 s3 s4 : UnleasedReadState,
      MMapInv s0.region ∧
      beginUnleasedSlice s0 .serverAppend 4 = some s1 ∧
      s2 = { s1 with region := requestClose s1.region } ∧
      munmap? s2.region FracPerm.full = some s3.region ∧
      s3.activeRead = some (.serverAppend, 4) ∧
      s4 = derefUnleasedSlice s3 ∧
      s3.region.mapped = false ∧
      s3.region.closed = true ∧
      s4.segfaultHit = true := by
  let r0 := MMapRegion.init 64
  let r1 := requestClose r0
  let r2 := { r1 with mapped := false, closed := true }
  let s0 : UnleasedReadState := { region := r0, activeRead := none, segfaultHit := false }
  let s1 : UnleasedReadState := { region := r0, activeRead := some (.serverAppend, 4), segfaultHit := false }
  let s2 : UnleasedReadState := { region := r1, activeRead := some (.serverAppend, 4), segfaultHit := false }
  let s3 : UnleasedReadState := { region := r2, activeRead := some (.serverAppend, 4), segfaultHit := false }
  let s4 : UnleasedReadState := { region := r2, activeRead := some (.serverAppend, 4), segfaultHit := true }
  refine ⟨s0, s1, s2, s3, s4, init_satisfies_inv 64, rfl, rfl, ?_, rfl, rfl, rfl, rfl, rfl⟩
  simp [munmap?, s2, s3, r2, r1, r0, requestClose, MMapRegion.init, FracPerm.isFull, FracPerm.full]

/-- **Theorem 2b (Baseline `Replication::Server#replace_file` Missing-Lease `SIGSEGV`):**
    `replace_file` calls `mfile.to_slice` with `leases = 0`, allowing concurrent
    `requestClose` + `munmap?` to invalidate the slice before `f.replace(path, bytes)` completes. -/
theorem baseline_replace_file_missing_lease_sigsegv :
    ∃ s0 s1 s2 s3 s4 : UnleasedReadState,
      MMapInv s0.region ∧
      beginUnleasedSlice s0 .serverReplaceFile 0 = some s1 ∧
      s2 = { s1 with region := requestClose s1.region } ∧
      munmap? s2.region FracPerm.full = some s3.region ∧
      s3.activeRead = some (.serverReplaceFile, 0) ∧
      s4 = derefUnleasedSlice s3 ∧
      s3.region.mapped = false ∧
      s3.region.closed = true ∧
      s4.segfaultHit = true := by
  let r0 := MMapRegion.init 64
  let r1 := requestClose r0
  let r2 := { r1 with mapped := false, closed := true }
  let s0 : UnleasedReadState := { region := r0, activeRead := none, segfaultHit := false }
  let s1 : UnleasedReadState := { region := r0, activeRead := some (.serverReplaceFile, 0), segfaultHit := false }
  let s2 : UnleasedReadState := { region := r1, activeRead := some (.serverReplaceFile, 0), segfaultHit := false }
  let s3 : UnleasedReadState := { region := r2, activeRead := some (.serverReplaceFile, 0), segfaultHit := false }
  let s4 : UnleasedReadState := { region := r2, activeRead := some (.serverReplaceFile, 0), segfaultHit := true }
  refine ⟨s0, s1, s2, s3, s4, init_satisfies_inv 64, rfl, rfl, ?_, rfl, rfl, rfl, rfl, rfl⟩
  simp [munmap?, s2, s3, r2, r1, r0, requestClose, MMapRegion.init, FracPerm.isFull, FracPerm.full]

/-- General hazard: any unleased `to_slice` reader (`leases = 0`) can overlap `munmap?` / `close`. -/
theorem baseline_unleased_slice_overlaps_munmap
    (s : MMapRegion) (callerPerm : FracPerm)
    (hInv : MMapInv s)
    (hMapped : s.mapped = true)
    (hCloseReq : s.closeRequested = true)
    (hNoLease : s.leases = 0)
    (hFull : FracPerm.isFull callerPerm) :
    ∃ s' : MMapRegion,
      munmap? s callerPerm = some s' ∧
      MMapInv s' ∧
      s'.mapped = false ∧
      s'.closed = true := by
  have hcond : (s.mapped && s.closeRequested && s.leases == 0 &&
      decide (FracPerm.isFull callerPerm)) = true := by
    simp [hMapped, hCloseReq, hNoLease, hFull]
  refine ⟨{ s with mapped := false, closed := true }, ?_, ?_, rfl, rfl⟩
  · simp [munmap?, hcond]
  · exact munmap_preserves_inv s { s with mapped := false, closed := true } callerPerm hInv
      (by simp [munmap?, hcond])

theorem baseline_unleased_slice_overlaps_munmap_nonvacuous :
    ∃ (s : MMapRegion) (callerPerm : FracPerm),
      MMapInv s ∧ s.mapped = true ∧ s.closeRequested = true ∧
      s.leases = 0 ∧ FracPerm.isFull callerPerm := by
  let s := requestClose (MMapRegion.init 64)
  refine ⟨s, FracPerm.full, ?_, rfl, rfl, rfl, rfl⟩
  simp [MMapInv, s, requestClose, MMapRegion.init, leasePermSumEqOne, leaseRatSum,
    FracPerm.full, MemoryOrder.hasRelease]

/-! ## Part 5: Fixed Isolated Protocol — Concurrent Memory Safety under `preview_mt`

Replication reads acquire an `MFile` lease via `CrystalStorage.tryLease?`, splitting a strictly
positive `FracPerm` share into `leasePerms`, read exclusively via `:acquire`-ordered
`readCommitted?`, and release via `releaseHeadLease?` upon completion. -/

/-- Read a contiguous slice `[offset, offset + len)` via `:acquire`-ordered `readCommitted?`. -/
def readCommittedSlice? (s : MMapRegion) (order : MemoryOrder) (offset len : Nat) :
    Option (List UInt8) :=
  match len with
  | 0 => if s.mapped && order.hasAcquire && decide (offset ≤ s.committedSize) then some [] else none
  | len + 1 =>
    match readCommitted? s order offset, readCommittedSlice? s order (offset + 1) len with
    | some b, some rest => some (b :: rest)
    | _, _ => none

/-- Leased `Replication::Server#append` read: acquires `FracPerm` lease, reads committed bytes. -/
def leasedAppendRead? (s : MMapRegion) (offset len : Nat) :
    Option (MMapRegion × FracPerm × List UInt8) :=
  match tryLease? s with
  | none => none
  | some (s', lp) =>
    match readCommittedSlice? s' .acquire offset len with
    | none => none
    | some bytes => some (s', lp, bytes)

/-- Leased `Replication::Server#replace_file` read: acquires `FracPerm` lease, reads `[0, committedSize)`. -/
def leasedReplaceFileRead? (s : MMapRegion) :
    Option (MMapRegion × FracPerm × List UInt8) :=
  leasedAppendRead? s 0 s.committedSize

/-- **Theorem 3a (Fixed `MFile` Lease Blocks `munmap`, `ftruncate`, and Shrinking `mremap`):**
    Acquiring a lease via `tryLease?` grants a strictly positive `FracPerm` share and blocks
    all three reclamation/shrinking primitives for every caller permission and target capacity. -/
theorem leased_read_blocks_munmap_ftruncate_shrink
    (s s' : MMapRegion) (lp : FracPerm) (callerPerm : FracPerm) (newCap : Nat)
    (hInv : MMapInv s)
    (hLease : tryLease? s = some (s', lp)) :
    MMapInv s' ∧
    FracPerm.canRead lp ∧
    s'.mapped = true ∧
    s'.closed = false ∧
    ¬ FracPerm.isFull s'.ownerPerm ∧
    munmap? s' callerPerm = none ∧
    ftruncate? s' callerPerm newCap = none ∧
    shrinkMremap? s' callerPerm newCap = none := by
  have hInv' : MMapInv s' := tryLease_preserves_inv s s' lp hInv hLease
  have hActive : ∃ rest : List FracPerm, s'.leasePerms = lp :: rest := by
    unfold tryLease? at hLease
    by_cases hc : s.closeRequested || s.closed
    · simp [hc] at hLease
    · simp [hc] at hLease
      rcases hLease with ⟨rfl, rfl⟩
      exact ⟨s.leasePerms, rfl⟩
  rcases hActive with ⟨rest, hAct⟩
  have hSafe := no_uaf_with_active_lease s' lp rest callerPerm newCap hInv' hAct
  exact ⟨hInv', lp.num_pos, hSafe.1, hSafe.2.1, hSafe.2.2.1,
    hSafe.2.2.2.1, hSafe.2.2.2.2.1, hSafe.2.2.2.2.2⟩

theorem leased_read_blocks_munmap_ftruncate_shrink_nonvacuous :
    ∃ (s s' : MMapRegion) (lp : FracPerm) (_callerPerm : FracPerm) (_newCap : Nat),
      MMapInv s ∧ tryLease? s = some (s', lp) := by
  rcases tryLease_preserves_inv_nonvacuous with ⟨s, s', lp, hInv, hLease⟩
  exact ⟨s, s', lp, FracPerm.full, 8, hInv, hLease⟩

/-- Helper: successful `readCommittedSlice?` guarantees the entire slice lies in `committedSize`. -/
theorem readCommittedSlice_bounds (s : MMapRegion) (order : MemoryOrder) (offset len : Nat)
    (bytes : List UInt8)
    (hRead : readCommittedSlice? s order offset len = some bytes) :
    order.hasAcquire = true ∧ offset + len ≤ s.committedSize ∧ bytes.length = len := by
  induction len generalizing offset bytes with
  | zero =>
    unfold readCommittedSlice? at hRead
    by_cases hc : s.mapped && order.hasAcquire && decide (offset ≤ s.committedSize)
    · simp [hc] at hRead
      subst hRead
      have hAcq : order.hasAcquire = true := by
        cases h : order.hasAcquire <;> simp [h] at hc ⊢
      have hLe : offset ≤ s.committedSize := by
        by_cases h : offset ≤ s.committedSize
        · exact h
        · simp [h] at hc
      exact ⟨hAcq, by omega, rfl⟩
    · simp [hc] at hRead
  | succ len ih =>
    unfold readCommittedSlice? at hRead
    cases hHead : readCommitted? s order offset with
    | none => simp [hHead] at hRead
    | some b =>
      cases hTail : readCommittedSlice? s order (offset + 1) len with
      | none => simp [hHead, hTail] at hRead
      | some rest =>
        simp [hHead, hTail] at hRead
        subst hRead
        have h := ih (offset + 1) rest hTail
        exact ⟨h.1, by omega, by simp [h.2.2]⟩

theorem readCommittedSlice_bounds_nonvacuous :
    ∃ (s : MMapRegion) (order : MemoryOrder) (offset len : Nat) (bytes : List UInt8),
      readCommittedSlice? s order offset len = some bytes := by
  let s := (SegmentTriple.init 0 16 (by decide)).msgs
  refine ⟨s, .acquire, 0, 4, encodeLenLE schemaVersionV4, ?_⟩
  simp [readCommittedSlice?, readCommitted?, s, SegmentTriple.init, encodeLenLE,
    schemaVersionV4, schemaHeaderSize, MemoryOrder.hasAcquire]

/-- **Theorem 3b (Leased `#append` and `#replace_file` Memory Safety):**
    Both fixed replication read paths hold a positive `FracPerm` lease, read strictly within
    `committedSize ≤ writePos ≤ capacity`, and block `munmap?`, `ftruncate?`, and `shrinkMremap?`. -/
theorem leased_append_memory_safe
    (s s' : MMapRegion) (lp : FracPerm) (bytes : List UInt8)
    (offset len : Nat) (callerPerm : FracPerm) (newCap : Nat)
    (hInv : MMapInv s)
    (hRead : leasedAppendRead? s offset len = some (s', lp, bytes)) :
    MMapInv s' ∧
    FracPerm.canRead lp ∧
    offset + len ≤ s'.committedSize ∧
    s'.committedSize ≤ s'.capacity ∧
    bytes.length = len ∧
    munmap? s' callerPerm = none ∧
    ftruncate? s' callerPerm newCap = none ∧
    shrinkMremap? s' callerPerm newCap = none := by
  unfold leasedAppendRead? at hRead
  cases hL : tryLease? s with
  | none => simp [hL] at hRead
  | some p =>
    rcases p with ⟨s1, lp1⟩
    simp only [hL] at hRead
    cases hS : readCommittedSlice? s1 .acquire offset len with
    | none => simp [hS] at hRead
    | some bs =>
      simp only [hS, Option.some.injEq, Prod.mk.injEq] at hRead
      rcases hRead with ⟨rfl, rfl, rfl⟩
      have hSafe := leased_read_blocks_munmap_ftruncate_shrink s s1 lp1 callerPerm newCap hInv hL
      have hBnd := readCommittedSlice_bounds s1 .acquire offset len bs hS
      have hCap : s1.committedSize ≤ s1.capacity := Nat.le_trans hSafe.1.2.2.1 hSafe.1.2.1
      exact ⟨hSafe.1, hSafe.2.1, hBnd.2.1, hCap, hBnd.2.2,
        hSafe.2.2.2.2.2.1, hSafe.2.2.2.2.2.2.1, hSafe.2.2.2.2.2.2.2⟩

theorem leased_append_memory_safe_nonvacuous :
    ∃ (s s' : MMapRegion) (lp : FracPerm) (bytes : List UInt8) (offset len : Nat),
      MMapInv s ∧ leasedAppendRead? s offset len = some (s', lp, bytes) := by
  let s := (SegmentTriple.init 0 16 (by decide)).msgs
  let s' := { s with ownerPerm := FracPerm.half, leasePerms := [FracPerm.half], leases := 1 }
  refine ⟨s, s', FracPerm.half, encodeLenLE schemaVersionV4, 0, 4,
    (segmentTriple_init_inv 0 16 (by decide)).1, ?_⟩
  simp [leasedAppendRead?, tryLease?, readCommittedSlice?, readCommitted?,
    s, s', SegmentTriple.init, encodeLenLE, schemaVersionV4, schemaHeaderSize,
    FracPerm.split, FracPerm.full, FracPerm.half, MemoryOrder.hasAcquire]

theorem leased_replace_file_memory_safe
    (s s' : MMapRegion) (lp : FracPerm) (bytes : List UInt8)
    (callerPerm : FracPerm) (newCap : Nat)
    (hInv : MMapInv s)
    (hRead : leasedReplaceFileRead? s = some (s', lp, bytes)) :
    MMapInv s' ∧
    FracPerm.canRead lp ∧
    bytes.length = s.committedSize ∧
    munmap? s' callerPerm = none ∧
    ftruncate? s' callerPerm newCap = none ∧
    shrinkMremap? s' callerPerm newCap = none := by
  unfold leasedReplaceFileRead? at hRead
  have h := leased_append_memory_safe s s' lp bytes 0 s.committedSize callerPerm newCap hInv hRead
  exact ⟨h.1, h.2.1, h.2.2.2.2.1, h.2.2.2.2.2.1, h.2.2.2.2.2.2.1, h.2.2.2.2.2.2.2⟩

theorem leased_replace_file_memory_safe_nonvacuous :
    ∃ (s s' : MMapRegion) (lp : FracPerm) (bytes : List UInt8),
      MMapInv s ∧ leasedReplaceFileRead? s = some (s', lp, bytes) := by
  let s := (SegmentTriple.init 0 16 (by decide)).msgs
  let s' := { s with ownerPerm := FracPerm.half, leasePerms := [FracPerm.half], leases := 1 }
  refine ⟨s, s', FracPerm.half, encodeLenLE schemaVersionV4,
    (segmentTriple_init_inv 0 16 (by decide)).1, ?_⟩
  simp [leasedReplaceFileRead?, leasedAppendRead?, tryLease?, readCommittedSlice?, readCommitted?,
    s, s', SegmentTriple.init, encodeLenLE, schemaVersionV4, schemaHeaderSize,
    FracPerm.split, FracPerm.full, FracPerm.half, MemoryOrder.hasAcquire]

/-- Both leased replication read paths are rejected once close is requested or completed. -/
theorem leased_reads_blocked_after_close_request
    (s : MMapRegion) (offset len : Nat) (hClose : s.closeRequested = true) :
    leasedAppendRead? s offset len = none ∧ leasedReplaceFileRead? s = none := by
  have h := tryLease_blocked_when_close_requested s hClose
  simp [leasedAppendRead?, leasedReplaceFileRead?, h]

theorem leased_reads_blocked_after_close_request_nonvacuous :
    ∃ (s : MMapRegion) (_offset _len : Nat), s.closeRequested = true :=
  ⟨requestClose (MMapRegion.init 16), 0, 4, rfl⟩

/-- Releasing the lease restores `MMapInv` and allows reclamation once all leases drain. -/
theorem leased_read_release_restores_inv
    (s s1 s2 : MMapRegion) (lp : FracPerm)
    (hInv : MMapInv s)
    (hLease : tryLease? s = some (s1, lp))
    (hRel : releaseHeadLease? s1 = some s2) :
    MMapInv s2 ∧ s2.leases = s.leases := by
  have hInv1 := tryLease_preserves_inv s s1 lp hInv hLease
  have hInv2 := releaseHeadLease_preserves_inv s1 s2 hInv1 hRel
  have hCnt : s2.leases = s.leases := by
    unfold tryLease? at hLease
    by_cases hc : s.closeRequested || s.closed
    · simp [hc] at hLease
    · simp [hc] at hLease
      rcases hLease with ⟨rfl, rfl⟩
      unfold releaseHeadLease? at hRel
      simp only [] at hRel
      cases hm : FracPerm.merge (FracPerm.split s.ownerPerm).1 (FracPerm.split s.ownerPerm).2 with
      | none => simp [hm] at hRel
      | some owner' =>
        simp [hm] at hRel
        subst hRel
        simp
  exact ⟨hInv2, hCnt⟩

theorem leased_read_release_restores_inv_nonvacuous :
    ∃ (s s1 s2 : MMapRegion) (lp : FracPerm),
      MMapInv s ∧ tryLease? s = some (s1, lp) ∧ releaseHeadLease? s1 = some s2 := by
  let s := MMapRegion.init 16
  let s1 := { s with ownerPerm := FracPerm.half, leasePerms := [FracPerm.half], leases := 1 }
  rcases owner_merge_lease_succeeds FracPerm.half FracPerm.half []
    (by simp [leasePermSumEqOne, leaseRatSum, FracPerm.half]) with ⟨m, hm, _⟩
  let s2 := { s1 with ownerPerm := m, leasePerms := [], leases := 0 }
  refine ⟨s, s1, s2, FracPerm.half, init_satisfies_inv 16, ?_, ?_⟩
  · simp [tryLease?, s, s1, MMapRegion.init, FracPerm.split, FracPerm.full, FracPerm.half]
  · simp [releaseHeadLease?, s1, s2, hm]

/-! ## Part 6: Fixed Isolated Protocol — Crash & Failover Consistency

The fixed writer updates `committedSize` with `:release` ordering ONLY after `write_at(pos, @timestamp)`
completes (`finishBackpatch`). `Replication::Server#snapshot_sizes` reads `committedSize` with
`:acquire` ordering. -/

/-- State of the fixed isolated schema v4 segment protocol. -/
structure FixedSegmentState where
  region           : MMapRegion
  committedRecords : List MsgRecord
  pendingMsg       : Option MsgRecord
  writerPhase      : WriterPhase
  followerDisk     : List UInt8
  followerBaseline : Option Nat
  deriving Repr

/-- Core invariant of the fixed isolated segment protocol:
    1. `region` satisfies `MMapInv` (fractional lease conservation + release/acquire cursor separation).
    2. Schema v4 header is always committed (`4 ≤ committedSize`).
    3. Every record in `committedRecords` is valid (`0 < timestamp < 2^64`, `payload.length < 2^32`).
    4. Any in-flight `pendingMsg` is valid (`0 < timestamp < 2^64`, `payload.length < 2^32`).
    5. The `:release`-published `committedSnapshot` equals `encodeMsgsSegment committedRecords`.
    6. When `writerPhase = .idle`, no backpatch is pending. -/
def FixedSegmentInv (s : FixedSegmentState) : Prop :=
  MMapInv s.region ∧
  schemaHeaderSize ≤ s.region.committedSize ∧
  AllValidMsgRecords s.committedRecords ∧
  (∀ msg, s.pendingMsg = some msg → ValidMsgRecord msg) ∧
  s.region.committedSnapshot = encodeMsgsSegment s.committedRecords ∧
  (s.writerPhase = .idle → s.region.backpatchPending = false)

/-- Fixed `snapshot_sizes`: reads `committedSize` with `:acquire` ordering (never live `writePos`!). -/
def fixedSnapshotSizes? (s : MMapRegion) (order : MemoryOrder) : Option Nat :=
  if s.mapped && order.hasAcquire then
    some s.committedSize
  else
    none

/-- **Theorem 4a (Fixed `snapshot_sizes ≤ committedSize ≤ writePos`):** -/
theorem fixed_snapshot_sizes_le_committedSize
    (s : MMapRegion) (order : MemoryOrder) (cut : Nat)
    (hInv : MMapInv s)
    (hSnap : fixedSnapshotSizes? s order = some cut) :
    order.hasAcquire = true ∧ cut = s.committedSize ∧ cut ≤ s.committedSize ∧ cut ≤ s.writePos := by
  unfold fixedSnapshotSizes? at hSnap
  by_cases hc : s.mapped && order.hasAcquire
  · simp [hc] at hSnap
    subst hSnap
    have hAcq : order.hasAcquire = true := by
      cases h : order.hasAcquire <;> simp [h] at hc ⊢
    exact ⟨hAcq, rfl, Nat.le_refl _, hInv.2.2.1⟩
  · simp [hc] at hSnap

theorem fixed_snapshot_sizes_le_committedSize_nonvacuous :
    ∃ (s : MMapRegion) (order : MemoryOrder) (cut : Nat),
      MMapInv s ∧ fixedSnapshotSizes? s order = some cut := by
  let s := (SegmentTriple.init 0 16 (by decide)).msgs
  refine ⟨s, .acquire, schemaHeaderSize, (segmentTriple_init_inv 0 16 (by decide)).1, ?_⟩
  simp [fixedSnapshotSizes?, s, SegmentTriple.init, MemoryOrder.hasAcquire]

/-- Fixed writer operations over `FixedSegmentState`. -/
inductive FixedOp where
  | beginWrite     (msg : MsgRecord)       -- write 0i64 placeholder + set backpatchPending := true
  | writeBody                              -- append length + payload (committedSize unchanged)
  | finishBackpatch                        -- write_at(pos, @timestamp) + backpatchPending := false
  | publishCommit  (order : MemoryOrder)   -- publish committedSize with :release ordering
  | acquireLease                           -- tryLease? (FracPerm split)
  | releaseLease                           -- releaseHeadLease? (FracPerm merge)
  | snapshotAndSync (order : MemoryOrder)  -- fixedSnapshotSizes? + full_sync capped at committedSize
  | requestClose                           -- requestClose
  | unmap          (perm : FracPerm)       -- munmap? (requires leases = 0 & full perm)
  deriving Repr

/-- Write `data` into `buf` starting at `off`, preserving list length (assuming fit). -/
def writeBytesInBounds : List UInt8 → Nat → List UInt8 → List UInt8
  | buf, _,   []      => buf
  | buf, off, b :: bs => writeBytesInBounds (setByteInBounds buf off b) (off + 1) bs

private theorem writeBytesInBounds_length (buf : List UInt8) (off : Nat) (bs : List UInt8) :
    (writeBytesInBounds buf off bs).length = buf.length := by
  induction bs generalizing buf off with
  | nil => rfl
  | cons b bs ih =>
    dsimp only [writeBytesInBounds]
    rw [ih, setByteInBounds_length]

private theorem writeBytesInBounds_take_of_le (buf : List UInt8) (off k : Nat) (bs : List UInt8)
    (hle : k ≤ off) :
    (writeBytesInBounds buf off bs).take k = buf.take k := by
  induction bs generalizing buf off with
  | nil => rfl
  | cons b bs ih =>
    dsimp only [writeBytesInBounds]
    rw [ih _ _ (by omega), setByteInBounds_take_of_le _ _ _ _ hle]

private theorem setByteInBounds_prefix_eq (xs ys : List UInt8) (i : Nat) (b : UInt8) :
    setByteInBounds (xs ++ ys) (xs.length + i) b = xs ++ setByteInBounds ys i b := by
  induction xs with
  | nil => simp
  | cons x xs ih =>
    simp only [List.cons_append, List.length_cons]
    have hidx : xs.length + 1 + i = (xs.length + i) + 1 := by omega
    rw [hidx]
    simp [setByteInBounds, ih]

private theorem writeBytesInBounds_prefix_eq (xs ys bs : List UInt8) (i : Nat) :
    writeBytesInBounds (xs ++ ys) (xs.length + i) bs = xs ++ writeBytesInBounds ys i bs := by
  induction bs generalizing ys i with
  | nil => rfl
  | cons b bs ih =>
    dsimp only [writeBytesInBounds]
    rw [setByteInBounds_prefix_eq xs ys i b]
    have hidx : xs.length + i + 1 = xs.length + (i + 1) := by omega
    rw [hidx]
    exact ih (setByteInBounds ys i b) (i + 1)

private theorem writeBytesInBounds_zero_overwrite (bs rest : List UInt8) :
    writeBytesInBounds (List.replicate bs.length 0 ++ rest) 0 bs = bs ++ rest := by
  induction bs generalizing rest with
  | nil => simp [writeBytesInBounds]
  | cons b bs ih =>
    have hstep : setByteInBounds (List.replicate (bs.length + 1) 0 ++ rest) 0 b =
        b :: (List.replicate bs.length 0 ++ rest) := by
      simp [List.replicate_succ, setByteInBounds]
    have hcons : writeBytesInBounds (b :: (List.replicate bs.length 0 ++ rest)) 1 bs =
        b :: writeBytesInBounds (List.replicate bs.length 0 ++ rest) 0 bs := by
      clear hstep
      have h := writeBytesInBounds_prefix_eq [b] (List.replicate bs.length 0 ++ rest) bs 0
      simpa using h
    simp only [List.length_cons]
    dsimp only [writeBytesInBounds]
    rw [hstep, hcons, ih]
    rfl

/-- Guard predicate for the fixed segment `TokenSM`. -/
def fixedGuard (s : FixedSegmentState) (op : FixedOp) : Prop :=
  match op with
  | .beginWrite msg =>
    s.region.mapped = true ∧
    s.writerPhase = .idle ∧
    s.region.committedSize = s.region.writePos ∧
    ValidMsgRecord msg ∧
    s.region.writePos + (encodeMsgRecord msg).length ≤ s.region.capacity
  | .writeBody =>
    match s.writerPhase, s.pendingMsg with
    | .wrotePlaceholder pos, some msg =>
      s.region.mapped = true ∧
      s.region.writePos = pos + timestampSize ∧
      s.region.writePos + (encodeAfterTimestamp msg.payload).length ≤ s.region.capacity
    | _, _ => False
  | .finishBackpatch =>
    match s.writerPhase, s.pendingMsg with
    | .wroteBody pos len, some msg =>
      s.region.mapped = true ∧
      s.region.committedSize = pos ∧
      pos + len = s.region.writePos ∧
      len = (encodeMsgRecord msg).length ∧
      s.region.bytes.take s.region.writePos =
        encodeMsgsSegment s.committedRecords ++ encodePlaceholderRecord msg.payload
    | _, _ => False
  | .publishCommit order =>
    s.region.mapped = true ∧
    s.region.backpatchPending = false ∧
    order.hasRelease = true ∧
    match s.writerPhase, s.pendingMsg with
    | .backpatched _ _, some msg =>
      s.region.bytes.take s.region.writePos = encodeMsgsSegment (s.committedRecords ++ [msg])
    | _, _ => False
  | .acquireLease =>
    s.region.closeRequested = false ∧ s.region.closed = false
  | .releaseLease =>
    s.region.leasePerms.isEmpty = false
  | .snapshotAndSync order =>
    s.region.mapped = true ∧ order.hasAcquire = true
  | .requestClose => True
  | .unmap perm =>
    s.region.mapped = true ∧ s.region.closeRequested = true ∧
    s.region.leases = 0 ∧ FracPerm.isFull perm

/-- Step relation for the fixed segment `TokenSM`. -/
def fixedStep (s : FixedSegmentState) (op : FixedOp) (s' : FixedSegmentState) : Prop :=
  match op with
  | .beginWrite msg =>
    let pos := s.region.writePos
    let zeros := encodeU64LE 0
    s' = { s with
      region := { s.region with
        bytes            := writeBytesInBounds s.region.bytes pos zeros
        writePos         := pos + timestampSize
        backpatchPending := true
        dirtyFrom        := pos }
      pendingMsg  := some msg
      writerPhase := .wrotePlaceholder pos }
  | .writeBody =>
    match s.writerPhase, s.pendingMsg with
    | .wrotePlaceholder pos, some msg =>
      let after := encodeAfterTimestamp msg.payload
      let len := timestampSize + after.length
      s' = { s with
        region := { s.region with
          bytes    := writeBytesInBounds s.region.bytes s.region.writePos after
          writePos := s.region.writePos + after.length }
        writerPhase := .wroteBody pos len }
    | _, _ => False
  | .finishBackpatch =>
    match s.writerPhase, s.pendingMsg with
    | .wroteBody pos len, some msg =>
      let tsBytes := encodeU64LE msg.timestamp
      s' = { s with
        region := { s.region with
          bytes            := writeBytesInBounds s.region.bytes pos tsBytes
          backpatchPending := false }
        writerPhase := .backpatched pos len }
    | _, _ => False
  | .publishCommit order =>
    match s.pendingMsg, publishCommitted? s.region order with
    | some msg, some r' =>
      s' = { s with
        region           := r'
        committedRecords := s.committedRecords ++ [msg]
        pendingMsg       := none
        writerPhase      := .idle }
    | _, _ => False
  | .acquireLease =>
    ∃ r' lp, tryLease? s.region = some (r', lp) ∧ s' = { s with region := r' }
  | .releaseLease =>
    ∃ r', releaseHeadLease? s.region = some r' ∧ s' = { s with region := r' }
  | .snapshotAndSync order =>
    ∃ cut, fixedSnapshotSizes? s.region order = some cut ∧
      s' = { s with
        followerDisk     := s.region.bytes.take cut
        followerBaseline := some cut }
  | .requestClose =>
    s' = { s with region := requestClose s.region }
  | .unmap perm =>
    ∃ r', munmap? s.region perm = some r' ∧ s' = { s with region := r' }

/-- Initial state of the fixed schema v4 segment protocol. -/
def FixedSegmentState.init (cap : Nat) (hCap : schemaHeaderSize ≤ cap) : FixedSegmentState :=
  { region           := (SegmentTriple.init 0 cap hCap).msgs
    committedRecords := []
    pendingMsg       := none
    writerPhase      := .idle
    followerDisk     := []
    followerBaseline := none }

theorem fixedSegment_init_inv (cap : Nat) (hCap : schemaHeaderSize ≤ cap) :
    FixedSegmentInv (FixedSegmentState.init cap hCap) := by
  have hTri := segmentTriple_init_inv 0 cap hCap
  refine ⟨hTri.1, hTri.2.2.2.2, ?_, ?_, ?_, fun _ => rfl⟩
  · intro r hr; cases hr
  · intro _ hm; cases hm
  · simp [FixedSegmentState.init, SegmentTriple.init, encodeMsgsSegment, encodeMsgRecords]

theorem fixedSegment_init_inv_nonvacuous :
    ∃ cap : Nat, schemaHeaderSize ≤ cap :=
  ⟨64, by decide⟩

/-- **Theorem 4b (Publish Blocked While Backpatch Pending):**
    During `beginWrite` (placeholder) and `writeBody` (`backpatchPending = true`),
    `publishCommitted?` is blocked for every memory order, and `fixedSnapshotSizes?`
    cannot expose the uncommitted placeholder or body. -/
theorem fixed_publish_blocked_before_backpatch
    (s : FixedSegmentState) (acqOrder relOrder : MemoryOrder) (i : Nat) (b : UInt8)
    (hInv : FixedSegmentInv s)
    (hPending : s.region.backpatchPending = true)
    (hRead : readCommitted? s.region acqOrder i = some b) :
    i < s.region.dirtyFrom ∧
    publishCommitted? s.region relOrder = none ∧
    s.region.committedSnapshot = encodeMsgsSegment s.committedRecords ∧
    produceMetadata s.region.committedSnapshot = (s.committedRecords, []) := by
  have hR := reader_never_observes_uncommitted_backpatch s.region acqOrder relOrder i b
    hInv.1 hPending hRead
  refine ⟨hR.2.1, hR.2.2.2.1, hInv.2.2.2.2.1, ?_⟩
  rw [hInv.2.2.2.2.1]
  exact produceMetadata_encodeMsgsSegment s.committedRecords hInv.2.2.1

theorem fixed_publish_blocked_before_backpatch_nonvacuous :
    ∃ (s : FixedSegmentState) (acqOrder _relOrder : MemoryOrder) (i : Nat) (b : UInt8),
      FixedSegmentInv s ∧ s.region.backpatchPending = true ∧
      readCommitted? s.region acqOrder i = some b := by
  let s0 := FixedSegmentState.init 32 (by decide)
  let s1 : FixedSegmentState := { s0 with
    region := { s0.region with
      bytes            := writeBytesInBounds s0.region.bytes 4 (encodeU64LE 0)
      writePos         := 12
      backpatchPending := true
      dirtyFrom        := 4 }
    pendingMsg  := some { timestamp := 1, payload := [0xAA] }
    writerPhase := .wrotePlaceholder 4 }
  refine ⟨s1, .acquire, .release, 0, 4, ?_, rfl, ?_⟩
  · have hInv0 := fixedSegment_init_inv 32 (by decide)
    refine ⟨?_, Nat.le_refl _, hInv0.2.2.1, ?_, hInv0.2.2.2.2.1, by intro h; cases h⟩
    · rcases hInv0.1 with ⟨hlen, _, hcs, hsnap, hord, _, hlcnt, hmap, hcl, hsum⟩
      refine ⟨by rw [writeBytesInBounds_length, hlen], by decide, by decide, ?_, hord,
        fun _ => by decide, hlcnt, hmap, hcl, hsum⟩
      dsimp only [s1]
      rw [writeBytesInBounds_take_of_le s0.region.bytes 4 s0.region.committedSize (encodeU64LE 0)
        (Nat.le_refl _)]
      exact hsnap
    · intro msg hm
      simp [s1] at hm
      subst hm
      simp [ValidMsgRecord, u64Bound, maxFrameLenBound]
  · simp [readCommitted?, s1, s0, FixedSegmentState.init, SegmentTriple.init,
      writeBytesInBounds, setByteInBounds, encodeU64LE, encodeLenLE,
      schemaVersionV4, schemaHeaderSize, MemoryOrder.hasAcquire]

/-- Step-by-step invariant preservation for the fixed segment protocol. -/
theorem fixedStep_preserves_inv (s s' : FixedSegmentState) (op : FixedOp)
    (hInv : FixedSegmentInv s) (hGuard : fixedGuard s op) (hStep : fixedStep s op s') :
    FixedSegmentInv s' := by
  rcases hInv with ⟨hM, hHdr, hRecs, hPendV, hSnap, hIdleBp⟩
  cases op with
  | beginWrite msg =>
    dsimp only [fixedGuard] at hGuard
    dsimp only [fixedStep] at hStep
    subst hStep
    rcases hGuard with ⟨_, _, hEq, hValid, hFit⟩
    rcases hM with ⟨hlen, _, _, hMsnap, hord, _, hlcnt, hmap, hcl, hsum⟩
    have hml : (encodeMsgRecord msg).length = msgHeaderSize + msg.payload.length :=
      encodeMsgRecord_length msg
    have htake : (writeBytesInBounds s.region.bytes s.region.writePos (encodeU64LE 0)).take
        s.region.committedSize = s.region.bytes.take s.region.committedSize :=
      writeBytesInBounds_take_of_le _ _ _ _ (by omega)
    refine ⟨⟨by rw [writeBytesInBounds_length, hlen],
      by dsimp only; simp [msgHeaderSize] at hml; omega,
      by dsimp only; omega,
      by dsimp only; rw [htake, hMsnap],
      hord, (fun _ => by dsimp only; omega), hlcnt, hmap, hcl, hsum⟩,
      hHdr, hRecs, (fun m hm => by simp at hm; subst hm; exact hValid), hSnap,
      (by intro h; cases h)⟩
  | writeBody =>
    dsimp only [fixedGuard] at hGuard
    dsimp only [fixedStep] at hStep
    cases hp : s.writerPhase with
    | wrotePlaceholder pos =>
      cases hm : s.pendingMsg with
      | none => simp [hp, hm] at hGuard
      | some msg =>
        simp only [hp, hm] at hGuard hStep
        subst hStep
        rcases hGuard with ⟨_, _, hFit⟩
        rcases hM with ⟨hlen, _, hcs, hMsnap, hord, hbp, hlcnt, hmap, hcl, hsum⟩
        have htake : (writeBytesInBounds s.region.bytes s.region.writePos
            (encodeAfterTimestamp msg.payload)).take s.region.committedSize =
            s.region.bytes.take s.region.committedSize :=
          writeBytesInBounds_take_of_le _ _ _ _ hcs
        refine ⟨⟨by rw [writeBytesInBounds_length, hlen],
          hFit, by dsimp only; omega,
          by dsimp only; rw [htake, hMsnap],
          hord, hbp, hlcnt, hmap, hcl, hsum⟩,
          hHdr, hRecs, (fun m hm' => hPendV m (by rw [hm]; exact hm')), hSnap,
          (by intro h; cases h)⟩
    | idle | wroteBody _ _ | backpatched _ _ => simp [hp] at hGuard
  | finishBackpatch =>
    dsimp only [fixedGuard] at hGuard
    dsimp only [fixedStep] at hStep
    cases hp : s.writerPhase with
    | wroteBody pos len =>
      cases hm : s.pendingMsg with
      | none => simp [hp, hm] at hGuard
      | some msg =>
        simp only [hp, hm] at hGuard hStep
        subst hStep
        rcases hGuard with ⟨_, hEq, _, _, _⟩
        rcases hM with ⟨hlen, hwp, hcs, hMsnap, hord, _, hlcnt, hmap, hcl, hsum⟩
        have htake : (writeBytesInBounds s.region.bytes pos (encodeU64LE msg.timestamp)).take
            s.region.committedSize = s.region.bytes.take s.region.committedSize :=
          writeBytesInBounds_take_of_le _ _ _ _ (by omega)
        refine ⟨⟨by rw [writeBytesInBounds_length, hlen], hwp, hcs,
          by dsimp only; rw [htake, hMsnap],
          hord, (by intro h; cases h), hlcnt, hmap, hcl, hsum⟩,
          hHdr, hRecs, (fun m hm' => hPendV m (by rw [hm]; exact hm')), hSnap,
          (by intro h; cases h)⟩
    | idle | wrotePlaceholder _ | backpatched _ _ => simp [hp] at hGuard
  | publishCommit order =>
    dsimp only [fixedGuard] at hGuard
    dsimp only [fixedStep] at hStep
    cases hp : s.writerPhase with
    | backpatched pos len =>
      cases hm : s.pendingMsg with
      | none => simp [hp, hm] at hGuard
      | some msg =>
        simp only [hp, hm] at hGuard hStep
        rcases hGuard with ⟨hMap, hBp, hRel, hBytes⟩
        have hMsgValid : ValidMsgRecord msg := hPendV msg hm
        cases hPub : publishCommitted? s.region order with
        | none =>
          simp [publishCommitted?, hMap, hBp, hRel] at hPub
        | some r' =>
          simp only [hPub] at hStep
          subst hStep
          have hM' := publishCommitted_preserves_inv s.region r' order hM hPub
          have hr'_fields :
              r'.committedSize = s.region.writePos ∧
              r'.committedSnapshot = s.region.bytes.take s.region.writePos ∧
              r'.backpatchPending = false := by
            simp [publishCommitted?, hMap, hBp, hRel] at hPub
            rw [← hPub]
            exact ⟨rfl, rfl, rfl⟩
          have hHdr' : schemaHeaderSize ≤ r'.committedSize := by
            rw [hr'_fields.1]; exact Nat.le_trans hHdr hM.2.2.1
          have hRecs' : AllValidMsgRecords (s.committedRecords ++ [msg]) := by
            intro r hr
            rw [List.mem_append] at hr
            rcases hr with h | h
            · exact hRecs r h
            · simp at h; subst h; exact hMsgValid
          refine ⟨hM', hHdr', hRecs', (fun _ h => by cases h),
            (by dsimp only; rw [hr'_fields.2.1]; exact hBytes),
            (fun _ => hr'_fields.2.2)⟩
    | idle | wrotePlaceholder _ | wroteBody _ _ => simp [hp] at hGuard
  | acquireLease =>
    rcases hStep with ⟨r', lp, hL, rfl⟩
    have hM' := tryLease_preserves_inv s.region r' lp hM hL
    have hEq : r'.committedSize = s.region.committedSize ∧
        r'.committedSnapshot = s.region.committedSnapshot ∧
        r'.backpatchPending = s.region.backpatchPending := by
      unfold tryLease? at hL
      by_cases hc : s.region.closeRequested || s.region.closed
      · simp [hc] at hL
      · simp [hc] at hL; rcases hL with ⟨rfl, rfl⟩; exact ⟨rfl, rfl, rfl⟩
    exact ⟨hM', hEq.1 ▸ hHdr, hRecs, hPendV, hEq.2.1 ▸ hSnap, fun h => hEq.2.2 ▸ hIdleBp h⟩
  | releaseLease =>
    rcases hStep with ⟨r', hR, rfl⟩
    have hM' := releaseHeadLease_preserves_inv s.region r' hM hR
    have hEq : r'.committedSize = s.region.committedSize ∧
        r'.committedSnapshot = s.region.committedSnapshot ∧
        r'.backpatchPending = s.region.backpatchPending := by
      unfold releaseHeadLease? at hR
      cases hps : s.region.leasePerms with
      | nil => simp [hps] at hR
      | cons hd tl =>
        simp only [hps] at hR
        cases hm : FracPerm.merge s.region.ownerPerm hd with
        | none => simp [hm] at hR
        | some ow => simp [hm] at hR; subst hR; exact ⟨rfl, rfl, rfl⟩
    exact ⟨hM', hEq.1 ▸ hHdr, hRecs, hPendV, hEq.2.1 ▸ hSnap, fun h => hEq.2.2 ▸ hIdleBp h⟩
  | snapshotAndSync order =>
    rcases hStep with ⟨cut, _, rfl⟩
    exact ⟨hM, hHdr, hRecs, hPendV, hSnap, hIdleBp⟩
  | requestClose =>
    subst hStep
    rcases hM with ⟨hlen, hwp, hcs, hMsnap, hord, hbp, hlcnt, hmap, hcl, hsum⟩
    exact ⟨⟨hlen, hwp, hcs, hMsnap, hord, hbp, hlcnt, hmap,
      fun h => ⟨(hcl h).1, (hcl h).2.1, rfl⟩, hsum⟩, hHdr, hRecs, hPendV, hSnap, hIdleBp⟩
  | unmap perm =>
    rcases hStep with ⟨r', hU, rfl⟩
    have hM' := munmap_preserves_inv s.region r' perm hM hU
    have hEq : r'.committedSize = s.region.committedSize ∧
        r'.committedSnapshot = s.region.committedSnapshot ∧
        r'.backpatchPending = s.region.backpatchPending := by
      unfold munmap? at hU
      by_cases hc : s.region.mapped && s.region.closeRequested && s.region.leases == 0 &&
          decide (FracPerm.isFull perm)
      · simp [hc] at hU; subst hU; exact ⟨rfl, rfl, rfl⟩
      · simp [hc] at hU
    exact ⟨hM', hEq.1 ▸ hHdr, hRecs, hPendV, hEq.2.1 ▸ hSnap, fun h => hEq.2.2 ▸ hIdleBp h⟩

theorem fixedStep_preserves_inv_nonvacuous :
    ∃ (s s' : FixedSegmentState) (op : FixedOp),
      FixedSegmentInv s ∧ fixedGuard s op ∧ fixedStep s op s' := by
  let s := FixedSegmentState.init 64 (by decide)
  exact ⟨s, { s with region := requestClose s.region }, .requestClose,
    fixedSegment_init_inv 64 (by decide), trivial, rfl⟩

/-- Fixed isolated segment lifecycle packaged as a `CrystalCSL.TokenSM`. -/
def fixedStorageSM (cap : Nat) (hCap : schemaHeaderSize ≤ cap) :
    TokenSM FixedSegmentState FixedOp where
  init               := fun s => s = FixedSegmentState.init cap hCap
  inv                := FixedSegmentInv
  guard              := fixedGuard
  step               := fixedStep
  init_inv           := fun _ hs => hs ▸ fixedSegment_init_inv cap hCap
  step_preserves_inv := fun s op s' hI hG hS => fixedStep_preserves_inv s s' op hI hG hS

/-- **Theorem 4c (All Reachable Synced Messages Have `timestamp > 0` and Zero Truncation):**
    By `CrystalCSL.token_sm_preserves_inv`, EVERY reachable state of `fixedStorageSM` satisfies:
    1. `produceMetadata s.region.committedSnapshot = (s.committedRecords, [])` (never truncates!).
    2. Every decoded message has strictly positive timestamp (`0 < r.timestamp`). -/
theorem fixed_all_synced_msgs_nonzero_timestamp
    (cap : Nat) (hCap : schemaHeaderSize ≤ cap) (s : FixedSegmentState)
    (hReach : Reachable (fixedStorageSM cap hCap) s) :
    FixedSegmentInv s ∧
    produceMetadata s.region.committedSnapshot = (s.committedRecords, []) ∧
    (∀ r ∈ (produceMetadata s.region.committedSnapshot).1, 0 < r.timestamp) := by
  have hInv : FixedSegmentInv s := token_sm_preserves_inv (fixedStorageSM cap hCap) s hReach
  have hpm : produceMetadata s.region.committedSnapshot = (s.committedRecords, []) := by
    rw [hInv.2.2.2.2.1]
    exact produceMetadata_encodeMsgsSegment s.committedRecords hInv.2.2.1
  refine ⟨hInv, hpm, ?_⟩
  intro r hr
  rw [hpm] at hr
  exact (hInv.2.2.1 r hr).1

theorem fixed_all_synced_msgs_nonzero_timestamp_nonvacuous :
    ∃ (cap : Nat) (hCap : schemaHeaderSize ≤ cap) (s : FixedSegmentState),
      Reachable (fixedStorageSM cap hCap) s :=
  ⟨64, by decide, FixedSegmentState.init 64 (by decide), Reachable.init rfl⟩

/-- **Theorem 4d (Fixed Failover Sync Preserves All Committed Messages):**
    When `Replication::Server#snapshot_sizes` reads `committedSize` with `:acquire` ordering:
    1. `cut = s.region.committedSize ≤ s.region.writePos`.
    2. `full_sync(cut)` delivers `encodeMsgsSegment s.committedRecords` (every message has `ts > 0`).
    3. `produceMetadata` on the follower yields `(s.committedRecords, [])` with zero truncation.
    4. For any next message appended at `pos = s.region.committedSize` (`len > 0`),
       `Follower#already_synced(path, pos, len)` returns `skip = 0` and clears the baseline,
       so the follower ALWAYS receives the full backpatched record! -/
theorem fixed_failover_sync_preserves_all_committed
    (s : FixedSegmentState) (cut nextLen : Nat)
    (hInv : FixedSegmentInv s)
    (hSnap : fixedSnapshotSizes? s.region .acquire = some cut)
    (hNextPos : 0 < nextLen) :
    let followerBytes := s.region.bytes.take cut
    cut ≤ s.region.committedSize ∧
    cut ≤ s.region.writePos ∧
    followerBytes = encodeMsgsSegment s.committedRecords ∧
    produceMetadata followerBytes = (s.committedRecords, []) ∧
    (∀ r ∈ (produceMetadata followerBytes).1, 0 < r.timestamp) ∧
    alreadySynced (some cut) s.region.committedSize nextLen = (0, none) := by
  intro followerBytes
  have hBnd := fixed_snapshot_sizes_le_committedSize s.region .acquire cut hInv.1 hSnap
  have hEqCut : cut = s.region.committedSize := hBnd.2.1
  have hBytes : followerBytes = encodeMsgsSegment s.committedRecords := by
    unfold followerBytes
    rw [hEqCut, ← hInv.1.2.2.2.1, hInv.2.2.2.2.1]
  have hpm : produceMetadata followerBytes = (s.committedRecords, []) := by
    rw [hBytes]
    exact produceMetadata_encodeMsgsSegment s.committedRecords hInv.2.2.1
  refine ⟨hBnd.2.2.1, hBnd.2.2.2, hBytes, hpm, ?_,
    alreadySynced_zero_when_past_cut cut s.region.committedSize nextLen (by omega) hNextPos⟩
  intro r hr
  rw [hpm] at hr
  exact (hInv.2.2.1 r hr).1

theorem fixed_failover_sync_preserves_all_committed_nonvacuous :
    ∃ (s : FixedSegmentState) (cut nextLen : Nat),
      FixedSegmentInv s ∧ fixedSnapshotSizes? s.region .acquire = some cut ∧ 0 < nextLen := by
  let s := FixedSegmentState.init 64 (by decide)
  refine ⟨s, schemaHeaderSize, 16, fixedSegment_init_inv 64 (by decide), ?_, by decide⟩
  simp [fixedSnapshotSizes?, s, FixedSegmentState.init, SegmentTriple.init, MemoryOrder.hasAcquire]

/-- Concrete 4-step `FixedOp` commit witness:
    `beginWrite msg → writeBody → finishBackpatch → publishCommit .release`
    yields a reachable state of `fixedStorageSM` containing `msg` with zero truncation! -/
theorem fixed_commit_msg_reachable :
    let msg : MsgRecord := { timestamp := 1700000001, payload := [0xCA, 0xFE] }
    ∃ s4 : FixedSegmentState,
      Reachable (fixedStorageSM 18 (by decide)) s4 ∧
      s4.committedRecords = [msg] ∧
      produceMetadata s4.region.committedSnapshot = ([msg], []) := by
  intro msg
  let s0 := FixedSegmentState.init 18 (by decide)
  have hValid : ValidMsgRecord msg := by
    simp [msg, ValidMsgRecord, u64Bound, maxFrameLenBound]
  have hHdrLen : (encodeLenLE schemaVersionV4).length = 4 := rfl
  have hMsgBytesLen : (encodeMsgRecord msg).length = 14 := rfl
  -- Exact byte images at each step (kept symbolic so kernel stays O(1))
  let b1 : List UInt8 := encodeLenLE schemaVersionV4 ++ encodeU64LE 0 ++ List.replicate 6 0
  let b2 : List UInt8 := encodeLenLE schemaVersionV4 ++ encodePlaceholderRecord msg.payload
  let b3 : List UInt8 := encodeMsgsSegment [msg]
  have hb1 : writeBytesInBounds s0.region.bytes 4 (encodeU64LE 0) = b1 := by
    change writeBytesInBounds (encodeLenLE schemaVersionV4 ++ List.replicate 14 0) 4 (encodeU64LE 0) = b1
    have hsplit : List.replicate 14 (0 : UInt8) = List.replicate 8 0 ++ List.replicate 6 0 := rfl
    rw [hsplit, ← hHdrLen]
    have hp := writeBytesInBounds_prefix_eq (encodeLenLE schemaVersionV4)
      (List.replicate 8 0 ++ List.replicate 6 0) (encodeU64LE 0) 0
    simp only [Nat.add_zero] at hp
    rw [hp]
    have hz : writeBytesInBounds (List.replicate 8 0 ++ List.replicate 6 0) 0 (encodeU64LE 0) =
        encodeU64LE 0 ++ List.replicate 6 0 :=
      writeBytesInBounds_zero_overwrite (encodeU64LE 0) (List.replicate 6 0)
    rw [hz]
    simp [b1, List.append_assoc]
  have hb2 : writeBytesInBounds b1 12 (encodeAfterTimestamp msg.payload) = b2 := by
    have hpLen : (encodeLenLE schemaVersionV4 ++ encodeU64LE 0).length = 12 := rfl
    have hrew : b1 = (encodeLenLE schemaVersionV4 ++ encodeU64LE 0) ++ List.replicate 6 0 := rfl
    rw [hrew, ← hpLen]
    have hp := writeBytesInBounds_prefix_eq (encodeLenLE schemaVersionV4 ++ encodeU64LE 0)
      (List.replicate 6 0) (encodeAfterTimestamp msg.payload) 0
    simp only [Nat.add_zero] at hp
    rw [hp]
    have hz : writeBytesInBounds (List.replicate 6 0) 0 (encodeAfterTimestamp msg.payload) =
        encodeAfterTimestamp msg.payload := by
      have := writeBytesInBounds_zero_overwrite (encodeAfterTimestamp msg.payload) []
      simpa using this
    rw [hz]
    simp [b2, encodePlaceholderRecord, List.append_assoc]
  have hb3 : writeBytesInBounds b2 4 (encodeU64LE msg.timestamp) = b3 := by
    have hrew : b2 = encodeLenLE schemaVersionV4 ++ (List.replicate 8 0 ++ encodeAfterTimestamp msg.payload) := by
      simp [b2, encodePlaceholderRecord, encodeU64LE_zero]
    rw [hrew, ← hHdrLen]
    have hp := writeBytesInBounds_prefix_eq (encodeLenLE schemaVersionV4)
      (List.replicate 8 0 ++ encodeAfterTimestamp msg.payload) (encodeU64LE msg.timestamp) 0
    simp only [Nat.add_zero] at hp
    rw [hp]
    have hz : writeBytesInBounds (List.replicate 8 0 ++ encodeAfterTimestamp msg.payload) 0
        (encodeU64LE msg.timestamp) = encodeU64LE msg.timestamp ++ encodeAfterTimestamp msg.payload :=
      writeBytesInBounds_zero_overwrite (encodeU64LE msg.timestamp) (encodeAfterTimestamp msg.payload)
    rw [hz]
    simp [b3, encodeMsgsSegment, encodeMsgRecords, encodeMsgRecord, List.append_assoc]
  -- Step 1: beginWrite (placeholder)
  let s1 : FixedSegmentState := { s0 with
    region := { s0.region with
      bytes            := b1
      writePos         := 12
      backpatchPending := true
      dirtyFrom        := 4 }
    pendingMsg  := some msg
    writerPhase := .wrotePlaceholder 4 }
  have hG1 : (fixedStorageSM 18 (by decide)).guard s0 (.beginWrite msg) := by
    refine ⟨rfl, rfl, rfl, hValid, ?_⟩
    show 4 + (encodeMsgRecord msg).length ≤ 18
    rw [hMsgBytesLen]; decide
  have hS1 : (fixedStorageSM 18 (by decide)).step s0 (.beginWrite msg) s1 := by
    dsimp only [fixedStorageSM, fixedStep]
    show s1 = _
    simp only [s1, s0, FixedSegmentState.init, SegmentTriple.init, schemaHeaderSize,
      timestampSize, hb1]
    rfl
  -- Step 2: writeBody
  let s2 : FixedSegmentState := { s1 with
    region := { s1.region with
      bytes    := b2
      writePos := 18 }
    writerPhase := .wroteBody 4 14 }
  have hG2 : (fixedStorageSM 18 (by decide)).guard s1 .writeBody := by
    refine ⟨rfl, rfl, ?_⟩
    show 12 + (encodeAfterTimestamp msg.payload).length ≤ 18
    decide
  have hS2 : (fixedStorageSM 18 (by decide)).step s1 .writeBody s2 := by
    dsimp only [fixedStorageSM, fixedStep]
    show s2 = _
    simp only [s2, s1, timestampSize, hb2]
    rfl
  -- Step 3: finishBackpatch (write_at(4, msg.timestamp))
  have hs2_len : b2.length = 18 := rfl
  have hs2_take : s2.region.bytes.take s2.region.writePos =
      encodeMsgsSegment [] ++ encodePlaceholderRecord msg.payload := by
    change b2.take 18 = _
    rw [← hs2_len, List.take_length]
    simp [b2, encodeMsgsSegment, encodeMsgRecords]
  let s3 : FixedSegmentState := { s2 with
    region := { s2.region with
      bytes            := b3
      backpatchPending := false }
    writerPhase := .backpatched 4 14 }
  have hG3 : (fixedStorageSM 18 (by decide)).guard s2 .finishBackpatch :=
    ⟨rfl, rfl, rfl, hMsgBytesLen.symm, hs2_take⟩
  have hS3 : (fixedStorageSM 18 (by decide)).step s2 .finishBackpatch s3 := by
    dsimp only [fixedStorageSM, fixedStep]
    show s3 = _
    simp only [s3, s2, hb3]
  -- Step 4: publishCommit .release
  have hs3_len : b3.length = 18 := rfl
  have hs3_take : s3.region.bytes.take s3.region.writePos = encodeMsgsSegment [msg] := by
    change b3.take 18 = _
    rw [← hs3_len, List.take_length]
  let s4 : FixedSegmentState := { s3 with
    region := { s3.region with
      committedSize     := 18
      committedSnapshot := b3
      sizeOrder         := .release }
    committedRecords := [msg]
    pendingMsg       := none
    writerPhase      := .idle }
  have hG4 : (fixedStorageSM 18 (by decide)).guard s3 (.publishCommit .release) :=
    ⟨rfl, rfl, rfl, hs3_take⟩
  have hS4 : (fixedStorageSM 18 (by decide)).step s3 (.publishCommit .release) s4 := by
    dsimp only [fixedStorageSM, fixedStep]
    have hPub : publishCommitted? s3.region .release = some s4.region := by
      unfold publishCommitted?
      simp only [s3, s4, s2, s1, s0, FixedSegmentState.init, SegmentTriple.init,
        MemoryOrder.hasRelease, hs3_take]
      rfl
    simp only [s3, s2, s1, hPub]
    rfl
  have hR0 : Reachable (fixedStorageSM 18 (by decide)) s0 := Reachable.init rfl
  have hR1 : Reachable (fixedStorageSM 18 (by decide)) s1 :=
    Reachable.step hR0 (op := .beginWrite msg) hG1 hS1
  have hR2 : Reachable (fixedStorageSM 18 (by decide)) s2 :=
    Reachable.step hR1 (op := .writeBody) hG2 hS2
  have hR3 : Reachable (fixedStorageSM 18 (by decide)) s3 :=
    Reachable.step hR2 (op := .finishBackpatch) hG3 hS3
  have hR4 : Reachable (fixedStorageSM 18 (by decide)) s4 :=
    Reachable.step hR3 (op := .publishCommit .release) hG4 hS4
  refine ⟨s4, hR4, rfl, ?_⟩
  have hpm := fixed_all_synced_msgs_nonzero_timestamp 18 (by decide) s4 hR4
  exact hpm.2.1

/-- **Theorem 4e (End-to-End Crash Hoare Triple for Schema v4 Segments):**
    1. Start from an empty disk and write `encodeMsgsSegment syncedMsgs` (all `ts > 0`).
    2. `fdatasync` the segment to durable storage.
    3. Write an arbitrary unsynced tail (e.g., `0i64` placeholder + partial or full body).
    4. Crash (drop volatile page cache back to durable disk).
    5. Recover with `recoverMsgsSegment`.
    Result: all `syncedMsgs` survive verbatim with zero truncation, and any crash at ANY
    intermediate primitive leaves `volatileDisk = durableDisk` containing either `[]` or
    `encodeMsgsSegment syncedMsgs`! -/
theorem fixed_crash_and_recovery_consistency
    (syncedMsgs : List MsgRecord)
    (unsyncedTail : List UInt8)
    (hValid : AllValidMsgRecords syncedMsgs) :
    let segBytes := encodeMsgsSegment syncedMsgs
    CrashTriple
      (fun d => d.volatileDisk = [] ∧ d.durableDisk = [])
      (.seq (.pwrite 0 segBytes) fun _ =>
        .seq .fdatasync fun _ =>
          .seq (.pwrite segBytes.length unsyncedTail) fun _ =>
            .seq .crash fun _ =>
              .recover recoverMsgsSegment)
      (fun _ d' =>
        d'.volatileDisk = segBytes ∧
        d'.durableDisk = segBytes ∧
        (produceMetadata d'.durableDisk).1 = syncedMsgs ∧
        (∀ r ∈ (produceMetadata d'.durableDisk).1, 0 < r.timestamp))
      (fun d' =>
        d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = [] ∨ d'.durableDisk = segBytes)) := by
  intro segBytes
  have hpm : produceMetadata segBytes = (syncedMsgs, []) :=
    produceMetadata_encodeMsgsSegment syncedMsgs hValid
  have hrec : recoverMsgsSegment segBytes = segBytes := by
    unfold recoverMsgsSegment
    rw [hpm]
  refine crash_triple_seq
    (Pre := fun d => d.volatileDisk = [] ∧ d.durableDisk = [])
    (p := .pwrite 0 segBytes)
    (q := fun _ => .seq .fdatasync fun _ =>
      .seq (.pwrite segBytes.length unsyncedTail) fun _ =>
        .seq .crash fun _ => .recover recoverMsgsSegment)
    (Mid := fun _ d => d.volatileDisk = segBytes ∧ d.durableDisk = [])
    (Post := fun _ d' =>
      d'.volatileDisk = segBytes ∧
      d'.durableDisk = segBytes ∧
      (produceMetadata d'.durableDisk).1 = syncedMsgs ∧
      (∀ r ∈ (produceMetadata d'.durableDisk).1, 0 < r.timestamp))
    (CrashCond := fun d' =>
      d'.volatileDisk = d'.durableDisk ∧
      (d'.durableDisk = [] ∨ d'.durableDisk = segBytes))
    ?_ ?_
  · refine ⟨?_, ?_⟩
    · intro d _ d' hPre hEv
      dsimp only [EvalOk] at hEv
      subst hEv
      have hwr : writeBytesAt [] 0 segBytes = segBytes := by
        simpa using writeBytesAt_append [] segBytes
      exact ⟨by rw [hPre.1, hwr], hPre.2⟩
    · intro d d' hPre hCr
      dsimp only [EvalCrash] at hCr
      subst hCr
      exact ⟨rfl, Or.inl hPre.2⟩
  · intro _
    refine crash_triple_seq
      (Pre := fun d => d.volatileDisk = segBytes ∧ d.durableDisk = [])
      (p := .fdatasync)
      (q := fun _ => .seq (.pwrite segBytes.length unsyncedTail) fun _ =>
        .seq .crash fun _ => .recover recoverMsgsSegment)
      (Mid := fun _ d => d.volatileDisk = segBytes ∧ d.durableDisk = segBytes)
      (Post := fun _ d' =>
        d'.volatileDisk = segBytes ∧
        d'.durableDisk = segBytes ∧
        (produceMetadata d'.durableDisk).1 = syncedMsgs ∧
        (∀ r ∈ (produceMetadata d'.durableDisk).1, 0 < r.timestamp))
      (CrashCond := fun d' =>
        d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = [] ∨ d'.durableDisk = segBytes))
      (fdatasync_makes_durable segBytes []) ?_
    intro _
    refine crash_triple_seq
      (Pre := fun d => d.volatileDisk = segBytes ∧ d.durableDisk = segBytes)
      (p := .pwrite segBytes.length unsyncedTail)
      (q := fun _ => .seq .crash fun _ => .recover recoverMsgsSegment)
      (Mid := fun _ d => d.durableDisk = segBytes)
      (Post := fun _ d' =>
        d'.volatileDisk = segBytes ∧
        d'.durableDisk = segBytes ∧
        (produceMetadata d'.durableDisk).1 = syncedMsgs ∧
        (∀ r ∈ (produceMetadata d'.durableDisk).1, 0 < r.timestamp))
      (CrashCond := fun d' =>
        d'.volatileDisk = d'.durableDisk ∧
        (d'.durableDisk = [] ∨ d'.durableDisk = segBytes))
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
        (Pre := fun d => d.durableDisk = segBytes)
        (p := .crash)
        (q := fun _ => .recover recoverMsgsSegment)
        (Mid := fun _ d => d.volatileDisk = segBytes ∧ d.durableDisk = segBytes)
        (Post := fun _ d' =>
          d'.volatileDisk = segBytes ∧
          d'.durableDisk = segBytes ∧
          (produceMetadata d'.durableDisk).1 = syncedMsgs ∧
          (∀ r ∈ (produceMetadata d'.durableDisk).1, 0 < r.timestamp))
        (CrashCond := fun d' =>
          d'.volatileDisk = d'.durableDisk ∧
          (d'.durableDisk = [] ∨ d'.durableDisk = segBytes))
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
          refine ⟨rfl, rfl, by rw [hpm], ?_⟩
          intro r hr
          rw [hpm] at hr
          exact (hValid r hr).1
        · intro d d' hMid hCr
          dsimp only [EvalCrash] at hCr
          rcases hCr with rfl | rfl
          · exact ⟨rfl, Or.inr hMid.2⟩
          · rw [hMid.2, hrec]
            exact ⟨rfl, Or.inr rfl⟩

theorem fixed_crash_and_recovery_consistency_nonvacuous :
    ∃ (syncedMsgs : List MsgRecord) (_unsyncedTail : List UInt8),
      AllValidMsgRecords syncedMsgs :=
  ⟨[{ timestamp := 1700000001, payload := [0x01, 0x02] }],
   encodePlaceholderRecord [0xFF, 0xEE],
   by intro r hr; simp at hr; subst hr; simp [ValidMsgRecord, u64Bound, maxFrameLenBound]⟩

/-- **Theorem 4f (Recovery Across Arbitrary Crashes Between Writes — No Silent Loss & No Phantom Redelivery):**
    Whether a crash interrupts the pending message:
    - after writing the `0i64` placeholder + full body (before `write_at(pos, @timestamp)`), or
    - after writing any strict prefix `k < (encodeMsgRecord pending).length`, or
    - after a zero-filled tail,
    `recoverMsgsSegment` recovers the exact `syncedMsgs`. Combined with durable `acks.<10d>`:
    - Every durable unacked synced message is preserved (zero silent loss).
    - Every durably acked message is excluded (zero phantom redelivery). -/
theorem fixed_crash_between_writes_no_loss_no_phantom_redelivery
    (syncedMsgs : List MsgRecord) (pending : MsgRecord) (k : Nat) (durableAcks : List Nat)
    (hSynced : AllValidMsgRecords syncedMsgs)
    (hPending : ValidMsgRecord pending)
    (hk : k < (encodeMsgRecord pending).length) :
    let baseBytes := encodeMsgsSegment syncedMsgs
    let tornPlaceholder := baseBytes ++ encodePlaceholderRecord pending.payload
    let tornPrefix := baseBytes ++ (encodeMsgRecord pending).take k
    let recoveredPlaceholder := recoverMsgsSegment tornPlaceholder
    let recoveredPrefix := recoverMsgsSegment tornPrefix
    recoveredPlaceholder = baseBytes ∧
    recoveredPrefix = baseBytes ∧
    (∀ p, p ∈ liveMessages (indexMsgRecords schemaHeaderSize (produceMetadata recoveredPlaceholder).1) durableAcks ↔
          p ∈ indexMsgRecords schemaHeaderSize syncedMsgs ∧ durableAcks.contains p.1 = false) ∧
    (∀ p, p ∈ liveMessages (indexMsgRecords schemaHeaderSize (produceMetadata recoveredPrefix).1) durableAcks ↔
          p ∈ indexMsgRecords schemaHeaderSize syncedMsgs ∧ durableAcks.contains p.1 = false) := by
  intro baseBytes tornPlaceholder tornPrefix recoveredPlaceholder recoveredPrefix
  have hver : decodeLenLE
      (UInt8.ofNat (schemaVersionV4 % 256))
      (UInt8.ofNat ((schemaVersionV4 / 256) % 256))
      (UInt8.ofNat ((schemaVersionV4 / 65536) % 256))
      (UInt8.ofNat ((schemaVersionV4 / 16777216) % 256)) = schemaVersionV4 := rfl
  have hRecPlaceholder : recoveredPlaceholder = baseBytes := by
    unfold recoveredPlaceholder recoverMsgsSegment tornPlaceholder baseBytes encodeMsgsSegment
    have hpm : produceMetadata (encodeLenLE schemaVersionV4 ++ encodeMsgRecords syncedMsgs ++
        encodePlaceholderRecord pending.payload) =
        (syncedMsgs, encodePlaceholderRecord pending.payload) := by
      unfold produceMetadata
      simp only [encodeLenLE, List.cons_append, List.nil_append, List.append_assoc,
        hver, beq_self_eq_true, ↓reduceIte]
      have hFuel : syncedMsgs.length ≤
          (encodeMsgRecords syncedMsgs ++ encodePlaceholderRecord pending.payload).length := by
        rw [List.length_append]
        exact Nat.le_trans (encodeMsgRecords_length_ge_count syncedMsgs) (Nat.le_add_right _ _)
      rw [parseMsgRecordsAux_encodeMsgRecords_append _ syncedMsgs
        (encodePlaceholderRecord pending.payload) hSynced hFuel]
      have hstop := parseMsgRecordsAux_zero_timestamp_stops
        ((encodeMsgRecords syncedMsgs ++ encodePlaceholderRecord pending.payload).length -
          syncedMsgs.length) pending.payload []
      simp only [List.append_nil] at hstop
      rw [hstop]
      simp
    rw [hpm]
  have hRecPrefix : recoveredPrefix = baseBytes := by
    unfold recoveredPrefix recoverMsgsSegment tornPrefix baseBytes encodeMsgsSegment
    have hpm : produceMetadata (encodeLenLE schemaVersionV4 ++ encodeMsgRecords syncedMsgs ++
        (encodeMsgRecord pending).take k) =
        (syncedMsgs, (encodeMsgRecord pending).take k) := by
      unfold produceMetadata
      simp only [encodeLenLE, List.cons_append, List.nil_append, List.append_assoc,
        hver, beq_self_eq_true, ↓reduceIte]
      have hFuel : syncedMsgs.length ≤
          (encodeMsgRecords syncedMsgs ++ (encodeMsgRecord pending).take k).length := by
        rw [List.length_append]
        exact Nat.le_trans (encodeMsgRecords_length_ge_count syncedMsgs) (Nat.le_add_right _ _)
      rw [parseMsgRecordsAux_encodeMsgRecords_append _ syncedMsgs
        ((encodeMsgRecord pending).take k) hSynced hFuel]
      rw [parseMsgRecordsAux_partial_record _ pending k hPending hk]
      simp
    rw [hpm]
  have hpmBase : (produceMetadata baseBytes).1 = syncedMsgs := by
    rw [produceMetadata_encodeMsgsSegment syncedMsgs hSynced]
  refine ⟨hRecPlaceholder, hRecPrefix, ?_, ?_⟩
  · intro p
    rw [hRecPlaceholder, hpmBase]
    exact liveMessages_exact_iff _ durableAcks p
  · intro p
    rw [hRecPrefix, hpmBase]
    exact liveMessages_exact_iff _ durableAcks p

theorem fixed_crash_between_writes_no_loss_no_phantom_redelivery_nonvacuous :
    ∃ (syncedMsgs : List MsgRecord) (pending : MsgRecord) (k : Nat) (_durableAcks : List Nat),
      AllValidMsgRecords syncedMsgs ∧ ValidMsgRecord pending ∧ k < (encodeMsgRecord pending).length :=
  ⟨[{ timestamp := 100, payload := [0x01, 0x02] }],
   { timestamp := 200, payload := [0x03, 0x04] },
   13,
   [schemaHeaderSize],
   by intro r hr; simp at hr; subst hr; simp [ValidMsgRecord, u64Bound, maxFrameLenBound],
   by simp [ValidMsgRecord, u64Bound, maxFrameLenBound],
   by simp [encodeMsgRecord_length, msgHeaderSize, timestampSize, msgLenFieldSize]⟩

/-- **Theorem 4g (Combined Concurrent Memory Safety + Failover/Crash Consistency):**
    Combines:
    1. `MFile` `tryLease?` (`FracPerm` positive share) blocking `munmap?`, `ftruncate?`, and
       `shrinkMremap?` during replication reads under `preview_mt`.
    2. `backpatchPending = true` blocking `publishCommitted?` for every ordering while
       `fixedSnapshotSizes?` returns only `committedSize`.
    3. Recovery of a torn `0i64`-timestamp tail preserving all durable synced messages. -/
theorem fixed_end_to_end_concurrent_and_crash_safe
    (s : FixedSegmentState) (s' : MMapRegion) (lp : FracPerm)
    (callerPerm : FracPerm) (newCap : Nat) (relOrder : MemoryOrder)
    (pending : MsgRecord) (k : Nat)
    (hInv : FixedSegmentInv s)
    (hLease : tryLease? s.region = some (s', lp))
    (hPendingBp : s.region.backpatchPending = true)
    (hPendingValid : ValidMsgRecord pending)
    (hk : k < (encodeMsgRecord pending).length) :
    FracPerm.canRead lp ∧
    munmap? s' callerPerm = none ∧
    ftruncate? s' callerPerm newCap = none ∧
    shrinkMremap? s' callerPerm newCap = none ∧
    publishCommitted? s.region relOrder = none ∧
    recoverMsgsSegment (encodeMsgsSegment s.committedRecords ++ (encodeMsgRecord pending).take k) =
      encodeMsgsSegment s.committedRecords := by
  have hMem := leased_read_blocks_munmap_ftruncate_shrink s.region s' lp callerPerm newCap
    hInv.1 hLease
  have hPub := publish_blocked_while_backpatch_pending s.region relOrder hPendingBp
  have hRec := (fixed_crash_between_writes_no_loss_no_phantom_redelivery
    s.committedRecords pending k [] hInv.2.2.1 hPendingValid hk).2.1
  exact ⟨hMem.2.1, hMem.2.2.2.2.2.1, hMem.2.2.2.2.2.2.1, hMem.2.2.2.2.2.2.2, hPub, hRec⟩

theorem fixed_end_to_end_concurrent_and_crash_safe_nonvacuous :
    ∃ (s : FixedSegmentState) (s' : MMapRegion) (lp : FracPerm)
      (_callerPerm : FracPerm) (_newCap : Nat) (_relOrder : MemoryOrder)
      (pending : MsgRecord) (k : Nat),
      FixedSegmentInv s ∧ tryLease? s.region = some (s', lp) ∧
      s.region.backpatchPending = true ∧ ValidMsgRecord pending ∧
      k < (encodeMsgRecord pending).length := by
  let s0 := FixedSegmentState.init 32 (by decide)
  let s : FixedSegmentState := { s0 with
    region := { s0.region with
      bytes            := writeBytesInBounds s0.region.bytes 4 (encodeU64LE 0)
      writePos         := 12
      backpatchPending := true
      dirtyFrom        := 4 }
    pendingMsg  := some { timestamp := 1, payload := [0xAA] }
    writerPhase := .wrotePlaceholder 4 }
  let s' : MMapRegion := { s.region with
    ownerPerm  := FracPerm.half
    leasePerms := [FracPerm.half]
    leases     := 1 }
  have hInv : FixedSegmentInv s := by
    have hInv0 := fixedSegment_init_inv 32 (by decide)
    refine ⟨?_, Nat.le_refl _, hInv0.2.2.1, ?_, hInv0.2.2.2.2.1, by intro h; cases h⟩
    · rcases hInv0.1 with ⟨hlen, _, _, hsnap, hord, _, hlcnt, hmap, hcl, hsum⟩
      refine ⟨by rw [writeBytesInBounds_length, hlen], by decide, by decide, ?_, hord,
        (fun _ => by decide), hlcnt, hmap, hcl, hsum⟩
      dsimp only [s]
      rw [writeBytesInBounds_take_of_le s0.region.bytes 4 s0.region.committedSize (encodeU64LE 0)
        (Nat.le_refl _)]
      exact hsnap
    · intro msg hm
      simp [s] at hm
      subst hm
      simp [ValidMsgRecord, u64Bound, maxFrameLenBound]
  have hLease : tryLease? s.region = some (s', FracPerm.half) := by
    simp [tryLease?, s, s', s0, FixedSegmentState.init, SegmentTriple.init,
      FracPerm.split, FracPerm.full, FracPerm.half]
  exact ⟨s, s', FracPerm.half, FracPerm.full, 8, .release,
    { timestamp := 200, payload := [0x03, 0x04] }, 13,
    hInv, hLease, rfl,
    by simp [ValidMsgRecord, u64Bound, maxFrameLenBound],
    by simp [encodeMsgRecord_length, msgHeaderSize, timestampSize, msgLenFieldSize]⟩

end CrystalVerifier.LavinMQ.Storage
