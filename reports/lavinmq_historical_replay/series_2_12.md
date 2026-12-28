# LavinMQ Historical Replay Report — Series 2.12 (`v2.12.0`, `v2.12.1`)

## Summary

- **Blind protocol**: Phase A completed and hashed (`SHA256SUMS`) for both `v2.12.0` (`2026-12-26T21:16:29+00:00`) and `v2.12.1` (`2026-12-26T21:28:36+00:00`) before reading `corpus_fixed.jsonl` or any git fix diffs.
- **Tool compatibility**: **100% compatible** on both `v2.12.0` (`83d1abe2`) and `v2.12.1` (`5ec28a54`) with Crystal `1.22.3`, Lean `4.16.0`, and `crystal-verifier` (`1e21a04c`). No crashes, OOMs, or timeouts occurred.
- **Total series `2.12` corpus bugs**: **21** (`FIX-202`–`FIX-222`): **20** in-scope Crystal bugs (`is_crystal_scope: true`), **1** out-of-scope frontend UI bug (`FIX-219`, `is_crystal_scope: false`).
- **Strict verdicts**:
  - `CAUGHT_DIRECT`: **0**
  - `CAUGHT_PARTIAL`: **0**
  - `MISSED`: **20** (4 from `v2.12.0`, 16 from `v2.12.1`)
  - `OUT_OF_SCOPE`: **1** (`FIX-219`)
  - `TOOL_COMPAT_BLOCKED`: **0**
- **Fix-Delta Sanity Check**:
  - Among `CAUGHT_DIRECT`: `0` (`CONFIRMED_DISAPPEARED`: 0, `PERSISTED_NOISE`: 0, `CROSS_MINOR_DEFERRED`: 0, `BLOCKED`: 0).
  - Across all 21 rows: `NOT_APPLICABLE_NOT_CAUGHT`: 4 (`FIX-202`–`FIX-205`, `v2.12.0 -> v2.12.1`), `CROSS_MINOR_DEFERRED`: 16 (in-scope `v2.12.1 -> v2.13.0-beta.1`), `OUT_OF_SCOPE`: 1 (`FIX-219`).

## Execution Provenance

| Tag | Commit | `COMPLETED_AT` (UTC) | `drift_hash` | `SHA256SUMS` entries | Worktree removed |
| --- | --- | --- | --- | --- | --- |
| `v2.12.0` | `83d1abe2c07faa20cc8e07a4ce75bc039d76fbe9` | `2026-12-26T21:16:29+00:00` | `2243c41ccced58ea8560917a87e37ca2e1e4de9fb4daf68a3882bb9dd0b3169f` | 14 | Yes |
| `v2.12.1` | `5ec28a5451d9fc3fe7d9d5c4b9cbcf4ba2b784d9` | `2026-12-26T21:28:36+00:00` | `cafe921be6f0af8eaa927629e04a3bf94f2a71a3d76014388cdb5b7ddcc863da` | 16 | Yes |

Raw outputs are stored under `/tmp/lavinmq-replay/raw_outputs/v2.12.0/` and `/tmp/lavinmq-replay/raw_outputs/v2.12.1/`. Both `SHA256SUMS` manifests passed `sha256sum -c SHA256SUMS`.

> **Runner note**: The initial combined Phase A command hit the background runner's ~600s limit right after launching `v2.12.1` `sweep_raw`. The already-running `crystal-verifier` PID completed cleanly and wrote a valid `sweep_raw.json` (158,971 bytes, 400 diagnostics), so `v2.12.1/run_log.txt` records `START sweep_raw` without an `END` line for that first command; all remaining `v2.12.1` steps ran in shorter chunked invocations and logged cleanly (`16` logged `END` steps).

## Phase A Output Counts

### `sweep`, `bug-hunt`, and `verify-bugs`

