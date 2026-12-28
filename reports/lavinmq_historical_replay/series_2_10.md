# LavinMQ Historical Replay — Series 2.10 (`v2.10.0`–`v2.10.7`)

- **Toolchain**: Crystal `1.22.3` (LLVM `18.1.3`), Shards `0.20.0`, Lean `4.16.0`, `crystal-verifier` `1e21a04c0f9a1c4162c19548f90100f68081a1640` (PR #34)
- **Manifest**: `targets/lavinmq_replay.toml` (`entrypoint = "src/lavinmq.cr"`, `targets = ["LavinMQ*", "RingConsistentHasher", "MFile"]`, 8 slices)
- **Blind protocol**: Phase A completed for all 8 tags (`v2.10.0`–`v2.10.7`) with `SHA256SUMS` sealed before reading `corpus_fixed.jsonl` or any git diffs. All 8 worktrees removed; `lavinmq` clean.
- **Compatibility**: **8/8 tags `COMPATIBLE`** (0 compiler incompatibilities, 0 crashes, 0 OOMs; `check` exit code `1` is normal when gaps exist).

## Phase A Run Summary (All 8 Tags)

| Tag | Commit | Status | `COMPLETED_AT` (UTC) | Types / Fns | `sweep_raw` | `sweep_stmt` | `bug_hunt` | `verify_bugs` (PROVEN / REFUTED / TRIAGE) | `check` 8 Slices (dis/total, A/B gaps, lean_err) | `SHA256SUMS` |
|---|---|---|---|---:|---:|---:|---:|---|---|---:|
| `v2.10.0` | `7badb185` | `COMPATIBLE` | `2026-12-26T21:14:19+00:00` | 387 / 3646 | 648 | 395 | 38 | 395 (382 / 8 / 5) | 72/373 (81/220, 49) | OK (30) |
| `v2.10.1` | `6186a133` | `COMPATIBLE` | `2026-12-26T21:22:10+00:00` | 388 / 3677 | 653 | 396 | 38 | 396 (383 / 8 / 5) | 73/380 (84/223, 49) | OK (30) |
| `v2.10.2` | `3b497e75` | `COMPATIBLE` | `2026-12-26T21:30:39+00:00` | 388 / 3679 | 653 | 396 | 38 | 396 (383 / 8 / 5) | 73/380 (84/223, 49) | OK (30) |
| `v2.10.3` | `a5a53794` | `COMPATIBLE` | `2026-12-26T21:37:22+00:00` | 388 / 3682 | 653 | 396 | 38 | 396 (383 / 8 / 5) | 73/380 (84/223, 49) | OK (30) |
| `v2.10.4` | `0845f259` | `COMPATIBLE` | `2026-12-26T21:43:44+00:00` | 389 / 3697 | 653 | 400 | 38 | 400 (387 / 8 / 5) | 73/380 (84/223, 49) | OK (30) |
| `v2.10.5` | `9911333b` | `COMPATIBLE` | `2026-12-26T21:49:39+00:00` | 390 / 3703 | 654 | 400 | 38 | 400 (387 / 8 / 5) | 73/380 (84/223, 49) | OK (30) |
| `v2.10.6` | `30d5710d` | `COMPATIBLE` | `2026-12-26T21:55:46+00:00` | 390 / 3705 | 654 | 400 | 38 | 400 (387 / 8 / 5) | 74/381 (84/223, 49) | OK (30) |
| `v2.10.7` | `4fb4ea6f` | `COMPATIBLE` | `2026-12-26T22:01:45+00:00` | 392 / 3722 | 655 | 401 | 38 | 401 (388 / 8 / 5) | 73/384 (84/227, 49) | OK (30) |

Rule breakdown on `v2.10.0` vs `v2.10.7`:
- `v2.10.0` `sweep_raw`: `{'CH001_IGNORED_TRY_SEND': 9, 'MT000_CHANNEL_ALIAS_AFTER_SEND': 10, 'MT001_MULTIWORD_TEARING': 52, 'MT002_COLLECTION_RACE': 491, 'MT007_UNGUARDED_FIELD_ACCESS': 39, 'RV001_IGNORED_FAILURE_BOOL': 40, 'SG001_MUTATING_HASH_DEFAULT': 7}` · `sweep_stmt`: `{'MT001': 310, 'MT002': 71, 'MT005': 9, 'MT007': 5}` · `bug_hunt`: `{'BUG002': 5, 'BUG003': 32, 'BUG004': 1}`
- `v2.10.7` `sweep_raw`: `{'CH001_IGNORED_TRY_SEND': 9, 'MT000_CHANNEL_ALIAS_AFTER_SEND': 10, 'MT001_MULTIWORD_TEARING': 52, 'MT002_COLLECTION_RACE': 496, 'MT007_UNGUARDED_FIELD_ACCESS': 40, 'RV001_IGNORED_FAILURE_BOOL': 41, 'SG001_MUTATING_HASH_DEFAULT': 7}` · `sweep_stmt`: `{'MT001': 314, 'MT002': 72, 'MT005': 10, 'MT007': 5}` · `bug_hunt`: `{'BUG002': 5, 'BUG003': 32, 'BUG004': 1}`
- Note: Initial multi-tag runner (`task-21`) hit the ~10-minute command timeout during `v2.10.2 verify_bugs`; orphaned PID was stopped cleanly and `v2.10.2` (`verify_bugs` + 8 slices) through `v2.10.7` ran in chunked ~4-minute invocations (`run_tag_phase_a.sh`), with zero partial-output reuse for `verify_bugs`.

## Phase B Strict Scoring Summary (`FIX-046`–`FIX-136`, `n = 91`)

- **Total bugs in `series == "2.10"`**: **91** (83 Crystal-scope, 8 out-of-scope)
- **`CAUGHT_DIRECT`**: **6** (7.2% of Crystal-scope) — 2 P0, 3 P1, 1 P2
- **`CAUGHT_PARTIAL`**: **1** (8.4% direct+partial of Crystal-scope) — 1 P1
- **`MISSED`**: **76**
- **`OUT_OF_SCOPE`**: **8** (`FIX-050`, `FIX-058`, `FIX-084`, `FIX-129`–`FIX-133`)
- **`TOOL_COMPAT_BLOCKED`**: **0**

### Fix-Delta Summary

- Among `CAUGHT_DIRECT` (`n = 6`): `CROSS_MINOR_DEFERRED = 6`, `CONFIRMED_DISAPPEARED = 0`, `PERSISTED_NOISE = 0`, `BLOCKED = 0` (all 6 direct catches and the 1 partial catch have `fixed_in_tag = v2.11.0`, outside the `v2.10.x` tag window).
- Across all 91 rows: `CROSS_MINOR_DEFERRED = 66`, `NOT_APPLICABLE_NOT_CAUGHT = 17`, `NOT_APPLICABLE = 8`.

### Breakdown by Severity

| Severity | Direct | Partial | Missed | Out of Scope | Total |
|---|---:|---:|---:|---:|---:|
| P0 | 2 | 0 | 22 | 0 | 24 |
| P1 | 3 | 1 | 23 | 0 | 27 |
| P2 | 1 | 0 | 25 | 1 | 27 |
| P3 | 0 | 0 | 6 | 7 | 13 |

### Breakdown by Pre-Fix Tag

| Pre-Fix Tag | Direct | Partial | Missed | Out of Scope | Total |
|---|---:|---:|---:|---:|---:|
| `v2.10.0` | 0 | 0 | 4 | 1 | 5 |
| `v2.10.1` | 0 | 0 | 1 | 0 | 1 |
| `v2.10.2` | 0 | 0 | 6 | 0 | 6 |
| `v2.10.3` | 0 | 0 | 1 | 1 | 2 |
| `v2.10.4` | 0 | 0 | 3 | 0 | 3 |
| `v2.10.5` | 0 | 0 | 2 | 0 | 2 |
| `v2.10.6` | 0 | 0 | 2 | 0 | 2 |
| `v2.10.7` | 6 | 1 | 57 | 6 | 70 |

### Breakdown by Submodule

| Submodule | Direct | Partial | Missed | Out of Scope | Total |
|---|---:|---:|---:|---:|---:|
| `amqp_client_channel` | 0 | 0 | 5 | 0 | 5 |
| `auth_vhost` | 1 | 0 | 5 | 0 | 6 |
| `clustering_other` | 0 | 1 | 4 | 0 | 5 |
| `dead_lettering` | 1 | 0 | 7 | 0 | 8 |
| `definitions` | 0 | 0 | 3 | 0 | 3 |
| `federation_shovel` | 0 | 0 | 5 | 0 | 5 |
| `http_mgmt` | 0 | 0 | 8 | 6 | 14 |
| `mqtt` | 0 | 0 | 13 | 0 | 13 |
| `other` | 0 | 0 | 3 | 2 | 5 |
| `queue_lifecycle` | 4 | 0 | 5 | 0 | 9 |
| `raft_replication` | 0 | 0 | 4 | 0 | 4 |
| `storage` | 0 | 0 | 14 | 0 | 14 |

## Direct & Partial Catches (All Verified Against Pre-Fix Source & Diffs)

| ID | PR / Commit | Sev | Window | Verdict | Tool / Rule | Exact Location | Notes |
|---|---|---|---|---|---|---|---|
| `FIX-071` | `cloudamqp/lavinmq#2403` (`ce4392ab`) | P0 | `v2.10.7->v2.11.0` | **CAUGHT_DIRECT** | `sweep_raw` / `MT002_COLLECTION_RACE` | `src/lavinmq/amqp/argument/dead_lettering.cr:22:11; src/lavinmq/amqp/argument/dead_lettering.cr:26:11` | Direct match on DeadLettering::Tasks#@pending_tasks Deque<< and Deque#shift?. Fix ce4392ab (#2403) replaced the shared DeadLetterer#@tasks with per-chain Tasks pooled via Sync::Exclusive. |
| `FIX-080` | `cloudamqp/lavinmq#2528` (`6a22c870`) | P1 | `v2.10.7->v2.11.0` | **CAUGHT_PARTIAL** | `verify_bugs` / `MT001 (PROVEN_BUG)` | `src/lavinmq/clustering/client.cr:684 (close) vs src/lavinmq/clustering/client.cr:116 (follow)` | Partial catch: flags the unsynchronized @closed check-then-set in Clustering::Client#close (lines 683-684), but misses the primary coordination bug requiring a second concurrent caller to wait on @close_done until proxy ports finish closing (6a22c870, #2528). |
| `FIX-093` | `cloudamqp/lavinmq#2404` (`2c021705`) | P1 | `v2.10.7->v2.11.0` | **CAUGHT_DIRECT** | `sweep_raw; verify_bugs` / `MT007_UNGUARDED_FIELD_ACCESS; MT001 (PROVEN_BUG); MT007 (NEEDS_TRIAGE)` | `src/lavinmq/amqp/queue/queue.cr:73:7,77:7,90:7,161:21,355:27,649:39,666:52,901:27,1075:44,1100:10,1153:19; verify_bugs 601 (close) vs 77 (consumers_size)` | Direct match on unguarded Queue#@consumers reads/decisions across 9 methods fixed in 2c021705 (#2404). Caveat: Channel#consume's separate TOCTOU (in_exclusive_use? before add_consumer) was not independently flagged, and verify_bugs suggested Sync::RWLock while upstream kept @consumers_lock plus Atomic(Int32) @consumer_count and @consumers_closed. |
| `FIX-094` | `cloudamqp/lavinmq#2402` (`1f415507`) | P1 | `v2.10.7->v2.11.0` | **CAUGHT_DIRECT** | `sweep_raw; verify_bugs` / `MT002_COLLECTION_RACE; MT002 (PROVEN_BUG)` | `src/lavinmq/amqp/queue/queue.cr:96:7,100:7,104:7,611:7,984:21; verify_bugs 611 (close) vs 611 (close)` | Direct match across all 5 methods fixed in 1f415507 (#2402): basic_get_unacked_push (:96), basic_get_unacked_reject! (:100), basic_get_unacked_size (:104), close (:611), and unacked_messages (:984). Suggested fix literally named Sync::Exclusive, matching upstream. |
| `FIX-097` | `cloudamqp/lavinmq#2401` (`867a76ae`) | P1 | `v2.10.7->v2.11.0` | **CAUGHT_DIRECT** | `sweep_raw; verify_bugs` / `MT002_COLLECTION_RACE; MT002 (PROVEN_BUG)` | `src/lavinmq/amqp/queue/queue.cr:610:7,991:26,993:9,1017:7,1036:16; verify_bugs 610 (close) vs 993 (with_delivery_count_header)` | Direct match across all 4 methods fixed in 867a76ae (#2401): close (:610), with_delivery_count_header (:991,:993), delete_message (:1017), and reject (:1036). Upstream guarded all 4 sites with @msg_store_lock. |
| `FIX-099` | `cloudamqp/lavinmq#2400` (`856fec55`) | P2 | `v2.10.7->v2.11.0` | **CAUGHT_DIRECT** | `verify_bugs` / `MT001 (PROVEN_BUG)` | `src/lavinmq/server.cr:325 (flow) vs 32 (flow?); src/lavinmq/vhost.cr:55 (flow=) vs 51 (flow?)` | Exact match on both Server#@flow and VHost#@flow read/write methods and exact Atomic(Bool) remediation applied in 856fec55 (#2400). |
| `FIX-109` | `cloudamqp/lavinmq#2517` (`53a03a99`) | P0 | `v2.10.7->v2.11.0` | **CAUGHT_DIRECT** | `check:queue_lifecycle` / `AddChecked (B_internal)` | `src/lavinmq/amqp/queue/queue.cr:846:10; src/lavinmq/amqp/queue/queue.cr:848:10` | Direct match on the unchecked Int64 addition `msg.timestamp + ttl` inside AMQP::Queue#expire_at (both branches :846 and :848). Caveat: VC was tiered B_internal (P3-P4) and the SMT solver picked a negative-overflow witness (-1 + Int64::MIN) rather than positive overflow (timestamp + Int64::MAX); upstream 53a03a99 (#2517) switched to `&+` with `expire_at > MAX_EXPIRE_AT || expire_at < 0`. |

## Key Findings & Notable Misses

- **Strongest cluster of real catches (`v2.10.7 -> v2.11.0`)**: Series `2.10` contains the upstream multithreading-readiness PR series (`#2399`–`#2407`) plus `#2517`. `crystal-verifier` directly caught **5 of the 9** MT PRs (`#2400`, `#2401`, `#2402`, `#2403`, `#2404`) — in `#2400`, `#2402`, and `#2401` even recommending the exact primitive (`Atomic(Bool)` / `Sync::Exclusive`) adopted upstream — and caught **P0 `#2517`** (`AMQP::Queue#expire_at` unchecked `Int64` addition `msg.timestamp + ttl`) via `check:queue_lifecycle` `AddChecked` (albeit tiered `B_internal` with a negative-overflow SMT witness `-1 + Int64::MIN`).
- **Why the other 4 MT PRs were missed**:
  - `FIX-062` (`#2399`, `BoolChannel#set/#swap`): top-level `class BoolChannel` is outside manifest `targets = ["LavinMQ*", "RingConsistentHasher", "MFile"]`.
  - `FIX-095` (`#2405`, `Queue#time_to_message_expiration` / `redeliver_message` / `purge`): `env.message` view escaped `@msg_store_lock` after an in-lock `@msg_store.first?`; alias escape past lock release is not modeled.
  - `FIX-096` (`#2406`, `StreamConsumer#@requeued`): cross-object lock (`Stream#@msg_store_lock` guarding `StreamConsumer#@requeued`).
  - `FIX-098` (`#2407`, `DelayedExchangeQueue#time_to_message_expiration`): `MT007` did not propagate `Queue#@msg_store` contract through `delayed_msg_store` helper (`@msg_store.as(DelayedMessageStore)`).
- **Other notable misses**:
  - `FIX-060` (`#2703`, P0): uncaught `MessageStore::Error` in `should_start_expire_fiber?` (only lock-contract `MT007` fired).
  - `FIX-063` (`#2722`, P0) & `FIX-064` (`#2721`, P0): `.meta` overcount EOF / missing `delete_meta_files`; `check:storage` emitted unrelated `SubChecked` underflows (`@size -= 1` and opaque `Math.min(ready, @size)`).
  - `FIX-081` (`#2508`, P0): ring federation RPC deadlock (`BUG004` only checks direct `yield` under lock).
  - `FIX-103` (`#2531`, P1): blocking upstream delete I/O under vhost definitions lock (transitive I/O not flagged by `BUG004`).
  - `FIX-122` (`#2384`, P2): `MessageStore#avg_bytesize` `OverflowError` (0 hits).
  - `FIX-124` (`#2380`, P2): `broker.cr:131` `RV001` flagged `session.publish`, missing `session.subscribe` at `:126`.
- **Fix-Delta limitation**: All 6 `CAUGHT_DIRECT` and 1 `CAUGHT_PARTIAL` entries were fixed in `v2.11.0`, so none could be Fix-Delta verified inside `raw_outputs/v2.10.{0..7}/` (`CROSS_MINOR_DEFERRED`).

## All 91 Rows (`FIX-046`–`FIX-136`)

| ID | Pre-Fix -> Fixed | Sev | Submodule | Class | Verdict | Fix-Delta | Matched |
|---|---|---|---|---|---|---|---|
| `FIX-046` | `v2.10.0->v2.10.1` | P2 | `mqtt` | `protocol_violation` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-047` | `v2.10.0->v2.10.1` | P2 | `mqtt` | `invalid_config_stall` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-048` | `v2.10.0->v2.10.1` | P1 | `storage` | `retention_and_memory_leak` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-049` | `v2.10.0->v2.10.1` | P1 | `definitions` | `auth_config_persistence` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-050` | `v2.10.0->v2.10.1` | P3 | `http_mgmt` | `ui_css_bug` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` | — |
| `FIX-051` | `v2.10.1->v2.10.2` | P0 | `raft_replication` | `data_resurrection_and_fd_leak` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-052` | `v2.10.2->v2.10.3` | P2 | `clustering_other` | `graceful_shutdown_crash` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-053` | `v2.10.2->v2.10.3` | P0 | `raft_replication` | `cluster_outage_isr_loss` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-054` | `v2.10.2->v2.10.3` | P2 | `clustering_other` | `missing_tls_proxy` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-055` | `v2.10.2->v2.10.3` | P0 | `raft_replication` | `segfault_stdlib_override` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-056` | `v2.10.2->v2.10.3` | P1 | `http_mgmt` | `http_empty_body_regression` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-057` | `v2.10.2->v2.10.3` | P1 | `other` | `tls_config_bypass` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-058` | `v2.10.3->v2.10.4` | P3 | `other` | `packaging_build_bug` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` | — |
| `FIX-059` | `v2.10.3->v2.10.4` | P1 | `http_mgmt` | `memory_spike_stall` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-060` | `v2.10.4->v2.10.5` | P0 | `storage` | `startup_crash_loop` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-061` | `v2.10.4->v2.10.5` | P1 | `amqp_client_channel` | `consumer_starvation` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-062` | `v2.10.4->v2.10.5` | P1 | `queue_lifecycle` | `mt_race_lost_wakeup` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-063` | `v2.10.5->v2.10.6` | P0 | `storage` | `startup_crash_loop` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-064` | `v2.10.5->v2.10.6` | P0 | `storage` | `metadata_desync_crash` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | — |
| `FIX-065` | `v2.10.7->v2.11.0` | P1 | `mqtt` | `disk_alarm_bypass` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-066` | `v2.10.7->v2.11.0` | P0 | `other` | `emfile_broker_crash` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-067` | `v2.10.7->v2.11.0` | P0 | `mqtt` | `fd_leak_broker_crash` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-068` | `v2.10.7->v2.11.0` | P0 | `storage` | `emfile_broker_crash` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-069` | `v2.10.7->v2.11.0` | P1 | `federation_shovel` | `data_loss_on_policy_change` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-070` | `v2.10.7->v2.11.0` | P0 | `storage` | `data_resurrection_on_crash` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-071` | `v2.10.7->v2.11.0` | P0 | `dead_lettering` | `mt_race_data_loss_crash` | `CAUGHT_DIRECT` | `CROSS_MINOR_DEFERRED` | `sweep_raw` / `MT002_COLLECTION_RACE` |
| `FIX-072` | `v2.10.7->v2.11.0` | P1 | `amqp_client_channel` | `message_strand_and_loss` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-073` | `v2.10.7->v2.11.0` | P0 | `dead_lettering` | `data_loss_on_shutdown` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-074` | `v2.10.6->v2.11.0` | P0 | `dead_lettering` | `data_loss_on_restart` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-075` | `v2.10.7->v2.11.0` | P1 | `queue_lifecycle` | `policy_atomicity_gap` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-076` | `v2.10.7->v2.11.0` | P1 | `queue_lifecycle` | `mt_race_stale_policy` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-077` | `v2.10.7->v2.11.0` | P0 | `storage` | `use_after_munmap_segfault` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-078` | `v2.10.7->v2.11.0` | P0 | `storage` | `sigbus_crash` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-079` | `v2.10.7->v2.11.0` | P1 | `amqp_client_channel` | `ktls_timeout_bug` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-080` | `v2.10.7->v2.11.0` | P1 | `clustering_other` | `promotion_bind_race` | `CAUGHT_PARTIAL` | `CROSS_MINOR_DEFERRED` | `verify_bugs` / `MT001 (PROVEN_BUG)` |
| `FIX-081` | `v2.10.7->v2.11.0` | P0 | `federation_shovel` | `deadlock` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-082` | `v2.10.7->v2.11.0` | P1 | `auth_vhost` | `tls_cipher_bypass` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-083` | `v2.10.7->v2.11.0` | P1 | `auth_vhost` | `tls_config_ignored` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-084` | `v2.10.7->v2.11.0` | P2 | `http_mgmt` | `ui_browser_compat` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` | — |
| `FIX-085` | `v2.10.7->v2.11.0` | P0 | `mqtt` | `silent_data_corruption` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-086` | `v2.10.6->v2.11.0` | P0 | `mqtt` | `data_loss_and_queue_close` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-087` | `v2.10.7->v2.11.0` | P0 | `storage` | `startup_segfault` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-088` | `v2.10.7->v2.11.0` | P0 | `dead_lettering` | `startup_crash_and_false_confirm` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-089` | `v2.10.7->v2.11.0` | P2 | `storage` | `mmap_leak` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-090` | `v2.10.7->v2.11.0` | P2 | `queue_lifecycle` | `protocol_error_on_race` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-091` | `v2.10.7->v2.11.0` | P1 | `auth_vhost` | `shutdown_race` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-092` | `v2.10.7->v2.11.0` | P0 | `amqp_client_channel` | `false_publish_confirm` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-093` | `v2.10.7->v2.11.0` | P1 | `queue_lifecycle` | `mt_race_consumer_exclusivity` | `CAUGHT_DIRECT` | `CROSS_MINOR_DEFERRED` | `sweep_raw; verify_bugs` / `MT007_UNGUARDED_FIELD_ACCESS; MT001 (PROVEN_BUG); MT007 (NEEDS_TRIAGE)` |
| `FIX-094` | `v2.10.7->v2.11.0` | P1 | `queue_lifecycle` | `mt_race_corruption_crash` | `CAUGHT_DIRECT` | `CROSS_MINOR_DEFERRED` | `sweep_raw; verify_bugs` / `MT002_COLLECTION_RACE; MT002 (PROVEN_BUG)` |
| `FIX-095` | `v2.10.7->v2.11.0` | P0 | `storage` | `mt_race_use_after_munmap` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-096` | `v2.10.7->v2.11.0` | P1 | `storage` | `mt_race_corruption_crash` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-097` | `v2.10.7->v2.11.0` | P1 | `queue_lifecycle` | `mt_race_corruption_crash` | `CAUGHT_DIRECT` | `CROSS_MINOR_DEFERRED` | `sweep_raw; verify_bugs` / `MT002_COLLECTION_RACE; MT002 (PROVEN_BUG)` |
| `FIX-098` | `v2.10.7->v2.11.0` | P1 | `dead_lettering` | `mt_race_corruption_crash` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-099` | `v2.10.7->v2.11.0` | P2 | `auth_vhost` | `mt_data_race` | `CAUGHT_DIRECT` | `CROSS_MINOR_DEFERRED` | `verify_bugs` / `MT001 (PROVEN_BUG)` |
| `FIX-100` | `v2.10.7->v2.11.0` | P1 | `amqp_client_channel` | `protocol_semantic_bug` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-101` | `v2.10.7->v2.11.0` | P2 | `mqtt` | `mqtt_wildcard_bug` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-102` | `v2.10.7->v2.11.0` | P2 | `mqtt` | `mqtt_wildcard_security` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-103` | `v2.10.7->v2.11.0` | P1 | `federation_shovel` | `lock_blocking_stall` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-104` | `v2.10.7->v2.11.0` | P2 | `federation_shovel` | `upstream_resource_leak` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-105` | `v2.10.7->v2.11.0` | P2 | `federation_shovel` | `orphan_federation_link` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-106` | `v2.10.7->v2.11.0` | P2 | `raft_replication` | `replication_stall` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-107` | `v2.10.7->v2.11.0` | P3 | `storage` | `page_fault_thrash` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-108` | `v2.10.7->v2.11.0` | P3 | `http_mgmt` | `tcp_nodelay_ignored` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-109` | `v2.10.7->v2.11.0` | P0 | `queue_lifecycle` | `integer_overflow_crash_loop` | `CAUGHT_DIRECT` | `CROSS_MINOR_DEFERRED` | `check:queue_lifecycle` / `AddChecked (B_internal)` |
| `FIX-110` | `v2.10.7->v2.11.0` | P2 | `mqtt` | `swallowed_error_hang` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-111` | `v2.10.7->v2.11.0` | P2 | `http_mgmt` | `unbounded_close_wait` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-112` | `v2.10.7->v2.11.0` | P2 | `mqtt` | `ws_close_frame_missing` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-113` | `v2.10.7->v2.11.0` | P2 | `mqtt` | `spurious_lwt` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-114` | `v2.10.7->v2.11.0` | P3 | `http_mgmt` | `unhandled_exception` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-115` | `v2.10.7->v2.11.0` | P1 | `definitions` | `deserialization_crash` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-116` | `v2.10.7->v2.11.0` | P2 | `http_mgmt` | `wrong_http_status` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-117` | `v2.10.7->v2.11.0` | P2 | `mqtt` | `wrong_error_scope` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-118` | `v2.10.7->v2.11.0` | P3 | `dead_lettering` | `silent_drop_no_warning` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-119` | `v2.10.7->v2.11.0` | P2 | `dead_lettering` | `ttl_and_redelivered_bug` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-120` | `v2.10.7->v2.11.0` | P1 | `other` | `control_socket_clobber` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-121` | `v2.10.7->v2.11.0` | P2 | `definitions` | `export_corruption` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-122` | `v2.10.7->v2.11.0` | P2 | `http_mgmt` | `overflow_error` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-123` | `v2.10.7->v2.11.0` | P2 | `clustering_other` | `listener_rebind_race` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-124` | `v2.10.7->v2.11.0` | P2 | `mqtt` | `protocol_violation` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-125` | `v2.10.7->v2.11.0` | P3 | `http_mgmt` | `wrong_api_field` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-126` | `v2.10.7->v2.11.0` | P2 | `queue_lifecycle` | `exclusivity_violation` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-127` | `v2.10.7->v2.11.0` | P2 | `dead_lettering` | `header_parsing_crash` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-128` | `v2.10.7->v2.11.0` | P3 | `auth_vhost` | `shutdown_loop_leak` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-129` | `v2.10.7->v2.11.0` | P3 | `http_mgmt` | `ui_refresh_bug` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` | — |
| `FIX-130` | `v2.10.7->v2.11.0` | P3 | `http_mgmt` | `docs_auth_cookie_bug` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` | — |
| `FIX-131` | `v2.10.7->v2.11.0` | P3 | `http_mgmt` | `ui_count_bug` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` | — |
| `FIX-132` | `v2.10.7->v2.11.0` | P3 | `http_mgmt` | `ui_theme_bfcache_bug` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` | — |
| `FIX-133` | `v2.10.7->v2.11.0` | P3 | `other` | `docker_build_bug` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` | — |
| `FIX-134` | `v2.10.7->v2.11.0` | P1 | `auth_vhost` | `missing_authorization_check` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-135` | `v2.10.7->v2.11.0` | P0 | `storage` | `data_resurrection_on_crash` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |
| `FIX-136` | `v2.10.7->v2.11.0` | P2 | `clustering_other` | `timeout_ignored` | `MISSED` | `CROSS_MINOR_DEFERRED` | — |

