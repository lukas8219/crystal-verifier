# LavinMQ Historical Replay — Summary Report

- **Target:** `cloudamqp/lavinmq` (`v2.9.0`–`v2.13.0-beta.1` + `upstream/main` `22e14a3be8c2bf6c35dc084bc1844d863060b230`)
- **Tool:** `crystal-verifier` (`1e21a04c`, post-PR #34), Crystal `1.22.3` (LLVM `18.1.3`), Lean `4.16.0`
- **Manifest:** [`targets/lavinmq_replay.toml`](file:///home/antigravity/lukas8219/crystal-verifier/targets/lavinmq_replay.toml) (8 core slices, strictly domain-free external config)
- **Corpus:** **387 items** — `225` upstream fixed (`FIX-001`–`FIX-225`), `63` upstream open (`OPEN-001`–`OPEN-063`), `99` manual fork audit (`MAN-001`–`MAN-099`)
- **Blind protocol:** Phase A completed and SHA-256 sealed per tag/ref before reading corpus JSONLs or fix diffs. Cross-minor Fix-Delta checks verified directly against `/tmp/lavinmq-replay/raw_outputs/`.
- **Companion files:** [master_corpus_scored.jsonl](./master_corpus_scored.jsonl) · [blind_spot_taxonomy.md](./blind_spot_taxonomy.md) · [stage2_lean_roi.md](./stage2_lean_roi.md) · [precision_oldest.md](./precision_oldest.md) · [precision_main.md](./precision_main.md) · [new_bugs_main.md](./new_bugs_main.md) · [auto_verify_subsystems.json](./auto_verify_subsystems.json)

> **Wave 3b status:** Complete on local branch `improve-generalist-static-rules` (`c2a44c3a`, zero added domain terms; see Section 3 and [before_after_lift.md](./before_after_lift.md)). Executive tables in Sections 1–2 preserve the sealed baseline (`1e21a04c`); Wave 3b raised upstream-fixed `CAUGHT_DIRECT` `7 -> 10` (`10/10 CONFIRMED_DISAPPEARED`), `ALL` `CAUGHT_DIRECT` `27 -> 32` (`D+P: 44 -> 50`), cut `main` `MT005` `316 -> 117`, cut `MT001` `-9` to `-10` per tag, eliminated `42/42` `VB REFUTED_SAFE` across 8 tags, and unblocked `AutoPure.lean` (`0 -> 111` kernel-checked fns on `main`).

---

## 1. Executive Scorecard

### 1.1 Recall by Release Series & Source

| Group | Total | Crystal-Scope | Compat. Eval | `CAUGHT_DIRECT` | `CAUGHT_PARTIAL` | `MISSED` | `OUT_OF_SCOPE` | `BLOCKED` | Direct % (Scope) | D+P % (Scope) | Direct % (Compat) | D+P % (Compat) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `2.9` (`FIX-001`–`045`) | 45 | 40 | 22 | 0 | 2 | 20 | 5 | 18 | 0.00% | 5.00% | 0.00% | 9.09% |
| `2.10` (`FIX-046`–`136`) | 91 | 83 | 83 | 6 | 1 | 76 | 8 | 0 | 7.23% | 8.43% | 7.23% | 8.43% |
| `2.11` (`FIX-137`–`201`) | 65 | 58 | 58 | 1 | 1 | 56 | 7 | 0 | 1.72% | 3.45% | 1.72% | 3.45% |
| `2.12` (`FIX-202`–`222`) | 21 | 20 | 20 | 0 | 0 | 20 | 1 | 0 | 0.00% | 0.00% | 0.00% | 0.00% |
| `2.13-main` (`FIX-223`–`225`) | 3 | 3 | 3 | 0 | 1 | 2 | 0 | 0 | 0.00% | 33.33% | 0.00% | 33.33% |
| **All Fixed (`upstream_fixed`)** | 225 | 204 | 186 | 7 | 5 | 174 | 21 | 18 | 3.43% | 5.88% | 3.76% | 6.45% |
| `OPEN` (`OPEN-001`–`063`) | 63 | 57 | 57 | 3 | 2 | 52 | 6 | 0 | 5.26% | 8.77% | 5.26% | 8.77% |
| `MAN` (`MAN-001`–`099`) | 99 | 98 | 98 | 17 | 10 | 71 | 1 | 0 | 17.35% | 27.55% | 17.35% | 27.55% |
| **ALL COMBINED** | 387 | 359 | 341 | 27 | 17 | 297 | 28 | 18 | 7.52% | 12.26% | 7.92% | 12.90% |

> *Note on `2.9` blocked bonus check:* `FIX-042` (`#2247`, P0 `MessageStore#purge_all`) is strictly scored `TOOL_COMPAT_BLOCKED` because `pre_fix_tag == v2.9.0` fails Crystal `1.22.3` compilation; on still-unfixed `v2.9.2`/`v2.9.3`, `check:storage` caught the `@size` underflow (`SubChecked`), though `v2.9.4`'s `Math.min(ready, @size)` fix remained `PERSISTED_NOISE` (opaque inline `Math.min`).

### 1.2 Recall by Severity (`P0`–`P4`)

| Severity | All Total | Scope | Compat | Direct | Partial | Missed | OOS | Blocked | Direct % (Scope) | D+P % (Scope) | Fixed-Only D / P (Scope) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| **P0** | 63 | 63 | 60 | 4 | 2 | 54 | 0 | 3 | 6.35% | 9.52% | 3 / 2 (55) |
| **P1** | 106 | 106 | 101 | 3 | 3 | 95 | 0 | 5 | 2.83% | 5.66% | 3 / 1 (70) |
| **P2** | 137 | 135 | 127 | 19 | 11 | 97 | 2 | 8 | 14.07% | 22.22% | 1 / 2 (55) |
| **P3** | 77 | 51 | 49 | 1 | 0 | 48 | 26 | 2 | 1.96% | 1.96% | 0 / 0 (24) |
| **P4** | 4 | 4 | 4 | 0 | 1 | 3 | 0 | 0 | 0.00% | 25.00% | 0 / 0 (0) |

### 1.3 Attribution by Tool & Rule (Non-Exclusive Multi-Tool Hits)

| Tool | `CAUGHT_DIRECT` | `CAUGHT_PARTIAL` | Total | Rule | `CAUGHT_DIRECT` | `CAUGHT_PARTIAL` | Total |
|---|---:|---:|---:|---|---:|---:|---:|
| `verify-bugs` | 20 | 8 | 28 | `MT001` | 10 | 8 | 18 |
| `sweep_raw` | 21 | 6 | 27 | `MT002` | 16 | 1 | 17 |
| `sweep_stmt` | 16 | 6 | 22 | `AddChecked` | 1 | 3 | 4 |
| `check (VCGen)` | 2 | 5 | 7 | `MT007` | 2 | 2 | 4 |
| `bug-hunt` | 2 | 1 | 3 | `BUG003` | 2 | 1 | 3 |
| — | — | — | — | `CH001` | 1 | 1 | 2 |
| — | — | — | — | `ArrayIndexSignedChecked` | 0 | 1 | 1 |
| — | — | — | — | `IntCastChecked` | 1 | 0 | 1 |
| — | — | — | — | `RV001` | 1 | 0 | 1 |
| — | — | — | — | `VCGen (mfile multi-op)` | 0 | 1 | 1 |

### 1.4 Blind Precision / False-Positive Rate (`v2.9.2` vs `main`)

Full sample-by-sample audits: [precision_oldest.md](./precision_oldest.md) (`v2.9.2`, `n=254` audited) and [precision_main.md](./precision_main.md) (`main`, `n=221` audited). Evaluated under `-Dpreview_mt` semantics (`random.seed(42)`, up to 20 items per bucket).

| Tool / Rule Bucket | `v2.9.2` Total | `v2.9.2` TP/Sample (Precision / FP%) | `main` Total | `main` TP/Sample (Precision / FP%) | Dominant FP Root Cause |
|---|---:|---|---:|---|---|
| `sweep_raw` `CH001_IGNORED_TRY_SEND` | 9 | 9/9 (100.0% / 0.0%) | 8 | 3/8 (37.5% / 62.5%) | Coalescing `ensure_*_fiber` wrappers on `main` |
| `sweep_raw` `MT000_CHANNEL_ALIAS_AFTER_SEND` | 23 | 10/20 (50.0% / 50.0%) | 11 | 10/11 (90.9% / 9.1%) | `launcher.cr` local listeners (`v2.9.2`); `Atomic` publication (`main`) |
| `sweep_raw` `MT001_MULTIWORD_TEARING` | 48 | 10/20 (50.0% / 50.0%) | 47 | 6/20 (30.0% / 70.0%) | Unknown external `Class?` sized 16 B (`v2.9.2`); `Raft::Core` owner-lock + `Config` (`main`) |
| `sweep_raw` `MT002_COLLECTION_RACE` | 424 | 14/20 (70.0% / 30.0%) | 315 | 6/20 (30.0% / 70.0%) | HTTP local `params` Hash (`53/315` on `main`); `Raft::Core` owner-lock; init-only |
| `sweep_raw` `MT005_REENTRANT_HOLD_ACROSS_CALL` | — | *(see `sweep_stmt`)* | 316 | 0/20 (0.0% / **100.0%**) | Pure/read-only ivar/enum calls flagged after inner reentrant `sync` exit |
| `sweep_raw` `MT007_UNGUARDED_FIELD_ACCESS` | 40 | 16/20 (80.0% / 20.0%) | 32 | 13/20 (65.0% / 35.0%) | Immutable `@socket` / `Atomic(Bool)` `failed?` / manifest mismatch |
| `sweep_raw` `RV001_IGNORED_FAILURE_BOOL` | 32 | 3/20 (15.0% / 85.0%) | 42 | 3/20 (15.0% / 85.0%) | Fire-and-forget `send` / idempotent `close`/`delete` |
| `sweep_raw` `SG001_MUTATING_HASH_DEFAULT` | 6 | 2/6 (33.3% / 66.7%) | 8 | 2/8 (25.0% / 75.0%) | Method-local temporary `Hash.new { ... }` |
| `sweep_stmt` `MT001` | 268 | 15/20 (75.0% / 25.0%) | 250 | *(see `VB PROVEN_BUG`)* | `Config#apply` macro fan-out; same-fiber witnesses |
| `sweep_stmt` `MT002` | 56 | 16/20 (80.0% / 20.0%) | 36 | *(see `VB PROVEN_BUG`)* | Init-only `restore` / `SNIManager` / `rate_stats` fan-out |
| `sweep_stmt` `MT005` | 11 | 8/11 (72.7% / 27.3%)* | 6 | *(see `VB REFUTED_SAFE`)* | `*0/11` cooperative; `8/11` race under `-Dpreview_mt` |
| `sweep_stmt` `MT007` | 5 | 3/5 (60.0% / 40.0%) | 4 | *(see `precision_main.md`)* | Immutable `@socket` ref |
| `bug-hunt` `BUG001` | 1 | 1/1 (100.0% / 0.0%) | 3 | 0/3 (0.0% / 100.0%) | Interprocedural `>= 1` validators (`main`) |
| `bug-hunt` `BUG002` | 5 | 0/5 (0.0% / 100.0%) | 6 | 0/6 (0.0% / 100.0%) | Intentional fail-fast `.not_nil!("...")` / missed ivar guards |
| `bug-hunt` `BUG003` | 31 | 5/20 (25.0% / 75.0%) | 45 | 4/20 (20.0% / 80.0%) | `.bytesize`/`.size >= 0`, `& 0xFF`, `.clamp`, non-returning `bad_request` |
| `bug-hunt` `BUG004` | 1 | 1/1 (100.0% / 0.0%) | 2 | 1/2 (50.0% / 50.0%) | `Fiber.yield` under `@msg_store_lock` (TP) vs startup yield |
| `verify-bugs` `PROVEN_BUG` | 324 | 15/20 (75.0% / 25.0%) | 288 | 9/20 (45.0% / 55.0%) | `Config#apply` macro fan-out (~30%); `SNIHost` init-only |
| `verify-bugs` `REFUTED_SAFE` | 11 | *(coop-only refutes `MT005`)* | 3 | 0/3 (0.0% / **100.0% unsound**) | Refutes unlocked `@q_links`/`@metadata_username`/`@vhosts` after 13 states |
| `check` `VCGen Tier A` (`A_external`) | 86 | *(merged below)* | 164 | 6/20 (30.0% / 70.0%) | Unrealizable `Int32::MAX` `bytesize`, dropped constants, non-returning `not_found` |
| `check` `VCGen Tier B` (`B_internal`) | 196 | *(see `auto-verify` 6/20)* | 429 | 0/20 (0.0% / 100.0%) | `rate_stats`/`update_rates` macro boilerplate (`12/20 = 60%`) |
| `auto-verify` `VCGen` gaps | 100 | 6/20 (30.0% / 70.0%) | 150 | *(see `VC Tier A/B`)* | Inline `Math.min`, loop bounds, opaque abstractions (3/6 TPs = `proxy_protocol.cr`) |

### 1.5 Fix-Delta Verification Rate (Including All Completed Cross-Minor Checks)

All `9` previously `CROSS_MINOR_DEFERRED` `CAUGHT_DIRECT`/`CAUGHT_PARTIAL` rows (`7` direct + `2` partial) were verified directly against `raw_outputs/v2.11.0/` and `raw_outputs/v2.12.0/`. **Zero `CAUGHT_DIRECT` verdicts were downgraded.**

- **`CAUGHT_DIRECT` fixed-corpus (`n=7`):** **`7/7` (`100.0%`) `CONFIRMED_DISAPPEARED`**, `0` `PERSISTED_NOISE`, `0` `CROSS_MINOR_DEFERRED`, `0` `BLOCKED`.
- **`CAUGHT_PARTIAL` fixed-corpus (`n=5`):** `1/5` `CONFIRMED_DISAPPEARED` (`FIX-186` `@deleted` became `Atomic(Bool)`), `4/5` `PERSISTED_NOISE` (`FIX-035`, `FIX-038`, `FIX-080`, `FIX-224` — each documented honestly).
- **All `387` rows:** `BLOCKED`=18, `CONFIRMED_DISAPPEARED`=8, `NOT_APPLICABLE`=21, `NOT_APPLICABLE_NOT_CAUGHT`=174, `NOT_APPLICABLE_OPEN`=162, `PERSISTED_NOISE`=4

| ID | Verdict | Transition | Fix-Delta | Evidence |
|---|---|---|---|---|
| `FIX-035` | `CAUGHT_PARTIAL` | `v2.9.3 -> v2.9.4` | **`PERSISTED_NOISE`** | v2.9.4/check_queue_lifecycle.json still reports ArrayIndexSignedChecked at src/lavinmq/amqp/queue/priority_queue.cr:107:15 on `yield @stores[Math.min(prio, @max_priority)]` (ce: @stores.size=0_i32, i=0_i32). |
| `FIX-038` | `CAUGHT_PARTIAL` | `v2.9.3 -> v2.9.4` | **`PERSISTED_NOISE`** | v2.9.4/sweep_raw.json still reports CH001_IGNORED_TRY_SEND at src/lavinmq/amqp/queue/queue.cr:426 after `ensure_queue_expire_fiber` replaced direct `spawn queue_expire_loop`. |
| `FIX-071` | `CAUGHT_DIRECT` | `v2.10.7 -> v2.11.0` | **`CONFIRMED_DISAPPEARED`** | Verified v2.10.7->v2.11.0: sweep_raw MT002_COLLECTION_RACE on DeadLettering::Tasks#@pending_tasks dropped from 2 hits (:22,:26) to 0 hits. |
| `FIX-109` | `CAUGHT_DIRECT` | `v2.10.7 -> v2.11.0` | **`CONFIRMED_DISAPPEARED`** | Verified v2.10.7->v2.11.0: check:queue_lifecycle AddChecked on Queue#expire_at (queue.cr:846:10, 848:10) dropped 2->0 (v2.11.0 lines 1110-1121 switched to wrapping `&+` with bounds check). |
| `FIX-080` | `CAUGHT_PARTIAL` | `v2.10.7 -> v2.11.0` | **`PERSISTED_NOISE`** | Verified v2.10.7->v2.11.0: verify-bugs MT001 fp=4ab95fd0d206 on Clustering::Client#@closed persisted (684 vs 116 -> 778 vs 117; plus MT005 fp=0c6b0c4aa404 appeared at 774 vs 778) because #2528 left @closed non-atomic. |
| `FIX-093` | `CAUGHT_DIRECT` | `v2.10.7 -> v2.11.0` | **`CONFIRMED_DISAPPEARED`** | Verified v2.10.7->v2.11.0: sweep_raw MT007_UNGUARDED_FIELD_ACCESS on AMQP::Queue#@consumers dropped 11->0; verify-bugs MT001 (177e00bac306) & MT007 (7adb506e1822) dropped 2->0. |
| `FIX-094` | `CAUGHT_DIRECT` | `v2.10.7 -> v2.11.0` | **`CONFIRMED_DISAPPEARED`** | Verified v2.10.7->v2.11.0: sweep_raw MT002_COLLECTION_RACE on AMQP::Queue#@basic_get_unacked dropped 5->0; verify-bugs MT002 (369ebbad9a99) dropped 1->0. |
| `FIX-097` | `CAUGHT_DIRECT` | `v2.10.7 -> v2.11.0` | **`CONFIRMED_DISAPPEARED`** | Verified v2.10.7->v2.11.0: sweep_raw MT002_COLLECTION_RACE on AMQP::Queue#@deliveries dropped 5->0; verify-bugs MT002 (f5aa7780ebe6) dropped 1->0. |
| `FIX-099` | `CAUGHT_DIRECT` | `v2.10.7 -> v2.11.0` | **`CONFIRMED_DISAPPEARED`** | Verified v2.10.7->v2.11.0: verify-bugs MT001 on Server#@flow (5553e5ec4fb5) and VHost#@flow (bac3e19104ed) dropped 2->0. |
| `FIX-176` | `CAUGHT_DIRECT` | `v2.11.3 -> v2.12.0` | **`CONFIRMED_DISAPPEARED`** | Verified v2.11.3->v2.12.0: verify-bugs MT001 (a4c427532b25) and sweep_raw MT001_MULTIWORD_TEARING on AMQP::Queue#@deleted dropped 1->0 each. |
| `FIX-186` | `CAUGHT_PARTIAL` | `v2.11.3 -> v2.12.0` | **`CONFIRMED_DISAPPEARED`** | Verified v2.11.3->v2.12.0: verify-bugs MT001 (270553ea3a2e) on MQTT::Session#@deleted dropped 1->0 (upstream #2558 switched @deleted to Atomic(Bool)). |
| `FIX-224` | `CAUGHT_PARTIAL` | `v2.13.0-beta.1 -> main` | **`PERSISTED_NOISE`** | v2.13.0-beta.1 client.cr:307 (send) witness vanished after PR #2913 moved send/flush under @write_lock; state-root finding persisted on main at send_heartbeat:269 (MAN-036). |

### 1.6 `auto-verify` Evolution (`v2.9.2` -> `v2.12.1` -> `main`) & 8-Slice Snapshot (`main`)

| Tag | Live / Selected Fns | `auto_pure_lean` | `auto_vc_discharged` | `auto_vc_failed` | `auto_monitor_invariant` | `needs_manual_lean` | `vcs_dis / total` | `pure_lean_ok` | `vc_lean_checked` |
|---|---:|---:|---:|---:|---:|---:|---:|---|---|
| `v2.9.2` | 2436 / 2000 | 52 | 24 | 55 | 162 | 1707 | 50 / 150 (33.3%) | `true` | `true` |
| `v2.12.1` | 3367 / 2000 | 75 | 20 | 63 | 266 | 1576 | 40 / 150 (26.7%) | `true` | `true` |
| `main` | 4098 / 4098 | 0 | 21 | 82 | 274 | 3721 | 50 / 200 (25.0%) | `false` | `true` |

*(On `main`, `FULL` and `raft_replication` fail `AutoPure.lean` kernel check because `PureFunctionEmitter::LEAN_KEYWORDS` omits `"from"`, breaking `AppendResponse`, `RequestVote`, `TimeoutNow`, and `VoteResponse`. The other 5 pure-emitting slices on `main` emit `44` kernel-checked `auto_pure_lean` functions — see [stage2_lean_roi.md](./stage2_lean_roi.md).)*

### 1.7 Crystal `1.22.3` Compatibility Across All 22 Refs

**20 / 22 refs (`90.9%`) `COMPATIBLE`** (`0` crashes, `0` OOMs, `0` timeouts). Only `v2.9.0` and `v2.9.1` fail Crystal `1.22.3` semantic analysis due to `lib/amq-protocol 1.3.0` referencing removed `IO::Memory#@writeable` (renamed `@writable`; resolved in `v2.9.2`).

| Ref | Status | `sweep_raw` | `sweep_stmt` | `bug_hunt` | `verify_bugs` (P/R/T) | `check` 8 Slices (dis/tot, A/B gaps, err) |
|---|---|---:|---:|---:|---|---|
| `v2.9.0` | `COMPILER_INCOMPATIBLE` | — | — | — | — | lib/amq-protocol 1.3.0: IO::Memory#@writeable |
| `v2.9.1` | `COMPILER_INCOMPATIBLE` | — | — | — | — | lib/amq-protocol 1.3.0: IO::Memory#@writeable |
| `v2.9.2` | `COMPATIBLE` | 582 | 340 | 38 | 340 (324/11/5) | 69/351, gaps 282 (86/196), err 41 |
| `v2.9.3` | `COMPATIBLE` | 638 | 384 | 39 | 384 (368/11/5) | 70/367, gaps 297 (84/213), err 43 |
| `v2.9.4` | `COMPATIBLE` | 638 | 384 | 39 | 384 (368/11/5) | 71/371, gaps 300 (85/215), err 43 |
| `v2.9.5` | `COMPATIBLE` | 638 | 384 | 39 | 384 (368/11/5) | 71/371, gaps 300 (85/215), err 43 |
| `v2.10.0` | `COMPATIBLE` | 648 | 395 | 38 | 395 (382/8/5) | 72/373, gaps 301 (81/220), err 49 |
| `v2.10.1` | `COMPATIBLE` | 653 | 396 | 38 | 396 (383/8/5) | 73/380, gaps 307 (84/223), err 49 |
| `v2.10.2` | `COMPATIBLE` | 653 | 396 | 38 | 396 (383/8/5) | 73/380, gaps 307 (84/223), err 49 |
| `v2.10.3` | `COMPATIBLE` | 653 | 396 | 38 | 396 (383/8/5) | 73/380, gaps 307 (84/223), err 49 |
| `v2.10.4` | `COMPATIBLE` | 653 | 400 | 38 | 400 (387/8/5) | 73/380, gaps 307 (84/223), err 49 |
| `v2.10.5` | `COMPATIBLE` | 654 | 400 | 38 | 400 (387/8/5) | 73/380, gaps 307 (84/223), err 49 |
| `v2.10.6` | `COMPATIBLE` | 654 | 400 | 38 | 400 (387/8/5) | 74/381, gaps 307 (84/223), err 49 |
| `v2.10.7` | `COMPATIBLE` | 655 | 401 | 38 | 401 (388/8/5) | 73/384, gaps 311 (84/227), err 49 |
| `v2.11.0` | `COMPATIBLE` | 576 | 366 | 39 | 366 (358/4/4) | 74/404, gaps 330 (82/248), err 52 |
| `v2.11.1` | `COMPATIBLE` | 579 | 366 | 39 | 366 (358/4/4) | 76/410, gaps 334 (96/238), err 52 |
| `v2.11.2` | `COMPATIBLE` | 579 | 367 | 42 | 367 (359/4/4) | 76/415, gaps 339 (96/243), err 52 |
| `v2.11.3` | `COMPATIBLE` | 581 | 367 | 42 | 367 (359/4/4) | 76/415, gaps 339 (96/243), err 52 |
| `v2.12.0` | `COMPATIBLE` | 400 | 285 | 45 | 285 (277/4/4) | 78/575, gaps 497 (115/382), err 52 |
| `v2.12.1` | `COMPATIBLE` | 400 | 274 | 45 | 274 (266/4/4) | 78/575, gaps 497 (115/382), err 52 |
| `v2.13.0-beta.1` | `COMPATIBLE` | 779 | 296 | 56 | 296 (288/3/5) | 88/681, gaps 593 (164/429), err 58 |
| `main` | `COMPATIBLE` | 779 | 296 | 56 | 296 (288/3/5) | 88/681, gaps 593 (164/429), err 58 |

*(Note on `repro --run` at `main`: `593/593` Tier A/B gaps returned `NEEDS_HARNESS` because all emitted Crystal reproducers require stateful receiver setup.)*

---

## 2. Master Bug-by-Bug Table (All 387 Items)

Sorted by release series (`2.9` → `2.10` → `2.11` → `2.12` → `2.13-main` → `open` → `manual`), severity (`P0` → `P4`), and ID. Full structured records: [master_corpus_scored.jsonl](./master_corpus_scored.jsonl).

| ID | Series | Sev | Ref | Window (`pre -> fix`) | Submodule | Verdict | Tool / Rule | Location | Fix-Delta | Miss Cat / Pattern |
|---|---|---|---|---|---|---|---|---|---|---|
| `FIX-003` | `2.9` | P0 | cloudamqp/lavinmq#2133 | `v2.9.0 -> v2.9.1` | `auth_vhost` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-016` | `2.9` | P0 | cloudamqp/lavinmq#2159 | `v2.9.2 -> v2.9.3` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-017` | `2.9` | P0 | cloudamqp/lavinmq#2184 | `v2.9.2 -> v2.9.3` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `lock_escaped_view_uaf` |
| `FIX-023` | `2.9` | P0 | cloudamqp/lavinmq#2224 | `v2.9.2 -> v2.9.3` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_authz_and_security_policy` |
| `FIX-035` | `2.9` | P0 | cloudamqp/lavinmq#2293 | `v2.9.3 -> v2.9.4` | `storage` | `CAUGHT_PARTIAL` | check (queue_lifecycle) / ArrayIndexSignedChecked (A_external) | src/lavinmq/amqp/queue/priority_queue.cr:110:15 | `PERSISTED_NOISE` | — |
| `FIX-042` | `2.9` | P0 | cloudamqp/lavinmq#2247 | `v2.9.0 -> v2.10.0` | `storage` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-044` | `2.9` | P0 | cloudamqp/lavinmq#2264 | `v2.9.0 -> v2.10.0` | `auth_vhost` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-005` | `2.9` | P1 | cloudamqp/lavinmq#1995 | `v2.9.0 -> v2.9.1` | `storage` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-006` | `2.9` | P1 | cloudamqp/lavinmq#2114 | `v2.9.0 -> v2.9.1` | `clustering_other` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-012` | `2.9` | P1 | cloudamqp/lavinmq#2167 | `v2.9.1 -> v2.9.2` | `raft_replication` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-013` | `2.9` | P1 | cloudamqp/lavinmq#2161 | `v2.9.1 -> v2.9.2` | `raft_replication` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-018` | `2.9` | P1 | cloudamqp/lavinmq#2175 | `v2.9.2 -> v2.9.3` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `perf_algorithmic_complexity` |
| `FIX-025` | `2.9` | P1 | cloudamqp/lavinmq@284d9cfa | `v2.9.2 -> v2.9.3` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_config_or_lifecycle_logic` |
| `FIX-034` | `2.9` | P1 | cloudamqp/lavinmq#2288 | `v2.9.3 -> v2.9.4` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `os_kernel_behavior` |
| `FIX-036` | `2.9` | P1 | cloudamqp/lavinmq#2286 | `v2.9.3 -> v2.9.4` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-037` | `2.9` | P1 | cloudamqp/lavinmq#2237 | `v2.9.3 -> v2.9.4` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `perf_yield_frequency` |
| `FIX-043` | `2.9` | P1 | cloudamqp/lavinmq#2263 | `v2.9.0 -> v2.10.0` | `amqp_client_channel` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-001` | `2.9` | P2 | cloudamqp/lavinmq#2124 | `v2.9.0 -> v2.9.1` | `auth_vhost` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-004` | `2.9` | P2 | cloudamqp/lavinmq#2129 | `v2.9.0 -> v2.9.1` | `other` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-007` | `2.9` | P2 | cloudamqp/lavinmq#1999 | `v2.9.0 -> v2.9.1` | `amqp_client_channel` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-009` | `2.9` | P2 | cloudamqp/lavinmq#2065 | `v2.9.1 -> v2.9.2` | `raft_replication` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-010` | `2.9` | P2 | cloudamqp/lavinmq#2164 | `v2.9.1 -> v2.9.2` | `raft_replication` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-011` | `2.9` | P2 | cloudamqp/lavinmq#2165 | `v2.9.1 -> v2.9.2` | `raft_replication` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-014` | `2.9` | P2 | cloudamqp/lavinmq#2166 | `v2.9.1 -> v2.9.2` | `raft_replication` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-015` | `2.9` | P2 | cloudamqp/lavinmq#2168 | `v2.9.1 -> v2.9.2` | `http_mgmt` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-019` | `2.9` | P2 | cloudamqp/lavinmq#2143 | `v2.9.2 -> v2.9.3` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `http_api_and_metrics_semantics` |
| `FIX-021` | `2.9` | P2 | cloudamqp/lavinmq#2222 | `v2.9.2 -> v2.9.3` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-022` | `2.9` | P2 | cloudamqp/lavinmq#2223 | `v2.9.2 -> v2.9.3` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-024` | `2.9` | P2 | cloudamqp/lavinmq#2152 | `v2.9.2 -> v2.9.3` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-026` | `2.9` | P2 | cloudamqp/lavinmq#2215 | `v2.9.2 -> v2.9.3` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `definitions_atomicity_and_serialization` |
| `FIX-038` | `2.9` | P2 | cloudamqp/lavinmq#2291 | `v2.9.3 -> v2.9.4` | `queue_lifecycle` | `CAUGHT_PARTIAL` | sweep (sweep_raw) / CH001_IGNORED_TRY_SEND | src/lavinmq/amqp/queue/queue.cr:374 | `PERSISTED_NOISE` | — |
| `FIX-039` | `2.9` | P2 | cloudamqp/lavinmq#2277 | `v2.9.3 -> v2.9.4` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-002` | `2.9` | P3 | cloudamqp/lavinmq#2107 | `v2.9.0 -> v2.9.1` | `auth_vhost` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-008` | `2.9` | P3 | cloudamqp/lavinmq#2122 | `v2.9.0 -> v2.9.1` | `amqp_client_channel` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-020` | `2.9` | P3 | cloudamqp/lavinmq#2203 | `v2.9.2 -> v2.9.3` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `http_api_and_metrics_semantics` |
| `FIX-027` | `2.9` | P3 | cloudamqp/lavinmq#2147 | `v2.9.2 -> v2.9.3` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `http_api_and_metrics_semantics` |
| `FIX-028` | `2.9` | P3 | cloudamqp/lavinmq#2138 | `v2.9.2 -> v2.9.3` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-029` | `2.9` | P3 | cloudamqp/lavinmq#2139 | `v2.9.2 -> v2.9.3` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-030` | `2.9` | P3 | cloudamqp/lavinmq#2214 | `v2.9.2 -> v2.9.3` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-031` | `2.9` | P3 | cloudamqp/lavinmq#2225 | `v2.9.2 -> v2.9.3` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-032` | `2.9` | P3 | cloudamqp/lavinmq#2135 | `v2.9.2 -> v2.9.3` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-033` | `2.9` | P3 | cloudamqp/lavinmq#1993 | `v2.9.2 -> v2.9.3` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `dead_lettering_and_delayed_semantics` |
| `FIX-040` | `2.9` | P3 | cloudamqp/lavinmq#2248 | `v2.9.3 -> v2.9.4` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `http_api_and_metrics_semantics` |
| `FIX-041` | `2.9` | P3 | cloudamqp/lavinmq#2278 | `v2.9.3 -> v2.9.4` | `other` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-045` | `2.9` | P3 | cloudamqp/lavinmq#2264 | `v2.9.0 -> v2.10.0` | `federation_shovel` | `TOOL_COMPAT_BLOCKED` | — | — | `BLOCKED` | — |
| `FIX-051` | `2.10` | P0 | cloudamqp/lavinmq#2335 | `v2.10.1 -> v2.10.2` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `raft_consensus_and_replication_invariant` |
| `FIX-053` | `2.10` | P0 | cloudamqp/lavinmq#2500 | `v2.10.2 -> v2.10.3` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `raft_consensus_and_replication_invariant` |
| `FIX-055` | `2.10` | P0 | cloudamqp/lavinmq#2440 | `v2.10.2 -> v2.10.3` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `stdlib_override_crystal_1_22` |
| `FIX-060` | `2.10` | P0 | cloudamqp/lavinmq#2703 | `v2.10.4 -> v2.10.5` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-063` | `2.10` | P0 | cloudamqp/lavinmq#2722 | `v2.10.5 -> v2.10.6` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-064` | `2.10` | P0 | cloudamqp/lavinmq#2721 | `v2.10.5 -> v2.10.6` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-066` | `2.10` | P0 | cloudamqp/lavinmq#2422 | `v2.10.7 -> v2.11.0` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `os_emfile_fault_handling` |
| `FIX-067` | `2.10` | P0 | cloudamqp/lavinmq#2513 | `v2.10.7 -> v2.11.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `resource_fd_fiber_leak` |
| `FIX-068` | `2.10` | P0 | cloudamqp/lavinmq#2542 | `v2.10.7 -> v2.11.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `os_emfile_fault_handling` |
| `FIX-070` | `2.10` | P0 | cloudamqp/lavinmq#2696 | `v2.10.7 -> v2.11.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-071` | `2.10` | P0 | cloudamqp/lavinmq#2403 | `v2.10.7 -> v2.11.0` | `dead_lettering` | `CAUGHT_DIRECT` | sweep_raw / MT002_COLLECTION_RACE | src/lavinmq/amqp/argument/dead_lettering.cr:22:11; src… | `CONFIRMED_DISAPPEARED` | — |
| `FIX-073` | `2.10` | P0 | cloudamqp/lavinmq#2640 | `v2.10.7 -> v2.11.0` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `dead_lettering_and_delayed_semantics` |
| `FIX-074` | `2.10` | P0 | cloudamqp/lavinmq#2511 | `v2.10.6 -> v2.11.0` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `dead_lettering_and_delayed_semantics` |
| `FIX-077` | `2.10` | P0 | cloudamqp/lavinmq#2324 | `v2.10.7 -> v2.11.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `lock_escaped_view_uaf` |
| `FIX-078` | `2.10` | P0 | cloudamqp/lavinmq#2457 | `v2.10.7 -> v2.11.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `os_disk_full_sigbus` |
| `FIX-081` | `2.10` | P0 | cloudamqp/lavinmq#2508 | `v2.10.7 -> v2.11.0` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `FIX-085` | `2.10` | P0 | cloudamqp/lavinmq#2512 | `v2.10.7 -> v2.11.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-086` | `2.10` | P0 | cloudamqp/lavinmq#2516 | `v2.10.6 -> v2.11.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-087` | `2.10` | P0 | cloudamqp/lavinmq#2660 | `v2.10.7 -> v2.11.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-088` | `2.10` | P0 | cloudamqp/lavinmq#2660 | `v2.10.7 -> v2.11.0` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-092` | `2.10` | P0 | cloudamqp/lavinmq#2425 | `v2.10.7 -> v2.11.0` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `amqp_protocol_and_routing_semantics` |
| `FIX-095` | `2.10` | P0 | cloudamqp/lavinmq#2405 | `v2.10.7 -> v2.11.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `lock_escaped_view_uaf` |
| `FIX-109` | `2.10` | P0 | cloudamqp/lavinmq#2517 | `v2.10.7 -> v2.11.0` | `queue_lifecycle` | `CAUGHT_DIRECT` | check:queue_lifecycle / AddChecked (B_internal) | src/lavinmq/amqp/queue/queue.cr:846:10; src/lavinmq/am… | `CONFIRMED_DISAPPEARED` | — |
| `FIX-135` | `2.10` | P0 | cloudamqp/lavinmq#2701 | `v2.10.7 -> v2.11.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-048` | `2.10` | P1 | cloudamqp/lavinmq#2250 | `v2.10.0 -> v2.10.1` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-049` | `2.10` | P1 | cloudamqp/lavinmq#2330 | `v2.10.0 -> v2.10.1` | `definitions` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_authz_and_security_policy` |
| `FIX-056` | `2.10` | P1 | cloudamqp/lavinmq#2440 | `v2.10.2 -> v2.10.3` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `http_api_and_metrics_semantics` |
| `FIX-057` | `2.10` | P1 | cloudamqp/lavinmq#2440 | `v2.10.2 -> v2.10.3` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `stdlib_override_ktls` |
| `FIX-059` | `2.10` | P1 | cloudamqp/lavinmq#2452 | `v2.10.3 -> v2.10.4` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `perf_memory_spike` |
| `FIX-061` | `2.10` | P1 | cloudamqp/lavinmq#2685 | `v2.10.4 -> v2.10.5` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `amqp_protocol_and_routing_semantics` |
| `FIX-062` | `2.10` | P1 | cloudamqp/lavinmq#2399 | `v2.10.4 -> v2.10.5` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `target_filter_exclusion` |
| `FIX-065` | `2.10` | P1 | cloudamqp/lavinmq#2510 | `v2.10.7 -> v2.11.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-069` | `2.10` | P1 | cloudamqp/lavinmq#2509 | `v2.10.7 -> v2.11.0` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-072` | `2.10` | P1 | cloudamqp/lavinmq#2630 | `v2.10.7 -> v2.11.0` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `amqp_protocol_and_routing_semantics` |
| `FIX-075` | `2.10` | P1 | cloudamqp/lavinmq#2397 | `v2.10.7 -> v2.11.0` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-076` | `2.10` | P1 | cloudamqp/lavinmq#2398 | `v2.10.7 -> v2.11.0` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-079` | `2.10` | P1 | cloudamqp/lavinmq#2432 | `v2.10.7 -> v2.11.0` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `stdlib_override_ktls` |
| `FIX-080` | `2.10` | P1 | cloudamqp/lavinmq#2528 | `v2.10.7 -> v2.11.0` | `clustering_other` | `CAUGHT_PARTIAL` | verify_bugs / MT001 (PROVEN_BUG) | src/lavinmq/clustering/client.cr:684 (close) vs src/la… | `PERSISTED_NOISE` | — |
| `FIX-082` | `2.10` | P1 | cloudamqp/lavinmq#2540 | `v2.10.7 -> v2.11.0` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_authz_and_security_policy` |
| `FIX-083` | `2.10` | P1 | cloudamqp/lavinmq#2506 | `v2.10.7 -> v2.11.0` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_authz_and_security_policy` |
| `FIX-091` | `2.10` | P1 | cloudamqp/lavinmq#2425 | `v2.10.7 -> v2.11.0` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_config_or_lifecycle_logic` |
| `FIX-093` | `2.10` | P1 | cloudamqp/lavinmq#2404 | `v2.10.7 -> v2.11.0` | `queue_lifecycle` | `CAUGHT_DIRECT` | sweep_raw; verify_bugs / MT007_UNGUARDED_FIELD_ACCESS; MT001 (PROVEN_BUG); MT007 (NEEDS_TRIAGE) | src/lavinmq/amqp/queue/queue.cr:73:7,77:7,90:7,161:21,… | `CONFIRMED_DISAPPEARED` | — |
| `FIX-094` | `2.10` | P1 | cloudamqp/lavinmq#2402 | `v2.10.7 -> v2.11.0` | `queue_lifecycle` | `CAUGHT_DIRECT` | sweep_raw; verify_bugs / MT002_COLLECTION_RACE; MT002 (PROVEN_BUG) | src/lavinmq/amqp/queue/queue.cr:96:7,100:7,104:7,611:7… | `CONFIRMED_DISAPPEARED` | — |
| `FIX-096` | `2.10` | P1 | cloudamqp/lavinmq#2406 | `v2.10.7 -> v2.11.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `cross_object_lock_aliasing` |
| `FIX-097` | `2.10` | P1 | cloudamqp/lavinmq#2401 | `v2.10.7 -> v2.11.0` | `queue_lifecycle` | `CAUGHT_DIRECT` | sweep_raw; verify_bugs / MT002_COLLECTION_RACE; MT002 (PROVEN_BUG) | src/lavinmq/amqp/queue/queue.cr:610:7,991:26,993:9,101… | `CONFIRMED_DISAPPEARED` | — |
| `FIX-098` | `2.10` | P1 | cloudamqp/lavinmq#2407 | `v2.10.7 -> v2.11.0` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `mt007_helper_alias_propagation` |
| `FIX-100` | `2.10` | P1 | cloudamqp/lavinmq#2586 | `v2.10.7 -> v2.11.0` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `amqp_protocol_and_routing_semantics` |
| `FIX-103` | `2.10` | P1 | cloudamqp/lavinmq#2531 | `v2.10.7 -> v2.11.0` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `interproc_blocking_in_lock` |
| `FIX-115` | `2.10` | P1 | cloudamqp/lavinmq#2536 | `v2.10.7 -> v2.11.0` | `definitions` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `definitions_atomicity_and_serialization` |
| `FIX-120` | `2.10` | P1 | cloudamqp/lavinmq#2423 | `v2.10.7 -> v2.11.0` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_config_or_lifecycle_logic` |
| `FIX-134` | `2.10` | P1 | cloudamqp/lavinmq#2252 | `v2.10.7 -> v2.11.0` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_authz_and_security_policy` |
| `FIX-046` | `2.10` | P2 | cloudamqp/lavinmq#2233 | `v2.10.0 -> v2.10.1` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-047` | `2.10` | P2 | cloudamqp/lavinmq#2233 | `v2.10.0 -> v2.10.1` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-052` | `2.10` | P2 | cloudamqp/lavinmq#2520 | `v2.10.2 -> v2.10.3` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `FIX-054` | `2.10` | P2 | cloudamqp/lavinmq#2497 | `v2.10.2 -> v2.10.3` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-084` | `2.10` | P2 | cloudamqp/lavinmq#2428 | `v2.10.7 -> v2.11.0` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-089` | `2.10` | P2 | cloudamqp/lavinmq#2660 | `v2.10.7 -> v2.11.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `resource_fd_fiber_leak` |
| `FIX-090` | `2.10` | P2 | cloudamqp/lavinmq#2660 | `v2.10.7 -> v2.11.0` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `amqp_protocol_and_routing_semantics` |
| `FIX-099` | `2.10` | P2 | cloudamqp/lavinmq#2400 | `v2.10.7 -> v2.11.0` | `auth_vhost` | `CAUGHT_DIRECT` | verify_bugs / MT001 (PROVEN_BUG) | src/lavinmq/server.cr:325 (flow) vs 32 (flow?); src/la… | `CONFIRMED_DISAPPEARED` | — |
| `FIX-101` | `2.10` | P2 | cloudamqp/lavinmq#2377 | `v2.10.7 -> v2.11.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-102` | `2.10` | P2 | cloudamqp/lavinmq#2377 | `v2.10.7 -> v2.11.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-104` | `2.10` | P2 | cloudamqp/lavinmq#2531 | `v2.10.7 -> v2.11.0` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `FIX-105` | `2.10` | P2 | cloudamqp/lavinmq#2371 | `v2.10.7 -> v2.11.0` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `FIX-106` | `2.10` | P2 | cloudamqp/lavinmq#2555 | `v2.10.7 -> v2.11.0` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `raft_consensus_and_replication_invariant` |
| `FIX-110` | `2.10` | P2 | cloudamqp/lavinmq#2504 | `v2.10.7 -> v2.11.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `swallowed_error_in_rescue` |
| `FIX-111` | `2.10` | P2 | cloudamqp/lavinmq#2515 | `v2.10.7 -> v2.11.0` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `network_timeout_tuning` |
| `FIX-112` | `2.10` | P2 | cloudamqp/lavinmq#2495 | `v2.10.7 -> v2.11.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-113` | `2.10` | P2 | cloudamqp/lavinmq#2495 | `v2.10.7 -> v2.11.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-116` | `2.10` | P2 | cloudamqp/lavinmq#2541 | `v2.10.7 -> v2.11.0` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-117` | `2.10` | P2 | cloudamqp/lavinmq#2672 | `v2.10.7 -> v2.11.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-119` | `2.10` | P2 | cloudamqp/lavinmq#2503 | `v2.10.7 -> v2.11.0` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `dead_lettering_and_delayed_semantics` |
| `FIX-121` | `2.10` | P2 | cloudamqp/lavinmq#2669 | `v2.10.7 -> v2.11.0` | `definitions` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `dead_lettering_and_delayed_semantics` |
| `FIX-122` | `2.10` | P2 | cloudamqp/lavinmq#2384 | `v2.10.7 -> v2.11.0` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `arithmetic_overflow_gap` |
| `FIX-123` | `2.10` | P2 | cloudamqp/lavinmq#2387 | `v2.10.7 -> v2.11.0` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `FIX-124` | `2.10` | P2 | cloudamqp/lavinmq#2380 | `v2.10.7 -> v2.11.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `rv001_incomplete_call_coverage` |
| `FIX-126` | `2.10` | P2 | cloudamqp/lavinmq#2327 | `v2.10.7 -> v2.11.0` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-127` | `2.10` | P2 | cloudamqp/lavinmq#2462 | `v2.10.7 -> v2.11.0` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `unchecked_hash_index` |
| `FIX-136` | `2.10` | P2 | cloudamqp/lavinmq#2600 | `v2.10.7 -> v2.11.0` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `os_network_socket_opt` |
| `FIX-050` | `2.10` | P3 | cloudamqp/lavinmq#2235 | `v2.10.0 -> v2.10.1` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-058` | `2.10` | P3 | cloudamqp/lavinmq#2464 | `v2.10.3 -> v2.10.4` | `other` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-107` | `2.10` | P3 | cloudamqp/lavinmq#2486 | `v2.10.7 -> v2.11.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `os_kernel_behavior` |
| `FIX-108` | `2.10` | P3 | cloudamqp/lavinmq#2494 | `v2.10.7 -> v2.11.0` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `os_network_socket_opt` |
| `FIX-114` | `2.10` | P3 | cloudamqp/lavinmq#2430 | `v2.10.7 -> v2.11.0` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `logging_noise_network` |
| `FIX-118` | `2.10` | P3 | cloudamqp/lavinmq#2668 | `v2.10.7 -> v2.11.0` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `dead_lettering_and_delayed_semantics` |
| `FIX-125` | `2.10` | P3 | cloudamqp/lavinmq#2328 | `v2.10.7 -> v2.11.0` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `http_api_and_metrics_semantics` |
| `FIX-128` | `2.10` | P3 | cloudamqp/lavinmq#2450 | `v2.10.7 -> v2.11.0` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `resource_fd_fiber_leak` |
| `FIX-129` | `2.10` | P3 | cloudamqp/lavinmq#2388 | `v2.10.7 -> v2.11.0` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-130` | `2.10` | P3 | cloudamqp/lavinmq#2539 | `v2.10.7 -> v2.11.0` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-131` | `2.10` | P3 | cloudamqp/lavinmq#2355 | `v2.10.7 -> v2.11.0` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-132` | `2.10` | P3 | cloudamqp/lavinmq#2420 | `v2.10.7 -> v2.11.0` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-133` | `2.10` | P3 | cloudamqp/lavinmq#2255 | `v2.10.7 -> v2.11.0` | `other` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-138` | `2.11` | P0 | cloudamqp/lavinmq#2694 | `v2.11.0 -> v2.11.1` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `rv001_incomplete_call_coverage` |
| `FIX-139` | `2.11` | P0 | cloudamqp/lavinmq#2735 | `v2.11.0 -> v2.11.1` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-142` | `2.11` | P0 | cloudamqp/lavinmq#2690 | `v2.11.0 -> v2.11.1` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_authz_and_security_policy` |
| `FIX-144` | `2.11` | P0 | cloudamqp/lavinmq#2756 | `v2.11.0 -> v2.11.1` | `definitions` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-152` | `2.11` | P0 | cloudamqp/lavinmq#2700 | `v2.11.1 -> v2.11.2` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-153` | `2.11` | P0 | cloudamqp/lavinmq#2695 | `v2.11.1 -> v2.11.2` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-154` | `2.11` | P0 | cloudamqp/lavinmq#2800 | `v2.11.1 -> v2.11.2` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-155` | `2.11` | P0 | cloudamqp/lavinmq#2813 | `v2.11.1 -> v2.11.2` | `definitions` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `definitions_atomicity_and_serialization` |
| `FIX-156` | `2.11` | P0 | cloudamqp/lavinmq#2785 | `v2.11.1 -> v2.11.2` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-157` | `2.11` | P0 | cloudamqp/lavinmq#2552 | `v2.11.1 -> v2.11.2` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `raft_consensus_and_replication_invariant` |
| `FIX-165` | `2.11` | P0 | cloudamqp/lavinmq#2749 | `v2.11.2 -> v2.12.0` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `dynamic_network_etcd_blip` |
| `FIX-166` | `2.11` | P0 | cloudamqp/lavinmq#2726 | `v2.11.2 -> v2.12.0` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `raft_consensus_and_replication_invariant` |
| `FIX-167` | `2.11` | P0 | cloudamqp/lavinmq#2545 | `v2.11.3 -> v2.12.0` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `amqp_protocol_and_routing_semantics` |
| `FIX-170` | `2.11` | P0 | cloudamqp/lavinmq#2556 | `v2.11.3 -> v2.12.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-176` | `2.11` | P0 | cloudamqp/lavinmq#2781 | `v2.11.3 -> v2.12.0` | `queue_lifecycle` | `CAUGHT_DIRECT` | verify-bugs / MT001 | src/lavinmq/amqp/queue/queue.cr:864-865 | `CONFIRMED_DISAPPEARED` | — |
| `FIX-200` | `2.11` | P0 | cloudamqp/lavinmq#2874 | `v2.11.2 -> v2.11.3` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-201` | `2.11` | P0 | cloudamqp/lavinmq#2815 | `v2.11.2 -> v2.11.3` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_authz_and_security_policy` |
| `FIX-140` | `2.11` | P1 | cloudamqp/lavinmq#2744 | `v2.11.0 -> v2.11.1` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `dead_lettering_and_delayed_semantics` |
| `FIX-141` | `2.11` | P1 | cloudamqp/lavinmq#2717 | `v2.11.0 -> v2.11.1` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `amqp_protocol_and_routing_semantics` |
| `FIX-143` | `2.11` | P1 | cloudamqp/lavinmq#2693 | `v2.11.0 -> v2.11.1` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `ch001_while_try_send` |
| `FIX-145` | `2.11` | P1 | cloudamqp/lavinmq#2755 | `v2.11.0 -> v2.11.1` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `perf_algorithmic_complexity` |
| `FIX-158` | `2.11` | P1 | cloudamqp/lavinmq#2797 | `v2.11.1 -> v2.11.2` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `dynamic_network_etcd_timing` |
| `FIX-159` | `2.11` | P1 | cloudamqp/lavinmq#2768 | `v2.11.1 -> v2.11.2` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-160` | `2.11` | P1 | cloudamqp/lavinmq#2634 | `v2.11.1 -> v2.11.2` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `dead_lettering_and_delayed_semantics` |
| `FIX-168` | `2.11` | P1 | cloudamqp/lavinmq#2860 | `v2.11.3 -> v2.12.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-169` | `2.11` | P1 | cloudamqp/lavinmq#2830 | `v2.11.3 -> v2.12.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-171` | `2.11` | P1 | cloudamqp/lavinmq#2557 | `v2.11.3 -> v2.12.0` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-172` | `2.11` | P1 | cloudamqp/lavinmq#2606 | `v2.11.3 -> v2.12.0` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `pow_overflow_gap` |
| `FIX-173` | `2.11` | P1 | cloudamqp/lavinmq#2758 | `v2.11.3 -> v2.12.0` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-174` | `2.11` | P1 | cloudamqp/lavinmq#2742 | `v2.11.3 -> v2.12.0` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `raft_consensus_and_replication_invariant` |
| `FIX-175` | `2.11` | P1 | cloudamqp/lavinmq#2781 | `v2.11.3 -> v2.12.0` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-178` | `2.11` | P1 | cloudamqp/lavinmq#2591 | `v2.11.3 -> v2.12.0` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_config_or_lifecycle_logic` |
| `FIX-179` | `2.11` | P1 | cloudamqp/lavinmq#2594 | `v2.11.3 -> v2.12.0` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_authz_and_security_policy` |
| `FIX-180` | `2.11` | P1 | cloudamqp/lavinmq#2386 | `v2.11.3 -> v2.12.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-181` | `2.11` | P1 | cloudamqp/lavinmq#2386 | `v2.11.3 -> v2.12.0` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-185` | `2.11` | P1 | cloudamqp/lavinmq#2625 | `v2.11.3 -> v2.12.0` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `runtime_gc_policy` |
| `FIX-188` | `2.11` | P1 | cloudamqp/lavinmq#2710 | `v2.11.3 -> v2.12.0` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `FIX-189` | `2.11` | P1 | cloudamqp/lavinmq#2466 | `v2.11.3 -> v2.12.0` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `stdlib_override_ktls` |
| `FIX-197` | `2.11` | P1 | cloudamqp/lavinmq#2699 | `v2.11.3 -> v2.12.0` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `perf_algorithmic_complexity` |
| `FIX-198` | `2.11` | P1 | cloudamqp/lavinmq#2609 | `v2.11.3 -> v2.12.0` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-146` | `2.11` | P2 | cloudamqp/lavinmq#2560 | `v2.11.0 -> v2.11.1` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-147` | `2.11` | P2 | cloudamqp/lavinmq#2636 | `v2.11.0 -> v2.11.1` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `resource_fd_fiber_leak` |
| `FIX-151` | `2.11` | P2 | cloudamqp/lavinmq#2692 | `v2.11.0 -> v2.11.1` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `stdlib_override_buffer_pool` |
| `FIX-161` | `2.11` | P2 | cloudamqp/lavinmq#2802 | `v2.11.1 -> v2.11.2` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `amqp_protocol_and_routing_semantics` |
| `FIX-162` | `2.11` | P2 | cloudamqp/lavinmq#2793 | `v2.11.1 -> v2.11.2` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `stdlib_override_gc_retention` |
| `FIX-163` | `2.11` | P2 | cloudamqp/lavinmq#2442 | `v2.11.1 -> v2.11.2` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `resource_fd_fiber_leak` |
| `FIX-177` | `2.11` | P2 | cloudamqp/lavinmq#2575 | `v2.11.3 -> v2.12.0` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `FIX-183` | `2.11` | P2 | cloudamqp/lavinmq#2458 | `v2.11.3 -> v2.12.0` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_config_or_lifecycle_logic` |
| `FIX-184` | `2.11` | P2 | cloudamqp/lavinmq#2689 | `v2.11.3 -> v2.12.0` | `other` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-186` | `2.11` | P2 | cloudamqp/lavinmq#2558 | `v2.11.3 -> v2.12.0` | `mqtt` | `CAUGHT_PARTIAL` | verify-bugs / MT001 | src/lavinmq/mqtt/session.cr:122-123 | `CONFIRMED_DISAPPEARED` | — |
| `FIX-187` | `2.11` | P2 | cloudamqp/lavinmq#2642 | `v2.11.3 -> v2.12.0` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-190` | `2.11` | P2 | cloudamqp/lavinmq#2615 | `v2.11.3 -> v2.12.0` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `domain_config_or_lifecycle_logic` |
| `FIX-137` | `2.11` | P3 | cloudamqp/lavinmq#2698 | `v2.11.0 -> v2.11.1` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `logging_formatting` |
| `FIX-148` | `2.11` | P3 | cloudamqp/lavinmq#2574 | `v2.11.0 -> v2.11.1` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-149` | `2.11` | P3 | cloudamqp/lavinmq#2572 | `v2.11.0 -> v2.11.1` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-150` | `2.11` | P3 | cloudamqp/lavinmq#2573 | `v2.11.0 -> v2.11.1` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-164` | `2.11` | P3 | cloudamqp/lavinmq#2803 | `v2.11.1 -> v2.11.2` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `http_api_and_metrics_semantics` |
| `FIX-182` | `2.11` | P3 | cloudamqp/lavinmq#2386 | `v2.11.3 -> v2.12.0` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `json_as_i_overflow` |
| `FIX-191` | `2.11` | P3 | cloudamqp/lavinmq#2616 | `v2.11.3 -> v2.12.0` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `http_api_and_metrics_semantics` |
| `FIX-192` | `2.11` | P3 | cloudamqp/lavinmq#2596 | `v2.11.3 -> v2.12.0` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `http_api_and_metrics_semantics` |
| `FIX-193` | `2.11` | P3 | cloudamqp/lavinmq#2621 | `v2.11.3 -> v2.12.0` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `http_api_and_metrics_semantics` |
| `FIX-194` | `2.11` | P3 | cloudamqp/lavinmq#2788 | `v2.11.3 -> v2.12.0` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-195` | `2.11` | P3 | cloudamqp/lavinmq#2782 | `v2.11.3 -> v2.12.0` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-196` | `2.11` | P3 | cloudamqp/lavinmq#2580 | `v2.11.3 -> v2.12.0` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `cli_perf_tool` |
| `FIX-199` | `2.11` | P3 | cloudamqp/lavinmq#2740 | `v2.11.3 -> v2.12.0` | `other` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-202` | `2.12` | P0 | cloudamqp/lavinmq#2870 | `v2.12.0 -> v2.12.1` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-204` | `2.12` | P0 | cloudamqp/lavinmq#2825 | `v2.12.0 -> v2.12.1` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `http_api_and_metrics_semantics` |
| `FIX-206` | `2.12` | P0 | cloudamqp/lavinmq#2928 | `v2.12.1 -> v2.13.0-beta.1` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `raft_consensus_and_replication_invariant` |
| `FIX-207` | `2.12` | P0 | cloudamqp/lavinmq#2929 | `v2.12.1 -> v2.13.0-beta.1` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `raft_consensus_and_replication_invariant` |
| `FIX-208` | `2.12` | P0 | cloudamqp/lavinmq#2918 | `v2.12.1 -> v2.13.0-beta.1` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `perf_redos_backtracking` |
| `FIX-211` | `2.12` | P0 | cloudamqp/lavinmq#2900 | `v2.12.1 -> v2.13.0-beta.1` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `secret_logging_taint` |
| `FIX-203` | `2.12` | P1 | cloudamqp/lavinmq#2891 | `v2.12.0 -> v2.12.1` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `FIX-205` | `2.12` | P1 | cloudamqp/lavinmq#2888 | `v2.12.0 -> v2.12.1` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `interproc_blocking_in_lock` |
| `FIX-209` | `2.12` | P1 | cloudamqp/lavinmq#2923 | `v2.12.1 -> v2.13.0-beta.1` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `perf_exception_loop` |
| `FIX-210` | `2.12` | P1 | cloudamqp/lavinmq#2953 | `v2.12.1 -> v2.13.0-beta.1` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `external_crypto_fips_compliance` |
| `FIX-212` | `2.12` | P1 | cloudamqp/lavinmq#2928 | `v2.12.1 -> v2.13.0-beta.1` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `raft_consensus_and_replication_invariant` |
| `FIX-213` | `2.12` | P1 | cloudamqp/lavinmq#2715 | `v2.12.1 -> v2.13.0-beta.1` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **A**: `toctou_across_yield` |
| `FIX-216` | `2.12` | P1 | cloudamqp/lavinmq#2956 | `v2.12.1 -> v2.13.0-beta.1` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `runtime_gc_retention` |
| `FIX-220` | `2.12` | P1 | cloudamqp/lavinmq#2822 | `v2.12.1 -> v2.13.0-beta.1` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `amqp_protocol_and_routing_semantics` |
| `FIX-214` | `2.12` | P2 | cloudamqp/lavinmq#2879 | `v2.12.1 -> v2.13.0-beta.1` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-215` | `2.12` | P2 | cloudamqp/lavinmq#2880 | `v2.12.1 -> v2.13.0-beta.1` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-221` | `2.12` | P2 | cloudamqp/lavinmq#2236 | `v2.12.1 -> v2.13.0-beta.1` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `mqtt_protocol_state_machine` |
| `FIX-217` | `2.12` | P3 | cloudamqp/lavinmq#2841 | `v2.12.1 -> v2.13.0-beta.1` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **C**: `logging_severity` |
| `FIX-218` | `2.12` | P3 | cloudamqp/lavinmq#2908 | `v2.12.1 -> v2.13.0-beta.1` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-219` | `2.12` | P3 | cloudamqp/lavinmq#2890 | `v2.12.1 -> v2.13.0-beta.1` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE` | — |
| `FIX-222` | `2.12` | P3 | cloudamqp/lavinmq#2919 | `v2.12.1 -> v2.13.0-beta.1` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `storage_crash_recovery_and_durability` |
| `FIX-224` | `2.13-main` | P0 | cloudamqp/lavinmq#2913 | `v2.13.0-beta.1 -> main` | `amqp_client_channel` | `CAUGHT_PARTIAL` | sweep_stmt+verify-bugs / MT001 | src/lavinmq/amqp/client.cr:307 (beta) -> :269 (main) | `PERSISTED_NOISE` | — |
| `FIX-223` | `2.13-main` | P1 | cloudamqp/lavinmq#2546 | `v2.13.0-beta.1 -> main` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `queue_lifecycle_and_policy_semantics` |
| `FIX-225` | `2.13-main` | P1 | cloudamqp/lavinmq#2894 | `v2.13.0-beta.1 -> main` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_NOT_CAUGHT` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `OPEN-018` | `open` | P0 | cloudamqp/lavinmq#2493 | `main -> open` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `raft_consensus_and_replication_invariant` |
| `OPEN-027` | `open` | P0 | cloudamqp/lavinmq#2665 | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `storage_crash_recovery_and_durability` |
| `OPEN-050` | `open` | P0 | cloudamqp/lavinmq#2896 | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `dead_lettering_and_delayed_semantics` |
| `OPEN-052` | `open` | P0 | cloudamqp/lavinmq#2898 | `main -> open` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `secret_logging_taint` |
| `OPEN-061` | `open` | P0 | cloudamqp/lavinmq#2967 | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `storage_crash_recovery_and_durability` |
| `OPEN-062` | `open` | P0 | cloudamqp/lavinmq#2967 | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `storage_crash_recovery_and_durability` |
| `OPEN-063` | `open` | P0 | cloudamqp/lavinmq#2969 | `main -> open` | `queue_lifecycle` | `CAUGHT_DIRECT` | sweep_raw / CH001_IGNORED_TRY_SEND+RV001_IGNORED_FAILURE_BOOL | src/lavinmq/amqp/client.cr:880,953 (propagating queue.… | `NOT_APPLICABLE_OPEN` | — |
| `OPEN-003` | `open` | P1 | cloudamqp/lavinmq#1738 | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `security_taint_ssrf` |
| `OPEN-012` | `open` | P1 | cloudamqp/lavinmq#2151 | `main -> open` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **C**: `os_disk_stall_d_state` |
| `OPEN-014` | `open` | P1 | cloudamqp/lavinmq#2300 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-023` | `open` | P1 | cloudamqp/lavinmq#2643 | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `storage_crash_recovery_and_durability` |
| `OPEN-024` | `open` | P1 | cloudamqp/lavinmq#2647 | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `storage_crash_recovery_and_durability` |
| `OPEN-025` | `open` | P1 | cloudamqp/lavinmq#2649 | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `storage_crash_recovery_and_durability` |
| `OPEN-026` | `open` | P1 | cloudamqp/lavinmq#2653 | `main -> open` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `raft_consensus_and_replication_invariant` |
| `OPEN-030` | `open` | P1 | cloudamqp/lavinmq#2736 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **C**: `os_network_socket_opt` |
| `OPEN-031` | `open` | P1 | cloudamqp/lavinmq#2750 | `main -> open` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **C**: `dynamic_network_etcd_stall` |
| `OPEN-034` | `open` | P1 | cloudamqp/lavinmq#2795 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-035` | `open` | P1 | cloudamqp/lavinmq#2801 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-036` | `open` | P1 | cloudamqp/lavinmq#2807 | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `raft_consensus_and_replication_invariant` |
| `OPEN-038` | `open` | P1 | cloudamqp/lavinmq#2812 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-041` | `open` | P1 | cloudamqp/lavinmq#2817 | `main -> open` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **C**: `dynamic_network_etcd_retry` |
| `OPEN-043` | `open` | P1 | cloudamqp/lavinmq#2831 | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `storage_crash_recovery_and_durability` |
| `OPEN-045` | `open` | P1 | cloudamqp/lavinmq#2854 | `main -> open` | `definitions` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `definitions_atomicity_and_serialization` |
| `OPEN-051` | `open` | P1 | cloudamqp/lavinmq#2897 | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `http_api_and_metrics_semantics` |
| `OPEN-060` | `open` | P1 | cloudamqp/lavinmq#2937 | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **C**: `perf_yield_frequency` |
| `OPEN-004` | `open` | P2 | cloudamqp/lavinmq#1781 | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `narrowing_cast_silent_rescue` |
| `OPEN-007` | `open` | P2 | cloudamqp/lavinmq#1911 | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `queue_lifecycle_and_policy_semantics` |
| `OPEN-008` | `open` | P2 | cloudamqp/lavinmq#2085 | `main -> open` | `queue_lifecycle` | `CAUGHT_PARTIAL` | sweep_raw / MT007_UNGUARDED_FIELD_ACCESS | src/lavinmq/amqp/queue/queue.cr:473,852 | `NOT_APPLICABLE_OPEN` | — |
| `OPEN-009` | `open` | P2 | cloudamqp/lavinmq#2086 | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `toctou_lock_release` |
| `OPEN-011` | `open` | P2 | cloudamqp/lavinmq#2141 | `main -> open` | `auth_vhost` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT002 | src/lavinmq/vhost_store.cr:47,55,75,95,101,120,131,139… | `NOT_APPLICABLE_OPEN` | — |
| `OPEN-015` | `open` | P2 | cloudamqp/lavinmq#2301 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-017` | `open` | P2 | cloudamqp/lavinmq#2310 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-019` | `open` | P2 | cloudamqp/lavinmq#2533 | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `OPEN-020` | `open` | P2 | cloudamqp/lavinmq#2537 | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **C**: `perf_algorithmic_complexity` |
| `OPEN-021` | `open` | P2 | cloudamqp/lavinmq#2543 | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `OPEN-022` | `open` | P2 | cloudamqp/lavinmq#2592 | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `domain_authz_and_security_policy` |
| `OPEN-028` | `open` | P2 | cloudamqp/lavinmq#2719 | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `OPEN-029` | `open` | P2 | cloudamqp/lavinmq#2732 | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `dead_lettering_and_delayed_semantics` |
| `OPEN-033` | `open` | P2 | cloudamqp/lavinmq#2790 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-037` | `open` | P2 | cloudamqp/lavinmq#2808 | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `OPEN-039` | `open` | P2 | cloudamqp/lavinmq#2814 | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `http_api_and_metrics_semantics` |
| `OPEN-040` | `open` | P2 | cloudamqp/lavinmq#2816 | `main -> open` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `OPEN-042` | `open` | P2 | cloudamqp/lavinmq#2819 | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **C**: `timer_jitter_runtime` |
| `OPEN-044` | `open` | P2 | cloudamqp/lavinmq#2853 | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `http_api_and_metrics_semantics` |
| `OPEN-046` | `open` | P2 | cloudamqp/lavinmq#2855 | `main -> open` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `mqtt_protocol_state_machine` |
| `OPEN-048` | `open` | P2 | cloudamqp/lavinmq#2865 | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `queue_lifecycle_and_policy_semantics` |
| `OPEN-049` | `open` | P2 | cloudamqp/lavinmq#2866 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-053` | `open` | P2 | cloudamqp/lavinmq#2911 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-054` | `open` | P2 | cloudamqp/lavinmq#2920 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-055` | `open` | P2 | cloudamqp/lavinmq#2930 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-056` | `open` | P2 | cloudamqp/lavinmq#2931 | `main -> open` | `amqp_client_channel` | `CAUGHT_PARTIAL` | sweep_raw / MT007_UNGUARDED_FIELD_ACCESS | src/lavinmq/amqp/channel.cr:901,927 | `NOT_APPLICABLE_OPEN` | — |
| `OPEN-057` | `open` | P2 | cloudamqp/lavinmq#2932 | `main -> open` | `amqp_client_channel` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt / MT007_UNGUARDED_FIELD_ACCESS | src/lavinmq/amqp/channel.cr:62,110 | `NOT_APPLICABLE_OPEN` | — |
| `OPEN-058` | `open` | P2 | cloudamqp/lavinmq#2933 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `interproc_blocking_in_lock` |
| `OPEN-001` | `open` | P3 | cloudamqp/lavinmq#405 | `main -> open` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE_OPEN` | — |
| `OPEN-002` | `open` | P3 | cloudamqp/lavinmq#889 | `main -> open` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE_OPEN` | — |
| `OPEN-005` | `open` | P3 | cloudamqp/lavinmq#1788 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-006` | `open` | P3 | cloudamqp/lavinmq#1908 | `main -> open` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE_OPEN` | — |
| `OPEN-010` | `open` | P3 | cloudamqp/lavinmq#2137 | `main -> open` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE_OPEN` | — |
| `OPEN-013` | `open` | P3 | cloudamqp/lavinmq#2269 | `main -> open` | `http_mgmt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE_OPEN` | — |
| `OPEN-016` | `open` | P3 | cloudamqp/lavinmq#2302 | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `OPEN-032` | `open` | P3 | cloudamqp/lavinmq#2775 | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `http_api_and_metrics_semantics` |
| `OPEN-047` | `open` | P3 | cloudamqp/lavinmq#2857 | `main -> open` | `other` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE_OPEN` | — |
| `OPEN-059` | `open` | P3 | cloudamqp/lavinmq#2934 | `main -> open` | `definitions` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `definitions_atomicity_and_serialization` |
| `MAN-014` | `manual` | P0 | lukas8219/lavinmq#14 | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `storage_crash_recovery_and_durability` |
| `MAN-001` | `manual` | P1 | lukas8219/lavinmq#2 (bug01) | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `queue_lifecycle_and_policy_semantics` |
| `MAN-004` | `manual` | P1 | lukas8219/lavinmq#2 (bug06) | `main -> open` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `raft_consensus_and_replication_invariant` |
| `MAN-005` | `manual` | P1 | lukas8219/lavinmq#2 (bug07) | `main -> open` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `raft_consensus_and_replication_invariant` |
| `MAN-019` | `manual` | P1 | lukas8219/lavinmq#10 | `main -> open` | `raft_replication` | `CAUGHT_PARTIAL` | check / VCGen:A_external:AddChecked | src/lavinmq/clustering/raft/core.cr:607,614 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-020` | `manual` | P1 | lukas8219/lavinmq#11 | `main -> open` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `raft_consensus_and_replication_invariant` |
| `MAN-021` | `manual` | P1 | lukas8219/lavinmq#12 | `main -> open` | `raft_replication` | `CAUGHT_PARTIAL` | check / VCGen:A_external:AddChecked | src/lavinmq/clustering/raft/core.cr:559 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-022` | `manual` | P1 | lukas8219/lavinmq#15 | `main -> open` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_stdlib_raise` |
| `MAN-030` | `manual` | P1 | lukas8219/lavinmq#4 | `main -> open` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_hash_index` |
| `MAN-031` | `manual` | P1 | lukas8219/lavinmq#5 | `main -> open` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `arithmetic_overflow_gap` |
| `MAN-032` | `manual` | P1 | lukas8219/lavinmq#6 | `main -> open` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `dead_lettering_and_delayed_semantics` |
| `MAN-033` | `manual` | P1 | lukas8219/lavinmq#7 | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_empty_collection` |
| `MAN-034` | `manual` | P1 | lukas8219/lavinmq#8 | `main -> open` | `dead_lettering` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_empty_collection` |
| `MAN-042` | `manual` | P1 | lukas8219/lavinmq#16 (CA-ST-01) | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unsafe_ptr_slice_bounds` |
| `MAN-064` | `manual` | P1 | lukas8219/lavinmq#16 (FED-ST-01) | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `MAN-069` | `manual` | P1 | lukas8219/lavinmq#16 (H1) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `domain_authz_and_security_policy` |
| `MAN-070` | `manual` | P1 | lukas8219/lavinmq#16 (H2) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `domain_authz_and_security_policy` |
| `MAN-071` | `manual` | P1 | lukas8219/lavinmq#16 (H3) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `domain_authz_and_security_policy` |
| `MAN-097` | `manual` | P1 | lukas8219/lavinmq#16 (SHV-ST-01) | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `domain_authz_and_security_policy` |
| `MAN-003` | `manual` | P2 | lukas8219/lavinmq#2 (bug05) | `main -> open` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `raft_consensus_and_replication_invariant` |
| `MAN-006` | `manual` | P2 | lukas8219/lavinmq#2 (bug08) | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `state_flag_lifecycle_race` |
| `MAN-008` | `manual` | P2 | lukas8219/lavinmq#2 (bug10) | `main -> open` | `storage` | `CAUGHT_PARTIAL` | sweep_stmt+verify-bugs / MT001 | src/lavinmq/mfile.cr:229,298 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-009` | `manual` | P2 | lukas8219/lavinmq#2 (bug11) | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `MAN-010` | `manual` | P2 | lukas8219/lavinmq#2 (bug12) | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `MAN-011` | `manual` | P2 | lukas8219/lavinmq#2 (bug13) | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `split_lock_toctou_and_scalar_race` |
| `MAN-012` | `manual` | P2 | lukas8219/lavinmq#2 (bug14) | `main -> open` | `queue_lifecycle` | `CAUGHT_PARTIAL` | bug-hunt / BUG003 | src/lavinmq/deduplication.cr:69 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-013` | `manual` | P2 | lukas8219/lavinmq#2 (bug16) | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `mt004_ffi_duplex_wrapper` |
| `MAN-015` | `manual` | P2 | lukas8219/lavinmq#13 | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `storage_crash_recovery_and_durability` |
| `MAN-016` | `manual` | P2 | lukas8219/lavinmq#16 (CS3) | `main -> open` | `storage` | `CAUGHT_PARTIAL` | check / VCGen:A_external/B_internal | src/lavinmq/mfile.cr:295,304,313,324,331,354,356,367,3… | `NOT_APPLICABLE_OPEN` | — |
| `MAN-017` | `manual` | P2 | lukas8219/lavinmq#16 (CS4) | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `storage_crash_recovery_and_durability` |
| `MAN-023` | `manual` | P2 | lukas8219/lavinmq#16 (CS1) | `main -> open` | `raft_replication` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT002 | src/lavinmq/clustering/replication/client.cr:278,292,6… | `NOT_APPLICABLE_OPEN` | — |
| `MAN-024` | `manual` | P2 | lukas8219/lavinmq#16 (CS2) | `main -> open` | `raft_replication` | `CAUGHT_PARTIAL` | sweep_raw+sweep_stmt+verify-bugs / MT001+MT002 | src/lavinmq/clustering/replication/client.cr:178,289,2… | `NOT_APPLICABLE_OPEN` | — |
| `MAN-035` | `manual` | P2 | lukas8219/lavinmq#16 (AMQP-MT-01) | `main -> open` | `amqp_client_channel` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT002 | src/lavinmq/amqp/client.cr:45,49,53,57,110,293,471,478… | `NOT_APPLICABLE_OPEN` | — |
| `MAN-036` | `manual` | P2 | lukas8219/lavinmq#16 (AMQP-MT-02) | `main -> open` | `amqp_client_channel` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT001 | src/lavinmq/amqp/client.cr:38,269,306 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-037` | `manual` | P2 | lukas8219/lavinmq#16 (AMQP-MT-04) | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `mt_multi_field_atomicity` |
| `MAN-038` | `manual` | P2 | lukas8219/lavinmq#16 (AMQP-ST-01) | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `MAN-039` | `manual` | P2 | lukas8219/lavinmq#16 (AMQP-ST-02) | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `amqp_protocol_and_routing_semantics` |
| `MAN-040` | `manual` | P2 | lukas8219/lavinmq#16 (AMQP-ST-03) | `main -> open` | `queue_lifecycle` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `json_as_i_overflow` |
| `MAN-043` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-01) | `main -> open` | `auth_vhost` | `CAUGHT_DIRECT` | sweep_raw / MT002_COLLECTION_RACE | src/lavinmq/auth/user_store.cr:24,28,32,36,40,44,63,84… | `NOT_APPLICABLE_OPEN` | — |
| `MAN-044` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-02) | `main -> open` | `auth_vhost` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT001+MT002 | src/lavinmq/auth/user.cr:112,115,133,147; user_store.c… | `NOT_APPLICABLE_OPEN` | — |
| `MAN-045` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-03) | `main -> open` | `auth_vhost` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT002 | src/lavinmq/auth/permission_cache.cr:9 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-046` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-10) | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `mt_escape_coverage_gap` |
| `MAN-047` | `manual` | P2 | lukas8219/lavinmq#16 (CA-ST-02) | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `domain_config_or_lifecycle_logic` |
| `MAN-048` | `manual` | P2 | lukas8219/lavinmq#16 (CA-ST-03) | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_stdlib_raise` |
| `MAN-049` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-11) | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `mt_escape_coverage_gap` |
| `MAN-050` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-12) | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `mt_escape_coverage_gap` |
| `MAN-051` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-13) | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `mt_escape_coverage_gap` |
| `MAN-055` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-04) | `main -> open` | `definitions` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT001+MT002 | src/lavinmq/definitions_store.cr:61-81,101,131,329 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-056` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-06) | `main -> open` | `amqp_client_channel` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT002 | src/lavinmq/direct_reply_consumer_store.cr:10,14,18,22 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-057` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-07) | `main -> open` | `other` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT002 | src/lavinmq/sni_config.cr:141,143,150,157,159,166 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-058` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-08) | `main -> open` | `http_mgmt` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT001+MT002 | src/lavinmq/server.cr:162-205,222-230,294-309 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-059` | `manual` | P2 | lukas8219/lavinmq#16 (CA-MT-09) | `main -> open` | `auth_vhost` | `CAUGHT_PARTIAL` | sweep_raw+sweep_stmt+verify-bugs / MT001 | src/lavinmq/vhost.cr:88,89,323,333,344,345 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-060` | `manual` | P2 | lukas8219/lavinmq#16 (C1) | `main -> open` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `mul_overflow_and_slice_gap` |
| `MAN-062` | `manual` | P2 | lukas8219/lavinmq#16 (FED-MT-01) | `main -> open` | `federation_shovel` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT002 | src/lavinmq/federation/upstream.cr:55,56,73-97 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-063` | `manual` | P2 | lukas8219/lavinmq#16 (FED-MT-02) | `main -> open` | `federation_shovel` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT001+MT002 | src/lavinmq/federation/upstream_store.cr:41,69,87,88,1… | `NOT_APPLICABLE_OPEN` | — |
| `MAN-065` | `manual` | P2 | lukas8219/lavinmq#16 (FED-ST-02) | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `MAN-066` | `manual` | P2 | lukas8219/lavinmq#16 (FED-MT-03) | `main -> open` | `federation_shovel` | `CAUGHT_PARTIAL` | sweep_stmt+verify-bugs / MT001 | src/lavinmq/federation/link.cr:358,273,494,522 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-072` | `manual` | P2 | lukas8219/lavinmq#16 (H4) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `security_taint_path_traversal` |
| `MAN-073` | `manual` | P2 | lukas8219/lavinmq#16 (H5) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unbounded_alloc_or_neg_int` |
| `MAN-074` | `manual` | P2 | lukas8219/lavinmq#16 (H6) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `div_by_zero_and_overflow_gap` |
| `MAN-075` | `manual` | P2 | lukas8219/lavinmq#16 (H7) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `security_taint_injection` |
| `MAN-076` | `manual` | P2 | lukas8219/lavinmq#16 (H8) | `main -> open` | `http_mgmt` | `CAUGHT_DIRECT` | bug-hunt+check / BUG003+VCGen:B_internal:IntCastChecked | src/lavinmq/http/controller/parameters.cr:183,237 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-077` | `manual` | P2 | lukas8219/lavinmq#16 (H9) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_hash_index` |
| `MAN-078` | `manual` | P2 | lukas8219/lavinmq#16 (H10) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_stdlib_raise` |
| `MAN-079` | `manual` | P2 | lukas8219/lavinmq#16 (H11) | `main -> open` | `http_mgmt` | `CAUGHT_DIRECT` | bug-hunt / BUG003 | src/lavinmq/http/controller/consumers.cr:35 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-080` | `manual` | P2 | lukas8219/lavinmq#16 (H15) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `json_as_i_overflow` |
| `MAN-090` | `manual` | P2 | lukas8219/lavinmq#9 | `main -> open` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `mqtt_protocol_state_machine` |
| `MAN-091` | `manual` | P2 | lukas8219/lavinmq#16 (MQ-MT-01) | `main -> open` | `mqtt` | `CAUGHT_PARTIAL` | sweep_raw+sweep_stmt+verify-bugs / MT001 | src/lavinmq/mqtt/session.cr:43,44,735,740,955 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-092` | `manual` | P2 | lukas8219/lavinmq#16 (MQ-MT-02) | `main -> open` | `mqtt` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT001 | src/lavinmq/mqtt/session.cr:59,426,522 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-096` | `manual` | P2 | lukas8219/lavinmq#16 (SHV-MT-01) | `main -> open` | `federation_shovel` | `CAUGHT_DIRECT` | sweep_raw+sweep_stmt+verify-bugs / MT002 | src/lavinmq/shovel/store.cr:20-44,150,158 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-098` | `manual` | P2 | lukas8219/lavinmq#16 (SHV-ST-02) | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `MAN-002` | `manual` | P3 | lukas8219/lavinmq#2 (bug04) | `main -> open` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `raft_consensus_and_replication_invariant` |
| `MAN-007` | `manual` | P3 | lukas8219/lavinmq#2 (bug09) | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `storage_crash_recovery_and_durability` |
| `MAN-018` | `manual` | P3 | lukas8219/lavinmq#16 (CS5) | `main -> open` | `storage` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_stdlib_raise` |
| `MAN-025` | `manual` | P3 | lukas8219/lavinmq#16 (CS6) | `main -> open` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `div_by_zero_and_overflow_gap` |
| `MAN-026` | `manual` | P3 | lukas8219/lavinmq#16 (CS7) | `main -> open` | `raft_replication` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `raft_consensus_and_replication_invariant` |
| `MAN-028` | `manual` | P3 | lukas8219/lavinmq#16 (CS8) | `main -> open` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_stdlib_raise` |
| `MAN-041` | `manual` | P3 | lukas8219/lavinmq#16 (AMQP-D1) | `main -> open` | `amqp_client_channel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `arithmetic_overflow_gap` |
| `MAN-052` | `manual` | P3 | lukas8219/lavinmq#16 (CA-ST-04) | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_stdlib_raise` |
| `MAN-053` | `manual` | P3 | lukas8219/lavinmq#16 (CA-D1) | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_stdlib_raise` |
| `MAN-061` | `manual` | P3 | lukas8219/lavinmq#16 (D2) | `main -> open` | `other` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `domain_config_or_lifecycle_logic` |
| `MAN-067` | `manual` | P3 | lukas8219/lavinmq#16 (FED-ST-03) | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `MAN-068` | `manual` | P3 | lukas8219/lavinmq#16 (FED-D1) | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `federation_shovel_and_clustering_lifecycle` |
| `MAN-081` | `manual` | P3 | lukas8219/lavinmq#16 (H12) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `resource_fd_fiber_leak` |
| `MAN-082` | `manual` | P3 | lukas8219/lavinmq#16 (H13) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `json_as_i_overflow` |
| `MAN-083` | `manual` | P3 | lukas8219/lavinmq#16 (H14) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_hash_index` |
| `MAN-084` | `manual` | P3 | lukas8219/lavinmq#16 (C3) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_hash_index` |
| `MAN-085` | `manual` | P3 | lukas8219/lavinmq#16 (E1) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `unchecked_exception_ordering` |
| `MAN-086` | `manual` | P3 | lukas8219/lavinmq#16 (D0) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `domain_authz_and_security_policy` |
| `MAN-087` | `manual` | P3 | lukas8219/lavinmq#16 (D1) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **B**: `domain_authz_and_security_policy` |
| `MAN-088` | `manual` | P3 | lukas8219/lavinmq#16 (D3) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `security_taint_open_redirect` |
| `MAN-093` | `manual` | P3 | lukas8219/lavinmq#16 (MQ-MT-03) | `main -> open` | `mqtt` | `CAUGHT_DIRECT` | sweep_stmt+verify-bugs / MT001 | src/lavinmq/mqtt/session.cr:140,142,143 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-094` | `manual` | P3 | lukas8219/lavinmq#16 (MQ-ST-01) | `main -> open` | `mqtt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `resource_fd_fiber_leak` |
| `MAN-095` | `manual` | P3 | lukas8219/lavinmq#16 (MQ-SHARD-01) | `main -> open` | `mqtt` | `OUT_OF_SCOPE` | — | — | `NOT_APPLICABLE_OPEN` | — |
| `MAN-099` | `manual` | P3 | lukas8219/lavinmq#16 (SHV-D1) | `main -> open` | `federation_shovel` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `interproc_blocking_in_lock` |
| `MAN-027` | `manual` | P4 | lukas8219/lavinmq#16 (CS9) | `main -> open` | `raft_replication` | `CAUGHT_PARTIAL` | check / VCGen:A_external:AddChecked | src/lavinmq/clustering/raft/core.cr:531 | `NOT_APPLICABLE_OPEN` | — |
| `MAN-029` | `manual` | P4 | lukas8219/lavinmq#16 (CS9-etcd) | `main -> open` | `clustering_other` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **C**: `theoretical_rand_edge` |
| `MAN-054` | `manual` | P4 | lukas8219/lavinmq#16 (CA-D2) | `main -> open` | `auth_vhost` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **A**: `escaped_mutable_collection_ref` |
| `MAN-089` | `manual` | P4 | lukas8219/lavinmq#16 (D4) | `main -> open` | `http_mgmt` | `MISSED` | — | — | `NOT_APPLICABLE_OPEN` | **C**: `cosmetic_dead_code` |