| Tool / Format | `v2.12.0` | `v2.12.1` | Breakdown |
| --- | --- | --- | --- |
| `sweep --format json` (`sweep_raw.json`) | 400 (420 types, 4,334 fns) | 400 (421 types, 4,344 fns) | `MT000`=8, `MT001`=41, `MT002`=275, `MT007`=32, `SG001`=7, `RV001`=29, `CH001`=8 (identical counts on both tags; 11 line-shifted entries in `config/options.cr` and `http/controller/users.cr`) |
| `sweep --format jsonl` (`sweep_stmt.jsonl`) | 285 | 274 | `v2.12.0`: `MT001`=242, `MT002`=32, `MT005`=7, `MT007`=4; `v2.12.1`: `MT001`=231, `MT002`=32, `MT005`=7, `MT007`=4 |
| `sweep --format agent-json` (`sweep_agent.json`) | — | 274 | Matches all 274 fingerprints in `v2.12.1/sweep_stmt.jsonl` (`by_action`: `fix`=270, `annotate`=4) |
| `bug-hunt --format jsonl` (`bug_hunt.jsonl`) | 45 | 45 | `BUG001`=4, `BUG002`=5, `BUG003`=35, `BUG004`=1 (only line shift: `http/controller/exchanges.cr:144` -> `147`) |
| `verify-bugs --format jsonl` (`verify_bugs.jsonl`) | 285 | 274 | `v2.12.0`: `PROVEN_BUG`=277 (`MT001`=242, `MT002`=32, `MT005`=3), `REFUTED_SAFE`=4 (`MT005`), `NEEDS_TRIAGE`=4 (`MT007`). `v2.12.1`: `PROVEN_BUG`=266 (`MT001`=231, `MT002`=32, `MT005`=3), `REFUTED_SAFE`=4 (`MT005`), `NEEDS_TRIAGE`=4 (`MT007`). |

### `check --format agent` (8 Slices)

All 8 slices exited `1` (expected when gaps exist) and produced identical summary totals on `v2.12.0` and `v2.12.1`:

| Slice | `total_vcs` | `discharged` | `gaps` | `tier_a` (`A_external`) | `tier_b` (`B_internal`) | `lean_errors` |
| --- | --- | --- | --- | --- | --- | --- |
| `queue_lifecycle` | 147 | 21 | 126 | 5 | 121 | 5 |
| `storage` | 85 | 18 | 67 | 39 | 28 | 0 |
| `raft_replication` | 40 | 2 | 38 | 33 | 5 | 6 |
| `amqp_client_channel` | 130 | 19 | 111 | 2 | 109 | 6 |
| `definitions` | 7 | 1 | 6 | 3 | 3 | 0 |
| `dead_lettering` | 13 | 0 | 13 | 6 | 7 | 5 |
| `mqtt` | 93 | 7 | 86 | 11 | 75 | 8 |
| `auth_vhost` | 60 | 10 | 50 | 16 | 34 | 22 |
| **Total** | **575** | **78** | **497** | **115** | **382** | **52** |

All `lean_errors` sampled (`auth_vhost`) are `Decidable`/`Repr` metavariable synthesis errors in emitted Lean counterexample formatting.

### `auto-verify` Full Run (`v2.12.1`)

Command: `auto-verify -m formal/verifier.toml --crystal-path "$CP" --max-fns 2000 --max-vcs 150 --format json -o auto_verify_full.json` (`rc=0`, `66.06s`):

- `total_live_fns`: **3,367**
- `total_selected_fns`: **2,000**
- Function status breakdown:
  - `auto_pure_lean`: **75** (`pure_lean_emitted_count=75`, `pure_lean_kernel_checked=true`, `pure_lean_kernel_ok=true`)
  - `auto_vc_discharged`: **20**
  - `auto_vc_failed`: **63**
  - `auto_monitor_invariant`: **266**
  - `needs_manual_lean`: **1,576**
- VC summary: `vcs_total=150`, `vcs_discharged=40`, `vcs_failed=110`, `vc_lean_kernel_checked=true`
- Gaps (`110`, all `B_internal`): `counterexample=73`, `opaque_abstraction=37`
- Gap ops: `SliceIndexChecked=39`, `IntCastChecked=27`, `SubChecked=18`, `ArrayIndexSignedChecked=13`, `NotNilChecked=6`, `AddChecked=3`, `FloorDiv=2`, `FloorMod=2`

## Per-Bug Scoring (`FIX-202`–`FIX-222`)

