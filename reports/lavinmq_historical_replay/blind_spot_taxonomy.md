# Blind-Spot Taxonomy & `crystal-verifier` Generalist Improvement Roadmap

- **Source corpus:** [master_corpus_scored.jsonl](file:///home/antigravity/lukas8219/crystal-verifier/reports/lavinmq_historical_replay/master_corpus_scored.jsonl) (`387` scored items: `225` fixed, `63` open, `99` manual fork audit)
- **Total `MISSED` bugs classified:** **`297`** (`174` fixed, `52` open, `71` manual)
- **Classification constraint:** Strictly **one** primary `miss_category` per `MISSED` bug. Every Category A item is fixable inside `crystal-verifier` with **zero LavinMQ/AMQP/MQTT/Raft domain hardcoding**.

---

## 1. Miss Category Distribution

| Category | Definition | All `MISSED` (`n=297`) | Share | `P0–P2` (`n=246`) | Fixed (`n=174`) | Open (`n=52`) | Manual (`n=71`) |
|---|---|---:|---:|---:|---:|---:|---:|
| **A — Generalist Static / MT / VCGen Gap** | Fixable in `crystal-verifier/src/` without domain hardcoding | **67** | **22.6%** | **50** | 23 | 5 | 39 |
| **B — Spec-Dependent Domain Invariant** | Requires formal spec / state machine (e.g. Lean 4 in `lavinmq/formal/lean/`) | **191** | **64.3%** | **165** | 121 | 40 | 30 |
| **C — Outside Static / Formal Scope** | OS/kernel/kTLS/stdlib overrides, perf/O(N²), GC policy, dynamic etcd/network faults, logging, CLI tool | **39** | **13.1%** | **31** | 30 | 7 | 2 |

> **Key takeaway:** **64.3%** of misses (`191/297`) are Category B domain/protocol/consensus/durability invariants that no domain-free static analyzer can catch without a formal specification. **22.6%** (`67/297`) are Category A generalist tooling gaps — and a handful of surgical, domain-free upgrades in `crystal-verifier/src/` directly close both high-severity recall gaps **and** the worst false-positive clusters.

---

## 2. Category A Patterns — Recall Gaps (Ranked by `P0–P2 Impact × Expected Low FP`)

| Rank | Pattern (`miss_pattern`) | Total | `P0–P2` | Exact Bug IDs | Expected FP Rate | Qualifies for Wave 3b? |
|---:|---|---:|---:|---|---|---|
| **1** | `interproc_blocking_in_lock` (`BUG004`) | 4 | **3** | `FIX-103` (P1), `FIX-205` (P1), `OPEN-058` (P2), `MAN-099` (P3) | **Low** | **YES — Primary #1** |
| **2** | `ch001_while_try_send` (`CH001`) | 1 | **1** | `FIX-143` (P1) | **Very Low** | **YES — Primary #2** |
| **3** | `json_as_i_overflow` + `pow_overflow_gap` (`BUG003`) | 5 | **3** | `FIX-172` (P1), `MAN-040` (P2), `MAN-080` (P2), `FIX-182` (P3), `MAN-082` (P3) | **Low–Med** | **Optional #3** (clean after `BUG003` FP guards) |
| 4 | `mt_escape_coverage_gap` | 4 | 4 | `MAN-046` (P2), `MAN-049` (P2), `MAN-050` (P2), `MAN-051` (P2) | Low–Med | Investigate (JWT/OAuth reachability) |
| 5 | `lock_escaped_view_uaf` | 3 | 3 | `FIX-017` (P0), `FIX-077` (P0), `FIX-095` (P0) | Med | Defer (borrow/lifetime analysis is major redesign) |
| 6 | `unchecked_hash_index` | 5 | 3 | `FIX-127` (P2), `MAN-030` (P1), `MAN-077` (P2), `MAN-083` (P3), `MAN-084` (P3) | High (without type/key flow) | Defer |
| 7 | `unchecked_empty_collection` | 2 | 2 | `MAN-033` (P1), `MAN-034` (P1) | Med–High | Defer |
| 8 | `rv001_incomplete_call_coverage` | 2 | 2 | `FIX-124` (P2), `FIX-138` (P0) | High (`RV001` is 85% FP on `main`) | Defer (fix `RV001` precision first) |
| 9 | `arithmetic_overflow_gap` / `mul_overflow_and_slice_gap` / `div_by_zero_and_overflow_gap` / `narrowing_cast_silent_rescue` | 7 | 5 | `FIX-122` (P2), `MAN-031` (P1), `MAN-041` (P3), `MAN-060` (P2), `MAN-074` (P2), `MAN-025` (P3), `OPEN-004` (P2) | Med | Defer (`config` slice + silent-rescue rule) |
| 10 | `resource_fd_fiber_leak` | 7 | 4 | `FIX-067` (P0), `FIX-089` (P2), `FIX-128` (P3), `FIX-147` (P2), `FIX-163` (P2), `MAN-081` (P3), `MAN-094` (P3) | Med | Defer (requires ownership/close-path CFA) |
| 11 | `unchecked_stdlib_raise` / `unchecked_exception_ordering` / `swallowed_error_in_rescue` | 9 | 4 | `FIX-110` (P2), `MAN-018` (P3), `MAN-022` (P1), `MAN-028` (P3), `MAN-048` (P2), `MAN-052` (P3), `MAN-053` (P3), `MAN-078` (P2), `MAN-085` (P3) | High | Defer |
| 12 | `cross_object_lock_aliasing` / `mt007_helper_alias_propagation` / `target_filter_exclusion` | 3 | 3 | `FIX-096` (P1), `FIX-098` (P1), `FIX-062` (P1) | Low | Defer (`FIX-062` is a manifest `targets` choice, not a code bug) |
| 13 | `toctou_across_yield` / `toctou_lock_release` / `split_lock_toctou_and_scalar_race` / `mt_multi_field_atomicity` / `state_flag_lifecycle_race` | 5 | 5 | `FIX-213` (P1), `OPEN-009` (P2), `MAN-011` (P2), `MAN-037` (P2), `MAN-006` (P2) | Med | Defer |
| 14 | `unsafe_ptr_slice_bounds` / `unbounded_alloc_or_neg_int` / `mt004_ffi_duplex_wrapper` / `escaped_mutable_collection_ref` | 4 | 3 | `MAN-042` (P1), `MAN-073` (P2), `MAN-013` (P2), `MAN-054` (P4) | Low–Med | Defer |
| 15 | `secret_logging_taint` / `security_taint_*` (generalist SAST, outside MT/VCGen) | 6 | 5 | `FIX-211` (P0), `OPEN-052` (P0), `OPEN-003` (P1), `MAN-072` (P2), `MAN-075` (P2), `MAN-088` (P3) | Med | Skip for `crystal-verifier` (separate SAST scope) |

---

## 3. Top Generalist False-Positive & Soundness Bugs (Verified in `crystal-verifier/src/`)

| Priority | Tool / Rule | Measured Impact | Exact Root Cause in `src/` | Domain-Free Fix |
|---:|---|---|---|---|
| **FP-1** | `sweep_raw` `MT005_REENTRANT_HOLD_ACROSS_CALL` | **`316` hits on `main` (`20/20 = 100%` FP)** | [`monitor_analyzer.cr:534-543, 634-658`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/monitor_analyzer.cr#L534-L658): (a) `external_call_or_callback?` flags *any* call on an ivar/non-`self` receiver — even `EventType::ClientDeliver.===` (`36` hits), `@lz4.write_bytes` (`13`), `path.bytesize` (`8`), `bytes.bytesize` (`6`), `f.id` (`6`), `Log.info` (`6`) — as dangerous external callbacks; (b) triggers after inner reentrant `sync` exit even though outer depth `>= 1` still holds the lock. | Exclude pure/primitive/enum/atomic/logger read-only calls from `external_call_or_callback?`, and distinguish reentrant-lock-still-held depth `>= 1` from actual lock release / foreign callback invocation. |
| **FP-2** | `auto-verify` `PureFunctionEmitter` | **`FULL` (`main`) & `raft_replication` fail Lean 4 kernel check (`auto_pure_lean = 0`)** | [`pure_function_emitter.cr:298-307`](file:///home/antigravity/lukas8219/crystal-verifier/src/backend/pure_function_emitter.cr#L298-L307): `LEAN_KEYWORDS` omits `"from"` (unlike [`value_lowering.cr:95`](file:///home/antigravity/lukas8219/crystal-verifier/src/backend/value_lowering.cr#L95), which already includes `"from"`!). Four structs (`AppendResponse`, `RequestVote`, `TimeoutNow`, `VoteResponse`) declare a field `from`, failing `structure` parsing and cascading invalid-field errors across `.from`, `.match_index`, `.success`, `.term`, etc. | Reuse `ValueLowering::LEAN_KEYWORDS` (or add `"from"` and missing Lean 4 keywords) in `PureFunctionEmitter`. |
| **FP-3** | `verify-bugs` `REFUTED_SAFE` | **`3/3 = 100%` unsound refutations on `main`** (2 are confirmed real `MT002` `PROVEN_BUG` races: `@q_links` `MAN-062`, `@vhosts` `OPEN-011`); `11/11` cooperative-only refutations on `v2.9.2` (`8/11` race under `-Dpreview_mt`) | [`interleaving_simulator.cr:205, 393-399`](file:///home/antigravity/lukas8219/crystal-verifier/src/verification/interleaving_simulator.cr#L205): forces `cooperative = true` for `rule_id == "MT005"` even when `context_mode == "Parallel"`, and `allow_f2 = false` suppresses preemption between unlocked fibers, refuting unlocked fields after 13 states. | Only enable cooperative-only preemption suppression when `context_mode == "Concurrent"`; emit `NEEDS_TRIAGE` instead of `REFUTED_SAFE` when both locksets are empty in `Parallel` mode. |
| **FP-4** | `sweep_raw` `MT002_COLLECTION_RACE` local route `params` | **`53/315` (`16.8%`) of all `MT002` on `main`** (`1/20` in `v2.9.2` sample, `5/20` in `main` sample) | [`mt_auditor.cr:844-897`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/mt_auditor.cr#L844-L897): `escape.escaped_local?(fn.id, "params")` marks callback-captured per-request route `params : Hash` as shared across fibers inside `register_routes` closures even though each invocation constructs a fresh local `Hash`. | Refine escape/MHP confinement so freshly allocated closure parameters not written to shared state (`@ivar`/`@@cvar`/`$`/returned) are not flagged as shared across concurrent invocations. |
| **FP-5** | `sweep_raw` `MT001_MULTIWORD_TEARING` `Class?` sizing | **`4/20` (`20%`) of `v2.9.2` `MT001` sample** (`Connection?`, `Channel?`, `HTTP::Server?`, `URI?`) | [`mt_auditor.cr:256-279, 300-317`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/mt_auditor.cr#L256-L317): `reference_type?` returns `false` when an external/stdlib `Class` (e.g. `HTTP::Server`, `URI`, `AMQP::Client::Connection`, `AMQP::Client::Channel`) is absent from `@mod.types` and `KNOWN_REF_BASES`, so `union_layout` mis-sizes the nullable pointer as `16 B` instead of `8 B`. *(Note: `Bool?`, `Int32?`, `Int64?`, `UInt64?`, `Time::Span`, and `Time::Instant` truly are `16 B` on Crystal `1.22.3` x86_64 — empirically verified via `crystal eval` in `precision_oldest.md`.)* | Emit Crystal's compiler `reference_type?` / `sizeof` metadata in `cir_dumper.cr` instead of defaulting unknown types to non-reference value types in `union_layout`. |
| **FP-6** | `sweep_raw` `SG001_MUTATING_HASH_DEFAULT` | **`6/8 = 75%` FP on `main`**, **`4/6 = 66.7%` FP on `v2.9.2`** | [`cir_dumper.cr:925-932`](file:///home/antigravity/lukas8219/crystal-verifier/src/frontend/cir_dumper.cr#L925-L932): emits `error`-severity `SG001` syntactically on every `Hash.new { \|h, k\| ... }`, including method-local temporary hashes never assigned to an ivar or shared container. | Gate `SG001` error severity on `escape_analyzer` (error only if stored in `@ivar`/global/captured; info/suppress if strictly method-local). |
| **FP-7** | `VCGen` inline `Math.min` | **`FIX-042` (`v2.9.4` post-fix) & `FIX-035` (`v2.9.4` post-fix)** | [`path_env.cr:800-810`](file:///home/antigravity/lukas8219/crystal-verifier/src/backend/path_env.cr#L800-L810): `Math.min(a, b)` bounds facts are only added when bound to a named assignment target, not inline sub-expressions (`@size -= Math.min(ready, @size)`, `@stores[Math.min(prio, @max_priority)]`). | Extract inline `Math.min` / `Math.max` upper/lower bounds directly into the VC expression environment. |
| **FP-8** | `bug-hunt` `BUG003` FP guards | **`15/20 = 75%` FP on `v2.9.2`**, **`16/20 = 80%` FP on `main`** | [`bug_hunter.cr:548-590, 645-708`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/bug_hunter.cr#L548-L590): ignores `.bytesize`/`.size >= 0`, `x & 0xFF` bitmask bounds, `.clamp(lo, hi)`, and non-returning helper calls (e.g. `bad_request` raising `HaltRequest`). | Propagate non-negative facts for `.size`/`.bytesize`, mask range for `& mask`, `.clamp` bounds, and `NoReturn` / always-raising guard helpers. |

---

## 4. Category C Summary (`39` Bugs Outside Static / Formal Scope)

| Pattern | Count | Representative IDs |
|---|---:|---|
| Performance / algorithmic complexity (`O(N^2)`, ReDoS, yield freq, mem spike, exception loop) | 9 | `FIX-018`, `FIX-037`, `FIX-059`, `FIX-145`, `FIX-197`, `FIX-208`, `FIX-209`, `OPEN-020`, `OPEN-060` |
| `src/stdlib/` Crystal `1.22.0` / kTLS / buffer pool overrides | 6 | `FIX-055`, `FIX-057`, `FIX-079`, `FIX-151`, `FIX-162`, `FIX-189` |
| OS / kernel / socket options / `EMFILE` / `SIGBUS` / D-state | 9 | `FIX-034`, `FIX-066`, `FIX-068`, `FIX-078`, `FIX-107`, `FIX-108`, `FIX-136`, `OPEN-012`, `OPEN-030` |
| Dynamic etcd/network fault timing & timeout tuning | 5 | `FIX-111`, `FIX-158`, `FIX-165`, `OPEN-031`, `OPEN-041` |
| Runtime GC policy/retention, FIPS crypto, timer jitter | 4 | `FIX-185`, `FIX-210`, `FIX-216`, `OPEN-042` |
| Logging, CLI perf tool, cosmetic/dead code, `1/2^31` edge | 6 | `FIX-114`, `FIX-137`, `FIX-196`, `FIX-217`, `MAN-029`, `MAN-089` |

*(Check: `9+6+9+5+4+6 = 39`.)*

---

## 5. Wave 3b Threshold Decision — Does Category A Qualify for `tool-improver`?

**YES — Threshold Met (`>= 2` high-impact, low-FP, strictly generalist patterns confirmed in `src/`).**

Recommended **Wave 3b (`tool-improver`)** minimal, domain-free change set (all strictly generalist, zero LavinMQ references in `src/`/`spec/`/`lean/`):

| # | Proposed Rule / Fix | Target File(s) in `crystal-verifier/src/` | Exact Domain-Free Specification | Measurable Replay Tag(s) | Expected Lift / FP Impact |
|---:|---|---|---|---|---|
| **1** | **`BUG004` Inter-procedural Blocking & I/O Under Locks** | [`src/analysis/bug_hunter.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/bug_hunter.cr) | Build a call-graph fixpoint summary marking any function that directly or transitively calls blocking/I/O operations (`sleep`, `receive`, `receive?`, `gets`, `read_line`, `connect`, `Fiber.yield`, `Channel#send`, `WaitGroup#wait`, `File.write`/`File.read`/`File.open`/`fsync`, `IO`/`Socket`/`HTTP::Client` `read`/`write`/`flush`/`close`) without crossing `spawn`. When walking `sync` blocks, emit `BUG004` for direct or transitive blocking/I/O callees (excluding `LOG_RECEIVERS`). | `v2.12.0` (vs `v2.12.1`), `main` (`OPEN-058`), `v2.10.7` (vs `v2.11.0`) | Turns **`FIX-205` (P1)** (`Shovel::Runner#pause` holding `@pause_lock` across `File.write`, `replace_file`, `halt -> stop`), **`OPEN-058` (P2)** (`Channel#check_consumer_timeout` `send` under `@unack_lock`), and potentially **`FIX-103` (P1)** into direct catches. Watch FP rate on `main` (prefer direct + 1–2 hop summary or separate severity for `File.*` vs socket/yield!). |
| **2** | **`CH001` Unbuffered `try_send?` in `while` Loop Condition** | [`src/analysis/unused_result_analyzer.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/unused_result_analyzer.cr) | In `scan_stmt` for `stmt.kind == "while"`, detect when `stmt.cond` is a direct `try_send?`/`try_send` (or propagator) on a non-coalescing channel (`capacity == 0` or unknown) whose loop body does not handle the 0-iteration drop (e.g. empty body or no `sent = true` guard). Emit `CH001_IGNORED_TRY_SEND`. | `v2.11.0` (vs `v2.11.1`) | Turns **`FIX-143` (P1)** (`Queue#rm_consumer`: `while @single_active_consumer_change.try_send? new_consumer; end`) into a direct catch with **near-zero FPs** (verified disappeared in `v2.11.1` where `single_active_consumer_change` is removed). |
| **3** | **`MT005` Pure/Read-Only Call Filter (100% FP Fix)** | [`src/analysis/monitor_analyzer.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/monitor_analyzer.cr) | Tighten `external_call_or_callback?` so pure/primitive/enum/atomic/size/logger calls (`===`, `==`, `!=`, `bytesize`, `size`, `empty?`, `closed?`, `get`, `add`, `to_slice`, `id`, `Log.*`) never trigger `MT005`, and distinguish still-held reentrant lock depth `>= 1` from actual lock release. | `main`, `v2.9.2` | Slashes **`316` noisy `MT005` hits on `main`** (`20/20 = 100%` FP) while keeping genuine reentrancy traps. |
| **4** | **`PureFunctionEmitter` Lean Keyword Escaping** | [`src/backend/pure_function_emitter.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/backend/pure_function_emitter.cr) | Reuse `ValueLowering::LEAN_KEYWORDS` (adds `"from"` and prevents drift between the two keyword sets). | `main` (`auto-verify` FULL & `raft_replication`) | Fixes `AutoPure.lean` kernel checking from **`false` (`0` fns) -> `true`** on both `FULL` and `raft_replication`! |
| **5** | **`VB REFUTED_SAFE` Parallel Soundness Guard** | [`src/verification/interleaving_simulator.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/verification/interleaving_simulator.cr) | Do not force `cooperative = true` for `MT005` when `context_mode == "Parallel"`; emit `NEEDS_TRIAGE` instead of `REFUTED_SAFE` when both locksets are empty in `Parallel` mode. | `main`, `v2.9.2` | Eliminates **`3/3 = 100%` unsound `REFUTED_SAFE` verdicts** on `main` (including real `MT002` races `@q_links` and `@vhosts`). |
| **6** | *(Optional if clean)* **`BUG003` FP Guards + `**` / `as_i?` Check** | [`src/analysis/bug_hunter.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/bug_hunter.cr) | Add non-negative facts for `.size`/`.bytesize`, mask range for `& 0xFF`, `.clamp` facts, and check `JSON::Any#as_i`/`as_i?` and `**` overflow. | `v2.9.2`, `v2.11.3`, `main` | Cuts `BUG003` FP rate from ~75–80% while catching **`FIX-172` (P1)** and **`MAN-082` (P3)**. |

> **Wave 3b hygiene note:** Re-measure **Before → After** on the exact tags above (`v2.9.2`, `v2.10.7`, `v2.11.0`, `v2.11.1`, `v2.11.3`, `v2.12.0`, `v2.12.1`, `main`) without deleting `/tmp/lavinmq-replay/raw_outputs/` — write Wave 3b outputs into a separate directory (e.g. `/tmp/lavinmq-replay/raw_outputs_after/`) and confirm `make test` + `make lean` stay green and `FIX-205` / `FIX-143` disappear on `v2.12.1` / `v2.11.1`.