---

## 3. Blind-Spot Taxonomy & `crystal-verifier` Generalist Improvement Roadmap

Full analysis: [blind_spot_taxonomy.md](./blind_spot_taxonomy.md).

| Category | All `MISSED` (`n=297`) | Share | `P0–P2` (`n=246`) | Fixed | Open | Manual |
|---|---:|---:|---:|---:|---:|---:|
| **A — Generalist Static / MT / VCGen Gap** | **67** | 22.6% | 50 | 23 | 5 | 39 |
| **B — Spec-Dependent Domain Invariant** | **191** | 64.3% | 165 | 121 | 40 | 30 |
| **C — Outside Static / Formal Scope** | **39** | 13.1% | 31 | 30 | 7 | 2 |

**Wave 3b (`tool-improver`) Threshold: MET.** Top strictly generalist, zero-domain-hardcoding improvements proposed (details & `src/` line refs in [blind_spot_taxonomy.md](./blind_spot_taxonomy.md)):
1. `BUG004` inter-procedural blocking/I/O under locks (`src/analysis/bug_hunter.cr`) -> targets `FIX-205` (P1), `OPEN-058` (P2), `FIX-103` (P1).
2. `CH001` unbuffered `try_send?` in `while` loop conditions (`src/analysis/unused_result_analyzer.cr`) -> targets `FIX-143` (P1).
3. `MT005` pure/read-only call filter & reentrancy-depth fix (`src/analysis/monitor_analyzer.cr`) -> eliminates `316` noisy hits on `main` (`20/20 = 100%` FP).
4. `PureFunctionEmitter` Lean keyword escaping (`"from"`) (`src/backend/pure_function_emitter.cr`) -> unblocks `AutoPure.lean` on `main` `FULL` & `raft_replication`.
5. `VB REFUTED_SAFE` parallel soundness guard (`src/verification/interleaving_simulator.cr`) -> eliminates `3/3 = 100%` unsound refutations on `main`.
6. *(Optional)* `BUG003` FP guards + `**` / `as_i?` overflow (`src/analysis/bug_hunter.cr`) -> targets `FIX-172` (P1), `MAN-082` (P3), cuts ~75–80% FP.

