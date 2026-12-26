# `crystal-verifier` v0.3.0 Evaluation Report: `owasp-noir/noir`

## Metadata & Setup

| Field | Value |
|---|---|
| Target Repository | `owasp-noir/noir` |
| Target Path | `/home/antigravity/evals/owasp-noir__noir` |
| Commit SHA | `d5b44e56` (`fix(parsers): improve route discovery and request schema inference (#4708)`) |
| Branch | `main` |
| `.cr` Files (`src/`) | 995 |
| LOC (`src/**/*.cr`) | 318,888 |
| Primary Entrypoint | `src/noir.cr` |
| Crystal Version | `Crystal 1.22.3 (2026-11-13)`, LLVM 18.1.3, `x86_64-pc-linux-gnu` |
| `crystal-verifier` Version | `0.3.0` (commit `4fb58ae`: `v0.3: slice-safe deep cache, Lean error separation, agent repro, MHP worklist, and coverage fixes`) |
| Environment Load | 4 vCPUs, 15 GiB RAM (12 GiB avail); shared VM load average `10.36–12.61` during runs |
| Local Manifests Created | `formal/verifier_eval.toml` (`src/noir.cr`, multi-line), `formal/verifier_driver.toml` (`eval_driver.cr`, multi-line), `formal/verifier_mini.toml` (`eval_mini.cr`, multi-line), `formal/verifier_mini_oneline.toml` (`eval_mini.cr`, single-line) |
| Local Drivers / Harnesses | `eval_driver.cr` (core utils/models/output/deliver/compare/policy), `eval_mini.cr` (14 utils/MT types), `eval_repro_noir.cr`, `eval_repro_mt.cr` |

### Full-Repo (`src/noir.cr`) & Manifest Scaling Notes

- **`src/noir.cr` exceeded `timeout 180s`:** Both cold `extract --manifest formal/verifier_eval.toml` (`real 3m0.263s / user 1m57.340s / sys 0m5.008s`, `EXIT=124`) and `check --slice utils` (`real 3m0.864s / user 1m17.392s / sys 0m4.750s`, `EXIT=124`) timed out under closed-world semantic analysis of 995 `.cr` files (compounded by shared VM CPU contention and the multi-line TOML bug below).
- **Multi-line TOML arrays silently drop targets/slices (`src/frontend/manifest.cr:84-96,117`):** `Manifest.parse_toml` parses line-by-line and passes `"["` to `parse_string_array`, silently yielding `targets = []` and `slices[name] = []`. `CirDumper#selected_type?` (`src/frontend/cir_dumper.cr:129`) then falls back to `user_defined_type?`, extracting **every** user type in the program regardless of `--slice`! Switching to single-line TOML arrays (`formal/verifier_mini_oneline.toml`) restored full slice isolation.
- **Large CIR cache scaling (`eval_driver.cr`):** Cold `extract` timed out at `180s` (`real 3m0.402s / user 1m20.191s`), yet `.formal-cache/a7464a7da1c14082.cir.json` completed cleanly as valid **183.5 MB** JSON (`final_depth=0`, `max_depth=83`), and the interrupted warm run wrote **417.7 MB** pretty JSON (`/tmp/noir_eval/driver_warm.cir.json`). Running `sweep` against that warm 183.5 MB cache still timed out at `180s` (`real 3m0.073s / user 2m17.022s / sys 0m1.288s`, `EXIT=124`).

---

## Verifier Metrics & Benchmark Table

> Note: VM CPU was shared (`loadavg 10.36–12.61` on 4 vCPUs), so both wall (`real`) and CPU (`user`) times are recorded. All `check` runs used `--format=agent`.

