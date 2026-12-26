# ST -> MT Corpus Benchmark Report

Generated from live Crystal 1.22.3 sweeps using `./scripts/run_mt_corpus.sh --all` with zero modifications to external target repositories.

- **Tool:** `crystal-verifier` (Teinaguard) with Blueprint A (Tricorder state-root witness clustering, `CanYield`-checked Crystal 1.22.3 fix recipes, line-insensitive SHA-256 baseline ratchet), Blueprint B (Swift 6 `SE-0414` region-based isolation), and Blueprint C (Meta RacerD `PreConcurrencyBoot` dominator filter, `ExecutionContext` scoping matrix, asymmetric lock-count Tier-1 promotion).
- **Raw baseline (`--ablation-raw`):** `--no-cluster --no-region-decay --no-boot-filter --no-context-filter`, writing `benchmarks/raw/<repo>.jsonl`.
- **Tuned mode:** all Blueprint A/B/C rules enabled, writing `benchmarks/tuned/<repo>.jsonl`.
- **Witness path completeness:** `0` empty `"file"` fields across all `1,428` raw and `489` tuned findings (`expanded_location` unwraps `Crystal::VirtualFile` macro expansions).

## 1. Corpus Setup

All 5 repositories were cloned locally under gitignored `tmp/corpus/<repo>` at pinned commit SHAs, installed via `shards install --without-development --ignore-crystal-version`, and swept with `no_codegen = true` under Crystal 1.22.3.

| Repo | Manifest | Pinned Commit SHA | Entrypoint | Types | Functions | Raw Time | Tuned Time | Status |
|---|---|---|---|---:|---:|---:|---:|---|
| `cloudamqp/lavinmq` | `targets/lavinmq.yml` | `22e14a3be8c2` | `src/lavinmq.cr` | 493 | 5,320 | 28s | 31s | Live (OK) |
| `iv-org/invidious` | `targets/invidious.yml` | `1ee5530ccedf` | `src/invidious.cr` (`-D skip_videojs_download`) | 223 | 2,132 | 22s | 23s | Live (OK) |
| `kemalcr/kemal` | `targets/kemal.yml` | `e9833bf866d8` | `examples/websocket-chat/app.cr` | 53 | 455 | 6s | 6s | Live (OK) |
| `martenframework/marten` | `targets/marten.yml` | `b5062e7c2331` | `src/marten_cli.cr` | 667 | 4,735 | 9s | 10s | Live (OK) |
| `mperham/sidekiq.cr` | `targets/sidekiq.yml` | `62468bdeb22c` | `examples/sidekiq.cr` | 36 | 262 | 4s | 4s | Live (OK) |

## 2. Raw vs. Tuned Compression & Rule Breakdown

| Repo | Raw | Tuned | Ratio | Reduction | Suppressed Sites | Asym Locks | Lazy Fixes | `Atomic` Fixes | `RWLock` Fixes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `lavinmq` | 857 | 224 | 3.83x | 73.9% | 629 | 25 | 9 | 83 | 12 |
| `invidious` | 124 | 23 | 5.39x | 81.5% | 79 | 0 | 0 | 4 | 0 |
| `kemal` | 81 | 30 | 2.70x | 63.0% | 24 | 1 | 1 | 11 | 0 |
| `marten` | 299 | 174 | 1.72x | 41.8% | 40 | 0 | 52 | 16 | 0 |
| `sidekiq` | 67 | 38 | 1.76x | 43.3% | 19 | 0 | 1 | 7 | 0 |
| **TOTAL** | **1,428** | **489** | **2.92x** | **65.8%** | **791** | **26** | **63** | **121** | **12** |

### Breakdown by Rule & Migration Tier