### Wave 3b Before → After Lift (`1e21a04c` → `c2a44c3a`, branch `improve-generalist-static-rules`)

Full details, gate outputs, and rule-by-rule FP audits: [before_after_lift.md](./before_after_lift.md).

| Rule / Metric | Before (`1e21a04c`) | After (`c2a44c3a`) | Delta |
|---|---|---|---|
| `FIX-143` (`v2.11.0 -> v2.11.1`, `CH001`) | `MISSED` | **`CAUGHT_DIRECT`** (`queue.cr:1431`) | `CONFIRMED_DISAPPEARED` (`0` in `v2.11.1`) |
| `FIX-172` (`v2.11.3 -> v2.12.0`, `BUG003 **`) | `MISSED` | **`CAUGHT_DIRECT`** (`runner.cr:234`) | `CONFIRMED_DISAPPEARED` (`0` in `v2.12.0`) |
| `FIX-182` (`v2.11.3 -> v2.12.0`, `BUG003 as_i`) | `MISSED` | **`CAUGHT_DIRECT`** (`queues.cr:200`) | `CONFIRMED_DISAPPEARED` (`0` in `v2.12.0`) |
| `MAN-080` / `MAN-082` (`main`, `BUG003 as_i?`) | `MISSED` / `MISSED` | **`CAUGHT_DIRECT`** / **`CAUGHT_DIRECT`** | `+2` direct (`channels.cr:45` FP also removed) |
| `FIX-205` (`v2.12.0 -> v2.12.1`, `BUG004`) | `MISSED` | **`CAUGHT_PARTIAL`** (`runner.cr:282`) | `PERSISTED_NOISE` (`File.write` stayed in lock at `:289`) |
| `FIX-103` / `OPEN-058` / `MAN-099` | `MISSED` | `MISSED` | `0` (honest miss; `channel.cr:864` is distinct) |
| Upstream Fixed Recall (`D` / `P`, `D+P` compat) | `7` / `5` (`6.45%`) | **`10` / `6` (`8.60%`)** | **`+3` direct (`10/10 CONFIRMED_DISAPPEARED`), `+1` partial** |
| All Corpus Recall (`D` / `P`, `D+P` scope) | `27` / `17` (`12.26%`) | **`32` / `18` (`13.93%`)** | **`+5` direct, `+1` partial (`0` regressions)** |
| `main` `MT005` count | `316` (`100.0%` FP) | **`117`** | **`-199` (`-63.0%`)** |
| `MT001` (`Class?` 8 B fix, `v2.9.2` / `main`) | `48` / `47` | **`38` / `38`** | **`-10` / `-9` FPs (`0` added)** |
| `VB REFUTED_SAFE` (`main` / all 8 tags) | `3` / `42` (`100%` unsound) | **`0` / `0`** | **`-3` / `-42` (`100%` eliminated)** |
| `main` `BUG003` (`-17` FPs, `+16` `as_i`/`as_i?`) | `45` (`80.0%` FP) | **`44`** | `-1` net (`14/16` new are unrescued `OverflowError`, `1` FP) |
| `main` `BUG004` (inter-procedural) | `2` | `18` (`11` high, `7` med) | `+16` (high-sev real contention; med `File.*` noisy) |
| `main` `auto-verify` `pure_lean_kernel_ok` (`FULL` / `raft`) | `false` / `false` (`0` / `0` fns) | **`true` / `true` (`111` / `37` fns)** | **Unblocked (`needs_manual_lean` `3721 -> 3610` FULL)** |

