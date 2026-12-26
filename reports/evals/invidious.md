# `crystal-verifier` Evaluation: `iv-org/invidious`

## Metadata & Setup

- **Repository:** `iv-org/invidious` (~26.5k stars)
- **Local clone:** `/home/antigravity/evals/iv-org__invidious`
- **Target commit:** `1ee5530`
- **Source size:** `126` `.cr` files under `src/`, `22,980` total lines of Crystal code
- **Original entrypoint:** `src/invidious.cr`
- **`crystal-verifier` commit:** `efe5561` (`/home/antigravity/lukas8219/crystal-verifier/bin/crystal-verifier`)
- **Crystal / LLVM / Lean:** Crystal `1.22.3` (2026-11-13), LLVM `18.1.3`, Lean `4.16.0`
- **Manifest:** `/home/antigravity/evals/iv-org__invidious/formal/verifier.toml`
  - Configured `targets`, `shared_roots` (`CONFIG`, `HMAC_KEY`, `PG_DB`, `YT_POOL`, `GGPHT_POOL`, `COMPANION_POOL`, `NOTIFICATION_CHANNEL`, `CONNECTION_CHANNEL`, `LOGGER`, `OUTPUT`, `Invidious::Jobs*`, `I18n`), `[boundaries]` (`external_types` and `external_methods` for HTTP/JSON/YAML/DB/PG/SQLite3/XML/IO/Socket/URI/Time/Kemal/Protodec/Compress), and `[slices]` (`routes`, `helpers`, `parsers`, `jobs`, `config`, `pure_helpers`, `yt_backend`, `ctoken`, `url_sanitizer`, `tokens`, `clip`, `config_migrator`).

### Entrypoint Blocker & `eval_driver.cr` Workaround

Running `crystal-verifier extract` directly against `src/invidious.cr` hangs inside Crystal's compile-time macro hook (`src/invidious.cr:180-197`):

```crystal
{% if !flag?(:skip_videojs_download) %}
  {% puts "\nChecking player dependencies, this may take more than 20 minutes... If it is stuck, check your internet connection.\n" %}
  {% puts run("../scripts/fetch-player-dependencies.cr").stringify %}
  {% puts run("../scripts/fetch-sabr-dependencies.cr").stringify %}
{% end %}
```

Although `CrystalVerifier::Frontend.analyze_closed_world` (`src/frontend/compiler_hook.cr:110-124`) accepts `flags : Array(String)` and `cir_cache.cr` hashes `flags`, neither the CLI nor `verifier.toml` exposes `-D` compile-time flags, so `-Dskip_videojs_download` could not be passed. A local `eval_driver.cr` mirroring `src/invidious.cr` (all `src/invidious/**` requires, constants, jobs, routing, and handlers intact, omitting lines 180–197) allowed full closed-world extraction with **0 diagnostics**.

---

## Tool & Signal/Noise Benchmark

| Metric | Value | Notes |
|---|---|---|
| **Cold CIR extract** (`--no-cache`) | `1m18.278s` (`78.3s`) | `175` types, `1,488` functions, `0` diagnostics, `71 MB` JSON (`drift=9fd20e18ea7a`) |
| **Cached CIR extract** | `1m9.194s` (`69.2s`) | Only `~11.6%` faster — reading/re-serializing the 71 MB CIR JSON dominates |
| **`sweep`** | `25.485s` | `53` diagnostics across `175` types / `1,488` functions |
| `sweep`: `MT000_CHANNEL_ALIAS_AFTER_SEND` | `26` | 4 TP lines in `helpers.cr` (`env` captured in `spawn`); remainder are `Channel` / spawn-local `rescue` / read-only FPs |
| `sweep`: `MT001_MULTIWORD_TEARING` | `22` | All had empty `span.file` (`:5` or `:6`); mostly post-init immutable struct/class fields |
| `sweep`: `MT002_COLLECTION_RACE` | `5` | 4 in `notification_job.cr` (post-`clone`+`clear` under `notify_mutex`), 1 in `videos.cr:140` (`Video#@info`) |
| `sweep`: `MT003`–`MT008`, `MG*`, `SG*` | `0` | None emitted |
| **`check --slice pure_helpers`** | `1,029` VCs | `446` discharged (`43.3%`), `583` real gaps (`576` `A_external`, `7` `B_internal`) + `196` synthetic `vc_id="unknown"` `B_internal` entries (reported `gaps=779`, `tier_b=203`) |
| **`check --slice ctoken`** | `2m41.214s` | `2` VCs, `1` discharged (`50.0%`), `1` `A_external` gap (`MulChecked` at `src/invidious/search/ctoken.cr:8:13`, counterexample `-4610491941906797837_i64`) |
| **`check --slice clip`** | `3.158s` | **Cache-key collision bug:** returned `ctoken`'s cached JSON report verbatim (`vc_Invidious_Search_CToken_...`) |
| **`emit-lean --slice pure_helpers`** | `162 KB` / `2,196` lines | `42` types, `50` funcs (`133` skipped types, `1,438` skipped funcs), `0` `sorry`, `0` `axiom`, `lake env lean` **exit 0** |
| **`emit-lean --slice ctoken`** | Clean stub | `0` types, `0` funcs (`1` skipped type/func due to `Protodec::Any`/`Base64`/`URI`), `0` `sorry`, `0` `axiom`, `lake env lean` **exit 0** |
| **`crystal-verifier repro`** | Failed (schema mismatch) | Crashed parsing `--format=agent` JSON reports (`JSON::SerializableError`: expected `String \| Nil` for `counterexample`, got structured array) |

