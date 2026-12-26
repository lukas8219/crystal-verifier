# `crystal-verifier` v0.2.0 → v0.3.0 Delta Evaluation Report

## Run Metadata

| Field | Value |
|---|---|
| Baseline version | `0.2.0` (commit `efe5561`, reports in `reports/evals/{mint,kemal,hetzner-k3s,invidious,lucky}.md`) |
| Evaluated version | `0.3.0` (commit `4fb58ae`, `/home/antigravity/lukas8219/crystal-verifier/bin/crystal-verifier`) |
| Crystal / Lean | `Crystal 1.22.3` / `Lean 4.16.0` |
| Eval repos | `/home/antigravity/evals/{mint-lang__mint,kemalcr__kemal,vitobotta__hetzner-k3s,iv-org__invidious,luckyframework__lucky}` |
| Methodology | Cleared `.formal-cache/` before each repo's v0.3 runs; ran heavy commands sequentially with `timeout 180s`; recorded exact exit codes and wall times; raw outputs saved under `/tmp/v03_delta/` |

---

## Summary Delta Table (v0.2 → v0.3.0)

| Repo | Metric / Check | v0.2 (`efe5561`) | v0.3 (`4fb58ae`) | Delta / Verdict |
|---|---|---|---|---|
| **`mint-lang/mint`** | Full `extract` (`src/mint.cr`) | CRASH (`JSON::Error` nesting 100 at `60.85s`) | **PASS** (`EXIT=0`, `116.776s` cold / `10.686s` warm, `360` types, `3,836` funcs, `52M` out / `21M` cache) | **FIXED** (deep JSON serializer) |
| **`mint-lang/mint`** | Full `sweep` (`formal/verifier.toml`, warm cache) | CRASH (cache) / >11m hang (`--no-cache`) | `EXIT=124` (`180.046s` timeout, no JSON crash) | **Partial** — no nesting crash, still times out at `180s` |
| **`mint-lang/mint`** | `check --slice utils` (`unknown` in `gaps` / `lean_errors`) | `10` VCs, `4` discharged, `16` gaps (`10` `unknown`) | `10` VCs, `4` discharged, `6` gaps (`0` `unknown`, `0` `lean_errors`) | **FIXED** (`-10` `unknown`, `-10` `lean_errors`) |
| **`mint-lang/mint`** | Warm-cache slice isolation (`utils` → `lsp_parser` → `utils`) | **POISONED** (`lsp_parser` returned `utils` gaps) | **ISOLATED** (`utils`: `10` VCs / `6` gaps; `lsp_parser`: `0` / `0`; repeat `utils`: `10` / `6` in `4.326s`) | **FIXED** (3 distinct `.cir.json` cache files) |
| **`kemalcr/kemal`** | `check` full (`Kemal*`) | `19` VCs, `6` discharged (`31.6%`), `137` gaps (`124` `unknown`) | `19` VCs, `9` discharged (`47.4%`), `10` gaps (`0` `unknown`, `2` `lean_errors`) | **FIXED** (`+3` discharged, `-122` Lean errors, `-124` `unknown`) |
| **`kemalcr/kemal`** | `check --slice param_parser` | `7` VCs, `4` discharged (`57.1%`), `3` `A_external` gaps + `11` Lean errors | `7` VCs, `5` discharged (`71.4%`), `2` `A_external` gaps (`0` `unknown`, `0` `lean_errors`) | **FIXED** (`String#split` FP dropped; `8*1024*1024` dropped in full; `IO.copy.to_u64` remains in full) |
| **`kemalcr/kemal`** | `sweep` `MT002` / empty `span.file` | `11` (`@registered_methods` only) / `13` empty `span.file` | **`38`** (adds `Radix::Tree` + `HANDLERS`/`ERROR_HANDLERS`/etc.) / **`0`** empty `span.file` | **FIXED** (catches KML-01, KML-02, `WebSocketHandler#@routes`) |
| **`vitobotta/hetzner-k3s`** | `check` full | `160` VCs, `19` discharged (`11.9%`), `909` gaps (`768` `unknown`) | `160` VCs, `25` discharged (`15.6%`), `135` gaps (`0` `unknown`, `78` `lean_errors`) | **FIXED** (`+6` discharged, `-690` Lean errors = `-89.8%`) |
| **`vitobotta/hetzner-k3s`** | `sweep` `MT000` / `MT002` | `MT000=11` (`7` `Channel` FPs), `MT002=1` | **`MT000=4`** (`0` `Channel` FPs), `MT002=12` (`+3` `@@dot_env` reads, **`+8` read-only `const:*` FPs**) | **Mixed** — `MT000` fixed; **regression: `MT002` read-only `const:*` noise** |
| **`vitobotta/hetzner-k3s`** | `emit-lean --namespace Configuration::Validators::PortRange` | `lake env lean` **FAIL** (2 `unexpected token '::'` errors) | `namespace Configuration.Validators.PortRange`, `lake env lean` **`EXIT=0`** (0 errors, 0 warnings) | **FIXED** |
| **`vitobotta/hetzner-k3s`** | `repro --report <agent.json> --run` | CRASH (`JSON::SerializableError`) | **`EXIT=0`, `CONFIRMED_RUNTIME` (`OverflowError`)** on `retry_delay_seconds(-2147483648_i32)` | **FIXED** (minor `../` absolute-path bug in emitted `repro_code`) |
| **`iv-org/invidious`** | `flags = ["skip_videojs_download"]` on `src/invidious.cr` | Blocked (required `eval_driver.cr`) | **PASS** (`EXIT=0`, `157.260s`, `175` types, `1,488` funcs, `0` diags) | **FIXED** |
| **`iv-org/invidious`** | `check --slice pure_helpers` | Poisoned by cache → ran full repo (`1,029` VCs, `446` discharged, `583` named + `196` `unknown`) | True slice: **`34` VCs, `28` discharged (`82.4%`), `6` gaps (`0` `unknown`, `0` `lean_errors`)** | **FIXED** (slice cache isolation + `0` `lean_errors`) |
| **`iv-org/invidious`** | `check` full (apples-to-apples vs v0.2 `1,029` VCs) | `eval_driver.cr`: `1,029` VCs, `446` discharged (`43.3%`), `583` named + `196` `unknown` | `eval_driver.cr`: `1,029` VCs, **`88` discharged (`8.6%`), `941` gaps (`0` `unknown`, `19` `lean_errors`)** (`src/invidious.cr`: `1,053` / `90` / `963` / `19`) | **Mixed / Flagged Anomaly** — `lean_errors` `-90.3%`, **but `discharged` dropped `-358` (`+358` named gaps; see §4 & §6)** |
| **`iv-org/invidious`** | `sweep` `MT000` / `MT001` empty file / `MT002` | `MT000=26`, `MT001=22` (all empty `span.file`), `MT002=5` | `MT000=18`, `MT001=22` (**`0` empty `span.file`**), **`MT002=57`** (catches `YTIMG_POOLS`, `SABR_POOLS`, `STATISTICS`, `INSTANCES`, `@@cached_files`, Kemal `CONTENT_FOR_BLOCKS`; `1` read-only `const:ALLOWED_HOST_PATTERNS` FP) | **Major recall win** (+1 minor read-only `const:*` FP) |
| **`luckyframework/lucky`** | `check` full (`Lucky*`) | `92` VCs, `5` discharged (`5.4%`), `321` gaps (`234` `unknown`) | `92` VCs, `8` discharged (`8.7%`), `84` gaps (`0` `unknown`, `29` `lean_errors`) | **FIXED** (`+3` discharged, `-205` Lean errors = `-87.6%`) |
| **`luckyframework/lucky`** | `sweep` `MT002` | `0` (missed `accept_header_formats`, `FormatRegistry`) | `1` (**still misses** `accept_header_formats` & `FormatRegistry`; flags read-only `const:ASSET_EXTENSIONS`) | **Not fixed** (+1 read-only `const:*` FP) |

