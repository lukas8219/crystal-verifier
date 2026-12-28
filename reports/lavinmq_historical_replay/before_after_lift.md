# Wave 3b Before → After Lift Report (`improve-generalist-static-rules`)

- **Baseline commit (`Before`):** `1e21a04c0f9a1c4162c19548f9100f68081a1640` (`/tmp/lavinmq-replay/raw_outputs/`)
- **Improved commit (`After`):** `c2a44c3a9efe215d6b74a24e8509e51f5b84cc48` on local branch `improve-generalist-static-rules` (`/tmp/lavinmq-replay/after_outputs/`)
- **Target refs replayed (8):** `v2.9.2`, `v2.10.7`, `v2.11.0`, `v2.11.1`, `v2.11.3`, `v2.12.0`, `v2.12.1`, `main` (`22e14a3be8c2bf6c35dc084bc1844d863060b230`)
- **Generalism constraint:** Strictly domain-free Crystal rules (`git diff main -- src/ spec/ lean/ | grep '^+' | grep -iE 'lavinmq|amqp|mqtt|vhost|dead.?letter|shovel|federation|mfile|raft'` → **0 matches**; only 1 pre-existing deleted comment line appears as `-` context in the full diff). No `.github/workflows/` or `lean/` edits; no remote push; no AI attribution.

---

## 1. Verification Gates (`crystal-verifier`)

| Gate | Result |
|---|---|
| `crystal tool format --check src/ spec/` | **PASS** |
| `make bin/crystal-verifier` | **PASS** |
| `make test` | **PASS** (`235 examples, 0 failures, 0 errors, 0 pending`) |
| `make lean` | **PASS** (`Build completed successfully`) |
| `make audit-axioms` | **PASS** (`lean4checker --fresh`, strict axiom whitelist, AST scan, non-vacuity witnesses, 29 modules) |
| `make audit-negative` | **PASS** (all 6 adversarial soundness traps rejected) |
| Added-line domain-term check (`src/`, `spec/`, `lean/`) | **PASS** (`0` matches in added lines) |

---

## 2. Recall Lift & Fix-Delta Verification (Target Bugs)

