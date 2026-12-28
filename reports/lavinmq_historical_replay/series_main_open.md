# LavinMQ Historical Replay: `2.13-main`, `OPEN`, and `MAN`

- **Refs replayed (blind Phase A)**:
  - `v2.13.0-beta.1` (`3ef27b9e`) — `COMPLETED_AT=2026-12-26T21:18:19+00:00`, `15` hashed files verified OK
  - `main` (`upstream/main` = `22e14a3be8c2bf6c35dc084bc1844d863060b230`) — `COMPLETED_AT=2026-12-26T21:39:11+00:00`, `51` hashed files verified OK
- **Toolchain**: `crystal-verifier` `1e21a04c`, Crystal `1.22.3` (LLVM `18.1.3`), Lean `4.16.0`, manifest `targets/lavinmq_replay.toml`
- **Blind protocol**: Both refs completed all Phase A runs and wrote `SHA256SUMS` before `corpus_fixed.jsonl`, `corpus_open.jsonl`, or any fix diffs were read.
- **Compatibility**: **100% compatible** on both `v2.13.0-beta.1` and `main` (0 crashes, 0 OOMs, 0 timeouts).
- **Per-row data**: [`series_main_open.jsonl`](series_main_open.jsonl) (`165` rows: `3` `2.13-main` + `63` `OPEN` + `99` `MAN`).

## 1. Phase A Raw Output Counts

| Metric | `v2.13.0-beta.1` (`3ef27b9e`) | `main` (`22e14a3b`) |
|---|---|---|
| Types / functions swept | `493` / `5319` | `493` / `5320` |
| `sweep_raw.json` total | `779` | `779` |
| — `MT000_CHANNEL_ALIAS_AFTER_SEND` | `11` | `11` |
| — `MT001_MULTIWORD_TEARING` | `47` | `47` |
| — `MT002_COLLECTION_RACE` | `315` | `315` |
| — `MT005_REENTRANT_HOLD_ACROSS_CALL` | `316` | `316` |
| — `MT007_UNGUARDED_FIELD_ACCESS` | `32` | `32` |
| — `SG001_MUTATING_HASH_DEFAULT` | `8` | `8` |
| — `RV001_IGNORED_FAILURE_BOOL` | `42` | `42` |
| — `CH001_IGNORED_TRY_SEND` | `8` | `8` |
| `sweep_stmt.jsonl` total | `296` (`MT001=250, MT002=36, MT005=6, MT007=4`) | `296` (`MT001=250, MT002=36, MT005=6, MT007=4`) |
| `sweep_agent.json` | — | `7` top-level keys (`findings` emitted) |
| `bug_hunt.jsonl` total | `56` (`BUG001=3, BUG002=6, BUG003=45, BUG004=2`) | `56` (`BUG001=3, BUG002=6, BUG003=45, BUG004=2`) |
| `verify_bugs.jsonl` total | `296` (`PROVEN_BUG=288, REFUTED_SAFE=3, NEEDS_TRIAGE=5`) | `296` (`PROVEN_BUG=288, REFUTED_SAFE=3, NEEDS_TRIAGE=5`) |
| `check` (8 slices summed, `rc=1` normal) | `681` VCs, `88` discharged, `593` gaps (`A=164, B=429`), `58` Lean errors | `681` VCs, `88` discharged, `593` gaps (`A=164, B=429`), `58` Lean errors |

`verify_bugs.jsonl` breakdown on both refs: `PROVEN_BUG` = `MT001:250, MT002:36, MT005:2`; `REFUTED_SAFE` = `MT005:3`; `NEEDS_TRIAGE` = `MT005:1, MT007:4`.

### `check --format agent` Per-Slice Totals (`main`, identical to `v2.13.0-beta.1`)

| Slice | `total_vcs` | `discharged` | `gaps` | `A_external` | `B_internal` | `lean_errors` |
|---|---:|---:|---:|---:|---:|---:|
| `amqp_client_channel` | `130` | `19` | `111` | `3` | `108` | `4` |
| `auth_vhost` | `60` | `10` | `50` | `16` | `34` | `22` |
| `dead_lettering` | `13` | `0` | `13` | `6` | `7` | `5` |
| `definitions` | `7` | `1` | `6` | `4` | `2` | `0` |
| `mqtt` | `139` | `13` | `126` | `35` | `91` | `8` |
| `queue_lifecycle` | `149` | `21` | `128` | `7` | `121` | `5` |
| `raft_replication` | `94` | `6` | `88` | `52` | `36` | `14` |
| `storage` | `89` | `18` | `71` | `41` | `30` | `0` |
| **Total** | **`681`** | **`88`** | **`593`** | **`164`** | **`429`** | **`58`** |