---

## Per-Repo Detailed Results

### 1. `mint-lang/mint` (`/home/antigravity/evals/mint-lang__mint`)

**Manifests inspected:** `formal/verifier.toml` (`src/mint.cr`, `targets = ["Mint*"]`, 9 slices including `utils` and `lsp_parser`), `verifier_utils.toml`, `verifier_location.toml`, `verifier_lsp_parser.toml`, `verifier_mt.toml`, `verifier_eval_mt.toml`, `verifier_semver.toml`.

| Command | Exit | Wall Time | Result |
|---|---:|---:|---|
| `extract --manifest formal/verifier.toml -o /tmp/v03_delta/mint_full_cir.json` (cold) | `0` | `116.776s` | `360` types, `3,836` functions, `0` diagnostics, `drift=3c0058cb7ad0`; output `52M`, cache `.formal-cache/88189a8655ffc4e3.cir.json` (`21M`). **No `JSON::Error` nesting-100 crash.** |
| `extract --manifest formal/verifier.toml -o /tmp/v03_delta/mint_full_cir_warm.json` (warm) | `0` | `10.686s` | Same `360`/`3,836`/`drift=3c0058cb7ad0` (**10.9× faster** than cold) |
| `sweep --manifest formal/verifier.toml -o /tmp/v03_delta/mint_sweep_full.json` (warm cache) | `124` | `180.046s` | Timed out at `180s` inside `sweep` (no JSON crash) |
| `check --manifest formal/verifier.toml --slice utils --format=agent -o /tmp/v03_delta/mint_check_utils.json` | `1` | `74.299s` | `total_vcs=10`, `discharged=4`, `gaps=6` (`tier_a=0`, `tier_b=6`), `unknown=0`, `lean_errors=0`. Ops: `SubChecked: 4`, `AddChecked: 1`, `NegChecked: 1` (2 real `VLQ` bugs + 4 `SourceMapGenerator` FPs). |
| `check --manifest formal/verifier.toml --slice lsp_parser --format=agent -o /tmp/v03_delta/mint_check_lsp_parser.json` (warm) | `0` | `72.404s` | `total_vcs=0`, `discharged=0`, `gaps=0`, `tier_a=0`, `tier_b=0`, `unknown=0`, `lean_errors=0`. |
| `check --manifest formal/verifier.toml --slice utils --format=agent -o /tmp/v03_delta/mint_check_utils_warm.json` (warm repeat) | `1` | `4.326s` | Identical to run 1 (`10` / `4` / `6` / `0` `lean_errors`), **17.2× faster** warm. |