| Repo | Mode | `MT001` | `MT002` | `MT005` | `MT006` | `MT007` | `Tier1_ParallelBreakage` | `Tier3_CooperativeYield` |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `lavinmq` | Raw | 511 | 102 | 172 | 1 | 71 | 685 | 172 |
| `lavinmq` | Tuned | 197 | 17 | 3 | 1 | 6 | 221 | 3 |
| `invidious` | Raw | 51 | 73 | 0 | 0 | 0 | 124 | 0 |
| `invidious` | Tuned | 20 | 3 | 0 | 0 | 0 | 23 | 0 |
| `kemal` | Raw | 70 | 11 | 0 | 0 | 0 | 81 | 0 |
| `kemal` | Tuned | 26 | 4 | 0 | 0 | 0 | 30 | 0 |
| `marten` | Raw | 244 | 50 | 5 | 0 | 0 | 294 | 5 |
| `marten` | Tuned | 139 | 30 | 5 | 0 | 0 | 169 | 5 |
| `sidekiq` | Raw | 62 | 4 | 1 | 0 | 0 | 66 | 1 |
| `sidekiq` | Tuned | 35 | 2 | 1 | 0 | 0 | 37 | 1 |

Key compression highlights:
- `invidious` dropped `Video#@info` from 69 raw warnings to 1 clustered finding (`suppressed_sites_count=67`).
- `lavinmq` collapsed 170 raw `MT005` reentrant-lock findings on `DefinitionsStore#@definitions_lock` to 1 clustered finding (`suppressed_sites_count=169`), and 71 raw `MT007` contract violations to 6 state-root findings.
- `lavinmq` also surfaced 25 asymmetric lock gaps (`locks_on_write` non-empty, `locks_on_read` empty); `kemal` surfaced 1.
- Zero `MT003`/`MT004` findings fired on these 5 pinned snapshots after `ExecutionContext` and non-duplex OpenSSL filtering.

## 3. Manual Triage (123 Inspected Tuned Findings)

Up to 25 findings per repo were inspected directly against the corresponding source lines in `tmp/corpus/<repo>/`. Sampling strategy is noted per row so counts remain reproducible:

- `lavinmq` (n=25): 20 asymmetric `MT001` findings + all 3 `MT005` + 1 `MT006` + 1 `MT007` (`Channel#@unacked`).
- `invidious` (n=23): all 23 tuned findings.
- `kemal` (n=25): first 25 tuned findings (includes `RouteHandler#@cached_routes`, the 1 asymmetric lock finding).
- `marten` (n=25): first 20 tuned findings + all 5 `MT005` findings.
- `sidekiq` (n=25): first 22 tuned findings + both `MT002` + the 1 `MT005` finding.

| Repo | Inspected | `TP-Migration` | `TP-Cooperative` | `FP-BootOrMove` | `FP-WrapperOrAlias` | Combined TP Rate |
|---|---:|---:|---:|---:|---:|---:|
| `lavinmq` | 25 | 13 | 2 | 5 | 5 | 60.0% |
| `invidious` | 23 | 3 | 0 | 1 | 19 | 13.0% |
| `kemal` | 25 | 1 | 0 | 24 | 0 | 4.0% |
| `marten` | 25 | 7 | 3 | 13 | 2 | 40.0% |
| `sidekiq` | 25 | 6 | 1 | 4 | 14 | 28.0% |
| **TOTAL** | **123** | **30 (24.4%)** | **6 (4.9%)** | **47 (38.2%)** | **40 (32.5%)** | **36 / 123 (29.3%)** |

On the **asymmetric lock subset** across `lavinmq` (20 inspected) and `kemal` (1 inspected), precision was **13 / 21 (61.9%)** — far above the unranked pool, validating RacerD asymmetric lock promotion (Rule C3) as the highest-signal triage queue.

## 4. Top Real-World ST -> MT Bugs Discovered

All suggested fixes use valid Crystal 1.22.3 synchronization primitives (`Sync::Mutex`, `Sync::RWLock`, `Sync::Exclusive(T)`, `Sync::Shared(T)`, `Atomic(T)`).

### 1. `LavinMQ::AMQP::Client#@last_sent_frame` (`TP-Migration`, asymmetric lock)
- **Write witness:** `src/lavinmq/amqp/client.cr:306` in `#send` (holds `@write_lock`).
- **Conflict witness:** `src/lavinmq/amqp/client.cr:260` in `#received_from_socket` (`locks_on_read=[]`, `+2` suppressed sites).
- **Bug:** The write fiber updates `@last_sent_frame` inside `@write_lock.synchronize`, while the read fiber compares `@last_sent_frame + heartbeat_interval_ms.milliseconds < now` unlocked. Under `ExecutionContext::Parallel`, this is a data race on a multi-word/timestamp value.
- **Suggested Crystal 1.22.3 fix:** Store monotonic ticks in `Atomic(Int64)` (or read `@last_sent_frame` under `@write_lock.synchronize`).

