# Longitudinal Historical Replay Benchmark — `iv-org/invidious`

Evaluation of `crystal-verifier` against real historical fixes, open GitHub issues, and prior manual findings on `iv-org/invidious` (`v2.20260626.0` through `master` `1ee5530c`). Baseline runs use `crystal-verifier` `main` (`1e21a04`, PR #34). Wave 3 generalist improvements live on local branch `feat/replay-invidious-generalist` (`664634c`, zero domain-specific hardcoding, zero upstream pushes/PRs/issues).

Artifacts in this directory:
- `corpus_fixed.jsonl` — 26 fixed PR/commit entries (15 `in_scope`, 11 borderline `OUT_OF_SCOPE`)
- `corpus_open.jsonl` — 66 open/prior entries (38 `OPEN-*` [34 unique active, 2 duplicates, 2 resolved on `master`] + 28 `INV-01..28`)
- `replay_results.jsonl` — 92 reconciled Before→After verdict rows with tool/rule/`file:line`, raw output path, Fix-Delta, and Category A/B/C tags
- `SUMMARY.md` — this report

---

## 1. Executive Scorecard

### 1.1 Headline Before → After Comparison (`main` `1e21a04` → `feat/replay-invidious-generalist` `664634c`)

Denominator notes: Raw corpus has **92** rows (26 fixed + 38 open GH + 28 prior `INV`). Unique active in-scope denominator is **77** (excludes 11 `OUT_OF_SCOPE` fixed rows `FIX-016..026`, 2 duplicate open GH issues `OPEN-009` → `OPEN-008` and `OPEN-018` → `OPEN-017`, and 2 already-resolved-on-`master` open GH issues `OPEN-037` and `OPEN-038`). 12 confirmed out-of-corpus discoveries (`NEW-001..012`) are reported separately in Section 4.

| Metric | Before (`1e21a04`) | After (`664634c`) | Delta |
|---|---:|---:|---:|
| `fixed_in_scope` (n=15, raw 26) — Direct / Partial / Missed | 0 / 0 / 15 (0.0% / 0.0%) | **4 / 1 / 10 (26.7% / 33.3%)** | +4 direct, +1 partial |
| `open_gh_unique_active` (n=34, raw 38) — Direct / Partial / Missed | 1 / 0 / 33 (2.9% / 2.9%) | **2 / 0 / 32 (5.9% / 5.9%)** | +1 direct |
| `prior_inv_01_28` (n=28) — Direct / Partial / Missed | 7 / 3 / 18 (25.0% / 35.7%) | **12 / 5 / 11 (42.9% / 60.7%)** | +5 direct, +2 partial |
| **`combined_unique_active` (n=77, raw 92) — Direct / Partial / Missed** | **8 / 3 / 66 (10.4% / 14.3%)** | **18 / 6 / 53 (23.4% / 31.2%)** | **+10 direct (+13.0 pp), +3 partial (+16.9 pp total)** |
| Tuned / non-legacy `CAUGHT_DIRECT` (excludes legacy-only `MTAuditor`) | 4 (`INV-12,15,16,17`) | **17** (only `INV-05` remains legacy-only) | **+13** |
| Fix-Delta on detected fixed bugs | N/A (0/0 detected) | **5 / 5 RESOLVED (100.0%)** | +5 verified |
| `VCGen` Lean elaboration errors (9 slices on `master`) | 28 | **0** | **-28 (-100%)** |
| `auto-verify --slice ctoken` (`live_fns` / VCs) | 0 / 0 (0 VCs) | **2 / 2 (1 discharged, 1 failed, 0 errs)** | Fixed dead-pruning |
| `auto-verify --max-fns 500 --max-vcs 200` on `master` | 74 / 500 (14.8%), `live_fns=1085` | **88 / 500 (17.6%), `live_fns=1409`** | +14 auto-covered, +324 live fns |
| `auto_pure_lean` / `auto_vc_discharged` / `auto_vc_failed` (500-fn cap) | 60 / 14 / 61 (VCs: 53 ok / 147 fail) | **70 / 18 / 63 (VCs: 48 ok / 152 fail)** | +10 pure, +4 auto_vc_discharged fns, -5 VCs ok |
| `verify-bugs` `PROVEN_BUG` precision on `master` | 2 / 5 (40.0%) | **8 / 11 (72.7%)** | **+32.7 pp** |
| `sweep_stmt` `MT001` / `MT002` / `MT005` precision on `master` | 20.0% (1/5) / 100% (1/1) / — | **42.9% (3/7) / 100% (5/5) / 100% (1/1)** | +22.9 pp MT001, +4 TP MT002 |
| `repro` automated repro rate on `master` (10 Phase-A invocations) | 0 / 10 (`NEEDS_HARNESS`) | Not re-run (still `NEEDS_HARNESS`) | — |

> **Honest caveats on Wave 3 (`664634c`)**: (1) `INV-08` stayed `CAUGHT_PARTIAL` — `verify-bugs` still blamed callback param `event` via `RegionIsolation` `channel_send`, and `NotificationJob#begin:connections` was not emitted in `sweep_stmt` because `NotificationJob` dispatches through `Invidious::Jobs.register`. (2) In `BUG003` (`FP5`), 5 of 6 baseline FPs were eliminated (`socks_proxy.cr:67,93,155,184,185`), but 2 new FPs appeared in `i18next.cr:297,458` (disjunctive equality guards made live by `A2`), and latent TP `NEW-009` (`i18next.cr:151`) was suppressed because default param `version : Int = 3` lowers as `assign(version, 3)` in CIR. (3) `BUG009` / `RV002_EMPTY_RESCUE` had 3 FPs on `master` (`config.cr:260` YAML coercion loop; `utils.cr:108,114` `Time::Format::Error` fallback cascade). (4) `INV-13` and `INV-14` moved to `CAUGHT_PARTIAL` via `A2` inside `auto_verify_500_200.json`; `mns.pop` (`video_playback.cr:23`) and `user/users.cr:29` remain uncaught. (5) `FIX-007` (P0) moved to `CAUGHT_PARTIAL` via its secondary bare `rescue` in `import_invidious`; primary SQL injection remains uncaught (Category `A3`).

### 1.2 Recall by Release Tag Transition (`corpus_fixed.jsonl`, Raw 26 = 15 In-Scope + 11 Out-of-Scope)

| Transition | Raw | In-Scope | OOS | Before (D/P/M) | After (D/P/M) | Fix-Delta (After) |
|---|---:|---:|---:|---|---|---|
| `v2.20260626.0 -> v2.20260723.0` | 5 | 3 | 2 | 0 / 0 / 3 | **0 / 0 / 3** | N/A |
| `v2.20260723.0 -> v2.20260804.0` | 5 | 1 | 4 | 0 / 0 / 1 | **0 / 0 / 1** | N/A |
| `v2.20260804.1 -> v2.20261022.0` | 4 | 4 | 0 | 0 / 0 / 4 | **2 / 1 / 1** | 3/3 RESOLVED |
| `v2.20261022.0 -> v2.20261103.0` | 5 | 1 | 4 | 0 / 0 / 1 | **1 / 0 / 0** | 1/1 RESOLVED |
| `v2.20261103.0 -> v2.20261113.0` | 4 | 4 | 0 | 0 / 0 / 4 | **0 / 0 / 4** | N/A |
| `v2.20261114.0 -> master` | 3 | 2 | 1 | 0 / 0 / 2 | **1 / 0 / 1** | 1/1 RESOLVED |

### 1.3 Recall by Severity (77 Unique Active In-Scope)

| Severity | Total | Before D / P / M (Direct / D+P) | After D / P / M (Direct / D+P) | Lift |
|---|---:|---|---|---|
| **P0** | 4 | 0 / 0 / 4 (0.0% / 0.0%) | **1 / 1 / 2 (25.0% / 50.0%)** | +1 direct, +1 partial |
| **P1** | 16 | 3 / 1 / 12 (18.8% / 25.0%) | **4 / 1 / 11 (25.0% / 31.2%)** | +1 direct, +0 partial |
| **P2** | 34 | 4 / 1 / 29 (11.8% / 14.7%) | **9 / 3 / 22 (26.5% / 35.3%)** | +5 direct, +2 partial |
| **P3** | 22 | 1 / 1 / 20 (4.5% / 9.1%) | **4 / 1 / 17 (18.2% / 22.7%)** | +3 direct, +0 partial |
| **P4** | 1 | 0 / 0 / 1 (0.0% / 0.0%) | **0 / 0 / 1 (0.0% / 0.0%)** | +0 direct, +0 partial |

### 1.4 Rule-by-Rule Precision & Recall Summary on `master` (100% Exhaustive Manual Source Audit)

Baseline precision comes from `/tmp/crystal-replay/invidious/scored/precision_audit.json` (zero sampling across `sweep_tuned` 6/6, `sweep_raw` 77/77, `sweep_legacy` 113/113, `bug-hunt` 16/16, `verify-bugs` 6/6, and unique `VCGen` 78/78). Post-improvement precision comes from `/tmp/crystal-replay/invidious/scored/after_improvement_delta.json` (100% source audit on `master`).

| Tool / Rule | Before (`1e21a04`, `master`) | After (`664634c`, `master`) | Corpus Hits & Notes |
|---|---|---|---|
| `sweep_raw overall (ST→MT)` | 77 (5 TP / 67 FP / 5 inc, 6.9%) | Unchanged / not re-audited | 92.2% raw→tuned noise reduction (42/67 raw FPs are `post_init_immutable`) |
| `sweep_tuned MT001` | 5 (1 TP / 4 FP, 20.0%) | 7 (3 TP / 4 FP, 42.9%) | After: +`NEW-007` (`A2`), +`Cookies::@@secure` |
| `sweep_tuned MT002` | 1 (1 TP / 0 FP, 100.0%) | 5 (5 TP / 0 FP, 100.0%) | After: recovers `OPEN-003`, `INV-06` (×2), `INV-10` via `A1` |
| `sweep_tuned MT005` | 0 emitted | 1 (1 TP / 0 FP, 100.0%) | After: `const:CONTENT_FOR_BLOCKS` yield re-entrancy (`OPEN-003`) |
| `sweep_tuned MT003/MT004/MT006–008` | 0 emitted | 0 emitted | 0 findings emitted (raw `MT003` had 2 boot-phase FPs) |
| `sweep_legacy MT000` | 27 (5 TP / 22 FP, 18.5%) | 27 (unchanged / not re-audited) | Catches `INV-05` (only remaining legacy-only corpus hit) |
| `sweep_legacy MT001` | 21 (1 TP / 20 FP, 4.8%) | 21 (unchanged / not re-audited) | Catches `NEW-007` (`ConfigPreferences` 184B) |
| `sweep_legacy MT002` | 65 (51 TP / 14 FP, 78.5%) | 65 (unchanged / not re-audited) | Before: sole detector for `OPEN-003`, `INV-06`, `INV-10`, `NEW-006` |
| `sweep_legacy CH001 / RV001 / SG001` | 0 emitted | 0 emitted | 0 findings emitted on `master` |
| `sweep_legacy RV002_EMPTY_RESCUE` | 0 emitted | 12 (9 TP / 3 FP, 75.0%) | Catches `FIX-009` pre-fix (3→0) & `FIX-007` bare rescue |
| `verify-bugs PROVEN_BUG` | 5 (2 TP / 3 FP, 40.0%) | 11 (8 TP / 3 FP, 72.7%) | After: +`OPEN-003`, `INV-06` (×2), `INV-10`, `NEW-007`, `Cookies::@@secure` |
| `verify-bugs REFUTED_SAFE` | 1 (1 TP / 0 FP, 100.0%) | 1 (1 TP / 0 FP, 100.0%) | Correctly refutes `get_batch_channels:channels` (100% TN) |
| `verify-bugs NEEDS_TRIAGE` | 0 emitted | 1 (not audited as TP/FP) | `MT005` `const:CONTENT_FOR_BLOCKS` at `src/invidious/views/search_homepage.ecr:1`, conflict `search.ecr:6` (13 total rows in `verify_bugs.jsonl`) |
| `bug-hunt BUG001 / BUG004 / BUG005` | 0 emitted | 0 emitted | 0 findings emitted on `master` |
| `bug-hunt BUG002 (not_nil!)` | 6 (3 TP / 3 FP, 50.0%) | 13 (9 TP / 4 FP, 69.2%) | After: +6 TPs incl. `OPEN-028` via `A2`; 1 new FP `community.ecr:30` |
| `bug-hunt BUG003 (narrowing cast)` | 10 (4 TP / 6 FP, 40.0%) | 6 (3 TP / 3 FP, 50.0%) | 5/6 baseline FPs eliminated (`FP5`); 2 new `i18next.cr` FPs via `A2`; `NEW-009` suppressed |
| `bug-hunt BUG006 (unanchored regex)` | 0 emitted | 8 (8 TP / 0 FP, 100.0%) | Catches `FIX-005`, `FIX-014` (P0 SSRF), `INV-21`, `INV-25` |
| `bug-hunt BUG007 (host ends_with?)` | 0 emitted | 1 (1 TP / 0 FP, 100.0%) | Catches `FIX-006` (pre-fix), `INV-18` |
| `bug-hunt BUG008 (hash/== & ==0)` | 0 emitted | 2 (2 TP / 0 FP, 100.0%) | Catches `INV-24`, `INV-26` |
| `bug-hunt BUG009 (empty rescue)` | 0 emitted | 12 (9 TP / 3 FP, 75.0%) | Catches `FIX-009` (pre-fix) & `FIX-007` bare rescue; 3 FPs |
| `VCGen unique (9 slices, 78 gaps)` | 78 (17 TP / 61 FP, 21.8%) | Unchanged / not re-audited | Direct: `INV-12`, `INV-17`; Partial: `INV-11`, `INV-22`; Lean errors **28 → 0** |
| `VCGen non-dedup (9 slices, 102 gaps)` | 102 (27 TP / 75 FP, 26.5%) | Unchanged / not re-audited | Per-op unique prec: `MulChecked` 50.0%, `SubChecked` 50.0%, `IntCastChecked` 40.0%, `UnionDowncastChecked` 33.3%, `ArrayIndexSignedChecked` 28.6%, `NotNilChecked` 20.0%, `AddChecked` 4.3%, `SliceIndexChecked` 0.0% (0/8) |

**`lean_errors` per slice (`master`)**: `config` 13→0, `ctoken` 0→0, `helpers` 7→0, `jobs` 0→0, `parsers` 4→0, `pure_helpers` 0→0, `tokens` 0→0, `url_sanitizer` 0→0, `yt_backend` 4→0 (**total 28 → 0**).

**Additional `master` TPs surfaced by Wave 3 (outside Phase-A `NEW-001..012`)**: `Invidious::User::Cookies::@@secure` (`MT001` `PROVEN_BUG`, `cookies.cr:18,39`), `BUG002` (`account.cr:71`, `login.cr:57`, `manifest.cr:224`), `BUG006` (`i18next.cr:169`, `utils.cr:292,294`, `errors.cr:8,43`, `imports.cr:235`), and `BUG009`/`RV002` (`helpers.cr:96,153,167`, `authenticated.cr:26`, `images.cr:18,49,111,143`, `video_playback.cr:122`). Note: `BUG002` full audit totaled 13 (9 TP / 4 FP); `after_improvement_delta.json` lists 7 representative examples.

**`outputs_after/` tag counts (`v2.20260804.1` → `v2.20261022.0` → `v2.20261103.0` → `v2.20261114.0` → `master`)**: all 5 tags completed with `rc=0` for `sweep_legacy`, `sweep_stmt_agent`, `sweep_stmt`, `bug_hunt`, `verify_bugs`, and `auto-verify`; `check_${slice}` returned expected `rc=1` (gaps found, 0 Lean errors).

---

## 2. Master Bug-by-Bug Table (All 92 Corpus Rows)

Raw counts: **15** `fixed_in_scope` + **11** `fixed_out_of_scope` + **34** `open_gh_unique_active` + **2** `open_gh_duplicate` (`OPEN-009`, `OPEN-018`) + **2** `open_gh_resolved_on_master` (`OPEN-037`, `OPEN-038`) + **28** `prior_inv_01_28` = **92** rows.

| ID | Ref | Tag / Transition | Sev | Class | Before | After | Evidence (Tool / Rule / `file:line`) | Fix-Delta | Cat (Before→After) |
|---|---|---|---|---|---|---|---|---|---|
| `FIX-001` | PR #5790 (fixes #5777) | `v2.20260626.0 -> v2.20260723.0` | P0 | `security` | MISSED | **MISSED** | — | N/A | B (`B_authz_idor`) |
| `FIX-002` | PR #5759 | `v2.20260626.0 -> v2.20260723.0` | P2 | `logic` | MISSED | **MISSED** | — | N/A | B (`B_job_state_machine`) |
| `FIX-003` | PR #5800 | `v2.20260626.0 -> v2.20260723.0` | P2 | `logic` | MISSED | **MISSED** | — | N/A | C (`C_domain_sentinel_convention`) |
| `FIX-004` | PR #5878 | `v2.20260723.0 -> v2.20260804.0` | P2 | `logic` | MISSED | **MISSED** | — | N/A | C (`C_external_api_utf16_semantics`) |
| `FIX-005` | PR #6037 | `v2.20260804.1 -> v2.20261022.0` | P2 | `regex` | MISSED | **CAUGHT_DIRECT** | bug-hunt / BUG006 @ src/invidious/routes/api/v1/authenticated.cr:85,101; src/invidious/routes/api/v1/videos.cr:35; src/invidious/routes/video_playback.cr:271 (on v2.20260804.1) | RESOLVED (4/4 hits on v2.20260804.1 -> 0/4 hits on v2.20261022.0) | A→Caught (`A5`) |
| `FIX-006` | PR #6038 | `v2.20260804.1 -> v2.20261022.0` | P2 | `security` | MISSED | **CAUGHT_DIRECT** | bug-hunt / BUG007 @ src/invidious/yt_backend/connection_pool.cr:132 (on v2.20260804.1) | RESOLVED (1 hit on v2.20260804.1 -> 0 hits on v2.20261022.0) | A→Caught (`A5`) |
| `FIX-007` | commit 57cc09702 | `v2.20260804.1 -> v2.20261022.0` | P0 | `sqli` | MISSED | **CAUGHT_PARTIAL** | bug-hunt / BUG009 @ src/invidious/routes/api/v1/authenticated.cr import_invidious (on v2.20260804.1) | RESOLVED (BUG009 hit on v2.20260804.1 -> 0 hits on v2.20261022.0) | A (`A3`) |
| `FIX-008` | PR #6062 (fixes #5545) | `v2.20260804.1 -> v2.20261022.0` | P1 | `http_protocol` | MISSED | **MISSED** | — | N/A | B (`B_http_framing_invariant`) |
| `FIX-009` | PR #5809 | `v2.20261022.0 -> v2.20261103.0` | P2 | `error_handling` | MISSED | **CAUGHT_DIRECT** | bug-hunt; sweep (legacy) / BUG009; RV002_EMPTY_RESCUE @ src/invidious/routes/companion.cr:15,32,48 (on v2.20261022.0) | RESOLVED (3 BUG009 + 3 RV002 hits on v2.20261022.0 -> 0/0 on v2.20261103.0) | A→Caught (`A4a`) |
| `FIX-010` | closes #6127, #6133 | `v2.20261103.0 -> v2.20261113.0` | P2 | `parser` | MISSED | **MISSED** | — | N/A | A (`A4b`) |
| `FIX-011` | closes #6136 | `v2.20261103.0 -> v2.20261113.0` | P3 | `logic` | MISSED | **MISSED** | — | N/A | C (`C_external_ui_string`) |
| `FIX-012` | PR #6140 (closes #6135) | `v2.20261103.0 -> v2.20261113.0` | P3 | `parser` | MISSED | **MISSED** | — | N/A | C (`C_external_locale_format`) |
| `FIX-013` | PR #6143 (closes #6125) | `v2.20261103.0 -> v2.20261113.0` | P1 | `routing` | MISSED | **MISSED** | — | N/A | B (`B_route_precedence`) |
| `FIX-014` | PR #6174 (closes #6090) | `v2.20261114.0 -> master` | P0 | `ssrf` | MISSED | **CAUGHT_DIRECT** | bug-hunt / BUG006 @ src/invidious/routes/video_playback.cr:26 (on v2.20261114.0) | RESOLVED (1 high-sev BUG006 hit on v2.20261114.0 -> 0 hits on master) | A→Caught (`A5`) |
| `FIX-015` | PR #6181 | `v2.20261114.0 -> master` | P2 | `parser` | MISSED | **MISSED** | — | N/A (missed pre-fix) | A (`A4b`) |
| `FIX-016` *(borderline OOS)* | PR #5819 | `v2.20260626.0 -> v2.20260723.0` | P3 | `config` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | youtube_api_adaptation: bumps Innertube WEB/WebScreenEmbed client version string (2.20250222.10.00 -> 2.20250223.10.00) | N/A | OOS |
| `FIX-017` *(borderline OOS)* | PR #5818 | `v2.20260626.0 -> v2.20260723.0` | P3 | `config` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | youtube_api_adaptation: bumps Innertube Android/WEB/TV client versions and User-Agent constants | N/A | OOS |
| `FIX-018` *(borderline OOS)* | PR #5862 | `v2.20260723.0 -> v2.20260804.0` | P2 | `parser` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | youtube_api_adaptation: YouTube changed comment author avatar JSON from array of sources to scalar `avatarThumbnailUrl` | N/A | OOS |
| `FIX-019` *(borderline OOS)* | PR #5870 | `v2.20260723.0 -> v2.20260804.0` | P2 | `parser` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | youtube_api_adaptation: skips newly introduced non-comment `commentFilterContextViewModel` item in YouTube comment list | N/A | OOS |
| `FIX-020` *(borderline OOS)* | PR #5874 | `v2.20260723.0 -> v2.20260804.0` | P2 | `nil_deref` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | intra_interval_regression: fixes community post comment rendering regression introduced by 51dd4fefd earlier in the same v2.20260723.0..v2.20260804.0 interval (bug not present at v2.20260723.0) | N/A | OOS |
| `FIX-021` *(borderline OOS)* | commit 9c70265a9 | `v2.20260723.0 -> v2.20260804.0` | P3 | `xss` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | intra_interval_regression_and_ecr_template: missing HTML.escape on Weblate locale string in non-.cr watch.ecr template, introduced by 4501c9df9 in the same v2.20260723.0..v2.20260804.0 interval | N/A | OOS |
| `FIX-022` *(borderline OOS)* | PR #6100 | `v2.20261022.0 -> v2.20261103.0` | P3 | `type_error` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | crystal_version_compat: guards deprecated Colorize.on_tty_only! and IO::Memory writeable:/writable: keyword warnings across Crystal versions | N/A | OOS |
| `FIX-023` *(borderline OOS)* | closes #6105 | `v2.20261022.0 -> v2.20261103.0` | P3 | `logic` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | intra_interval_regression: fixes wrong Content-Disposition filename for non-NewPipe exports introduced by 1dc3335ce earlier in the same v2.20261022.0..v2.20261103.0 interval | N/A | OOS |
| `FIX-024` *(borderline OOS)* | PR #6109 | `v2.20261022.0 -> v2.20261103.0` | P3 | `logic` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | intra_interval_regression: fixes FreeTube OPML xmlUrl broken when 1dc3335ce removed the `format=newpipe` branch (which emitted youtube.com/feeds/videos.xml) earlier in the same v2.20261022.0..v2.20261103.0 interval | N/A | OOS |
| `FIX-025` *(borderline OOS)* | PR #5812 (closes #5740) | `v2.20261022.0 -> v2.20261103.0` | P2 | `parser` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | youtube_api_adaptation: YouTube collab video payload moves views and published date beyond metadataRows[0] | N/A | OOS |
| `FIX-026` *(borderline OOS)* | PR #5814 | `v2.20261114.0 -> master` | P2 | `security` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | large_feature_bundle_with_incidental_fixes: 68-file SABR v2 feature PR that also bundles defensive fixes (HTML.escape on playlist.title in add_playlist_items.ecr, 64 KiB upstream response header cap, HTTP::Client#disable_reconnect proxy-bypass guard, Video#comments?/#music nil-safety, empty DASH manifest 403, skipping DB cache for error-only video records); excluded as a standalone fix commit because changes are entangled in a massive new feature | N/A (out of scope) | OOS |
| `OPEN-001` | #6216 | `master` | P1 | `error_handling` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_stdlib_exception_message`) |
| `OPEN-002` | #6213 | `master` | P1 | `error_handling` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_error_propagation_policy`) |
| `OPEN-003` | #6185 | `master` | P1 | `mt_race` | CAUGHT_DIRECT | **CAUGHT_DIRECT** | sweep (legacy); sweep_stmt; verify-bugs / MT002 (`PROVEN_BUG`) @ src/invidious/views/add_playlist_items.ecr:1, src/invidious/views/channel.ecr:31; MT005 (`NEEDS_TRIAGE`) @ src/invidious/views/search_homepage.ecr:1, src/invidious/views/search.ecr:6 *(upgraded from legacy-only)* | N/A (open on master) | Caught |
| `OPEN-004` | #6202 | `master` | P2 | `key_error` | MISSED | **MISSED** | — | N/A (open on master) | A (`A4b`) |
| `OPEN-005` | #6180 | `master` | P2 | `key_error` | MISSED | **MISSED** | — | N/A (open on master) | A (`A4b`) |
| `OPEN-006` | #6138 | `master` | P2 | `error_handling` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_auth_middleware_policy`) |
| `OPEN-007` | #6041 | `master` | P1 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_job_state_machine`) |
| `OPEN-008` | #6162 | `master` | P2 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_roundtrip_serialization`) |
| `OPEN-009` *(dup of OPEN-008)* | #5526 | `master` | P2 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | DUPLICATE (`duplicate_of_OPEN-008`) |
| `OPEN-010` | #6128 | `master` | P3 | `http_protocol` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_config_feed_ux`) |
| `OPEN-011` | #6092 | `master` | P2 | `http_protocol` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_url_canonicalization`) |
| `OPEN-012` | #6007 | `master` | P3 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_ux_caption_matching`) |
| `OPEN-013` | #5816 | `master` | P2 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_pagination_disjointness`) |
| `OPEN-014` | #5230 | `master` | P2 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_pool_lifecycle`) |
| `OPEN-015` | #5088 | `master` | P2 | `http_protocol` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_http_status_contract`) |
| `OPEN-016` | #5671 | `master` | P2 | `key_error` | MISSED | **MISSED** | — | N/A (open on master) | A (`A4b`) |
| `OPEN-017` | #5562 | `master` | P2 | `key_error` | MISSED | **MISSED** | — | N/A (open on master) | A (`A4b`) |
| `OPEN-018` *(dup of OPEN-017)* | #5728 | `master` | P2 | `key_error` | MISSED | **MISSED** | — | N/A (open on master) | DUPLICATE (`duplicate_of_OPEN-017`) |
| `OPEN-019` | #5593 | `master` | P3 | `parser` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_external_api_schema`) |
| `OPEN-020` | #5454 | `master` | P3 | `parser` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_external_ui_string`) |
| `OPEN-021` | #5529 | `master` | P2 | `http_protocol` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_token_encoding_size_bound`) |
| `OPEN-022` | #5899 | `master` | P3 | `parser` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_domain_sentinel_convention`) |
| `OPEN-023` | #5932 | `master` | P3 | `parser` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_external_api_schema`) |
| `OPEN-024` | #5868 | `master` | P2 | `key_error` | MISSED | **MISSED** | — | N/A (open on master) | A (`A4b`) |
| `OPEN-025` | #4449 | `master` | P2 | `nil_deref` | MISSED | **MISSED** | — | N/A (open on master) | A (`A7`) |
| `OPEN-026` | #4069 | `master` | P2 | `index_bounds` | MISSED | **MISSED** | — | N/A (open on master) | A (`A7`) |
| `OPEN-027` | #4219 | `master` | P2 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_export_completeness`) |
| `OPEN-028` | #4204 | `master` | P1 | `nil_deref` | MISSED | **CAUGHT_DIRECT** | bug-hunt / BUG002 @ src/invidious/routes/feeds.cr:169,391,407 | N/A (open on master) | A→Caught (`A2`) |
| `OPEN-029` | #3659 | `master` | P1 | `db_sql` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_shard_pg_wire_protocol`) |
| `OPEN-030` | #2474 | `master` | P1 | `db_sql` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_db_schema_pk`) |
| `OPEN-031` | #2223 | `master` | P3 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | A (`A2`) |
| `OPEN-032` | #4428 | `master` | P2 | `error_handling` | MISSED | **MISSED** | — | N/A (open on master) | A (`A7`) |
| `OPEN-033` | #4507 | `master` | P3 | `error_handling` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_http_status_contract`) |
| `OPEN-034` | #6197 | `master` | P3 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_ecr_template_ux`) |
| `OPEN-035` | #4732 | `master` | P3 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_api_product_cap`) |
| `OPEN-036` | #459 | `master` | P3 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | C (`C_domain_sentinel_convention`) |
| `OPEN-037` *(resolved on master)* | #6018 | `master` | P1 | `type_error` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | — | N/A (resolved on master) | RESOLVED_ON_MASTER (`resolved_on_master`) |
| `OPEN-038` *(resolved on master)* | #5769 | `master` | P1 | `error_handling` | OUT_OF_SCOPE | **OUT_OF_SCOPE** | — | N/A (resolved on master) | RESOLVED_ON_MASTER (`resolved_on_master`) |
| `INV-01` | INV-01 | `master` | P0 | `xss` | MISSED | **MISSED** | — | N/A (open on master) | A (`A3`) |
| `INV-02` | INV-02 | `master` | P1 | `xss` | MISSED | **MISSED** | — | N/A (open on master) | A (`A3`) |
| `INV-03` | INV-03 | `master` | P1 | `security` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_token_canonicalization`) |
| `INV-04` | INV-04 | `master` | P1 | `ssrf` | MISSED | **MISSED** | — | N/A (open on master) | A (`A3`) |
| `INV-05` | INV-05 | `master` | P1 | `mt_race` | CAUGHT_DIRECT | **CAUGHT_DIRECT** | sweep (legacy) / MT000_CHANNEL_ALIAS_AFTER_SEND @ src/invidious/helpers/helpers.cr:112,146,162-164 (spawn at helpers.cr:74:7) | N/A (open on master) | Caught |
| `INV-06` | INV-06 | `master` | P1 | `mt_race` | CAUGHT_DIRECT | **CAUGHT_DIRECT** | sweep (legacy); sweep_stmt; verify-bugs / MT002 @ src/invidious/yt_backend/connection_pool.cr:341,377 *(upgraded from legacy-only)* | N/A (open on master) | Caught |
| `INV-07` | INV-07 | `master` | P1 | `sqli` | MISSED | **MISSED** | — | N/A (open on master) | A (`A3`) |
| `INV-08` | INV-08 | `master` | P1 | `mt_race` | CAUGHT_PARTIAL | **CAUGHT_PARTIAL** | verify-bugs / MT001 @ src/invidious/jobs/notification_job.cr:35 | N/A (open on master) | A (`A8`) |
| `INV-09` | INV-09 | `master` | P2 | `resource_leak` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_channel_liveness`) |
| `INV-10` | INV-10 | `master` | P2 | `mt_race` | CAUGHT_DIRECT | **CAUGHT_DIRECT** | sweep (legacy); sweep_stmt; verify-bugs / MT002 @ src/invidious/helpers/helpers.cr:195,202 *(upgraded from legacy-only)* | N/A (open on master) | Caught |
| `INV-11` | INV-11 | `master` | P2 | `overflow` | CAUGHT_PARTIAL | **CAUGHT_PARTIAL** | check (VCGen) / ArrayIndexSignedChecked @ src/invidious/helpers/tokens.cr:113:25, :117:39 | N/A (open on master) | A (`A7`) |
| `INV-12` | INV-12 | `master` | P2 | `index_bounds` | CAUGHT_DIRECT | **CAUGHT_DIRECT** | check (VCGen) / ArrayIndexSignedChecked @ src/invidious/helpers/utils.cr:325:30 | N/A (open on master) | Caught |
| `INV-13` | INV-13 | `master` | P2 | `index_bounds` | MISSED | **CAUGHT_PARTIAL** | auto-verify / ArrayIndexSignedChecked @ src/invidious/routes/video_playback.cr:238 | N/A (open on master) | A (`A7`) |
| `INV-14` | INV-14 | `master` | P2 | `overflow` | MISSED | **CAUGHT_PARTIAL** | auto-verify / ArrayIndexSignedChecked @ src/invidious/routes/feeds.cr:133 | N/A (open on master) | A (`A2`) |
| `INV-15` | INV-15 | `master` | P2 | `mt_race` | CAUGHT_DIRECT | **CAUGHT_DIRECT** | verify-bugs / MT001 / MT002 @ src/invidious/http_server/static_assets_handler.cr:76 (@@current_cache_size), :77/:36 (@@cached_files) | N/A (open on master) | Caught |
| `INV-16` | INV-16 | `master` | P3 | `overflow` | CAUGHT_DIRECT | **CAUGHT_DIRECT** | bug-hunt / BUG003 @ src/invidious/channels/about.cr:178 | N/A (open on master) | Caught |
| `INV-17` | INV-17 | `master` | P2 | `overflow` | CAUGHT_DIRECT | **CAUGHT_DIRECT** | check (VCGen) / MulChecked / SubChecked @ src/invidious/search/ctoken.cr:8:13; src/invidious/search/hashtag.cr:5:14-15 | N/A (open on master) | Caught |
| `INV-18` | INV-18 | `master` | P2 | `security` | MISSED | **CAUGHT_DIRECT** | bug-hunt / BUG007 @ src/invidious/yt_backend/url_sanitizer.cr:101 | N/A (open on master) | A→Caught (`A5`) |
| `INV-19` | INV-19 | `master` | P3 | `index_bounds` | MISSED | **MISSED** | — | N/A (open on master) | A (`A7`) |
| `INV-20` | INV-20 | `master` | P3 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_numeric_math_contract`) |
| `INV-21` | INV-21 | `master` | P3 | `parser` | MISSED | **CAUGHT_DIRECT** | bug-hunt / BUG006 @ src/invidious/helpers/utils.cr:93 | N/A (open on master) | A→Caught (`A5`) |
| `INV-22` | INV-22 | `master` | P3 | `index_bounds` | CAUGHT_PARTIAL | **CAUGHT_PARTIAL** | check (VCGen) / SubChecked @ src/invidious/yt_backend/socks_proxy.cr:177:35 | N/A (open on master) | A (`A7`) |
| `INV-23` | INV-23 | `master` | P3 | `logic` | MISSED | **MISSED** | — | N/A (open on master) | A (`A7`) |
| `INV-24` | INV-24 | `master` | P2 | `logic` | MISSED | **CAUGHT_DIRECT** | bug-hunt / BUG008 @ src/invidious/jobs/notification_job.cr:6 | N/A (open on master) | A→Caught (`A9`) |
| `INV-25` | INV-25 | `master` | P3 | `regex` | MISSED | **CAUGHT_DIRECT** | bug-hunt / BUG006 @ src/invidious/routes/feeds.cr:150 | N/A (open on master) | A→Caught (`A5`) |
| `INV-26` | INV-26 | `master` | P3 | `logic` | MISSED | **CAUGHT_DIRECT** | bug-hunt / BUG008 @ src/invidious/helpers/helpers.cr:51 | N/A (open on master) | A→Caught (`A9`) |
| `INV-27` | INV-27 | `master` | P4 | `overflow` | MISSED | **MISSED** | — | N/A (open on master) | A (`A7`) |
| `INV-28` | INV-28 | `master` | P3 | `security` | MISSED | **MISSED** | — | N/A (open on master) | B (`B_crypto_key_bytesize`) |

---

## 3. Blind-Spot Taxonomy & `crystal-verifier` Generalist Roadmap

### 3.1 Category A / B / C Progression (Before vs After Wave 3)

| Category | Before (66 M + 3 P = 69) | After (53 M + 6 P = 59) | Change |
|---|---:|---:|---|
| **Category A — Generalist Static / MT / VCGen Gap** | **34** (31 M, 3 P) | **24** (18 M, 6 P) | **-10 moved to `CAUGHT_DIRECT`**, 3 M→P |
| **Category B — Spec-Dependent Domain Invariant (Lean 4)** | **19** (19 M, 0 P) | **19** (19 M, 0 P) | Unchanged (requires domain specs) |
| **Category C — Outside Static / Formal Scope** | **16** (16 M, 0 P) | **16** (16 M, 0 P) | Unchanged (external API/DB/UX/C-lib) |
| **Total Remaining Gaps** | **69** (66 M, 3 P) | **59** (53 M, 6 P) | **-10 direct, +3 partial** |

> Also: 3 bugs already `CAUGHT_DIRECT` only by legacy `MTAuditor` (`OPEN-003`, `INV-06`, `INV-10`) plus out-of-corpus `NEW-006` moved into tuned `sweep_stmt` / `verify-bugs` `PROVEN_BUG` via `A1`, and `NEW-007` returned to `sweep_stmt` / `verify-bugs` via `A2`.

### 3.2 Root Causes Diagnosed & Implemented in Wave 3 (`feat/replay-invidious-generalist`, `664634c`)

Verification Gate on `664634c` (local branch only, NOT pushed; `main` untouched; `git diff main..HEAD | rg -i 'invidious|youtube|googlevideo|sabr|kemal'` = **0 matches**; 0 `.github/workflows/` changes; no AI attribution): `crystal tool format --check` **PASS**, `make lean` **PASS (66/66)**, `make audit-axioms` **PASS (29 modules, `lean4checker --fresh`)**, `make audit-negative` **PASS (6/6 traps rejected)**, `make test` **PASS (238 unique examples across 30 spec files, 0 failures, 0 errors)**.

| ID | Root Cause & Implemented Generalist Fix | Files | Measured Effect on Replay |
|---|---|---|---|
| `A1` | `StToMtAuditor` omitted `when "path", "const"` (unlike `mt_auditor.cr:576-578`) and `const:` prefix in `walk_expr`/`evaluate_state_roots`/`canonical_var_root`. Added `const:` mutable collection roots. | `src/analysis/st_to_mt_auditor.cr` | `OPEN-003`, `INV-06` (×2), `INV-10` → tuned `MT002` (5/5 = 100%) & `PROVEN_BUG`; `MT005` 1/1 (`OPEN-003`). |
| `A2` | `CirDumper` emitted relative `Crystal::Path` names (e.g., `Routes::*` inside `Routing`), causing `ExecutionContextAnalyzer` to drop entire route subtrees from `live_fns` (while macro-qualified `API::V1` survived); callback depth cap `2`; post-slice dead pruning (`ctoken` `0/0`). Qualified paths, added lexical fallback, raised depth cap `2→8`, skipped dead pruning on targeted manifests, bumped `cir-cache-v4`. | `src/frontend/cir_dumper.cr`, `src/analysis/execution_context_analyzer.cr`, `src/verification/auto_formal_verifier.cr`, `src/frontend/cir_cache.cr` | `live_fns` **1085→1409** (+324); `ctoken` **0/0→2/2**; unlocked `OPEN-028` (P1), `NEW-007` (`PROVEN_BUG`), `FIX-014`, `INV-13`, `INV-14`, `INV-25`. |
| `A6` | `LeanEmitter` omitted `import CrystalStd.String`; with Lean 4 `autoImplicit = true`, `CrystalString` became an implicit metavariable, emitting 21 `Decidable` + 7 `Repr ?m.*` errors. Added `import CrystalStd.String`, `set_option autoImplicit false`, `Repr CrystalString`, and `DecidableEq`/`Repr BytesView`. | `src/backend/lean_emitter.cr`, `lean/CrystalStd/String.lean`, `lean/CrystalPrelude/Bytes.lean` | `lean_errors` across 9 slices: **28 → 0**. |
| `A8`/`FP1` | Added `CIR::Expr#block_params`, pre-populated `cb_locals` with block params, tracked captured outer mutable collections, and added `connect_listen` to `CONCURRENT_CALLBACK_METHODS`. | `src/cir/types.cr`, `src/frontend/cir_dumper.cr`, `src/analysis/st_to_mt_auditor.cr`, `src/analysis/execution_context_analyzer.cr` | Net regression-free, **but** `INV-08` stayed `CAUGHT_PARTIAL` (`RegionIsolation` `channel_send` + `Jobs.register` dispatch). |
| `A5` | Lowered `RegexLiteral` to `lit_regex` (with hoisted `$Regex:N` constant resolution). Added `BUG006` (unanchored `^/$` & host regex) and `BUG007` (host `ends_with?` without leading dot). | `src/frontend/cir_dumper.cr`, `src/analysis/bug_hunter.cr`, `src/cli.cr` | `BUG006`: **8/8 TP (100%)** (`FIX-005`, `FIX-014`, `INV-21`, `INV-25`). `BUG007`: **1/1 TP (100%)** (`FIX-006`, `INV-18`). |
| `A4a` | Lowered empty bare/`Exception` `rescue` clauses as `empty_rescue`. Added `BUG009` and legacy `RV002_EMPTY_RESCUE`. | `src/frontend/cir_dumper.cr`, `src/analysis/bug_hunter.cr`, `src/analysis/unused_result_analyzer.cr` | **9/12 TP (75.0%)**; caught `FIX-009` (3→0) and `FIX-007` bare rescue (1→0). |
| `A9` | Added `BUG008` (`def_hash`/`==` field mismatch & non-numeric `== 0`). | `src/analysis/bug_hunter.cr` | **2/2 TP (100%)** (`INV-24`, `INV-26`). |
| `FP5` | `BUG003` `BigInt` range/literal-size/`Slice.new`/bitmask/shift/guard tracking (`PathFacts` value-copy & `Gt/Gte` fixes). | `src/analysis/bug_hunter.cr` | Eliminated **5/6** baseline `BUG003` FPs (`40% → 50%`, with 2 new `i18next` FPs via `A2` and latent `NEW-009` suppressed). |