**Cache files produced in `.formal-cache/`:**
- `88189a8655ffc4e3.cir.json` (`21M`, full `Mint*`)
- `095a419a12d21bd1.cir.json` (`89K`, `utils` slice)
- `c80e22200d19e8a7.cir.json` (`13K`, `lsp_parser` slice)

**Observations:**
- JSON nesting-100 crash, `unknown` inflation in `utils`, and cross-slice cache poisoning are all **100% resolved**.
- Full-repo `sweep` still exceeds `180s` even with warm CIR cache (did not terminate before `timeout 180s`).

---

### 2. `kemalcr/kemal` (`/home/antigravity/evals/kemalcr__kemal`)

**Manifest inspected:** `formal/verifier.toml` (`entrypoint = "eval_driver.cr"`, `targets = ["Kemal*"]`, `shared_roots = ["Kemal::Config", "Kemal::RouteHandler", "Kemal::WebSocketHandler"]`, 9 slices including `param_parser`).

| Command | Exit | Wall Time | Result |
|---|---:|---:|---|
| `check --manifest formal/verifier.toml --format=agent -o /tmp/v03_delta/kemal_check_full.json` | `1` | `35.786s` | `total_vcs=19`, `discharged=9` (`47.4%`), `gaps=10` (`tier_a=4`, `tier_b=6`), `unknown=0`, `lean_errors=2`. Ops: `AddChecked: 9`, `IntCastChecked: 1`. |
| `check --manifest formal/verifier.toml --slice param_parser --format=agent -o /tmp/v03_delta/kemal_check_param_parser.json` | `1` | `29.512s` | `total_vcs=7`, `discharged=5` (`71.4%`), `gaps=2` (`tier_a=2`, `tier_b=0`), `unknown=0`, `lean_errors=0`. Ops: `AddChecked: 2`. |
| `sweep --manifest formal/verifier.toml -o /tmp/v03_delta/kemal_sweep.json` | `0` | `1.017s` | `53` types, `454` funcs, `46` diagnostics (`MT002_COLLECTION_RACE: 38`, `MT001_MULTIWORD_TEARING: 7`, `SG001_MUTATING_HASH_DEFAULT: 1`), `empty_span_file: 0`. |