### 2. `LavinMQ::MQTT::Client#@closed` (`TP-Migration`, asymmetric lock)
- **Write witness:** `src/lavinmq/mqtt/client.cr:557` in `#close` (holds `@state_lock`).
- **Conflict witness:** `src/lavinmq/mqtt/client.cr:73` in `#closed?` (`locks_on_read=[]`, `+3` suppressed sites).
- **Bug:** `#close` mutates `@closed` under `@state_lock`, while the `getter? closed` reader bypasses `@state_lock`.
- **Suggested Crystal 1.22.3 fix:** Replace `@closed` with `Atomic(Bool)` (with `:acquire`/`:release` ordering) or guard `#closed?` with `@state_lock.synchronize`.

### 3. `MFile#@capacity`, `MFile#@pos`, and `MFile#@size` (`TP-Migration`, asymmetric locks)
- **Write witnesses:** `src/lavinmq/mfile.cr:228` (`@capacity`), `:230` (`@pos`), `:229` (`@size`) in `#truncate_mapping` (holds `@mapping_lock`).
- **Conflict witnesses:** `src/lavinmq/mfile.cr:38#capacity` (`+3` suppressed), `:333#read` (`+11` suppressed), `:131#stat_file` (`+18` suppressed) — all with `locks_on_read=[]`.
- **Bug:** Resizing/truncating mutates mapping bounds under `@mapping_lock` while hot-path readers read `@size`, `@capacity`, and `@pos` unlocked — directly analogous to the `lavinmq#2085` pattern.
- **Suggested Crystal 1.22.3 fix:** Use `Atomic(Int64)` for lock-free single-word visibility where independent, or protect paired `(capacity, size, pos)` updates under `@mapping_lock.synchronize` (or `Sync::RWLock`).

### 4. `LavinMQ::AMQP::Queue#@exclusive_consumer` & `@single_active_consumer` & `@delayed_retry_queue` (`TP-Migration`, asymmetric locks)
- **Witnesses:**
  - `src/lavinmq/amqp/queue/queue.cr:995#tear_down` (`@consumers_lock`) vs `:548#has_exclusive_consumer?` (unlocked, `+3` suppressed).
  - `src/lavinmq/amqp/queue/queue.cr:1644#add_consumer` (`@consumers_lock`) vs `:337#single_active_consumer` (unlocked, `+1` suppressed).
  - `src/lavinmq/amqp/queue/queue.cr:749#init_retry_queue` (`@retry_queue_lock`) vs `:1770#purge_delayed` (unlocked, `+1` suppressed).
- **Suggested Crystal 1.22.3 fix:** Use `Atomic(Bool)` for `@exclusive_consumer`, and guard `@single_active_consumer` / `@delayed_retry_queue` reads with `@consumers_lock.synchronize` / `@retry_queue_lock.synchronize` respectively.

### 5. `LavinMQ::AMQP::Channel#@unacked` (`TP-Migration`, `MT007` contract breach)
- **Witness:** `src/lavinmq/amqp/channel.cr:62#unacked` (`+31` suppressed sites).
- **Bug:** Unsynchronized `getter unacked = Deque(Unack).new` exposes the internal deque directly, violating the `@unacked_lock` `guarded_by` contract in `targets/lavinmq.yml`.
- **Suggested Crystal 1.22.3 fix:** Return snapshots or wrap mutations and reads in `Sync::Exclusive(Deque(Unack))#lock` or `@unacked_lock.synchronize`.

### 6. `LavinMQ::AMQP::Client#@channels` (`TP-Cooperative`, `MT005`)
- **Witness:** `src/lavinmq/amqp/client.cr:478#close_channels` -> `Fiber.yield` at line `480` -> `@channels.clear` at line `482`.
- **Bug:** Yields every 512 closed channels between iterating `@channels.values` and calling `@channels.clear`, allowing concurrent fibers to observe or mutate `@channels` mid-teardown.
- **Suggested Crystal 1.22.3 fix:** Guard `@channels` updates with `Sync::Mutex#synchronize` (drain into a local array under the lock, then close and yield outside the lock).

