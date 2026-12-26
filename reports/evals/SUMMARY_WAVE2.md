# `crystal-verifier` v0.3.0 Delta & Wave-2 Crystal Ecosystem Evaluation Summary

Evaluated `crystal-verifier` `0.3.0` (commit `4fb58ae`, Crystal `1.22.3`, Lean `4.16.0`):
1. **Wave-1 Delta (`v0.2.0 → v0.3.0`):** re-ran targeted checks across the original 5 Crystal repos (`invidious`, `mint`, `kemal`, `hetzner-k3s`, `lucky`) — full numbers in [v03_delta.md](v03_delta.md).
2. **Wave-2 Evaluations (5 new top Crystal repos):** evaluated `amber`, `noir`, `shards`, `sidekiq.cr`, and `crystal-pg`, strictly capped at **15 verified real bugs per repository** (**0 false positives in any bug table**).

---

## 1. Wave-1 `v0.2.0 → v0.3.0` Delta Highlights

| Repo | Check | v0.2 (`efe5561`) | v0.3 (`4fb58ae`) | Verdict |
|---|---|---|---|---|
| `mint-lang/mint` | Full `extract` (`src/mint.cr`) | CRASH (`JSON::Error` nesting 100) | PASS (`116.8s` cold / `10.7s` warm, `52M` out / `21M` cache) | **FIXED** |
| `mint-lang/mint` | `check --slice utils` | `10` VCs, `4` disch., `16` gaps (`10` `unknown`) | `10` VCs, `4` disch., `6` gaps (`0` `unknown`, `0` `lean_errors`) | **FIXED** |
| `mint-lang/mint` | Warm slice isolation | Poisoned (`lsp_parser` returned `utils`) | Isolated (`3` `.cir.json` cache files) | **FIXED** |
| `mint-lang/mint` | Full `sweep` (warm cache) | Crash / >11m hang | `EXIT=124` (`180.0s` timeout, no JSON crash) | Partial (needs analyzer scaling) |
| `kemalcr/kemal` | Full `check` | `19` VCs, `6` disch., `137` gaps (`124` `unknown`) | `19` VCs, `9` disch., `10` gaps (`0` `unknown`, `2` `lean_errors`) | **FIXED** (`-122` Lean errors) |
| `kemalcr/kemal` | `sweep` `MT002` / empty spans | `11` / `13` empty `span.file` | **`38`** (`Radix::Tree` + `HANDLERS`/`ERROR_HANDLERS`) / **`0`** empty | **FIXED** |
| `vitobotta/hetzner-k3s` | Full `check` | `160` VCs, `19` disch., `909` gaps (`768` `unknown`) | `160` VCs, `25` disch., `135` gaps (`0` `unknown`, `78` `lean_errors`) | **FIXED** (`-89.8%` Lean errors) |
| `vitobotta/hetzner-k3s` | `sweep` `MT000` / `MT002` | `MT000=11` (`7` `Channel` FPs), `MT002=1` | **`MT000=4`** (`0` `Channel` FPs), `MT002=12` (`+8` read-only `const:*` FPs) | Mixed (`MT000` fixed; `const:*` FP) |
| `vitobotta/hetzner-k3s` | `emit-lean --namespace ::` | FAIL (`unexpected token '::'`) | PASS (`namespace Configuration.Validators.PortRange`, `lake env lean` exit 0) | **FIXED** |
| `vitobotta/hetzner-k3s` | `repro --report <agent.json> --run` | CRASH (`JSON::SerializableError`) | PASS (`CONFIRMED_RUNTIME` `OverflowError` on `retry_delay_seconds`) | **FIXED** |
| `iv-org/invidious` | `flags = ["skip_videojs_download"]` | Blocked (required `eval_driver.cr`) | PASS directly on `src/invidious.cr` (`157.3s`, `175` types, `1,488` funcs) | **FIXED** |
| `iv-org/invidious` | `check --slice pure_helpers` | Poisoned (ran full `1,029` VCs) | True slice: `34` VCs, `28` disch. (`82.4%`), `6` gaps (`0` `unknown`, `0` `lean_errors`) | **FIXED** |
| `iv-org/invidious` | Full `sweep` `MT001` empty / `MT002` | `22` empty / `MT002=5` | **`0`** empty / **`MT002=57`** (`YTIMG_POOLS`, `SABR_POOLS`, `STATISTICS`, `@@cached_files`, Kemal `CONTENT_FOR_BLOCKS`) | **Major recall win** |
| `luckyframework/lucky` | Full `check` | `92` VCs, `5` disch., `321` gaps (`234` `unknown`) | `92` VCs, `8` disch., `84` gaps (`0` `unknown`, `29` `lean_errors`) | **FIXED** (`-87.6%` Lean errors) |
| `luckyframework/lucky` | Full `sweep` `MT002` | `0` (missed `accept_header_formats`) | `1` (still misses `accept_header_formats`/`FormatRegistry`; read-only `const:ASSET_EXTENSIONS` FP) | Open (v0.4) |