**v0.2 FP check on `param_parser` and full:**
- `Kemal::Config#initialize` `8 * 1024 * 1024` (`config.cr:109,110`): **DROPPED** (constant folding worked; absent from `kemal_check_full.json`).
- `Kemal::ParamParser#media_type` `value.split(';', 2)[0]` (`param_parser.cr:115`): **DROPPED** (absent from both `param_parser` and full).
- `Kemal::FileUpload#initialize` `IO.copy(upload.body, file).to_u64` (`file_upload.cr:33:17`): **STILL PRESENT** in full check (`IntCastChecked`, `A_external`). Note: `FileUpload` is outside `param_parser`, so `param_parser` now reports **2/2 true bugs** (`LimitedBodyIO#increment_bytes_read` at `param_parser.cr:53:9` and `ParamParser#read_body_with_limit` at `param_parser.cr:277:39`) with `0` `lean_errors`.
- Remaining `2` `lean_errors` in full check (both `vc_id: null` at `/tmp/cv_check_-20261226-671625-63w5z6.lean:76`): `failed to synthesize Decidable (a✝ = b✝)` and `typeclass instance problem is stuck ... Repr ?m.2382`.

**`sweep` `MT002_COLLECTION_RACE` target breakdown (`38` total, up from `11`):**
- `const:HANDLERS`: `11` (`src/kemal/config.cr:223-272`)
- `const:ERROR_HANDLERS`: `7` (`config.cr:196`, `exception_handler.cr:45,72,105`, `filter_handler.cr:114`, `route_handler.cr:332`)
- `Kemal::RouteHandler#@routes`: `6` (`Radix::Tree#find` / `#add`, `route_handler.cr:192-369`)
- `Kemal::RouteHandler#@registered_methods`: `5` (`Set`)
- `const:CUSTOM_HANDLERS`: `2` (`config.cr:178,263`)
- `const:FILTER_HANDLERS`: `2` (`config.cr:186,271`)
- `const:EXCEPTION_HANDLERS`: `2` (`config.cr:206`, `exception_handler.cr:38`)
- `Kemal::WebSocketHandler#@routes`: `2` (`Radix::Tree#find` / `#add`, `websocket_handler.cr:50,67`)
- `Kemal::RouteHandler#routes=:routes`: `1` (`Radix::Tree#root`, `route_handler.cr:140`)

**Cache files produced:** `810fa20d5db99d22.cir.json` (`1.4M`, full) and `ecb3f69a9656ede1.cir.json` (`120K`, `param_parser`).

---

### 3. `vitobotta/hetzner-k3s` (`/home/antigravity/evals/vitobotta__hetzner-k3s`)

**Manifest inspected:** `formal/verifier.toml` (`entrypoint = "src/hetzner-k3s.cr"`, 9 slices including `config_validators` and `util`; `Hetzner::Instance::Create` belongs to `hetzner` / full, not `util`).