### 7. `LavinMQ::Shovel::Runner#@state` (`TP-Migration`, asymmetric lock)
- **Write witness:** `src/lavinmq/shovel/runner.cr:291#resume` (holds `@pause_lock`).
- **Conflict witness:** `src/lavinmq/shovel/runner.cr:78#run` (unlocked write).
- **Suggested Crystal 1.22.3 fix:** Guard all `@state` transitions with `@pause_lock.synchronize` or `Sync::Exclusive(State)`.

### 8. `Kemal::RouteHandler#@cached_routes` (`TP-Migration`, asymmetric lock)
- **Write witness:** `src/kemal/route_handler.cr:134#cached_routes=` (holds `@cache_mutex`, with comment *"Setter is synchronized for thread-safety when specs reset the cache"*).
- **Conflict witness:** `src/kemal/route_handler.cr:130#cached_routes` (unlocked getter).
- **Suggested Crystal 1.22.3 fix:** Acquire `@cache_mutex.synchronize` inside `def cached_routes` as well (or use `Sync::Exclusive(LRUCache(String, Radix::Result(Route)))`).

### 9. `Invidious::HttpServer::StaticAssetsHandler::@@cached_files` & `@@current_cache_size` (`TP-Migration`)
- **Witnesses:**
  - `src/invidious/http_server/static_assets_handler.cr:77#flush_io_to_cache` vs `:121#clear_cache` (`MT002`, `+1` suppressed).
  - `src/invidious/http_server/static_assets_handler.cr:76#flush_io_to_cache` vs `:120#clear_cache` (`MT001`).
- **Bug:** Global class `Hash` and byte counter are mutated directly from HTTP request fibers with no lock. Under `ExecutionContext::Parallel`, concurrent `flush_io_to_cache` calls corrupt the `Hash` bucket array and lose cache-size updates.
- **Suggested Crystal 1.22.3 fix:** Wrap `@@cached_files` and `@@current_cache_size` together in `Sync::Exclusive` (or protect both with a single `Sync::Mutex#synchronize` / `Sync::RWLock`).

### 10. `Invidious::User::Cookies::@@secure` (`TP-Migration`)
- **Witnesses:** `src/invidious/user/cookies.cr:18#sid` vs `:39#prefs` (`+2` suppressed sites).
- **Bug:** Request handlers flip the process-global `@@secure` `Bool` to `false` when handling `.i2p` domains with no synchronization.
- **Suggested Crystal 1.22.3 fix:** Compute cookie `secure` per request as a local boolean instead of mutating `@@secure` (or use `Atomic(Bool)` if truly global state is intended).

### 11. `Marten::Asset::Engine#@loaded_manifests` & `Marten::@@{apps,env,root,routes,settings}` (`TP-Migration`, lazy memoization)
- **Witnesses:**
  - `src/marten/asset/engine.cr:42#loaded_manifests` (reads files via `File.read` inside `@loaded_manifests ||= ...` — `CanYield` I/O during lazy setup).
  - `src/marten.cr:61#apps`, `:118#env`, `:135#root`, `:147#routes`, `:157#settings` (all unguarded `@@x ||= ...`).
- **Suggested Crystal 1.22.3 fix:** Guard `CanYield` lazy initialization (`@loaded_manifests`) with fiber-aware `Sync::Mutex#synchronize` (avoid non-yielding spinlocks across I/O); guard `@@apps`/`@@env`/`@@root`/`@@routes`/`@@settings` with `Sync::Mutex#synchronize` or `Sync::Exclusive(T?)` if accessed concurrently before `Marten.setup` finishes.

### 12. `Sidekiq::Processor::@@worker_state`, `@@processed`, `@@failure`, and `#@done` (`TP-Migration` / `TP-Cooperative`)
- **Witnesses:**
  - `src/sidekiq/server/processor.cr:142#stats` vs `:149#stats` (`MT002` + `MT005` — inserts into shared `@@worker_state` hash, yields for the entire job, then deletes in `ensure`).
  - `src/sidekiq/server/processor.cr:132#fetch_counts` vs `:138#reset_counts` (`@@failure`) and `:137#reset_counts` (`@@processed`).
  - `src/sidekiq/server/processor.cr:34#terminate` vs `:76#fetch` (`@done`).
