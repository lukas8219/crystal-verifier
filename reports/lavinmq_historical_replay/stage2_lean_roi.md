# Stage 2 Decision Gate — Core Formal Verification (Lean 4) ROI Matrix & Blueprint

- **Inputs:**
  - Category B (`MISSED` spec-dependent domain invariant) counts from [master_corpus_scored.jsonl](file:///home/antigravity/lukas8219/crystal-verifier/reports/lavinmq_historical_replay/master_corpus_scored.jsonl) (`191` total Cat B misses; `165` `P0–P2`: `107` fixed + `58` open/manual)
  - `auto-verify` slice telemetry from [auto_verify_subsystems.json](file:///home/antigravity/lukas8219/crystal-verifier/reports/lavinmq_historical_replay/auto_verify_subsystems.json) (`main` = `22e14a3b`)
- **Hard constraint:** This document is a decision gate and blueprint only. **No Lean proofs are written inside `lavinmq`.**

---

## 1. Executive Decision: **CONDITIONAL GO (Narrow 3-Subsystem Core)**

**Do NOT formally verify all of LavinMQ.** Full-repo `auto-verify` on `main` (`4,098` live functions) leaves **`3,721` functions (`90.8%`)** in `needs_manual_lean`, and line-by-line translation of 3,721 stateful I/O functions into Lean 4 has terrible ROI.

**DO build a small, abstract state-machine Lean 4 core (`lavinmq/formal/lean/`, ~1,100–1,600 LOC total) for exactly 3 subsystems**, anchored to `drift.lock` hashes on only the core transition methods and paired with trace-conformance tests:

1. **`storage`** — **`BUILD NOW`** (`19` P0–P2 fixed incl. **`13` P0!** + `8` P0–P2 open/man incl. **`3` P0!**)
2. **`raft_replication`** — **`BUILD NOW`** (`9` P0–P2 fixed incl. **`6` P0!** + `6` P0–P2 open/man incl. **`1` P0!**)
3. **`amqp_client_channel`** — **`BUILD NOW`** (`8` P0–P2 fixed incl. **`2` P0!** + **`15` P0–P2 open/man — highest open/manual backlog!**)

Defer `queue_lifecycle` and `mqtt` to Phase 2; skip full Lean 4 models for `auth_vhost`, `definitions`, and `dead_lettering`.

---

## 2. Complete 8-Subsystem ROI Matrix (+ `other` Non-Slice Context)

| Subsystem | Cat B P0–P2 Fixed (P0) | Cat B P0–P2 Open / Man (P0) | `auto-verify` Live / Sel | `auto_pure` / `vc_dis` / `vc_fail` / `mon_inv` | `needs_manual_lean` | `vcs_dis / vcs_total` | Exact Lean 4 Invariant Needed | Est. Proof Size (LOC) | `drift.lock` Maint. Cost | Recommendation |
|---|---:|---:|---:|---:|---:|---:|---|---:|---|---|
| **`storage`** | **19** (**13**) | **8** (`5` open + `3` man, **3 P0**) | 185 / 185 | 5 / 5 / 25 / 0 | **150** | 12 / 59 (20.3%) | Crash-consistency & WAL recovery: (1) unlink segment before ack file (no resurrection); (2) write body/length before timestamp sentinel; (3) `acks` dedup & 4 B truncation; (4) `StreamMessageStore` monotonic offset base across empty/dropped segments; (5) `ConsumerOffsets` sentinel-preserving truncate; (6) `purge_all` deletes retained `.meta` files & preserves `@bytesize`. | ~450–600 | **Low–Med** (5–7 core files change rarely) | **`BUILD NOW`** |
| **`raft_replication`** | **9** (**6**) | **6** (`2` open + `4` man, **1 P0**) | 651 / 500 *(capped)* | 0* / 4 / 47 / 0 | **449** | 5 / 85 (5.9%) | Raft/ISR consensus & replication safety: (1) single leader per term, election/vote vouching restricted to committed ISR voters; (2) monotonic fencing revision (not reused lease ID); (3) non-empty voter ISR on `propose`; (4) replication `sync_to_disk` barrier before `update_isr` & snapshot timestamp stability; (5) graceful step-down before etcd lease revoke. | ~400–550 | **Low** (abstract `Raft::Core` model decoupled from I/O) | **`BUILD NOW`** |
| **`amqp_client_channel`** | **8** (**2**) | **15** (`11` open + `4` man, **0 P0**) | 189 / 189 | 2 / 2 / 6 / 115 | **64** | 10 / 21 (47.6%) | AMQP 0-9-1 channel/TX/confirm state machine: (1) global prefetch accounting invariant (`Consumer#accepts? == Channel#has_capacity?`); (2) TX `basic.ack/nack(0, multiple: true)` & overlapping ranges; (3) `CloseOk` only after channel cancel & exclusive-queue cleanup; (4) confirm/nack exclusivity (`basic.return` after `basic.nack`, never confirm closed queue); (5) unique active consumer tags; (6) `UnrecordedError` prefetch release. | ~300–450 | **Low** (only 64 `needs_manual_lean`; cleanest protocol spec) | **`BUILD NOW`** |
| `queue_lifecycle` | 11 (0) | 6 (`5` open + `1` man, **2 P0**) | 346 / 346 | 4 / 6 / 28 / 96 | 212 | 15 / 66 (22.7%) | Policy transition atomicity (no transient clear), deduper-insert *only after* overflow admission (`OPEN-050`), stream cursor ack-vs-read-ahead offset (`OPEN-061`), `StreamConsumer` flow(false/true) liveness (`MAN-001`), exclusive-consumer admission, `SegmentPosition` equality includes `@priority`. | ~350–450 | Med (`queue.cr` has high churn) | **`DEFER`** (Phase 2) |
| `mqtt` | 18 (4) | 2 (`1` open + `1` man, **0 P0**) | 370 / 370 | 13 / 3 / 17 / 0 | 337 | 5 / 40 (12.5%) | MQTT 3.1.1 conformance invariants: QoS 0/1 downgrade & persistent DUP flag, terminal `#` & `$`-topic exclusion in `SubscriptionTree`, non-zero packet ID allocation termination, fast-ack `@unacked` insert-before-send ordering, SUBACK `0x80` on failure. | ~300–400 | Med (better covered by MQTT spec fuzz/property suite + small `SubscriptionTree` proof) | **`DEFER`** (Phase 2) |
| `auth_vhost` | 10 (3) | 2 (`1` open + `1` man, **0 P0**) | 372 / 372 | 20 / 3 / 13 / 0 | 336 | 8 / 24 (33.3%) | Permission/RBAC check totality (no bypass on internal queues, `x-dead-letter-exchange` target, HTTP pause/restart, user deletion revokes sessions) + user/vhost-limit persistence on delete. | ~200–300 | High (spans HTTP, AMQP, MQTT, TLS/SNI) | **`SKIP`** (use declarative RBAC matrix tests instead) |
| `definitions` | 5 (2) | 1 (`1` open + `0` man, **0 P0**) | 54 / 54 | 0 / 0 / 3 / 0 | 51 | 0 / 3 (0.0%) | Transactional all-or-nothing definitions import (validate before mutating memory/disk), tombstone deleted exchange bindings on replay, export/import round-trip fidelity. | ~150–200 | Low | **`SKIP`** (transactional staging + round-trip property tests beat Lean here) |
| `dead_lettering` | 5 (3) | 1 (`0` open + `1` man, **0 P0**) | 18 / 18 | 0 / 0 / 2 / 0 | 16 | 0 / 3 (0.0%) | Cycle detection independent of `reason` (`MAN-032`), delivery-limit accounting excluding unrecorded close requeues, shutdown delayed-message retention. | ~100–150 | Very Low | **`SKIP`** (tiny surface; unit/property tests or fold into `queue_lifecycle` Phase 2) |
| *`other` (outside 8 slices)* | 22 (2) | 17 (`10` open + `7` man, **0 P0**) | — | — | — | — | Breakdown: `http_mgmt` (`23` total: RBAC checks, status codes, pagination, stats), `federation_shovel` (`20` total: loop detection, `on-confirm` durability ordering, `no-ack` guard, reconnect lifecycle), `clustering_other` (`7` total: leader-lost hook, proxy/listener lifecycle), `other` (`4` total: config reload/precedence). | N/A | N/A | Add targeted HTTP RBAC / federation conformance tests; **not** Lean slices |

*\* `raft_replication` (and `FULL`) reported `auto_pure_lean = 0` solely because `PureFunctionEmitter` lacked Lean keyword escaping for `"from"` (see [blind_spot_taxonomy.md](file:///home/antigravity/lukas8219/crystal-verifier/reports/lavinmq_historical_replay/blind_spot_taxonomy.md#L40)); once fixed in Wave 3b, pure Raft message structs/helpers will kernel-check cleanly.*

### Why These Numbers Tell a Crystal-Clear Story

- **Historical P0 concentration:** **`storage` + `raft_replication` + `amqp_client_channel`** account for **`21 / 33` (`63.6%`)** of all core-8 historical P0 Cat B misses (and **`21 / 35` (`60.0%`)** including `other`!) — with **`storage` alone accounting for `13` P0s**.
- **Open/manual Cat B backlog:** Those same 3 subsystems hold **`29 / 41` (`70.7%`)** of all core-8 open/manual P0–P2 Cat B bugs (`amqp_client_channel`: `15`, `storage`: `8`, `raft_replication`: `6`).
- **Proof-to-value ratio:** Together, `storage` + `raft_replication` + `amqp_client_channel` require only **~1,150–1,600 LOC** of abstract Lean 4 state machines (NOT 663 line-by-line translations!) to lock down **65 P0–P2 historical/open/manual Cat B bugs** (36 fixed + 29 open/manual).

---

## 3. Core Formal Verification Blueprint (Target: `lavinmq/formal/lean/`)

Do **not** mirror Crystal classes line-by-line. Model each of the 3 `BUILD NOW` subsystems as a small, deterministic **abstract transition system** with `drift.lock` anchoring the specific Crystal functions that implement each transition:

### Layer 1 — `StorageModel.lean` (`~450–600 LOC`)
- **State:** `segments : List (Nat × SegmentState)`, `acks : Finset MsgId`, `metaCounts : Map SegId Nat`, `streamBaseOffset : Nat`, `consumerCursor : Map ConsumerId Nat`, `bytesize : Nat`, `crashPoint : Option Op`.
- **Actions:** `append_write`, `backpatch_timestamp`, `fsync_barrier`, `ack`, `purge_all`, `delete_segment`, `drop_empty_leading_segment`, `restore_after_crash`.
- **Core theorems:**
  - `no_resurrection_after_crash` (blocks `FIX-070`, `FIX-135`, `MAN-014`)
  - `no_truncated_record_visible` (blocks `FIX-139`, `FIX-036`)
  - `stream_offsets_strictly_monotonic_across_reload` (blocks `FIX-154`, `OPEN-027`, `FIX-180`)
  - `purge_all_meta_and_bytesize_consistent` (blocks `FIX-063`, `FIX-064`, `MAN-011`)
  - `consumer_offsets_sentinel_preserved` (blocks `OPEN-062`)
- **Crystal anchors (`drift.lock`):** `MessageStore#purge_all`, `#delete_unused_segments`, `#load_acks_from_disk`, `#produce_metadata`, `StreamMessageStore#restore`, `ConsumerOffsets#restore_positions`.

### Layer 2 — `RaftIsrModel.lean` (`~400–550 LOC`)
- **State:** `nodes : Map NodeId NodeState`, `committedIsr : Finset NodeId`, `latestIsr : Finset NodeId`, `leaderLease : Option (NodeId × Rev)`, `replFiles : Map Path Digest`, `diskSynced : Map NodeId (Map Path Nat)`.
- **Actions:** `request_vote`, `vote_response`, `propose_isr`, `append_entries`, `sync_to_disk`, `update_isr`, `put_isr_fenced`, `step_down_and_revoke`.
- **Core theorems:**
  - `election_safety_committed_isr_only` (blocks `MAN-002`, `MAN-020`, `MAN-026`, `FIX-053`)
  - `fencing_token_prevents_stale_isr_write` (blocks `FIX-207`, `FIX-206`)
  - `durable_sync_precedes_isr_and_unlink` (blocks `MAN-004`, `MAN-005`, `OPEN-018`, `OPEN-026`, `FIX-051`)
  - `stopping_node_never_promotes` (blocks `FIX-166`)
- **Crystal anchors (`drift.lock`):** `Raft::Core#propose`, `#may_campaign?`, `#handle_vote_response`, `Etcd#put_if_election_leader`, `Replication::Server#sync_and_serve`, `Replication::Checksums#restore`.

### Layer 3 — `AmqpChannelModel.lean` (`~300–450 LOC`)
- **State:** `consumers : Map Tag ConsumerState`, `unacked : List Delivery`, `txBuffer : List TxOp`, `globalPrefetch : Nat`, `channelState : Open | Closing | Closed`, `queueState : Running | Closed | Deleted`, `confirmSeq : Nat`, `emittedFrames : List Frame`.
- **Actions:** `basic_consume`, `deliver`, `basic_get`, `basic_ack(tag, multiple)`, `tx_commit`, `publish`, `close_channel`, `close_connection`, `check_timeout`.
- **Core theorems:**
  - `prefetch_capacity_agreement` (blocks `OPEN-055`, `FIX-061`, `MAN-038`, `MAN-039`)
  - `tx_multiple_ack_total_no_541` (blocks `FIX-141`, `FIX-161`, `OPEN-038`, `MAN-010`)
  - `no_confirm_on_dropped_or_closed_queue` (blocks `FIX-092`, `FIX-100`)
  - `close_ordering_preserves_no_ack_and_excl` (blocks `FIX-167`, `OPEN-033`, `OPEN-035`)
  - `active_consumer_tag_unique` (blocks `FIX-220`)
- **Crystal anchors (`drift.lock`):** `AMQP::Channel#basic_ack`, `#tx_commit`, `#has_capacity?`, `#check_consumer_timeout`, `AMQP::Consumer#accepts?`, `AMQP::Client#read_loop` (close path).

### Maintenance & CI Conformance Loop
- **Cost:** Each model tracks **5–7 Crystal methods** via `drift.lock` SHA-256 digests (`crystal-verifier check`), so unrelated PRs (UI, HTTP, MQTT, metrics) trigger **zero** Lean maintenance.
- **Crystal-to-Lean binding:** Emit lightweight JSON action traces in existing `spec/` tests (crash-recovery specs, Raft simulation specs, AMQP channel specs) and replay them against the compiled Lean 4 executable checker (derived directly from the proven transition function). That closes the refinement gap between the Lean model and real Crystal code without maintaining 3,721 manual proofs!
- **Pre-requisite before starting Stage 2:** Fix `PureFunctionEmitter` `"from"` keyword escaping (Wave 3b) so `crystal-verifier auto-verify` checks `raft_replication` cleanly, and fix `MT005` / `VB REFUTED_SAFE` so static concurrency findings serve as the low-noise Stage 1 gate while Lean 4 handles Stage 2 domain invariants.