### 3.3 Remaining Generalist Roadmap (Zero Domain Hardcoding)

| Priority | Pattern | Target File(s) | Remaining Corpus Bugs / FP Impact | Complexity | FP Risk |
|---:|---|---|---|---|---|
| 1 | `A3` — SQLi / HTML XSS / SSRF taint sinks (`DB#query*/exec*/scalar*`, unescaped HTML tag/attr interpolation, `HTTP::Client.new` from headers/params) | `src/analysis/boundary_taint.cr` | **5 P0/P1 bugs**: `INV-01` (P0), `FIX-007` (P0 primary), `INV-02` (P1), `INV-04` (P1), `INV-07` (P1) | L | Medium |
| 2 | `A2b` + `A8b` — Indirect registration dispatch (`Jobs.register`-style callback tables) & `RegionIsolation` block-param exclusion | `src/analysis/execution_context_analyzer.cr`, `src/analysis/region_isolation.cr` | Upgrades `INV-08` (P1) to `CAUGHT_DIRECT` and removes `NotificationJob#begin:event` FP (`PROVEN_BUG` 72.7% → ~82%+) | S–M | Low |
| 3 | `FP4` — `VCGen` guard/range precision (`\|\|`, `is_a?`, `.size > 1`, `StaticArray(T,N)`, `split(non_empty)`, constant array literal) + `FP5b` (`BUG003` default-param `assign` vs caller override, disjunctive `==` guards) | `src/backend/path_env.cr`, `src/backend/vcgen.cr`, `src/analysis/bug_hunter.cr` | Eliminates up to **40/61** unique `VCGen` FPs (21.8% → >55%) and recovers latent `NEW-009` (`i18next.cr:151`) while clearing `i18next.cr:297,458` | M | Low (net FP reducer) |
| 4 | `A7` — `JSON::Any#as_i` (`Int64→Int32`), negative `Array.new`/`Array#*`/`String.build`, `Regex#match!`/`String#index!`, `Array#pop`/`each_slice(k)`, signed `.abs` `Int::MIN` | `src/frontend/cir_dumper.cr`, `src/analysis/bug_hunter.cr`, `src/backend/vcgen.cr` | **9 bugs** (`OPEN-025,026,032`, `INV-11,13,19,22,23,27`) — pair with `FP4` first! | M | Medium (w/o `FP4`) |
| 5 | `A4b` — Boundary-scoped `JSON::Any`/`YAML::Any`/`HTTP::Params` `#[]`/`#dig` (`KeyError`) | `src/analysis/bug_hunter.cr` | **7 P2 bugs** (`FIX-010,015`, `OPEN-004,005,016,017,024`) | M | Medium (scoped) / High (unscoped) |
| 6 | `FP1b` + `FP3` — `immutable_closure_capture`, `disjoint_instance_aliasing`, `MT000` `spawn_local_var` & value-copy send | `src/analysis/st_to_mt_auditor.cr`, `src/analysis/escape_analyzer.cr`, `src/analysis/mt_auditor.cr` | Clears remaining `MT001` FPs (`topics`, `channels`, `Response#@output`) and 19/22 legacy `MT000` FPs | M | Low (net FP reducer) |
| 7 | `A2c` — Re-check `OPEN-031` (`routes/playlists.cr:439,441`) under uncapped `auto-verify` + `BUG009`/`RV002` narrow-fallback tuning | `src/analysis/bug_hunter.cr`, `src/backend/repro_generator.cr` | `OPEN-031` (P3); reduces `BUG009` 3 FPs; improves `repro` beyond `NEEDS_HARNESS` (0/10 auto-runnable in Phase A) | S–M | Low |

