# `crystal-verifier` Evaluation Report — `luckyframework/lucky`

## 1. Metadata & Setup

| Field | Value |
| --- | --- |
| Repository | `luckyframework/lucky` (~2.7k stars) |
| Local Clone | `/home/antigravity/evals/luckyframework__lucky` |
| Commit SHA | `8aa04dc` |
| `.cr` files (`src/`) | `125` |
| LOC (`src/`) | `9,876` |
| Library Entrypoint | `src/lucky.cr` |
| Eval Driver | `/home/antigravity/evals/luckyframework__lucky/eval_driver.cr` |
| Verifier Manifest | `/home/antigravity/evals/luckyframework__lucky/formal/verifier.toml` |
| `crystal-verifier` | `0.2.0` (commit `efe5561`) |
| Crystal / LLVM | `Crystal 1.22.3 (2026-11-13)`, `LLVM 18.1.3` (`x86_64-pc-linux-gnu`) |
| Lean | `leanprover/lean4:v4.16.0` |

### Driver & Manifest Notes
Because Lucky is a web framework library rather than a standalone binary, `eval_driver.cr` requires `./src/lucky`, defines minimal concrete subclasses (`EvalErrorAction`, `EvalBaseAction`, `EvalHomeAction`, `EvalPage`), and instantiates/calls core modules so Crystal's closed-world semantic pass types them: params & body parsers (`Params`, `JsonBodyParser`, `FormDataParser`, `RequestBodyReader`), cookies/session/flash (`CookieJar`, `Session`, `FlashStore`), crypto (`MessageEncryptor`, `MessageVerifier`), CSRF (`ProtectFromForgery`), paginator (`Paginator`, `Page`, `CurrentPage`, `Gap`, `SimpleNav`, `BootstrapNav`, `BulmaNav`, `BackendHelpers`), static/compression handlers, MIME & format registries (`MimeType`, `FormatRegistry`), router/redirect/subdomain/handlers (`Router`, `Redirectable`, `Subdomain`, `ForceSSLHandler`, `RemoteIpHandler`, `HttpMethodOverrideHandler`, `MaximumRequestSizeHandler`, `ErrorHandler`, `RouteHandler`, `RouteNotFoundHandler`, `LogHandler`, `RequestIdHandler`, `RateLimit`), responses/errors, HTML/tag/text/URL/time helpers, and secure headers.

`formal/verifier.toml` sets `targets = ["Lucky*"]`, `shared_roots` (Lucky globals/Habitat-configured modules), `[boundaries] external_types = ["HTTP::Server::Context", "HTTP::Request", "JSON::Any", "URI", "IO"]`, and 7 `[slices]` (`paginator`, `crypto_cookies`, `mime_format`, `handlers`, `params`, `redirect_csrf`, `core`).

---

## 2. Tool & Signal/Noise Benchmark Table