---

## 4. New Unreported Bugs Found on `main` (and Blind TPs from `v2.9.2`)

Full repros & root causes: [new_bugs_main.md](./new_bugs_main.md). **No upstream issues or PRs were opened.**

| ID | Sev | Location | Rule | Summary |
|---|---|---|---|---|
| **`NEW-1`** | **P1** | `src/lavinmq/amqp/client.cr:904-912` | `RV001_IGNORED_FAILURE_BOOL` | `AMQP::Client#declare_new_queue` discards `@vhost.declare_queue(frame)` `Bool`; losing concurrent exclusive declarer hijacks `q.exclusive_owner`, returns `DeclareOk`, and deletes winner's queue on disconnect. |
| **`NEW-2`** | **P2** | `federation/upstream_store.cr:52,224`; `src/lavinmq/shovel/store.cr:134-135` (`as_i` at `:134`, `.to_u16` at `:135`) | `BUG003` | Unvalidated `prefetch-count` / `src-prefetch-count` `.as_i.to_u16` (and `reconnect-delay` `.as_i` at `:134`) raises unhandled `OverflowError` (HTTP 500 + partial definitions import). |
| **`NEW-3`** | **P2** | `src/lavinmq/definitions.cr:256,332` | `BUG003` | `DefinitionsImporter` casts policy/operator-policy `priority.as_i.to_i8` without `-128..127` check (HTTP 500 after queues/exchanges/bindings already committed). |
| **`NEW-4`** | **P2** | `src/lavinmq/amqp/client.cr:1024-1025` | `RV001_IGNORED_FAILURE_BOOL` | `AMQP::Client#bind_exchange` discards `@vhost.bind_exchange(frame)` `Bool` and unconditionally sends `Exchange.BindOk` (distinct from `#2969`). |
| *(related, live)* | P2 | `src/lavinmq/amqp/queue/queue.cr:623` | `BUG003` + `VCGen` | `consumer-timeout` omitted from `Policy::SUPPORTED_POLICIES`; `-1` raises unhandled `OverflowError` (excluded from brand-new count because omission was noted in `#2202`/`#2189`). |

