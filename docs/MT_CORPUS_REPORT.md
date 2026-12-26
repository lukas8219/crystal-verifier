# Teinaguard Corpus Benchmark Report (`P7` -> `P8` -> `P9/P10` -> `P11/P12`)

Generated from live Crystal 1.22.3 + Lean 4 (`v4.16.0`) executions with zero modifications to `lean/`, `scripts/audit_axioms.sh`, or external target repositories (`tmp/corpus/<repo>`).

For the human review UI, AI-agent JSON/digest interface, persistent triage feedback memory, and scheduled daily CI workflow, see [`DAILY_CI_AND_AGENTS.md`](file:///home/antigravity/lukas8219/crystal-verifier/docs/DAILY_CI_AND_AGENTS.md).

## 1. Corpus Setup

All 5 repositories were cloned under gitignored `tmp/corpus/<repo>` at pinned commit SHAs, installed via `shards install --without-development --ignore-crystal-version`, and analyzed with `no_codegen = true` under Crystal 1.22.3.

| Repo | Manifest | Pinned Commit SHA | Entrypoint | Types | Functions | Raw Time | Tuned Time |
|---|---|---|---|---:|---:|---:|---:|
| `cloudamqp/lavinmq` | `targets/lavinmq.yml` | `22e14a3be8c2` | `src/lavinmq.cr` | 493 | 5,320 | 36s | 36s |
| `iv-org/invidious` | `targets/invidious.yml` | `1ee5530ccedf` | `src/invidious.cr` (`-D skip_videojs_download`) | 223 | 2,132 | 21s | 20s |
| `kemalcr/kemal` | `targets/kemal.yml` | `e9833bf866d8` | `examples/websocket-chat/app.cr` | 53 | 455 | 6s | 5s |
| `martenframework/marten` | `targets/marten.yml` | `b5062e7c2331` | `src/marten_cli.cr` | 667 | 4,735 | 10s | 9s |
| `mperham/sidekiq.cr` | `targets/sidekiq.yml` | `62468bdeb22c` | `examples/sidekiq.cr` | 36 | 262 | 4s | 4s |

## 2. Iteration Progression (`P7` -> `P8` -> `P9/P10`)

| Metric | `P7` | `P8` | `P9/P10` (Latest) |
|---|---:|---:|---:|
| Raw findings (all 5 repos) | 1,428 | 1,262 | **1,595** |
| Tuned findings (all 5 repos) | 489 | 304 | **332** |
| Raw -> Tuned compression ratio | 2.92x (65.8%) | 4.15x (75.9%) | **4.80x (79.2%)** |
| Empty witness `"file"` fields | — | 0 | **0** |
| Absolute `/home/...` witness paths | — | present in `kemal`/`sidekiq` | **0** (`infer_repo_dir` ancestor fix) |
| Cross-`spawn` false `MT006` cycle (`lavinmq`) | 1 | 1 | **0** (eliminated) |
| Asymmetric-lock findings (`lavinmq`) | 21 | 21 | **27** (new recall on init-once collections) |

Note: `P9` fixed a latent recall bug in [`StToMtAuditor`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/st_to_mt_auditor.cr) where in-place mutations on init-once collections (`@entries = {} of ...` mutated via `@entries[k] = v`) were skipped when `effectively_immutable?` was true. That surfaced real previously missed races (e.g., `Sidekiq::Server#@processors`, `LavinMQ::DefinitionsStore#@queues/@sessions`, `LavinMQ::Federation::UpstreamStore#@upstream_sets/@upstreams`, and `kemal` websocket-chat `<main>:messages` / `<main>:sockets`), explaining the modest `304 -> 332` tuned count alongside a higher **4.80x (79.2%)** raw-to-tuned compression ratio.

## 3. Tool 1 — ST -> MT Migration Auditor (`sweep` & `verify-bugs`)

### `sweep` Raw vs. Tuned Breakdown (`benchmarks/{raw,tuned}/*.jsonl`)

| Repo | Raw | Tuned | Ratio | Reduction | Suppressed Sites | Asym Locks | Lazy Fixes | `Atomic` Fixes | `RWLock` Fixes | Rules (Tuned) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| `lavinmq` | 973 | 166 | 5.86x | 82.9% | 643 | 27 | 8 | 65 | 14 | `MT001=135, MT002=22, MT005=3, MT007=6` |
| `invidious` | 116 | 13 | 8.92x | 88.8% | 0 | 0 | 0 | 4 | 0 | `MT001=12, MT002=1` |
| `kemal` | 84 | 11 | 7.64x | 86.9% | 13 | 0 | 1 | 5 | 0 | `MT001=8, MT002=3` |
| `marten` | 368 | 122 | 3.02x | 66.8% | 40 | 0 | 46 | 4 | 2 | `MT001=102, MT002=15, MT005=5` |
| `sidekiq` | 54 | 20 | 2.70x | 63.0% | 5 | 0 | 1 | 5 | 0 | `MT001=17, MT002=2, MT005=1` |
| **TOTAL** | **1,595** | **332** | **4.80x** | **79.2%** | **701** | **27** | **56** | **83** | **16** | `Tier1=323, Tier3=9` |

### `verify-bugs` Bounded 2-Fiber Interleaving Simulator

Runs deterministic BFS over up to `MAX_STATES = 4096` states (`MAX_STEPS_PER_FIBER = 24`) per witness pair in [`InterleavingSimulator`](file:///home/antigravity/lukas8219/crystal-verifier/src/verification/interleaving_simulator.cr):

| Repo | `PROVEN_BUG` | `REFUTED_SAFE` | `NEEDS_TRIAGE` | Proven Bug Classes |
|---|---:|---:|---:|---|
| `lavinmq` | 161 | 4 | 1 | `DATA_RACE=127, COLLECTION_CORRUPTION=25, LOST_UPDATE=8, TOCTOU_YIELD=1` |
| `invidious` | 13 | 0 | 0 | `DATA_RACE=11, LOST_UPDATE=1, COLLECTION_CORRUPTION=1` |
| `kemal` | 11 | 0 | 0 | `DATA_RACE=9, LOST_UPDATE=1, COLLECTION_CORRUPTION=1` |
| `marten` | 121 | 1 | 0 | `DATA_RACE=105, COLLECTION_CORRUPTION=12, TOCTOU_YIELD=4` |
| `sidekiq` | 20 | 0 | 0 | `DATA_RACE=15, LOST_UPDATE=2, COLLECTION_CORRUPTION=2, TOCTOU_YIELD=1` |

#### Concrete Verified Interleaving Traces (Examples)

- **`lavinmq` — `PROVEN_LOST_UPDATE` on `LavinMQ::AMQP::Client#@_stats_buffered`** (`src/lavinmq/amqp/client.cr:39`, 5 states, 4 steps):
  1. `[F1] Read(@_stats_buffered)` in `_stats_resize`
  2. `[F2] Read(@_stats_buffered)` in `update_rates`
  3. `[F1] WriteRmw(@_stats_buffered)` in `_stats_resize`
  4. `[F2] WriteRmw(@_stats_buffered)` in `update_rates` (clobbers F1)
- **`invidious` — `PROVEN_LOST_UPDATE` on `Invidious::HttpServer::StaticAssetsHandler::@@current_cache_size`** (`src/invidious/http_server/static_assets_handler.cr:76`, 5 states, 4 steps): two fibers read `@@current_cache_size` in `flush_io_to_cache` before committing overlapping RMW updates.
- **`sidekiq` — `PROVEN_LOST_UPDATE` on `Sidekiq::Processor::@@failure`** (`src/sidekiq/server/processor.cr:146`, 12 states, 6 steps): both fibers yield at `processor.cr:144` and interleave read/modify/write updates to `@@failure` in `stats`.
- **`lavinmq` — `REFUTED_SAFE` (4 pairs):** `AMQP::Channel#@unacked`, `AMQP::Consumer#@has_capacity`, `MQTT::Client#@socket`, and `MQTT::Session#@metadata_username` preserved mutual exclusion across all reachable 2-fiber interleavings (4 to 13 states explored).

## 4. Tool 2 — Static Bug Hunter (`bug-hunt`) & Zero-Lean Auto Formal Verification (`auto-verify`)

### `bug-hunt` Post-Polish Results (`BUG001`–`BUG005`)

Post-polish filters eliminated ternary-guard FPs (`lavinmq/src/lavinmq/queue_stats.cr:27`), `Crystal::SizeOf` divisor FPs (`lavinmq/src/lavinmq/message_store.cr:292,1049`), Crystal block `yield` FPs (`BUG004` dropped `7 -> 2` in `lavinmq`), and `String#%` formatting FPs (`marten` `BUG001` dropped `22 -> 2`).

| Repo | Total | `BUG001` | `BUG002` | `BUG003` | `BUG004` | `BUG005` |
|---|---:|---:|---:|---:|---:|---:|
| `lavinmq` | 15 | 4 | 9 | 0 | 2 | 0 |
| `invidious` | 14 | 0 | 13 | 1 | 0 | 0 |
| `kemal` | 0 | 0 | 0 | 0 | 0 | 0 |
| `marten` | 128 | 2 | 126 | 0 | 0 | 0 |
| `sidekiq` | 5 | 0 | 5 | 0 | 0 | 0 |

Selected verified real-world hits:
- **`BUG004` (`lavinmq`):** `src/lavinmq/amqp/queue/queue.cr:1232#drop_overflow` and `src/lavinmq/broker_service.cr:109#start` — both invoke `Fiber.yield` while holding `@msg_store_lock` / `@lock`.
- **`BUG003` (`invidious`):** `src/invidious/yt_backend/socks_proxy.cr:112#request_connect` — unguarded narrowing cast `port.to_u16` from `Int32` to `UInt16`.
- **`BUG001` (`lavinmq`):** `src/lavinmq/amqp/queue/queue.cr:827,833#calculate_retry_delay` (`cap // mult`, `cap // delay`) and `src/lavinmq/stat_log.cr:127,136` (`@capacity`).
- **`BUG001` (`marten`):** `src/marten/cli/spinner.cr:66#refresh_spinner` and `src/marten/handlers/concerns/request_forgery_protection.cr:119#mask_cipher_secret` (`size`).

### `auto-verify` Formal Coverage Matrix (Zero Manual Lean, Real Lean 4 `v4.16.0` Kernel)

Executed with `--max-fns 100 --max-vcs 40` emitting certificates into temporary dirs outside protected `lean/` and checking them with `lake env lean`. **Zero `[unknown]` Lean syntax or typeclass errors** occurred across all 5 repositories, and **every emitted `AutoPure.lean` passed Lean 4 kernel checking (`pure_lean_kernel_ok = true`)**.

| Repo | Live Fns | Selected | `auto_pure_lean` (kernel OK) | `auto_vc_discharged` | `auto_vc_failed` | `auto_monitor_invariant` | `needs_manual_lean` | Auto-Covered | VCs (Total/OK/Fail) | Unknowns | Time |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|
| `lavinmq` | 4,522 | 100 | 0 (`-`) | 11 | 13 | 4 | 72 | **15%** (15/100) | 40 / 22 / 20 | 0 | 19s |
| `invidious` | 1,176 | 100 | 46 (`true`) | 11 | 13 | 0 | 30 | **57%** (57/100) | 40 / 18 / 22 | 0 | 21s |
| `kemal` | 275 | 100 | 2 (`true`) | 3 | 13 | 0 | 82 | **5%** (5/100) | 20 / 5 / 15 | 0 | 8s |
| `marten` | 3,923 | 100 | 75 (`true`) | 11 | 11 | 0 | 3 | **86%** (86/100) | 40 / 23 / 17 | 0 | 11s |
| `sidekiq` | 192 | 100 | 0 (`-`) | 2 | 19 | 0 | 79 | **2%** (2/100) | 35 / 4 / 31 | 0 | 7s |

Selected real-world Lean 4 `bv_decide` counterexamples:
- **`lavinmq` — `FloorDiv` `INT_MIN // -1` overflow:**
  - `src/lavinmq/amqp/queue/queue.cr:827#calculate_retry_delay`: `mult = 0xffffffff#32, cap = 0x80000000#32`
  - `src/lavinmq/amqp/queue/queue.cr:833#calculate_retry_delay`: `delay = 0xffffffff#32, cap = 0x80000000#32`
  - `src/lavinmq/message_store.cr:512#avg_bytesize`: `size = 0xffffffff#32, bytesize = 0x80000000#32`
- **`invidious` — `IntCastChecked` narrowing/signedness:**
  - `lib/pg/src/pg/result_set.cr:156` (`PG::ResultSet#safe_read`): `col_bytesize = 0xffffffffffffffff#64`
  - `src/invidious/channels/about.cr:178` (`get_about_info`): `x = 0xffffffff00000001#64`
  - `src/invidious/helpers/utils.cr:25` (`decode_length_seconds`): `x = 0xffffffff00000001#64`
- **`marten` — `FloorMod` div-by-zero & `IntCastChecked`:**
  - `src/marten/cli/spinner.cr:66#refresh_spinner`: `b = 0x00000000#32`
  - `src/marten/handlers/concerns/request_forgery_protection.cr:119#mask_cipher_secret`: `b = 0x00000000#32`
  - `src/marten/conf/global_settings/database.cr:176#port=`: `__arg10 = 0xffffffff00000001#64`
- **`kemal` — `IntCastChecked` / `SubChecked` / `AddChecked`:**
  - `src/kemal/file_upload.cr:33#initialize`: `x = 0xffffffffffffffff#64`
  - `src/kemal.cr:117#wait_for_in_flight_requests`: `remaining = 0x00000000#32, b = 0x80000000#32`

## 5. Daily CI End-to-End Smoke Test (`sidekiq`)

Running [`scripts/daily_ci_audit.sh`](file:///home/antigravity/lukas8219/crystal-verifier/scripts/daily_ci_audit.sh) on `sidekiq` (`--max-fns 50 --max-vcs 25`, real Lean enabled) produced all human and AI-agent artifacts cleanly with `0` unknown VC gaps:
- `report.sarif` (64 KB, SARIF 2.1.0, `41` results)
- `report.html` (88 KB, self-contained interactive dashboard, `41` cards)
- `report.md` / `agent_digest.md` (16 KB)
- `agent.json` (109 KB, `41` findings) & `agent_digest.json` (12 KB, `41` active findings)
- `auto_verify.json` (43 KB, `3/50` auto-covered, `21` failed VCs) + `lean_certs/`

## 6. Remaining Gaps & Next Opportunities

1. **`NotNilChecked` opaque counterexamples in `sidekiq`:** Lean `bv_decide` reports `BitVec.ofBool opt_val.isSome = 0x0#1` as a potentially spurious abstracted variable when no dominating non-nil guard exists; improving `VCGen`'s counterexample phrasing for `Option Unit` will make those messages cleaner for human reviewers.
2. **Owner-locked/boot-phase remaining noise:** `kemal` (`Kemal::Config#@*`, `RouteHandler#@registered_methods`), `invidious` (`Config*` DTOs), `lavinmq` (`Raft::Core` remaining methods), and `marten` (macro DSL setup fields) remain good targets for future `agent-digest` + feedback-driven refinement.
3. **Full-repo formal coverage scaling:** Current `auto-verify` capped at `--max-fns 100 --max-vcs 40` ran in 7s–21s per repo. Batching VC checks across parallel `lake env lean` invocations would let CI expand coverage beyond the top 100 prioritized functions.