**Wave-1 notes flagged honestly in [v03_delta.md](v03_delta.md):**
- Every repo hit **`0` `"unknown"` gaps** in `gaps`, and `lean_errors` dropped **87.6–100%**.
- On Invidious full `eval_driver.cr` (`1,029` VCs), `lean_errors` dropped `196 → 19`, while `discharged` shifted `446 → 88` (`917/941` gaps now emit concrete counterexamples, `476` in `.ecr` views) — indicating v0.2's `446` was likely inflated before broken typedefs were removed, though worth confirming directly against `efe5561`.
- Remaining items carried into v0.4 below: read-only `const:*` `MT002` FPs, `mint`/`noir` full-repo `sweep` timeouts at `180s`, `repro_code` stray `../` prefix when `--out` is outside repo root, and `Lucky::MimeType.accept_header_formats` recall.

---

## 2. Wave-2 Cross-Repository Benchmark & Bug Totals

| Repository | Branch / Commit | `.cr` / LOC | Cold → Cached CIR | `sweep` Diags | `check` (`unknown=0`) | `emit-lean` (`lake env lean`) | Verified Bugs (≤15) | P0 | P1 | P2 | P3 | P4 | Report |
|---|---|---:|---|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| `amberframework/amber` | `v2-dev` @ `76e6f40` | 395 / 63,419 | `26.8s → 10.3s` (`2.6×`, `43M`) | 80 (`MT001=15, MT002=65`, `0` empty spans) | Full: `257` VCs / `56` disch. / `201` gaps / `116` `lean_errors` (all 18 slices: `0` `lean_errors`) | `3/3` tested slices **PASS** (`Foo.Bar`) | **15** | 0 | 0 | 10 | 5 | 0 | [amber.md](amber.md) |
| `owasp-noir/noir` | `main` @ `d5b44e56` | 995 / 318,888 | Full: `183.5M` cache / `417.7M` pretty (no JSON error); mini: `10.1s → 1.0s` (`10.0×`) | Mini: `3` (`MT002`, `2/2` TP on `@@size_cache`); full timed out at `180s` | Mini: `71` / `30` / `41` / `4` `lean_errors`; slices: `0` `lean_errors` | `Noir.PureEval` **PASS** (`0.93s`) | **15** | 0 | 6 | 9 | 0 | 0 | [noir.md](noir.md) |
| `crystal-lang/shards` | `master` @ `f4595e7` | 37 / 4,365 | `18.5s → 0.99s` (`18.7×`, `4.4M`) | 17 (`MT001=6, MT002=11`) | Full: `55` / `7` / `48` / `60` `lean_errors` | `Shards.Version` **PASS** (0 warn) | **15** | 2 | 5 | 7 | 1 | 0 | [shards.md](shards.md) |
| `hugopl/sidekiq.cr` | `main` @ `62468bd` | 31 / 3,570 | `26.9s → 0.75s` (`35.8×`, `2.5M`) | 15 (`MT001=9, MT002=6`) | Full: `143` / `19` / `124` / `5` `lean_errors`; `core`/`retry_sched`/`pure_metrics`: `0` `lean_errors` | `Sidekiq.Pure` & `Sidekiq.Core` **PASS** | **15** | 0 | 6 | 9 | 0 | 0 | [sidekiq.md](sidekiq.md) |
| `will/crystal-pg` | `master` @ `dbc942d` | 52 / 4,521 | `6.6s → 0.55s` (`12.1×`, `3.9M`) | 2 (`MT002=2`, **2/2 TP**) | Full: `23` / `0` / `23` / `16` `lean_errors`; `decoders`/`connection`: `0` `lean_errors` | `PG.Decoders` & `PQ.Protocol` **PASS** | **15** | 0 | 10 | 5 | 0 | 0 | [crystal-pg.md](crystal-pg.md) |
| **Wave-2 Total** | — | **1,510 / 394,763** | — | **117** | **0 `unknown` gaps everywhere; slice isolation PASS** | **9/9 PASS** | **75** | **2** | **27** | **40** | **6** | **0** | — |
| **Combined (Wave-1 + Wave-2)** | **10 repos** | **2,706 / 481,393** | — | — | — | **18/18 PASS** | **150** | **5** | **53** | **78** | **14** | **0** | — |

---

## 3. Highest-Severity Wave-2 Highlights & Direct `crystal-verifier` v0.3 Catches

### P0 — Critical (2)
- **`crystal-lang/shards` (`BUG-01`):** OS command injection in `FossilResolver#install_sources` (`src/resolvers/fossil.cr:235,237`).
- **`crystal-lang/shards` (`BUG-02`):** Dependency `name` path traversal causing arbitrary `rm_rf` + overwrite (`src/package.cr:56-58,90-93`).