| ID | Sev | Transition | Before (`1e21a04c`) | After (`c2a44c3a`) | Fix-Delta | Evidence |
|---|---|---|---|---|---|---|
| **`FIX-143`** | P1 | `v2.11.0 -> v2.11.1` | `MISSED` | **`CAUGHT_DIRECT`** | **`CONFIRMED_DISAPPEARED`** | `v2.11.0` `sweep_raw.json`: `CH001_IGNORED_TRY_SEND` at `src/lavinmq/amqp/queue/queue.cr:1431` (`@single_active_consumer_change`, unbuffered `capacity=0`); `v2.11.1`: **0 hits**. |
| **`FIX-172`** | P1 | `v2.11.3 -> v2.12.0` | `MISSED` | **`CAUGHT_DIRECT`** | **`CONFIRMED_DISAPPEARED`** | `v2.11.3` `bug_hunt.jsonl`: `BUG003` (`UNCHECKED_INT_POW_OVERFLOW`) at `src/lavinmq/shovel/runner.cr:234` (`exponential_reconnect_delay`, `**` on `Int32`); `v2.12.0`: **0 hits**. (Also detected on `v2.9.2` at `runner.cr:82`.) |
| **`FIX-182`** | P3 | `v2.11.3 -> v2.12.0` | `MISSED` | **`CAUGHT_DIRECT`** | **`CONFIRMED_DISAPPEARED`** | `v2.11.3` `bug_hunt.jsonl`: `BUG003` at `src/lavinmq/http/controller/queues.cr:200` (`JSON::Any#as_i`, `suppressed_sites_count=3`, covering `count` `:200` and `truncate` `:203`); `v2.12.0`: **0 hits**. (Also detected on `v2.9.2` at `queues.cr:181`.) |
| **`MAN-080`** | P2 | `main` (open) | `MISSED` | **`CAUGHT_DIRECT`** | `NOT_APPLICABLE_OPEN` | `main` `bug_hunt.jsonl`: `BUG003` at `src/lavinmq/http/controller/vhost-limits.cr:27` (`JSON::Any#as_i?` narrowing `Int64 -> Int32`). |
| **`MAN-082`** | P3 | `main` (open) | `MISSED` | **`CAUGHT_DIRECT`** | `NOT_APPLICABLE_OPEN` | `main` `bug_hunt.jsonl`: `BUG003` at `src/lavinmq/http/controller/channels.cr:41` (`JSON::Any#as_i?`). Meanwhile the old FP on guarded `prefetch.to_u16` at `:45` was **eliminated**. |
| **`FIX-205`** | P1 | `v2.12.0 -> v2.12.1` | `MISSED` | **`CAUGHT_PARTIAL`** | **`PERSISTED_NOISE`** | `v2.12.0` `bug_hunt.jsonl`: `BUG004` (`medium`) on `Shovel::Runner#@pause_lock` at `shovel/runner.cr:282` (`File.write`, `suppressed_sites_count=1`). In `v2.12.1`, `halt -> @source.stop/@destination.stop` moved out of the lock, while `File.write` remained inside `@pause_lock` at `:289`, so the clustered lock finding persisted. |
| `FIX-103` | P1 | `v2.10.7 -> v2.11.0` | `MISSED` | `MISSED` | `NOT_APPLICABLE_NOT_CAUGHT` | Zero `BUG004` hits in `src/lavinmq/federation/` on `v2.10.7` (callee chain exceeds bounded depth 3 / indirect dispatch). |
| `OPEN-058` | P2 | `main` (open) | `MISSED` | `MISSED` | `NOT_APPLICABLE_OPEN` | `AMQP::Channel#@unack_lock` is now flagged by `BUG004` at `channel.cr:864` (`close -> requeue -> Fiber.yield`, depth 3, `suppressed_sites_count=0`), not at `check_consumer_timeout:916` socket write; scored honestly as `MISSED`. |
| `MAN-099` | P3 | `main` (open) | `MISSED` | `MISSED` | `NOT_APPLICABLE_OPEN` | `shovel/runner.cr:300` flags `File.write` under `@pause_lock` (residual `FIX-205`), not `schedule_drain_check` under `@settle`; scored honestly as `MISSED`. |

### Corpus-Level Recall Shift (`n=387`: `359` Crystal-scope, `341` compat)

| Cohort | Before `D` / `P` (`D+P`) | After `D` / `P` (`D+P`) | Direct % (Scope) | D+P % (Scope) | Direct % (Compat) | D+P % (Compat) |
|---|---|---|---|---|---|---|
| **Upstream Fixed** (`225` / `204` scope / `186` compat) | `7` / `5` (`12`) | **`10` / `6` (`16`)** | `3.43% -> 4.90%` | `5.88% -> 7.84%` | `3.76% -> 5.38%` | `6.45% -> 8.60%` |
| **Manual Audit** (`99` / `98` scope) | `17` / `10` (`27`) | **`19` / `10` (`29`)** | `17.35% -> 19.39%` | `27.55% -> 29.59%` | `17.35% -> 19.39%` | `27.55% -> 29.59%` |
| **Open Upstream** (`63` / `57` scope) | `3` / `2` (`5`) | `3` / `2` (`5`) | `5.26% -> 5.26%` | `8.77% -> 8.77%` | `5.26% -> 5.26%` | `8.77% -> 8.77%` |
| **ALL COMBINED** (`387` / `359` scope / `341` compat) | `27` / `17` (`44`) | **`32` / `18` (`50`)** | `7.52% -> 8.91%` | `12.26% -> 13.93%` | `7.92% -> 9.38%` | `12.90% -> 14.66%` |