---

## 4. New Unreported Bugs Found on `master` (12 Confirmed Out-of-Corpus)

All 12 bugs below were discovered by `crystal-verifier` on `iv-org/invidious` `master` (`1ee5530c`), confirmed directly against source, and reproduced with standalone minimal Crystal repros (tracked separately from the 77-bug corpus denominator). No upstream issues or PRs were filed.

| ID | Sev | Rule / Tool | `file:line` | Summary & Root Cause | Minimal Repro Output |
|---|---|---|---|---|---|
| `NEW-001` | **P3** | `BUG003` (bug-hunt) | `src/invidious/playlists/playlists.cr:70 (origin :537)` | **PlaylistVideo#to_json crashes with OverflowError when index is fallback -1_i64** — extract_playlist_videos (playlists.cr:537) defaults missing item index to -1_i64, while PlaylistVideo#to_json (playlists.cr:70) calls self.index.to_u64.to_s(16).upcase without a >= 0 check whenever the index parameter is truthy (0 is truthy in Crystal; called at playlists.cr:219 for InvidiousPlaylist). Latent today because InvidiousPlaylist reads DB rows seeded with non-negative Random::Secure.rand, but any negative index or direct caller triggers OverflowError. | `new_001_playlist_video_to_u64.cr`: rc=1 \| Unhandled exception: Arithmetic overflow (OverflowError) at new_001_playlist_video_to_u64.cr:3:12 |
| `NEW-002` | **P2** | `MulChecked` (check (VCGen, pure_helpers)) | `src/invidious/search/filters.cr:298 (source src/invidious/search/query.cr:71)` | **Search::Filters#to_yt_params Int32 OverflowError on large ?page= parameter** — Search::Query#initialize (query.cr:71) parses `@page = params["page"]?.try &.to_i? \|\| 1` with no upper bound. Search::Filters#to_yt_params (filters.cr:298) multiplies `(page - 1) * 20` in Int32 before calling `.to_i64`, raising OverflowError (HTTP 500) for any page >= 107_374_184 (e.g. /search?q=test&page=2147483647). | `new_002_search_filters_to_yt_params_overflow.cr`: rc=1 \| Unhandled exception: Arithmetic overflow (OverflowError) at new_002_search_filters_to_yt_params_overflow.cr:4:21 |
| `NEW-003` | **P2** | `MulChecked / SubChecked` (check (VCGen, pure_helpers)) | `src/invidious/search/processors.cr:51 (source src/invidious/search/query.cr:71)` | **Search::Processors.subscriptions negative SQL OFFSET and Int32 OverflowError on ?page=** — Search::Query#initialize (query.cr:71) leaves query.page unclamped, and Search::Processors.subscriptions (processors.cr:51) passes `(query.page - 1) * 20` directly as PostgreSQL OFFSET $2. `?page=0` yields OFFSET -20 (PostgreSQL error), `?page=2147483647` raises Int32 OverflowError on multiplication, and `?page=-2147483648` raises Int32 OverflowError on subtraction. | `new_003_search_processors_subscriptions_offset.cr`: rc=0 \| page=0 -> OFFSET -20 (invalid if < 0) \| page=2147483647 -> OverflowError: Arithmetic overflow \| page=-2147483648 -> OverflowError: Arithmetic overflow |
| `NEW-004` | **P2** | `ArrayIndexSignedChecked` (check (VCGen, parsers / yt_backend)) | `src/invidious/yt_backend/extractors_utils.cr:97` | **extract_selected_tab raises IndexError when no tab has selected: true** — extract_selected_tab(tabs) evaluates `tabs.as_a.select(&.["tabRenderer"]?.try &.["selected"]?.try &.as_bool)[0]["tabRenderer"]` without checking whether any tab matched. Called from Channels::About.get_about_info (about.cr:124) and YouTubeTabs.extract (extractors.cr:1046); crashes with IndexError when YouTube omits `selected: true`. | `new_004_extract_selected_tab_index_error.cr`: rc=1 \| Unhandled exception: Index out of bounds (IndexError) at indexable.cr:89:20 from new_004_extract_selected_tab_index_error.cr:4:6 |
| `NEW-005` | **P2** | `ArrayIndexSignedChecked` (check (VCGen, parsers / pure_helpers)) | `src/invidious/comments/youtube.cr:268,270` | **Comments.parse_youtube raises IndexError on empty continuations or contents arrays** — Comments.parse_youtube checks key presence (`if node_replies["continuations"]?` / `elsif node_replies["contents"]?`) but indexes `.as_a[0]` without checking non-emptiness, raising IndexError if YouTube returns an empty array `[]`. | `new_005_comments_empty_continuations.cr`: rc=1 \| Unhandled exception: Index out of bounds (IndexError) at indexable.cr:89:20 from new_005_comments_empty_continuations.cr:5:45 |
| `NEW-006` | **P3** | `MT002_COLLECTION_RACE` (sweep (legacy)) | `src/invidious/jobs/instance_refresh_job.cr:54 (reader src/invidious/routes/misc.cr:44)` | **Unsynchronized concurrent read/write of InstanceListRefreshJob::INSTANCES Hash** — Global constant `INSTANCES = {"INSTANCES" => [] of Tuple(String, String)}` is overwritten every 30 min by InstanceListRefreshJob#refresh_instances (instance_refresh_job.cr:54) and read concurrently by HTTP handler cross_instance_redirect (routes/misc.cr:44) with no mutex or atomic reference, creating a data race under `-Dpreview_mt`. | `new_006_instances_hash_race.cr`: rc=0 (single-threaded Crystal does not crash; structural MT race verified in source under -Dpreview_mt) \| completed 50000 unsynchronized reads alongside writes |
| `NEW-007` | **P3** | `MT001_MULTIWORD_TEARING` (sweep (legacy)) | `src/invidious/config.cr:143 (writer src/invidious/routes/preferences.cr:227,236,258)` | **Unsynchronized runtime admin mutation of CONFIG.default_user_preferences (184B struct) and flags** — routes/preferences.cr:227-258 mutates CONFIG.default_user_preferences (184-byte value struct ConfigPreferences), including feed_menu Array and default_home String?, plus CONFIG.modified_source_code_url and boolean flags at runtime from HTTP admin requests with no lock while concurrent requests read CONFIG. Note: tuned sweep_stmt over-filtered this via PreConcurrencyBoot. | `new_007_config_runtime_mutation.cr`: rc=0 (single-threaded Crystal does not tear; structural MT race verified in source under -Dpreview_mt; note minimal stub ConfigPreferences was 16B vs 184B in full Invidious Config) |
| `NEW-008` | **P3** | `BUG003 / IntCastChecked` (bug-hunt / check (VCGen, yt_backend)) | `src/invidious/yt_backend/socks_proxy.cr:112 (config src/invidious/config.cr:82)` | **SOCKS5::ProxyClient#request_connect casts unvalidated Int32 port to UInt16** — HTTPProxyConfig.port is an unvalidated Int32 (config.cr:82) and SOCKS5::ProxyClient#request_connect (socks_proxy.cr:112) runs `port.to_u16` without checking `0 <= port <= 65535`, raising OverflowError on misconfigured negative or >65535 ports instead of failing validation at startup. | `new_008_socks5_port_to_u16.cr`: rc=1 \| Unhandled exception: Arithmetic overflow (OverflowError) at new_008_socks5_port_to_u16.cr:3:11 |
| `NEW-009` | **P4** | `BUG003` (bug-hunt) | `src/invidious/helpers/i18next.cr:151 (guard :145)` | **I18next::Plurals::Resolver#initialize raises OverflowError instead of validation error on negative version** — Resolver#initialize checks `if version > 4 \|\| version == 0` but omits `version < 0`; passing a negative integer falls through to `version.to_u8` and raises OverflowError instead of `Invalid i18next version`. Low impact (no negative callers found in repo). | `new_009_i18next_negative_version.cr`: rc=1 \| Unhandled exception: Arithmetic overflow (OverflowError) at new_009_i18next_negative_version.cr:8:16 |
| `NEW-010` | **P3** | `BUG002` (bug-hunt) | `src/invidious/channels/channels.cr:205-216` | **Channels.fetch_channel performs 6 unchecked .not_nil! XML xpath_node lookups on upstream RSS** — fetch_channel calls `entry.xpath_node(..., namespaces).not_nil!.content` six times on upstream YouTube RSS feed entries without checking for nil nodes, raising NilAssertionError if any feed entry omits a child element. | `new_010_fetch_channel_rss_not_nil.cr`: rc=1 \| Unhandled exception: Nil assertion failed (NilAssertionError) at nil.cr:113:7 from new_010_fetch_channel_rss_not_nil.cr:6:8 |
| `NEW-011` | **P3** | `BUG002 / NotNilChecked` (bug-hunt / check (VCGen, helpers / pure_helpers)) | `src/invidious/http_server/utils.cr:12` | **HttpServer::Utils.proxy_video_url calls url.host.not_nil! without nil guard** — proxy_video_url executes `params["host"] = url.host.not_nil! # Should never be nil, in theory`. If an upstream format or Location redirect URL is relative (missing host), it raises NilAssertionError (HTTP 500). | `new_011_proxy_video_url_not_nil.cr`: rc=1 \| Unhandled exception: Nil assertion failed (NilAssertionError) at nil.cr:113:7 from new_011_proxy_video_url_not_nil.cr:5:18 |
| `NEW-012` | **P3** | `BUG002` (bug-hunt) | `src/invidious/videos/storyboard.cr:25` | **Storyboard#initialize calls @url.host.not_nil! without nil guard** — Storyboard#initialize runs `/(i\d?).ytimg.com/.match!(@url.host.not_nil!)[1]?` on upstream storyboard spec URLs without checking host presence, raising NilAssertionError on hostless/malformed storyboard URLs. | `new_012_storyboard_host_not_nil.cr`: rc=1 \| Unhandled exception: Nil assertion failed (NilAssertionError) at nil.cr:113:7 from new_012_storyboard_host_not_nil.cr:4:32 |