| Stage / Metric | Result | Time | Notes |
| --- | --- | --- | --- |
| CIR extract (cold, `--no-cache`) | `208` types, `2,254` funcs, `0` diags | `17.332s` real (`10.699s` user) | drift `625344c63d2d` |
| CIR extract (cached, sequential) | `208` types, `2,254` funcs, `0` diags | `4.219s` real (`1.319s` user) | **4.1× wall / 8.1× CPU speedup** |
| `check` (`Lucky*`, cached)* | `92` VCs, `5` discharged (`5.4%`), `321` gaps | `47.2s–48.6s` | `40` Tier A, `281` Tier B (`87` named + `234` `unknown` Lean errors) |
| `check --slice paginator --no-cache` | `19` VCs, `0` discharged (`0.0%`), `24` gaps | `67.7s` (concurrent) | `0` Tier A, `24` Tier B (`19` named + `5` `unknown`) |
| `check --slice mime_format --no-cache` | `9` VCs, `2` discharged (`22.2%`), `23` gaps | `56.3s` (concurrent) | `3` Tier A, `20` Tier B (`7` named + `16` `unknown`) |
| `check --slice crypto_cookies --no-cache` | `5` VCs, `0` discharged (`0.0%`), `22` gaps | `59.6s` (concurrent) | `5` Tier A, `17` Tier B (`5` named + `17` `unknown`) |
| `sweep` (`-o /tmp/lucky_sweep.json`) | `3` total diagnostics | `28.9s` (concurrent w/ extract) | `MT001`: `2`; `MT000`/`MT002`–`MT008`: `0`; `MG*`: `0`; `SG001`: `1` |
| `emit-lean` (`Lucky*`, stale cache)* | `65` types, `51` funcs (`143` / `2,203` skipped) | `1.8s–1.9s` | **`lake env lean` exit 0** (unused-var warnings only) |
| `emit-lean --slice paginator --no-cache` | `2` types, `1` func (`7` / `70` skipped) | ~`10s` | **`lake env lean` exit 0** (warnings only); `Paginator` skipped (`Int32 \| Int64` union field) |
| `emit-lean --slice mime_format --no-cache` | `6` types, `10` funcs (`4` / `49` skipped) | `51.2s` (concurrent) | **`lake env lean` exit 0** (0 warnings) |
| `repro` (`--format=agent` report) | **CRASH** (`JSON::SerializableError`) | — | Schema mismatch: `agent` emits array `counterexample`, `repro` expects `String?` |
| `repro` (`--format=json` report) | `NEEDS_HARNESS` spec stub (`exit 0`) | `~3s` | Tested on `vc_Lucky_MessageEncryptor_decrypt_1_slice_index_checked` (notes `IndexError`; actual Crystal error is `ArgumentError: Negative count`) |

\* **Important `--slice` cache-key bug in `crystal-verifier`:** `load_cir_cached` returned the cached `targets = ["Lucky*"]` CIR regardless of `--slice`, so cached `check --slice paginator`, `mime_format`, and `crypto_cookies` all produced identical output (`92` VCs, `5` discharged, `321` gaps, drift `625344c63d2d`). Passing `--no-cache` produced the true isolated slices above.

### False-Positive & Noise Summary (excluded from Bug Table)
- **Raw Lean elaboration errors (`unknown` VCs):** `234/321` (`72.9%`) of gaps in the un-sliced `Lucky*` run (and `5/24`, `16/23`, `17/22` in true slices) are `"vc_id": "unknown"` raw Lean errors (`failed to synthesize`, `typeclass instance problem is stuck`, `application type mismatch`), inflating reported gap counts well above `total_vcs`.
- **Habitat / Memoizable `.not_nil!` FPs:** In the un-sliced `Lucky*` run, **28 of 87** named VCs (`20` Tier A Habitat + `4` Tier A `__tuple_cached` + `6` Tier B Habitat + `1` Tier B `__tuple_cached` — actually `31/87` counting all Habitat/Memoizable `.not_nil!` checks) come from macro-generated `HabitatSettings` getters and `Lucky::Memoizable#__tuple_cached` (`not_nil!`).
- **Regex match `$1`/`$2` FPs:** `vc_Lucky_MimeType_MediaRange_parse_0/1_not_nil_checked` (`src/lucky/mime_type.cr:204-205`) are guarded by `if media =~ MEDIA_TYPE`, which the prover does not model.
- **`sweep` `MT001_MULTIWORD_TEARING` FPs (2/2):** Both findings target `LuckyRouter::CompiledParams#@first` and `@second` (`lib/lucky_router/src/lucky_router/compiled_params.cr:7-8`). `CompiledParams` is a request-local value `struct` created per match (`record` is `protected` and called only while unwinding a single match); escape analysis over-approximated it as shared because `Lucky::ROUTER` is a `shared_root`.
- **`sweep` `SG001_MUTATING_HASH_DEFAULT` (1):** `src/lucky/params.cr:581:26` in `Lucky::Params#many_nested_hash_params` uses `Hash.new { |h, k| h[k] ||= {} of String => String }`. It is a SubsetGate modeling restriction (not a runtime bug), as the block is only invoked on a write at line 588.
- **Boundary-taint dilution on isolated slices:** In `check --slice paginator --no-cache`, all `19` named VCs became `B_internal` (`0` Tier A) because `Paginator` was detached from `EvalHomeAction`/`Params`. In the full `Lucky*` run, `Paginator#offset` was correctly promoted to `A_external`.
- **Zero-recall MT blind spot:** `sweep` missed the verified `Lucky::MimeType.accept_header_formats` SIGSEGV data race (B15) and `Lucky::Router#list_routes` / `Lucky::FormatRegistry.custom_formats` unsynchronized shared state.

