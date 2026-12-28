# LavinMQ Historical Replay — Series 2.11 (`v2.11.0`–`v2.11.3`)

- **Worker:** `replay-2-11`
- **Toolchain:** Crystal `1.22.3`, Lean `4.16.0`, `crystal-verifier` `1e21a04c0f9a1c4162c19548f9100f68081a1640`
- **Manifest:** `/home/antigravity/lukas8219/crystal-verifier/targets/lavinmq_replay.toml` (copied to `<wt>/formal/verifier.toml` per tag for isolated `.formal-cache/`)
- **Blind protocol:** Phase A ran for all 4 tags with `COMPLETED_AT` and verified `SHA256SUMS` (all worktrees removed) before reading `corpus_fixed.jsonl` or inspecting fix diffs.
- **Structured output:** [series_2_11.jsonl](./series_2_11.jsonl) (65 rows: `FIX-137`–`FIX-201`)

## 1. Compatibility & Phase A Integrity

All 4 tags compiled and analyzed cleanly under Crystal `1.22.3` with zero crashes, OOMs, or compiler incompatibilities (`0` bytes in every command's `stderr.log`; `check` exited `1` normally due to non-empty gaps).

| Tag | Commit | Status | `SHA256SUMS` | `COMPLETED_AT` (UTC) | Types / Fns |
| --- | --- | --- | --- | --- | --- |
| `v2.11.0` | `e29b8077` | `COMPATIBLE` | 42/42 OK | `2026-12-26T21:15:22+00:00` | 407 / 4,020 |
| `v2.11.1` | `65f3b2c7` | `COMPATIBLE` | 43/43 OK | `2026-12-26T21:24:16+00:00` | 407 / 4,033 |
| `v2.11.2` | `22594991` | `COMPATIBLE` | 43/43 OK | `2026-12-26T21:32:16+00:00` | 409 / 4,049 |
| `v2.11.3` | `aad91648` | `COMPATIBLE` | 43/43 OK | `2026-12-26T21:40:19+00:00` | 410 / 4,059 |

Note: the initial multi-tag shell for `v2.11.1`–`v2.11.3` hit a ~10-minute command timeout after finishing `v2.11.1` and starting `v2.11.2`'s `sweep_stmt`; the orphaned `v2.11.2` runner PID completed cleanly through all 8 slices, worktree removal, `COMPLETED_AT`, and valid `SHA256SUMS` (SIGPIPE only truncated `run_status.log` tee output after `sweep_stmt`). `v2.11.3` ran cleanly in two sequential chunks.

## 2. Phase A Diagnostic Counts

| Tool / Metric | `v2.11.0` | `v2.11.1` | `v2.11.2` | `v2.11.3` |
| --- | ---: | ---: | ---: | ---: |
| `sweep_raw.json` total | 576 | 579 | 579 | 581 |
| — `MT000_CHANNEL_ALIAS_AFTER_SEND` | 8 | 8 | 8 | 9 |
| — `MT001_MULTIWORD_TEARING` | 42 | 42 | 42 | 43 |
| — `MT002_COLLECTION_RACE` | 442 | 442 | 442 | 442 |
| — `MT007_UNGUARDED_FIELD_ACCESS` | 28 | 29 | 29 | 29 |
| — `SG001_MUTATING_HASH_DEFAULT` | 6 | 8 | 8 | 8 |
| — `RV001_IGNORED_FAILURE_BOOL` | 42 | 42 | 42 | 42 |
| — `CH001_IGNORED_TRY_SEND` | 8 | 8 | 8 | 8 |
| `sweep_stmt.jsonl` total | 366 | 366 | 367 | 367 |
| — `MT001` / `MT002` / `MT005` / `MT007` | 289 / 66 / 7 / 4 | 289 / 66 / 7 / 4 | 290 / 66 / 7 / 4 | 290 / 66 / 7 / 4 |
| `bug_hunt.jsonl` total | 39 | 39 | 42 | 42 |
| — `BUG001` / `BUG002` / `BUG003` / `BUG004` | 0 / 5 / 33 / 1 | 0 / 5 / 33 / 1 | 2 / 5 / 34 / 1 | 2 / 5 / 34 / 1 |
| `verify_bugs.jsonl` total | 366 | 366 | 367 | 367 |
| — `PROVEN_BUG` / `REFUTED_SAFE` / `NEEDS_TRIAGE` | 358 / 4 / 4 | 358 / 4 / 4 | 359 / 4 / 4 | 359 / 4 / 4 |
| `config.cr` share of `verify_bugs.jsonl` | 107 (29.2%) | 107 (29.2%) | 108 (29.4%) | 108 (29.4%) |
| `check` (8 slices summed) `total_vcs` | 404 | 410 | 415 | 415 |
| — `discharged` / `gaps` (`tier_a` / `tier_b`) | 74 / 330 (82 / 248) | 76 / 334 (96 / 238) | 76 / 339 (96 / 243) | 76 / 339 (96 / 243) |
| — `lean_errors` | 52 | 52 | 52 | 52 |

### `check --format agent` Per-Slice Breakdown

| Slice | `v2.11.0` (dis/tot, A/B, err) | `v2.11.1` (dis/tot, A/B, err) | `v2.11.2` (dis/tot, A/B, err) | `v2.11.3` (dis/tot, A/B, err) |
| --- | --- | --- | --- | --- |
| `queue_lifecycle` | 20/98 (10/68, 5) | 20/98 (10/68, 5) | 21/103 (10/72, 5) | 21/103 (10/72, 5) |
| `storage` | 19/85 (3/63, 0) | 19/87 (17/51, 0) | 18/87 (17/52, 0) | 18/87 (17/52, 0) |
| `raft_replication` | 2/41 (34/5, 6) | 2/41 (34/5, 6) | 2/41 (34/5, 6) | 2/41 (34/5, 6) |
| `amqp_client_channel` | 16/66 (2/48, 6) | 18/70 (2/50, 6) | 18/70 (2/50, 6) | 18/70 (2/50, 6) |
| `definitions` | 1/8 (2/5, 0) | 1/8 (2/5, 0) | 1/8 (2/5, 0) | 1/8 (2/5, 0) |
| `dead_lettering` | 0/13 (4/9, 5) | 0/13 (4/9, 5) | 0/13 (4/9, 5) | 0/13 (4/9, 5) |
| `mqtt` | 6/39 (11/22, 8) | 6/39 (11/22, 8) | 6/39 (11/22, 8) | 6/39 (11/22, 8) |
| `auth_vhost` | 10/54 (16/28, 22) | 10/54 (16/28, 22) | 10/54 (16/28, 22) | 10/54 (16/28, 22) |

Note: the 3 new `bug_hunt` findings appearing in `v2.11.2`/`v2.11.3` (`BUG001` at `queue.cr:777,783` in `calculate_retry_delay`, and `BUG003` at `queue.cr:746` in `delay_from`) were introduced by new delayed-retry code added between `v2.11.1` and `v2.11.2`.

## 3. Phase B Strict Verdicts (`n = 65`, `FIX-137`–`FIX-201`)

Note: 72 additional rows in `corpus_fixed.jsonl` have `fixed_in_tag == "v2.11.0"` with `series == "2.10"` (`pre_fix_tag` `v2.10.6`/`v2.10.7`) and are scored by `replay-2-10`, not here.

| Verdict | Count | Share (all 65) | Share (in-scope 58) | IDs |
| --- | ---: | ---: | ---: | --- |
| `CAUGHT_DIRECT` | **1** | 1.5% | 1.7% | `FIX-176` |
| `CAUGHT_PARTIAL` | **1** | 1.5% | 1.7% | `FIX-186` |
| `MISSED` | **56** | 86.2% | 96.6% | 51 with unrelated same-file hits, 5 with 0 hits (`FIX-137`, `FIX-151`, `FIX-162`, `FIX-189`, `FIX-196`) |
| `OUT_OF_SCOPE` | **7** | 10.8% | — | `FIX-148`, `FIX-149`, `FIX-150`, `FIX-184`, `FIX-194`, `FIX-195`, `FIX-199` |
| `TOOL_COMPAT_BLOCKED` | **0** | 0.0% | 0.0% | — |

### By Transition & Fix-Delta Sanity Check

| Transition | Total | `CAUGHT_DIRECT` | `CAUGHT_PARTIAL` | `MISSED` | `OUT_OF_SCOPE` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `v2.11.0 -> v2.11.1` | 15 | 0 | 0 | 12 | 3 |
| `v2.11.1 -> v2.11.2` | 13 | 0 | 0 | 13 | 0 |
| `v2.11.2 -> v2.11.3` | 2 | 0 | 0 | 2 | 0 |
| `v2.11.2 -> v2.12.0` | 2 | 0 | 0 | 2 | 0 |
| `v2.11.3 -> v2.12.0` | 33 | 1 | 1 | 27 | 4 |

- **Fix-Delta among `CAUGHT_DIRECT` (`n = 1`):** `CROSS_MINOR_DEFERRED=1` (`FIX-176`, fixed in `v2.12.0`), `CONFIRMED_DISAPPEARED=0`, `PERSISTED_NOISE=0`, `BLOCKED=0`.
- **Fix-Delta across all 65 rows:** `CROSS_MINOR_DEFERRED=31` (all in-scope rows with `fixed_in_tag == "v2.12.0"`), `NOT_APPLICABLE_NOT_CAUGHT=27` (in-scope `MISSED` rows fixed in `v2.11.1`–`v2.11.3`), `NOT_APPLICABLE=7` (`OUT_OF_SCOPE`).
- **By severity:** `P0`: 1 `CAUGHT_DIRECT`, 16 `MISSED`; `P1`: 23 `MISSED`; `P2`: 1 `CAUGHT_PARTIAL`, 10 `MISSED`, 1 `OUT_OF_SCOPE`; `P3`: 7 `MISSED`, 6 `OUT_OF_SCOPE`.

## 4. Deep Dives on Catches & Notable Misses

### `CAUGHT_DIRECT`: `FIX-176` (`cloudamqp/lavinmq#2781`, `6923512c`, `v2.11.3 -> v2.12.0`, P0 `mt_race_double_teardown`)
- **Finding:** `verify-bugs` (`MT001`, `PROVEN_BUG` / `PROVEN_CONCURRENT_DATA_RACE`, `fp=a4c427532b25`) on `LavinMQ::AMQP::Queue#@deleted`:
  - `src/lavinmq/amqp/queue/queue.cr:864` (`F2 Read @deleted` in `Queue#delete`: `return false if @deleted`) vs `:865` (`F1 WriteAssign @deleted` in `Queue#delete`: `@deleted = true`), `locks_w=[]`, `locks_r=[]`.
  - Suggested fix: `Protect all reads and writes with Sync::Exclusive((Bool | Nil))#lock or Sync::Mutex#synchronize.`
  - Supporting `verify-bugs` hits in the same commit: `Queue#@closed` (`reset_queue_state:467` vs `close:830-831`) and `Queue#@state` (`start:360` vs `reset_queue_state:469`).
- **Fix alignment:** `6923512c` replaced `@closed`, `@deleted`, and bare `@state` with `@state = Atomic(QueueState).new(QueueState::Running)` guarded on transitions by `@state_lock = Mutex.new` in `close`, `delete` (`s = state; return false if s.deleted?; @state.set(QueueState::Deleted, :release); s.closed?`), and `pause!`/`resume!`/`set_failed`, with `tear_down unless was_closed`.
- **Caveats:** `sweep_raw.json` also flagged `MT001_MULTIWORD_TEARING` at `queue.cr:865`, but mis-sized `(Bool | Nil)` as 16 bytes; the true direct catch is `sweep_stmt` + `verify_bugs`'s check-then-set race proof on `@deleted` (`864`/`865`). It did not separately model the `pause!`/`resume!` file side-effect ordering.
- **Fix-Delta:** `CROSS_MINOR_DEFERRED` (`fixed_in_tag = "v2.12.0"`, outside `2.11.x`). Note that the same finding is consistently present across `v2.11.0`–`v2.11.3`.

### `CAUGHT_PARTIAL`: `FIX-186` (`cloudamqp/lavinmq#2558`, `5b705800`, `v2.11.3 -> v2.12.0`, P2 `reconnect_race`)
- **Finding:** `verify-bugs` (`MT001`, `PROVEN_BUG` / `PROVEN_CONCURRENT_DATA_RACE`, `fp=270553ea3a2e`) on `LavinMQ::MQTT::Session#@deleted`:
  - `src/lavinmq/mqtt/session.cr:122` (`return false if @deleted`) vs `:123` (`@deleted = true`) in `Session#delete`, `locks_w=[]`, `locks_r=[]`.
  - Suggested fix: `Use Atomic(Bool) for lock-free single-word atomic updates.`
- **Why partial (not direct):** `5b705800` literally applied `@deleted = Atomic(Bool).new(false)` and `return false if @deleted.swap(true)`. However, the user-visible reconnect `SUBSCRIBE` refusal also required `@deletion_done = ::Channel(Nil).new` + `wait_for_deletion` in `Sessions#[]?`, and the PR's primary purpose was eliminating the O(N) `queue_bindings` walk via `@subscriptions`.
- **Fix-Delta:** `CROSS_MINOR_DEFERRED` (`fixed_in_tag = "v2.12.0"`).

### Notable Misses
- **`FIX-172` (`#2606`, `199aa174`, P1 `reconnect_stall_overflow`):** `@reconnect_delay.seconds ** (@retries - RETRY_THRESHOLD)` overflowed in `Shovel::Runner#exponential_reconnect_delay` (`shovel/runner.cr:239`). Missed because `LavinMQ::Shovel` is absent from all 8 `[slices]` in `lavinmq_replay.toml` and `bug-hunt` does not check `**` overflow.
- **`FIX-182` (`#2386`, `696aaf5c`, P3 `http_500_validation`):** `body["count"|"truncate"]?.try(&.as_i)` in `src/lavinmq/http/controller/queues.cr` raised on `Int32` overflow (500 instead of 400); missed by both `bug-hunt` and `check:definitions`.
- **`FIX-171` (`#2557`, `47f5fdd1`, P1 `qos1_ack_race`):** Adjacent `MT002` on `MQTT::Session#@unacked` flagged `client=:201` vs `get_packet:343` (missing common lock), missing the actual yield-before-booking ordering (`@unacked[id] = sp` after `send`), rescue double-requeue, and missing `closed?` re-check in `publish` under `@msg_store_lock`.
- **`FIX-188` (`#2710`, `8377ec61`, P1 `promotion_socket_leak`):** Adjacent `MT001`/`MT005` on `Clustering::Client#@closed` (`close:788-792` vs `follow:121`) did not match the fix (which kept `@closed` non-atomic and added `@follow_claimed`, `@closing`, and post-wait socket close).
- **`FIX-143` (`#2693`, `b4a59aac`, P1 `consumer_handoff_stall`):** `single_active_consumer_change.try_send?` was inside a `while` loop, so `CH001` did not flag it.
- **`FIX-138` (`#2694`, `63203918`, P0 `data_loss_on_shutdown`):** `RV001` did not flag ignored `route_msg` return value in `DelayedExchangeQueue#expire_msg`; only an unrelated `CH001` at L47 appeared.
- **`FIX-144` (`#2756`, `c4b6a0f3`, P0 `data_resurrection_on_restart`):** `SG001` at `definitions_store.cr:276-277` flagged local `Hash.new` defaults unrelated to deleted-exchange binding replay; the fix added two more such hashes, raising `SG001` from `6` (`v2.11.0`) to `8` (`v2.11.1`).
- **Entrypoint / target exclusions (`MISSED`, `is_crystal_scope=true`):** `FIX-151` and `FIX-162` (`src/stdlib/io_buffered.cr`), `FIX-189` (`src/stdlib/openssl_ktls.cr`), and `FIX-196` (`src/lavinmqperf/amqp/throughput.cr`) fall outside `src/lavinmq.cr` / `targets = ["LavinMQ*", "RingConsistentHasher", "MFile"]`.

## 5. Complete Verdict Table (`FIX-137`–`FIX-201`)

| ID | PR/Issue | Transition | Submodule | Sev | Bug Class | Verdict | Fix-Delta |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `FIX-137` | `#2698` | `v2.11.0->v2.11.1` | `other` | P3 | `logging_bug` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-138` | `#2694` | `v2.11.0->v2.11.1` | `dead_lettering` | P0 | `data_loss_on_shutdown` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-139` | `#2735` | `v2.11.0->v2.11.1` | `storage` | P0 | `silent_data_corruption` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-140` | `#2744` | `v2.11.0->v2.11.1` | `queue_lifecycle` | P1 | `delivery_count_collision` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-141` | `#2717` | `v2.11.0->v2.11.1` | `amqp_client_channel` | P1 | `protocol_and_tx_bug` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-142` | `#2690` | `v2.11.0->v2.11.1` | `auth_vhost` | P0 | `missing_authorization_check` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-143` | `#2693` | `v2.11.0->v2.11.1` | `queue_lifecycle` | P1 | `consumer_handoff_stall` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-144` | `#2756` | `v2.11.0->v2.11.1` | `definitions` | P0 | `data_resurrection_on_restart` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-145` | `#2755` | `v2.11.0->v2.11.1` | `raft_replication` | P1 | `algorithmic_stall` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-146` | `#2560` | `v2.11.0->v2.11.1` | `queue_lifecycle` | P2 | `partial_failure_leak` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-147` | `#2636` | `v2.11.0->v2.11.1` | `queue_lifecycle` | P2 | `fiber_and_memory_leak` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-148` | `#2574` | `v2.11.0->v2.11.1` | `http_mgmt` | P3 | `ui_display_bug` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` |
| `FIX-149` | `#2572` | `v2.11.0->v2.11.1` | `http_mgmt` | P3 | `ui_css_bug` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` |
| `FIX-150` | `#2573` | `v2.11.0->v2.11.1` | `http_mgmt` | P3 | `ui_css_bug` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` |
| `FIX-151` | `#2692` | `v2.11.0->v2.11.1` | `amqp_client_channel` | P2 | `buffer_pool_leak` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-152` | `#2700` | `v2.11.1->v2.11.2` | `storage` | P0 | `segfault_readonly_mmap` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-153` | `#2695` | `v2.11.1->v2.11.2` | `storage` | P0 | `startup_crash` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-154` | `#2800` | `v2.11.1->v2.11.2` | `storage` | P0 | `offset_corruption` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-155` | `#2813` | `v2.11.1->v2.11.2` | `definitions` | P0 | `definitions_corruption_startup_crash` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-156` | `#2785` | `v2.11.1->v2.11.2` | `storage` | P0 | `data_loss_on_startup` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-157` | `#2552` | `v2.11.1->v2.11.2` | `raft_replication` | P0 | `data_loss_on_failover` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-158` | `#2797` | `v2.11.1->v2.11.2` | `raft_replication` | P1 | `startup_exit_race` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-159` | `#2768` | `v2.11.1->v2.11.2` | `queue_lifecycle` | P1 | `consumer_starvation` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-160` | `#2634` | `v2.11.1->v2.11.2` | `dead_lettering` | P1 | `premature_drop_dlx` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-161` | `#2802` | `v2.11.1->v2.11.2` | `amqp_client_channel` | P2 | `protocol_crash` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-162` | `#2793` | `v2.11.1->v2.11.2` | `amqp_client_channel` | P2 | `memory_leak_gc_stall` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-163` | `#2442` | `v2.11.1->v2.11.2` | `other` | P2 | `resource_fd_fiber_leak` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-164` | `#2803` | `v2.11.1->v2.11.2` | `http_mgmt` | P3 | `api_duplicate_entries` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-165` | `#2749` | `v2.11.2->v2.12.0` | `raft_replication` | P0 | `cluster_hang_on_etcd_blip` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-166` | `#2726` | `v2.11.2->v2.12.0` | `raft_replication` | P0 | `cluster_leaderless_outage` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-167` | `#2545` | `v2.11.3->v2.12.0` | `amqp_client_channel` | P0 | `data_loss_on_close` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-168` | `#2860` | `v2.11.3->v2.12.0` | `storage` | P1 | `stream_read_failure` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-169` | `#2830` | `v2.11.3->v2.12.0` | `storage` | P1 | `consumer_stall` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-170` | `#2556` | `v2.11.3->v2.12.0` | `mqtt` | P0 | `broker_hang_dos` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-171` | `#2557` | `v2.11.3->v2.12.0` | `mqtt` | P1 | `qos1_ack_race` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-172` | `#2606` | `v2.11.3->v2.12.0` | `federation_shovel` | P1 | `reconnect_stall_overflow` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-173` | `#2758` | `v2.11.3->v2.12.0` | `clustering_other` | P1 | `proxy_protocol_broken` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-174` | `#2742` | `v2.11.3->v2.12.0` | `raft_replication` | P1 | `unreplicated_state` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-175` | `#2781` | `v2.11.3->v2.12.0` | `queue_lifecycle` | P1 | `state_not_persisted` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| **`FIX-176`** | `#2781` | `v2.11.3->v2.12.0` | `queue_lifecycle` | P0 | `mt_race_double_teardown` | **`CAUGHT_DIRECT`** | `CROSS_MINOR_DEFERRED` |
| `FIX-177` | `#2575` | `v2.11.3->v2.12.0` | `federation_shovel` | P2 | `upstream_resource_leak` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-178` | `#2591` | `v2.11.3->v2.12.0` | `auth_vhost` | P1 | `unpersisted_delete` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-179` | `#2594` | `v2.11.3->v2.12.0` | `auth_vhost` | P1 | `wrong_permission_target` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-180` | `#2386` | `v2.11.3->v2.12.0` | `storage` | P1 | `offset_corruption` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-181` | `#2386` | `v2.11.3->v2.12.0` | `queue_lifecycle` | P1 | `busy_loop_cpu_spin` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-182` | `#2386` | `v2.11.3->v2.12.0` | `http_mgmt` | P3 | `http_500_validation` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-183` | `#2458` | `v2.11.3->v2.12.0` | `other` | P2 | `config_reload_bug` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-184` | `#2689` | `v2.11.3->v2.12.0` | `other` | P2 | `gc_mark_stack_overflow` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` |
| `FIX-185` | `#2625` | `v2.11.3->v2.12.0` | `other` | P1 | `stw_gc_stall` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| **`FIX-186`** | `#2558` | `v2.11.3->v2.12.0` | `mqtt` | P2 | `reconnect_race` | **`CAUGHT_PARTIAL`** | `CROSS_MINOR_DEFERRED` |
| `FIX-187` | `#2642` | `v2.11.3->v2.12.0` | `queue_lifecycle` | P2 | `memory_leak` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-188` | `#2710` | `v2.11.3->v2.12.0` | `clustering_other` | P1 | `promotion_socket_leak` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-189` | `#2466` | `v2.11.3->v2.12.0` | `amqp_client_channel` | P1 | `ktls_error_swallow` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-190` | `#2615` | `v2.11.3->v2.12.0` | `other` | P2 | `invalid_config_failure` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-191` | `#2616` | `v2.11.3->v2.12.0` | `http_mgmt` | P3 | `stats_rate_bug` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-192` | `#2596` | `v2.11.3->v2.12.0` | `http_mgmt` | P3 | `http_500_validation` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-193` | `#2621` | `v2.11.3->v2.12.0` | `http_mgmt` | P3 | `stats_missing` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-194` | `#2788` | `v2.11.3->v2.12.0` | `http_mgmt` | P3 | `ui_freeze` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` |
| `FIX-195` | `#2782` | `v2.11.3->v2.12.0` | `http_mgmt` | P3 | `ui_theme_bug` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` |
| `FIX-196` | `#2580` | `v2.11.3->v2.12.0` | `other` | P3 | `cli_tool_bug` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-197` | `#2699` | `v2.11.3->v2.12.0` | `queue_lifecycle` | P1 | `algorithmic_stall` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-198` | `#2609` | `v2.11.3->v2.12.0` | `storage` | P1 | `schema_migration_failure` | `MISSED` | `CROSS_MINOR_DEFERRED` |
| `FIX-199` | `#2740` | `v2.11.3->v2.12.0` | `other` | P3 | `packaging_version_sort` | `OUT_OF_SCOPE` | `NOT_APPLICABLE` |
| `FIX-200` | `#2874` | `v2.11.2->v2.11.3` | `storage` | P0 | `data_loss_on_migration` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
| `FIX-201` | `#2815` | `v2.11.2->v2.11.3` | `auth_vhost` | P0 | `security_deleted_user_resurrection` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` |
