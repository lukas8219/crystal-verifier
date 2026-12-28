# Longitudinal Historical Bug-Detection Replay Report: `kemalcr/kemal` (`v1.10.0`..`master`)

- **Verifier:** `lukas8219/crystal-verifier` @ `1e21a04c0f9a1c4162c19548f9100f68081a1640` (post-PR #34)
- **Toolchain:** Crystal `1.22.3` (LLVM `18.1.3`), Shards `0.20.0`, Lean `4.16.0` (Lake `5.0.0`)
- **Target:** `kemalcr/kemal` `v1.10.0` (`1c7b33c`) through `master` HEAD (`e9833bf866d8ec78c42573ddd325233ade017239`) — 108 commits audited across 8 replay checkouts (`v1.10.0`, `v1.10.1`, `v1.11.0`, `v1.12.0`, `v1.13.0`, `v1.14.0`, `v1.15.0`, `master`)
- **Harness:** `/tmp/crystal-replay/kemal/driver.cr` (copied into all 10 detached worktrees as untracked `.replay_driver.cr`) + `/tmp/crystal-replay/kemal/manifest.yml` (`targets: ["Kemal*"]`, 9 `shared_roots`, 5 `boundaries.external_types`)
- **Blind-replay integrity:** Phase A outputs frozen with `sha256sum` before scoring (`/tmp/crystal-replay/kemal/results/{early,recent}_phase_a_done.txt`; 0 stderr bytes across all 80 CLI runs, 0 Crystal `1.22.3` semantic errors). Zero upstream side effects on `kemalcr/kemal`. Zero edits to `crystal-verifier/src/`, `spec/`, `lean/`, or `.github/workflows/`.
- **Canonical datasets:**
  - [corpus_kemal.jsonl](file:///home/antigravity/lukas8219/crystal-verifier/reports/historical_replay_kemal/corpus_kemal.jsonl) (`87` rows)
  - [replay_results.jsonl](file:///home/antigravity/lukas8219/crystal-verifier/reports/historical_replay_kemal/replay_results.jsonl) (`87` rows, 1-to-1 ID match, 0 duplicates, 0 missing, 0 `DEFERRED_BOUNDARY`)

---

## 1. Executive Scorecard

### 1.1 Headline Corpus & Recall Summary (Tuned vs Legacy/Raw Split)

Out of **87** corpus entries (`65` historical merged fixes + `19` Wave-1 manual bugs [`15` core `KML-01`..`KML-15` + `4` minor `KML-M1`..`KML-M4`] + `3` open issues), **66** are `in_scope_static: true` (`48` historical fixes, all `pre_existing_at_tag: true` + `15` Wave-1 core + `3` Wave-1 minor) and **21** are `OUT_OF_SCOPE` (`17` historical [incl. intra-PR `HK-06` verified absent at `v1.12.0`] + `1` Wave-1 minor `KML-M4` + `3` open issues `OI-716`/`OI-761`/`OI-783`).

| Slice / Pipeline | `in_scope` | `CAUGHT_DIRECT` | `CAUGHT_PARTIAL` | `MISSED` | Strict Direct Recall | Direct + Partial Recall |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Combined (all pipelines incl. `sweep_legacy.json`)** | **66** | **6** | **1** | **59** | **9.1%** (6/66) | **10.6%** (7/66) |
| Modern pipeline only (`sweep_tuned.jsonl` + `VCGen`, excl. legacy) | 66 | 3 (`HK-36`,`KML-04`,`KML-12`) | 1 (`HK-08`*) | 62 | **4.5%** (3/66) | **6.1%** (4/66) |
| `sweep_tuned.jsonl` (`StToMtAuditor`) alone | 66 | 0 | 1 (`HK-08`*) | 65 | **0.0%** (0/66) | **1.5%** (1/66) |
| `VCGen` (`check_json.json` / `check_agent.json`) alone | 66 | 3 (`HK-36`,`KML-04`,`KML-12`) | 0 | 63 | **4.5%** (3/66) | **4.5%** (3/66) |
| `sweep_legacy.json` (`MTAuditor`) alone | 66 | 3 (`KML-01`,`KML-02`,`KML-M2`) | 1 (`HK-08`*) | 62 | **4.5%** (3/66) | **6.1%** (4/66) |
| Historical fixes only (`HK-01`..`HK-65`) | 48 | 1 (`HK-36`) | 1 (`HK-08`*) | 46 | **2.1%** (1/48) | **4.2%** (2/48) |
| Wave-1 core 15 (`KML-01`..`KML-15`) | 15 | 4 (`01`,`02`,`04`,`12`) | 0 | 11 | **26.7%** (4/15) | **26.7%** (4/15) |
| Wave-1 minor 4 (`KML-M1`..`KML-M4`) | 3 | 1 (`KML-M2`) | 0 | 2 | **33.3%** (1/3) | **33.3%** (1/3) |

> **Honesty caveat on `HK-08` (`*`) and legacy-only catches:**
> 1. `KML-01` (P1), `KML-02` (P2), and `KML-M2` (P2) were caught **only by `sweep_legacy.json` (`MTAuditor`)** (and partially present in `sweep_raw.jsonl` — except `const:` collections for `KML-01`, which `StToMtAuditor` drops even in raw mode!). **All three were absent from `sweep_tuned.jsonl`.**
> 2. `HK-08` (`v1.12.0 -> v1.13.0`, PR #765) is scored **`CAUGHT_PARTIAL`** because `sweep_tuned.jsonl`, `sweep_raw.jsonl`, `sweep_legacy.json`, and `verify_bugs.jsonl` flagged the exact file, ivar, and mutating method (`Kemal::ParamParser#@url` mutated in `parse_url` at `src/kemal/param_parser.cr:158`). However, **root-cause tracing confirmed this fired due to the same `EscapeAnalyzer` callback-parameter over-approximation that produced the 7 `ParamParser` FPs on `master`** — it did not track `Radix::Result#params` cache aliasing or detect the missing `.dup`, so it **`PERSISTED`** unchanged in `v1.13.0`.
> 3. **Brand-new finding outside the 66-bug corpus denominator:** `sweep_tuned.jsonl` + `verify-bugs` DID newly catch and reproduce **`NEW-01`** (`P2`, MT): `Kemal::Config#@running` unsynchronized `Bool` race & `Kemal.stop` TOCTOU (see Section 4).

### 1.2 Recall by Release Tag (`pre_fix_tag`)

| `pre_fix_tag` | Total | `in_scope` | `CAUGHT_DIRECT` | `CAUGHT_PARTIAL` | `MISSED` | `OUT_OF_SCOPE` | Combined In-Scope Recall | Modern-Only (`tuned`+`VCGen`) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `v1.10.0` | 0 | 0 | 0 | 0 | 0 | 0 | — | — |
| `v1.10.1` | 2 | 1 | 0 | 0 | 1 | 1 | 0.0% (0/1) | 0.0% (0/1) |
| `v1.11.0` | 2 | 2 | 0 | 0 | 2 | 0 | 0.0% (0/2) | 0.0% (0/2) |
| `v1.12.0` | 16 | 12 | 0 | 1 | 11 | 4 | 8.3% (1/12) | 8.3% (1/12) |
| `v1.13.0` | 32 | 22 | 1 | 0 | 21 | 10 | 4.5% (1/22) | 4.5% (1/22) |
| `v1.14.0` | 10 | 8 | 0 | 0 | 8 | 2 | 0.0% (0/8) | 0.0% (0/8) |
| `v1.15.0` | 3 | 3 | 0 | 0 | 3 | 0 | 0.0% (0/3) | 0.0% (0/3) |
| `master` | 22 | 18 | 5 | 0 | 13 | 4 | 27.8% (5/18) | 11.1% (2/18) |
| **TOTAL** | **87** | **66** | **6** | **1** | **59** | **21** | **10.6% (7/66)** | **6.1% (4/66)** |

### 1.3 Recall by Severity (`P0` → `P4`)

| Severity | Total | `in_scope` | `CAUGHT_DIRECT` | `CAUGHT_PARTIAL` | `MISSED` (A / B / C) | `OUT_OF_SCOPE` | Combined In-Scope Recall |
| --- | ---: | ---: | ---: | ---: | --- | ---: | ---: |
| `P0` | 5 | 5 | 0 | 0 | 5 (1 / 4 / 0) | 0 | 0.0% (0/5) |
| `P1` | 23 | 20 | 2 | 0 | 18 (2 / 16 / 0) | 3 | 10.0% (2/20) |
| `P2` | 38 | 27 | 3 | 1 | 23 (4 / 18 / 1) | 11 | 14.8% (4/27) |
| `P3` | 19 | 14 | 1 | 0 | 13 (4 / 7 / 2) | 5 | 7.1% (1/14) |
| `P4` | 2 | 0 | 0 | 0 | 0 (0 / 0 / 0) | 2 | — |

*(Zero `P4` bugs were `in_scope_static: true`; the 2 `P4` corpus entries are open non-bug issues `OI-716` and `OI-761`. Separately, 7 of the 9 `VCGen:AddChecked` gaps on `master` are theoretical `P4` `wontfix` overflows — see Section 1.5.)*

### 1.4 Per-Tag Phase A Artifact Counts (Strictly Blind Runs)

| Tag | Types / Fns | `sweep_legacy` | `sweep_tuned` | `sweep_raw` | `bughunt` / `lib` | `verify_bugs` | `check_json` (tot/dis/gap, `le`) | `repro` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `v1.10.0` | 43 / 324 | 61 (`MT001`:7, `MT002`:54) | 9 (`MT001`:4, `MT002`:4, `MT005`:1) | 67 (`MT001`:56, `MT002`:10, `MT005`:1) | 0 / 0 | 8 bug / 1 safe | 8 / 0 / 8, `le`=2 | 8 `NEEDS_HARNESS` |
| `v1.10.1` | 43 / 326 | 62 (`MT001`:8, `MT002`:54) | 9 (`MT001`:4, `MT002`:4, `MT005`:1) | 68 (`MT001`:57, `MT002`:10, `MT005`:1) | 0 / 0 | 8 bug / 1 safe | 8 / 0 / 8, `le`=2 | 8 `NEEDS_HARNESS` |
| `v1.11.0` | 44 / 347 | 63 (`MT001`:8, `MT002`:55) | 9 (`MT001`:4, `MT002`:4, `MT005`:1) | 72 (`MT001`:61, `MT002`:10, `MT005`:1) | 0 / 0 | 8 bug / 1 safe | 9 / 0 / 9, `le`=2 | 9 `NEEDS_HARNESS` |
| `v1.12.0` | 47 / 364 | 66 (`MT001`:8, `MT002`:58) | 9 (`MT001`:4, `MT002`:4, `MT005`:1) | 75 (`MT001`:61, `MT002`:13, `MT005`:1) | 0 / 0 | 8 bug / 1 safe | 9 / 0 / 9, `le`=2 | 9 `NEEDS_HARNESS` |
| `v1.13.0` | 49 / 389 | 66 (`MT001`:8, `MT002`:58) | 9 (`MT001`:4, `MT002`:4, `MT005`:1) | 77 (`MT001`:63, `MT002`:13, `MT005`:1) | 0 / 0 | 8 bug / 1 safe | 9 / 0 / 9, `le`=2 | 9 `NEEDS_HARNESS` |
| `v1.14.0` | 51 / 437 | 76 (`MT001`:10, `MT002`:66) | 9 (`MT001`:4, `MT002`:4, `MT005`:1) | 92 (`MT001`:73, `MT002`:18, `MT005`:1) | 1 / 1 | 8 bug / 1 safe | 12 / 3 / 9, `le`=4 | 9 `NEEDS_HARNESS` |
| `v1.15.0` | 52 / 450 | 78 (`MT001`:10, `MT002`:67, `SG001`:1) | 9 (`MT001`:4, `MT002`:4, `MT005`:1) | 97 (`MT001`:75, `MT002`:21, `MT005`:1) | 1 / 1 | 8 bug / 1 safe | 12 / 3 / 9, `le`=2 | 9 `NEEDS_HARNESS` |
| `master` | 53 / 455 | 76 (`MT001`:10, `MT002`:65, `SG001`:1) | 9 (`MT001`:4, `MT002`:4, `MT005`:1) | 97 (`MT001`:75, `MT002`:21, `MT005`:1) | 1 / 1 | 8 bug / 1 safe | 12 / 3 / 9, `le`=2 | 9 `NEEDS_HARNESS` |

- **`sweep_tuned_agent.json`** matched `sweep_tuned.jsonl` (9 findings) and **`check_agent.json`** matched `check_json.json` (9 gaps) on all 8 tags.
- **`v1.14.0` spikes:** `BUG003` onset (`HK-35` introduced `IO.copy(upload.body, file).to_u64` at `src/kemal/file_upload.cr:33`), `lean_errors` briefly rose `2 -> 4` (lines 70 & 128), and `discharged_vcs` rose `0 -> 3`.
- **`v1.15.0` onset:** `SG001_MUTATING_HASH_DEFAULT` appeared when `HK-60` added the local memoization hash `scoped` in `Kemal::Router#register_routes` (`src/kemal/router.cr:223`).
- **`v1.15.0 -> master` legacy `78 -> 76`:** `exception_handler.cr` replaced separate `empty?`/`has_key?`/`[]` calls on `const:ERROR_HANDLERS` with `[]?`.
- **Manifest `targets: ["Kemal*"]` scope exclusions:** 19 `MISSED` in-scope rows touch `src/kemal/helpers/*` or `src/kemal/ext/*` (at least 8 exclusively or primarily in top-level/reopened methods excluded by `Kemal*`, notably `HK-22`, `HK-26`, `HK-38`, `HK-45`, `HK-55`, `HK-65` partial, `KML-10`, `KML-11`; also `HK-15` `send_file` and `render_500` in `HK-04`/`HK-11`).

### 1.5 Recall & Precision / FP Rate by Rule (`audit_master`, `.replay_driver.cr`)

| Pipeline | Rule | Master Total | TP | FP | Precision | FP Rate | Excl. `wontfix` | Corpus Bugs Caught (All Tags) | FP Breakdown / Note |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |
| Legacy `sweep` (`json`) | `MT000_GLOBAL_MUT_WITHOUT_LOCK` | 0 | 0 | 0 | — | — | — | — | — |
| Legacy `sweep` (`json`) | `MT001_MULTIWORD_TEARING` | 10 | 0 | 10 | 0.0% | 100.0% | 0.0% | — | `fp_boot`=9, `fp_other`=1 (`FileUpload#@tempfile` cond.) |
| Legacy `sweep` (`json`) | `MT002_COLLECTION_RACE` | 65 | 45 | 20 | 69.2% | 30.8% | 69.2% | `KML-01`, `KML-02`, `KML-M2`, `HK-08` *(partial)* | `fp_boot`=6, `fp_other`=14 (13 `ParamParser`, 1 `routes=:routes`) |
| Legacy `sweep` (`json`) | `MT003` / `MT004` / `MT005` / `MT006` / `MT007` / `MT008` | 0 | 0 | 0 | — | — | — | — | — |
| Legacy `sweep` (`json`) | `SG001_MUTATING_HASH_DEFAULT` | 1 | 0 | 1 | 0.0% | 100.0% | 0.0% | — | `fp_other`=1 (`router.cr:223` local memo hash) |
| Legacy `sweep` (`json`) | `CH001_UNUSED_CHANNEL` / `RV001_UNUSED_RESULT` | 0 | 0 | 0 | — | — | — | — | — |
| **Legacy `sweep` TOTAL** | **All** | **76** | **45** | **31** | **59.2%** | **40.8%** | **59.2%** | 3 direct + 1 partial | `fp_boot`=15, `fp_other`=16 |
| Tuned `StToMtAuditor` | `MT001` | 4 | 1 | 3 | 25.0% | 75.0% | 25.0% | **`NEW-01`** *(not in 66)* | `fp_other`=3 (`ParamParser#{@body,@cached_body,@query}`) |
| Tuned `StToMtAuditor` | `MT002` | 4 | 0 | 4 | 0.0% | 100.0% | 0.0% | `HK-08` *(partial, v1.12.0)* | `fp_other`=4 (`ParamParser#{@all_files,@files,@json,@url}`) |
| Tuned `StToMtAuditor` | `MT005` | 1 | 0 | 1 | 0.0% | 100.0% | 0.0% | — | `fp_other`=1 (`ParamParser#@cached_body`; refuted safe) |
| **Tuned `StToMtAuditor` TOTAL** | **All (`MT000/003/004/006–008`=0)** | **9** | **1** | **8** | **11.1%** | **88.9%** | **11.1%** | 0 direct + 1 partial + `NEW-01` | **97 → 9 (10.78×, 90.7% compression)**; 8/8 FPs = `ParamParser` |
| Raw `StToMtAuditor` | `MT001` / `MT002` / `MT005` (findings) | 97 | 16 | 81 | 16.5% | 83.5% | 16.5% | `KML-02`, `KML-M2` (no `const:`!) | `fp_boot`=65, `fp_other`=15, `fp_dead`=1 (`MT001`: 4/75, `MT002`: 12/21, `MT005`: 0/1) |
| Raw `StToMtAuditor` | Clusters `(rule, root)` | 47 | 8 | 39 | 17.0% | 83.0% | 17.0% | — | `fp_boot`=29, `fp_other`=9, `fp_dead`=1 |
| `bug-hunt` (default & `--library-mode`) | `BUG003` (`BUG001/002/004/005`=0) | 1 | 0 | 1 | 0.0% | 100.0% | 0.0% | — | `fp_vc`=1 (`file_upload.cr:33` `IO.copy.to_u64`; auto-deduped by `agent-digest`) |
| `verify-bugs` | `PROVEN_BUG` | 8 | 1 | 7 | 12.5% | 87.5% | 12.5% | `NEW-01`, `HK-08` *(partial)* | 1 TP (`Config#@running`); 7 FP (unshared `ParamParser`) |
| `verify-bugs` | `REFUTED_SAFE` (`NEEDS_TRIAGE`=0) | 1 | — | 1 | 100.0% | — | — | — | Correctly refuted `MT005` on `ParamParser#@cached_body` (57 states); overall 2/9 (22.2%) |
| `VCGen` (`check --format=json`) | `AddChecked` (12 VCs, 3 discharged) | 9 gaps | 2 | 7 | 22.2% | 77.8% | **100.0%** (2/2) | `HK-36` *(v1.13.0)*, `KML-04`, `KML-12` | `wontfix`=7 (P4 `@handler_position += 1` ×6, `NullIO#@out_count` `Int64` ×1) |
| `VCGen` (separated) | `lean_errors` | 2 | — | — | — | — | — | — | Line 76: `Decidable (a = b)` & `Repr ?m.2382` (no longer misclassified as `unknown` gaps) |
| `repro --run` | Automated repro synthesis | 9 | 0 | — | — | — | — | — | All 8 (`v1.10.0`–`v1.10.1`) and 9 (`v1.11.0`–`master`) returned `NEEDS_HARNESS` (rc=0) |

### 1.6 Fix-Delta Verification Rate

- **Resolved historical catches evaluated across fix boundaries:** **2 / 2** (`100%` verified; **0** `DEFERRED_BOUNDARY`):
  - **`HK-08`** (`v1.12.0 -> v1.13.0`, PR #765): **`PERSISTED`** — identical SHA-256 fingerprint `183a2d558fe67166d48e6636accce9f4b142c6131f639c828acf4e3e04896f0c` shifted `:158#parse_url`/`:124#url` → `:160#parse_url`/`:126#url` in `sweep_tuned.jsonl`, `sweep_legacy.json`, `sweep_raw.jsonl`, and `verify_bugs.jsonl` (`PROVEN_COLLECTION_CORRUPTION`) despite `@url = url.dup` / `@url = new_url.dup`.
  - **`HK-36`** (`v1.13.0 -> v1.14.0`, PR #804): **`PERSISTED` (practical bug fixed, theoretical P4 remains)** — `v1.13.0` counterexample was `Int32` (`out_count = 0x00000001#32`, `slice__size = 0x7fffffff#32`, 2 GiB real overflow); `v1.14.0`–`master` widen `@out_count` to `Int64`, shifting the counterexample to `out_count = 0x7fffffff80000001#64` (8 EiB theoretical overflow).
- **Unfixed catches (`master`):** **5** (`KML-01`, `KML-02`, `KML-04`, `KML-12`, `KML-M2`) → `NA_UNFIXED`.
- **Clean Fix-Delta disappearance rate (0 false persistence):** **0 / 2** (`0.0%`). Honest takeaway: neither catch had its underlying root cause modeled tightly enough to vanish after the upstream patch (`HK-08` persisted from `ParamParser` over-approximation; `HK-36` persisted accurately as a real, albeit P4, unguarded `Int64` addition).

### 1.7 `ws_chat` P15 Baseline Comparison (`examples/websocket-chat/app.cr`, `targets/kemal.yml`)

| Metric | P15 (`docs/MT_CORPUS_REPORT.md`) | Live `1e21a04` (`ws_chat`) | Full Driver (`.replay_driver.cr`) |
| --- | --- | --- | --- |
| Raw `StToMtAuditor` findings | 84 (`MT001`=70, `MT002`=14) | **85** (TP=19, FP=66, prec=22.4%; 40 clusters) | 97 (TP=16, FP=81, prec=16.5%; 47 clusters) |
| Tuned `StToMtAuditor` findings | 3 (`MT002`=3: `messages`, `sockets`, `RouteHandler#@registered_methods`) | **3** (**3/3 = 100.0% TP**; `MT001`=1 `@running`, `MT002`=2 `messages`/`sockets`) | 9 (**1/9 = 11.1% TP**; `MT001`=4, `MT002`=4, `MT005`=1) |
| Raw → Tuned compression | 28.00× (96.4%) | **28.33× (96.5%)** | 10.78× (90.7%) |
| Legacy `sweep` (`--format=json`) | — | **51** (TP=39, FP=12, prec=76.5%) | 76 (TP=45, FP=31, prec=59.2%) |
| `bug-hunt` (default / `--library-mode`) | — | 1 / 1 (`BUG003` `fp_vc`) | 1 / 1 (`BUG003` `fp_vc`) |
| `verify-bugs` (`PROVEN_BUG` TP / total) | — | **3/3 (100.0%)** | 1/8 (12.5%); `REFUTED_SAFE`: 1/1 |

Live `1e21a04` matches P15 count (3 tuned findings) on `ws_chat` while swapping `RouteHandler#@registered_methods` (filtered out as `boot_only`) for `Kemal::Config#@running` (newly caught via `Process.on_terminate` in `CALLBACK_METHODS`).

### 1.8 Full Lean 4 `auto-verify`, `feedback`, `agent-digest`, & Baseline Ratchet

| `auto-verify` Metric (`--max-fns 500 --max-vcs 150`, Lean kernel ON) | `v1.10.0` (`1c7b33c`) | `master` (`e9833bf`) |
| --- | ---: | ---: |
| Exit code / wall-clock runtime | `0` / `17s` | `0` / `13s` |
| `total_live_fns` / `total_selected_fns` | `200` / `200` | `284` / `284` |
| `auto_pure_lean` / `auto_vc_discharged` / `auto_vc_failed` / `auto_monitor_invariant` | `2` / `0` / `8` / `0` | `4` / `2` / `9` / `0` |
| `needs_manual_lean` (`auto_covered_pct`) | `190` (`1.0%`) | `269` (**`2.1%`**) |
| `vcs_total` (`discharged` / `failed`) | `8` (`0` / `8`) | `11` (`2` / `9`) |
| `pure_lean_kernel_checked` / `pure_lean_kernel_ok` / `vc_lean_kernel_checked` | `true` / `true` / `true` | `true` / `true` / `true` |

- **`feedback` & `agent-digest`:** `feedback record --quiet` (10 entries: 1 `tp`, 8 `fp_other`, 1 `fp_vc`) exited `0` with 0 stderr bytes; `feedback stats` reported `observed_precision_pct=10.0%` and **0 `UNKNOWN` buckets**. Pre-feedback `agent-digest` emitted `17` active findings (`8 verify-bugs + 9 failed VCs`; **`BUG003` at `file_upload.cr:33` auto-deduplicated** via `auto_verify_master.json` `discharged_sites`). Post-feedback `agent-digest` (`--format=json` & `--format=agent-json`) suppressed all 7 `ParamParser` FPs, leaving `10` active findings (`1` `MT001` TP + `9` `VC_ADDCHECKED`).
- **SHA-256 fingerprint baseline ratchet (`v1.10.0` → `master`):** `sweep --init-baseline` saved 9 entries (`14s`, rc=0); `sweep --baseline` on `master` reported **`Suppressed 9 baselined findings; 0 net-new findings`** (`12s`, rc=0) — **100% (9/9) stability across 5 minor releases** (`324 -> 455` functions).

### 1.9 Wave 3b Before → After Lift & FP Delta (`feat/replay-kemal-generalist`)

Re-ran the newly built `bin/crystal-verifier` (branch `feat/replay-kemal-generalist`, 5 strictly-generalist changes, zero CIR schema changes, zero `lean/` edits, zero domain-specific rules) into `/tmp/crystal-replay/kemal/outputs_after/<tag>/` (leaving frozen Wave 2 outputs untouched under `/tmp/crystal-replay/kemal/outputs/`). All 52 CLI runs exited with expected return codes (`0`, or `1` for `check` with gaps) and **0 stderr bytes**.

#### Recall Lift (All 87 Rows / 66 `in_scope_static`)

| Slice / Pipeline | Before (`1e21a04`) | After (`feat/replay-kemal-generalist`) | Delta |
| --- | --- | --- | --- |
| **Combined (all pipelines incl. `sweep_legacy.json` & `sweep_raw.jsonl`)** | **6** direct (**9.1%**) + **1** partial (`HK-08`) = **7/66 (10.6%)** | **9** direct (**13.6%**) + **0** partial = **9/66 (13.6%)** | **+3 direct (+4.5 pp), -1 partial** |
| Modern pipeline only (`sweep_tuned` + `bug-hunt` + `VCGen`, excl. legacy/raw) | **3** direct (**4.5%**: `HK-36`,`KML-04`,`KML-12`) + **1** partial (`HK-08`) | **6** direct (**9.1%**: `HK-12`,`HK-36`,`KML-04`,`KML-12`,`KML-15`,`KML-M3`) + **0** partial | **+3 direct (2.0×), -1 partial** |
| Historical fixes only (`HK-01`..`HK-65`, 48 in-scope) | 1 direct (`HK-36`, 2.1%) + 1 partial (`HK-08`) | **2 direct (`HK-12`,`HK-36`, 4.2%)** + 0 partial | +1 direct, -1 partial |
| Wave-1 core 15 (`KML-01`..`KML-15`) | 4 direct (`01`,`02`,`04`,`12`, 26.7%) | **5 direct (`01`,`02`,`04`,`12`,`15`, 33.3%)** | +1 direct (+ `KML-01` restored in `sweep_raw`) |
| Wave-1 minor 4 (`KML-M1`..`KML-M4`, 3 in-scope) | 1 direct (`KML-M2`, 33.3%) | **2 direct (`KML-M2`,`KML-M3`, 66.7%)** | +1 direct |

- **New `CAUGHT_DIRECT` bugs (+3):**
  - **`HK-12`** (`P2`, `v1.12.0`): `BUG003` in `bughunt.jsonl` / `bughunt_lib.jsonl` at `src/kemal/event_stream.cr:21` (`send`, `Float64 -> Int32` on `retry.total_milliseconds`). **Fix-Delta (`v1.12.0 → v1.13.0`): `PERSISTED` (honest)** — `v1.13.0` widened `to_i` to `to_i64` at `src/kemal/event_stream.cr:33` with no finite/upper-bound guard, and `v1.14.0..master` use `to_u64` at `:45` checking only `!retry.negative?`.
  - **`KML-15`** (`P3`, `master`): `BUG003` in `bughunt.jsonl` / `bughunt_lib.jsonl` at `src/kemal/event_stream.cr:45` (`send`, `Float64 -> UInt64` on `retry.total_milliseconds`; also caught in `ws_chat` `bughunt_lib.jsonl`). Secondary empty-`data:` sub-bug in `each_sse_line` remains Cat B.
  - **`KML-M3`** (`P3`, `master`): `BUG006` in `bughunt.jsonl` / `bughunt_lib.jsonl` at `src/kemal/file_upload.cr:63` (`cleanup`, `File.exists?` + `File.delete(@path)` TOCTOU; also flagged on `v1.12.0..v1.13.0` at `:31`, `v1.14.0..v1.15.0` at `:63`, and `ws_chat` at `:63`).
- **Upgraded catch:** **`KML-01`** (`P1`, `master`) is no longer `sweep_legacy.json`-only — `sweep_raw.jsonl` now emits 15 `MT002` findings across all 5 `const:*` collections (`CUSTOM_HANDLERS`, `ERROR_HANDLERS`, `EXCEPTION_HANDLERS`, `FILTER_HANDLERS`, `HANDLERS`). On `master`, `boot_filter` still suppresses them in `sweep_tuned.jsonl` and `sweep_lib.jsonl` (`const=0`, because `--library-mode` retains `boot_filter: true` while `Config#clear`/`add_*` are classified `boot_only` under the `.replay_driver.cr` `Kemal.run` barrier). By contrast, `const:FILTER_HANDLERS` surfaced in `v1.12.0` `sweep_tuned.jsonl`/`sweep_lib.jsonl` (`src/kemal/config.cr:114`), and `const:ERROR_HANDLERS` surfaced in `ws_chat` `sweep_lib.jsonl` (`src/kemal/config.cr:196`).
- **Honest regression / trade-off:** **`HK-08`** (`P2`, `v1.12.0`) dropped from `CAUGHT_PARTIAL` → **`MISSED`** because fixing callback block-parameter scoping removed the `ParamParser` over-approximation (`ParamParser#@url` 0 hits across all tools and tags) that had coincidentally fired on `parse_url` without modeling `Radix::Result#params` aliasing / missing `.dup`.
- **Preserved baselines (0 unexpected regressions):** `HK-36`, `KML-04`, `KML-12` (`check_json.json` unchanged), `KML-02` (`route_handler.cr` legacy 14→14, raw 7), `KML-M2` (`filter_handler.cr` legacy 9→9, `websocket_handler.cr` 2→2, raw 11+1), and `NEW-01` (`Kemal::Config#@running`, identical SHA-256 fingerprint `30e24a47c9fba6e003a3167f3db361051571fe1b0c96acb71bafd548b78bd70e`).

#### FP Delta & Per-Tag Artifact Comparison (Before → After)

| Target | `sweep_legacy` | `sweep_tuned` (TP / total, prec) | `sweep_raw` (clusters, `const:`) | `sweep_lib` (`const:`) | `bughunt` / `bughunt_lib` | `verify_bugs` | `check_json` (tot/dis/gap, `le`) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `v1.12.0` | 66 → **54** (-12) | 9 → **2** (`MT001`:1, `MT002`:1 `const:FILTER_HANDLERS`) | 75 (40) → **76** (37, `const`=15) | 16 (`const`=1) | 0 → **2 / 2** (`BUG003`,`BUG006`) | 9 (8/1) → **2** (2 `PROVEN_BUG`) | 9/0/9, 2 → 9/0/9, 2 |
| `v1.13.0` | 66 → **54** (-12) | 9 → **1** (`MT001`:1 `NEW-01`) | 77 (41) → **78** (38, `const`=15) | 16 (`const`=0) | 0 → **2 / 2** (`BUG003`,`BUG006`) | 9 (8/1) → **1** (1 `PROVEN_BUG`) | 9/0/9, 2 → 9/0/9, 2 |
| `v1.14.0` | 76 → **62** (-14) | 9 → **1** (`MT001`:1 `NEW-01`) | 92 (45) → **92** (41, `const`=15) | 17 (`const`=0) | 1 (1 FP) → **2 / 2** (0 FP) | 9 (8/1) → **1** (1 `PROVEN_BUG`) | 12/3/9, 4 → 12/3/9, 4 |
| `v1.15.0` | 78 → **63** (-15, `SG001`: 1→0) | 9 → **1** (`MT001`:1 `NEW-01`) | 97 (47) → **97** (43, `const`=15) | 17 (`const`=0) | 1 (1 FP) → **2 / 2** (0 FP) | 9 (8/1) → **1** (1 `PROVEN_BUG`) | 12/3/9, 2 → 12/3/9, 2 |
| **`master`** | 76 (59.2%) → **61 (73.8% TP)** (-15: 13 `ParamParser`, 1 `tempfile`, 1 `SG001`; +0 added) | 9 (1/9 = 11.1%) → **1 (1/1 = 100.0%, 97.0× compression)** | 97 (47) → **97** (43: -15 non-const FPs, +15 `const:`, +0 other) | 17 (`const`=0) | 1 (0/1 = 0% TP) → **2 / 2 (2/2 = 100.0%, 0 FP)** | 9 (1/8 `PROVEN_BUG` = 12.5%) → **1 (1/1 = 100.0%, 0 FP)** | 12/3/9, 2 → 12/3/9, 2 |
| **`ws_chat`** | 51 → **50** (`SG001`: 1→0; +0 added) | **3/3 (100.0% TP)** → **3/3 (100.0% TP)** | 85 (40) → **94** (42, `const`=9) | 32 (`const`=1 `ERROR_HANDLERS`) | 1 (1 FP) → **1 / 2** (0 FP; `lib` adds `KML-15`) | **3/3 (100.0%)** → **3/3 (100.0%)** | — |

*(Note: `sweep_tuned_agent.json` matched `sweep_tuned.jsonl` on all 5 re-run tags: 2, 1, 1, 1, 1. `replay_results.jsonl` preserves every original Wave 2 Before field verbatim and adds `after_*` columns for all 87 rows.)*

---

## 2. Master Bug-by-Bug Table (All 87 Corpus Entries)

| ID | Source | Sev | Pre-Fix → Fixed | Submodule | Bug Class | In-Scope | Verdict | Rule / Output / Location Evidence | Fix-Delta | Miss Cat |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `HK-01` | hist | `P2` | `v1.10.1` → `v1.11.0` | WebSocketHandler | `cswsh_missing_origin_check` | no | `OUT_OF_SCOPE` | in_scope_static=false: opt-in WebSocket Origin validation feature (empty still allowed all until PR #766). Unrelated MT0 | — | — |
| `HK-02` | hist | `P1` | `v1.10.1` → `v1.11.0` | ParamParser | `resource_limit_bypass` | yes | `MISSED` | — | — | **B** (`resource_limit_policy`) |
| `HK-03` | hist | `P2` | `v1.11.0` → `v1.12.0` | FilterHandler | `duplicate_execution` | yes | `MISSED` | — | — | **B** (`filter_routing_semantics`) |
| `HK-04` | hist | `P1` | `v1.11.0` → `v1.12.0` | ExceptionHandler | `unhandled_exception` | yes | `MISSED` | — | — | **B** (`http_response_state_machine`) |
| `HK-05` | hist | `P1` | `v1.12.0` → `v1.13.0` | WebSocketHandler | `http_request_smuggling` | yes | `MISSED` | — | — | **B** (`ws_protocol_smuggling`) |
| `HK-06` | hist | `P2` | `v1.12.0` → `v1.13.0 *(intra-PR)*` | Handler | `radix_glob_overmatch` | no | `OUT_OF_SCOPE` | in_scope_static=false and pre_existing_at_tag=false: verified no method == "*" exists in v1.12.0 src/kemal/handler.cr; b | — | — |
| `HK-07` | hist | `P1` | `v1.12.0` → `v1.13.0` | EventStream | `crlf_injection` | yes | `MISSED` | — | — | **B** (`sse_protocol_injection`) |
| `HK-08` | hist | `P2` | `v1.12.0` → `v1.13.0` | ParamParser | `shared_mutable_state` | yes | **`CAUGHT_PARTIAL`** | `MT002`, `MT002_COLLECTION_RACE`, `PROVEN_COLLECTION_CORRUPTION` *[tuned_overapprox]* via `sweep_tuned.jsonl`, `sweep_tuned_agent.json`, `verify_bugs.jsonl`, `sweep_legacy.json`, `sweep_raw.jsonl`; `src/kemal/param_parser.cr:158 (parse_url); sweep_raw also flags src/kemal/param_parser.cr:114 (update_url_params)` | `PERSISTED` (over-approx) | — |
| `HK-09` | hist | `P1` | `v1.12.0` → `v1.13.0` | WebSocketHandler | `cswsh_default_allow_all` | no | `OUT_OF_SCOPE` | in_scope_static=false: security default/policy change (empty websocket_allowed_origins defaulted to allow-all). | — | — |
| `HK-10` | hist | `P3` | `v1.12.0` → `v1.13.0` | Config | `info_disclosure_header` | no | `OUT_OF_SCOPE` | in_scope_static=false: security hardening default change (X-Powered-By enabled by default). | — | — |
| `HK-11` | hist | `P1` | `v1.12.0` → `v1.13.0` | Helpers | `reflected_xss` | yes | `MISSED` | — | — | **B** (`html_escaping_xss_csp`) |
| `HK-12` | hist | `P2` | `v1.12.0` → `v1.13.0` | EventStream | `integer_overflow` | yes | `MISSED` | — | — | **A** (`numeric_float_to_int_cast`) |
| `HK-13` | hist | `P2` | `v1.12.0` → `v1.13.0` | ParamParser | `unhandled_parse_error` | yes | `MISSED` | — | — | **B** (`http_error_status_mapping`) |
| `HK-14` | hist | `P2` | `v1.12.0` → `v1.13.0` | WebSocketHandler | `protocol_defect` | no | `OUT_OF_SCOPE` | in_scope_static=false: RFC 6455 §4.1 non-GET HTTP method policy defect on WebSocket upgrade. | — | — |
| `HK-15` | hist | `P1` | `v1.12.0` → `v1.13.0` | Helpers | `unbounded_resource_amplification` | yes | `MISSED` | — | — | **B** (`http_range_dos_policy`) |
| `HK-16` | hist | `P1` | `v1.12.0` → `v1.13.0` | FilterHandler | `auth_filter_bypass` | yes | `MISSED` | — | — | **B** (`filter_routing_semantics`) |
| `HK-17` | hist | `P1` | `v1.12.0` → `v1.13.0` | FilterHandler | `auth_filter_bypass` | yes | `MISSED` | — | — | **B** (`filter_routing_semantics`) |
| `HK-18` | hist | `P2` | `v1.12.0` → `v1.13.0` | FilterHandler | `duplicate_execution` | yes | `MISSED` | — | — | **B** (`filter_routing_semantics`) |
| `HK-19` | hist | `P2` | `v1.12.0` → `v1.13.0` | RouteHandler | `stale_cache` | yes | `MISSED` | — | — | **B** (`route_cache_invalidation`) |
| `HK-20` | hist | `P1` | `v1.12.0` → `v1.13.0` | Handler | `resource_leak` | yes | `MISSED` | — | — | **B** (`middleware_lifecycle_cleanup`) |
| `HK-21` | hist | `P3` | `v1.13.0` → `v1.14.0` | EventStream | `signedness_bug` | yes | `MISSED` | — | — | **B** (`sse_protocol_retry_spec`) |
| `HK-22` | hist | `P2` | `v1.13.0` → `v1.14.0` | Helpers | `integer_overflow_and_range_bug` | yes | `MISSED` | — | — | **B** (`http_range_rfc9110`) |
| `HK-23` | hist | `P2` | `v1.13.0` → `v1.14.0` | Helpers | `protocol_defect` | no | `OUT_OF_SCOPE` | HTTP RFC 9110 content coding negotiation defect. | — | — |
| `HK-24` | hist | `P2` | `v1.13.0` → `v1.14.0` | RouteHandler | `protocol_defect` | no | `OUT_OF_SCOPE` | Breaking RFC 9110 HTTP semantics change. | — | — |
| `HK-25` | hist | `P1` | `v1.13.0` → `v1.14.0` | ExceptionHandler | `fail_open_debug_mode` | no | `OUT_OF_SCOPE` | Environment-name fail-open policy; requires domain knowledge of 'development' vs 'production'. | — | — |
| `HK-26` | hist | `P1` | `v1.13.0` → `v1.14.0` | Helpers | `data_race` | yes | `MISSED` | — | — | **A** (`const_mutable_collection_race`) |
| `HK-27` | hist | `P2` | `v1.13.0` → `v1.14.0` | ExceptionHandler | `reflected_xss` | yes | `MISSED` | — | — | **B** (`html_escaping_xss_csp`) |
| `HK-28` | hist | `P1` | `v1.13.0` → `v1.14.0` | EventStream | `resource_leak_dos` | yes | `MISSED` | — | — | **B** (`sse_head_protocol_interaction`) |
| `HK-29` | hist | `P0` | `v1.13.0` → `v1.14.0` | ParamParser | `unbounded_fd_exhaustion_dos` | yes | `MISSED` | — | — | **B** (`resource_limit_policy`) |
| `HK-30` | hist | `P2` | `v1.13.0` → `v1.14.0` | ParamParser | `resource_leak` | yes | `MISSED` | — | — | **A** (`disposable_value_overwrite_leak`) |
| `HK-31` | hist | `P2` | `v1.13.0` → `v1.14.0` | ParamParser | `logic_bug` | yes | `MISSED` | — | — | **B** (`lazy_init_contract`) |
| `HK-32` | hist | `P2` | `v1.13.0` → `v1.14.0` | StaticFileHandler | `unhandled_exception` | yes | `MISSED` | — | — | **B** (`http_error_status_mapping`) |
| `HK-33` | hist | `P2` | `v1.13.0` → `v1.14.0` | WebSocketHandler | `protocol_defect` | no | `OUT_OF_SCOPE` | RFC 9110 §10.2.1 / RFC 6455 Allow-header semantics; completed alongside #786. | — | — |
| `HK-34` | hist | `P1` | `v1.13.0` → `v1.14.0` | Config | `graceful_shutdown_bug` | no | `OUT_OF_SCOPE` | Real runtime bug depending on HTTP::Server#listen blocking semantics; changed shutdown_timeout default from 0 to 30.seco | — | — |
| `HK-35` | hist | `P2` | `v1.13.0` → `v1.14.0` | Other | `untrusted_header_and_double_open` | yes | `MISSED` | — | — | **B** (`upload_integrity_contract`) |
| `HK-36` | hist | `P1` | `v1.13.0` → `v1.14.0` | Handler | `integer_overflow` | yes | **`CAUGHT_DIRECT`** | `VCGen:AddChecked` *[vcgen]* via `check_json.json`, `check_agent.json`; `src/kemal/head_request_handler.cr:25` | `PERSISTED` (P4 `Int64`) | — |
| `HK-37` | hist | `P3` | `v1.13.0` → `v1.14.0` | Config | `incomplete_state_reset` | yes | `MISSED` | — | — | **B** (`config_reset_contract`) |
| `HK-38` | hist | `P3` | `v1.13.0` → `v1.14.0` | Helpers | `duplicate_header` | yes | `MISSED` | — | — | **B** (`http_header_semantics`) |
| `HK-39` | hist | `P3` | `v1.13.0` → `v1.14.0` | ExceptionHandler | `protocol_defect` | no | `OUT_OF_SCOPE` | HTTP Content-Type header mismatch on built-in error responses. | — | — |
| `HK-40` | hist | `P3` | `v1.13.0` → `v1.14.0` | ExceptionHandler | `missing_error_logging` | yes | `MISSED` | — | — | **C** (`observability_error_logging`) |
| `HK-41` | hist | `P3` | `v1.13.0` → `v1.14.0` | ParamParser | `bare_rescue` | yes | `MISSED` | — | — | **A** (`bare_rescue_swallow`) |
| `HK-42` | hist | `P3` | `v1.13.0` → `v1.14.0` | StaticFileHandler | `info_disclosure` | no | `OUT_OF_SCOPE` | HTTP directory-existence oracle policy. | — | — |
| `HK-43` | hist | `P2` | `v1.13.0` → `v1.14.0` | WebSocketHandler | `missing_closed_check` | yes | `MISSED` | — | — | **B** (`http_response_state_machine`) |
| `HK-44` | hist | `P2` | `v1.13.0` → `v1.14.0` | ParamParser | `api_parsing_defect` | no | `OUT_OF_SCOPE` | HTTP media-type parsing semantics (RFC 6839). | — | — |
| `HK-45` | hist | `P2` | `v1.13.0` → `v1.14.0` | Helpers | `header_injection_quoting` | yes | `MISSED` | — | — | **B** (`http_header_quoting_rfc6266`) |
| `HK-46` | hist | `P2` | `v1.13.0` → `v1.14.0` | FilterHandler | `env_parity_and_macro_shadowing` | no | `OUT_OF_SCOPE` | Test-environment parity and Crystal spec macro shadowing. | — | — |
| `HK-47` | hist | `P1` | `v1.13.0` → `v1.14.0` | Other | `fd_leak` | yes | `MISSED` | — | — | **B** (`fd_capacity_architecture`) |
| `HK-48` | hist | `P2` | `v1.13.0` → `v1.14.0` | ExceptionHandler | `response_corruption` | yes | `MISSED` | — | — | **B** (`http_response_state_machine`) |
| `HK-49` | hist | `P1` | `v1.13.0` → `v1.14.0` | Handler | `data_race` | yes | `MISSED` | — | — | **A** (`delegated_ivar_write_race`) |
| `HK-50` | hist | `P2` | `v1.13.0` → `v1.14.0` | WebSocketHandler | `protocol_defect` | no | `OUT_OF_SCOPE` | Refinement of RFC 6455 non-GET upgrade handling (#773). | — | — |
| `HK-51` | hist | `P0` | `v1.13.0` → `v1.14.0` | RouteHandler | `auth_bypass_key_confusion` | yes | `MISSED` | — | — | **B** (`route_key_injectivity`) |
| `HK-52` | hist | `P3` | `v1.13.0` → `v1.14.0` | CLI | `unhandled_exception` | yes | `MISSED` | — | — | **C** (`cli_error_ux`) |
| `HK-53` | hist | `P1` | `v1.14.0` → `v1.15.0` | WebSocketHandler | `http_request_smuggling` | yes | `MISSED` | — | — | **B** (`ws_protocol_smuggling`) |
| `HK-54` | hist | `P2` | `v1.14.0` → `v1.15.0` | Helpers | `protocol_defect` | no | `OUT_OF_SCOPE` | HTTP RFC 9110 §13.1.5 validator semantics. | — | — |
| `HK-55` | hist | `P0` | `v1.14.0` → `v1.15.0` | Helpers | `use_after_free_heap_disclosure` | yes | `MISSED` | — | — | **A** (`linear_typestate_after_finish`) |
| `HK-56` | hist | `P2` | `v1.14.0` → `v1.15.0` | StaticFileHandler | `protocol_defect` | no | `OUT_OF_SCOPE` | HTTP static-handler routing / canonicalization policy. | — | — |
| `HK-57` | hist | `P1` | `v1.14.0` → `v1.15.0` | ExceptionHandler | `http_response_splicing` | yes | `MISSED` | — | — | **B** (`http_response_state_machine`) |
| `HK-58` | hist | `P0` | `v1.14.0` → `v1.15.0` | RouteHandler | `auth_bypass_key_confusion` | yes | `MISSED` | — | — | **B** (`route_key_injectivity`) |
| `HK-59` | hist | `P1` | `v1.14.0` → `v1.15.0` | FilterHandler | `auth_filter_bypass` | yes | `MISSED` | — | — | **B** (`filter_routing_semantics`) |
| `HK-60` | hist | `P1` | `v1.14.0` → `v1.15.0` | FilterHandler | `auth_filter_bypass` | yes | `MISSED` | — | — | **B** (`filter_routing_semantics`) |
| `HK-61` | hist | `P1` | `v1.14.0` → `v1.15.0` | FilterHandler | `auth_filter_bypass` | yes | `MISSED` | — | — | **B** (`filter_routing_semantics`) |
| `HK-62` | hist | `P2` | `v1.14.0` → `v1.15.0` | FilterHandler | `closed_response_continuation` | yes | `MISSED` | — | — | **B** (`http_response_state_machine`) |
| `HK-63` | hist | `P2` | `v1.15.0` → `master` | ParamParser | `unhandled_parse_error` | yes | `MISSED` | — | — | **C** (`stdlib_undocumented_exceptions`) |
| `HK-64` | hist | `P0` | `v1.15.0` → `master` | StaticFileHandler | `symlink_path_traversal` | yes | `MISSED` | — | — | **B** (`static_path_containment`) |
| `HK-65` | hist | `P2` | `v1.15.0` → `master` | ExceptionHandler | `stale_response_metadata` | yes | `MISSED` | — | — | **B** (`http_response_state_machine`) |
| `KML-01` | wave1 | `P1` | `master` → `unfixed` | Config | `data_race_and_deadlock` | yes | **`CAUGHT_DIRECT`** | `MT002_COLLECTION_RACE` *[legacy_only]* via `sweep_legacy.json`; `src/kemal/config.cr:161-272 (plus src/kemal.cr:122, exception_handler.cr:38,45,72,105, filter_handler.cr:114, route_handler.cr:332)` | `NA_UNFIXED` | — |
| `KML-02` | wave1 | `P2` | `master` → `unfixed` | RouteHandler | `data_race` | yes | **`CAUGHT_DIRECT`** | `MT002_COLLECTION_RACE` *[legacy_only]* via `sweep_legacy.json`; `src/kemal/route_handler.cr:140,192,197,245,246,257,258,274,275,368,369` | `NA_UNFIXED` | — |
| `KML-03` | wave1 | `P2` | `master` → `unfixed` | ParamParser | `integer_truncation_bypass` | yes | `MISSED` | — | — | **A** (`narrowing_parse_guard_bypass`) |
| `KML-04` | wave1 | `P2` | `master` → `unfixed` | ParamParser | `integer_overflow` | yes | **`CAUGHT_DIRECT`** | `VCGen:AddChecked` *[vcgen]* via `check_json.json`, `check_agent.json`; `src/kemal/param_parser.cr:277` | `NA_UNFIXED` | — |
| `KML-05` | wave1 | `P2` | `master` → `unfixed` | WebSocketHandler | `origin_validation_bypass` | yes | `MISSED` | — | — | **B** (`ws_same_origin_security`) |
| `KML-06` | wave1 | `P2` | `master` → `unfixed` | RouteHandler | `stale_cache` | yes | `MISSED` | — | — | **B** (`route_cache_invalidation`) |
| `KML-07` | wave1 | `P2` | `master` → `unfixed` | RouteHandler | `stale_cache` | yes | `MISSED` | — | — | **B** (`route_cache_invalidation`) |
| `KML-08` | wave1 | `P2` | `master` → `unfixed` | ParamParser | `broken_state_on_exception` | yes | `MISSED` | — | — | **A** (`guard_flag_after_throwing_io`) |
| `KML-09` | wave1 | `P2` | `master` → `unfixed` | Handler | `path_normalization_bypass` | yes | `MISSED` | — | — | **B** (`path_normalization_security`) |
| `KML-10` | wave1 | `P3` | `master` → `unfixed` | Helpers | `malformed_input_handling` | yes | `MISSED` | — | — | **B** (`http_range_rfc9110`) |
| `KML-11` | wave1 | `P3` | `master` → `unfixed` | Helpers | `unhandled_key_error` | yes | `MISSED` | — | — | **A** (`unchecked_map_index`) |
| `KML-12` | wave1 | `P3` | `master` → `unfixed` | ParamParser | `integer_overflow` | yes | **`CAUGHT_DIRECT`** | `VCGen:AddChecked` *[vcgen]* via `check_json.json`, `check_agent.json`; `src/kemal/param_parser.cr:53` | `NA_UNFIXED` | — |
| `KML-13` | wave1 | `P3` | `master` → `unfixed` | RouteHandler | `missing_bounds_guard` | yes | `MISSED` | — | — | **B** (`lru_capacity_invariant`) |
| `KML-14` | wave1 | `P3` | `master` → `unfixed` | Handler | `class_key_mismatch` | yes | `MISSED` | — | — | **B** (`handler_inheritance_contract`) |
| `KML-15` | wave1 | `P3` | `master` → `unfixed` | EventStream | `integer_overflow_and_empty_data` | yes | `MISSED` | — | — | **A** (`numeric_float_to_int_cast`) |
| `KML-M1` | wave1-minor | `P3` | `master` → `unfixed` | Config | `incomplete_state_reset` | yes | `MISSED` | — | — | **B** (`config_reset_contract`) |
| `KML-M2` | wave1-minor | `P2` | `master` → `unfixed` | WebSocketHandler | `data_race` | yes | **`CAUGHT_DIRECT`** | `MT002_COLLECTION_RACE` *[legacy_only]* via `sweep_legacy.json`; `src/kemal/filter_handler.cr:148,151,159,166,167,232,238; src/kemal/websocket_handler.cr:50,67` | `NA_UNFIXED` | — |
| `KML-M3` | wave1-minor | `P3` | `master` → `unfixed` | Other | `toctou_race` | yes | `MISSED` | — | — | **A** (`filesystem_toctou`) |
| `KML-M4` | wave1-minor | `P3` | `master` → `unfixed` | Helpers | `double_html_escape` | no | `OUT_OF_SCOPE` | Minor observation in evals/kemal.md §3; cosmetic fallout from HK-11 (c7a6f82 / GHSA-2x8p-5jvx-v7jw). | — | — |
| `OI-716` | open | `P4` | `master` → `unfixed` | StaticFileHandler | `enhancement_non_bug` | no | `OUT_OF_SCOPE` | out of static scope | — | — |
| `OI-761` | open | `P4` | `master` → `unfixed` | Other | `design_docs_non_bug` | no | `OUT_OF_SCOPE` | out of static scope | — | — |
| `OI-783` | open | `P3` | `master` → `unfixed` | ExceptionHandler | `feature_request_with_compat_bug` | no | `OUT_OF_SCOPE` | Primary issue is HTTP/2 enhancement (help wanted). Dan-Do comment documents a compat defect when paired with external ke | — | — |

---

## 3. Blind-Spot Taxonomy & `crystal-verifier` Generalist Roadmap

### 3.1 Exact A / B / C Breakdown (All 59 `MISSED` Bugs)

| Category | Count | % of 59 `MISSED` | By Severity (`P0`/`P1`/`P2`/`P3`) | Summary |
| --- | ---: | ---: | --- | --- |
| **A — Generalist Static / MT / VCGen Gap** | **11** | **18.6%** | `1` / `2` / `4` / `4` | Fixable inside `crystal-verifier` with **zero** Kemal/HTTP/domain hardcoding |
| **B — Spec-Dependent Domain Invariant** | **45** | **76.3%** | `4` / `16` / `18` / `7` | Requires domain-specific Lean 4 specs in a consumer repo (routing, RFC 6455/9110/6266, SSE, response state machine, path containment, resource-limit policy) |
| **C — Outside Static / Formal Scope** | **3** | **5.1%** | `0` / `0` / `1` / `2` | `HK-63` (undocumented stdlib exceptions), `HK-40` (error-logging UX), `HK-52` (CLI `OptionParser` UX) |
| **Total `MISSED`** | **59** | **100.0%** | `5` / `18` / `23` / `13` | (`+ 6 CAUGHT_DIRECT + 1 CAUGHT_PARTIAL + 21 OUT_OF_SCOPE = 87`) |

*(Note on `KML-15`: primary bug `retry.total_milliseconds.to_u64` overflow is Category A; secondary sub-bug `each_sse_line` omitting `data:` on `""` is Category B.)*

### 3.2 Root Causes Verified Directly in `crystal-verifier/src/`

Read-only inspection of `src/` + CIR execution (`diag_escape.cr` against `/tmp/crystal-replay/kemal/smoke/extract_master.cir.json`) identified the **exact** code-level root causes behind every high-signal FP and Category A miss:

1. **Why `StToMtAuditor` emitted 8 `ParamParser` FPs (and `verify-bugs` 7 `PROVEN_BUG` FPs, and `HK-08` persisted):**
   - `EscapeAnalyzer` (`src/analysis/escape_analyzer.cr:360-405`) enters `CALLBACK_METHODS` blocks (`get`, `post`, `ws`, `before_all`, `on_terminate`, etc.) with `spawn_locals: Set(String).new` and **never checks whether a `var` inside the callback is a block parameter vs an outer local**.
   - In `driver.cr`, `env` in `post "/submit" do |env|` is a per-invocation callback block parameter (never assigned outside the callback in `<main>`). Line 392 calls `mark_local_escaped("<main>", "env")` and line 393 marks `HTTP::Server::Context` globally `Shared`.
   - `propagate_fixed_point` (`src/analysis/escape_analyzer.cr:1121-1126`) then marks **`Kemal::ParamParser`** globally `Shared` (`escape_reasons["Kemal::ParamParser"] = "receiver of call Kemal::ParamParser#body from shared function <main>"`), which cascades through `ParamParser#@all_files` to **`Kemal::FileUpload`** (`FileUpload#@tempfile`)!
   - By contrast, genuine outer captures like `messages` and `sockets` in `examples/websocket-chat/app.cr` **are** assigned in `<main>` outside the `ws` callback block.
2. **Why `StToMtAuditor` dropped `KML-01`, `KML-02`, and `KML-M2` while `sweep_legacy.json` caught them:**
   - **`KML-01` (`const:` collections):** `MTAuditor` (`src/analysis/mt_auditor.cr:46,576-578`) tracks `const:` mutable collections (`GLOBAL_MUTABLE_COLLECTIONS = Set{"Hash", "Deque", "Set", "Array", "Radix::Tree"}`), producing 30 diagnostics across `HANDLERS`, `CUSTOM_HANDLERS`, `FILTER_HANDLERS`, `ERROR_HANDLERS`, `EXCEPTION_HANDLERS`. `StToMtAuditor#resolve_root_for_receiver` (`src/analysis/st_to_mt_auditor.cr:1496-1525`) only handles `"ivar"`, `"cvar"`, and `"global"` — **dropping `"const"`/`"path"` completely**, even in `--ablation-raw` mode (`0` `const:` findings in `sweep_raw.jsonl`!). The exact same gap hides `CONTENT_FOR_BLOCKS` (`HK-26`).
   - **`KML-02` & `KML-M2` (`boot_only` + `UNSAFE_COLLECTIONS`):**
     - `diag_escape.cr` confirmed `Kemal::RouteHandler#call`, `lookup_route`, `allowed_methods`, `FilterHandler#call`, `call_block_for_path_type`, and `WebSocketHandler#call` were **all** classified into `exec_ctx.boot_only_fns` because `Kemal.run` dispatches to `HTTP::Handler#call` across Crystal stdlib's `HTTP::Server#listen`, invisible to static `fn_callees`. Rule C1 (`src/analysis/st_to_mt_auditor.cr:995-999`) therefore filtered out every `RouteHandler`, `FilterHandler`, and `WebSocketHandler` access in `sweep_tuned.jsonl`. (Note: in a closed-world app where routes/filters are registered strictly pre-`Kemal.run`, boot-only registration happens-before serving; the bugs are real in `--library-mode` or if routes/filters are mutated dynamically after startup.)
     - Additionally, `StToMtAuditor::UNSAFE_COLLECTIONS` (`src/analysis/st_to_mt_auditor.cr:219`) omits non-stdlib trees (only `Hash`, `Deque`, `Set`, `Array`), so `Radix::Tree#add`/`#find` did not appear as `MT002` even in `sweep_raw.jsonl`.
3. **Why `BugHunter` flagged `src/kemal/file_upload.cr:33` (`IO.copy.to_u64`):**
   - `PathEnv` (`src/backend/path_env.cr:399-417,829-834`) already models `IO.copy(...) >= 0`, enabling `auto-verify`/`VCGen` to discharge `file_upload.cr:33`. `BugHunter#check_narrowing_cast` (`src/analysis/bug_hunter.cr:548-590`) lacks that stdlib non-negativity contract.
4. **Why `HK-12` (`retry.total_milliseconds.to_i`) & `KML-15` (`retry.total_milliseconds.to_u64`) were missed despite `IntCastChecked`:**
   - Verified in `extract_master.cir.json`: `EventStream#send` **already emits** `CIR::PrimOp::IntCastChecked` (`"name": "to_u64"`, arg `"type_name": "Float64"`). Both `BugHunter#check_narrowing_cast` (`src/analysis/bug_hunter.cr:560`: `INT_INFO[src_t]?`) and `VCGen.should_skip_op?` (`src/backend/vcgen.cr:440`: `INT_WIDTHS.has_key?(src_t)`) drop non-integer sources like `Float64`.
5. **Why `SG001` fired on `src/kemal/router.cr:223` (local `Hash.new`):**
   - `SubsetGate.check` (`src/frontend/subset_gate.cr:32-41,87-92`, invoked from `src/cli.cr:626,974`; see also `src/frontend/cir_dumper.cr:929`) flags every mutating `Hash.new` default block unconditionally regardless of whether the hash escapes. That is right for strict Lean read-purity subset checking (`check`), but produces an MT FP during `sweep` on purely local memoization hashes.
6. **Why `HK-49` (`PathHandler#@handler.next = self.next`) had 0 hits even in raw/legacy:**
   - Two causes: (a) `Kemal::PathHandler` was omitted from `manifest.yml` `shared_roots` and not captured in a callback (`esc.escape_reasons["Kemal::PathHandler"] == nil`), and (b) `StToMtAuditor#walk_stmt` checks direct `@ivar = ...` writes, not delegated field mutations (`@handler.next = ...`).
7. **Why `VCGen` emitted `7` P4 `wontfix` gaps + `2` `lean_errors`:**
   - `VCGen.unit_step_counter?` (`src/backend/vcgen.cr:383-400`) returns `false` for ivars (`tgt.starts_with?('@')`), emitting 6 theoretical `Int32::MAX` gaps for `@handler_position += 1` in `Config#setup_*`; `NullIO#@out_count += slice.bytesize` is a genuine unguarded `Int64` addition. The 2 `lean_errors` stem from line 76 (`Decidable (a = b)` and `Repr ?m.2382`).

### 3.3 All 11 Category A Patterns — Ranked & Wave 3b (`tool-improver`) Gate Decision

> **Wave 3b (`tool-improver`) Gate: `GO`**
> There are **5 high-signal, strictly-generalist, low-FP patterns** (well above the ≥2 threshold) requiring **zero CIR schema changes**, **zero `lean/` axiom changes**, and **zero Kemal/HTTP/route/WebSocket/SSE/static-file hardcoding**.

| Rank | Pattern | Exact `src/` Target | Trigger / FP Guard | Expected `kemal` Impact (Before → After) | Wave 3b? |
| ---: | --- | --- | --- | --- | :---: |
| **1** | **Callback block-parameter scoping** | `src/analysis/escape_analyzer.cr` (L287–410) | Collect `outer_locals` (`fn.params` + locals assigned outside `in_spawn`/callback blocks). Inside `CALLBACK_METHODS` blocks, do not mark a `var` absent from `outer_locals` as escaped/shared. Keep `spawn` outer captures unchanged. | `sweep_tuned` FPs: **8 → 0** (prec **11.1% → 100.0%**); `verify-bugs` `PROVEN_BUG`: **1/8 → 1/1 (100.0%)**; `sweep_raw`: **-12 FPs**; `ws_chat`: **3/3 (100%)** kept. *Caveat:* drops `HK-08` `CAUGHT_PARTIAL` on `v1.12.0`. | **YES** |
| **2** | **`BUG003` `IO.copy` non-negativity contract** | `src/analysis/bug_hunter.cr` (L548–590) | Mirror `PathEnv` L399–417,829–834: suppress signed→unsigned `IntCastChecked` when `src` is `IO.copy(...)` and `src_w <= dst_w` (never suppress width narrowing). | `bug-hunt` (default & `--library-mode`) FPs on `v1.14.0`, `v1.15.0`, `master`, `ws_chat`: **1 → 0 (-100% FP)**. | **YES** |
| **3** | **`BUG003` `Float32`/`Float64 -> Int*/UInt*` casts** | `src/analysis/bug_hunter.cr` (L548–590) | Handle `CIR::PrimOp::IntCastChecked` when `src_t` in `{"Float32","Float64"}` and `dst_t` in `INT_INFO` with no dominating upper-bound/finite check (skip `lit_float`). Keep `VCGen` free of IEEE-754 Lean axioms. | **+2 direct catches** (`HK-12` P2 on `v1.12.0`, `KML-15` P3 on `master`; direct **6/66 → 8/66**, **9.1% → 12.1%**); **0 new FPs** on `audit_master`. | **YES** |
| **4** | **`StToMtAuditor` `const:` mutable-collection parity** | `src/analysis/st_to_mt_auditor.cr` (L740–782, L851–864, L1496–1525) | Track `"const"`/`"path"` roots matching `MTAuditor`; require ≥1 `COLLECTION_MUTATING_METHODS` call (excludes read-only constants); respect `boot_filter` and `--library-mode`. | Restores **`KML-01`** (P1, 5 `Config::*` global mutable constants) in `sweep_raw.jsonl` & `--library-mode` (plus **`HK-26`** P1 when top-level macros are in scope). **0 new FPs** on read-only constants. | **YES** |
| **5** | **`BUG006` filesystem check-then-act TOCTOU** *(+ optional `SG001` escape-gating in `sweep`)* | `src/analysis/bug_hunter.cr` (+ `src/cli.cr:626` / `src/frontend/subset_gate.cr`) | Flag `File.exists?(p)` guarding `File.delete(p)`/`File.unlink(p)` (suggest `File.delete?`). In `sweep` only, suppress `SG001` on non-escaping local hashes (keep strict `check` unchanged). | **`BUG006`:** **+1 direct catch** (`KML-M3` P3, `file_upload.cr:63`), **0 new FPs** on `audit_master`. **`SG001` scope:** **1 → 0 FP** (`router.cr:223`). | **YES** |
| 6 | Delegated field write `@a.b = val` (`HK-49` P1) | `src/analysis/st_to_mt_auditor.cr` | Track writes to `ivar.prop=` on shared roots + interface-dispatch reachability | **+1 catch** (`HK-49` P1); moderate complexity | Defer |
| 7 | Bare `rescue` lint (`HK-41` P3) | `src/analysis/bug_hunter.cr` | Flag bare `rescue` without exception class / re-raise | **+1 catch** (`HK-41` P3); moderate FP risk on legacy Crystal | Defer |
| 8 | Guard flag after throwing I/O (`KML-08` P2) | `src/analysis/bug_hunter.cr` | `@x_parsed = true` set after throwing I/O without `ensure` | **+1 catch** (`KML-08` P2); moderate FP risk | Defer |
| 9 | Disposable Hash overwrite leak (`HK-30` P2) | `src/analysis/bug_hunter.cr` | Map overwrite of type defining `close`/`cleanup` | **+1 catch** (`HK-30` P2); needs ownership inference | Defer |
| 10 | Narrowing `to_i?` guard bypass (`KML-03` P2) | `src/analysis/bug_hunter.cr` | `to_i?` returning `nil` before `<=` bound check | **+1 catch** (`KML-03` P2); **high FP risk** (`cli.cr:57` valid `to_i?`) | Skip |
| 11 | Unchecked `map[key]` lookup (`KML-11` P3) | `src/analysis/bug_hunter.cr` | `[]` without dominating `has_key?` | **+1 catch** (`KML-11` P3); **high FP risk** (also outside `Kemal*`) | Skip |
| 12 | `String::Builder` use-after-`to_s` (`HK-55` P0) | `src/analysis/region_isolation.cr` | Linear typestate forbidding write/capture after `.to_s` | **+1 catch** (`HK-55` P0); high effort + macro scope needed | Defer |

*Combined Wave 3b expected effect (Ranks 1–5) on `kemal`:*
- **Direct recall lift:** `6/66 (9.1%) -> 9/66 (13.6%)` (`+3` new catches: `HK-12`, `KML-15`, `KML-M3`), plus `KML-01` restored in `StToMtAuditor` raw/`--library-mode` (no longer `sweep_legacy.json`-only)!
- **False-positive collapse:** `sweep_tuned` **8 → 0 FPs** (100% precision on `master`, keeping `NEW-01`), `verify-bugs` **7 → 0 `PROVEN_BUG` FPs** (100% precision), `bug-hunt` **1 → 0 FPs** (0% FP rate), `SG001` in `sweep` **1 → 0 FPs**!
- *(Also clean up the 2 `lean_errors` at generated line 76 if trivial, as a separate polish item.)*

### 3.4 Wave 3b Execution Outcome (Actual Verified Results)

All 5 generalist improvements (Ranks 1–5) landed on branch `feat/replay-kemal-generalist` (branched from `1e21a04`), verified with **233/233 Crystal specs passing (0 failures, 0 errors)**, repo-wide `crystal tool format --check` exit 0, `make lean`, `make audit-axioms` (29 modules), and `make audit-negative` (6/6 adversarial traps rejected):

1. **Callback block-parameter scoping** ([`escape_analyzer.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/escape_analyzer.cr)): matched forecast exactly (`sweep_tuned` 8→0 FPs, `verify-bugs` 7→0 FPs, `sweep_raw` -15 non-const FPs, `sweep_legacy` -14 FPs, `ws_chat` 3/3 kept, `HK-08` `CAUGHT_PARTIAL` → `MISSED` honestly).
2. **`BUG003` `IO.copy` non-negativity contract** ([`bug_hunter.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/bug_hunter.cr)): matched forecast exactly (`file_upload.cr:33` FP 1→0 on `v1.14.0`, `v1.15.0`, `master`, `ws_chat`).
3. **`BUG003` `Float32`/`Float64 -> Int*/UInt*` unchecked casts** ([`bug_hunter.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/bug_hunter.cr)): matched forecast (+2 direct: `HK-12`, `KML-15`; 0 new FPs; handles both `IntCastChecked` and plain zero-arg cast `call` nodes). Honest Fix-Delta note: `HK-12` `PERSISTED` at `v1.13.0` (`Int32` → `Int64`, still unguarded).
4. **`StToMtAuditor` `const:` mutable-collection parity** ([`st_to_mt_auditor.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/st_to_mt_auditor.cr)): restored `KML-01` in `sweep_raw.jsonl` (+15 `const:*` findings on `master`, 0 read-only constant FPs). Honest nuance: `sweep_lib.jsonl` on `master` still showed `const=0` because `--library-mode` leaves `boot_filter: true` while `Config#clear`/`add_*` are classified `boot_only` under the `.replay_driver.cr` `Kemal.run` barrier (whereas `v1.12.0` tuned/lib surfaced `const:FILTER_HANDLERS` and `ws_chat` `sweep_lib` surfaced `const:ERROR_HANDLERS`).
5. **`BUG006` `File.exists?`/`File.file?` + `File.delete` TOCTOU & `SG001` escape-gating in `sweep`** ([`bug_hunter.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/analysis/bug_hunter.cr), [`subset_gate.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/frontend/subset_gate.cr), [`cli.cr`](file:///home/antigravity/lukas8219/crystal-verifier/src/cli.cr)): matched forecast (+1 direct: `KML-M3`, 0 new FPs; `SG001` FP 1→0 in `sweep` on `v1.15.0`, `master`, `ws_chat`, strict `check`/`verify` unchanged). Also added two-stmt temp-block unwrapping in `BugHunter#apply_cond_facts` so short-circuit `&&` guards propagate path facts cleanly.

*(Remaining Category A misses after Wave 3b: 8 — `HK-26`, `HK-49`, `HK-41`, `KML-08`, `KML-03`, `KML-11`, `HK-30`, `HK-55`; plus `HK-08` alias/dup gap.)*

---

## 4. New Unreported Bugs Found on `master` (`e9833bf`)

Full triage details and standalone repros live in `/tmp/crystal-replay/kemal/results/new_bugs_master.md` and `/tmp/crystal-replay/kemal/repros/`.

### 4.1 Confirmed Brand-New Bug (Beyond Wave-1 `evals/kemal.md`)

- **`NEW-01` (`P2`, MT) — Unsynchronized `Kemal::Config#@running` data race & `Kemal.stop` TOCTOU**
  - **Detected by:** `sweep_tuned.jsonl` (`MT001`, fingerprint `30e24a47c9fba6e003a3167f3db361051571fe1b0c96acb71bafd548b78bd70e`), `sweep_tuned_agent.json`, `sweep_raw.jsonl`, and `verify_bugs.jsonl` (`PROVEN_BUG` / `PROVEN_CONCURRENT_DATA_RACE`).
  - **Location:** `src/kemal/config.cr:24` (`property running`), `src/kemal.cr:51,95,99,131`.
  - **Root cause:** Unlike `Kemal::InitHandler` (which uses `Atomic`), `Config#@running` is a plain unsynchronized `Bool`. `src/kemal.cr:97-99` explicitly documents cross-fiber health-check reads during shutdown while `Kemal.stop` runs an unsynchronized check-then-set (`raise ... if !config.running` → `config.running = false`) and `Process.on_terminate` reads `Kemal.config.running` concurrently. Distinct from `KML-01` (global collections & `Config#setup`).
  - **Repro:** `crystal build -Dpreview_mt /tmp/crystal-replay/kemal/repros/repro_config_running_race.cr` with `CRYSTAL_WORKERS=4` (Crystal `1.22.3`):
    - `concurrent Kemal.stop both succeeded (TOCTOU race): 1/500`
    - `polling worker observed cfg.running = false: true`
  - **Suggested fix:** Change `@running` to `Atomic(Bool)` and use `compare_and_set(true, false)` in `Kemal.stop` (`.set(true)` in `Kemal.run`).

### 4.2 Conditional Unreported Hazards (Only If Caller Shares Per-Request Objects Across Fibers)

Not bugs under Kemal's standard single-fiber-per-request handling, documented because `crystal-verifier` flagged them and standalone `-Dpreview_mt` repros confirm failure if user handlers share `env`/`env.params`/`FileUpload` across parallel fibers:

- **`COND-01` (`P3`, conditional MT) — `Kemal::ParamParser` unsynchronized lazy parsing** (`src/kemal/param_parser.cr:96-107,128-131,149,164-175,202-209,246-249`). Flagged by `sweep_tuned.jsonl` (7 sites; `MT005` on `@cached_body` refuted safe), `verify_bugs.jsonl` (7 `PROVEN_BUG`), `sweep_legacy.json` (13 `MT002`). Repro: `/tmp/crystal-replay/kemal/repros/repro_param_parser_mt.cr` (`CRYSTAL_WORKERS=4`) → `ParamParser shared across 4 fibers raised exceptions: 4/800 calls` (`IndexError: Index out of bounds`).
- **`COND-02` (`P4`, conditional MT, `@[Deprecated]` API) — `Kemal::FileUpload#tempfile` lazy-init race / FD leak** (`src/kemal/file_upload.cr:24,57-59`, introduced in `v1.14.0`). Flagged by `sweep_legacy.json` (`MT001_MULTIWORD_TEARING`) & `sweep_raw.jsonl` (`MT001`). Repro: `/tmp/crystal-replay/kemal/repros/repro_fileupload_tempfile_mt.cr` (`CRYSTAL_WORKERS=4`) → `FileUpload#tempfile returned >1 distinct File instances (FD leak/race): 16/20`.

---

## 5. Stage 2 Decision Gate — Core Formal Verification (Lean 4) ROI Matrix

Combines exact **Category B** miss counts/severities (`45` domain-invariant bugs) with `auto-verify` `master` metrics (`284` live functions, `269` `needs_manual_lean`, `2.1%` auto-covered; `auto_monitor_invariant = 0` everywhere).

| Subsystem | Live Fns | `needs_manual_lean` | `auto_covered_pct` | `auto_vc_failed` | Cat-B Misses (Sev Breakdown) | Proof Target (If Built) | Recommendation |
| --- | ---: | ---: | ---: | ---: | --- | --- | --- |
| **`FilterHandler`** | 19 | 19 | 0.0% | 0 | **8** (`5 P1`, `3 P2`) | Filter-matching semantics (HEAD→GET effective method, trailing `/*`, `ws` inclusion, multi-match composition vs shadowing, stop-after-halt) | **`BUILD NOW`** |
| **`RouteHandler`** *(incl. `LRUCache`, `Route`, `Router`)* | 62 | 62 | 0.0% | 0 | **6** (`2 P0`, `3 P2`, `1 P3`) | Scoped model: `routable?(method, path)` key injectivity (`HK-51`/`HK-58`), cache invalidation (`add_route`/`routes=`/`HEAD`), `LRUCache` `size ≤ capacity` | **`BUILD NOW`** |
| **`Radix::Tree` integration** *(cross-counted, excl. from total)* | *23* | *23* | *0.0%* | *0* | *(implicated in `HK-51`, `HK-58`, `HK-60`, `HK-61`, `HK-17`, `KML-06`, `KML-07`)* | Shared abstract tree spec (lookup/wildcard/shadowing/key-injectivity) reused by `RouteHandler`, `FilterHandler`, `WebSocketHandler` | **`BUILD NOW` *(shared dep)*** |
| **`StaticFileHandler`** | 5 | 5 | 0.0% | 0 | **2** (`1 P0`, `1 P2`) | Highest P0/fn ratio (`1 P0` in 5 fns): symlink-resolved path containment inside `public_folder` + `File::Error -> 404` | **`BUILD NOW`** |
| **`ExceptionHandler`** | 7 | 7 | 0.0% | 0 | **5** (`2 P1`, `3 P2`) | Response state machine (`!headers_sent?`, close-on-partial-body with `Content-Length`, stale-header reset, escaped error text) | **`BUILD NOW`** |
| **`WebSocketHandler`** | 19 | 19 | 0.0% | 0 | **4** (`2 P1`, `2 P2`) | Handshake refusal state machine (`Connection: close` on 400/403/426), strict same-origin parser, `!closed?` guard | **`BUILD NOW`** |
| **`ParamParser`** *(incl. `FileUpload`, `LimitedBodyIO`)* | 40 | 36 | 5.0% | 2 (`KML-04`,`12`) | **4** (`1 P0`, `1 P1`, `2 P2`) *(+ `HK-35`/`47` `FileUpload` in corpus `Other`)* | Scoped model: multipart byte cap + file-part count cap + `all_files` triggers parse; leave `KML-04`/`12` to `VCGen` | **`BUILD NOW` *(scoped)*** |
| **`EventStream`** | 10 | 10 | 0.0% | 0 | **3** (`2 P1`, `1 P3`) | SSE CR/LF rejection/normalization, `HEAD` short-circuit, non-negative `retry` (`HK-12`/`KML-15` handled by Wave 3b `BUG003`) | **`DEFER`** |
| **`Helpers`** *(`exception_page`, `exceptions`, `helpers`, `macros`, `utils`)* | 21 | 19 | 9.5% | 0 | **6** (`2 P1`, `2 P2`, `2 P3`) | High value for `parse_ranges` (RFC 9110) + `ExceptionPage` escaping/CSP; skip full `send_file` I/O modeling | **`DEFER`** |
| **`Handler` group** *(`PathHandler`:4, `HeadRequestHandler`:6, `InitHandler`:7)* | 17 | 14 | 11.8% | 1 (`HK-36` P4) | **3** (`1 P1`, `1 P2`, `1 P3`) | `PathHandler` path normalization (`KML-09`) + `InitHandler` cleanup ordering (`HK-20`) + `HandlerInterface` inheritance (`KML-14`) | **`DEFER`** |
| **`Config`** | 51 | 45 | 0.0% | 6 (P4) | **2** (`0 P0–P2`, `2 P3`) | Low Cat-B ROI (`2 P3` `clear` contract only); real `Config` bugs (`KML-01`, `NEW-01`) are MT races best served by `StToMtAuditor` | **`SKIP`** |
| **`LogHandler` / `CLI` / `SSL` / `Other`** *(excl. `FileUpload`)* | 33 | 33 | 0.0% | 0 | **2** (`1 P1`, `1 P2` `FileUpload` only) | Zero non-`FileUpload` Cat-B bugs; generalist static/MT checks suffice | **`SKIP`** |

**Strategic conclusion:**
- **45 of 59 (76.3%)** missed bugs are **Category B** domain invariants — generalist static analysis alone has a hard ceiling (~15–20% recall on `kemal`'s historical bug mix, even after Wave 3b lifts direct recall from `9.1%` to `13.6%` and pushes tuned/bug-hunt FP rates to `0%`).
- **Stage 2 Lean 4 ROI is strongly positive** if laser-scoped to the **6 core security/state-machine subsystems** (`FilterHandler`, `RouteHandler`, `StaticFileHandler`, `ExceptionHandler`, `WebSocketHandler`, `ParamParser` — **152 live fns, 148 manual**, plus the shared `Radix::Tree` abstract spec), which cover **29 of 45 (64.4%) Cat-B bugs, 4 of 4 (100%) Cat-B `P0`s, and 10 of 16 (62.5%) Cat-B `P1`s**!
- Pair Wave 3b (generalist FP elimination + `BUG003`/`const:`/`BUG006` recall lift) with Stage 2 Lean 4 specs targeting those 6 core subsystems while skipping `Config`, `LogHandler`, `CLI`, and `SSL`.