**Notable blind TPs also discovered on oldest compatible tag `v2.9.2` ([precision_oldest.md](./precision_oldest.md)):**
- `src/lavinmq/shovel/amqp_source.cr:82` (`BUG001`): `DivisionByZeroError` when `src-prefetch-count = 0` (`0` is truthy in Crystal).
- `src/lavinmq/amqp/exchange/exchange.cr:232` (`RV001`): ignores `q.delay(msg) == false` on closed delayed queue and returns `PublishResult::Routed`.
- `src/lavinmq/proxy_protocol.cr:164,177,208` (`VCGen`): truncated ProxyProtocol V2 packets trigger `IndexError` in `extract_tlv`, `extract_tlv_ssl`, and `extract_address`.
- `src/lavinmq/amqp/queue/queue.cr:689` (`BUG004`): `Fiber.yield` inside `@msg_store_lock.synchronize`.
- `src/lavinmq/amqp/queue/queue.cr:375` (`CH001`): unbuffered `try_send?` immediately after `spawn queue_expire_loop`.

---

## 5. Stage 2 Decision Gate — Core Formal Verification (Lean 4) ROI Matrix & Blueprint

**Recommendation: CONDITIONAL GO — Build a narrow 3-subsystem abstract Lean 4 state-machine core (`storage`, `raft_replication`, `amqp_client_channel`, ~1,150–1,600 LOC total in `lavinmq/formal/lean/`).** Do **not** translate all `3,721` baseline (`1e21a04c`) / `3,610` post-Wave-3b (`c2a44c3a`) `needs_manual_lean` functions. Full blueprint & `drift.lock` design: [stage2_lean_roi.md](./stage2_lean_roi.md).