### Direct `crystal-verifier` v0.3 Catches Across Wave-2
- **`MT002` Hard Crashes (SIGSEGV / GC Abort):**
  - `sidekiq.cr` (`SKQ-05`, P1): unsynchronized `@@worker_state` `Hash` → **SIGSEGV (`exit 11`)** under `-Dpreview_mt`.
  - `crystal-pg` (`PG-09`, P1): unsynchronized `PG::Decoders.@@decoders` `Hash` → **GC double-free abort (`rc=134`)** under `-Dpreview_mt -Dexecution_context`.
  - `crystal-pg` (`PG-10`, P1): unsynchronized `PQ::Connection#@server_parameters` `Hash` → **`SIGSEGV` at `0x4` (`rc=11`)**.
  - `noir` (`NOIR-04`, P1): unsynchronized `MediaFilter.@@size_cache` `Hash` → **GC `Duplicate large block deallocation` abort**.
- **VCGen Catches:**
  - `crystal-pg`: `PG-11` (`SCRAM-SHA-256-PLUS` `TypeCastError`, Tier A) & `PG-15` (`PathDecoder`/`RangeDecoding` `NilAssertionError`, 2× Tier A).
  - `sidekiq.cr`: `SKQ-14` (`RetryJobs#seconds_to_delay(216)` `Int32` `OverflowError`, Tier B).
  - `noir`: `NOIR-07` (`Noir::FastSearch.byte_index` `offset + needle_size` `Int32` `OverflowError`).
  - `amber`: `AMB-11` (`BoundedIO#charge` `UInt64` overflow/underflow).
  - `shards`: `BUG-15` (`FossilResolver#commit_sha1_at` unhandled `IndexError` on empty timeline).

### Other Notable P1s
- **`will/crystal-pg`:** `PgPass.locate` warns on `0644` permissions but forgets `return` (`PG-01`); SQL injection in `START_REPLICATION` (`PG-02`); `sslmode=disable` ignored comparing `PQ::SSLMode` enum to `:disable` (`PG-03`); UTF-8 `size` vs `bytesize` framing corruption (`PG-05`/`PG-06`); `ArrayDecoder` 20-byte OOM allocating 34.3 GB (`PG-08`).
- **`crystal-lang/shards`:** real `git 2.56.1` `--output=...` flag injection (`BUG-05`), `executables:` and `Target#name` traversals (`BUG-03`/`BUG-04`), `scp`-style host cache `rm_rf` (`BUG-06`), and YAML lockfile poisoning (`BUG-07`).
- **`owasp-noir/noir`:** cyclic YAML alias `SIGSEGV` (`NOIR-01`), `curl -H '@/path'` local file read (`NOIR-02`), `@@pinned_cwd` MT race (`NOIR-03`), `(?s)` dotall lookaround bypass (`NOIR-05`), and credential leak in `Redact` (`NOIR-06`).
- **`hugopl/sidekiq.cr`:** `send_to_morgue` outer-receiver `conn.*` inside `conn.multi` + `Time` arg (`SKQ-01`), truthy `Int64` `0` from `zrem` causing duplicate job execution (`SKQ-02`), and reflected/stored XSS in Web UI (`SKQ-03`/`SKQ-04`).

---

## 4. Top 5 Converging `crystal-verifier` v0.4 Fixes

1. **Support multi-line TOML arrays in `Manifest.parse_toml` (hit in `shards`, `sidekiq`, `noir`):**
   - Currently parses line-by-line, silently turning multi-line `targets = [...]` / `slices` into `[]`, causing `CirDumper#selected_type?` to fall back to all user types. Accumulate lines until closing `]` and fail loudly on empty slice targets.
2. **Eliminate read-only `const:*` `MT002` false positives:**
   - `MTAuditor#scan_mutated_globals_expr` negates `MhpAnalyzer::PURE_READ_METHODS` (missing `any?`, `all?`, `map`, `select`, `join`, etc.), marking immutable `%w(...)` arrays as mutated (`8` FPs in `hetzner-k3s`, `1` `invidious`, `1` `lucky`, `1` `noir`, `2` `shards`, `1` `sidekiq`). Check explicit `ImmutabilityAnalyzer::COLLECTION_MUTATING_METHODS` instead.
3. **Scale `sweep` on >20 MB / >100 MB CIRs (`mint`, `noir`) & speed up warm cache loads:**
   - Optimize `ImmutabilityAnalyzer` and `LockPropagation` fixed-point loops (worklists) and add an optional compact binary cache format so `mint` (`21M`) and `noir` (`183.5M`) complete well within `180s`.
4. **Eliminate remaining `lean_errors` & fix `repro` path/param edge cases:**
   - Guard against Lean prelude shadowing (e.g., `'String' has already been declared` in `noir`), remaining `Decidable`/`Repr ?m` elaboration errors on full-repo checks (`amber=116`, `hetzner-k3s=78`, `shards=60`, `lucky=29`), stray `../` prefix in `repro_code` when `--out` is outside repo root, and mapping counterexamples to formal parameter names instead of local variables.
5. **Expand MT recall to `class_getter`/`||=` hashes & scalar `@@` counters (plus Crystal 1.22 wording):**
   - Catch `Lucky::MimeType.accept_header_formats` (`class_getter` hash), `Shards::RESOLVER_CACHE` (`||=`), `Sidekiq::Processor::@@processed`/`@@failure`, and `Noir::PathScope::@@pinned_cwd`, and update `-Dpreview_mt` diagnostic wording for Crystal 1.22 `-Dexecution_context`.