*Note*: `after_improvement_delta.json` confirms `NEW-007` (`Config#@modified_source_code_url`) was restored to `sweep_stmt` and `verify-bugs` `PROVEN_BUG` by `A2`. For `sweep_stmt_MT002` on `master` (5/5 = 100%), `after_improvement_delta.json` lists `@@cached_files` (`INV-15`), `const:CONTENT_FOR_BLOCKS` (`OPEN-003`), `const:STATISTICS` (`INV-10`), `const:SABR_POOLS`, and `const:YTIMG_POOLS` (`INV-06`); `NEW-006` (`INSTANCES`) remains reported by legacy `MT002_COLLECTION_RACE`. Wave 3 also surfaced `Invidious::User::Cookies::@@secure` (`cookies.cr:18,39`, `MT001` `PROVEN_BUG`), listed separately in §1.4.

---

## 5. Stage 2 Decision Gate — Core Formal Verification (Lean 4) ROI Matrix

Combines Category B (spec-dependent) miss counts and severities with `auto_verify_subsystems.json` from baseline `main` `1e21a04` (`auto-verify --max-fns 2500 --max-vcs 1000`, real Lean 4.16.0 checking over 1085/1085 live functions and 316/316 VCs). On Wave 3 `664634c`, `A2` expanded `live_fns` from **1085 → 1409** (+324, restoring `routes/proxy.cr`, `routes/video_playback.cr`, `routes/feeds.cr`, `search/ctoken.cr` — e.g. `auto-verify --slice ctoken` went **0/0 → 2/2**) and `A6` eliminated all **28 → 0** Lean errors; the full uncapped per-subsystem table below uses the audited `1e21a04` baseline numbers.