- **Fixed `CAUGHT_DIRECT` Fix-Delta:** **`10/10` (`100.0%`) `CONFIRMED_DISAPPEARED`** (`7` baseline + `FIX-143`, `FIX-172`, `FIX-182`).
- **Fixed `CAUGHT_PARTIAL` Fix-Delta:** `1/6` `CONFIRMED_DISAPPEARED` (`FIX-186`), `5/6` `PERSISTED_NOISE` (`FIX-035`, `FIX-038`, `FIX-080`, `FIX-205`, `FIX-224`).

### Regression Checks on Previously Caught Bugs

All checked baseline catches remained intact with **0 regressions**:
- `FIX-071` (`v2.10.7 -> v2.11.0`, `pending_tasks` `MT002`): `2 -> 0`
- `FIX-093` (`v2.10.7 -> v2.11.0`, `@consumers` `MT007`): `12 -> 0`
- `FIX-094` (`v2.10.7 -> v2.11.0`, `@basic_get_unacked` `MT002`): `5 -> 0`
- `FIX-097` (`v2.10.7 -> v2.11.0`, `@deliveries` `MT002`): `5 -> 0`
- `FIX-099` (`v2.10.7 -> v2.11.0`, `Server`/`VHost#@flow` `VB PROVEN_BUG`): `2 -> 0`
- `FIX-176` (`v2.11.3 -> v2.12.0`, `AMQP::Queue#@deleted` `VB` / `MT001`): `1 -> 0` / `1 -> 0`
- `OPEN-011` (`main`, `VHostStore#@vhosts`): `REFUTED_SAFE -> PROVEN_BUG` (`MT002` + `MT005`)
- `OPEN-057` (`main`, `AMQP::Channel#@unacked` `MT007`): lines `62, 110, 901, 927`
- `OPEN-063` (`main`, `amqp/client.cr:880` `CH001`): still caught
- `MAN-062` (`main`, `Federation::Upstream#@q_links` / `@ex_links`): `REFUTED_SAFE -> PROVEN_BUG` (`MT002` + `MT005`)
- *(Note: `FIX-109` is a VCGen `check:queue_lifecycle` hit; VCGen was not modified.)*

---

## 3. Volume, Precision & Soundness Deltas Across All 8 Tags

| Tag | `sweep_raw` Total | `MT001` | `MT005` | `CH001` | `BUG001` | `BUG002` | `BUG003` | `BUG004` | `VB PROVEN` | `VB REFUTED` | `VB TRIAGE` |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `v2.9.2` | `582 -> 574` | `48 -> 38` (`-10`) | `0 -> 0` | `9 -> 11` (`+2`) | `1 -> 1` | `5 -> 5` | `31 -> 28` (`-3`) | `1 -> 11` (`+10`) | `324 -> 335` | **`11 -> 0`** | `5 -> 5` |
| `v2.10.7` | `655 -> 646` | `52 -> 42` (`-10`) | `0 -> 0` | `9 -> 10` (`+1`) | `0 -> 0` | `5 -> 5` | `32 -> 36` (`+4`) | `1 -> 14` (`+13`) | `388 -> 396` | **`8 -> 0`** | `5 -> 5` |
| `v2.11.0` | `576 -> 569` | `42 -> 33` (`-9`) | `0 -> 0` | `8 -> 10` (`+2`) | `0 -> 0` | `5 -> 5` | `33 -> 37` (`+4`) | `1 -> 12` (`+11`) | `358 -> 362` | **`4 -> 0`** | `4 -> 4` |
| `v2.11.1` | `579 -> 571` | `42 -> 33` (`-9`) | `0 -> 0` | `8 -> 9` (`+1`) | `0 -> 0` | `5 -> 5` | `33 -> 37` (`+4`) | `1 -> 12` (`+11`) | `358 -> 362` | **`4 -> 0`** | `4 -> 4` |
| `v2.11.3` | `581 -> 573` | `43 -> 34` (`-9`) | `0 -> 0` | `8 -> 9` (`+1`) | `2 -> 2` | `5 -> 5` | `34 -> 37` (`+3`) | `1 -> 12` (`+11`) | `359 -> 363` | **`4 -> 0`** | `4 -> 4` |
| `v2.12.0` | `400 -> 392` | `41 -> 32` (`-9`) | `0 -> 0` | `8 -> 9` (`+1`) | `4 -> 4` | `5 -> 5` | `35 -> 36` (`+1`) | `1 -> 15` (`+14`) | `277 -> 281` | **`4 -> 0`** | `4 -> 4` |
| `v2.12.1` | `400 -> 392` | `41 -> 32` (`-9`) | `0 -> 0` | `8 -> 9` (`+1`) | `4 -> 4` | `5 -> 5` | `35 -> 36` (`+1`) | `1 -> 15` (`+14`) | `266 -> 270` | **`4 -> 0`** | `4 -> 4` |
| `main` | **`779 -> 572`** | `47 -> 38` (`-9`) | **`316 -> 117`** (`-199`, `-63.0%`) | `8 -> 9` (`+1`) | `3 -> 3` | `6 -> 6` | `45 -> 44` (`-1`) | `2 -> 18` (`+16`) | `288 -> 292` | **`3 -> 0`** | `5 -> 4` |

