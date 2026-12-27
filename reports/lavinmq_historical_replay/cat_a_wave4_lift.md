# Wave 4 Category A Static Analyzers Lift Report (`BUG010`–`BUG013`)

- **Base branch (`Wave 3b`):** `improve-generalist-static-rules` (`8c219de2`, rules at `c2a44c3a`)
- **Feature branch (`Wave 4`):** `feat/cat-a-static-analyzers` (Commit 1 `src/` + `spec/`: `0824817af9c8db0e60627fcabbab15311aba4ff5`)
- **Outputs:** `/tmp/lavinmq-replay/after_cat_a_outputs/`
- **Target refs replayed (9):** `v2.9.2`, `v2.9.3`, `v2.10.7`, `v2.11.0`, `v2.11.1`, `v2.11.2`, `v2.12.1`, `v2.13.0-beta.1`, `main` (`22e14a3be8c2bf6c35dc084bc1844d863060b230`)
- **Generalism constraint:** Strictly domain-free Crystal rules (`git diff improve-generalist-static-rules -- src/ spec/ lean/ | grep '^+' | grep -iE 'lavinmq|amqp|mqtt|vhost|dead.?letter|shovel|federation|mfile|raft'` → **0 matches**; zero matches across the 4 new analyzers and specs as well). No `.github/workflows/` or `lean/` edits; no commits/PRs/issues on `cloudamqp/lavinmq`; no AI attribution.

---

## 1. Rules Integrated & Generalist Precision Tuning

All four analyzers are dispatched from `BugHunter#hunt` (respecting `--rules` / `enabled_rules`), share `ExecutionContextResult`, `skip_file?`, `normalize_file`, SHA-256 fingerprinting, and unified state-root clustering, and are ranked in `CLI.digest_signal_rank` (`BUG010`/`BUG013` rank 7, `BUG011`/`BUG012` rank 8):

- **`BUG010` (`ResourceLeakAnalyzer`)** — `UNBOUNDED_RESOURCE_HASH_CACHE`, `UNCLOSED_RESOURCE`, `RESOURCE_OVERWRITE_WITHOUT_CLOSE`, `PARTIAL_INIT_RESOURCE_LEAK`, `UNCHECKED_SPAWN_LOOP`.
- **`BUG011` (`ToctouAnalyzer`)** — `TOCTOU_CHECK_OUTSIDE_LOCK`, `TOCTOU_CHECK_YIELD_MUTATE`, `SPLIT_ATOMIC_UPDATE`.
- **`BUG012` (`CollectionSafetyAnalyzer`)** — `UNCHECKED_KEY_LOOKUP`, `UNCHECKED_EMPTY_COLLECTION`.
- **`BUG013` (`LockEscapeAnalyzer`)** — `lock_escape` (local post-lock use and direct return of references extracted under a lock for fields with invalidating mutators).

### Strictly Generalist FP Tuning Applied During Wave 4 Integration

Based on the initial `main` precision check (`153` findings: `BUG010=15`, `BUG011=71`, `BUG012=63`, `BUG013=4`), three strictly generalist Crystal-semantics guards were added with regression specs:

