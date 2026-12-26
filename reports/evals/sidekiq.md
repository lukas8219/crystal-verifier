# `crystal-verifier` Evaluation Report: `hugopl/sidekiq.cr`

## 1. Metadata & Setup

| Field | Value |
| --- | --- |
| Verifier | `/home/antigravity/lukas8219/crystal-verifier/bin/crystal-verifier` (`0.3.0`, commit `4fb58ae`) |
| Target Repo | `hugopl/sidekiq.cr` (`v0.8.0`) at `/home/antigravity/evals/hugopl__sidekiq.cr` |
| Target Commit | `62468bd` (`62468bdeb22cd02f00b81dbcb4c34d75e36c8ba0`), branch `main` |
| Crystal / Lean | Crystal `1.22.3` (LLVM `18.1.3`, `x86_64-pc-linux-gnu`), Lean `4.16.0` |
| Source Size | `31` `.cr` files, `3,570` LOC under `src/` |
| Eval Driver | `/home/antigravity/evals/hugopl__sidekiq.cr/formal/eval_driver.cr` |
| Manifest | `/home/antigravity/evals/hugopl__sidekiq.cr/formal/verifier_eval.toml` |

**Driver & Manifest Notes:**
- `src/sidekiq.cr` omits `src/cli.cr` (`sidekiq/server/*`), `src/web.cr` (`sidekiq/web`, `web_helpers`, `web_fs`, `api`, `metrics`), and `src/sidekiq/log_formatter.cr`. [`formal/eval_driver.cr`](file:///home/antigravity/evals/hugopl__sidekiq.cr/formal/eval_driver.cr) requires all three entrypoints plus `log_formatter.cr` (omitting `src/sidekiq/testing.cr` so `Sidekiq::Client#push`/`#push_bulk` are not monkey-patched) and references core/server/metrics/api methods inside `if ENV["SIDEKIQ_EVAL_RUN"]? == "1"` so Crystal's closed-world `Program#semantic` instantiates them. `crystal build --no-codegen formal/eval_driver.cr` passed cleanly.
- `formal/verifier_eval.toml` defines `42` `targets`, `11` `shared_roots`, and `4` `[slices]`: `core` (`19` targets), `web_api` (`18` targets), `pure_metrics` (`7` targets), and `retry_sched` (`7` targets).
- **TOML parser gotcha:** Initial multi-line TOML `targets = [...]` silently parsed as `[]`, causing `extract` to emit only the `2` classes defined in `eval_driver.cr` (`EvalClientMiddleware`, `EvalWorker`; `2` types, `5` functions, `11 KB`, `19.996s` cold / `0.108s` warm). Switching all arrays to single-line syntax fixed extraction to `45` types / `421` functions.

---

## 2. Verifier Metrics Table (`crystal-verifier` v0.3.0)

| Command / Slice | Result / Counts | Notes |
| --- | --- | --- |
| `extract` (cold, `.formal-cache` cleared) | `26.943s`, `2.5 MB` CIR | `45` types, `421` functions, `0` diagnostics, `drift=c1ce71fabfc7` |
| `extract` (warm cache) | `0.753s` (**35.8× speedup**) | Same `drift=c1ce71fabfc7` |
| `check` (full, `--format=agent`) | `total_vcs=143`, `discharged=19` (`13.3%`), `gaps=124`, `tier_a=96`, `tier_b=28`, `lean_errors=5` | `gaps <= total_vcs` (`124 <= 143`), `0` `"unknown"` gaps; exit `1` |
| `check --slice core --format=agent` | `total_vcs=33`, `discharged=7` (`21.2%`), `gaps=26`, `tier_a=18`, `tier_b=8`, `lean_errors=0` | `gaps <= total_vcs`, `0` `"unknown"` gaps; exit `1` |
| `check --slice web_api --format=agent` | `total_vcs=102`, `discharged=9` (`8.8%`), `gaps=93`, `tier_a=71`, `tier_b=22`, `lean_errors=5` | `gaps <= total_vcs`, `0` `"unknown"` gaps; exit `1` |
| `check --slice retry_sched --format=agent` | `total_vcs=27`, `discharged=6` (`22.2%`), `gaps=21`, `tier_a=15`, `tier_b=6`, `lean_errors=0` | `gaps <= total_vcs`, `0` `"unknown"` gaps; exit `1` |
| `check --slice pure_metrics --format=agent` | `total_vcs=11`, `discharged=5` (`45.5%`), `gaps=6`, `tier_a=0`, `tier_b=6`, `lean_errors=0` | `gaps <= total_vcs`, `0` `"unknown"` gaps; exit `1` |
| Slice isolation (`core` → `web_api`, warm cache) | **PASS** (`0` overlapping gap `fn_id`s) | `core_warm`: `33` VCs (`14` unique fns); `web_api_warm`: `102` VCs (`21` unique fns) |
| `sweep` (full) | `15` diagnostics (`MT001=9`, `MT002=6`) | `45` types, `421` functions, `drift=c1ce71fabfc7` |
| `sweep --slice core` | `14` diagnostics (`MT001=9`, `MT002=5`) | `20` types, `229` functions, `drift=5e21793e4055` |
| `sweep --slice web_api` | `0` diagnostics | `18` types, `175` functions, `drift=8f55a6b4d112` |
| `sweep --slice retry_sched` | `5` diagnostics (`MT001=3`, `MT002=2`) | `7` types, `63` functions, `drift=79b5f4be6258` |
| `repro --report check_full.agent.json --vc vc_Sidekiq_Middleware_RetryJobs_seconds_to_delay_1_add_checked --run` | **PASS (schema)**, `NEEDS_HARNESS` | Parsed `--format=agent` JSON cleanly; emitted stub with `count = 2147483647_i32` |
| `repro --report check_full.agent.json --run` (all/first) | **PASS (schema)**, `NEEDS_HARNESS` | Parsed `--format=agent` JSON cleanly; emitted stubs with decoded counterexamples |
| `emit-lean --slice pure_metrics --namespace Sidekiq::Pure` | `1` type, `0` funcs (`3` skipped types, `8` skipped funcs) | Sanitized to `namespace Sidekiq.Pure`; **`lake env lean` PASS** |
| `emit-lean --slice core --namespace Sidekiq::Core` | `5` types, `1` func (`15` skipped types, `228` skipped funcs) | Sanitized to `namespace Sidekiq.Core`; **`lake env lean` PASS** |

**`check` (full) gap breakdown by `op`:** `UnionDowncastChecked: 52`, `ArrayIndexSignedChecked: 37`, `NotNilChecked: 14`, `AddChecked: 10`, `SubChecked: 5`, `IntCastChecked: 3`, `MulChecked: 2`, `NegChecked: 1`.  
**Top functions by VC gaps:** `Sidekiq::Stats#fetch_stats!` (`25`), `Sidekiq::JobSet#each` (`12`), `Sidekiq::ProcessSet#each` (`9`), `Sidekiq::Workers#each` (`8`), `Sidekiq::Heartbeat#❤` (`6`), `Sidekiq::WebHelpers#zpage` (`6`), `Sidekiq::Metrics::Query.fetch` (`5`), `Sidekiq::Stats::Queues#lengths` (`5`), `Sidekiq::Middleware::RetryJobs#seconds_to_delay` (`4`).

---

## 3. v0.3.0 Feature Verification & Signal/Noise Audit

### v0.3.0 Fixes Verified
1. **Slice cache isolation — PASS:** Running `check --slice core --format=agent` followed by `check --slice web_api --format=agent` against a warm `.formal-cache` produced completely distinct reports (`33` VCs / `14` unique functions vs `102` VCs / `21` unique functions; **`0` overlapping functions**) and distinct `drift_hash` values across `sweep` slices (`c1ce71fabfc7`, `5e21793e4055`, `8f55a6b4d112`, `79b5f4be6258`).
2. **Lean error separation — PASS:** All `5` Lean elaboration errors (`Decidable` / `Repr ?m` failures in `web_api` / `full`) were isolated in `lean_errors[]`. Every `check` run satisfied `gaps <= total_vcs` with **`0` `"unknown"` gaps**.
3. **`repro --report` agent JSON compatibility — PASS:** Both single-VC and full-report invocations parsed `--format=agent` JSON with zero `JSON::SerializableError` and emitted valid `it "..."` spec stubs.
4. **`emit-lean --namespace` sanitization — PASS:** `--namespace Sidekiq::Pure` and `--namespace Sidekiq::Core` emitted `namespace Sidekiq.Pure` and `namespace Sidekiq.Core`, both compiling cleanly under `lake env lean`.

### `sweep` Full Audit (`15` diagnostics: TP vs FP)
| # | Code | Location | Verdict | Details |
| --- | --- | --- | --- | --- |
| 10, 11 | `MT002_COLLECTION_RACE` | `src/sidekiq/server/processor.cr:142,149` | **TP (High — `SKQ-05`)** | Unsynchronized `@@worker_state[...]=` and `.delete` racing with `Heartbeat#❤`; reproduced as **SIGSEGV (`exit 11`)** |
| 8 | `MT001_MULTIWORD_TEARING` | `src/sidekiq/server/processor.cr:24` | **TP (Medium)** | `Processor#@work : (UnitOfWork \| Nil)` (16B) written on processor fiber, read on CLI shutdown fiber (`cli.cr:85`) |
| 12 | `MT001_MULTIWORD_TEARING` | `src/sidekiq/server/scheduled.cr:77` | **TP (Low / Latent)** | `Poller#@ctx : (Context \| Nil)` (16B) written without lock in `enqueue`, read via `context` |
| 13, 14, 15 | `MT002_COLLECTION_RACE` | `src/sidekiq/worker.cr:106,127` | **Latent / Borderline** | `OPTION_BLOCKS` global `Hash` has no lock; typically populated only at class load time, unsafe if `sidekiq_options` runs concurrently with `async` |
| 1–6 | `MT001_MULTIWORD_TEARING` | `src/sidekiq/job.cr:35,37,39,41,48,49` | **Mostly FP / Latent** | Most `Job` instances are per-call, though `@failed_at`/`@retried_at`/`@enqueued_at` become shared if `Job` is published into `@@worker_state` and serialized by `Heartbeat#❤` while `RetryJobs` mutates them |
| 7 | `MT002_COLLECTION_RACE` | `src/sidekiq/metrics/histogram.cr:33` | **FP** | `BUCKET_BOUNDARIES` is a read-only constant `Array(Float64)` initialized once and never mutated after load |
| 9 | `MT001_MULTIWORD_TEARING` | `src/sidekiq/server/processor.cr:30` | **FP** | `@down : (Time \| Nil)` is accessed only inside a single processor fiber (`get_one` / `handle_fetch_exception`) |

### Hardened Areas Checked Clean (Not Bugs)
- `Sidekiq::WebHelpers#redis_location` (`src/sidekiq/web_helpers.cr:80-82`) calls `Redis#url` (`lib/redis/src/redis.cr:214-221`), which omits credentials and returns only `scheme://host:port/db`.
- `examples/web.cr:20` documents and installs `Kemal::Session::CSRF.new`, so CSRF middleware is intended to be wired by the host Kemal app (though `spec/web_spec.cr` disables it).
- `Sidekiq::Middleware::Metrics` rescues `Exception` during metrics recording so Redis metrics errors do not break job execution.

---

## 4. Verified Bug Table (15 Bugs, P0 → P4, 0 False Positives)

*No P0 bugs were classified; the Web UI XSS findings (`SKQ-03`, `SKQ-04`) are classified as P1 assuming Sidekiq Web is typically mounted behind auth/internal access (they escalate to P0 if exposed unauthenticated). All 15 bugs were independently reproduced via standalone Crystal `1.22.3` executables using an in-process RESP2 TCP stub (`formal/repros/mock_redis.cr`, port `0`), Kemal direct dispatch, or multi-threaded execution (`-Dpreview_mt` / `Fiber::ExecutionContext::Parallel`).*

| ID | Severity | Mode | Source | File:Line | Verified? | Description | Impact |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SKQ-01 | P1 | ST | Audit | `src/sidekiq/server/retry_jobs.cr:132-136` | Yes (`repro_logic.cr`) | `RetryJobs#send_to_morgue` calls `conn.zadd`/`zremrangebyscore`/`zremrangebyrank` inside `conn.multi do` without a `\|multi\|` block argument; line 134 also passes a `Time` object (`now - 6.months`) instead of a Unix float timestamp to `zremrangebyscore` | Unconditionally raises `Redis::Error` — dead jobs never reach the morgue; even after fixing `\|multi\|`, Redis rejects `"2026-06-26 16:22:56 UTC"` as non-float |
| SKQ-02 | P1 | ST/MT | Audit | `src/sidekiq/server/scheduled.cr:28` | Yes (`repro_logic.cr`) | `Scheduled::Enq#enqueue_jobs` writes `if conn.zrem(sorted_set, jobstr)`; `crystal-redis`'s `zrem` returns `Int64` (`0` or `1`), and `0` is truthy in Crystal | When competing pollers pop the same scheduled/retry job (`zrem` returns `0`), both still enqueue it, causing duplicate job execution |
| SKQ-03 | P1 | ST | Audit | `src/sidekiq/web.cr:473-495`, `src/web/views/metrics_job.ecr:7,13,60`, `src/web/views/metrics.ecr:12,69,71,74` | Yes (`repro_b03_extra.cr`) | Unescaped `job_class` interpolated into HTML body, `href="..."`, `<option value="...">`, and `data-url="..."` in both `/metrics/:job_class` (reflected) and `/metrics` (stored via `sidekiq:j:classes`) | Arbitrary JavaScript execution in operator browser; can invoke destructive POST routes (`/queues/:name`, `/morgue/all/delete`, `/busy` stop) |
| SKQ-04 | P1 | ST | Audit | `src/web/views/dead.ecr:11,22`, `src/web/views/retry.ecr:22` | Yes (`repro_web.cr`) | `dead.ecr` renders `dead.error_class` and `dead.error_backtrace.join("<br/>")` unescaped; `retry.ecr` renders `retri.error_backtrace.join("<br/>")` unescaped | Stored XSS whenever a failed job records an exception class or backtrace frame containing HTML/JS |
| SKQ-05 | P1 | MT | Sweep (`MT002`) | `src/sidekiq/server/processor.cr:122,142,149`, `src/sidekiq/server/heartbeat.cr:69,81` | Yes (`-Dpreview_mt`, `repro_mt.cr`) | Global `Processor.@@worker_state` `Hash` is mutated (`[]=`, `delete`) and iterated (`.each`) across processor and heartbeat fibers with no lock | **SIGSEGV (`exit 11`, `Invalid memory access at 0x20`)** inside `Hash#[]=` / `GC_malloc_kind` under 4 workers |
| SKQ-06 | P1 | ST | Audit | `src/sidekiq/api.cr:397-441` | Yes (`repro_logic.cr`) | `SortedEntry#remove_job` removes *all* members sharing the same score via `zremrangebyscore`, calls `yield msg`, and only re-adds siblings afterwards with no `rescue` | If `yield msg` fails (e.g., Redis error during `retry!` / `add_to_queue`), every unrelated sibling job sharing that timestamp score is permanently lost (`2 -> 0`) |
| SKQ-07 | P2 | MT | Audit | `src/sidekiq/server/processor.cr:123-124,130-139,146,150` | Yes (`ExecutionContext::Parallel`, `repro_mt_b06.cr`) | Unsynchronized `Int32` counters `@@processed` and `@@failure` updated across processor fibers and `Heartbeat` (`fetch_counts` / `reset_counts`) | Silent stat loss: lost `98,597 / 800,000` (`12.3%`) processed and `98,573 / 800,000` (`12.3%`) failed increments across 4 threads |
| SKQ-08 | P2 | MT | Audit | `src/sidekiq/server/server.cr:82,99,103,107` | Yes (`-Dpreview_mt`, `repro_mt.cr`) | `Sidekiq::Server#@processors` `Array(Processor)` mutated from worker fibers (`processor_stopped`/`processor_died`) and read from shutdown fiber (`cli.cr:85`) without lock | After `20,000` concurrent add+delete pairs, `svr.processors.size = 294` (expected `0`), corrupting shutdown tracking and requeue |
| SKQ-09 | P2 | ST | Audit | `src/sidekiq/server/heartbeat.cr:27-35` | Yes (`repro_logic.cr`) | `Heartbeat#clear` calls `conn.srem` and `conn.del` inside `conn.pipelined do` without a `\|pipe\|` block argument, and `rescue` silently swallows the `Redis::Error` | Shutdown never cleans up `processes` or `#{id}:workers` in Redis (only `SELECT` is sent) |
| SKQ-10 | P2 | ST | Audit | `src/sidekiq/client.cr:75,146-153` | Yes (`repro_logic.cr`) | `Sidekiq::Client#initialize(pool)` stores `@pool = pool \|\| @ctx.pool`, but `raw_push` calls `@ctx.pool.redis` instead of `@pool.redis` | Custom Redis shard pools are silently ignored; all jobs go to default pool (`default_pool cmds=5, shard_pool cmds=0`) |
| SKQ-11 | P2 | ST | Audit | `src/sidekiq/server/fetch.cr:52-70` | Yes (`repro_logic.cr`) | `BasicFetch#retrieve_work` passes `@queues` directly to `brpop` instead of calling `queues_cmd` | Queue shuffling and `-q name,weight` are completely bypassed, causing lower-priority queue starvation (`5/5` identical unshuffled `BRPOP` calls) |
| SKQ-12 | P2 | ST | Audit | `src/sidekiq/web.cr:350-351,373` | Yes (`repro_web.cr`) | `GET /metrics/data` guards `total_jobs > 0` (`success + failure`) then divides `totals[:total_ms] / totals[:success]` | Any job class with `failure > 0` and `success == 0` yields `NaN` and crashes with `JSON::Error: NaN not allowed in JSON` (HTTP 500) |
| SKQ-13 | P2 | ST | Audit | `src/sidekiq/web.cr:153-155,199-201`, `src/web/views/morgue.ecr:37`, `src/web/views/retries.ecr:38` | Yes (`repro_web.cr`) | HTML forms submit `name="key[]"`, whereas `POST /morgue` and `POST /retries` call `bdy.fetch_all("key")` | Bulk retry/delete/kill on `/morgue` and `/retries` silently does nothing (`302`, `ZRANGEBYSCORE=0, ZREM=0`) |
| SKQ-14 | P2 | ST | VCGen (Tier B) | `src/sidekiq/server/retry_jobs.cr:145-147` | Yes (`repro_logic.cr`) | `RetryJobs#seconds_to_delay` computes `(count ** 4) + 15 + (rand(30)*(count + 1))` using checked `Int32` math | Raises `OverflowError: Arithmetic overflow` for `count >= 216` (e.g., `job.retry = 300`, as `job.retry` accepts any `Int32`) |
| SKQ-15 | P2 | ST | Audit | `src/sidekiq/api.cr:515-541` | Yes (`repro_logic.cr`) | `JobSet#delete_by_value` (`@_size -= 1 if ret`) and `#delete_by_jid` (`if ret`) treat `conn.zrem`'s `Int64` return (`0`) as falsy | When `zrem` returns `0`, `@_size` still decrements (`5 -> 3`) and `delete_by_jid` falsely returns `true` |

---

## 5. Raw Reproduction Outputs

### `crystal run formal/repros/repro_logic.cr` (SKQ-01, SKQ-02, SKQ-06, SKQ-09, SKQ-10, SKQ-11, SKQ-14, SKQ-15)
```text
=== REPRO B01: RetryJobs#send_to_morgue (multi block + Time arg) ===
2026-12-26T16:22:56.613208Z   INFO - sidekiq: Adding dead DummyWorker job 53f4e7d6dcb6b733a80b345b
BUG B01a CONFIRMED: Redis::Error: We are in a multi block - call methods on the multi block argument instead of the Redis object
BUG B01a cmds sent (note un-discarded MULTI poisoning pooled conn): [["SELECT", "0"]]
BUG B01b CONFIRMED: zremrangebyscore stop arg sent to Redis = ["ZREMRANGEBYSCORE", "dead", "-inf", "2026-06-26 16:22:56 UTC"]

=== REPRO B02: Scheduled::Enq#enqueue_jobs (zrem returns Int64 0, truthy) ===
BUG B02 CONFIRMED: zrem returned 0, yet enqueue_jobs returned count=1 and issued 1 LPUSH

=== REPRO B08: SortedEntry#remove_job permanently loses sibling jobs if yield raises ===
Before retry!: zset_store.size = 2
Raised: Redis::Error: ERR simulated redis outage
BUG B08 CONFIRMED: After failed retry!, zset_store.size = 0 (sibling_b LOST!)

=== REPRO B09: Heartbeat#clear (pipelined block bug swallowed by rescue) ===
BUG B09 CONFIRMED: Heartbeat#clear returned silently, Redis commands sent = ["SELECT"] (expected SREM + DEL)

=== REPRO B10: Sidekiq::Client#raw_push ignores custom @pool ===
BUG B10 CONFIRMED: default_pool cmds=5, shard_pool cmds=0

=== REPRO B11: BasicFetch#retrieve_work ignores queues_cmd (weights/shuffling) ===
BUG B11 CONFIRMED: all 5 BRPOP calls used unshuffled duplicate @queues (all_identical=true): ["queue:high", "queue:high", "queue:high", "queue:medium", "queue:low"]

=== REPRO B14: RetryJobs#seconds_to_delay Int32 overflow at count=216 ===
BUG B14 CONFIRMED: seconds_to_delay(216) raised OverflowError: Arithmetic overflow

=== REPRO B15: JobSet#delete_by_value & delete_by_jid (zrem 0 is truthy) ===
BUG B15 CONFIRMED: zrem returned 0, yet delete_by_value=0, delete_by_jid=true, @_size went 5 -> 3
EXIT=0
```
*(Note: `crystal-redis`'s `Transaction#begin` buffers `MULTI` locally until `commit`/`discard`, which is why the stub recorded only `["SELECT", "0"]` before `PauseDuringTransaction` raised.)*

### `crystal run formal/repros/repro_web.cr` (SKQ-04, SKQ-12, SKQ-13)
```text
=== REPRO B04: Stored XSS in dead.ecr and retry.ecr ===
Status dead=200 retry=200
BUG B04 CONFIRMED: dead.ecr error_class unescaped=true, dead.ecr backtrace unescaped=true, retry.ecr backtrace unescaped=true

=== REPRO B12: GET /metrics/data NaN JSON crash when failures > 0 and success == 0 ===
BUG B12 CONFIRMED: JSON::Error: NaN not allowed in JSON

=== REPRO B13: POST /morgue & POST /retries bulk actions read 'key' instead of 'key[]' ===
BUG B13a CONFIRMED (POST /morgue with key[]): status=302, ZRANGEBYSCORE=0, ZREM=0 (expected >0)
BUG B13b CONFIRMED (POST /retries with key[]): status=302, ZRANGEBYSCORE=0, ZREM=0 (expected >0)
EXIT=0
```

### `crystal run formal/repros/repro_b03_extra.cr` (SKQ-03)
```text
=== CHECK B03 (Reflected XSS /metrics/:job_class) ===
encoded %20 status=200, contains raw <img>=true
metrics-job clearfix">
  <h3>
    <a href="/metrics?period=1">&laquo; Metrics</a>
    / <img src=x onerror=alert(1)>
  </h3>

  <div class="period-selector" style="margin-bottom: 20px;">
    <span style="margin-right: 10px;">Period:</span>
    
      <a href="/metrics/<img src=x onerror=alert(1)>?period=1" class="btn btn-sm btn-primary" style="marg
raw <svg> status=200, contains raw <svg>=true, contains <svg%=true
metrics.ecr stored job_class raw <script>=true
```

### `CRYSTAL_WORKERS=4 crystal run -Dpreview_mt formal/repros/repro_mt.cr` (SKQ-05, SKQ-08)
```text
=== REPRO B07: Sidekiq::Server#@processors MT race ===
BUG B07: after 20000 add+delete pairs, svr.processors.size=294 (expected 0), exceptions=0

=== REPRO B05: Processor.@@worker_state MT Hash race (MT002) ===
Invalid memory access (signal 11) at address 0x20
...
[0x5571f388c3f1] GC_malloc_kind +289
[0x5571f387667a] *Pointer(Hash::Entry(String, Int64 | Sidekiq::Job+ | String)) +106
[0x5571f3873caf] *Hash(String, Int64 | Sidekiq::Job+ | String) +15
[0x5571f387360a] *Hash(String, Int64 | Sidekiq::Job+ | String) +74
[0x5571f38735ac] *Hash(String, Int64 | Sidekiq::Job+ | String) +28
EXIT=11
```

### `crystal run -Dexecution_context formal/repros/repro_mt_b06.cr` (SKQ-07)
```text
BUG B06 (Parallel 4 threads): expected=800000; got processed=701403 (lost 98597), failed=701427 (lost 98573)
EXIT=0
```

---

## 6. Additional Observations (Not Counted Toward the 15-Bug Cap)

- **CSV export quote/formula injection** (`src/sidekiq/web.cr:421`): `GET /metrics/export.csv` emitted `"<script>alert(9)</script>",0,0,0.0,0.0` verbatim without escaping embedded `"` or neutralizing leading `=`, `+`, `-`, `@`.
- **`GET /morgue/:key` unreachable nil redirect** (`src/sidekiq/web.cr:147`): calls `.first` instead of `.first?`, raising `Enumerable::EmptyError` when a dead job is absent instead of hitting `x.redirect ... if dead.nil?`.
- **`retry.ecr:11` wrong field:** displays `x.h retri.display_class` under the `ErrorClass` heading instead of `retri.error_class`.
- **`WebHelpers#locale` & `#url_with_query` CGI header names** (`src/sidekiq/web_helpers.cr:39,158`): read Rack/CGI keys `HTTP_ACCEPT_LANGUAGE` and `http_referer` instead of HTTP headers `Accept-Language` and `Referer`.
- **Unescaped template interpolations** also appear in `src/web/views/queue.ecr:27`, `queues.ecr:14,21`, `morgue.ecr:44,46`, `retries.ecr:44,46`, `scheduled.ecr:41,43`, and `busy.ecr:30,32,39,47,82,85,87`.
- **CLI `-q NAME,WEIGHT`** (`src/sidekiq/server/cli.cr:26-34`): unbounded `weight.to_i.times { queues << name }` (OOM on huge weights; silent drop on `<= 0`).
- **`Client#atomic_push`** (`src/sidekiq/client.cr:156`): assumes non-empty homogeneous `payloads` based solely on `payloads.first.at`.
- **`RetryJobs#attempt_retry`** (`src/sidekiq/server/retry_jobs.cr:105`): `count < max_retry_attempts` yields `N - 1` retries instead of `N` when `retry = N`.

---

## 7. Concrete `crystal-verifier` v0.4 Lessons

1. **Support multi-line TOML arrays (or fail loudly) in `Manifest.parse_toml`:** Line-by-line parsing silently dropped a multi-line `targets = [...]` block and fell back to extracting only entrypoint-local classes (`2` types instead of `45`). At minimum, accumulate lines until matching `]`, or emit a hard parse error on unclosed `[`.
2. **Exclude read-only constant collections from `MT002_COLLECTION_RACE`:** `BUCKET_BOUNDARIES.each_with_index` (`metrics/histogram.cr:33`) is a pure read-only constant initialized once at load time with zero mutation sites anywhere in the program; requiring at least one reachable mutating call before raising `MT002` eliminates this FP cleanly.
3. **Expand MT coverage to non-collection shared globals and `shared_roots` instance arrays:** `sweep` caught the SIGSEGV in `Processor.@@worker_state` (`SKQ-05`), but missed:
   - Unsynchronized primitive class-variable counters (`Processor.@@processed` / `@@failure`, `SKQ-07` — lost `12.3%` under `ExecutionContext::Parallel`).
   - Unsynchronized `Array` mutation on `Server#@processors` (`SKQ-08` — `294` leaked entries) and `Middleware::Chain#@entries`.
   - Unsynchronized `Job.@@jobtypes` (`src/sidekiq/job.cr:16-24,80`).
4. **Add Crystal-specific semantic lint rules to `sweep`:** Three high-impact bugs in `sidekiq.cr` come from deterministic API/language traps that static analysis can catch with near-zero FPs:
   - **Truthy `Int` condition:** `if expr` / `x if expr` where `expr` has non-nilable numeric type `Int64`/`Int32` (catches `SKQ-02` `if conn.zrem(...)` and `SKQ-15` `if ret`).
   - **`crystal-redis` block-arg shadowing:** calling methods on the outer receiver `conn` inside `conn.multi do ... end` or `conn.pipelined do ... end` when the block parameter is omitted (catches `SKQ-01` and `SKQ-09` with 100% precision).
   - **Float division guard:** `num / denom` where `denom` is only constrained by `other + denom > 0` (catches `SKQ-12` `NaN` crash).
5. **Expand `emit-lean` lowering coverage:** Both emitted Lean modules compiled cleanly with sanitized dotted namespaces, yet `emit-lean` skipped `8/8` functions in `pure_metrics` and `228/229` functions in `core` due to `AddChecked`, `ivar_assign`, `module` owners, `Float64`, `NamedTuple`, `(Time | Nil)`, and `path` expressions. Supporting `AddChecked` / `MulChecked` (checked `BitVec` with `Except`) and `ivar_assign` (`StateM` or functional struct update) would immediately unlock pure numeric slices like `RetryJobs#seconds_to_delay` and `BasicFetch`.
6. **Auto-instantiate 0-arg constructors in `repro`:** `Sidekiq::Middleware::RetryJobs#seconds_to_delay` has a zero-argument `initialize` and takes a single `Int32` parameter, yet `repro` returned `NEEDS_HARNESS`. Detecting 0-arg `Class.new` lets `repro --run` auto-verify instance methods like `SKQ-14` out of the box.
7. **Support `MT001` escape/ownership refinement:** `Job` fields (`@at`, `@failed_at`, etc.) and `Processor#@down` produced `7` low-signal `MT001` warnings because `shared_roots` flagged the whole class rather than checking whether the ivar is read from a second fiber/MHP context.