| ID | PR | Pre -> Fix | Submodule / Sev | Bug Class | Verdict | Fix-Delta | Unrelated Same-File Hits | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `FIX-202` | `#2870` | `v2.12.0 -> v2.12.1` | `storage` / P0 | `startup_crash_refusal` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | none | Missing/empty `schema_version` recovery logic; 0 hits in `schema.cr`. |
| `FIX-203` | `#2891` | `v2.12.0 -> v2.12.1` | `clustering_other` / P1 | `config_reload_corruption` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | `sweep_raw=9, sweep_stmt=109, verify_bugs=109` | Functional reload bug (`Config#apply` overwrote startup-only settings). `MT001`/`MT002` target tearing/collection races, not reloadability; 98/109 persisted at shifted lines (`455 -> 456`) in `v2.12.1` (11 dropped as a side effect of `reloadable: false` skipping startup-only ivars in `apply`). |
| `FIX-204` | `#2825` | `v2.12.0 -> v2.12.1` | `http_mgmt` / P0 | `destructive_api_bug` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | `sweep_raw=1, bug_hunt=1` | HTTP default exchange delete omission (`e.name.empty?`). Only unrelated `MT002` on `params` and `BUG003` on `bytesize`. |
| `FIX-205` | `#2888` | `v2.12.0 -> v2.12.1` | `federation_shovel` / P1 | `lock_blocking_hang` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | `sweep_stmt=4, verify_bugs=4` | **Direct `BUG004` miss**: `Shovel::Runner#pause` (`shovel/runner.cr:279-286`) held `@pause_lock` across `File.write`, `replicator.replace_file`, and `halt -> @source.stop/@destination.stop`. `BUG004` only fired on direct `yield` in `queue.cr:1219`. The 4 `MT001` hits (`@state`, `@error`, `@message_count`, `@retries`) are unrelated and all persisted at shifted lines in `v2.12.1`. |
| `FIX-206` | `#2928` | `v2.12.1 -> v2.13.0-beta.1` | `raft_replication` / P0 | `stalled_confirms_split_brain` | `MISSED` | `CROSS_MINOR_DEFERRED` | `check_gaps=1` | Distributed etcd liveness logic; only unrelated `A_external add_checked` in `parse_isr`. |
| `FIX-207` | `#2929` | `v2.12.1 -> v2.13.0-beta.1` | `raft_replication` / P0 | `stale_leader_isr_overwrite` | `MISSED` | `CROSS_MINOR_DEFERRED` | `check_gaps=2, auto_verify_gaps=1` | Fencing token compared lease ID vs create revision; only unrelated `lease_grant`/`read_headers` gaps (`MT000` in `clustering/controller.cr:73` is an unrelated `lease` alias warning). |
| `FIX-208` | `#2918` | `v2.12.1 -> v2.13.0-beta.1` | `amqp_client_channel` / P0 | `redos_broker_stall` | `MISSED` | `CROSS_MINOR_DEFERRED` | `check_gaps=2, auto_verify_gaps=1` | Algorithmic ReDoS backtracking; only unrelated `RkIterator#initialize` slice/add checks. |
| `FIX-209` | `#2923` | `v2.12.1 -> v2.13.0-beta.1` | `http_mgmt` / P1 | `exception_loop_stall` | `MISSED` | `CROSS_MINOR_DEFERRED` | none | Raising per item on unsupported columns; 0 hits in `http/controller.cr`. |
| `FIX-210` | `#2953` | `v2.12.1 -> v2.13.0-beta.1` | `mqtt` / P1 | `fips_startup_crash` | `MISSED` | `CROSS_MINOR_DEFERRED` | `bug_hunt=1, check_gaps=2` | MD5 filename hashing rejected in FIPS mode; only unrelated `BUG003` cast and `restore_index` `add_checked`. |
| `FIX-211` | `#2900` | `v2.12.1 -> v2.13.0-beta.1` | `auth_vhost` / P0 | `credential_leak_in_logs` | `MISSED` | `CROSS_MINOR_DEFERRED` | `sweep_raw=31, sweep_stmt=10, bug_hunt=1, verify_bugs=10, check_gaps=23, auto_verify_gaps=7` | Plaintext password logging; `RV001` in `send_not_implemented` flags discarded `Bool` from `send`, not credential logging. |
| `FIX-212` | `#2928` | `v2.12.1 -> v2.13.0-beta.1` | `raft_replication` / P1 | `handshake_retry_and_stale_conn` | `MISSED` | `CROSS_MINOR_DEFERRED` | none | Replication handshake retry/backoff and stale connection cleanup; 0 hits in `replication/{follower,client,server}.cr`. |
| `FIX-213` | `#2715` | `v2.12.1 -> v2.13.0-beta.1` | `federation_shovel` / P1 | `stop_during_start_race` | `MISSED` | `CROSS_MINOR_DEFERRED` | `sweep_raw=1, sweep_stmt=4, bug_hunt=1, verify_bugs=4, auto_verify_gaps=1` | Logical state-machine TOCTOU race (`stop_link?` checked before `prefetch`, then `state(State::Running)`). Tool emitted 4 unrelated `MT001` warnings on `@consumer_ex`, `@upstream_channel`, `@last_changed` plus `BUG003`/`IntCastChecked` at `link.cr:142`, but did not flag `@state`, `Link#state`, or `Link#stop`. |
| `FIX-214` | `#2879` | `v2.12.1 -> v2.13.0-beta.1` | `mqtt` / P2 | `stale_session_connection` | `MISSED` | `CROSS_MINOR_DEFERRED` | `sweep_raw=19, sweep_stmt=21, verify_bugs=21, check_gaps=59` | `Session#delete` did not spawn `client.close`; `RV001` at `session.cr:159` flags discarded `Bool` from `Session#close`, not missing client disconnect. |
| `FIX-215` | `#2880` | `v2.12.1 -> v2.13.0-beta.1` | `mqtt` / P2 | `filename_length_validation` | `MISSED` | `CROSS_MINOR_DEFERRED` | `check_gaps=1` | Client ID length validation vs filename limit; only unrelated `authenticate` `add_checked`. |
| `FIX-216` | `#2956` | `v2.12.1 -> v2.13.0-beta.1` | `auth_vhost` / P1 | `memory_leak` | `MISSED` | `CROSS_MINOR_DEFERRED` | `sweep_stmt=7, verify_bugs=7, check_gaps=23, auto_verify_gaps=2` | GC retention in closed `VHost` exchanges/queues; only unrelated `MT001`/`MT002`/VCGen hits. |
| `FIX-217` | `#2841` | `v2.12.1 -> v2.13.0-beta.1` | `other` / P3 | `log_severity_bug` | `MISSED` | `CROSS_MINOR_DEFERRED` | `sweep_raw=3, sweep_stmt=1, verify_bugs=1, auto_verify_gaps=2` | Log severity for invalid TLS PROXY headers; only unrelated `MT002` on `@tls_contexts` and `header_prefix?` slice checks. |
| `FIX-218` | `#2908` | `v2.12.1 -> v2.13.0-beta.1` | `http_mgmt` / P3 | `api_filter_bug` | `MISSED` | `CROSS_MINOR_DEFERRED` | `sweep_raw=1, check_gaps=3` | Consumers API name filter mismatch; only unrelated `RV001` and VCGen downcast/add checks. |
| `FIX-219` | `#2890` | `v2.12.1 -> v2.13.0-beta.1` | `http_mgmt` / P3 | `ui_dialog_bug` | `OUT_OF_SCOPE` | `OUT_OF_SCOPE` | none | Frontend JS/CSS/SHTML only. |
| `FIX-220` | `#2822` | `v2.12.1 -> v2.13.0-beta.1` | `amqp_client_channel` / P1 | `protocol_violation` | `MISSED` | `CROSS_MINOR_DEFERRED` | `sweep_raw=14, sweep_stmt=1, verify_bugs=1, check_gaps=65, auto_verify_gaps=15` | Active consumer tag reuse allowed instead of 530 `NOT_ALLOWED`; `RV001` at `channel.cr:440, 458` flags discarded `Bool` from `send`, not tag uniqueness. |
| `FIX-221` | `#2236` | `v2.12.1 -> v2.13.0-beta.1` | `mqtt` / P2 | `protocol_qos_violation` | `MISSED` | `CROSS_MINOR_DEFERRED` | `sweep_raw=26, sweep_stmt=23, verify_bugs=23, check_gaps=59` | QoS 0 upgraded to QoS 1; `RV001` at `broker.cr:136` flags discarded `Bool` from `publish`, not QoS clamping. |
| `FIX-222` | `#2919` | `v2.12.1 -> v2.13.0-beta.1` | `queue_lifecycle` / P3 | `filter_key_bug` | `MISSED` | `CROSS_MINOR_DEFERRED` | none | Synthetic `x-stream-offset` filter rejection; 0 hits in `filters/filter.cr`. |