All `lean_errors` observed in `phase_a.log` were emitted Lean formatting errors (`failed to synthesize Decidable`, `typeclass instance problem is stuck ... Repr (Option ?m)`).

### `auto-verify` Full + 8-Slice Coverage (`main`)

Full machine-readable JSON: [`auto_verify_subsystems.json`](auto_verify_subsystems.json).

| Target | `live` | `selected` | `auto_pure_lean` | `auto_vc_discharged` | `auto_vc_failed` | `auto_monitor_invariant` | `needs_manual_lean` | `vcs_discharged / total` | `pure_lean_ok` | `vc_lean_checked` |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|---|
| **FULL** (`--max-fns 5000 --max-vcs 200`) | `4098` | `4098` | `0` | `21` | `82` | `274` | `3721` | `50 / 200` | `false` | `true` |
| `queue_lifecycle` | `346` | `346` | `4` | `6` | `28` | `96` | `212` | `15 / 66` | `true` | `true` |
| `storage` | `185` | `185` | `5` | `5` | `25` | `0` | `150` | `12 / 59` | `true` | `true` |
| `raft_replication` | `651` | `500` | `0` | `4` | `47` | `0` | `449` | `5 / 85` | `false` | `true` |
| `amqp_client_channel` | `189` | `189` | `2` | `2` | `6` | `115` | `64` | `10 / 21` | `true` | `true` |
| `definitions` | `54` | `54` | `0` | `0` | `3` | `0` | `51` | `0 / 3` | `false` (not checked) | `true` |
| `dead_lettering` | `18` | `18` | `0` | `0` | `2` | `0` | `16` | `0 / 3` | `false` (not checked) | `true` |
| `mqtt` | `370` | `370` | `13` | `3` | `17` | `0` | `337` | `5 / 40` | `true` | `true` |
| `auth_vhost` | `372` | `372` | `20` | `3` | `13` | `0` | `336` | `8 / 24` | `true` | `true` |

Key `auto-verify` finding: `FULL` and `raft_replication` both failed Lean checking of `AutoPure.lean` (`pure_lean_kernel_ok: false`) because emitted Lean used unescaped/unknown record fields (`LavinMQ_Clustering_Raft_AppendResponse.from`, `.match_index`, `.success`, `.term`, `RequestVote.*`, `TimeoutNow.*`, `VoteResponse.*`), causing `auto_pure_lean = 0` on both `FULL` and `raft_replication` while the other 5 pure-emitting slices (`queue_lifecycle`, `storage`, `amqp_client_channel`, `mqtt`, `auth_vhost`) all passed Lean checking (`44` auto-pure functions combined!).

### `repro --run` Outcomes (`main`, all 8 slices)

All 8 slices had Tier A gaps, so `repro --run` was executed on all 8 slices (`593` gaps total, `rc=0`, `stderr` empty on all 8):

- `amqp_client_channel`: `111/111` `NEEDS_HARNESS`
- `auth_vhost`: `50/50` `NEEDS_HARNESS`
- `dead_lettering`: `13/13` `NEEDS_HARNESS`
- `definitions`: `6/6` `NEEDS_HARNESS`
- `mqtt`: `126/126` `NEEDS_HARNESS`
- `queue_lifecycle`: `128/128` `NEEDS_HARNESS`
- `raft_replication`: `88/88` `NEEDS_HARNESS`
- `storage`: `71/71` `NEEDS_HARNESS`
- **Total**: **`593/593` `NEEDS_HARNESS`**, `0` executed reproducers (`0` crashes, `0` timeouts). Every emitted Crystal reproducer stub reported `"Requires receiver/stateful setup to invoke ..."`.

### `feedback` and `agent-digest` (`main`)

- Recorded 3 verdicts into `raw_outputs/main/feedback.json` (`MT001 Client#@last_sent_frame -> tp`, `MT002 Client#@channels -> tp`, `MT007 Channel#@unacked -> fp_wrapper`).
- `agent-digest --store feedback.json --inputs sweep_stmt.jsonl,bug_hunt.jsonl,verify_bugs.jsonl --coverage auto_verify_full.json --root-dir wt-main --format json` succeeded (`rc=0`), emitting `740` active findings and a truncated `priority_action_queue` (`50` items).