### Signal / Noise & False-Positive Summary

- **`VCGen` (`pure_helpers`, 779 reported gap entries):**
  - Breakdown by op: `UnionDowncastChecked` `447` (`57.4%`), `unknown` `196` (`25.2%`), `ArrayIndexSignedChecked` `60` (`7.7%`), `NotNilChecked` `46` (`5.9%`), `AddChecked` `13`, `SubChecked` `9`, `MulChecked` `6`, `IntCastChecked` `2`.
  - **High-signal real catches:** `tokens.cr:113,117` (`scope.split(":")` missing-colon `IndexError`), `channels/about.cr:178:23` (`short_text_to_number(...).to_i32` `OverflowError` on counts ≥ 2.15B), `search/ctoken.cr:8:13` (`30_i64 * (page - 1)` `MulChecked` overflow), `comments/youtube.cr:268,270` (`as_a[0]`), `http_server/utils.cr:12:24` (`url.host.not_nil!`).
  - **Dominant FP classes:** `UnionDowncastChecked` on Kemal context lookups (`env.get("preferences").as(Preferences)`) and `JSON::Any` casts; `AddChecked` on `rand(30) + 5` / `20 + rand(11)`; `ArrayIndexSignedChecked` on `time_span[0..3]` after `[0, 0, 0, 0]` and `.split(" ")[0]` / `.split(";")[0]` (always non-empty in Crystal); and `196` synthetic `vc_id="unknown"` entries.
- **`sweep` (53 diagnostics):**
  - **True positive:** `MT000` caught `env` (`HTTP::Server::Context`) captured across multiple `spawn` fibers in `src/invidious/helpers/helpers.cr:112,146,162-164`.
  - **False positives:** `MT000` flagged thread-safe `Channel(...)` objects (`active_channel`, `connection_channel`, `finished_channel`), local variables declared *inside* `spawn` blocks (`ex`, `channel`, `column_array`, `response`), read-only `.size` calls (`channels.cr:138`), and `notify_mutex.synchronize`-guarded `to_notify` (`notification_job.cr:63`). `MT001` flagged post-init immutable struct/class fields with empty `span.file`. `MT002` flagged `notifications` after `to_notify.clone` + `to_notify.clear` inside `notify_mutex`.
  - **Notable misses (false negatives):** `sweep` did not flag unprotected top-level mutable hashes/arrays (`YTIMG_POOLS`, `SABR_POOLS`, `SABR_POOLS_LAST_PRUNE`), `SabrConnectionPool#@in_use`, `StaticAssetsHandler::@@cached_files`/`@@current_cache_size`, `StatisticsRefreshJob::STATISTICS`, `InstanceListRefreshJob::INSTANCES`, or `NotificationJob#begin:connections`.

---

## Bug Table (15 Verified Bugs, P0 → P4)