### Rule-by-Rule Honest FP & Precision Assessment

1. **`PureFunctionEmitter` (`ValueLowering::LEAN_KEYWORDS`):**
   - `main` `auto_verify_full.json`: `auto_pure_lean` **`0 -> 111`**, `pure_lean_kernel_ok` **`false -> true`**, `needs_manual_lean` **`3,721 -> 3,610` (`-111`)**, `pure_lean_error: null`. `vcs_discharged`: `50/200 -> 50/200` (unchanged).
   - `main` `auto_verify_raft_replication.json`: `auto_pure_lean` **`0 -> 37`**, `pure_lean_kernel_ok` **`false -> true`**. *(Note: `total_selected_fns` increased `500 -> 651` because the Wave 3b command passed `--max-fns 5000`, so `needs_manual_lean` reflects the larger selection `449 -> 563` rather than a regression.)*
2. **`VB REFUTED_SAFE` parallel soundness guard:**
   - **100% eliminated across all 8 tags (`42 -> 0` total unsound refutations).**
   - On `main`, all 3 previously unsound `REFUTED_SAFE` verdicts flipped to `PROVEN_BUG` (`Federation::Upstream#@q_links`, `MQTT::Session#@metadata_username`, `VHostStore#@vhosts`), and `DefinitionsStore#@definitions_lock` (`MT005`) flipped `NEEDS_TRIAGE -> PROVEN_BUG`.
3. **`MT001` `Class?` reference-union 8-byte sizing (`CirDumper` `reference_like?`):**
   - Removed **`9–10` pure FPs on every single tag** with **`0` added findings** (e.g. `File | Nil`, `HTTP::Server | Nil`, `URI | Nil`, `OpenSSL::SSL::Context::Server | Nil`, `AMQP::Client::Connection | Nil`, `AMQP::Client::Channel | Nil`, `AMQP::Client::Exchange | Nil`).
   - `Int32?`, `Bool?`, and `Time::Span?` remain 16 B as empirically verified on Crystal `1.22.3` x86_64.
4. **`MT005` pure/read-only/enum/atomic/logger/container filter (`main`):**
   - Cut volume **`316 -> 117` (`-199`, `-63.0%`)** by removing benign calls (`EventType::*.===`, `bytes.bytesize`, `Log.*`, `Atomic#*`, `String.interpolation`, `Range.new`, pure container ops, leaf read-only getters).
   - **Honest gap:** `117` hits remain after inner reentrant `@definitions_lock` exits while an outer caller still holds `@definitions_lock` at depth 1–2 (top remaining: `@lz4.write_bytes` 11, `@lz4.write` 6, `f.synced?` 4, `io.write_bytes` 4, `checksums.delete` 3, `q.durable?` 3, `File.open` 2). Fully eliminating those without missing true reentrant callback traps requires a side-effect / callback-reachability summary rather than just receiver/name filtering.