---

## 3. Bug Table (15 Verified Real Bugs, P0 → P4)

| ID | Severity | Mode | Source | File:Line | Verified? | Description | Impact |
| --- | --- | --- | --- | --- | --- | --- | --- |
| B01 | P1 | ST | Audit | `src/lucky/uploaded_file.cr:16-17` | Yes (Repro) | Unsanitized multipart `filename` passed directly to `File.tempfile(filename)` | Attacker upload containing `/` or `..` crashes action with `File::NotFoundError` (DoS) and probes temp-relative paths |
| B02 | P1 | ST | Audit | `src/lucky/redirectable.cr:118-125,187-193` | Yes (Repro) | `allowed_host?` checks only `hostname`, ignoring URI scheme; `URI.parse(referer)` unrescued | `Referer: javascript://example.com/%0aalert(1)` passes host check into `Location`; malformed port raises unhandled `URI::Error` (500) |
| B03 | P1 | ST | Audit | `src/lucky/page_helpers/url_helpers.cr:101-111` | Yes (Repro) | `previous_url` returns raw `Referer` header with no host/scheme check; `URI.parse` unrescued | XSS (`href="javascript:alert(1)"`) or open redirect (`https://evil.example/phish`) when rendered in links; malformed URI crashes |
| B04 | P1 | ST | Audit | `src/lucky/force_ssl_handler.cr:54-58` | Yes (Repro) | Redirect `Location` built from unvalidated `Host` header + `request.resource` | Open redirect (`https://evil.com/login` or missing `Host` + `//evil.com`); breaks `Host: example.com:8080` as `https://[example.com:8080]/ok` |
| B05 | P2 | ST | Audit | `src/lucky/page_helpers/html_text_helpers.cr:96` | Yes (Repro) | `highlight(text, phrases : Array, escape : Bool = false, &block)` defaults `escape` to `false` | Silent XSS trap; contradicts all 3 other `highlight` overloads (lines 73, 100, 105) which default `escape = true` |
| B06 | P2 | ST | Audit | `src/lucky/tags/base_tags.cr:248-250` | Yes (Repro) | `style(styles : String)` interpolates `<style>#{styles}</style>` with no escaping | `</style><script>alert(1)</script>` breaks out of `<style>` element for XSS (unlike `script` and all other tag helpers) |
| B07 | P2 | ST | Audit | `src/lucky/file_response.cr:93-118` | Yes (Repro) | `content_type_from_file` does strict `[extension]` lookup on hardcoded 19-entry map | Serving common extensions (`.pdf`, `.csv`, `.md`, `.zip`) crashes with unhandled `KeyError` |
| B08 | P2 | ST | Audit | `src/lucky/file_response.cr:85-91` | Yes (Repro) | `disposition` interpolates raw `filename` into `filename="#{filename}"` | Quote injection allows forged `Content-Disposition` parameters (`filename*="evil.exe"`); CR/LF crashes `HTTP::Headers` with `ArgumentError` |
| B09 | P2 | ST | VCGen + Repro | `src/lucky/support/message_encryptor.cr:48-49` | Yes (Repro) | `decrypt` slices `value[0, value.size - @block_size]` without checking `value.size >= 16` | Inputs shorter than 16 bytes crash with `ArgumentError: Negative count` |
| B10 | P2 | ST | VCGen + Audit | `src/lucky/paginator/paginator.cr:27-34,58-62` | Yes (Repro) | `total` divides by `per_page` without `> 0` guard; `offset`/`item_range` use `Int32` arithmetic | `per_page = 0` crashes `total` with `OverflowError` (`per_page < 0` gives negative total); large `page` overflows `Int32` |
| B11 | P2 | ST | Audit | `src/lucky/params.cr:416-438,553-567` | Yes (Repro) | Unchecked `.as_h` / `.as_a` casts in `nested_json_params`, `nested_array_json_params`, `many_nested_json_params` | Attacker JSON like `{"user":"str"}` or `{"items":{}}` crashes with `TypeCastError` (500) instead of `ParamParsingError` (400) |
| B12 | P2 | ST | Audit | `src/lucky/remote_ip_handler.cr:32` | Yes (Repro) | Missing `.strip` after `split(',').last?` on `X-Forwarded-For` | Standard multi-hop header `"1.2.3.4, 5.6.7.8"` fails `Socket::IPAddress.new(" 5.6.7.8", 0)` and silently drops client IP |
| B13 | P2 | ST | VCGen + Audit | `src/lucky/mime_type.cr:50-62` | Yes (Repro) | `deregister` calls `.delete({type, subtype})` (`Tuple`) on `Hash(MediaType, Format)`; missing `/` unchecked | `MimeType.deregister` is silently a complete no-op; both `register` and `deregister` raise `IndexError` on strings without `"/"` |
| B14 | P2 | ST | Audit | `src/lucky/params.cr:215-221` | Yes (Repro) | `get_all_files` does `get_all_files?(key) \|\| raise MissingParamError`, but `get_all_files?` returns non-nilable `Array` | Dead `raise` branch: `get_all_files("missing")` silently returns `[]` instead of raising `Lucky::MissingParamError` |
| B15 | P2 | MT | Audit | `src/lucky/mime_type.cr:5,50-57` | Yes (4-thread Repro) | Unsynchronized mutable global `class_getter accept_header_formats : Hash` | Concurrent `register` under `Fiber::ExecutionContext::Parallel` causes heap corruption / **SIGSEGV** (`exit=11`); control run with `Mutex` passes |