| Command / Manifest / Slice | Cold / Warm | Time (`real` / `user` / `sys`) | Types / Funcs | VCs (Total / Discharged / %) | Gaps (A / B / `unknown`) | `lean_errors` | Exit / Notes |
|---|---|---|---|---|---|---|---|
| `extract` (`verifier_eval.toml`, `src/noir.cr`) | Cold | `3m0.263s` / `1m57.340s` / `5.008s` | — | — | — | — | `EXIT=124` (`timeout 180s`) |
| `check --slice utils` (`verifier_eval.toml`, multi-line) | Cold | `3m0.864s` / `1m17.392s` / `4.750s` | — | — | — | — | `EXIT=124` (`timeout 180s`; multi-line TOML fell back to full repo) |
| `extract` (`verifier_driver.toml`, `eval_driver.cr`, multi-line) | Cold | `3m0.402s` / `1m20.191s` / `3.529s` | — | — | — | — | `EXIT=124` (cache `a7464a7da1c14082.cir.json`: **183.5 MB**, valid JSON, `max_depth=83`) |
| `sweep` (`verifier_driver.toml`, warm 183.5 MB cache) | Warm | `3m0.073s` / `2m17.022s` / `1.288s` | — | — | — | — | `EXIT=124` (`timeout 180s`) |
| `extract` (`verifier_mini.toml`, `eval_mini.cr`, multi-line) | Cold | `10.126s` / `5.814s` / `0.417s` | 36 / 321 | — | — | — | `EXIT=0`; `3.0 MB` pretty JSON (`max_depth=29`), `1.36 MB` cache, `0 diags`, `drift=166e265121fe` |
| `extract` (`verifier_mini.toml`, `eval_mini.cr`, multi-line) | **Warm** | **`1.016s` / `0.480s` / `0.042s`** | 36 / 321 | — | — | — | `EXIT=0`; **10.0× faster wall (12.1× CPU)** |
| `check --slice slice_utils` (`verifier_mini.toml`, multi-line) | Cold | — (truncated in log) | 36 / 321 | 71 / 30 (**42.3%**) | 41 (21 A / 20 B / **0** `unknown`) | **4** | `EXIT=1`; `gaps <= total_vcs` (`41 <= 71`); cache `952f58e9d0475557` |
| `check --slice slice_mt` (`verifier_mini.toml`, multi-line) | Cold | `35.755s` / `13.157s` / `1.369s` | 36 / 321 | 71 / 30 (**42.3%**) | 41 (21 A / 20 B / **0** `unknown`) | **4** | `EXIT=1`; separate cache `1a6a580411ee73a8`, identical results due to multi-line TOML bug |
| `sweep --slice slice_utils` (`verifier_mini.toml`, multi-line) | Warm | `1.240s` / `0.374s` / `0.070s` | 36 / 321 | — | — | — | `EXIT=0`; `MT002_COLLECTION_RACE: 3` (2 TP, 1 FP) |
| `sweep --slice slice_mt` (`verifier_mini.toml`, multi-line) | Warm | `1.333s` / `0.420s` / `0.030s` | 36 / 321 | — | — | — | `EXIT=0`; `MT002_COLLECTION_RACE: 3` (2 TP, 1 FP) |
| `sweep` (`verifier_mini.toml`, multi-line full) | Warm | `1.236s` / `0.435s` / `0.062s` | 36 / 321 | — | — | — | `EXIT=0`; `MT002_COLLECTION_RACE: 3` (2 TP, 1 FP) |
| `check --slice slice_utils` (`verifier_mini_oneline.toml`) | Cold | `13.626s` / `7.696s` / `0.794s` | 9 / 30 | 18 / 4 (**22.2%**) | 14 (13 A / 1 B / **0** `unknown`) | **0** | `EXIT=1`; **isolated** (`Tnetstring.*` only) |
| `check --slice slice_utils` (`verifier_mini_oneline.toml`) | **Warm** | **`6.131s` / `2.713s` / `0.437s`** | 9 / 30 | 18 / 4 (**22.2%**) | 14 (13 A / 1 B / **0** `unknown`) | **0** | `EXIT=1`; **2.2× faster wall (2.8× CPU)** |
| `check --slice slice_mt` (`verifier_mini_oneline.toml`) | Cold | `14.886s` / `7.330s` / `0.601s` | 9 / 66 | 2 / 1 (**50.0%**) | 1 (0 A / 1 B / **0** `unknown`) | **0** | `EXIT=1`; **isolated** (`Noir::ReadPool#initialize` only) |
| `check --slice slice_mt` (`verifier_mini_oneline.toml`) | **Warm** | **`3.611s` / `0.920s` / `0.297s`** | 9 / 66 | 2 / 1 (**50.0%**) | 1 (0 A / 1 B / **0** `unknown`) | **0** | `EXIT=1`; **4.1× faster wall (8.0× CPU)** |
| `sweep --slice slice_utils` (`verifier_mini_oneline.toml`) | Warm | < 2s | 9 / 30 | — | — | — | `EXIT=0`; `MT002_COLLECTION_RACE: 2` (**2/2 TP**, 0 FPs) |
| `sweep --slice slice_mt` (`verifier_mini_oneline.toml`) | Warm | < 2s | 9 / 66 | — | — | — | `EXIT=0`; `0 diagnostics {}` (0 FPs) |
| `emit-lean --slice pure_emit --namespace 'Noir::PureEval'` (multi-line) | Warm | < 2s | 7 emitted / 29 skipped | — | — | — | `EXIT=0`; sanitized to `namespace Noir.PureEval`; `lake env lean` **`EXIT=0` (`1.086s`)** |
| `emit-lean --slice pure_emit --namespace 'Noir::PureEval'` (single-line) | Warm | < 2s | 1 emitted / 4 skipped | — | — | — | `EXIT=0`; sanitized to `namespace Noir.PureEval`; `lake env lean` **`EXIT=0` (`0.930s`)** |
| `repro --report check_slice_utils.json --vc vc_Noir_FastSearch_byte_index_0_add_checked --run` | — | — | — | — | — | — | `EXIT=0`; parsed `agent` JSON cleanly; `NEEDS_HARNESS` (passed locals instead of params) |
| `repro --report check_oneline_mt.json --run` | — | — | — | — | — | — | `EXIT=0`; parsed `agent` JSON cleanly; `NEEDS_HARNESS` (needs receiver setup for `#initialize`) |
| `repro --report check_oneline_utils.json --vc vc_Tnetstring_parse_13_add_checked --run` | — | — | — | — | — | — | `EXIT=0`; parsed `agent` JSON cleanly; `NEEDS_HARNESS` (passed local `payload_end` as arg #1) |

---

## v0.3.0 Feature Verification Notes

1. **Deep JSON nesting (`max_nesting = 8192`):** **PASS.** Successfully serialized and loaded `183.5 MB` compact CIR (`max_depth=83`, `final_depth=0`) and `417.7 MB` pretty CIR (plus `3.0 MB` pretty / `1.36 MB` compact for `eval_mini.cr`, `max_depth=29`) with zero `JSON::Error`.
2. **Slice-safe cache keys (`CirCache.compute_key`):** **PASS (with manifest parser caveat).** Distinct `--slice` flags produced distinct cache files (`21b13324fb151c75`, `952f58e9d0475557`, `1a6a580411ee73a8`). With single-line TOML arrays (`verifier_mini_oneline.toml`), `slice_utils` (`18 VCs`, `Tnetstring.*`, `MT002: 2`) and `slice_mt` (`2 VCs`, `Noir::ReadPool#initialize`, `MT002: 0`) produced completely distinct, isolated outputs under warm cache. However, **multi-line TOML arrays silently parse as `[]`**, causing `CirDumper` to fall back to all user-defined types.
3. **Zero `"unknown"` gaps & `gaps <= total_vcs`:** **PASS.** All 4 `check --format=agent` runs had **`0` `"unknown"` gaps** and satisfied `gaps <= total_vcs` (`41 <= 71`, `14 <= 18`, `1 <= 2`). Lean synthesis/declaration errors are cleanly placed in `lean_errors` with `vc_id: null`.
4. **Remaining Lean lowering errors (4 on full `eval_mini.cr`):**
   - `failed to synthesize Decidable (a✝¹ = b✝¹)` (2×) and `typeclass instance problem is stuck ... Repr ?m.899` at line 14.
   - `'String' has already been declared` at line 78 (user-level or stdlib type name colliding with Lean's `String` in the generated module namespace).
5. **`repro` on `--format=agent` JSON:** **PASS (schema fixed).** All 3 `repro --run` invocations parsed `agent` reports cleanly without `JSON::SerializableError` (`EXIT=0`). All 3 returned `NEEDS_HARNESS` because counterexample bindings included local variables (`needle_size`, `needle__size`, `payload_end`) instead of parameter names, or required a receiver for `#initialize`.
6. **`emit-lean --namespace 'Noir::PureEval'`:** **PASS.** Sanitized `::` to `.` (`namespace Noir.PureEval ... end Noir.PureEval`), and both generated Lean files compiled under `lake env lean` with `EXIT=0` (`1.086s` and `0.930s`).
7. **`sweep` signal/noise:**
   - **True positives (2):** `MT002_COLLECTION_RACE` on `MediaFilter.parse_size` (`src/utils/media_filter.cr:114,136`) — confirmed by MT stress test crashing with `Duplicate large block deallocation`.
   - **False positives (1):** `MT002_COLLECTION_RACE` on `const:COMMENT_PREFIXES` (`src/passive_scan/false_positive.cr:305`) — read-only `Array#any?` on a constant array.
   - **False negatives (missed MT races):** `sweep --slice slice_mt` reported `0` diagnostics, missing `Noir::PathScope.with_pinned_cwd` (`@@pinned_cwd` scalar race, reproduced) and `Noir::WorkerThreads.context` / `walk_context` unsynchronized `@@context ||=`.
8. **VCGen signal/noise (`check_slice_utils.json` / `check_oneline_utils.json`):**
   - **Real bugs flagged:** `vc_Noir_FastSearch_byte_index_0_add_checked` (`src/ext/string_search.cr:53`, **NOIR-07**, confirmed `OverflowError` vs stdlib `nil`) and `vc_Noir_ReadPool_initialize_0_mul_checked` (`src/utils/read_pool.cr:45`, `Noir::ReadPool.new(-134217729)` raises `OverflowError`; listed under Additional Observations since CLI clamps `workers` to `1..4`).
   - **False positives:** e.g. `Tnetstring.parse` `vc_..._9/11/12` produced `colon = -1_i32` / `payload_start = -1_i32` (missing loop-invariant `colon >= pos >= 0`), `Tnetstring.decode` `depth + 1` missed the caller-side guard `depth > MAX_DEPTH` in `parse`, and `vc_Noir_SkippedFiles_record_0_add_checked` / `vc_Noir_TextFile_decode_1_add_checked` used `Int32::MAX` unreachable bounds.

---

## Bug Table (15 Verified Real Bugs, P0 → P4)

| ID | Severity | Mode | Source | File:Line | Verified? | Description (1 line) | Impact (1 line) |
|---|---|---|---|---|---|---|---|
| NOIR-01 | P1 | ST | Audit | `src/tagger/rule_tagger.cr:171-190` | Yes | `NoirTagRules.compile` / `compile_key` recurse with no depth or cycle guard on YAML aliases (`match: &m { not: *m }`). | Stack overflow crash (`SIGSEGV`, exit 11) when loading a malformed or untrusted `--tagger-rules` file. |
| NOIR-02 | P1 | ST | Audit | `src/utils/curl_command.cr:135-141` | Yes | `CurlCommand.append_headers_and_cookies` emits `-H '@/path...'` without neutralizing a leading `@` (unlike hardened `-F`/`--form-string`). | Running emitted `curl` commands against an untrusted repo triggers local file reads (`curl` `RC=26` / sends file headers verbatim). |
| NOIR-03 | P1 | MT | Audit | `src/utils/path_scope.cr:22,78-87` | Yes | `Noir::PathScope.with_pinned_cwd` stores `@@pinned_cwd` in an unsynchronized process-wide class variable across concurrent calls. | Data race under `Fiber::ExecutionContext::Parallel` corrupts relative path expansion (`26` clobbered reads in 50 iterations). |
| NOIR-04 | P1 | MT | Sweep + Audit | `src/utils/media_filter.cr:109,114,136` | Yes | `MediaFilter.parse_size` reads and writes `@@size_cache : Hash(String, Int32)` with no lock (`MT002_COLLECTION_RACE`; currently CLI calls it only at const init). | Calling `MediaFilter.parse_size` concurrently across threads corrupts GC/Hash state and aborts the process (`Duplicate large block deallocation`). |
| NOIR-05 | P1 | ST | Audit | `src/models/passive_scan.cr:162-165,202,209-238` | Yes | `PassiveScan::Matcher.newline_negative_lookaround?` inspects only `(?!...)` and misses an earlier `(?s)` dotall flag (`(?s)secret_key(?!.*placeholder)`). | Whole-file pre-gate rejects matching files and silently drops passive-scan secret findings (`line_match=true`, `detect=0`). |
| NOIR-06 | P1 | ST | Audit | `src/utils/redact.cr:18,49-56` | Yes | `Noir::Redact.url` stops `URL_IN_TEXT` at `,`, `'`, and `"`, truncating URLs mid-query before subsequent secret parameters. | Leaks credentials after a comma or quote (e.g. `?tags=a,b&api_key=MY_SECRET_123`) verbatim into `-d` debug logs. |
| NOIR-07 | P2 | ST | VCGen | `src/ext/string_search.cr:53,115` | Yes | `Noir::FastSearch.byte_index` (monkey-patching `String#byte_index`) computes `offset + needle_size > hay_size` in checked `Int32`. | `"abc".byte_index("a", Int32::MAX)` crashes with `OverflowError` instead of returning `nil` like Crystal stdlib. |
| NOIR-08 | P2 | ST | Audit | `src/utils/redact.cr:33,60-62` | Yes | `Noir::Redact.webhook` applies `URL_TAIL = /\A(...)[\/?#].+\z/i` without dotall, failing whenever a trailing newline is present. | Leaks full Slack/Discord webhook secret token paths verbatim when `export_webhook` ends in `\n`. |
| NOIR-09 | P2 | ST | Audit | `src/output_builder/postman.cr:119` | Yes | `OutputBuilderPostman` emits scanned `file` param values verbatim as `"src": "/etc/passwd"` instead of `CurlCommand::FILE_PLACEHOLDER`. | Untrusted scanned upload declarations embed arbitrary local file paths into exported Postman collections. |
| NOIR-10 | P2 | ST | Audit | `src/output_builder/postman.cr:273,280-282` | Yes | `OutputBuilderPostman#xml_raw_body` interpolates `param.name` and `param.value` into XML elements without escaping `<`, `>`, `&`. | Crafted XML parameter values inject arbitrary XML tags into exported Postman raw request bodies. |
| NOIR-11 | P2 | ST | Audit | `src/tagger/rule_tagger.cr:150,193,245` | Yes | `NoirTagRules.parse` calls `as_i?` on YAML `order`, `at_least.count`, and `param.min`; `Int64` values > `Int32::MAX` overflow inside `as_i?`. | Crashes with unhandled `OverflowError` (uncaught by `load_paths`) instead of raising `RuleError`. |
| NOIR-12 | P2 | ST | Audit | `src/analyzer/analyzers/specification/burp.cr:74` | Yes | `Analyzer::Specification::Burp#process_item` checks `--url` scope with substring `item_url.includes?(@url)` rather than origin/boundary matching. | Out-of-scope Burp entries (e.g. `https://evil.example/?next=https://api.example.com`) bypass `--url` filtering and enter the report. |
| NOIR-13 | P2 | ST | Audit | `src/models/output_builder.cr:97,264` | Yes | `OutputBuilder#strip_ansi` early-returns unless `'\e'` is present and `ANSI_ESCAPE` omits 8-bit C1 CSI/OSC introducers (`\u009b`, `\u009d`). | Raw 8-bit C1 terminal escape sequences survive into `-o` report files written by builders that rely on `strip_ansi`. |
| NOIR-14 | P2 | ST | Audit | `src/utils/spec_line_index.cr:31,114,144` | Yes | `Noir::SpecLineIndex` joins JSON/YAML key paths with `\u0000` (allowed in JSON keys) and breaks YAML root scanning on any non-scalar key. | Key `paths."a\u0000b"` overwrites `paths.a.b` line numbers; a non-scalar YAML key before `paths:` drops all line mappings (`nil`). |
| NOIR-15 | P2 | ST | Audit | `src/llm/http_transport.cr:135-138` | Yes | `LLM::HttpTransport.record_usage` calls unchecked `m[1].to_i64` outside `post_json_result`'s `rescue IO::Error` handler. | A provider/proxy returning a token count > `Int64::MAX` crashes the AI request path with unhandled `ArgumentError`. |

### Additional Verified Observations (outside top-15 table)

- `src/utils/utils.cr:17-18,27` — `get_relative_path("/app", "/app2/src/a.cr")` returns `"2/src/a.cr"` (sibling prefix leak), and `.sub("//", "/")` collapses only the first `"//"` (`"/app/a//b//c.cr"` -> `"a/b//c.cr"`).
- `src/models/output_builder.cr:398` — `OutputBuilder#bake_endpoint("/a#frag", [Param.new("q", "1", "query")])[:url]` returns `"/a#frag?q=1"` (query appended after fragment).
- `src/llm/general/client.cr:313` — `LLM::General.collect_stream("data: []\n\n")` raises `Exception: Expected Hash for #[]?(key : String), not Array(JSON::Any)`.
- `src/analyzer/analyzers/specification/mitmproxy.cr:176` — `Mitmproxy#build_url("http", "::1", 8080_i64)` returns `"http://::1:8080"` (missing IPv6 brackets).
- `src/llm/http_transport.cr:280` — `LLM::HttpTransport.no_proxy?("::1")` returns `false` when `NO_PROXY="[::1]:8080"`.
- `src/utils/media_filter.cr:127-134` — `MediaFilter.parse_size("99999999999G")` returns `0` on `Int64` overflow instead of saturating to `Int32::MAX`.
- `src/utils/call_fold.cr:86-90` — `Noir::CallFold.drop_trailing_commas("x[\"a, )\"]")` returns `"x[\"a)\"]"` (mutates string literal contents).
- `src/utils/read_pool.cr:45` — `Noir::ReadPool.new(-134217729)` raises `OverflowError: Arithmetic overflow` (`workers * 16`, flagged by `vc_Noir_ReadPool_initialize_0_mul_checked`; CLI clamps worker count to `1..4`).
- `src/deliver/status_code.cr:91` — `StatusCodeProbe#excluded_codes` raises `ArgumentError: Invalid Int32: "abc"` for library callers bypassing CLI validation in `src/cli/commands/scan.cr:368`.
- `src/utils/worker_threads.cr:33,46` — `@@context ||= ...` and `@@walk_context ||= ...` lack synchronization (latent thread-leak race at concurrent first use; not triggered in a single 8-fiber test).
- `src/utils/url_origin.cr:43` and `src/output_builder/postman.cr:48` — **verified NOT bugs on Crystal 1.22.3** (`URI#host` preserves IPv6 brackets `"[::1]"`, and `URI.parse` accepts `"/api/100%"` and `"/api/my route"`).

---

## Raw Repro Evidence Outputs (Crystal 1.22.3)

### 1. Core harness (`crystal run ./eval_repro_noir.cr`)

```text
[2a Redact.url comma in query] RETURNED: "https://example.com/api?tags=***,b&api_key=MY_SECRET_123"
[2b Redact.url single quote in query] RETURNED: "https://example.com/api?q=***'s&token=MY_SECRET_123"
[2c Redact.webhook trailing newline] RETURNED: "https://hooks.slack.com/services/T1/B1/SECRET_TOKEN\n"
[3a get_relative_path sibling] RETURNED: "2/src/a.cr"
[3b get_relative_path multi //] RETURNED: "a/b//c.cr"
[4a PassiveScan (?s) neg lookaround fn] RETURNED: {"newline_neg?" => false, "line_match" => true, "detect" => 0}
[5a bake_endpoint ? after #] RETURNED: "/a#frag?q=1"
[5b strip_ansi 8-bit C1 CSI] RETURNED: [111, 107, 194, 155, 51, 49, 109, 82, 69, 68, 194, 155, 48, 109]
[6 CurlCommand -H @file] RETURNED: "curl -i -g -X 'GET' 'http://127.0.0.1:9/' -H '@/tmp/noir_eval/hdr.txt: x'"
[7b SpecLineIndex.yaml non-scalar key] RETURNED: nil
[8 Burp --url substring bypass] RETURNED: [{"GET", "/steal"}]
[9 Mitmproxy build_url IPv6] RETURNED: "http://::1:8080"
[11a MediaFilter.parse_size 99999999999G] RETURNED: 0
[12b Postman IPv6 + file src + XML] -> "src": "/etc/passwd"
[13a HttpTransport.record_usage > Int64::MAX] RAISED ArgumentError: Invalid Int64: "99999999999999999999"
[13b HttpTransport.no_proxy? [::1]:8080] RETURNED: false
[14 collect_stream data: []] RAISED Exception: Expected Hash for #[]?(key : String), not Array(JSON::Any)
[15a NoirTagRules order Int64 > Int32::MAX] RAISED OverflowError: Arithmetic overflow
[15b NoirTagRules min Int64 > Int32::MAX] RAISED OverflowError: Arithmetic overflow
[17 CallFold.drop_trailing_commas] RETURNED: "x[\"a)\"]"
[19 StatusCodeProbe excluded_codes abc] RAISED ArgumentError: Invalid Int32: "abc"
[20 Postman xml raw body escaping] RETURNED: "<request><user>alice</user><note></note><admin>true</admin><note></note></request>"
```

### 2. Additional targeted repros (`curl`, MT, `NoirTagRules`, `FastSearch`, `SpecLineIndex`)

```text
# NOIR-01: NoirTagRules cyclic YAML alias (eval_repro_mt.cr)
*NoirTagRules::compile<YAML::Any, String>:Proc(Endpoint, Bool) +1750
*NoirTagRules::compile_key<String, YAML::Any, String>:Proc(Endpoint, Bool) +1359
... (5594+ frames) ...
EXIT=11

# NOIR-02: real curl local file read on -H '@/path...'
@/tmp/noir_eval/hdr.txt: x rc= 26 req= 'ERR:timed out'
@/tmp/noir_eval/hdr.txt rc= 0 req= 'GET / HTTP/1.1\r\nHost: 127.0.0.1:53841\r\nUser-Agent: curl/8.5.0\r\nAccept: */*\r\nX-Local-Marker: hello\r\n\r\n'
curl: Failed to open /tmp/noir_eval/hdr.txt;
curl: option -H: error encountered when reading a file
RC=26
curl: Failed to open /tmp/noir_eval/hdr.txt: x
curl: option -H: error encountered when reading a file
RC=26

# NOIR-03: PathScope.with_pinned_cwd MT race
[PathScope.with_pinned_cwd MT race] clobbered_reads=26

# NOIR-04: MediaFilter.parse_size MT stress (4 threads x 5000 keys)
Duplicate large block deallocation of 0x7fe107ed0000
Duplicate large block deallocation
Process terminated abnormally
EXIT_MF=1

# NOIR-07: Noir::FastSearch.byte_index vs Crystal stdlib
stdlib: nil
Unhandled exception: Arithmetic overflow (OverflowError)
  from src/ext/string_search.cr:53:56 in 'byte_index'
  from src/ext/string_search.cr:115:14 in 'byte_index'
EXIT_FS=1

# NOIR-11: NoirTagRules at_least.count > Int32::MAX
at_least count: OverflowError: Arithmetic overflow

# NOIR-14: SpecLineIndex.json NUL separator collision
[SpecLineIndex.json] line("paths", "a\0b")=1, line("paths", "a", "b")=1, entries={"paths" => 1, "paths\u0000a\u0000b" => 1, "paths\u0000a" => 1}
```

---

## Concrete `crystal-verifier` v0.4 Lessons

1. **Support multi-line TOML arrays in `Manifest.parse_toml` (`src/frontend/manifest.cr:84-96,117`).** Right now any valid multi-line `targets = [...]` or `[slices] foo = [...]` silently parses to `[]`, causing `CirDumper#selected_type?` to dump the entire repo. This breaks real-world manifests (including slice isolation) with zero error or warning! Fail loudly on unclosed `[` or use a real TOML parser.
2. **Avoid emitting `'String' has already been declared` and stuck `Decidable`/`Repr` instances in VCGen Lean output.** In `check_slice_utils.json` (multi-line 36-type run), `lean_errors` caught 4 Lean compiler errors (`Decidable (a = b)`, `Repr ?m.899`, and duplicate `String` declaration); prefix/qualify emitted type names (or avoid shadowing Lean prelude names) so VCGen never drops modules at compile time.
3. **Improve `sweep` scaling on >100 MB CIR files & filter read-only constants in `MT002`.**
   - `sweep` timed out at `180s` (`2m17s` user) even with a warm `183.5 MB` cache (`eval_driver.cr`).
   - `const:COMMENT_PREFIXES` (`Array#any?` on an immutable constant array) triggered a false positive `MT002_COLLECTION_RACE`; treating `Array#any?`/`includes?` on unmutated constants as read-only eliminates this noise class.
4. **Extend `MT002` / add `MT009` for unsynchronized mutable scalar/nullable class variables.** `sweep --slice slice_mt` missed both `Noir::PathScope`'s `@@pinned_cwd` race (`clobbered_reads=26`) and `Noir::WorkerThreads`'s `@@context ||=`.
5. **Map counterexample bindings to formal parameter names in `repro`.** All 3 `repro --run` calls on `agent` JSON succeeded in parsing (great v0.3 fix!), but passed local variables (`needle_size`, `needle__size`, `payload_end`) directly into function calls, turning real bugs like `Noir::FastSearch.byte_index` into `NEEDS_HARNESS`.
6. **Propagate loop-index invariants and caller-side bounds in VCGen.** Eliminates unreachable `colon = -1` / `payload_start = -1` counterexamples in `Tnetstring.parse` and `depth = Int32::MAX` in private `Tnetstring.decode` (guarded by `parse`).
7. **Support `module` containers in `emit-lean`.** On `pure_emit` (`ParserLimit`, `ControlChars`, `Tnetstring`), 3 of 4 target types were skipped with `unsupported type kind module` (leaving only `struct Tnetstring_ParseError`). Emitting Crystal modules as Lean namespaces (with `self.` defs) would dramatically expand `emit-lean` coverage on idiomatic Crystal codebases.