5. **`CH001` empty-body `while try_send?`:**
   - Added **1–2** findings per tag:
     - `FIX-143` (`queue.cr:1431` on `v2.11.0`, `queue.cr:999` on `v2.9.2`), confirmed disappeared in `v2.11.1`.
     - `src/lavinmq/etcd/lease.cr:114` (`main`, `:44` on `v2.11.0`, `:40` on `v2.9.2`): `while @expired.try_send?(error); end` — genuine unbuffered lost-wakeup bug before `@expired.close` (0 FPs added!).
6. **`BUG003` FP guards + `**` / `JSON::Any#as_i`/`as_i?` overflow:**
   - **`main`:** `45 -> 44` (`-17` verified FPs removed, `+16` added).
     - All **17/17** removed findings are verified FPs: `.bytesize.to_u32`/`.to_u64` (`9`), `.size.to_u32`/`.to_u64` (`2`), `ip_matcher.cr` `& 0xFF`/`>> 8` (`4`), `delay_from` `.clamp` (`1`), and `channels.cr:45` guarded by `unless 0 <= prefetch <= UInt16::MAX; bad_request(...)` (`1`).
     - Of the **16** added `JSON::Any#as_i`/`as_i?` hits: **`14/16`** are unrescued `OverflowError` sites on external/persisted JSON (including `MAN-080`, `MAN-082`, `NEW-2`, `NEW-3`, and `shovel/http_destination.cr:12` / `shovel/store.cr:111` where `as_i?.try(&.to_f)` crashes unnecessarily); **`1`** is an explicit FP (`src/lavinmq/http/controller.cr:214 int32_field?` already rescues `OverflowError`); **`1`** is low-risk internal JSON (`src/lavinmq/etcd.cr:384`). Estimated FP rate on `BUG003` drops sharply from baseline `80%` (16/20) because 17 old FPs were deleted and ~14/16 replacements are real `OverflowError` hazards.
   - **`v2.9.2`:** `31 -> 28` (`-15` FPs removed, `+12` added including `FIX-172` at `runner.cr:82` and `FIX-182` at `queues.cr:181`).
   - *(Honest follow-up: teaching `BugHunter` to skip `BUG003` inside `rescue OverflowError` blocks would remove the single `int32_field?` FP.)*
7. **`BUG004` inter-procedural blocking / I/O under locks:**
   - Volume rose `2 -> 18` on `main` (`11` `high` blocking/yield/channel/WaitGroup/sleep, `7` `medium` `File.*`/`IO`) and `1 -> 11` on `v2.9.2`.
   - High-severity findings surfaced real lock-contention/deadlock hazards under locks (e.g. `Clustering::Server#@lock -> Follower#close -> WaitGroup#wait`, `Raft::Node#@core_lock -> propose_deferred -> Channel#send`, `DefinitionsStore#@definitions_lock -> remove_leftover_queue_dir -> receive?`, `AMQP::Channel#@unack_lock -> close -> requeue -> Fiber.yield`, `AMQP::Queue#@msg_store_lock -> drop_overflow -> Fiber.yield`, `AMQP::Queue#@state_lock -> delete_file -> sleep`).
   - **Honest trade-off:** Medium-severity `File.open`/`File.write` under `@save_lock`/`@write_lock`/`@pause_lock` flags intentional serialized persistence locks (producing the `PERSISTED_NOISE` on `FIX-205` in `v2.12.1`), and `depth 3` did not reach `OPEN-058` (`channel.cr:916`) or `FIX-103` (`federation/`).