| Command | Exit | Wall Time | Result |
|---|---:|---:|---|
| `check --manifest formal/verifier.toml --format=agent -o /tmp/v03_delta/hk3s_check_full.json` | `1` | `142.772s` | `total_vcs=160`, `discharged=25` (`15.6%`), `gaps=135` (`tier_a=69`, `tier_b=66`), `unknown=0`, `lean_errors=78` (`47` `failed to synthesize`, `31` `typeclass instance problem is stuck`). Ops: `NotNilChecked: 71`, `AddChecked: 29`, `ArrayIndexSignedChecked: 21`, `UnionDowncastChecked: 7`, `SubChecked: 6`, `NegChecked: 1`. |
| `sweep --manifest formal/verifier.toml -o /tmp/v03_delta/hk3s_sweep.json` | `0` | `6.441s` | `270` types, `2,910` funcs, `28` diagnostics (`MT000: 4`, `MT001: 12`, `MT002: 12`), `empty_span_file: 0`. |
| `check --manifest formal/verifier.toml --slice util --format=agent -o /tmp/v03_delta/hk3s_check_util.json` | `1` | `38.584s` | `total_vcs=5`, `discharged=0`, `gaps=5` (`tier_a=1`, `tier_b=4`), `unknown=0`, `lean_errors=7` (`5` `failed to synthesize`, `2` `typeclass instance problem is stuck`). Ops: `NotNilChecked: 2`, `ArrayIndexSignedChecked: 1`, `AddChecked: 1`, `SubChecked: 1`. |
| `emit-lean --manifest formal/verifier.toml --slice config_validators --namespace Configuration::Validators::PortRange -o /tmp/hk3s_port_range.lean` | `0` | `44.993s` | Line 6: `namespace Configuration.Validators.PortRange`; line 533: `end Configuration.Validators.PortRange`. |
| `lake env lean /tmp/hk3s_port_range.lean` (from `crystal-verifier/lean`) | `0` | `1.027s` | **0 errors, 0 warnings** (was 2 `unexpected token '::'` errors in v0.2). |
| `repro --report /tmp/v03_delta/hk3s_check_full.json --vc vc_Hetzner_Instance_Create_retry_delay_seconds_0_sub_checked --entrypoint src/hetzner-k3s.cr --out /tmp/v03_delta/hk3s_repro_retry.cr --run` | `0` | `54.320s` | Parsed `--format=agent` JSON cleanly; status **`CONFIRMED_RUNTIME`**, `exception_class: "OverflowError"`, `message: "Arithmetic overflow"` (`Hetzner::Instance::Create.retry_delay_seconds(-2147483648_i32)`). |
| `repro --report /tmp/v03_delta/hk3s_check_util.json --entrypoint src/hetzner-k3s.cr --out /tmp/v03_delta/hk3s_repro_util.cr --run` | `0` | `0.136s` | Parsed all 5 `--format=agent` gaps cleanly (0 `JSON::SerializableError`); all 5 returned `NEEDS_HARNESS`. |

**`sweep` breakdown:**
- `MT000_CHANNEL_ALIAS_AFTER_SEND` (`4`, down from `11`): **All `7/7` `Channel(...)` FPs eliminated.** Remaining 4: `e` (`src/cluster/delete.cr:273`), `first_master_instance` (`src/kubernetes/worker/setup.cr:62`), `workers` (`src/kubernetes/worker/setup.cr:62,64`).
- `MT001_MULTIWORD_TEARING` (`12`, unchanged): 1 TP (`Hetzner::Client#@rate_limited_until`) + 11 DTO/config FPs.
- `MT002_COLLECTION_RACE` (`12`, up from `1`):
  - `@@dot_env`: `3` reads (`src/configuration/secret_environment.cr:58,68,91`) + `Configuration::SecretEnvironment.values=:values`: `1` (`line 102`).
  - **NEW FP noise (`8`):** `const:PROTOCOLS` (`2`, `firewall_rule.cr:36,38`), `const:LEGACY_FIREWALL_SERVICES` (`1`, `local_firewall/setup.cr:235`), `const:DRA_RESOURCES` (`2`, `cluster_autoscaler.cr:213,219`), `const:DRA_VERBS` (`1`, `cluster_autoscaler.cr:220`), `const:COMPONENTS` (`1`, `token_reload.cr:41`), `const:POLICY_NAMES` (`1`, `metadata_service_policy.cr:83`). All 6 constants are immutable `%w(...)` / literal arrays with zero mutations — flagged purely on reads (`includes?`, `join`, `all?`, `map`, `select`).