| Subsystem | Cat B P0–P2 Fixed (P0) | Cat B P0–P2 Open/Man (P0) | `needs_manual_lean` | `vcs_dis / total` | Recommendation |
|---|---:|---:|---:|---:|---|
| `storage` | 19 (13) | 8 (3) | 150 | 12 / 59 | **BUILD NOW** |
| `raft_replication` | 9 (6) | 6 (1) | 449 | 5 / 85 | **BUILD NOW** |
| `amqp_client_channel` | 8 (2) | 15 (0) | 64 | 10 / 21 | **BUILD NOW** |
| `queue_lifecycle` | 11 (0) | 6 (2) | 212 | 15 / 66 | DEFER (Phase 2) |
| `mqtt` | 18 (4) | 2 (0) | 337 | 5 / 40 | DEFER (Phase 2) |
| `auth_vhost` | 10 (3) | 2 (0) | 336 | 8 / 24 | SKIP |
| `definitions` | 5 (2) | 1 (0) | 51 | 0 / 3 | SKIP |
| `dead_lettering` | 5 (3) | 1 (0) | 16 | 0 / 3 | SKIP |
| *`other` (non-slice)* | 22 (2) | 17 (0) | — | — | Non-Lean tests |

Those 3 `BUILD NOW` subsystems cover **`21/33` (`63.6%`)** of core-8 historical P0 Cat B misses and **`29/41` (`70.7%`)** of core-8 open/manual P0–P2 Cat B bugs (`65` P0–P2 Cat B bugs total).


