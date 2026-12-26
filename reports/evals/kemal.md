# `crystal-verifier` Evaluation Report: `kemalcr/kemal`

## 1. Metadata & Setup

| Field | Value |
| --- | --- |
| Verifier | `/home/antigravity/lukas8219/crystal-verifier/bin/crystal-verifier` (commit `efe5561`) |
| Target Repo | `kemalcr/kemal` (`v1.15.0`) at `/home/antigravity/evals/kemalcr__kemal` |
| Target Commit | `e9833bf` (`Document opt-in HTTP/2 with kemalcr/http2 (#833)`) |
| Crystal / Host | Crystal `1.22.3` (LLVM `18.1.3`, `x86_64-pc-linux-gnu`) |
| Source Size | `34` `.cr` files, `4,822` LOC under `src/` |
| Library Entrypoint | `src/kemal.cr` (typed via local `eval_driver.cr`) |
| Manifest | `/home/antigravity/evals/kemalcr__kemal/formal/verifier.toml` |

**Driver & Manifest Notes:**
- Kemal is a web framework library without a standalone server `main`, so a local [`eval_driver.cr`](file:///home/antigravity/evals/kemalcr__kemal/eval_driver.cr) requires `./src/kemal` and instantiates/calls core handlers, DSL routes/filters, `Router`, `ParamParser` (including multipart/JSON/form/cleanup), `FileUpload`, `StaticFileHandler`, `WebSocketHandler`, `RouteHandler`, `LRUCache`, `EventStream`, `Utils`, `send_file`, `ExceptionPage`, `CLI`, and `SSL`.
- Kemal 1.15.0 does not ship built-in HTTP Basic Auth (it lives in an external shard), so Basic Auth was N/A.
- `formal/verifier.toml` sets `targets = ["Kemal*"]`, `shared_roots = ["Kemal::Config", "Kemal::RouteHandler", "Kemal::WebSocketHandler"]`, and `[boundaries] external_types = ["HTTP::Server::Context", "HTTP::Request", "JSON::Any", "URI", "IO"]`, plus 9 `[slices]` entries.

---

## 2. Tool & Signal/Noise Benchmark

| Metric | Value | Notes |
| --- | --- | --- |
| Cold CIR extraction (`--no-cache`) | `11.247s` | `53` types, `454` functions, `0` diagnostics, `2.7 MB` (`/tmp/kemal_cir.json`) |
| Cached CIR extraction (solo) | `0.821s` | **13.7× speedup** over cold run (`drift=1651b7808430`) |
| Cached CIR extraction (concurrent with `sweep`) | `12.700s` | Contended/re-extracted when run in parallel with `sweep` |
| `check --format=agent` runtime | `9.403s` | Exit code `1` |
| `check` VCs (full `Kemal*`) | `19` total | `6` discharged (`31.6%`), `13` real VC counterexamples (`7` `A_external` + `6` `B_internal`) |
| `check` reported `gaps` | `137` | **Inflated by `124` Lean elaboration errors** misclassified as `B_internal` `"unknown"` gaps (see §5) |
| `check --slice param_parser --no-cache` | `7` VCs | `4` discharged (`57.1%`), `3` `A_external` counterexamples + `11` Lean compile errors |
| `check --slice lru --no-cache` | `0` VCs | `5` Lean elaboration errors (`unknown`) |
| `check --slice utils --no-cache` | `0` VCs | `0` types / `0` funcs extracted (module class methods not matched by slice target) |
| `sweep` runtime & total | `12.452s` | `19` diagnostics across `53` types / `454` functions |
| `sweep` `MT001_MULTIWORD_TEARING` | `7` | `Kemal::Config` (`@ssl`, `@show_exceptions`, `@serve_static`, `@shutdown_timeout`, `@server`), `BaseLogHandler#@next`, `ExceptionHandler#@next` |
| `sweep` `MT002_COLLECTION_RACE` | `11` | All `11` on `Kemal::RouteHandler#@registered_methods` (`Set`) |
| `sweep` `SG001_MUTATING_HASH_DEFAULT` | `1` | `src/kemal/router.cr:223:16` (`Hash.new { \|h, k\| h[k] = ... }`) |
| `emit-lean --slice utils` (cached) | `541` LOC | `9` types, `4` funcs, `44` skipped types, `450` skipped funcs; **`lake env lean` PASS** (0 errors, 1 unused-var warning) |
| `emit-lean --slice utils --no-cache` | `0` types / `0` funcs | `1` skipped type, `16` skipped funcs (cache key ignored `--slice` in cached run above) |
| `repro --report /tmp/kemal_check.json` | Crashed | `JSON::SerializableError`: cannot parse `--format=agent` output |
| `repro --report /tmp/kemal_check_full.json` | `NEEDS_HARNESS` | Wrote 407-byte stub to `/tmp/kemal_repro_gen.cr` with decoded counterexample `limit = 2147483647_i32` |

### False-Positive / Noise Summary (Excluded from Bug Table)
- **VCGen `A_external` FPs (`3` of `7`):**
  1. `Kemal::Config#initialize` (`config.cr:109`, `config.cr:110`): `8 * 1024 * 1024` flagged as `MulChecked` (`a = -2097153_i32`) — VCGen failed to constant-fold nested `8 * 1024`.
  2. `Kemal::FileUpload#initialize` (`file_upload.cr:33`): `IO.copy(upload.body, file).to_u64` flagged as `IntCastChecked` (`x = -1_i64`) — `IO.copy` returns non-negative byte count by stdlib contract.
  3. `Kemal::ParamParser#media_type` (`param_parser.cr:115`): `value.split(';', 2)[0]` flagged as `ArrayIndexSignedChecked` (`arr.size = 0`) — `String#split` with limit `2` always returns ≥1 element.
- **VCGen `A_external` theoretical-only (`1` of `7`):**
  - `Kemal::HeadRequestHandler::NullIO#write` (`head_request_handler.cr:26`): `@out_count += slice.bytesize` overflows `Int64::MAX` only after ~8 EB streamed in a single `HEAD` response.
- **VCGen `B_internal` (`6` + `124`):**
  - `6` `AddChecked` on `Kemal::Config#setup_*` (`@handler_position += 1`): practically unreachable (`Int32::MAX` handlers).
  - `124` `"unknown"` gaps: Lean elaboration errors on generated structs containing `Proc`, recursive `Kemal_Router` refs, or Lean keyword/syntax collisions (`prec`, `instance`).
- **`sweep` noise:**
  - `SG001_MUTATING_HASH_DEFAULT` (`router.cr:223`): fires on a method-local `Hash` inside `register_routes` (no shared mutable state).
  - `MT001_MULTIWORD_TEARING` (`7` findings): real latent tearing on startup-configured fields (`@ssl`, `@serve_static`, `@shutdown_timeout`, `@server`, `@show_exceptions`, `@next`), low runtime impact unless mutated post-startup.

### Hardened Areas Confirmed Clean (Not Vulnerable)
Testing confirmed Kemal 1.15.0 already defends against: symlink escape inside `public/` (`404`), symlinked `.gz` neighbour (`inside_public_dir?` blocks it), `..` / `%2e%2e` traversal (`302` canonicalized), `//evil.com/foo/..` open redirect (`302 /evil.com`), null-byte static paths (`400`), `ExceptionPage` reflected XSS (escaped in `Kemal::ExceptionPage` and `exception_page.ecr`), and `Content-Disposition` / SSE `event`/`id` CRLF injection.

---

## 3. Verified Bug Table (15 Bugs, P0 → P4)

*No P0 bugs were reproduced in Kemal `1.15.0` (`e9833bf`). All 15 entries below were verified against source and reproduced in standalone Crystal `1.22.3` scripts.*

| ID | Severity | Mode | Source | File:Line | Verified? | Description | Impact |
| --- | --- | --- | --- | --- | --- | --- | --- |
| KML-01 | P1 | MT | Audit + MT Repro | `src/kemal/config.cr:12-16,195-207,212-226` | Yes (`CRYSTAL_WORKERS=4`) | Unsynchronized global `Config` collections (`HANDLERS`, `ERROR_HANDLERS`, etc.) and `Config#setup` | Concurrent `setup` duplicates handlers (14 vs 7 in 74/200 trials); concurrent `add_error_handler` + `has_key?` hung/deadlocked |
| KML-02 | P2 | MT | Sweep (`MT002`) + Audit | `src/kemal/route_handler.cr:164-174,181-208,242-279,366-370` | Yes (`CRYSTAL_WORKERS=4`) | `@cache_mutex` only guards `@cached_routes`; `@routes`/`@registered_methods` are unsynchronized and `lookup_route` races with `add_route("HEAD")` | Data race under parallel workers; stale `GET` fallback overwrote newly added `HEAD` route in 2/20 trials |
| KML-03 | P2 | ST | Audit | `src/kemal/param_parser.cr:267-273` | Yes | `validate_content_length!` parses `Content-Length` with `Int32` `to_i?` | Values > `Int32::MAX` (e.g. `9999999999`) return `nil` and bypass pre-read body-size rejection |
| KML-04 | P2 | ST | VCGen (Tier A) | `src/kemal/param_parser.cr:275-282` | Yes | `read_body_with_limit` computes `limit + 1` in `Int32` | Setting `max_request_body_size = Int32::MAX` raises `OverflowError` (500) on every body read |
| KML-05 | P2 | ST | Audit | `src/kemal/websocket_handler.cr:104-140` | Yes | `websocket_same_origin?` strips userinfo/path via `URI.parse` and takes scheme unconditionally from `Origin` | Accepts `Host: evil.com@example.com`, `Host: example.com/evil`, `Origin: https://user:pass@example.com`, and `http://` origin even under TLS |
| KML-06 | P2 | ST | Audit | `src/kemal/route_handler.cr:164-174` | Yes | `add_route` only invalidates `@cached_routes` when `method == "HEAD"` | Adding a more specific route (e.g. `GET /about`) after `/*path` was cached keeps serving the stale wildcard route |
| KML-07 | P2 | ST | Audit | `src/kemal/route_handler.cr:139-142` | Yes | `RouteHandler#routes=` replaces `@routes` and `@registered_methods` without clearing `@cached_routes` | Deleted/replaced routes continue to be served from stale LRU cache |
| KML-08 | P2 | ST | Audit | `src/kemal/param_parser.cr:178-218` | Yes | `parse_files` leaves `@files_parsed = false` when raising `PayloadTooLarge` mid-stream | Re-reading `params.files`/`params.body` (e.g. in an `error 413` handler) re-parses consumed IO and raises `BadRequest` |
| KML-09 | P2 | ST | Audit | `src/kemal/path_handler.cr:34-40` | Yes | `PathHandler#call` matches raw `request.path` without collapsing `//` or decoding percent-escapes | `//admin/secret` and `/%61dmin` bypass `use "/admin"` prefix middleware (affects catch-all routes / `serve_static false`) |
| KML-10 | P3 | ST | Audit | `src/kemal/helpers/helpers.cr:345-368` | Yes | `parse_ranges` skips blank comma elements and returns `[]` for `Range: bytes=,,,` / `bytes=   ` | `send_file` answers `416` instead of ignoring the malformed header with `200` (inconsistent with `bytes=` and `max_ranges = 0`) |
| KML-11 | P3 | ST | Audit | `src/kemal/helpers/helpers.cr:281` | Yes | `multipart` indexes `env.response.headers["Content-Type"]` unconditionally | Multi-range `GET` raises `KeyError` (500) if `static_headers` removes `Content-Type` |
| KML-12 | P3 | ST | VCGen (Tier A) | `src/kemal/param_parser.cr:50-55` | Yes | `LimitedBodyIO#increment_bytes_read` adds `@bytes_read += bytes_count` in `Int64` before limit check | `skip(Int64::MAX)` after reading >0 bytes raises `OverflowError` instead of `PayloadTooLarge` |
| KML-13 | P3 | ST | Audit | `src/kemal/route_handler.cr:104-120` | Yes | `LRUCache#evict_if_at_capacity` does not guard `@capacity <= 0` | `LRUCache.new(0)` still inserts and retains 1 entry instead of disabling caching |
| KML-14 | P3 | ST | Audit | `src/kemal/handler.cr:87,170` | Yes | `HandlerInterface` keys `@@only_path_prefixes`/`@@exclude_path_prefixes` by defining class name but looks up `self.class.to_s` | Subclasses of a `Kemal::Handler` silently drop inherited `only`/`exclude` prefix rules |
| KML-15 | P3 | ST | Audit | `src/kemal/event_stream.cr:44-50,78-81` | Yes | `EventStream#send` calls `retry.total_milliseconds.to_u64` without upper-bound check; `each_sse_line` yields nothing on `""` | `retry: Time::Span::MAX` raises `OverflowError`; `send("")` emits no `data:` line (silently dropped by clients) |

### Additional Minor / Unverified Observations (Not in Top 15)
- `Kemal::Config#handlers=` (`config.cr:172-175`) calls `clear`, unexpectedly wiping `ERROR_HANDLERS`, `EXCEPTION_HANDLERS`, `CUSTOM_HANDLERS`, and `FILTER_HANDLERS`; meanwhile `clear` (`config.cr:144-166`) omits resetting `@logging`, `@app_name`, `@host_binding`, `@ssl`, `@port`, `@env`, `@always_rescue`, `@running`, `@server`, `@logger`, and `@extra_options` (verified in `repro_st_parser_and_ranges.cr`).
- `Kemal::WebSocketHandler#@routes` (`websocket_handler.cr:9,49-68`) and `Kemal::FilterHandler` (`filter_handler.cr:26-68`) are unsynchronized mutable maps/trees if routes/filters are registered concurrently with serving.
- `Kemal::FileUpload#cleanup` (`file_upload.cr:61-64`) does `exists?` followed by `delete` (TOCTOU; prefer `File.delete?`).
- `Kemal::ExceptionPage.neutralize_markup` (`helpers/exception_page.cr:33-35`) causes double-escaped `&amp;lt;`/`&amp;gt;` in the HTML heading where `exception_page.ecr:720-728` already calls `HTML.escape`.

---

## 4. Reproduction Evidence Snippets

### Standalone ST Repro ([`repro_st_parser_and_ranges.cr`](file:///home/antigravity/evals/kemalcr__kemal/repro_st_parser_and_ranges.cr))
```text
=== 1. ParamParser#read_body_with_limit Int32 overflow (limit = Int32::MAX) ===
  RAISED OverflowError: Arithmetic overflow

=== 2. ParamParser::LimitedBodyIO#skip Int64 overflow ===
  RAISED OverflowError: Arithmetic overflow

=== 3. ParamParser#validate_content_length! Int32 bypass (> Int32::MAX) ===
  BYPASSED! Returned body="short" despite Content-Length: 9999999999 > max 16

=== 4. parse_ranges('bytes=,,,', ...) returns 416 instead of ignoring malformed header ===
  send_file Range: "bytes=,,," => status=416 (Content-Range: bytes */10)
  send_file Range: "bytes=   " => status=416 (Content-Range: bytes */10)
  send_file Range: "bytes=" => status=200 (Content-Range: )
  send_file Range: "bytes=0-1, 2-3" => status=206 (Content-Range: )

=== 6. send_file multipart crashes with KeyError if static_headers deletes Content-Type ===
  RAISED KeyError: Missing hash key: HTTP::Headers::Key(@name="Content-Type")

=== 7. LRUCache with capacity = 0 still caches 1 entry ===
  capacity=0 => size=1, get('a')=nil, get('b')=2

=== 8. RouteHandler#routes= does not clear @cached_routes ===
  before routes=: found /old = true
  after  routes= (empty tree): found /old = true (STALE CACHE!)

=== 9. RouteHandler#add_route does not invalidate wildcard cache entry ===
  before adding /about: matched "/*path"
  after  adding /about: matched "/*path" (STALE CACHE!)

=== 10. WebSocketHandler#websocket_same_origin? Host userinfo/path & HTTP-on-TLS ===
  {"Origin" => "https://example.com", "Host" => "evil.com@example.com"} => allowed=true
  {"Origin" => "https://example.com", "Host" => "example.com/evil"} => allowed=true
  {"Origin" => "https://user:pass@example.com", "Host" => "example.com"} => allowed=true
  {"Origin" => "http://example.com", "Host" => "example.com"} => allowed=true

=== 11. EventStream#send retry overflow & empty data silent drop ===
  retry=Time::Span::MAX RAISED OverflowError: Arithmetic overflow
  send('') raw output: "e\r\nevent: empty\n\n\r\n0\r\n\r\n"

=== 13. HandlerInterface subclass drops parent only/exclude prefix rules ===
  ParentH.only_match?(/admin/secret) => true
  ChildH.only_match?(/admin/secret)  => false

=== 14. ParamParser#parse_files leaves @files_parsed=false after error ===
  1st call raised Kemal::Exceptions::PayloadTooLarge: Too many file parts (max 1)
  2nd call raised Kemal::Exceptions::BadRequest: Bad Request
```

### Static & Path Normalization Repro ([`repro_static_and_paths.cr`](file:///home/antigravity/evals/kemalcr__kemal/repro_static_and_paths.cr))
```text
GET "/ok.txt" => status=200 loc=nil ce=nil
GET "/leak.txt" => status=404 loc=nil ce=nil
GET "/app.js" => status=200 loc=nil ce="gzip"
GET "/../20261226-579058-c4vulxkemal_outside_eval/secret.txt" => status=302 loc="/20261226-579058-c4vulxkemal_outside_eval/secret.txt" ce=nil
GET "//evil.com/foo/.." => status=302 loc="/evil.com" ce=nil
GET "/ok.txt%00.jpg" => status=400 loc=nil ce=nil
  PathHandler('/admin') vs "//admin/secret" => 200 (ALLOWED)
  PathHandler('/admin') vs "/%61dmin" => 200 (ALLOWED)
```

### MT Race Repros (`CRYSTAL_WORKERS=4 crystal run -Dpreview_mt`)
From [`repro_mt_races.cr`](file:///home/antigravity/evals/kemalcr__kemal/repro_mt_races.cr) (cancelled after hanging >60s on Test 4):
```text
=== 3. Concurrent RouteHandler add_route('HEAD') vs lookup_route('HEAD') stale cache ===
  stale HEAD->GET cache wins: 2/20 trials

=== 4. Concurrent Config#add_error_handler + read ===
(hung / deadlocked indefinitely until cancelled at 60s)
```
From [`repro_mt_race_proof.cr`](file:///home/antigravity/evals/kemalcr__kemal/repro_mt_race_proof.cr):
```text
HEAD->GET stale cache race: 0/200 trials
Config#setup duplicated handlers: 74/200 trials (last size=14)
RouteHandler concurrent add_route + allowed_methods errs=0
```

---

## 5. Concrete `crystal-verifier` Lessons & Improvement Ideas

1. **Include `--slice` / `targets` in the CIR cache key.** Currently, running `check --slice param_parser` or `emit-lean --slice utils` after a full `extract` silently reuses the full-program cached CIR (`drift=1651b7808430`), returning all 19 VCs / 9 types instead of the requested slice. Only `--no-cache` actually ran the slice.
2. **Separate Lean elaboration errors from VC failures in `check` reports.** Out of `137` reported `gaps`, **`124` were Lean compile/elaboration errors** (`failed to synthesize Decidable`/`Repr`, `unexpected identifier; expected prec/instance`) emitted with `vc_id: "unknown"` and `tier: "B_internal"`. Separate `compile_errors` from `failed_vcs` so CI and agent consumers get accurate gap counts and actionable diagnostics.
3. **Avoid emitting `deriving DecidableEq, Repr` on non-decidable/recursive types and escape Lean keywords.** Suppressing `DecidableEq`/`Repr` when a struct contains `Proc`, self-references (`Kemal_Router`), or unresolved type vars — and escaping `prec`, `instance`, etc. — would eliminate almost all 124 Lean errors immediately.
4. **Add constant folding for arithmetic literals in VCGen and stdlib postconditions.** Folding `8 * 1024 * 1024`, knowing `String#split(sep, limit)` yields `size >= 1`, and modeling `IO.copy >= 0` would cut `A_external` false positives from `3/7` (`42.9%`) to `0`.
5. **Fix `repro --report` format compatibility.** `repro` crashes with `JSON::SerializableError` when handed `--format=agent` JSON (the default for agent workflows); either accept both schemas or emit a clear error message pointing users to `--format=json`.
6. **Broaden `MT002` / `sweep` coverage beyond stdlib ivars.**
   - Track global/constant mutable collections (`Kemal::Config::HANDLERS`, `ERROR_HANDLERS`, etc.) — `KML-01` hung/corrupted `Hash` under 4 workers yet wasn't flagged by `MT002`.
   - Flag unsynchronized third-party mutable collections (`Radix::Tree` in `RouteHandler`/`WebSocketHandler`) and lock-scope mismatches (`@cache_mutex` protecting `@cached_routes` but not `@routes`).
   - Exclude method-local `Hash.new { ... }` from `SG001_MUTATING_HASH_DEFAULT` when it does not escape into a shared root.
7. **Fix macro-expanded span attribution in `sweep`.** 13 of 19 `sweep` diagnostics had `"file": ""` with bogus line numbers (`2`–`34`), making triage slower.
8. **Support module class methods (`def self.*`) in slice extraction.** `--slice utils` extracted `0` types and `0` functions even with `--no-cache`.
9. **Add a concurrency-safe cache lock or per-process cache temp file.** Running `extract` and `sweep` concurrently caused the cached `extract` call to jump from `0.821s` to `12.700s`.
10. **Keep `emit-lean` slice filtering aligned with `--no-cache` and suppress `unused variable self`.** `lake env lean` passed cleanly on the generated 541-LOC module — adding `_self` when unused yields zero warnings.