1. **`BUG011` (`ToctouAnalyzer`):** Skip unconditional `SPLIT_ATOMIC_UPDATE` pairs when both ops are commutative counter updates (`Atomic#add`/`sub` → `Atomic#add`/`sub`) with no conditional branch between them. Dropped `main` `BUG011` volume **`71 → 34` (`-37`, `-52.1%`)**, eliminating all 31 `DeletedVHostStats#add` FPs plus relaxed counter pairs while keeping all 20 `high`-severity findings.
2. **`BUG012` (`CollectionSafetyAnalyzer`):** Index `@ivar` assignments initialized exclusively with a `Hash(...).new { ... }` default block (removed conservatively if reassigned without a default block), skipping `UNCHECKED_KEY_LOOKUP` on those ivars. Removed `Replication::Client#@files` lookup FP on `main` (`63 → 62`; verified empirically that Crystal's `Hash.new(default_value)` and `Hash.new(initial_capacity: N)` are indistinguishable in current CIR, so only default-block hashes are suppressed).
3. **`BUG013` (`LockEscapeAnalyzer`):** Treat `Hash#keys` and `Hash#values` as fresh-`Array` copies inside `synchronize` (removed `AMQP::Channel#consumers` at `channel.cr:31`; the clustered root shifted to `channel.cr:845`, keeping `main` at `4`).

---

## 2. Verification Gates (`crystal-verifier`)

| Gate | Result |
|---|---|
| `crystal tool format --check src/ spec/` | **PASS** |
| `make bin/crystal-verifier` | **PASS** |
| Full spec suite (all 34 files, run in 3 sequential batches due to 10-min single-command timeout) | **PASS** (`274 examples, 0 failures, 0 errors, 0 pending`: `49` bug-hunt/Cat-A + `198` core/reporting/verification + `27` `st_to_mt_snr`) |
| `make lean` | **PASS** (`Build completed successfully`) |
| `make audit-axioms` | **PASS** (`lean4checker --fresh`, strict axiom whitelist, AST scan, non-vacuity witnesses, 29 modules) |
| `make audit-negative` | **PASS** (all 6 adversarial soundness traps rejected) |
| Added-line domain-term check (`src/`, `spec/`, `lean/`) | **PASS** (`0` matches) |
| Protected dirs diff (`.github/`, `lean/` vs `improve-generalist-static-rules`) | **PASS** (empty) |

---

## 3. Target Category A Scoring (22 Bugs) & Fix-Delta Verification

| ID | Sev | Transition | Rule | Wave 3b | Wave 4 | Fix-Delta | Evidence |
|---|---|---|---|---|---|---|---|
| **`FIX-017`** | P0 | `v2.9.2 -> v2.9.3` | `BUG013` | `MISSED` | **`CAUGHT_DIRECT`** | **`CONFIRMED_DISAPPEARED`** | `v2.9.2`: `lock_escape` at `src/lavinmq/amqp/queue/queue.cr:790` (`expire_msg`, `msg = @msg_store_lock.synchronize { @msg_store[sp] }` used in `@dead_letter.route`); `v2.9.3`: **0** `BUG013` hits in `queue.cr`. |
| **`FIX-067`** | P0 | `v2.10.7 -> v2.11.0` | `BUG010` | `MISSED` | **`CAUGHT_DIRECT`** | **`CONFIRMED_DISAPPEARED`** | `v2.10.7`: `UNBOUNDED_RESOURCE_HASH_CACHE` (`high`) at `src/lavinmq/mqtt/retain_store.cr:18` (`initialize`, `@files = Hash.new { File.new(...) }`); `v2.11.0`: **0** hits on `@files`. |
| `FIX-077` | P0 | `v2.10.7 -> v2.11.0` | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | `BUG013` did not fire on `basic.get`/`read`/`stream` in `v2.10.7` (only on post-refactor `queue.cr:1555` in `v2.11.0`). |
| **`FIX-089`** | P2 | `v2.10.7 -> v2.11.0` | `BUG010` | `MISSED` | **`CAUGHT_DIRECT`** | **`CONFIRMED_DISAPPEARED`** | `v2.10.7`: `UNCLOSED_RESOURCE` (`medium`) at `src/lavinmq/amqp/queue/priority_queue.cr:73` (`migrate_from_single_store`, `old_store = MessageStore.new(...)` with no `ensure old_store.close`); `v2.11.0`: **0** hits (wrapped in `ensure` by `#2660`). |
| `FIX-095` | P0 | `v2.10.7 -> v2.11.0` | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | `BUG013` did not flag `time_to_message_expiration`/`redeliver_message`/`purge` in `v2.10.7`; `BUG011` hits in `queue.cr` are distinct sites. |
| **`FIX-127`** | P2 | `v2.10.7 -> v2.11.0` | `BUG012` | `MISSED` | **`CAUGHT_DIRECT`** | **`CONFIRMED_DISAPPEARED`** | `v2.10.7`: `UNCHECKED_KEY_LOOKUP` (`high`) at `src/lavinmq/amqp/argument/dead_lettering.cr:52` (`cycle?`, `xdeath["reason"]`); `v2.11.0`: **0** hits on `cycle?`. |
| `FIX-128` | P3 | `v2.10.7 -> v2.11.0` | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | Zero `BUG010`–`BUG013` hits on `src/lavinmq/auth/jwt/jwks_fetcher.cr`. |
| `FIX-147` | P2 | `v2.11.0 -> v2.11.1` | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | `BUG011` flagged `deliver_loop:81` (`@closed` across `wait_for_queue_ready`) in both `v2.11.0` and `v2.11.1`, not the `standby_consumer?` wait leak. |
| `FIX-163` | P2 | `v2.11.1 -> v2.11.2` | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | Zero `BUG010`–`BUG013` hits on `src/lavinmq/config.cr` / `src/lavinmq/log_backend.cr`. |
| `FIX-213` | P1 | `v2.12.1 -> v2.13.0-beta.1` | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | Zero `BUG010`–`BUG013` hits on `src/lavinmq/federation/link.cr`. |
| `OPEN-009` | P2 | `main` (open) | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_OPEN` | `BUG011` flagged `should_start_expire_fiber?:479` (which rescues `MessageStore::Error`), not `ensure_expire_fiber`. |
| `MAN-006` | P2 | `main` (open) | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_OPEN` | Zero `BUG010`–`BUG013` hits on `src/lavinmq/mfile.cr`. |
| `MAN-011` | P2 | `main` (open) | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_OPEN` | Hits on `queue.cr`/`message_store.cr` are distinct methods, not `purge_all` `@bytesize` leak, `@unacked_count` vs `purge`, or `Deduper`. |
| **`MAN-030`** | P1 | `main` (open) | `BUG012` | `MISSED` | **`CAUGHT_DIRECT`** | `NOT_APPLICABLE_OPEN` | `UNCHECKED_KEY_LOOKUP` (`high`) at `src/lavinmq/amqp/argument/dead_lettering.cr:242` (`update_x_death`, `xd["count"]`). |
| `MAN-033` | P1 | `main` (open) | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_OPEN` | Zero `BUG010`–`BUG013` hits on `src/lavinmq/deduplication.cr`. |
| **`MAN-034`** | P1 | `main` (open) | `BUG012` | `MISSED` | **`CAUGHT_DIRECT`** | `NOT_APPLICABLE_OPEN` | `UNCHECKED_EMPTY_COLLECTION` (`high`) at `src/lavinmq/amqp/exchange/exchange.cr:407` (`should_delay_message?`, `x_deaths.first`). |
| `MAN-037` | P2 | `main` (open) | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_OPEN` | `BUG011` flagged `deliver_loop:94` (`@closed` before line 95 re-check), not `@unacked`/`@prefetch_count`/`@has_capacity`. |
| **`MAN-077`** | P2 | `main` (open) | `BUG012` | `MISSED` | **`CAUGHT_DIRECT`** | `NOT_APPLICABLE_OPEN` | `UNCHECKED_KEY_LOOKUP` (`high`) at `src/lavinmq/http/controller/definitions.cr:24` (`context.request.headers["Content-Type"]`). |
| `MAN-081` | P3 | `main` (open) | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_OPEN` | Zero `BUG010`–`BUG013` hits on `src/lavinmq/http/controller/logs.cr`. |
| `MAN-083` | P3 | `main` (open) | — | `MISSED` | `MISSED` | `NOT_APPLICABLE_OPEN` | Zero `BUG010`–`BUG013` hits on `src/lavinmq/http/controller/permissions.cr`. |
| **`MAN-084`** | P3 | `main` (open) | `BUG012` | `MISSED` | **`CAUGHT_DIRECT`** | `NOT_APPLICABLE_OPEN` | `UNCHECKED_KEY_LOOKUP` (`high`) at `src/lavinmq/http/controller.cr:172` (`redirect_back`, `context.request.headers["Referer"]`). |
| **`MAN-094`** | P3 | `main` (open) | `BUG010` | `MISSED` | **`CAUGHT_DIRECT`** | `NOT_APPLICABLE_OPEN` | `PARTIAL_INIT_RESOURCE_LEAK` (`medium`) at `src/lavinmq/mqtt/packet_id_log.cr:218` (`load`, `mfile` unclosed if `scan` raises). |

- **Bonus cluster hit (not counted in Wave 4 totals below):** `OPEN-059` (P3, `main`, `src/lavinmq/definitions.cr:118`, `e["internal"].as_bool`) is clustered inside `BUG012` `LavinMQ::DefinitionsImporter#e[]` (`definitions.cr:103`, `suppressed_sites_count=7`).

### Prior `BUG001`–`BUG005` Regression Check

**0 regressions.** On all 6 tags shared with Wave 3b (`v2.9.2`, `v2.10.7`, `v2.11.0`, `v2.11.1`, `v2.12.1`, `main`), the `BUG001`–`BUG005` finding sets (`rule_id`, `file`, `line`, `fingerprint`) are **byte-for-byte identical**:
- `v2.9.2`: `45` findings (`identical`)
- `v2.10.7`: `55` findings (`identical`)
- `v2.11.0`: `54` findings (`identical`)
- `v2.11.1`: `54` findings (`identical`)
- `v2.12.1`: `60` findings (`identical`, `FIX-205` `shovel/runner.cr:289` `BUG004` intact)
- `main`: `71` findings (`identical`, `MAN-076` `parameters.cr:176,:183`, `MAN-080` `vhost-limits.cr:27`, `MAN-082` `channels.cr:41` intact)
- *(Note: `v2.11.3` and `v2.12.0` were outside the 9-tag Wave 4 list; on `v2.11.2`, `FIX-172` at `shovel/runner.cr:234` and `FIX-182` at `http/controller/queues.cr:200` remain detected as expected.)*

---

## 4. Corpus-Level Recall Lift (`n=387`: `359` Crystal-scope, `341` compat)

| Cohort | Before `D`/`P` (`D+P`) | Wave 3b `D`/`P` (`D+P`) | Wave 4 `D`/`P` (`D+P`) | Direct % (Scope) | D+P % (Scope) | Direct % (Compat) | D+P % (Compat) |
|---|---|---|---|---|---|---|---|
| **Upstream Fixed** (`225` / `204` / `186`) | `7`/`5` (`12`) | `10`/`6` (`16`) | **`14`/`6` (`20`)** | `3.43 -> 4.90 -> 6.86%` | `5.88 -> 7.84 -> 9.80%` | `3.76 -> 5.38 -> 7.53%` | `6.45 -> 8.60 -> 10.75%` |
| **Manual Audit** (`99` / `98` / `98`) | `17`/`10` (`27`) | `19`/`10` (`29`) | **`24`/`10` (`34`)** | `17.35 -> 19.39 -> 24.49%` | `27.55 -> 29.59 -> 34.69%` | `17.35 -> 19.39 -> 24.49%` | `27.55 -> 29.59 -> 34.69%` |
| **Open Upstream** (`63` / `57` / `57`) | `3`/`2` (`5`) | `3`/`2` (`5`) | `3`/`2` (`5`) | `5.26 -> 5.26 -> 5.26%` | `8.77 -> 8.77 -> 8.77%` | `5.26 -> 5.26 -> 5.26%` | `8.77 -> 8.77 -> 8.77%` |
| **ALL COMBINED** (`387` / `359` / `341`) | `27`/`17` (`44`) | `32`/`18` (`50`) | **`41`/`18` (`59`)** | `7.52 -> 8.91 -> 11.42%` | `12.26 -> 13.93 -> 16.43%` | `7.92 -> 9.38 -> 12.02%` | `12.90 -> 14.66 -> 17.30%` |

- **Fixed `CAUGHT_DIRECT` Fix-Delta:** **`14/14` (`100.0%`) `CONFIRMED_DISAPPEARED`** (`7` baseline + `3` Wave 3b + `FIX-017`, `FIX-067`, `FIX-089`, `FIX-127`).

---

## 5. Volume Across All 9 Replayed Tags (`bug_hunt.jsonl`)

| Tag | Total | `BUG001` | `BUG002` | `BUG003` | `BUG004` | `BUG005` | `BUG010` | `BUG011` | `BUG012` | `BUG013` |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `v2.9.2` | 150 | 1 | 5 | 28 | 11 | 0 | 14 | 15 | 73 | 3 |
| `v2.9.3` | 170 | 1 | 5 | 29 | 13 | 0 | 14 | 20 | 86 | 2 |
| `v2.10.7` | 186 | 0 | 5 | 36 | 14 | 0 | 8 | 21 | 100 | 2 |
| `v2.11.0` | 187 | 0 | 5 | 37 | 12 | 0 | 6 | 25 | 100 | 2 |
| `v2.11.1` | 187 | 0 | 5 | 37 | 12 | 0 | 6 | 25 | 100 | 2 |
| `v2.11.2` | 188 | 2 | 5 | 37 | 12 | 0 | 6 | 24 | 100 | 2 |
| `v2.12.1` | 168 | 4 | 5 | 36 | 15 | 0 | 6 | 35 | 65 | 2 |
| `v2.13.0-beta.1` | 186 | 3 | 6 | 44 | 18 | 0 | 15 | 34 | 62 | 4 |
| `main` | 186 | 3 | 6 | 44 | 18 | 0 | 15 | 34 | 62 | 4 |

---

## 6. Honest Precision Audit on `main` (Up to 20 Sampled Findings per Rule)

| Rule | Total (`main`) | Sampled | TP / Real Risk | Low-Impact / Technical | FP / Benign | Honest Notes |
|---|---:|---:|---:|---:|---:|---|
| **`BUG010`** | 15 | 15 | 4 | 5 | 6 (`40.0%` FP) | TPs: `MAN-094` (`packet_id_log.cr:218`), `mqtt/retain_store.cr:25`, `clustering/raft_runner.cr:18`, `clustering/replication/client.cr:115` (FD-pressure risk). 5 low-impact startup partial-init leaks (`broker_service.cr:38,39`, `definitions_store.cr:27`, `server.cr:51`, `vhost.cr:294`). 6 FPs: `@ivar = local = new` (`broker_service.cr:97–99`), `Atomic#set` transfer (`clustering/runner.cr:35`), one-shot `init_msg_store` (`stream.cr:141`), socket-EOF loop (`transport.cr:261`). |
| **`BUG011`** | 34 *(down from 71)* | 20 *(all `high`)* | 0 confirmed target bugs | 6–8 latent | 12–14 (`~60–70%` FP/benign) | Cut volume `-52.1%` via commutative `Atomic#add`/`sub` guard. Remaining top-20 noise: `7` macro-generated `_stats_resize` hits, `dead_lettering.cr:61` intentional best-effort reset, `consumer.cr:94` (re-checked on line 95 immediately after), `should_start_expire_fiber?:479` (rescues `MessageStore::Error`), `definitions_store.cr:384` (boot-time `load!`). Recommend prioritizing `BUG011` as a lower-confidence review hint unless refined with re-check lookahead and init/boot awareness. |
| **`BUG012`** | 62 | 20 *(first 20 `high`)* | 3 (`MAN-030`, `MAN-034`, `definitions.cr:255`) | 0 | 17 (`85.0%` FP in first 20; full 62 includes `MAN-077`, `MAN-084`, and `OPEN-059` cluster) | High-value real hits (`FIX-127`, `MAN-030`, `MAN-034`, `MAN-077`, `MAN-084`, `definitions.cr:255`), but first-20 precision is hurt by: field-level `Hash.new { ... }` initializers (`@bindings` ×3) that don't appear as `ivar_assign` in `fn.body`, `Hash.new(default_value)` indistinguishable from `initial_capacity: N` in CIR (`@follower_addresses`), `hsh.keys.sort!.map { hsh[k] }` (`binding_key.cr:16`), aliased `size = @ring.size; return if size.zero?` (`consistent_hasher.cr:34`), and invariant-protected segment maps (`stream_message_store.cr` ×5, `delayed_message_store.cr`). |
| **`BUG013`** | 4 | 4 | 0 on `main` *(caught P0 `FIX-017` on `v2.9.2`!)* | 0 | 4 (`100%` FP on `main` only; ultra-low volume) | Caught P0 `FIX-017` cleanly with `CONFIRMED_DISAPPEARED` in `v2.9.3`. On `main`, only 4 findings remain: `queue.cr:1603` (protected by `.lease` + `ensure env.release`), `replication/server.cr:64` (intentional unlock-before-`close`), `control_socket.cr:64` (log string interpolation), `channel.cr:845` (post-`values.tap { clear }` ownership handoff). |

---

## 7. Additional Unreported Findings & Risks Surfaced on `main` (No Upstream Issues Opened)

1. **`src/lavinmq/definitions.cr:255` (`BUG012`, P2, related to `OPEN-045` / `NEW-3`):** `DefinitionsImporter#import_parameters` indexes `value["pattern"]`, `value["apply-to"]`, `value["definition"]`, and `value["priority"]` directly without `?` on `operator_policy` imports, raising unhandled `KeyError` (HTTP 500) on malformed JSON.
2. **`src/lavinmq/mqtt/retain_store.cr:25` (`BUG010`, P3):** `RetainStore#initialize` opens `@index_file = File.new(@index_file_name, "a+")` before calling `restore_index` and `write_index` with no `ensure @index_file.close` on failure.
3. **`src/lavinmq/clustering/raft_runner.cr:18` (`BUG010`, P3):** `RaftRunner#initialize` opens `storage = Raft::Storage.new(config.data_dir)` before `load_state`/`super`/`Raft::Node.new` with no `ensure` close on failure.
4. *(Design risk, mitigated)* **`src/lavinmq/clustering/replication/client.cr:115` (`BUG010`, architectural note):** `@files = Hash(String, File).new { |h, k| ... File.open(path, "a") }` has no LRU/count cap during active sync of many segment files, though entries are explicitly closed/removed on file delete (`:624`, `:663`), stream reset (`:289–290`), and client close (`:914`), and `initialize` calls `System.maximize_fd_limit` (`:113`).