---

## Wave 4 Addendum — Category A Static Analyzers (`BUG010`–`BUG013`, `0824817a`)

Full report, Fix-Delta verification, precision audit, and gate outputs: [cat_a_wave4_lift.md](./cat_a_wave4_lift.md).

Integrated strictly generalist Crystal analyzers **`BUG010` (`ResourceLeakAnalyzer`)**, **`BUG011` (`ToctouAnalyzer`)**, **`BUG012` (`CollectionSafetyAnalyzer`)**, and **`BUG013` (`LockEscapeAnalyzer`)** into `BugHunter#hunt` (`0` domain terms, `0` `.github/` or `lean/` edits), plus 3 generalist FP guards (`Atomic#add`/`sub` counter pairs dropping `main` `BUG011` `71 → 34`, `Hash.new { ... }` default-block ivars, and `Hash#keys`/`#values` fresh-array copies). Replayed 9 tags (`v2.9.2`, `v2.9.3`, `v2.10.7`, `v2.11.0`, `v2.11.1`, `v2.11.2`, `v2.12.1`, `v2.13.0-beta.1`, `main`) with **0 regressions** (`BUG001`–`BUG005` byte-for-byte identical on all 6 overlapping Wave 3b tags).

### Newly Caught Target Bugs (`+9` `CAUGHT_DIRECT`, `4/4` Fixed `CONFIRMED_DISAPPEARED`)