## Key Tooling Takeaways from Series 2.12

1. **Interprocedural blocking-under-lock gap (`BUG004` on `FIX-205`)**: `Shovel::Runner#pause` held `@pause_lock` while calling `File.write`, `replicator.replace_file`, and `halt` (which calls `@source.stop` and `@destination.stop`). Extending `BUG004` to propagate blocking/I/O effects transitively through helper calls and filesystem I/O inside `synchronize` blocks would turn `FIX-205` into a direct catch.
2. **State-machine TOCTOU gap (`FIX-213`)**: `Federation::Upstream::Link` had an unguarded check-then-set race on `@state` across a yielding `prefetch` RPC. Because `@state` is not a multiword (>8-byte) ivar or mutable collection, `MT001`/`MT002` missed the actual buggy field while flagging adjacent fields (`@consumer_ex`, `@upstream_channel`, `@last_changed`).
3. **Rule-class mismatch dominates misses**: 18 of 20 in-scope misses are domain logic, protocol semantics, config reloadability, ReDoS, GC retention, FIPS crypto, credential logging, or distributed consensus/fencing bugs outside `crystal-verifier`'s current rule surface.
4. **High `sweep_stmt` / `verify-bugs` volume in `config.cr`**: `Config#apply`'s macro loop over all ivars generates `109` (`v2.12.0`) / `98` (`v2.12.1`) `MT001`/`MT002` `PROVEN_BUG` entries (~36–38% of the entire `verify-bugs` output). Note also that `verify-bugs` drops 11 `MT001` entries in `v2.12.1` as a side effect of `FIX-203` marking startup-only settings `reloadable: false`.