*Severity breakdown:* **0 P0**, **4 P1**, **11 P2** (14 ST, 1 MT).

*Additional verified P3–P4 backlog (excluded from top-15 table to respect the 15-bug cap):* `Lucky::NumberToCurrency#number_to_currency` (`src/lucky/page_helpers/number_to_currency.cr:26`, `precision: 0` → `IndexError`), `Lucky::TextHelpers::Cycle#step_index` (`src/lucky/page_helpers/cycle.cr:42`, empty array → `DivisionByZeroError`), `Lucky::TextHelpers#truncate_text` (`src/lucky/page_helpers/text_helpers.cr:20-28`, `length < omission.size` → `ArgumentError: Negative count`), `Lucky::TextHelpers#word_wrap` (`src/lucky/page_helpers/text_helpers.cr:99`, `line_width: 0` → `ArgumentError`), `Lucky::MimeType::AcceptList#find_match` (`src/lucky/mime_type.cr:145-150`, `q=0` still matches `:html`), `Lucky::Router#list_routes` (`src/lucky/router.cr:13-15`, reads `@matcher` without `@lock`), `Lucky::FormatRegistry.custom_formats` (`src/lucky/format_registry.cr:4`, unsynchronized global `Hash`), `Lucky::ServerSettings.settings` (`src/lucky/server_settings.cr:29-37`, unsynchronized lazy init), `Lucky::BaseHTTPClient#headers` (`src/lucky/base_http_client.cr:70`, `gsub("-", "_")` inverted vs docs), `Lucky::ForceSSLHandler#ensure_time_span` (`src/lucky/force_ssl_handler.cr:79`, `Int32` overflow on large `Time::MonthSpan`).

---

## 4. Repro Evidence Snippets (Crystal 1.22.3)

All repro scripts live locally under `/home/antigravity/evals/luckyframework__lucky/` (`repro_security_handlers.cr`, `repro_core_bugs.cr`, `repro_mt_race.cr`).