| ID | Sev | Scope / Transition | Rule | Evidence |
|---|---|---|---|---|
| **`FIX-017`** | P0 | `v2.9.2 -> v2.9.3` | `BUG013` | `queue.cr:790` `expire_msg` (`@msg_store_lock.synchronize { @msg_store[sp] }` escaped to `@dead_letter.route`); **0** hits in `v2.9.3` (`CONFIRMED_DISAPPEARED`). |
| **`FIX-067`** | P0 | `v2.10.7 -> v2.11.0` | `BUG010` | `mqtt/retain_store.cr:18` `UNBOUNDED_RESOURCE_HASH_CACHE` (`@files`); **0** hits in `v2.11.0` (`CONFIRMED_DISAPPEARED`). |
| **`FIX-089`** | P2 | `v2.10.7 -> v2.11.0` | `BUG010` | `priority_queue.cr:73` `migrate_from_single_store` unclosed `old_store`; **0** hits in `v2.11.0` (`CONFIRMED_DISAPPEARED`). |
| **`FIX-127`** | P2 | `v2.10.7 -> v2.11.0` | `BUG012` | `dead_lettering.cr:52` `cycle?` (`xdeath["reason"]`); **0** hits in `v2.11.0` (`CONFIRMED_DISAPPEARED`). |
| **`MAN-030`** | P1 | `main` (open) | `BUG012` | `dead_lettering.cr:242` `update_x_death` (`xd["count"]`). |
| **`MAN-034`** | P1 | `main` (open) | `BUG012` | `exchange.cr:407` `should_delay_message?` (`x_deaths.first`). |
| **`MAN-077`** | P2 | `main` (open) | `BUG012` | `http/controller/definitions.cr:24` (`headers["Content-Type"]`). |
| **`MAN-084`** | P3 | `main` (open) | `BUG012` | `http/controller.cr:172` `redirect_back` (`headers["Referer"]`). |
| **`MAN-094`** | P3 | `main` (open) | `BUG010` | `mqtt/packet_id_log.cr:218` `load` (`PARTIAL_INIT_RESOURCE_LEAK` on `mfile`). |

*(Bonus cluster hit not counted below: `OPEN-059` `definitions.cr:118` `e["internal"]` sits inside `BUG012` `LavinMQ::DefinitionsImporter#e[]` `sup=7` at `:103`.)*

### Before (`1e21a04c`) → Wave 3b (`c2a44c3a`) → Wave 4 (`0824817a`)

| Cohort | Before `D`/`P` (`D+P`) | Wave 3b `D`/`P` (`D+P`) | Wave 4 `D`/`P` (`D+P`) | Direct % (Scope) | D+P % (Scope) | Direct % (Compat) | D+P % (Compat) |
|---|---|---|---|---|---|---|---|
| **Upstream Fixed** (`225`/`204`/`186`) | `7`/`5` (`12`) | `10`/`6` (`16`) | **`14`/`6` (`20`)** | `3.43 → 4.90 → 6.86%` | `5.88 → 7.84 → 9.80%` | `3.76 → 5.38 → 7.53%` | `6.45 → 8.60 → 10.75%` |
| **Manual Audit** (`99`/`98`/`98`) | `17`/`10` (`27`) | `19`/`10` (`29`) | **`24`/`10` (`34`)** | `17.35 → 19.39 → 24.49%` | `27.55 → 29.59 → 34.69%` | `17.35 → 19.39 → 24.49%` | `27.55 → 29.59 → 34.69%` |
| **Open Upstream** (`63`/`57`/`57`) | `3`/`2` (`5`) | `3`/`2` (`5`) | `3`/`2` (`5`) | `5.26 → 5.26 → 5.26%` | `8.77 → 8.77 → 8.77%` | `5.26 → 5.26 → 5.26%` | `8.77 → 8.77 → 8.77%` |
| **ALL COMBINED** (`387`/`359`/`341`) | `27`/`17` (`44`) | `32`/`18` (`50`) | **`41`/`18` (`59`)** | `7.52 → 8.91 → 11.42%` | `12.26 → 13.93 → 16.43%` | `7.92 → 9.38 → 12.02%` | `12.90 → 14.66 → 17.30%` |

- **Fixed `CAUGHT_DIRECT` Fix-Delta:** **`14/14` (`100.0%`) `CONFIRMED_DISAPPEARED`**.
- **Honest `main` volume & FP snapshot:** `BUG010` = `15` (`40.0%` strict FP; `4` TPs, `5` low-impact startup leaks), `BUG011` = `34` (down from `71`, `~60–70%` FP/benign in top-20), `BUG012` = `62` (`85.0%` FP in first 20 despite `5` real hits across full 62 — main gaps are field-level `Hash.new { ... }` initializers and CIR `Hash.new(default)`/`initial_capacity` aliasing), `BUG013` = `4` (`0` TPs on `main` post-`FIX-017` lease refactor; caught P0 `FIX-017` on `v2.9.2`).
- **Additional unreported findings on `main` (no upstream issues opened):** `definitions.cr:255` (`BUG012` missing keys on `operator_policy` import), `mqtt/retain_store.cr:25` and `clustering/raft_runner.cr:18` (`BUG010` minor startup partial-init leaks), plus architectural FD-pressure note on `clustering/replication/client.cr:115`.