| Subsystem | `total_fns` | `auto_pure_lean` | `auto_vc_discharged` | `auto_vc_failed` | `auto_monitor` | `needs_manual_lean` (`%`) | Cat B Misses (Sev) | Cat A / Direct | Verdict |
|---|---:|---:|---:|---:|---:|---:|---|---|---|
| `ConnectionPool/SABR` | 72 | 1 | 2 | 8 | 0 | 61 (84.7%) | 1 (P2:1) | 2 A / 1 D | **`DEFER`** |
| `Tokens/Auth` | 6 | 0 | 0 | 1 | 0 | 5 (83.3%) | 3 (P1:1, P2:1, P3:1) | 1 A / 0 D | **`BUILD NOW`** |
| `UrlSanitizer/Proxy` | 4 | 0 | 1 | 1 | 0 | 2 (50.0%) | 2 (P1:1, P2:1) | 5 A / 0 D | **`DEFER`** |
| `CToken/Pagination` | 24 | 0 | 0 | 22 | 0 | 2 (8.3%) | 2 (P2:2) | 2 A / 1 D | **`DEFER`** |
| `Jobs/NotificationStream` | 26 | 0 | 0 | 1 | 0 | 25 (96.2%) | 2 (P1:1, P2:1) | 4 A / 1 D | **`DEFER`** |
| `StaticAssetsHandler` | 7 | 0 | 1 | 1 | 0 | 5 (71.4%) | 0 | 0 A / 1 D | **`SKIP`** |
| `Parsers/I18next` | 181 | 10 | 4 | 10 | 0 | 157 (86.7%) | 1 (P3:1) | 12 A / 1 D | **`SKIP`** |