| ID | Severity | Mode (ST/MT) | Source (VCGen/Sweep/Repro/Audit) | File:Line | Verified? | Description (1 line) | Impact (1 line) |
|---|---|---|---|---|---|---|---|
| INV-01 | P0 | ST | Audit | `src/invidious/helpers/utils.cr:364` (via `comments/content.cr:57`, `videos/description.cr:84`) | Yes (`repro_bugs.cr`) | Unescaped `/redirect?q=` URL interpolated raw into `<a href="...">` and link text in `parse_link_endpoint` | Stored/reflected XSS via `javascript:` URI or HTML attribute breakout (`"><img src=x onerror=...>`) in comments and descriptions |
| INV-02 | P1 | ST | Audit | `src/invidious/comments/content.cr:71-73` | Yes (`repro_bugs.cr`) | Custom emoji `emoji_alt` (`accessibilityData.label`) and thumbnail path interpolated raw into `<img>` without `HTML.escape` | Stored XSS via attribute breakout in comment custom emojis |
| INV-03 | P1 | ST | Audit | `src/invidious/helpers/tokens.cr:51-69` | Yes (`crystal eval`) | `Tokens.sign_token` joins `key=value` entries with raw `\n` and no escaping or length-prefixing | HMAC-SHA256 canonicalization collision: `nonce="abc\nscopes=GET:*"` matches separate `scopes=["GET:*"]` with identical signature |
| INV-04 | P1 | ST | Audit | `src/invidious/routes/video_playback.cr:59-70` (also `:80`) | Yes (source audit) | Upstream `Location` redirect constructs `make_client(URI.parse("#{location.scheme}://#{location.host}"))` with no scheme/host allowlist | SSRF to arbitrary internal/external HTTP/HTTPS hosts on redirect (unlike `routes/proxy.cr:357`) |
| INV-05 | P1 | MT | Sweep (`MT000`) + Audit | `src/invidious/helpers/helpers.cr:64-171` | Yes (Sweep + source audit) | `create_notification_stream` shares `env.response` and local `id` across up to 3 `spawn` fibers and the main heartbeat loop without a mutex | Torn/corrupted SSE frames and data races under multi-worker execution |
| INV-06 | P1 | MT | Audit | `src/invidious/yt_backend/connection_pool.cr:3,111,165,192,335-380` | Yes (`repro_mt_races.cr`) | Global `YTIMG_POOLS`, `SABR_POOLS`, `SABR_POOLS_LAST_PRUNE`, and `SabrConnectionPool#@in_use` mutated without mutex/atomic | `@in_use` drifted `0 -> -45` under `CRYSTAL_WORKERS=4 -Dpreview_mt`; concurrent Hash mutation risks corruption; `YTIMG_POOLS` is uncapped |
| INV-07 | P1 | ST | Audit | `src/invidious/jobs/notification_job.cr:84` | Yes (source audit) | Raw JSON payload containing `channel_id` and `video_id` interpolated into `NOTIFY notifications, E'#{payload}'` without escaping `'` or `\` | SQL error or injection if an unvalidated ID with quotes/backslashes reaches `NOTIFICATION_CHANNEL` |
| INV-08 | P1 | MT | Audit | `src/invidious/jobs/notification_job.cr:33-35,101-110` | Yes (source audit) | `PG.connect_listen` iterates `connections.each(&.send(event))` while main loop mutates `connections` (`<<`/`delete`) without a mutex | Data race under multi-worker execution and head-of-line blocking if one 8-slot SSE client stalls |
| INV-09 | P2 | MT | Audit | `src/invidious/channels/channels.cr:113-135` | Yes (`crystal eval`) | `get_batch_channels` workers call unbuffered `active_channel.send(nil)` in `ensure` after the producer loop exits | Permanently leaks `min(channels.size, 10)` blocked fibers per call (`entered=12, exited=2, leaked=10`) |
| INV-10 | P2 | MT | Audit | `src/invidious/routes/video_playback.cr:90-97` (`helpers/helpers.cr:194-206`) | Yes (`repro_mt_races.cr`) | Unsynchronized global `STATISTICS["playback"]` Hash reads/writes and non-atomic `+= 1` across request fibers | Severe lost updates (`200000 -> 95721` under `CRYSTAL_WORKERS=4 -Dpreview_mt`) and Hash race with `StatisticsRefreshJob`/`/api/v1/stats` |
| INV-11 | P2 | ST | VCGen + Audit | `src/invidious/helpers/tokens.cr:82,113,117` | Yes (`repro_bugs.cr`) | `validate_request` parses `expire` with `as_i` (`Int32`, Y2038 overflow); `scope_includes_scope` unpacks `split(":")` without bounds check | `OverflowError` on timestamps > `2147483647` and `IndexError` crash on malformed scope strings |
| INV-12 | P2 | ST | Audit | `src/invidious/helpers/utils.cr:325` | Yes (`repro_bugs.cr`) | `parse_range` destructures `start_range, end_range = r.split('-')` without checking for `-` | Unhandled `IndexError` (HTTP 500 DoS) on `/videoplayback` with `Range: bytes=invalid` |
| INV-13 | P2 | ST | Audit | `src/invidious/routes/video_playback.cr:23,238` | Yes (`repro_bugs.cr`) | Omitting `host`+`mn` runs `mns.pop` on empty array; odd path segments in `/videoplayback/*` unpack 1-element `pair` | Unhandled `IndexError` (HTTP 500) on `/videoplayback` and `/videoplayback/foo` |
| INV-14 | P2 | ST | Audit | `src/invidious/routes/api/v1/authenticated.cr:63,70-72` (`users.cr:29`, `feeds.cr:132-133`) | Yes (`repro_bugs.cr`) | `page` clamped to `0..Int32::MAX` lets `page=0` produce `start_index = -max_results` and lets `(page - 1) * max_results` overflow `Int32` | Negative indexing returns oldest history (or PG `OFFSET < 0` error); `Int32::MAX` raises `OverflowError` |
| INV-15 | P2 | MT/ST | Audit | `src/invidious/http_server/static_assets_handler.cr:75-79` | Yes (`repro_bugs.cr`) | `if (@@current_cache_size += file_info.size) <= CACHE_LIMIT` increments before checking limit; `@@cached_files` and counter lack a mutex | A single >5 MB file permanently disables asset caching (`cached=[]`); concurrent requests race on Hash and counter |

### Additional Verified Findings (Outside Top-15 Table)

Also reproduced via Crystal 1.22.3 (`repro_bugs.cr` / `crystal eval`):
- `src/invidious/channels/about.cr:178:23` (VCGen `IntCastChecked`): `short_text_to_number(...).to_i32` raises `OverflowError` on values ≥ `2_147_483_648`.
- `src/invidious/search/ctoken.cr:8:13` (VCGen `MulChecked`) & `src/invidious/search/hashtag.cr:5`: unvalidated `page` causes negative cursor (`-60` at `page=0`) or `OverflowError` at `Int32::MAX`.
- `src/invidious/yt_backend/url_sanitizer.cr:101`: `evilyoutube.com.ends_with?("youtube.com")` returns `true`.
- `src/invidious/helpers/utils.cr:23` (`decode_length_seconds`): `"1:02:03:04"` raises `ArgumentError: Negative array size: -1`.
- `src/invidious/helpers/utils.cr:85` (`decode_time`): `500.0 // 1000` evaluates to `0.0` (floor division bug instead of `0.5`).
- `src/invidious/helpers/utils.cr:93-94` (`decode_date`): `"2024-01-01"` raises `ArgumentError: Invalid Int32`.
- `src/invidious/yt_backend/socks_proxy.cr:177` (`ipv6_bytes`): `"1:2:3:4:5::6:7:8:9"` raises `ArgumentError: Negative array size: -1`.
- `src/invidious/videos/description.cr:78`: negative `cmd_length` raises `ArgumentError: Negative capacity`.
- `src/invidious/jobs/notification_job.cr:6-10` (`VideoNotification`): `def_hash @channel_id, @video_id` violates `==` (`video_id == other.video_id`): `n1 == n2: true`, `n1.hash == n2.hash: false`.
- `src/invidious/routes/feeds.cr:150`: `"UC123\n".matches?(/^[\w-]+$/)` returns `true` (`$` matches before trailing newline).
- `src/invidious/helpers/helpers.cr:51`: `nodeset == 0` is always `false` for `XML::NodeSet`.
- `src/invidious/helpers/i18next.cr:186`: `Int32::MIN.abs` raises `OverflowError`.
- `src/invidious/config.cr:311`: checks `invidious_companion_key.size != 16` (characters) instead of `.bytesize != 16` for AES-128.

---

## Repro Evidence Snippets

### `crystal run repro_bugs.cr` (Crystal 1.22.3)

```text
=== 1. XSS in parse_link_endpoint (src/invidious/helpers/utils.cr:345-395) ===
javascript: URI -> <a href="javascript:alert(1)">javascript:alert(1)</a>
HTML breakout   -> <a href=""><img src=x onerror=alert(1)>">"><img src=x onerror=alert(1)></a>

=== 2. XSS in emoji_alt (src/invidious/comments/content.cr:71-73) ===
<img alt="" onerror="alert(1)" title="" onerror="alert(1)" />

=== 5. Tokens.scope_includes_scope IndexError (src/invidious/helpers/tokens.cr:113) ===
Raised IndexError: Index out of bounds

=== 6. Tokens.validate_request Year 2038 as_i (src/invidious/helpers/tokens.cr:82) ===
Raised OverflowError: Arithmetic overflow

=== 7. parse_range IndexError (src/invidious/helpers/utils.cr:325) ===
Raised IndexError: Index out of bounds

=== 12. video_playback.cr:23 Enumerable::EmptyError & :238 IndexError ===
video_playback.cr:23 raised IndexError: Index out of bounds
video_playback.cr:238 raised IndexError: Index out of bounds

=== 13. Negative page / Int32 overflow in get_history & get_subscription_feed ===
get_history page=0 -> start_index=-2, watched[start_index]?="v2", watched.reverse[start_index, max_results]=["v1", "v0"]
Int32 overflow raised OverflowError: Arithmetic overflow

=== 14. StaticAssetsHandler cache poisoning bug (src/invidious/http_server/static_assets_handler.cr:76) ===
After 6MB file then 100B file: current_cache_size=6000100, cached=[]
```

### `crystal eval` (HMAC collision & fiber leak)

```text
HMAC COLLISION: s1==s2? true, sig1==sig2? true
---s1---
nonce=abc
scopes=GET:*
session=s1
---s2---
nonce=abc
scopes=GET:*
session=s1
entered=12, exited=2, leaked=10
```

### `CRYSTAL_WORKERS=4 crystal run -Dpreview_mt repro_mt_races.cr`

```text
The 'preview_mt' flag is deprecated. Resize the default execution context, or start additional contexts instead.

=== MT1: SabrConnectionPool#@in_use lost updates (src/invidious/yt_backend/connection_pool.cr:165,192) ===
Expected in_use=0, actual in_use=-45

=== MT3: STATISTICS["playback"] non-atomic += 1 (src/invidious/routes/video_playback.cr:91,97) ===
Expected totalRequests=200000, actual=95721
```

### `crystal eval` (VCGen `channels/about.cr:178:23`)

```text
Unhandled exception: Arithmetic overflow (OverflowError)   # 2_200_000_000_i64.to_i32
```

---

## Concrete `crystal-verifier` Lessons & Improvement Ideas

1. **Expose compile-time `-D` flags in CLI and `verifier.toml`:** `compiler_hook.cr#analyze_closed_world` already accepts `flags : Array(String)` and `cir_cache.cr` hashes them, yet users cannot pass `-Dskip_videojs_download` — forcing a local `eval_driver.cr` to avoid compile-time network download hooks.
2. **Include `--slice` name in `check` report cache key:** Running `check --slice clip` after `check --slice ctoken` silently returned `ctoken`'s cached JSON report in `3.158s` instead of checking `clip`.
3. **Fix `repro` vs `--format=agent` JSON schema mismatch:** `repro` deserializes `GapEntry#counterexample` as `String | Nil`, crashing with `JSON::SerializableError` when given a `--format=agent` report where `counterexample` is an array of structured objects.
4. **Fix `unknown` VC accounting in `GapReport#summary`:** `pure_helpers` reported `total_vcs=1029`, `discharged=446`, `gaps=779` (`446 + 779 = 1225 != 1029`) because `196` synthetic `vc_id="unknown"` entries were appended to `gaps` as `B_internal`.
5. **Speed up cached CIR loading on large repos:** Cached extract for Invidious's 71 MB CIR JSON took `69.2s` vs `78.3s` cold (`~11.6%` speedup). Binary serialization (MessagePack/CBOR) or per-slice extraction would cut iteration latency dramatically.
6. **Improve `MT000` / `MT001` / `MT002` precision and recall:**
   - Exempt `Channel(T)` from `MT000` mutable-alias warnings; fix lexical scope tracking so variables declared *inside* `spawn` (especially `rescue ex`) are not reported as captured from outer scope; recognize read-only `.size` and `Mutex#synchronize` guards.
   - Populate `span.file` on `MT001` diagnostics (all `22` had empty file path) and suppress post-init immutable struct/class fields.
   - Track module/top-level `private` Hash/Array constants and class variables (`@@cached_files`, `YTIMG_POOLS`, `SABR_POOLS`, `STATISTICS`) as implicit shared roots under MT mode — those were the biggest real races missed by `sweep`.
7. **Reduce `VCGen` false positives:** Model `rand(N)` return range `[0, N)`, `String#split(non_empty_sep)` returning length ≥ 1, and local array literals (`[0, 0, 0, 0]`); consider a dedicated tier or opt-in flag for `UnionDowncastChecked` (57.4% of all gaps on Kemal/JSON-heavy web apps).
8. **Crystal 1.22.3 execution contexts:** Update `-Dpreview_mt` references/harnesses as Crystal 1.22.3 now warns that `preview_mt` is deprecated in favor of resizing the default execution context.
