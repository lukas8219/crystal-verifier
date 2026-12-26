# `crystal-verifier` Evaluation Report: `amberframework/amber`

## 1. Metadata & Setup

| Field | Value |
| --- | --- |
| Verifier | `/home/antigravity/lukas8219/crystal-verifier/bin/crystal-verifier` (`0.3.0`, commit `4fb58ae`) |
| Target Repo | `amberframework/amber` (`2.0.0-beta.26` per `shard.yml`) at `/home/antigravity/evals/amberframework__amber` |
| Target Branch / Commit | `v2-dev` @ `76e6f40` (`76e6f40afbaff5a6ae49ddf3faacb19e66d39a95`, `Merge pull request #2443 from amberframework/fix/2440-cors-lists`) |
| Crystal / Host | Crystal `1.22.3` (`2026-11-13`, LLVM `18.1.3`, `x86_64-pc-linux-gnu`) |
| Source Size | `395` `.cr` files, `63,419` LOC under `src/` |
| Library Entrypoint | `src/amber.cr` (no eval driver needed) |
| Manifest | `/home/antigravity/evals/amberframework__amber/formal/verifier_eval.toml` |

**Driver & Manifest Notes:**
- `src/amber.cr` already serves as a single root entrypoint requiring the full Amber v2 surface (including `./amber/http2` and its client modules; only `src/amber/testing.cr` is separate), so no synthetic eval driver `.cr` was required.
- [`formal/verifier_eval.toml`](file:///home/antigravity/evals/amberframework__amber/formal/verifier_eval.toml) sets `name = "amber_eval"`, `entrypoint = "src/amber.cr"`, `targets = ["Amber*"]`, 7 `shared_roots` (`Amber::Server`, `Amber::Server::ConnectionLimit`, `Amber::Server::RequestSlotPool`, `Amber::Jobs::MemoryQueueAdapter`, `Amber::WebSockets::SubscriptionManager`, `Amber::WebSockets::Presence`, `Amber::HTTP2::BufferPool`), `[boundaries] external_types = ["HTTP::Server::Context", "HTTP::Request", "HTTP::Response", "HTTP::Headers", "JSON::Any", "URI", "IO", "Socket::Address", "Socket::IPAddress"]`, and 20 `[slices]` entries (`trusted_proxy`, `message_verifier`, `message_encryptor`, `control_chars`, `accept_header`, `param_budget`, `bounded_io`, `utf8_check`, `cookie_parser`, `cors`, `csrf`, `static_pipe`, `ws_origin`, `ws_subs`, `http2_buf`, `cbor`, `cose`, `jobs_mem`, `mailer_qp`, `server_limits`).
- All local manifests and repro scripts were kept uncommitted inside `/home/antigravity/evals/amberframework__amber`; no commits, pushes, issues, or PRs were made.

---

## 2. Tool & Signal/Noise Benchmark

| Metric | Value | Notes |
| --- | --- | --- |
| Cold CIR extraction (`rm -rf .formal-cache`) | `26.847s` | `660` types, `6,198` functions, `0` diagnostics, `drift=8014519eae3f`, `43M` (`/tmp/amber_cir.json`) |
| Warm CIR extraction | `10.315s` | **2.6× speedup** (`660` types, `6,198` functions, `0` diagnostics, `drift=8014519eae3f`, `43M`); JSON serialization of 43 MB is a significant floor |
| Full `check --format=agent` (`Amber*`) | `73.203s` | Exit code `1`; `total_vcs=257`, `discharged=56` (`21.8%`), `gaps=201` (`168` `A_external`, `33` `B_internal`), `lean_errors=116`, `unknown=0`, `gaps <= total_vcs` (`True`) |
| Full `sweep` | `13.927s` | `80` diagnostics across `660` types / `6,198` functions: `MT001_MULTIWORD_TEARING = 15`, `MT002_COLLECTION_RACE = 65`; **`0` empty `span.file` entries** |
| `repro --report /tmp/amber_check_bounded_io.json --entrypoint src/amber.cr --run` | PASS | Parsed `--format=agent` JSON cleanly (v0.2 crash fixed); wrote 5 `NEEDS_HARNESS` stubs to `/tmp/amber_repro_test.cr` with decoded counterexamples (`@bytes_read = 18446744073709551615_u64`, `count = 4294967295_u32`, etc.) |
| `emit-lean --namespace Foo::Bar` | PASS | Sanitized `Foo::Bar` → `namespace Foo.Bar` ... `end Foo.Bar` on all 7 tested slices |
| `lake env lean` on emitted slices | PASS (`rc=0`) | 0 errors, 0 warnings on `utf8_check` (`26` LOC), `http2_buf` (`52` LOC), and `mailer_qp` (`34` LOC) |

### Slice Isolation & `check --format=agent` Breakdown (Warm Cache)

All 18 checked slices plus the full `Amber*` run satisfied `gaps <= total_vcs` and reported **`0` `"unknown"` gaps** (`lean_errors` cleanly separated from `gaps`):

| Target / Slice | `rc` | Elapsed | `total_vcs` | `discharged` | `gaps` | `tier_a` (`A_external`) | `tier_b` (`B_internal`) | `lean_errors` | `unknown` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `bounded_io` | `1` | `23.488s` | `8` | `3` | `5` | `3` | `2` | `0` | `0` |
| `trusted_proxy` | `1` | `25.799s` | `17` | `3` | `14` | `12` | `2` | `0` | `0` |
| `cbor` | `1` | `24.351s` | `8` | `2` | `6` | `6` | `0` | `0` | `0` |
| `cose` | `1` | `36.028s` | `2` | `0` | `2` | `2` | `0` | `0` | `0` |
| `accept_header` | `1` | `45.024s` | `15` | `4` | `11` | `11` | `0` | `0` | `0` |
| `http2_buf` | `1` | `4.736s` | `5` | `0` | `5` | `3` | `2` | `0` | `0` |
| `server_limits` | `1` | `23.718s` | `2` | `0` | `2` | `0` | `2` | `0` | `0` |
| `csrf` | `1` | `28.988s` | `1` | `0` | `1` | `1` | `0` | `0` | `0` |
| `utf8_check` | `1` | `2.612s` | `1` | `0` | `1` | `1` | `0` | `0` | `0` |
| `param_budget` | `0` | `3.179s` | `0` | `0` | `0` | `0` | `0` | `0` | `0` |
| `mailer_qp` | `0` | `3.472s` | `0` | `0` | `0` | `0` | `0` | `0` | `0` |
| `ws_origin` | `0` | `2.314s` | `0` | `0` | `0` | `0` | `0` | `0` | `0` |
| `control_chars` | `0` | `1.994s` | `0` | `0` | `0` | `0` | `0` | `0` | `0` |
| `cookie_parser` | `0` | `22.185s` | `0` | `0` | `0` | `0` | `0` | `0` | `0` |
| `cors` | `0` | `31.913s` | `0` | `0` | `0` | `0` | `0` | `0` | `0` |
| `static_pipe` | `0` | `50.700s` | `0` | `0` | `0` | `0` | `0` | `0` | `0` |
| `jobs_mem` | `0` | `21.037s` | `0` | `0` | `0` | `0` | `0` | `0` | `0` |
| `message_verifier` | `0` | `28.436s` | `0` | `0` | `0` | `0` | `0` | `0` | `0` |
| **Full `Amber*`** | `1` | `73.203s` | `257` | `56` | `201` | `168` | `33` | `116` | `0` |

### `v0.3.0` Feature Verification Notes
- **Slice-safe deep cache (PASS):** Running `check --slice bounded_io`, `trusted_proxy`, and `cbor` sequentially on a warm cache returned distinct VC sets and counts (`8`, `17`, `8`). Slices previously extracted by `emit-lean` (`param_budget`, `mailer_qp`, `http2_buf`, `ws_origin`, `utf8_check`, `control_chars`) finished in `1.994s–4.736s` vs `21.037s–50.700s` for uncached slices.
- **Lean error separation (PASS):** On full `Amber*`, `116` Lean elaboration/syntax errors were emitted in `lean_errors[]` with `vc_id: null` instead of inflating `gaps`. Error breakdown (all in 1 generated `.lean` file): `74` `failed to synthesize` (`Decidable ...`), `40` `typeclass instance problem is stuck, it is often due to metavariables`, `1` `unexpected identifier; expected prec`, and `1` `unexpected identifier; expected 'instance'`. All 18 targeted slices had `lean_errors = 0`.
- **Full `check` gap distribution (`201` gaps):** By op: `AddChecked` (`48`), `UnionDowncastChecked` (`39`), `SliceIndexChecked` (`38`), `NotNilChecked` (`30`), `SubChecked` (`22`), `ArrayIndexSignedChecked` (`10`), `IntCastChecked` (`7`), `MulChecked` (`7`). Top files: `src/amber/support/field_list.cr` (`23`), `src/amber/http2/serve_connection.cr` (`14`), `src/amber/support/trusted_proxy_network.cr` (`14`), `src/amber/markdown/renderers/html_renderer.cr` (`11`), `src/amber/support/accept_header.cr` (`11`), `src/amber/http2/request_body.cr` (`10`). Priority hints: `168` `P1-P2` (`A_external`), `33` `P3-P4` (`B_internal`).
- **`emit-lean --namespace Foo::Bar` summary:**
  - `trusted_proxy`: `23` LOC, `0` types, `0` funcs, `2` skipped types, `12` skipped funcs (`StaticArray(UInt8, 16)`, `alias`, `initialize`/`allocate`, unsupported owner/return types).
  - `utf8_check`: `26` LOC, `1` type, `2` funcs, `0` skipped types, `5` skipped funcs (`drift=4d69a252fa0d`) — `lake env lean` PASS (`rc=0`).
  - `http2_buf`: `52` LOC, `1` type, `0` funcs, `4` skipped types, `34` skipped funcs (`drift=5c753642694b`) — `lake env lean` PASS (`rc=0`).
  - `mailer_qp`: `34` LOC, `0` types, `1` func, `2` skipped types, `14` skipped funcs (`drift=a61d6bcec853`) — `lake env lean` PASS (`rc=0`).
  - `control_chars`: `14` LOC, `0` types, `0` funcs, `1` skipped type, `4` skipped funcs (`drift=c475e1e12335`).
  - `param_budget`: `35` LOC, `0` types, `0` funcs, `1` skipped type, `25` skipped funcs (`drift=8e5ca249bbbe`).
  - `ws_origin`: `16` LOC, `0` types, `0` funcs, `1` skipped type, `6` skipped funcs (`drift=647ed59c2ba9`).
- **`sweep` span attribution (PASS):** All `80` diagnostics included full absolute `span.file` paths and line/column numbers (`0` empty spans, fixing the v0.2 Kemal issue).

### False-Positive / Noise Summary (Excluded from Bug Table)
- **VCGen FPs observed across slices:**
  - Widening casts flagged as unsafe: `exception.as(Exception?)` (`bounded_io.cr:54`), `segment_limit.to_u64` (`UInt32 → UInt64`, `bounded_io.cr:115`), `nil.as(Bytes?)` (`cose.cr:235`, `cose.cr:236` — all `2/2` `cose` gaps).
  - Missing class/field & branch invariants: `ByteWriter`/`ByteReader` `@position` (`cbor.cr:67,69,94,96,102`), `TrustedProxyNetwork` (`14` gaps: `StaticArray(UInt8, 16)` treated as `size >= 0`, `is_ipv4` not correlated with `maximum_length = 32`), `AcceptHeader.quality_thousandths` (`11` `A_external` gaps on bounded digit loop, `accept_header.cr:222-239`), `CSRF` (`csrf.cr:85` `context.session[CSRF_KEY].as(String)` despite `unless ...is_a? String` guard), `UTF8Check` (`utf8_check.cr:46` `@bytes_to_come - 1` despite `@bytes_to_come == 0` guard).
  - `http2_buf` (`5` gaps): `BufferPool::IdleBuffers` (`hint - 1`, `index + 1`) and `ReadBuffer#record_read` (`@small_reads_in_a_row += 1`).
  - Macro span misattribution: `server_limits` reported `2` `B_internal` `UnionDowncastChecked` gaps at macro line `{% if flag?(:unix) %}` (`request_slot_pool.cr:257:7`) instead of the inner `.as(...)` lines.
- **`sweep` (`80` diagnostics) breakdown & noise:**
  - By file: `src/amber/router/cookies/store.cr` (`22` `MT002`), `src/amber/router/uploaded_files.cr` (`22` `MT002`), `src/amber/router/router.cr` (`8` `MT002`), `src/amber/http2/request_body.cr` (`2` `MT001` + `5` `MT002`), `src/amber/configuration/http2_config.cr` (`6` `MT001`), `src/amber/pipes/pipeline.cr` (`5` `MT002`), `src/amber/router/params.cr` (`3` `MT001`), `src/amber/websockets/channel.cr` (`2` `MT002`), `src/amber/configuration/request_slots_config.cr` (`1` `MT001`), `src/amber/http2/read_buffer.cr` (`1` `MT001`), `src/amber/router/file.cr` (`1` `MT001`), `src/amber/router/route.cr` (`1` `MT001`), `src/amber/websockets/client_socket.cr` (`1` `MT002` on `@channels` line `121`).
  - `44` of `65` `MT002` findings are on per-request `Cookies::Store` and `UploadedFiles` reached via `ClientSocket`'s `@context` reference; `13` (`Router::Router` `8` + `Pipe::Pipeline` `5`) are startup-configured hashes; `7` on `HTTP2::RequestBody` sit under `@connection`'s lock.
  - Meanwhile, `sweep` did **not** flag `SubscriptionManager`'s yielding TOCTOU (`AMB-04`) or `Jobs::Worker#@is_running` plain `Bool` TOCTOU (`AMB-08`).

### Hardened Areas Confirmed Clean (Not Bugs)
- **`Amber::Server::RequestHeadIO#padding_moved_to_front`:** `checked_peek` slices `line[0, lf + 1]` before calling `normalized_line`, so `bytes.index(':')` cannot cross into the next header; returned `HTTP::Status::BAD_REQUEST`.
- **`Amber::Router::Cookies::HeaderParser`:** `0` diffs against `HTTP::Cookies.from_client_headers` across fuzz inputs.
- **`Amber::Markdown` safe mode:** `java&#x09;script:` rendered as percent-encoded `java%09script:`; `&#106;avascript:` stripped (`<a>x</a>`); `data:image/svg+xml,<svg...>` omitted; `![a"b](x.png)` escaped (`alt="a&quot;b"`); invalid `http://[invalid` escaped (`http://%5Binvalid`). Default `safe: false` is explicitly documented in `docs/guides/markdown.md`.
- **`BoundedIO#peek` with `limit = UInt64::MAX`:** Returned `Bytes[104, 101, 108, 108, 111]` without overflow.
- Amber v2 also ships strong hardening in `CredentialsDirectory` (symlink containment), `CSRF`, `CORS` credentials vs `*`/`null`, `RedirectReach`, `CBOR`, `COSE`, `MessageEncryptor` v2 (XChaCha20-Poly1305), `ConnectionLimit`, `RequestSlotPool`, `TrustedProxyNetwork`, `FormScanner`, and `ParamBudget`.

---

## 3. Verified Bug Table (15 Bugs, P0 → P4)

*No P0 or P1 bugs were reproduced in Amber `2.0.0-beta.26` (`76e6f40`). All 15 entries below were verified against source and reproduced in standalone Crystal `1.22.3` scripts (`0` false positives).*

| ID | Severity | Mode | Source | File:Line | Verified? | Description | Impact |
| --- | --- | --- | --- | --- | --- | --- | --- |
| AMB-01 | P2 | ST | Audit | [`src/amber/pipes/static.cr:163-169,240-257`](file:///home/antigravity/evals/amberframework__amber/src/amber/pipes/static.cr#L163-L169) | Yes | `Amber::Pipe::Static` does not validate `File.realpath` against `@public_dir` (unlike `CredentialsDirectory`) for files or precompressed `.gz`/`.br` sidecars | Symlinks inside `public/` (or symlinked `.gz`/`.br` sidecars) escape the static root and serve arbitrary readable files with `200` |
| AMB-02 | P2 | ST | Audit | [`src/amber/router/session/cookie_store.cr:140-144,161-170,192-193`](file:///home/antigravity/evals/amberframework__amber/src/amber/router/session/cookie_store.cr#L140-L144) | Yes | `CookieStore#revoke_session_ids` checks mutable `session[SIGNED_IN_KEY]` instead of the incoming signed-in state | Calling `session.clear` before `session.destroy` skips revocation (`revoked_list.size = 0`), allowing replay of the signed-in cookie |
| AMB-03 | P2 | ST | Audit | [`src/amber/router/params.cr:34-37,367-381`](file:///home/antigravity/evals/amberframework__amber/src/amber/router/params.cr#L34-L37) | Yes | `Params#to_h` merges sources in reversed precedence (`multipart > json > route > form > query`) relative to `Params#[]?` (`route > query > form > multipart > json`) | Untrusted body fields shadow route/query params when callers use `to_h` (`params["id"] = "42"` vs `params.to_h["id"] = "admin"`) |
| AMB-04 | P2 | MT | Audit | [`src/amber/websockets/subscription_manager.cr:70,99-123`](file:///home/antigravity/evals/amberframework__amber/src/amber/websockets/subscription_manager.cr#L70) | Yes | `SubscriptionManager#add_subscription` checks `subscriptions.has_key?(topic)` before yielding in `request_join` | Concurrent duplicate joins both reserve `ChannelSubscriberCounts` slots and overwrite the hash entry, leaking `subscriber_count` permanently (`1` after `leave_every_channel`) |
| AMB-05 | P2 | ST | Audit | [`src/amber/schema/parsers/query_parser.cr:18-20,251-257`](file:///home/antigravity/evals/amberframework__amber/src/amber/schema/parsers/query_parser.cr#L18-L20) | Yes | `QueryParser.parse_value` calls `JSON.parse(value)` directly without consulting `ParamBudget` / `ParamsConfig` limits | Crafted query values bypass `max_nesting_depth` and `max_params` (6-level JSON parsed with `max_nesting_depth=3`; 20-key JSON parsed with `max_params=5`) |
| AMB-06 | P2 | ST | Audit | [`src/amber/schema/parsers/query_parser.cr:264-287`](file:///home/antigravity/evals/amberframework__amber/src/amber/schema/parsers/query_parser.cr#L264-L287) | Yes | `QueryParser.to_query_string` concatenates `full_key` without URL-encoding | Keys containing `&`/`=` inject arbitrary query parameters (`{'a&admin=1' => '0'}` → `"a&admin=1=0"`) |
| AMB-07 | P2 | ST | Audit | [`src/amber/pipes/breach_guard.cr:56-84`](file:///home/antigravity/evals/amberframework__amber/src/amber/pipes/breach_guard.cr#L56-L84) | Yes | Without `Sec-Fetch-Site`, `comes_from_own_origin_or_nowhere?` skips `Referer` scheme vs `request.scheme` check and parses `Host` via `URI.parse("//#{host_field}")` | Accepts `http://` `Referer` on `https` requests and strips `Host` userinfo/path (`evil.com@example.com`, `example.com/evil`) |
| AMB-08 | P2 | MT | Audit | [`src/amber/jobs/worker.cr:41,96-99`](file:///home/antigravity/evals/amberframework__amber/src/amber/jobs/worker.cr#L41) | Yes (`-Dexecution_context`) | `Jobs::Worker#@is_running` is an unsynchronized plain `Bool` checked-then-set in `start` (TOCTOU) | Concurrent `start` calls under `Fiber::ExecutionContext::Parallel` double-start the worker loop (`2/200` trials dequeued >1 immediately) |
| AMB-09 | P2 | ST | Audit | [`src/amber/jobs/memory_queue_adapter.cr:442-449`](file:///home/antigravity/evals/amberframework__amber/src/amber/jobs/memory_queue_adapter.cr#L442-L449) | Yes | `forget_oldest_past_the_cap` deletes evicted IDs from `@all_envelopes` without checking whether the job is still waiting in `@waiting_copy_by_id`/`@queues` | Re-enqueued failed jobs evicted by `max_retained_jobs` stay queued and execute, but vanish from `all_jobs` and `mark_completed` drops them (`completed_size = 0`) |
| AMB-10 | P2 | ST | Audit | [`src/amber/router/cookies/store.cr:124-131,137-146`](file:///home/antigravity/evals/amberframework__amber/src/amber/router/cookies/store.cr#L124-L131) | Yes | `Cookies::Store#set` skips emitting `Set-Cookie` when value matches incoming cookie even if attributes change, and URI-encodes `name` while `get`/`delete` do not | Attribute hardening (`Secure`/`HttpOnly`/`SameSite`) on an unchanged value emits no header (`nil`); keys like `'a b'` become unreachable via `get('a b')`/`delete('a b')` |
| AMB-11 | P3 | ST | VCGen (`A_external` `AddChecked`) | [`src/amber/router/parsers/bounded_io.cr:126-133,154,160`](file:///home/antigravity/evals/amberframework__amber/src/amber/router/parsers/bounded_io.cr#L126-L133) | Yes | `BoundedIO#charge` adds `count` to `UInt64` `@bytes_read` and `@segment_bytes` without overflow or negative-count checks | `skip(UInt64::MAX)` and `skip(-1)` raise `OverflowError: Arithmetic overflow` instead of `ParameterLimitExceeded` / `ArgumentError` |
| AMB-12 | P3 | ST | Audit | [`src/amber/mailer/header_field.cr:180-197`](file:///home/antigravity/evals/amberframework__amber/src/amber/mailer/header_field.cr#L180-L197) | Yes | `HeaderField.file_name_parameter` checks the RFC 5322 998-byte limit after RFC 2231 percent-encoding only when `parameter == "filename"` | `parameter: "name"` with 400 `'é'` chars emits a `2,413`-byte line (`> 998`) whereas `"filename"` raises `InvalidEmailError` |
| AMB-13 | P3 | ST | Audit | [`src/amber/pipes/cors.cr:220-223`](file:///home/antigravity/evals/amberframework__amber/src/amber/pipes/cors.cr#L220-L223) | Yes | `CORS.origin_rule_from(Regex)` interpolates `"\\A(?:#{origin.source})\\z"` while keeping `origin.options` | Passing a `Regex::Options::EXTENDED` pattern with a trailing `# comment` comments out `)\\z` and raises `ArgumentError` on `CORS.new` |
| AMB-14 | P3 | ST | Audit | [`src/amber/exceptions/exception_page/exception_page.cr:41,90`](file:///home/antigravity/evals/amberframework__amber/src/amber/exceptions/exception_page/exception_page.cr#L41) | Yes | `ExceptionPage.new(context, ex)` passes `context.response.headers` instead of `context.request.headers` | Dev error page omits request headers and `Host` (`@url` loses host), displaying response headers instead |
| AMB-15 | P3 | ST | Audit | [`src/amber/controller/helpers/number_helpers.cr:36-37,76-89`](file:///home/antigravity/evals/amberframework__amber/src/amber/controller/helpers/number_helpers.cr#L36-L37) | Yes | `number_to_human_size` converts `Float64::NAN` via `.to_i` unguarded; `number_to_currency` interpolates negative `precision` into `sprintf` format string | `number_to_human_size(Float64::NAN)` raises `OverflowError`; `number_to_currency(12.34, precision: -1)` raises `ArgumentError` |

### Additional Minor / Unverified Observations (Not in Top 15)
- `Amber::Schema::TypeCoercion.coerce_to_bool(" 1e0 ")` (`src/amber/schema/type_coercion.cr:252-256`): verified returning `nil` (while `" 1 "` and `"1e0"` return `JSON::Any(true)`) because unstripped `raw` is passed to `parse_integral_text`.
- `Amber::WebSockets::ClientSocket#@pongs` (`src/amber/websockets/client_socket.cr:46,153-156,439`): a 2v2 concurrent `on_pong`/`check_alive!` harness (`repro_mt_eval.cr`) hit `SIGSEGV` (`signal 11`) in `Array(Time)`, whereas a realistic 1v1 reader-vs-heartbeat test (`repro_pongs_1v1.cr` with `-Dexecution_context`) completed with no crash.
- `Amber::WebSockets::ClientSockets.client_sockets` (`src/amber/websockets/client_sockets.cr:65-67`): returns the live mutable `@@client_sockets` `Hash` without a lock or copy (`same object? true`).
- `Amber::Support::MessageVerifier#data_and_digest` (`src/amber/support/message_verifier.cr:171-175,186-188`): mixes char `index` with `byte_slice` (non-crashing on `'éé--digest'`; still raises `InvalidSignature`).
- `Amber::Adapters::MemorySessionAdapter#start_cleanup_task` (`src/amber/adapters/memory_session_adapter.cr:195-205`): spawns an infinite cleanup loop fiber with no stop/close method.
- `Amber::Jobs::Scheduler#@is_running` (`src/amber/jobs/scheduler.cr:26,42-72`): same unsynchronized plain `Bool` pattern as `Worker`.
- `Amber::HTTP2::StreamTunnel#write_message` (`src/amber/http2/stream_tunnel.cr:120`) reads `@buffered_bytesize` and `@is_closed` without `@write_lock`; `Amber::HTTP2::RequestBody#close` (`src/amber/http2/request_body.cr:93,126-128`) uses plain `Bool` `@is_closed`.
- `exception_page.ecr:747,750,758,764,774`: unescaped frame path/label in the dev-only exception page.
- `Amber::Pipe::Pipeline#answer_disallowed_method` (`src/amber/pipes/pipeline.cr:244,260`): omits `content_type = "text/plain"` on `501`/`405` responses.

---

## 4. Reproduction Evidence Snippets

### Standalone ST Repro ([`repro_st_eval.cr`](file:///home/antigravity/evals/amberframework__amber/repro_st_eval.cr))
```text
=== 1. RequestHeadIO#padding_moved_to_front UInt32 underflow ===
  result=HTTP::Status::BAD_REQUEST
  RequestLoop output="GET / HTTP/1.1\r\nBad \r\nHost: a\r\n\r\n"

=== 2. BoundedIO#skip UInt64 overflow & negative count ===
  skip(UInt64::MAX) RAISED OverflowError: Arithmetic overflow
  skip(-1) RAISED OverflowError: Arithmetic overflow

=== 3. BoundedIO#peek UInt64 overflow when limit = UInt64::MAX ===
  peek=Bytes[104, 101, 108, 108, 111]

=== 4. Params#to_h reverses precedence vs Params#[]? ===
  params["id"]      = "42"
  params.to_h["id"] = "admin"

=== 5. CookieStore#revoke_session_ids skipped after session.clear ===
  id1=9790ec32-ea72-4b78-aa82-b0814d608f70
  revoked_list.size after clear+destroy = 0
  replayed cookie still signed in? "1", id="9790ec32-ea72-4b78-aa82-b0814d608f70"

=== 6. Amber::Pipe::Static symlink & symlinked .gz escape ===
  GET /leak.txt (AE=nil) => status=200 body_contains_secret=true ce=nil
  GET /ok.txt (AE="gzip") => status=200 body_contains_secret=true ce="gzip"

=== 7. QueryParser.parse_value bypasses max_nesting_depth & max_params; to_query_string unescaped key ===
  deep JSON parsed despite max_nesting_depth=3: {"x" => JSON::Any({"a" => {"b" => {"c" => {"d" => {"e" => {"f" => 1}}}}}})}
  20-key JSON parsed despite max_params=5: key_count=20
  to_query_string({'a&admin=1' => '0'}) => "a&admin=1=0"

=== 8. Markdown HTMLRenderer#resolve_uri crashes on invalid URL with base_url & entity scheme check ===
  html="<p><a href=\"http://%5Binvalid\">click</a></p>\n"
  entity tab:  "<p><a href=\"java%09script:alert(1)\">x</a></p>\n"
  entity j:    "<p><a>x</a></p>\n"
  safe=false:  "<script>alert(1)</script>\n"
  data svg:    "<p>![x](data:image/svg+xml,<!-- raw HTML omitted -->)</p>\n"
  data png:    "<p><img src=\"data:image/png;base64,AAAA\" alt=\"x\" /></p>\n"
  img alt dq:  "<p><img src=\"x.png\" alt=\"a&quot;b\" /></p>\n"

=== 9. CORS Regex::Options::EXTENDED with trailing comment ===
  CORS.new RAISED ArgumentError: missing closing parenthesis at 45

=== 10. Mailer HeaderField.file_name_parameter skips length limit for parameter='name' ===
  parameter='name' length=2413 (> 998!)
  parameter='filename' refused: Amber::Mailer::InvalidEmailError: Attachment file name exceeds the 998-character Content-Disposition line limit
  quote test: "name*=UTF-8''a%27b%3Bc%3Dd%C3%A9.txt"

=== 11. MemoryQueueAdapter#forget_oldest_past_the_cap drops live queued job from @all_envelopes ===
  queue size=2 (e1 still waiting!)
  all_jobs contains e1? false
  dequeued e1? true
  completed_size after mark_completed(e1.id) = 0

=== 12. MessageVerifier#data_and_digest char vs byte index ===
  verify_raw('éé--digest') RAISED Amber::Exceptions::InvalidSignature: Signed message refused: its digest does not match its data under the current or any previous secret
  verified(invalid b64)=nil
  verified(bad pad)=nil

=== 13. Cookies::Store#set drops flag updates & encoded key mismatch with delete ===
  Set-Cookie after hardening flags on unchanged value: nil
  after set('a b', '1'): get('a b')=nil, get('a+b')="1", delete('a b')=nil

=== 14. ExceptionPage.new passes response.headers instead of request.headers ===
  contains X-Req-Header? false
  contains X-Res-Header? true
  contains app.example.com? false

=== 15. BreachGuard allows HTTP Referer on HTTPS & strips Host userinfo/path ===
  request.scheme="https", BreachGuard(HTTP Referer on TLS)=true
  BreachGuard(Host: evil.com@example.com)=true
  BreachGuard(Host: example.com/evil)=true

=== 16. TypeCoercion.coerce_to_bool(' 1e0 ') & number_to_human_size(NaN) & number_to_currency(precision: -1) ===
  coerce_to_bool(' 1 ')   = JSON::Any(true)
  coerce_to_bool('1e0')   = JSON::Any(true)
  coerce_to_bool(' 1e0 ') = nil
  number_to_human_size(NaN) RAISED OverflowError: Arithmetic overflow
  number_to_currency(precision: -1) RAISED ArgumentError: Malformed format string - %'-'

=== 17. Cookies::HeaderParser fuzz diff vs HTTP::Cookies.from_client_headers ===
  total HeaderParser diffs=0
```

### MT Repros ([`repro_mt_eval.cr`](file:///home/antigravity/evals/amberframework__amber/repro_mt_eval.cr), [`repro_mt_confirm.cr`](file:///home/antigravity/evals/amberframework__amber/repro_mt_confirm.cr))
From `repro_mt_eval.cr` (1v1 run, exit `0`):
```text
=== MT-3: SubscriptionManager concurrent yielding join leaks ChannelSubscriberCounts ===
  before leave_every_channel: subs=1, subscriber_count=2
  after  leave_every_channel: subscriber_count=1 (expected 0!)

=== MT-4: ClientSockets.client_sockets exposes live mutable Hash ===
  same object? true
```
From `repro_mt_confirm.cr` (`crystal build -Dexecution_context`, `Fiber::ExecutionContext::Parallel.new("mt", 4)`, exit `0`):
```text
=== MT-1 (1v1): ClientSocket on_pong (reader) vs check_alive! (heartbeat) ===
  MT-1 loop finished (check STDERR for exceptions/crashes)

=== MT-2: Jobs::Worker#start concurrent double-start TOCTOU ===
  MT-2 double-started (>1 immediate dequeue): 2/200 trials
```

*(Note: an earlier 2v2 `on_pong`/`check_alive!` test in `repro_mt_eval.cr` with `-Dpreview_mt` crashed with `Invalid memory access (signal 11)` in `Array(Time)`, excluded from the top 15 because 1v1 reader-vs-heartbeat did not reproduce the crash.)*

---

## 5. Concrete `crystal-verifier` v0.4 Lessons & Improvement Ideas

1. **Fix the remaining `116` Lean elaboration errors on full-repo `check`.** v0.3.0 cleanly separated `lean_errors` from `gaps` (`0` `"unknown"` gaps across all 19 runs — huge improvement over v0.2), yet full `Amber*` still hit `74` `failed to synthesize Decidable`, `40` stuck typeclass metavariables, and `2` keyword/syntax errors (`prec`, `instance`). Suppressing `deriving DecidableEq` on fields/types lacking `Decidable`, constraining unresolved metavariables, and escaping `prec`/`instance` identifiers will bring full-program `lean_errors` down to `0`.
2. **Eliminate widening-cast and type-guard false positives in VCGen.**
   - `exception.as(Exception?)` (`bounded_io.cr:54`), `nil.as(Bytes?)` (`cose.cr:235-236`), and `UInt32.to_u64` (`bounded_io.cr:115`) are infallible widening conversions and should be discharged trivially.
   - Propagate `is_a?` / `== 0` early-return guards (`csrf.cr:82-85`, `utf8_check.cr:21-46`) into downstream VC assumptions.
3. **Add `StaticArray` fixed-length, struct/class invariant, and bounded-loop support.** `TrustedProxyNetwork` (`14` gaps), `AcceptHeader.quality_thousandths` (`11` gaps), and `CBOR::ByteWriter`/`ByteReader` (`6` gaps) were dominated by missing `StaticArray(UInt8, 16).size == 16`, missing `@position <= @bytes.size` invariants, and loop-bound facts.
4. **Fix macro-expansion span reporting in `check` (not just `sweep`).** While `sweep` achieved `0` empty `span.file` entries in v0.3.0, `server_limits` reported `2` `B_internal` `UnionDowncastChecked` VCs at `{% if flag?(:unix) %}` (`request_slot_pool.cr:257:7`) instead of the inner `.as(...)` lines.
5. **Reduce warm `extract` floor on large repositories.** At `43M` CIR JSON (`660` types, `6,198` functions), warm `extract` still took `10.315s` (`2.6×` speedup vs `13.7×` on Kemal's `2.7M` CIR). A compact binary cache format or skipping full JSON re-emission on cache hits would keep large-repo loops sub-second.
6. **Improve `MT002` precision with request-scope, init-phase, and lock-ownership tracking.** `44/65` `MT002` hits were per-request `Cookies::Store`/`UploadedFiles` reachable through `ClientSocket#@context`, `13` were startup-populated `Router::Router`/`Pipe::Pipeline` hashes, and `5` were `HTTP2::RequestBody` guarded by its parent connection lock.
7. **Detect yielding TOCTOU and unsynchronized plain `Bool` lifecycle flags in `sweep`.** Neither `SubscriptionManager#add_subscription` (`AMB-04`) nor `Jobs::Worker#@is_running` (`AMB-08`) was flagged by `sweep`. A lightweight rule for check-then-yield-then-insert on shared maps and unsynchronized `Bool` `start`/`stop` guards would catch real MT defects.
8. **Expand `emit-lean` lowering coverage for pure Crystal value types.** `trusted_proxy` skipped `100%` of its type/functions (`0` types, `0` funcs, `12` skipped funcs) due to `StaticArray(UInt8, 16)`, `alias`, constructors (`initialize`/`allocate`), and `Tuple` returns; `http2_buf` skipped `34` functions; `param_budget` skipped `25`. Supporting `StaticArray` as `Vector`/`List`, transparent `alias` unfolding, and `SubChecked`/`ivar_assign` would unlock real verification of pure network/protocol parsers.