## 2. Phase B Strict Verdict Summary

| Group | Total | Crystal-scope | `CAUGHT_DIRECT` | `CAUGHT_PARTIAL` | `MISSED` | `OUT_OF_SCOPE` | `TOOL_COMPAT_BLOCKED` | Direct % (Crystal) | Direct+Partial % (Crystal) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `2.13-main` (`FIX-223`–`FIX-225`) | `3` | `3` | `0` | `1` | `2` | `0` | `0` | `0.0%` | `33.3%` |
| `OPEN` (`OPEN-001`–`OPEN-063`) | `63` | `57` | `3` | `2` | `52` | `6` | `0` | `5.3%` | `8.8%` |
| `MAN` (`MAN-001`–`MAN-099`) | `99` | `98` | `17` | `10` | `71` | `1` | `0` | `17.3%` | `27.6%` |
| **Combined** | **`165`** | **`158`** | **`20`** | **`13`** | **`125`** | **`7`** | **`0`** | **`12.7%`** | **`20.9%`** |

### Severity Breakdown (`OPEN` and `MAN`)

- **`OPEN`**:
  - `P0` (`n=7`): `1` `CAUGHT_DIRECT` (`OPEN-063` `#2969`), `6` `MISSED`
  - `P1` (`n=18`): `18` `MISSED`
  - `P2` (`n=28`): `2` `CAUGHT_DIRECT`, `2` `CAUGHT_PARTIAL`, `24` `MISSED`
  - `P3` (`n=10`): `4` `MISSED`, `6` `OUT_OF_SCOPE`
- **`MAN`**:
  - `P0` (`n=1`): `1` `MISSED` (`MAN-014`)
  - `P1` (`n=18`): `2` `CAUGHT_PARTIAL` (`MAN-019`, `MAN-021`), `16` `MISSED`
  - `P2` (`n=52`): `16` `CAUGHT_DIRECT`, `7` `CAUGHT_PARTIAL`, `29` `MISSED`
  - `P3` (`n=24`): `1` `CAUGHT_DIRECT` (`MAN-093`), `22` `MISSED`, `1` `OUT_OF_SCOPE` (`MAN-095`)
  - `P4` (`n=4`): `1` `CAUGHT_PARTIAL` (`MAN-027`), `3` `MISSED`

## 3. `2.13-main` Fix-Delta Verification (`FIX-223`–`FIX-225`)

| ID | Ref | Sev | Verdict | `fix_delta` | Details |
|---|---|---|---|---|---|
| `FIX-223` | `#2546` | P1 | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | Queue federation consumer-busy stall / failed resubscribe on reconnect (`federation/link.cr`); only unrelated `MT001`/`BUG003` hits. |
| `FIX-224` | `#2913` | P0 | `CAUGHT_PARTIAL` | `PERSISTED_NOISE` | `v2.13.0-beta.1` `sweep_stmt`/`verify-bugs` flagged unlocked `@last_sent_frame` write at `client.cr:307` (`send`) vs `:385` (`deliver`). PR `#2913` moved `send:306` and `flush` inside `@write_lock` so that unlocked-write witness vanished, while the primary P0 empty-flush heartbeat-suppression logic bug was missed. On `main`, the state-root finding persisted due to the still-unlocked read at `send_heartbeat:269` (`MAN-036`). |
| `FIX-225` | `#2894` / `#2889` | P1 | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | Shovel silent permanent stop on `basic.cancel` / 404; only unrelated `MT001`/`MT002` hits. |

## 4. Notable Verified Catches (`OPEN` and `MAN`)

### `OPEN` Catches (`3` Direct, `2` Partial)