**Cache files produced:** `1f9a5e7a984a2621.cir.json` (`9.8M`, full), `64df3b2d5c6d0f0f.cir.json` (`1.4M`, `config_validators`), `ca355ec844e512c6.cir.json` (`247K`, `util`).

---

### 4. `iv-org/invidious` (`/home/antigravity/evals/iv-org__invidious`)

**Manifests tested:**
- `/tmp/v03_delta/invidious_v03.toml`: identical to `formal/verifier.toml` except `entrypoint = "src/invidious.cr"` and `flags = ["skip_videojs_download"]` (no `eval_driver.cr`).
- `formal/verifier.toml`: original `eval_driver.cr` manifest (run additionally to isolate the `discharged` delta from entrypoint changes).

| Command | Exit | Wall Time | Result |
|---|---:|---:|---|
| `extract --manifest /tmp/v03_delta/invidious_v03.toml -o /tmp/v03_delta/inv_cir.json` | `0` | `157.260s` | `175` types, `1,488` funcs, `0` diagnostics, `drift=4631181361eb`; output `76M`, cache `4a63ba109375f3eb.cir.json` (`27M`). **Direct `src/invidious.cr` worked via manifest `flags`!** |
| `sweep --manifest /tmp/v03_delta/invidious_v03.toml -o /tmp/v03_delta/inv_sweep.json` | `0` | `11.778s` | `175` types, `1,488` funcs, `97` diagnostics (`MT000: 18`, `MT001: 22`, `MT002: 57`), **`empty_span_file: 0`** (all 22 `MT001` now have valid source paths!). |
| `check --manifest /tmp/v03_delta/invidious_v03.toml --slice pure_helpers --format=agent -o /tmp/v03_delta/inv_check_pure_helpers.json` | `1` | `40.347s` | `total_vcs=34`, `discharged=28` (`82.4%`), `gaps=6` (`tier_a=4`, `tier_b=2`), `unknown=0`, `lean_errors=0`. Ops: `ArrayIndexSignedChecked: 3`, `IntCastChecked: 2`, `MulChecked: 1`. (Cache file: `3f859ef6be4c2e4d.cir.json`, `372K`.) |
| `check --manifest /tmp/v03_delta/invidious_v03.toml --format=agent -o /tmp/v03_delta/inv_check_full.json` | `1` | `116.919s` | `total_vcs=1,053`, `discharged=90` (`8.5%`), `gaps=963` (`tier_a=938`, `tier_b=25`), `unknown=0`, `lean_errors=19`. |
| `check --manifest formal/verifier.toml --format=agent -o /tmp/v03_delta/inv_check_eval_driver.json` | `1` | `139.863s` | `total_vcs=1,029`, **`discharged=88` (`8.6%`), `gaps=941` (`tier_a=932`, `tier_b=9`)**, `unknown=0`, `lean_errors=19` (`14` `failed to synthesize`, `5` `typeclass instance problem is stuck`). |

**Why `pure_helpers` dropped from `1,029` VCs to `34` VCs:**
- In v0.2, `check --slice pure_helpers` hit the slice-cache bug and actually checked the **entire 1,029-VC repo**. In v0.3, `--slice pure_helpers` truly isolates the 4 slice types (`Invidious::Search::CToken`, `Invidious::Helpers::Tokens`, `I18next::Plurals`, `UrlSanitizer`): 4 `A_external` gaps (`tokens.cr:113,117`, `ctoken.cr:8:13`, `url_sanitizer.cr:60:28`) and 2 `B_internal` gaps (`i18next.cr:297,458`), with `0` `lean_errors`.

**Apples-to-apples full-repo (`eval_driver.cr`, `1,029` VCs) op-level comparison (v0.2 vs v0.3):**