### Per-Subsystem ROI Rationale

- **`ConnectionPool/SABR` → `DEFER`**: 61/72 (84.7%) needs_manual_lean dominated by YoutubeAPI/YoutubeConnectionPool/URI/CanYield. Only 1 Category B bug (OPEN-014, P2 companion sampling), while generalist static/MT fixes already cover INV-06 (P1, A1/legacy MT002), FIX-006 (P2, A5), and INV-22 (P3, A7). Low immediate ROI until A1/A5/A7 land. *(Wave 3 update: `A1` moved `INV-06` [P1] into tuned `MT002`/`PROVEN_BUG`, and `A5` caught `FIX-006` [P2].)*
- **`Tokens/Auth` → `BUILD NOW`**: Smallest high-criticality core surface (6 live fns in tokens.cr, 5 needs_manual_lean, zero DB/HTTP/CanYield tangle in tokens.cr) with 3 Category B security bugs including P1 INV-03 (HMAC-SHA256 canonicalization injectivity — textbook Lean 4 proof), P2 OPEN-006 (auth middleware exception mapping, handlers.cr), and P3 INV-28 (AES-128 .bytesize check, config.cr). Highest security ROI per Lean line.
- **`UrlSanitizer/Proxy` → `DEFER`**: Tiny url_sanitizer.cr surface (4 live fns, 2 needs_manual_lean = 50%), but routes/proxy.cr and routes/video_playback.cr are absent from live_fns due to A2, and all P0/P1/P2 URL-injection bugs inside this domain (INV-01 P0, INV-04 P1, FIX-014 P0, INV-18 P2, INV-13 P2) are covered by generalist A2/A3/A5/A7 fixes. Remaining Category B misses (FIX-008 P1 in routes/images.cr, OPEN-011 P2 in storyboard.cr) live outside url_sanitizer.cr. Revisit after A2+A3+A5 ship. *(baseline files absent from `live_fns` before `A2`: `src/invidious/routes/proxy.cr`, `src/invidious/routes/video_playback.cr`)* *(Wave 3 update: `A5`+`A2` already caught `FIX-014` [P0] and `INV-18` [P2], and `A2` moved `INV-13` [P2] to partial; `A3` covers `INV-01`/`INV-04`.)*
- **`CToken/Pagination` → `DEFER`**: Low manual share on paper (2/24 = 8.3%) only because 22/24 fns are auto_vc_failed (47 failed VCs, mostly opaque abstractions in routes/api/v1/authenticated.cr), while search/ctoken.cr is absent from live_fns due to A2. Both Category B misses are P2 (OPEN-013 overlapping windows, OPEN-021 raw token in GET query), while INV-17 is already caught and INV-14/OPEN-031 are unlocked by A2. Defer manual pagination-window Lean spec until A2 restores search/ctoken.cr reachability and VCGen triage clears authenticated.cr noise. *(baseline files absent from `live_fns` before `A2`: `src/invidious/routes/feeds.cr`, `src/invidious/search/ctoken.cr`)* *(Wave 3 update: `A2` restored `auto-verify --slice ctoken` 0/0→2/2 and moved `INV-14` [P2] to partial.)*
- **`Jobs/NotificationStream` → `DEFER`**: Highest manual fraction (25/26 = 96.2% needs_manual_lean: constructors, DB::Database, Time, CanYield), and all 4 P1 bugs (INV-05, INV-07, INV-08, OPEN-028) are already handled by legacy MT000 or generalist A2/A3/A8 fixes. Only 2 Category B retry/state-machine bugs remain (OPEN-007 P1, FIX-002 P2). Defer formal state-machine proof until generalist fixes land. *(baseline files absent from `live_fns` before `A2`: `src/invidious/jobs/base_job.cr`, `src/invidious/jobs/clear_expired_items_job.cr`)* *(Wave 3 update: `A2` caught `OPEN-028` [P1] and `A9` caught `INV-24` [P2]; `INV-08` remains partial.)*
- **`StaticAssetsHandler` → `SKIP`**: 0 Category B bugs (INV-15 P2 is already CAUGHT_DIRECT by verify-bugs and tuned sweep_stmt) and 5/7 (71.4%) needs_manual_lean due to HTTP::Server::Context/Path/HTTP::Headers. Zero ROI for manual Lean 4 proofs.
- **`Parsers/I18next` → `SKIP`**: Massive manual surface (157/181 = 86.7% needs_manual_lean: Video, VideoPreferences, Storyboard, JSON::PullParser) with only 1 P3 Category B bug (INV-20). 12 misses are Category A (mostly A4b KeyError + A3/A5/A7) and 7 are Category C external YouTube API/locale churn. Lowest ROI per Lean line of any subsystem. *(baseline files absent from `live_fns` before `A2`: `src/invidious/comments/youtube.cr`, `src/invidious/videos/regions.cr`)* *(Wave 3 update: `A5` caught `INV-21` [P3] and `A9` caught `INV-26` [P3].)*

> **Outside the 7 named subsystems (`Other`)**: **8** Category B bugs sit outside these 7 slices (P0:1, P1:2, P2:4, P3:1), including the sole Category B **P0** bug (`FIX-001`, SQL `DELETE ... WHERE index = $1` missing `AND plid = $2` IDOR), `FIX-013` (P1 route shadowing), `OPEN-002` (P1 `NotFoundException` propagation), `OPEN-008` (P2 search-filter round-trip), `OPEN-015` (P2 HTTP 404 status), `OPEN-027` (P2 export completeness), `OPEN-033` (P3 HTTP 500 vs 404), and `INV-09` (P2 channel-send fiber leak). After `Tokens/Auth`, an SQL tenant-scoping invariant spec on `database/` is the highest-severity Stage 2 candidate.