- **`OPEN-063` (`#2969`, P0 `data_loss`) — `CAUGHT_DIRECT`**: `CH001_IGNORED_TRY_SEND` at `src/lavinmq/amqp/client.cr:880` (`Client#redeclare_queue` discarding `q.redeclare`'s `try_send?` result on unbuffered `@queue_expiration_ttl_change` at `queue.cr:544`) **and** `RV001_IGNORED_FAILURE_BOOL` at `src/lavinmq/amqp/client.cr:953` (`Client#bind_queue` discarding `@vhost.bind_queue`'s `Bool` return before sending `BindOk`).
- **`OPEN-011` (`#2141`, P2 `mt_collection_race`) — `CAUGHT_DIRECT`**: `MT002` (`PROVEN_BUG` + 7 `sweep_raw` sites) on `VHostStore#@vhosts` (`vhost_store.cr:95` vs `:47`).
- **`OPEN-057` (`#2932`, P2 `mt_collection_race`) — `CAUGHT_DIRECT`**: `MT007_UNGUARDED_FIELD_ACCESS` at `channel.cr:62` (raw `getter unacked`) and `channel.cr:110` (`details_tuple` reading `@unacked.size` outside `@unack_lock`).
- **`OPEN-008` (`#2085`, P2 `mt_data_race`) — `CAUGHT_PARTIAL`**: `MT007` flagged `queue.cr:473` (`should_start_expire_fiber?`) and `:852` (`empty?`) reading `@msg_store` unlocked; did not flag `StreamMessageStore#@empty`.
- **`OPEN-056` (`#2931`, P2 `mt_data_race`) — `CAUGHT_PARTIAL`**: `MT007` flagged `channel.cr:901` (`next_delivery_tag` reading `@unacked.size` after releasing `@unack_lock`) and `:927` (`has_capacity?`).

### `MAN` Catches (`17` Direct, `10` Partial)

- **MT concurrency direct catches (15/17)**: `MAN-023` (`Replication::Client#@created_dirs`), `MAN-035` (`AMQP::Client#@channels`), `MAN-036` (`AMQP::Client#@last_sent_frame`), `MAN-043` (`UserStore#@users`, `sweep_raw` only), `MAN-044` (`User#@password` + `@permissions`), `MAN-045` (`PermissionCache#@cache`), `MAN-055` (`DefinitionsStore#@exchanges`/`@queues`), `MAN-056` (`DirectReplyConsumerStore#@consumers`), `MAN-057` (`SNIManager#@hosts`/`@wildcard_hosts`), `MAN-058` (`Server` 7 `*_log` `Deque`s + 96B `@gc_stats` + 3 `Time::Span`s), `MAN-062` (`Federation::Upstream#@ex_links`/`@q_links`), `MAN-063` (`UpstreamStore#@upstreams`/`@upstream_sets`), `MAN-092` (`MQTT::Session#@permission_context`), `MAN-093` (`MQTT::Session#load_state`), `MAN-096` (`Shovel::Store#@shovels`).
- **Integer-narrowing direct catches (2/17)**: `MAN-076` (`parameters.cr:183,237` `priority.to_i8` via `BUG003` + `VCGen IntCastChecked`), `MAN-079` (`consumers.cr:35` `ch_id.to_u16` via `BUG003`).
- **Partial catches (10)**: `MAN-008` (`MFile#@size`), `MAN-012` (`deduplication.cr:69` `value.to_u32`), `MAN-016` (`MFile` bounds/overflow VCs except `resize`), `MAN-019` (`raft/core.cr:607,614` `match_index + 1`), `MAN-021` (`raft/core.cr:559` `snapshot.index + entries.size`), `MAN-024` (`Replication::Client` `@files`/`@socket`/`@streamed_bytes`/`@closed`), `MAN-027` (`raft/core.cr:531` `prev_index + entries.size`), `MAN-059` (`VHost#@max_connections`/`@max_queues`), `MAN-066` (`QueueLink#@upstream_channel`/`ExchangeLink#@consumer_ex`), `MAN-091` (`MQTT::Session#@max_length`/`@max_length_bytes`).

### Notable Misses

- **`OPEN-058` (`#2933`)**: `BUG004` only checks direct `yield`, missing blocking socket I/O in `Channel#check_consumer_timeout:916` while holding `@unack_lock`.
- **`MAN-082` (`#16 H13`)**: `BUG003` flagged the safe, guarded `prefetch.to_u16` (`channels.cr:45`, guarded at `:42`) and missed the `as_i?` `Int32` overflow at `:41`.
- **`MAN-042` (`#16 CA-ST-01`)**: VCGen flagged `+ 1` integer overflow at `password.cr:23`, not the 1-byte heap over-read in `to_slice(bytesize + 1)`.
- **`MAN-046`/`MAN-049`/`MAN-050`/`MAN-051`**: Auth JWT/OAuth MT gaps produced `0` MT findings on `main`.
- **Functional/protocol/consensus/durability/UI/RBAC classes**: Dominate the `52` `OPEN` misses and `71` `MAN` misses (expected outside concurrency/bounds/lock-discipline rules).