| Op | v0.2 (named gaps) | v0.3 (gaps) | Delta |
|---|---:|---:|---:|
| `UnionDowncastChecked` | 447 | 702 | **+255** |
| `ArrayIndexSignedChecked` | 60 | 88 | +28 |
| `NotNilChecked` | 46 | 54 | +8 |
| `AddChecked` | 13 | 39 | +26 |
| `SubChecked` | 9 | 21 | +12 |
| `MulChecked` | 6 | 22 | +16 |
| `IntCastChecked` | 2 | 6 | +4 |
| `SliceIndexChecked` | 0 | 9 | +9 |
| **Total named gaps** | **583** | **941** | **+358** |
| `unknown` / `lean_errors` | `196` (`unknown` in `gaps`) | `0` `unknown` / `19` `lean_errors` | **-177** (`-90.3%`) |
| `discharged` | **446 (`43.3%`)** | **88 (`8.6%`)** | **-358** |

**`sweep` `MT002_COLLECTION_RACE` target breakdown (`57` total, up from `5`):**
- **Real catches (globals/pools):**
  - `const:CONTENT_FOR_BLOCKS`: `32` (Kemal's `lib/kemal/src/kemal/helpers/macros.cr:1` global mutable `Hash` written in `.ecr` views and read in `template.ecr` — genuine upstream Kemal race + cross-request clobber!)
  - `const:STATISTICS` + `const:Invidious::Jobs::StatisticsRefreshJob::STATISTICS`: `9` (`helpers.cr:195,202`, `statistics_refresh_job.cr:47,52,56,62,68`, `routes/api/v1/misc.cr:10,25` — catches INV-10!)
  - `const:SABR_POOLS`: `4` (`connection_pool.cr:364,367,371,377` — catches INV-06!)
  - `const:YTIMG_POOLS`: `2` (`connection_pool.cr:336,341` — catches INV-06!)
  - `const:INSTANCES`: `1` (`instance_refresh_job.cr:54`)
  - `@@cached_files`: `1` (`static_assets_handler.cr:77` — catches INV-15!)
  - `const:JOBS`: `2` (`jobs.cr:29,33`, mutated with `<<` at boot)
- **Existing / retained:** `Invidious::Jobs::NotificationJob#begin:notifications`: `4`, `Video#@info`: `1`.
- **NEW FP:** `const:ALLOWED_HOST_PATTERNS`: `1` (`routes/proxy.cr:78`, read-only `Array#any?`).
- **Still missed from v0.2 FN list:** `SabrConnectionPool#@in_use`, `StaticAssetsHandler::@@current_cache_size`, `NotificationJob#begin:connections`.

---

### 5. `luckyframework/lucky` (`/home/antigravity/evals/luckyframework__lucky`)

**Manifest inspected:** `formal/verifier.toml` (`entrypoint = "eval_driver.cr"`, `targets = ["Lucky*"]`, 7 slices).

| Command | Exit | Wall Time | Result |
|---|---:|---:|---|
| `check --manifest formal/verifier.toml --format=agent -o /tmp/v03_delta/lucky_check_full.json` | `1` | `30.005s` | `total_vcs=92`, `discharged=8` (`8.7%`), `gaps=84` (`tier_a=40`, `tier_b=44`), `unknown=0`, `lean_errors=29` (`18` `failed to synthesize`, `11` `typeclass instance problem is stuck`). Ops: `NotNilChecked: 31`, `SubChecked: 14`, `UnionDowncastChecked: 12`, `AddChecked: 11`, `ArrayIndexSignedChecked: 6`, `SliceIndexChecked: 6`, `MulChecked: 4`. |
| `sweep --manifest formal/verifier.toml -o /tmp/v03_delta/lucky_sweep.json` | `0` | `1.644s` | `208` types, `2,254` funcs, `4` diagnostics (`MT001: 2`, `MT002: 1`, `SG001: 1`), `empty_span_file: 0`. |

**`sweep` notes:**
- `MT002_COLLECTION_RACE` (`1`, up from `0`): flags `const:ASSET_EXTENSIONS` (`src/lucky/dev_asset_cache_handler.cr:35`, read-only `Array#any?` on `%w[...]`).
- **Still missed:** `Lucky::MimeType.accept_header_formats` (`class_getter accept_header_formats = {} of MediaType => Format`, verified SIGSEGV race B15) and `Lucky::FormatRegistry.custom_formats` (`class_getter custom_formats = {} of String => CustomFormat`).
- `MT001` (`2`): same 2 FPs on `LuckyRouter::CompiledParams#@first` / `@second`.
- `SG001` (`1`): same FP on `src/lucky/params.cr:581`.

---

## Remaining Bugs, Gaps & Regressions Flagged

1. **REGRESSION / NEW FP — `MT002_COLLECTION_RACE` flags read-only `const:*` arrays:**
   - Because v0.3 treats top-level/module `const:*` collections as shared without verifying whether any mutating method is called on them, pure read-only constant arrays now trigger false positives: **8** in `hetzner-k3s` (`PROTOCOLS`, `LEGACY_FIREWALL_SERVICES`, `DRA_RESOURCES`, `DRA_VERBS`, `COMPONENTS`, `POLICY_NAMES`), **1** in `invidious` (`ALLOWED_HOST_PATTERNS`), and **1** in `lucky` (`ASSET_EXTENSIONS`). Only flag `const:*` collections that have at least one reachable mutating call (e.g., `<<`, `[]=`, `delete`, `clear`, `insert`, `push`, `pop`, `merge!`).
2. **ANOMALY / POTENTIAL REGRESSION — Invidious full-repo `discharged` fell `446 → 88` (`-358`) on identical `eval_driver.cr` (`1,029` VCs):**
   - Unlike the other 4 repos (where `discharged` stayed flat or rose: `mint utils` `4→4`, `kemal` `6→9`, `hetzner-k3s` `19→25`, `lucky` `5→8`), Invidious `eval_driver.cr` rose from `583` to `941` named gaps (`UnionDowncastChecked` `447→702`, `ArrayIndexSignedChecked` `60→88`, `AddChecked` `13→39`, `SubChecked` `9→21`, `MulChecked` `6→22`, `IntCastChecked` `2→6`, `NotNilChecked` `46→54`, `SliceIndexChecked` `0→9`), even as `lean_errors` dropped `196→19`.
   - In v0.3, `917/941` gaps carry concrete counterexamples (`24` empty: `23` `UnionDowncastChecked`, `1` `SubChecked`), and `476` gaps sit inside `.ecr` views (`447` `UnionDowncastChecked`) plus unprovable calls like `active_threads += 1` and `rand(30) + 5` — so v0.2's `446` "discharged" count may actually have been inflated by suppressed/missed Lean errors, **but without re-running `efe5561` on the same repo, this `446 → 88` drop should be explicitly checked.**
3. **Remaining `lean_errors` (though cleanly separated from `gaps`):** `hetzner-k3s` full `78` (`util` `7`), `lucky` full `29`, `invidious` full `19`, `kemal` full `2`. All are `failed to synthesize Decidable (a✝ = b✝)` / `typeclass instance problem is stuck ... Repr ?m`, mostly unattributed (`vc_id: null` on sampled `kemal` and `invidious` errors).
4. **Still-missing `MT002` recall for `class_getter` mutable hashes:** `Lucky::MimeType.accept_header_formats` (verified SIGSEGV B15) and `Lucky::FormatRegistry.custom_formats` are still not caught by `sweep`, nor are `SabrConnectionPool#@in_use` or `StaticAssetsHandler::@@current_cache_size` in Invidious.
5. **Full-repo `mint` `sweep` scalability:** `sweep --manifest formal/verifier.toml` (warm cache) still hits `timeout 180s` (`EXIT=124`).
6. **Minor `repro_code` path bug:** In `/tmp/v03_delta/hk3s_repro_retry.cr`, `--out` outside the repo root emits `require "../home/antigravity/evals/vitobotta__hetzner-k3s/src/hetzner-k3s.cr"` (stray `../` prefix in front of an absolute path), though `--run` itself still succeeded (`CONFIRMED_RUNTIME`).
7. **Remaining `kemal` FP:** `Kemal::FileUpload#initialize` (`src/kemal/file_upload.cr:33:17`, `IO.copy(upload.body, file).to_u64`) is still reported as `IntCastChecked` (`A_external`).
8. **Deprecated `-Dpreview_mt` wording:** `MT001`/`MT002` messages still mention `-Dpreview_mt` on Crystal 1.22.3.
