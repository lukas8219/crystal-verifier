# Brand-New Unreported Bugs Found on `upstream/main` (`22e14a3b`)

Investigated top unmatched high-signal findings from `crystal-verifier` (`1e21a04c`) on `cloudamqp/lavinmq` `upstream/main` (`22e14a3be8c2bf6c35dc084bc1844d863060b230`), cross-checked against `corpus_open.jsonl`, `corpus_fixed.jsonl`, `cloudamqp/lavinmq` issues (via read-only `gh issue list`), and `lukas8219/lavinmq` `#2` / `#4`–`#16`.

**Result**: **`4` verified brand-new unreported bugs** (`1` P1, `3` P2), plus `1` partially-reported bug whose unfixed `OverflowError` crash remains live on `main`. No upstream issues or PRs were opened.

---

## NEW-1 — `P1`: `AMQP::Client#declare_new_queue` ignores `@vhost.declare_queue` failure, allowing exclusive-queue ownership hijacking and spurious `DeclareOk`

- **Location**: [`src/lavinmq/amqp/client.cr:904-912`](file:///tmp/lavinmq-replay/wt-main/src/lavinmq/amqp/client.cr#L904-L912) (with lookup at `:850`, lock in `DefinitionsStore#declare_queue` at `src/lavinmq/definitions_store.cr:243-253`)
- **Surfaced by**: `sweep_raw` `RV001_IGNORED_FAILURE_BOOL` (`amqp/client.cr:904`)
- **Distinct from**: `cloudamqp/lavinmq#2560` (disk alarm missing `return`), `#2594` (DLX permission target), and `#2969` (`redeclare_queue` / `bind_queue`).
- **Root cause**:
  1. `declare_queue` checks `@vhost.queue?(frame.queue_name)` at `client.cr:850` without holding `@definitions_lock`.
  2. When absent, it calls `declare_new_queue(frame)` which calls `@vhost.declare_queue(frame)` at `client.cr:904`.
  3. `DefinitionsStore#declare_queue` returns `false` if another client declared the same queue name concurrently before `@definitions_lock` was acquired (`definitions_store.cr:245`).
  4. `declare_new_queue` **discards that `Bool`**. If `frame.exclusive` is `true`, lines `907-909` fetch the *winner's* queue via `@vhost.queue(frame.queue_name)`, add it to the losing client's `@exclusive_queues`, **overwrite `q.exclusive_owner = self`**, and reply `Queue.DeclareOk(0, 0)`. When the losing client disconnects, its cleanup deletes the winner's exclusive queue.
- **Minimal repro**:
  1. Run LavinMQ under `-Dpreview_mt` (or interleave two fibers around `queue_declare_allowed?` / `DefinitionsStore#declare_queue`).
  2. Have Client A and Client B simultaneously send `Queue.Declare(queue: "race-excl", exclusive: true, auto_delete: false)`.
  3. Both clients receive `DeclareOk(message_count: 0, consumer_count: 0)` instead of Client B receiving `405 RESOURCE_LOCKED`.
  4. Client B overwrites `q.exclusive_owner = client_b`; disconnecting Client B deletes Client A's active queue.
- **Fix direction**: Check `unless @vhost.declare_queue(frame)`: re-fetch `@vhost.queue?(frame.queue_name)` and route through `redeclare_queue(frame, q)` (or retry).

---

## NEW-2 — `P2`: Unvalidated `prefetch-count` / `src-prefetch-count` `.as_i.to_u16` causes unhandled `OverflowError` (HTTP 500 and partial definitions import)

- **Locations**:
  - [`src/lavinmq/federation/upstream_store.cr:52`](file:///tmp/lavinmq-replay/wt-main/src/lavinmq/federation/upstream_store.cr#L52) (`UpstreamStore#do_create_upstream`)
  - [`src/lavinmq/federation/upstream_store.cr:224`](file:///tmp/lavinmq-replay/wt-main/src/lavinmq/federation/upstream_store.cr#L224) (`UpstreamStore#do_create_upstream_set`)
  - [`src/lavinmq/shovel/store.cr:135`](file:///tmp/lavinmq-replay/wt-main/src/lavinmq/shovel/store.cr#L135) (`Shovel::Store#create`)
- **Surfaced by**: `bug-hunt` `BUG003` (all 3 sites)
- **Distinct from**: `lukas8219/lavinmq#16` (`MAN-068` covers negative `reconnect-delay`; `MAN-098` covers `AMQPSource#@prefetch` mutation), and `cloudamqp/lavinmq#2058` (shovel destination routing).
- **Root cause**:
  - `Shovel::Store.validate_config!` (`shovel/store.cr:48-83`) never checks `src-prefetch-count`.
  - `ParametersController` (`parameters.cr:70-95`) has no validator for `federation-upstream` or `federation-upstream-set`.
  - `DefinitionsImporter#validate_parameter_value` (`definitions.cr:284-294`) only checks JSON object/array shape and `"upstream"` string.
  - `ApiErrorHandler` (`error_handler.cr:11`) rescues `JSON::Error | ArgumentError | TypeCastError`, **not `OverflowError`** (explicitly intentional per `controller.cr:210-212`).
  - Therefore negative values (e.g. `-1`) or values `> 65535` (e.g. `70000`) raise unhandled `OverflowError`, yielding HTTP 500 — and during `POST /api/definitions`, aborting *after* queues, exchanges, bindings, `fsync_definition_files`, and policies have already been committed (`definitions.cr:467-472`).
- **Minimal repro**:
  ```bash
  curl -u guest:guest -X PUT http://localhost:15672/api/parameters/federation-upstream/%2f/bad \
    -H 'Content-Type: application/json' \
    -d '{"value":{"uri":"amqp://localhost","prefetch-count":70000}}'
  # Returns HTTP 500 (OverflowError in to_u16)

  curl -u guest:guest -X PUT http://localhost:15672/api/parameters/shovel/%2f/bad \
    -H 'Content-Type: application/json' \
    -d '{"value":{"src-uri":"amqp://localhost","src-queue":"q","dest-uri":"amqp://localhost","dest-queue":"q2","src-prefetch-count":-1}}'
  # Returns HTTP 500 (OverflowError in to_u16)
  ```
- **Fix direction**: Validate `0 <= prefetch <= UInt16::MAX` (returning `400` / raising `ArgumentError` or `Shovel::ConfigError`) before constructing `Upstream`/`AMQPSource` and in `DefinitionsImporter#validate_parameter_value`.

---

## NEW-3 — `P2`: `DefinitionsImporter` casts policy and operator-policy `priority` via `.as_i.to_i8` with no `-128..127` check (HTTP 500 and partial import)

- **Locations**:
  - [`src/lavinmq/definitions.cr:256`](file:///tmp/lavinmq-replay/wt-main/src/lavinmq/definitions.cr#L256) (`DefinitionsImporter#import_parameters`, `operator_policy` branch)
  - [`src/lavinmq/definitions.cr:332`](file:///tmp/lavinmq-replay/wt-main/src/lavinmq/definitions.cr#L332) (`DefinitionsImporter#import_policies`)
- **Surfaced by**: `bug-hunt` `BUG003` (both sites)
- **Distinct from**: `lukas8219/lavinmq#16 H8` (`MAN-076`), which specifically covers `src/lavinmq/http/controller/parameters.cr`, and `cloudamqp/lavinmq#2854` (`OPEN-045`), which covers disallowed operator-policy definition keys.
- **Root cause**: Both `import_parameters` (`:256`) and `import_policies` (`:332`) cast `priority.as_i.to_i8` without checking `-128 <= priority <= 127`. Uploading a definitions JSON with `"priority": 200` (or `-200`) raises unhandled `OverflowError` (HTTP 500) **after** `import_queues`, `import_exchanges`, `import_bindings`, and `fsync_definition_files` have already mutated memory and disk (`definitions.cr:467-470`).
- **Minimal repro**:
  ```bash
  curl -u guest:guest -X POST http://localhost:15672/api/definitions \
    -H 'Content-Type: application/json' \
    -d '{"queues":[{"name":"committed-before-crash","vhost":"/","durable":true,"auto_delete":false,"arguments":{}}],"policies":[{"vhost":"/","name":"bad-prio","pattern":".*","apply-to":"all","definition":{},"priority":200}]}'
  # Returns HTTP 500 (OverflowError), while queue "committed-before-crash" remains created
  ```
- **Fix direction**: Validate `Int8::MIN <= p <= Int8::MAX` before casting, raising `ArgumentError` (mapped to HTTP 400 by `ApiErrorHandler`).

---

## NEW-4 — `P2`: `AMQP::Client#bind_exchange` ignores `@vhost.bind_exchange(frame)` `Bool` failure and replies `Exchange.BindOk`

- **Location**: [`src/lavinmq/amqp/client.cr:1024-1025`](file:///tmp/lavinmq-replay/wt-main/src/lavinmq/amqp/client.cr#L1024-L1025) (`DefinitionsStore#bind_exchange` at `src/lavinmq/definitions_store.cr:220-231`)
- **Surfaced by**: `sweep_raw` `RV001_IGNORED_FAILURE_BOOL` (`amqp/client.cr:1024`)
- **Distinct from**: `cloudamqp/lavinmq#2969` (`OPEN-063`), which covers `redeclare_queue` and `bind_queue:953` only.
- **Root cause**: `AMQP::Client#bind_exchange` checks that `source` and `destination` exist outside `@definitions_lock`, then calls `@vhost.bind_exchange(frame)` (`:1024`). `DefinitionsStore#bind_exchange` returns `false` if either exchange is deleted concurrently (`:222-223`) or if `src.bind(...)` returns `false` (`:227`). `Client#bind_exchange` discards the `Bool` and unconditionally sends `AMQP::Frame::Exchange::BindOk` (`:1025`), leaving the client believing an e2e binding exists when it was never created (silently dropping subsequent routed messages).
- **Minimal repro**:
  1. Concurrently execute `exchange.bind(dest, src, rk)` and `exchange.delete(dest)` (or `exchange.delete(src)`) across two AMQP channels/clients under `-Dpreview_mt` (or with a yield between `:1015` and `:1024`).
  2. When deletion wins `@definitions_lock`, `DefinitionsStore#bind_exchange` returns `false`, yet the binding client receives `Exchange.BindOk` instead of `404 NOT_FOUND`.
- **Fix direction**: Check the `Bool` return of `@vhost.bind_exchange(frame)` and send `404 NOT_FOUND` (or appropriate channel error) when `false`.

---

## Related Partially-Reported Bug Still Live on `main` (Excluded from Brand-New Count)

- **`src/lavinmq/amqp/queue/queue.cr:623`** (surfaced by both `BUG003` and `VCGen Tier A IntCastChecked`): `"consumer-timeout"` is omitted from `Policy::SUPPORTED_POLICIES` (`src/lavinmq/policy.cr:79-83`), so `ParametersController#validate_policy_definition` (`parameters.cr:264`) skips it. Applying a policy with `{"consumer-timeout": -1}` reaches `value.as_i64.to_u64` at `queue.cr:623` and raises unhandled `OverflowError` (HTTP 500, and leaves the policy persisted to break subsequent queue declares). Excluded from the brand-new count because the missing `SUPPORTED_POLICIES` entry was previously noted in closed `cloudamqp/lavinmq#2202` / `#2189` (even though `#2189` was closed `COMPLETED`, the `OverflowError` path remains live on `main` `22e14a3b`).
