# Teinaguard Corpus Benchmark Report (`P7` -> `P13` -> `P14` -> `P15`)

Generated from live Crystal 1.22.3 + Lean 4 (`v4.16.0`) executions with zero modifications to `lean/`, `scripts/audit_axioms.sh`, or external target repositories (`tmp/corpus/<repo>`).

For the human review UI, AI-agent JSON/digest interface, persistent triage feedback memory, and scheduled daily CI workflow, see [`DAILY_CI_AND_AGENTS.md`](file:///home/antigravity/lukas8219/crystal-verifier/docs/DAILY_CI_AND_AGENTS.md).

## 1. Corpus Setup

All 5 repositories were cloned under gitignored `tmp/corpus/<repo>` at pinned commit SHAs, installed via `shards install --without-development --ignore-crystal-version`, and analyzed with `no_codegen = true` under Crystal 1.22.3.

| Repo | Manifest | Pinned Commit SHA | Entrypoint | Types | Functions | Raw Time | Tuned Time |
|---|---|---|---|---:|---:|---:|---:|
| `cloudamqp/lavinmq` | `targets/lavinmq.yml` | `22e14a3be8c2` | `src/lavinmq.cr` | 493 | 5,320 | 37s | 38s |
| `iv-org/invidious` | `targets/invidious.yml` | `1ee5530ccedf` | `src/invidious.cr` (`-D skip_videojs_download`) | 223 | 2,132 | 22s | 21s |
| `kemalcr/kemal` | `targets/kemal.yml` | `e9833bf866d8` | `examples/websocket-chat/app.cr` | 53 | 455 | 6s | 5s |
| `martenframework/marten` | `targets/marten.yml` | `b5062e7c2331` | `src/marten_cli.cr` | 667 | 4,735 | 10s | 10s |
| `mperham/sidekiq.cr` | `targets/sidekiq.yml` | `62468bdeb22c` | `examples/sidekiq.cr` | 36 | 262 | 4s | 4s |

## 2. Iteration Progression (`P7` -> `P13` -> `P14` -> `P15`)

| Metric | `P7` | `P8` | `P9/P10` | `P13` | `P14` | `P15` (Latest) |
|---|---:|---:|---:|---:|---:|---:|
| Raw findings (all 5 repos) | 1,428 | 1,262 | 1,595 | 1,485 | 1,493 | **1,493** |
| Tuned findings (all 5 repos) | 489 | 304 | 332 | 317 | 303 | **303** |
| Raw -> Tuned compression ratio | 2.92x (65.8%) | 4.15x (75.9%) | 4.80x (79.2%) | 4.68x (78.7%) | 4.93x (79.7%) | **4.93x (79.7%)** |
| `kemal` tuned `sweep` findings | — | — | — | 11 | 3 | **3** (`28.00x`, `96.4%`) |
| `marten` tuned `sweep` findings | — | — | — | 118 | 112 | **112** (`3.24x`, `69.1%`) |
| `lavinmq` tuned `sweep` findings | — | — | — | 164 | 164 | **164** (`5.72x`, `82.5%`) |
| Empty witness `"file"` fields | — | 0 | 0 | 0 | 0 | **0** |
| Absolute `/home/...` witness paths | — | present | 0 | 0 | 0 | **0** |
| `VC_TOOL_ERROR` Lean parse/keyword errors | — | — | present | 0 | 0 | **0** |
| Trailing `+` in `suggested_fix` generics | — | — | — | present | present | **0** |

Note: `P15` addressed all cross-repo findings surfaced by Eval Round 3 (`P14` @ `c71014c`):
- `FeedbackStore` / `AutoFormalVerifier` / `UnifiedFinding` / `CLI`: added `fp_other` verdict, clean `ArgumentError` CLI exit, `-q`/`--quiet` on `feedback record`, `rule_id` backfill from `--inputs`/`--coverage` (eliminating `"UNKNOWN"` buckets), `DischargedVCSite` tracking and pre-suppression cross-tool dedup of `BUG001`/`BUG002`/`BUG003` (preventing resurrection when a VC is suppressed or discharged), `UnionDowncastChecked` branch-check fix hint, blast-radius sorting (`-suppressed_sites_count`), and `migration_tier`/`witness_write_method`/`locks_on_write`/`locks_on_read` in `priority_action_queue`.
- `CirDumper` / `VCGen` / `BugHunter`: union-aware `non_int_arith_type?`, `total_*` `Float64` methods, `try` block return-type inference, `Crystal::Or` desugared `||=` `Float64 | Int` preservation, `split` + `Array` iterator element binding, zero-arg-only `IntCastChecked` (excluding radix `String#to_u16(16)`), integer-source evidence requirement on `IntCastChecked`, bitwise int type preservation (`(u16 >> 8).to_u8`), inline `IO.copy` nonnegativity, `has_opaque_operand` classification (`opaque_abstraction` -> `NEEDS_TRIAGE`), `self.prop` non-nil resolution, and clear signed-to-unsigned cast wording (`>= 0`).
- `EscapeAnalyzer` / `StToMtAuditor`: added `"on_terminate"` to `EscapeAnalyzer::CALLBACK_METHODS`, stripped Crystal virtual `+` suffixes in `compute_suggested_fix`, generalized `Serializable` fix text, avoided `Atomic` on multi-field writers, prioritized live witnesses before `kind_rank`, and demoted `load_from_*`/`setup_*` helpers (switching `DefinitionsStore#@exchanges` witness to `exchange?:61` and `MQTT::Session#@permission_context` to `publish:522`).

## 3. Tool 1 — ST -> MT Migration Auditor (`sweep` & `verify-bugs`)

### `sweep` Raw vs. Tuned Breakdown (`benchmarks/{raw,tuned}/*.jsonl`, `P15`)

| Repo | Raw | Tuned | Ratio | Reduction | Rules (Tuned) |
|---|---:|---:|---:|---:|---|
| `lavinmq` | 938 | 164 | 5.72x | 82.5% | `MT001=135, MT002=22, MT005=3, MT007=4` |
| `invidious` | 54 | 5 | 10.80x | 90.7% | `MT001=4, MT002=1` |
| `kemal` | 84 | 3 | 28.00x | 96.4% | `MT002=3` |
| `marten` | 363 | 112 | 3.24x | 69.1% | `MT001=96, MT002=15, MT005=1` |
| `sidekiq` | 54 | 19 | 2.84x | 64.8% | `MT001=17, MT002=2` |
| **TOTAL** | **1,493** | **303** | **4.93x** | **79.7%** | `Tier1=299, Tier3=4` |

### Eval Progression (`P13` -> `P14` -> `P15`, Top-25 Closed-World Queue)

Independent fresh-agent triage of `priority_action_queue` (`#1..#25`, or all items if `< 25`) verified against pinned target sources:

| Repo | `P13` Active / T10 / Excl. `wf` | `P14` Active / T10 / Excl. `wf` | `P15` Active / T10 / Excl. `wf` | `P15` `n` (`tp`, `wf`, `vc`, `boot`, `alias`, `other`) | `P15` Auto-Verify (`cov`, `ce`, `opaq`, `err`) | `P15` UX |
|---|---|---|---|---|---|---|
| `cloudamqp/lavinmq` | `210` / `70.0%` / `86.4%` | `233` / `70.0%` / `78.3%` | **`195`** / **`70.0%`** / `68.2%` | `25` (`15`, `3`, `0`, `5`, `2`, `0`) | `11/100`, `ce=8`, `opaq=11`, `err=0` | `3.5/5` |
| `iv-org/invidious` | `61` / `10.0%` / `4.8%` | `65` / `20.0%` / `23.8%` | **`55`** / **`30.0%`** / `20.0%` | `25` (`4`, `5`, `12`, `3`, `0`, `1`) | `50/100`, `ce=12`, `opaq=37`, `err=0` | `3.0/5` |
| `kemalcr/kemal` | `23` / `20.0%` / `17.4%` | `9` / `33.3%` / `33.3%` | **`6`** / **`50.0%`** / **`50.0%`** | `6` (`3`, `0`, `2`, `1`, `0`, `0`) | `4/100`, `ce=3`, `opaq=0`, `err=0` | `4.0/5` |
| `martenframework/marten` | `224` / `0.0%` / `0.0%` | `201` / `0.0%` / `4.0%` | **`174`** / `0.0%` / `0.0%` | `25` (`0`, `0`, `0`, `16`, `0`, `9`) | **`96/100`**, `ce=1`, `opaq=0`, `err=0` | `3.0/5` |
| `mperham/sidekiq.cr` | `52` / `20.0%` / `20.0%` | `39` / `50.0%` / `30.4%` | **`37`** / **`60.0%`** / `28.0%` | `25` (`7`, `0`, `6`, `3`, `0`, `9`) | `4/100`, `ce=2`, `opaq=16`, `err=0` | `3.5/5` |
| **TOTAL** | `570` active, `23.6%`/`25.0%` | `547` active, `31.2%`/`33.7%` | **`467` active (`-18.1%`)**, `27.4%`/`29.6%` | `106` (`29`, `8`, `20`, `28`, `2`, `19`) | **`0` `VC_TOOL_ERROR`** | **`3.4/5`** |

Key verified `P15` outcomes:
- Mean Top-10 precision across the 4 concurrent apps (`lavinmq`, `invidious`, `kemal`, `sidekiq`) climbed monotonically: **`30.0%` (`P13`) -> `43.3%` (`P14`) -> `52.5%` (`P15`)**.
- Live `agent-digest` `rule_id` backfill eliminated all `"UNKNOWN"` buckets (`109 -> 0`), `BUG002`/`BUG003` resurrection after VC suppression/discharge dropped to `0`, `feedback record --quiet` and `fp_other` ran with `0` CLI errors across all `106` invocations, `VC_TOOL_ERROR` stayed `0`, and trailing `+` generic suffixes in `suggested_fix` dropped to `0`.
- Total `active_findings` dropped `570 -> 547 -> 467` (`-18.1%`), and `marten` formal auto-coverage reached **`96/100`** (`failed_vcs=1`).
- Note on `lavinmq` / `invidious` overall strict % shift: blast-radius sorting (`-suppressed_sites_count`) moved larger clusters (`MFile#@pos`, `MQTT::Session#@awaiting_pubrel`, `Exchange#@delayed_queue`, `DefinitionsStore#@definitions_file`) into the Top-25 ahead of single-site asymmetric `TP`s, and `invidious` removed `BUG002` FPs so `#10..#25` pulled in loop/accumulator `AddChecked` VCs.

## 4. Honest Remaining Limits for Real-World Usage

1. **Per-request instance isolation & framework boot graphs (`marten`, `sidekiq`):** `marten_cli.cr` itself has only one `spawn` in `src/` (a CLI spinner), so its Top-25 consists of `Marten.setup_*` / CLI-only writes (`fp_boot=16`) and unshared per-request objects (`fp_other=9`: `FlashStore`, `Template::Context`, `ErrorSet`, `BlockStack`, `Cookies`, `Schema`, `Session::Store::Base`, `Handlers::Base`, `HTTP::Request`), pushing `Asset::Engine#@loaded_manifests` to `#27` (`#2` post-feedback).
2. **Loop, class-invariant, and compound-expression VCs:** `VCGen` does not yet carry `each_with_index` bounds (`0 <= i < size <= Int32::MAX`), class accumulator invariants (`LimitedBodyIO#@bytes_read <= @limit`, `NullIO#@out_count`), or `PowChecked` (`count ** 4` overflow at `|count| >= 216`).
3. **Minor diagnostics polish (non-blocking):** `LEAN_OPAQUE_VC` messages currently say `"manual nil/tag check needed"` even on abstracted `AddChecked`/`SubChecked` theorems; `agent-digest` backfills `rule_id` in memory rather than rewriting `.teinaguard-feedback.json` for standalone `feedback stats`; `Kemal::Config#@running` and `Marten::Template::Loader::AppDirs#@app_loaders` remain recall gaps; `UnionDowncastChecked` hints use literal `TargetType`.
4. **Full-repo formal coverage scaling:** Parallelizing `lake env lean` across batches would expand `auto-verify` beyond `--max-fns 100 --max-vcs 60` without increasing CI latency.