### `crystal run repro_security_handlers.cr` (B01–B08, B12)
```text
=== B01: UploadedFile#initialize unsanitized filename ===
  filename="../../tmp/lucky_eval_traversal" -> File::NotFoundError: Error creating temporary file: '/tmp/bnvjbvh1../../tmp/lucky_eval_traversal': No such file or directory
  filename="subdir/evil.txt" -> File::NotFoundError: Error creating temporary file: '/tmp/av27yjh2subdir/evil.txt': No such file or directory
  filename="/../lucky_eval_created" -> File::NotFoundError: Error creating temporary file: '/tmp/imghw6ja/../lucky_eval_created': No such file or directory

=== B02: Redirectable#redirect_back scheme-blind + URI::Error ===
  js Location="javascript://example.com/%0aalert(1)"

=== B03: UrlHelpers#previous_url unvalidated Referer + URI::Error ===
  previous_url(js)="javascript:alert(1)"
  previous_url(ext)="https://evil.example/phish"

=== B04: ForceSSLHandler unvalidated Host + resource ===
  Host="evil.com" resource="/login" -> Location="https://evil.com/login"
  Host="" resource="//evil.com/phish" -> Location="https://evil.com/phish"
  Host="example.com:8080" resource="/ok" -> Location="https://[example.com:8080]/ok"

=== B05: HTMLTextHelpers#highlight escape=false default ===
  array+block default: <script>alert(1)</script> <mark>world</mark>
  single+block default: &lt;script&gt;alert(1)&lt;/script&gt; <mark>world</mark>

=== B06: BaseTags#style unescaped XSS ===
  style(): <style>body{} </style><script>alert(1)</script></style>

=== B07: FileResponse#content_type_from_file KeyError ===
  ext=.pdf -> KeyError: Missing hash key: ".pdf"
  ext=.csv -> KeyError: Missing hash key: ".csv"
  ext=.md -> KeyError: Missing hash key: ".md"
  ext=.zip -> KeyError: Missing hash key: ".zip"

=== B08: FileResponse#disposition header injection ===
  disposition="attachment; filename=\"a.txt\"\r\nX-Injected: 1\""

=== B12: RemoteIpHandler missing .strip ===
  XFF='1.2.3.4, 5.6.7.8' -> remote_ip="10.0.0.1" remote_address=Socket::IPAddress(10.0.0.1:12345)
```

### Malformed `Referer` `URI::Error` & `HTTP::Headers` behavior (B02, B03, B08)
```text
redirect_back bad URI -> URI::Error: Invalid URI: bad port at character 13
FileResponse#disposition CRLF -> ArgumentError: Header content contains invalid character '\r'
FileResponse#disposition quote -> attachment; filename="a.txt"; filename*="evil.exe"
```

### `crystal run repro_core_bugs.cr` (B09–B11, B13, B14 + extra P3 checks)
```text
=== B09: MessageEncryptor#decrypt short payload IndexError ===
  len=0 -> ArgumentError: Negative count: -16
  len=1 -> ArgumentError: Negative count: -15
  len=15 -> ArgumentError: Negative count: -1

=== B10: Paginator#total div-by-zero / #offset & #item_range overflow ===
  total(per_page=0, count=10) -> OverflowError: Arithmetic overflow
  total(per_page=0, count=0) -> OverflowError: Arithmetic overflow
  total(per_page=-5, count=10) -> -2
  offset(page=200_000_000, per_page=25) -> OverflowError: Arithmetic overflow
  item_range(page=200_000_000, per_page=25) -> OverflowError: Arithmetic overflow

=== B11: Params nested/many_nested JSON TypeCastError ===
  nested('user') -> TypeCastError: Cast from String to Hash(K, V) failed, at /usr/share/crystal/src/json/any.cr:272:5
  nested_arrays('user') -> TypeCastError: Cast from String to Hash(K, V) failed, at /usr/share/crystal/src/json/any.cr:272:5
  many_nested('items') -> TypeCastError: Cast from Hash(String, JSON::Any) to Array(T) failed, at /usr/share/crystal/src/json/any.cr:260:5

=== B13: MimeType.deregister no-op & register/deregister IndexError ===
  before deregister: true
  after deregister:  true
  register('invalid') -> IndexError: Index out of bounds
  deregister('invalid') -> IndexError: Index out of bounds

=== B14: Params#get_all_files never raises MissingParamError ===
  get_all_files('missing') -> []

=== Extra P3 checks (excluded from top-15 table) ===
  number_to_currency(precision:0) -> IndexError: Index out of bounds
  Cycle([]).current_value -> DivisionByZeroError: Division by 0
  truncate_text(length:2, omission:'...') -> ArgumentError: Negative count: -1
  word_wrap(line_width:0) -> ArgumentError: numbers out of order in {} quantifier at 6
  AcceptList('text/html;q=0') -> :html
```