- **Suggested Crystal 1.22.3 fix:** Protect `@@worker_state` with `Sync::Mutex#synchronize` (or `Sync::Exclusive(Hash(...))`), replace `@@processed`/`@@failure` with `Atomic(Int64)`/`Atomic(Int32)` (or guard the read-and-reset pair under one `Sync::Mutex#synchronize` so counts stay consistent), and replace `@done` with `Atomic(Bool)`.

## 5. Remaining False-Positive Buckets & Next-Iteration CIR Improvements

1. **`FP-BootOrMove` — 47 / 123 (38.2%)**
   - **Uncalled test-reset helpers (22/25 in `kemal`):** `Kemal::Config#clear` (documented as spec-only) is never called from `examples/websocket-chat/app.cr`, yet it stays in the audit because removing the broad reachability drop kept all non-trivial methods alive.
     - *Next step:* Re-introduce a targeted reachability filter that excludes uncalled methods annotated/named like test resets (`#clear`/`#reset` on config singletons) when a closed-world `main` exists and `HTTP::Server#listen` dominates request serving, while still seeding `HTTP::Handler#call` and `Proc`/callback entrypoints.
   - **Boot/recovery methods inside broker classes (5/25 in `lavinmq`, 4/25 in `sidekiq`, 13/25 in `marten`):** `load!`, `load_state`, `load_from_disk`, `Sidekiq::Job.register`, and `Marten::CLI::*` class-macro DSL setters execute before instances/tables are published to concurrent workers.
     - *Next step:* Track object-publication dominance (constructor -> `load_from_disk` -> `register`/`spawn`) per class rather than only in top-level `<main>`.

2. **`FP-WrapperOrAlias` — 40 / 123 (32.5%)**
   - **Per-request / per-job DTOs (14/25 in `sidekiq`, 7 in `invidious`, 2 in `marten`):** `Sidekiq::Job`, `Video`, `ChannelVideo`, and `Marten::Template::Context` are allocated per job/request but conservatively marked escaped when passed to serialization, logging, or `yield` helpers.
     - *Next step:* Extend `EscapeAnalyzer` with ownership-preserving read-only serialization summaries (`to_json`, `from_json`, `Log.info`) and field-level escape tracking instead of whole-type tainting.
   - **Pool-checked-out resources (10/23 in `invidious`):** `HTTP::Client` instances are checked out exclusively from `DB::Pool`, so two fibers do not touch the same `HTTP::Client` simultaneously.
     - *Next step:* Model `DB::Pool#checkout`/`#using` exclusive borrow semantics as disconnected regions in `RegionIsolation`.
   - **Captured local `Mutex` protecting captured local container (`invidious` `NotificationJob#begin:to_notify`):** Both spawned fibers synchronize on the same local `notify_mutex`, but `RegionIsolation` does not yet track captured mutex-to-variable correlation across `spawn` closures.
     - *Next step:* Pair closure-captured `Mutex`/`Sync::Mutex` variables with the variables accessed inside their `.synchronize` blocks during `RegionIsolation`.
   - **`Sync::Exclusive(T)` block-argument delegation (`lavinmq` `Persister::Batch#@acks`) & private lock-holding helpers (`AMQP::Exchange#@federation_staged`, `AMQP::Queue#@staged_settings`, `MQTT::PacketIdLog#@mfile`):** `LockPropagation` missed a subset of multi-hop private helpers or `Sync::Exclusive(Batch)#lock { |batch| ... }` accesses.
     - *Next step:* Propagate `Sync::Exclusive(T)#lock` ownership onto the yielded block parameter type's field accesses and resolve 2-hop private helper locks before promoting asymmetric lock findings.
   - **Unresolved method name in `MT006` (`src/lavinmq/mqtt/session.cr:396#<unknown>`):** Improve `extract_method_from_msg` in `StToMtAuditor` so `LockGraph` messages preserve enclosing function names and lock pairs (`@client_lock -> @msg_store_lock`) in `state_root` and `witness_write.method`.