### 4-thread MT race repro (`repro_mt_race.cr`, `Fiber::ExecutionContext::Parallel.new("mt", 4)`)
Without `Mutex` (actual `Lucky::MimeType.register`):
```text
Invalid memory access (signal 11) at address 0x1b00000001
[0x555d01c9b070] GC_generic_malloc_many +640 ...
[0x555d01ca86d1] GC_malloc_kind +289 ...
[0x555d01baabdd] *String::Builder#initialize<Int32>:Bool +157 ...
exit=11
```
Control run with `Mutex.synchronize` around `Lucky::MimeType.register`:
```text
WITH MUTEX: expected=20016 actual=20016 lost=0
exit=0
```

---

## 5. Concrete `crystal-verifier` Lessons & Improvement Ideas

1. **Fix `--slice` cache-key collision in `load_cir_cached`:** Include the slice name / `manifest.targets` hash in the `.formal-cache/` key. Right now, running `extract` or `check` on `Lucky*` silently poisons every subsequent `--slice <name>` invocation in `check` and `emit-lean` until `--no-cache` is passed.
2. **Unify `check --format=agent` and `repro --report` JSON schemas:** `repro` crashed with `JSON::SerializableError` on `--format=agent` output because `counterexample` is emitted as an array of `{name, type, crystal, label}` objects rather than `String?`. Also fix the `bv_decide` counterexample parser so multi-line `"The prover found a potentially spurious counterexample..."` messages aren't stuffed into `counterexample[0].name` with bogus `type: "Int1"`.
3. **Separate Lean elaboration failures from VC failures:** In the `Lucky*` run, `234` of `321` reported gaps were `"vc_id": "unknown"` (`failed to synthesize`, `typeclass instance problem is stuck`). Report these in a separate `elaboration_errors` bucket so `gaps <= total_vcs` and signal/noise metrics stay meaningful.
4. **Recognize Habitat & Memoizable `.not_nil!` idioms:** Nearly a third of named VCs (`28/87`) in `Lucky*` came from macro-generated `HabitatSettings` getters and `Lucky::Memoizable#__tuple_cached`. A built-in annotation/pattern rule (or treating Habitat config getters as trusted startup invariants unless explicitly checked) would dramatically raise Tier A precision — in `crypto_cookies`, removing the single Habitat FP leaves **4/4 (100%) real bugs** (`MessageEncryptor#decrypt`).
5. **Audit `class_getter` / `class_property` mutable `Hash`/`Array` globals in `sweep`:** `sweep` missed the verified `Lucky::MimeType.accept_header_formats` SIGSEGV race (and `Lucky::FormatRegistry.custom_formats`, `Lucky::Router#list_routes` missing `@lock`). Flagging unsynchronized reads/writes to mutable container `class_getter`s reachable from `shared_roots` would catch real Crystal 1.22 `Parallel` crashes.
6. **Refine escape analysis for request-local value structs:** Both `MT001_MULTIWORD_TEARING` hits on `LuckyRouter::CompiledParams` were false positives caused by propagating `shared_root` taint from `Lucky::ROUTER` onto freshly returned value structs.
7. **Support `Int32 | Int64` numeric unions in `LeanEmitter`:** `emit-lean --slice paginator --no-cache` skipped the entire `Lucky::Paginator` class (and all 3 nav components depending on it) solely because `@item_count : Int32 | Int64`. Lowering small integer unions to a tagged inductive (or widening to `Int64`) unlocks pure-logic verification of Lucky's paginator.
8. **Match exact Crystal exception class in `repro` comments:** For `Slice#[]` with a negative count, Crystal 1.22.3 raises `ArgumentError` (not `IndexError`, as the `repro` stub comment claimed).
9. **Add targeted web-security taint rules (bonus opportunity):** Four of the highest-severity bugs found (B01–B04: `File.tempfile(filename)`, scheme-blind `allowed_host?`, unvalidated `previous_url`, `ForceSSLHandler` `Host` redirect) plus two XSS bugs (B05–B06) sit outside arithmetic/bounds VCGen and would be high-value rules for a web-framework profile.
10. **Flag impossible `|| raise` and mismatched `Hash#delete` key types:** Static checks for `non_nilable_expr || raise` (B14) and `Hash(K, V)#delete(arg)` where `arg` is incompatible with `K` (B13) are tiny, zero-FP wins that caught real Lucky bugs directly.
