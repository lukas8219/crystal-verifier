# Precision Audit — Oldest Compatible `2.9.x` Tag (`v2.9.2`, commit `22ee61ee`)

## Scope & Compiler Compatibility Note

- **Audited tag:** `v2.9.2` (`22ee61ee`), which is the oldest tag in the `2.9` series that passes Crystal `1.22.3` semantic analysis (`v2.9.0` and `v2.9.1` both record `COMPILER_INCOMPATIBLE` because `lib/amq-protocol 1.3.0` accesses the removed ivar `IO::Memory#@writeable`, renamed to `@writable` in Crystal `1.22.3`).
- **Blind status:** Sampled and classified solely against `raw_outputs/v2.9.2/` and source files in `/tmp/lavinmq-replay/wt-v2.9.2/`, with no corpus files or fix diffs read.
- **Sampling method:** Deterministic Python `random.seed(42)`, up to 20 findings per rule/status across `sweep_raw.json`, `sweep_stmt.jsonl`, `bug_hunt.jsonl`, `verify_bugs.jsonl`, and `auto_verify_full.json` (`gaps`).
- **Evaluation lens:** Concurrency rules (`MT000`, `MT001`, `MT002`, `MT005`, `MT007`, `verify-bugs`) are evaluated against `-Dpreview_mt` (Crystal parallel `ExecutionContext`) semantics unless noted. Where a finding is safe under LavinMQ's single-threaded cooperative fiber scheduler but racy under `-Dpreview_mt`, this is noted explicitly. `MT001_MULTIWORD_TEARING` in `sweep_raw.json` is judged on its stated claim (`> 8` bytes tearing on x86_64, verified via `crystal eval`: `Int32?`/`Int64?`/`UInt64?`/`Bool?`/`Time::Span`/`Time::Instant` = 16 B, `Time::Instant?`/`Tuple(Int32,Int32,Int32)?`/`NamedTuple(a: String, b: UInt32, c: UInt32)?` = 24 B, `String?` and class-or-nil = 8 B).

## Summary Table

| Tool / Output | Rule / Status | Total | Sampled | TP | FP | Precision | Primary FP / Noise Pattern |
|---|---|---:|---:|---:|---:|---:|---|
| `sweep_raw.json` | `CH001_IGNORED_TRY_SEND` | 9 | 9 | 9 | 0 | 100.0% | Unbuffered `try_send?` drop windows (lower risk in cooperative scheduling; `queue.cr:375` fires right after `spawn`) |
| `sweep_raw.json` | `MT000_CHANNEL_ALIAS_AFTER_SEND` | 23 | 20 | 10 | 10 | 50.0% | 6 `launcher.cr` `__arg0` listener locals, 2 `@log`, 1 accept-loop local, 1 `WaitGroup` per-vhost owner; 5/10 TPs duplicate `amqp_server` |
| `sweep_raw.json` | `MT001_MULTIWORD_TEARING` | 48 | 20 | 10 | 10 | 50.0% | `Class?` unions (`Connection?`, `Channel?`, `HTTP::Server?`, `URI?`) falsely sized 16 B instead of 8 B; init-only/`dup`-only/single-fiber ivars |
| `sweep_raw.json` | `MT002_COLLECTION_RACE` | 424 | 20 | 14 | 6 | 70.0% | Init-only (`load_default_definitions`, `load!`), deserialization (`parse_permissions`), request-local `params`, yielded snapshot `members` |
| `sweep_raw.json` | `MT007_UNGUARDED_FIELD_ACCESS` | 40 | 20 | 16 | 4 | 80.0% | Manifest `[guarded_by]` marks immutable `@socket` ref as needing `@write_lock` (3 items); 1 init-only `start` |
| `sweep_raw.json` | `RV001_IGNORED_FAILURE_BOOL` | 32 | 20 | 3 | 17 | 15.0% | Fire-and-forget `send` (already closes socket on error), idempotent `close`/`delete` in `rescue`, `get_packet`/`consume_get` empty-bool returns |
| `sweep_raw.json` | `SG001_MUTATING_HASH_DEFAULT` | 6 | 6 | 2 | 4 | 33.3% | 4 method-local single-fiber hashes (6/6 if judged purely as a style rule) |
| `sweep_stmt.jsonl` | `MT001` | 268 | 20 | 15 | 5 | 75.0% | 8/15 TPs are `Config#apply` macro fan-out from 1 root cause; FPs are same-fiber witnesses, `dup`-only `fresh_sni_manager`, fresh `SNIHost` |
| `sweep_stmt.jsonl` | `MT002` | 56 | 20 | 16 | 4 | 80.0% | 6/16 TPs are `VHost` `rate_stats` macro fan-out; FPs are same-method self-conflict, init-only `Checksums#restore`, fresh `SNIManager` |
| `sweep_stmt.jsonl` | `MT005` | 11 | 11 | 8 | 3 | 72.7% | Under `-Dpreview_mt` 8/11 race; under single-threaded cooperative fibers all 11 are non-yielding/safe |
| `sweep_stmt.jsonl` | `MT007` | 5 | 5 | 3 | 2 | 60.0% | Immutable `@socket` ref under `[guarded_by]` |
| `bug_hunt.jsonl` | `BUG001` | 1 | 1 | 1 | 0 | 100.0% | Real `DivisionByZeroError` when `src-prefetch-count = 0` |
| `bug_hunt.jsonl` | `BUG002` | 5 | 5 | 0 | 5 | 0.0% | Missed ivar guard narrowing (`&& @last_queue_name`), explicit assertion w/ message, always-initialized ivars |
| `bug_hunt.jsonl` | `BUG003` | 31 | 20 | 5 | 15 | 25.0% | Unaware of `.bytesize`/`.size >= 0`, bitmask/shift ranges, segment `< 4 GiB`, `bad_request` raising `HaltRequest` |
| `bug_hunt.jsonl` | `BUG004` | 1 | 1 | 1 | 0 | 100.0% | `Fiber.yield` inside `@msg_store_lock.synchronize` |
| `verify_bugs.jsonl` | `PROVEN_BUG` | 324 | 20 | 15 | 5 | 75.0% | Checks disjoint locksets (even self-conflict `apply` vs `apply`, `states_explored=1`); 6/15 TPs are `Config#apply` fan-out |
| `verify_bugs.jsonl` | `REFUTED_SAFE` | 11 | 11 | — | — | — | All 11 are `MT005` refuted under cooperative (non-yielding) interleaving; 8/11 would race under `-Dpreview_mt` |
| `verify_bugs.jsonl` | `NEEDS_TRIAGE` | 5 | 5 | 3 | 2 | 60.0% | Read-only `MT007` sites (same split as `sweep_stmt` `MT007`) |
| `auto_verify_full.json` | `VCGen` gaps | 100 | 20 | 6 | 14 | 30.0% | Loop/slice bounds (`times`, `Math.min`), opaque abstractions, domain invariants; 3/6 TPs are real `proxy_protocol.cr` OOB bugs |

## High-Value True Positives Discovered Blindly

1. **`src/lavinmq/shovel/amqp_source.cr:82` (`BUG001`):** `delivery_tag % ack_batch_size` where `ack_batch_size = (@prefetch / 2).ceil.to_i`. `shovel/store.cr:123` uses `config["src-prefetch-count"]?.try(&.as_i.to_u16) || Shovel::DEFAULT_PREFETCH`, and in Crystal `0` is truthy, so configuring `0` causes `DivisionByZeroError`.
2. **`src/lavinmq/amqp/exchange/exchange.cr:232` (`RV001`):** `q.delay(msg)` returns `false` when the delayed queue is `@closed`, yet line 233 increments `@publish_out_count` and returns `PublishResult::Routed` (silent message drop).
3. **`src/lavinmq/proxy_protocol.cr:164,177,208` (`VCGen`):** Truncated ProxyProtocol V2 packets trigger `IndexError` in `extract_tlv`, `extract_tlv_ssl`, and `extract_address` (no bounds checks on `bytes[pos, 2]`, `bytes[pos]`, `bytes[8, 2]`).
4. **Unvalidated narrowing casts (`BUG003` / `VCGen`):**
   - `src/lavinmq/http/controller/parameters.cr:190` (`priority.to_i8`)
   - `src/lavinmq/shovel/store.cr:123` (`src-prefetch-count` `.as_i.to_u16`)
   - `src/lavinmq/deduplication.cr:69` (`x-cache-ttl` `value.to_u32 || def_ttl` throws `OverflowError` on negative `Int32`)
   - `src/lavinmq/clustering/client.cr:647` (`@password.bytesize.to_u8` throws `OverflowError` for passwords > 255 B)
   - `src/lavinmq/federation/upstream_store.cr:82` (`prefetch-count` `.as_i.to_u16`)
5. **Asymmetric locking under `-Dpreview_mt` (`MT001`/`MT007`/`PROVEN_BUG`):**
   - `LavinMQ::AMQP::Channel#@unacked` (`close` holds `@unack_lock`, `details_tuple:90` / `next_delivery_tag:746` / `has_capacity?:772` do not).
   - `LavinMQ::AMQP::Queue#@delivery_limit` and `@reject_on_overflow` (`apply_policy_argument` holds `@policy_lock`, readers in `handle_arguments`/`publish`/`deliver` do not).
6. **`src/lavinmq/amqp/queue/queue.cr:689` (`BUG004`):** `Fiber.yield` inside `@msg_store_lock.synchronize` in `drop_overflow` holds a reentrant mutex across suspension.
7. **`src/lavinmq/amqp/queue/queue.cr:375` (`CH001`):** `@queue_expiration_ttl_change.try_send? nil` on an unbuffered channel immediately after `spawn queue_expire_loop` guarantees a dropped signal.

## Detailed Per-Sample Classifications

### `sweep_raw.json` — `CH001_IGNORED_TRY_SEND` (9/9: 9 TP, 0 FP)
1. `src/lavinmq/amqp/client.cr:766` — **TP**: `q.redeclare` calls `@queue_expiration_ttl_change.try_send? nil` (unbuffered); dropped if `queue_expire_loop` is not parked at `select`.
2. `src/lavinmq/amqp/queue/delayed_exchange_queue.cr:50` — **TP**: unbuffered `@message_ttl_change.try_send? nil` lost if expire loop is between `time_to_message_expiration` and `select`.
3. `src/lavinmq/amqp/queue/queue.cr:366` — **TP**: `apply_policy_argument` (`message-ttl`) calls `try_send?` before `ensure_expire_fiber` (no-op if fiber already active).
4. `src/lavinmq/amqp/queue/queue.cr:375` — **TP**: `try_send?` immediately after `spawn queue_expire_loop` cannot synchronize with the new fiber (guaranteed drop).
5. `src/lavinmq/amqp/queue/queue.cr:437` — **TP**: `handle_arguments` `@queue_expiration_ttl_change.try_send? nil` unbuffered drop window.
6. `src/lavinmq/amqp/queue/queue.cr:444` — **TP**: `handle_arguments` `@message_ttl_change.try_send? nil` unbuffered drop window.
7. `src/lavinmq/amqp/queue/queue.cr:818` — **TP**: `basic_get` `@queue_expiration_ttl_change.try_send? nil` unbuffered drop window can allow premature expiration.
8. `src/lavinmq/amqp/queue/queue.cr:874` — **TP**: `get` `@message_ttl_change.try_send? nil` unbuffered drop window for TTL recalculation.
9. `src/lavinmq/amqp/queue/queue.cr:1035` — **TP**: `purge` `@message_ttl_change.try_send? nil` unbuffered drop window.

*(Caveat: under single-threaded cooperative scheduling these windows only trigger if `time_to_message_expiration` or `select` preamble yields, e.g., on mutex contention.)*

### `sweep_raw.json` — `MT000_CHANNEL_ALIAS_AFTER_SEND` (20/23: 10 TP, 10 FP)
1. `vhost.cr:465` (`@log`) — **FP**: `LavinMQ::Logger` delegates to thread-safe `::Log`, not mutated after spawn.
2. `clustering/proxy.cr:57` (`target`) — **TP**: parent `ensure` and child `ensure` both call `target.close` concurrently on `TCPSocket`.
3. `clustering/proxy.cr:27` (`__arg0`) — **FP**: newly accepted socket handed exclusively to `handle_client` fiber.
4. `launcher.cr:191` (`__arg0` `clustering_listener`) — **FP**: local listener never accessed again after `spawn`.
5. `launcher.cr:184` (`amqp_server`) — **TP**: mutable `LavinMQ::Server` shared unsynchronized across listener fibers.
6. `launcher.cr:231` (`amqp_server`) — **TP**: duplicate site for shared `amqp_server`.
7. `clustering/proxy.cr:58` (`client`) — **TP**: parent and child both call `client.close` concurrently.
8. `vhost.cr:467` (`@log`) — **FP**: same `Logger` wrapper.
9. `launcher.cr:196` (`__arg0` `amqp_unix_listener`) — **FP**: local listener never touched after `spawn`.
10. `launcher.cr:196` (`amqp_server`) — **TP**: duplicate site for shared `amqp_server`.
11. `shovel/store.cr:137` (`shovel`) — **TP**: mutable `Shovel::Runner` returned after `spawn(shovel.run)` and stored in `@shovels`.
12. `clustering/proxy.cr:54` (`client`) — **TP**: `IO.copy(client, target)` runs concurrently with child `IO.copy(target, client)` and `client.close`.
13. `launcher.cr:191` (`amqp_server`) — **TP**: duplicate site for shared `amqp_server`.
14. `launcher.cr:184` (`__arg0` `amqps_listener`) — **FP**: local listener never touched after `spawn`.
15. `vhost_store.cr:107` (`vhost`) — **FP**: `WaitGroup` spawns one fiber per `vhost` in `each_value`; `vhost.close` + `notify_observers` run in that fiber.
16. `launcher.cr:218` (`__arg0` `mqtt_listener`) — **FP**: local listener never touched after `spawn`.
17. `launcher.cr:231` (`__arg0` `mqtt_unix_listener`) — **FP**: local listener never touched after `spawn`.
18. `launcher.cr:218` (`amqp_server`) — **TP**: duplicate site for shared `amqp_server`.
19. `http/http_server.cr:137` (`http_server`) — **TP**: mutable `HTTP::Server` returned while listener fiber runs `http_server.listen`.
20. `launcher.cr:225` (`__arg0` `mqtts_listener`) — **FP**: local listener never touched after `spawn`.

### `sweep_raw.json` — `MT001_MULTIWORD_TEARING` (20/48: 10 TP, 10 FP)
1. `shovel/amqp_source.cr:9` (`@conn : AMQP::Client::Connection?`) — **FP**: `Connection` is a `class` (8 B nullable pointer, cannot tear; tool mis-sizes as 16 B).
2. `clustering/client.cr:38` (`@internal_http_server : HTTP::Server?`) — **FP**: `HTTP::Server` is a `class` (8 B nullable pointer).
3. `vhost.cr:35` (`@max_connections : Int32?`) — **TP**: 16 B union written unlocked vs read on accept.
4. `sni_config.cr:42` (`@http_tls_verify_peer : Bool?`) — **FP**: written only on fresh `SNIHost` before publication.
5. `server.cr:512` (`@stats_system_collection_duration_seconds : Time::Span`) — **TP**: 16 B struct written in `stats_loop`, read via HTTP getter.
6. `federation/upstream.cr:22` (`@reconnect_delay : Time::Span`) — **FP**: mutated only on `upstream.dup` before use (`upstream_store.cr:83`).
7. `config/options.cr:203` (`@tcp_keepalive : Tuple(Int32,Int32,Int32)?`) — **TP**: 24 B union overwritten in `Config#apply` on SIGHUP.
8. `mqtt/client.cr:58` (`@log : LavinMQ::Logger`) — **FP**: written only once in `initialize`.
9. `shovel/amqp_source.cr:11` (`@q : NamedTuple(...)?`) — **TP**: 24 B union written in `open_channel`/`stop` vs read in `started?`.
10. `config/options.cr:230` (`@consumer_timeout : UInt64?`) — **TP**: 16 B union overwritten in `Config#apply` on SIGHUP.
11. `amqp/channel.cr:54` (`@next_msg_props : AMQP::Properties?`) — **FP**: accessed only within single `Client#read_loop` fiber.
12. `amqp/queue/queue.cr:105` (`@consumer_timeout : UInt64?`) — **TP**: 16 B union mutated by policy vs unlocked reads.
13. `http/handler/websocket.cr:144` (`@closed : Bool?`) — **TP**: 16 B union written in `unbuffered_close` without sync.
14. `config/options.cr:407` (`@oauth_mgmt_base_url : URI?`) — **FP**: `URI` is a `class` (8 B nullable pointer).
15. `shovel/amqp_source.cr:12` (`@last_unacked : UInt64?`) — **TP**: 16 B union shared between `ack`, `stop`, and `ack_timeout_loop`.
16. `amqp/queue/queue.cr:61` (`@delivery_limit : Int64?`) — **TP**: 16 B union written under `@policy_lock`, read unlocked at lines 714/855/897/926/944.
17. `clustering/client.cr:102` (`@port : Int32?`) — **TP**: 16 B union written in `follow` vs read in `follows?`.
18. `mqtt/session.cr:62` (`@last_get_time : Time::Instant?`) — **FP**: write-only in `session.cr` (no conflicting reader observed).
19. `federation/upstream.cr:12` (`@expires : Int64?`) — **FP**: mutated only on `upstream.dup` before use.
20. `shovel/amqp_source.cr:10` (`@ch : AMQP::Client::Channel?`) — **FP**: `Channel` is a `class` (8 B nullable pointer).

### `sweep_raw.json` — `MT002_COLLECTION_RACE` (20/424: 14 TP, 6 FP)
1. `amqp/client.cr:421` (`@channels.size`) — **TP**: `read_loop` mutates `@channels` vs unlocked HTTP `channels` getter.
2. `amqp/client.cr:63` (`@channels[id]?`) — **TP**: unlocked lookup vs `read_loop` mutation.
3. `definitions_store.cr:291` (`@exchanges[]=`) — **FP**: `load_default_definitions` runs during initialization before serving.
4. `amqp/client.cr:263` (`@channels[frame.channel]?`) — **TP**: `send` reads `@channels` concurrently with `read_loop`.
5. `definitions_store.cr:68` (`@exchanges.any?`) — **TP**: unlocked iteration vs mutation.
6. `clustering/controller.cr:159` (`members.try &.includes?(@id)`) — **FP**: local yielded snapshot inside `watch_isr`.
7. `server.cr:385` (`@user_time_log.push`) — **TP**: `stats_loop` mutates `Deque` vs unlocked HTTP getter.
8. `auth/user.cr:146` (`@permissions[]=`) — **FP**: `parse_permissions` runs during JSON deserialization before publication.
9. `vhost_store.cr:44` (`@vhosts.values`) — **TP**: unlocked read vs `create`/`delete`.
10. `amqp/channel.cr:62` (`@reject_log.shift`) — **TP**: `update_rates` mutates `Deque` vs HTTP `stats_details`.
11. `vhost.cr:29` (`@deliver_get_log.shift`) — **TP**: `update_rates` mutates `Deque` vs HTTP `stats_details`.
12. `http/controller/connections.cr:58` (`params["username"]`) — **FP**: request-local route `params` `Hash`.
13. `mqtt/brokers.cr:30` (`@brokers.delete`) — **TP**: unlocked mutation vs lookup.
14. `amqp/exchange/exchange.cr:20` (`@__lavinmq_exchangeevent_observers.each`) — **TP**: `Observable` `Set` accessed unlocked.
15. `definitions_store.cr:290` (`@exchanges[]=`) — **FP**: init-only `load_default_definitions`.
16. `amqp/client.cr:44` (`@recv_oct_log.shift`) — **TP**: `update_rates` vs HTTP `stats_details`.
17. `mqtt/exchange.cr:71` (`@bindings.flat_map`) — **TP**: unlocked read vs bind/unbind.
18. `auth/user_store.cr:143` (`@users[]=`) — **FP**: init-only `load!`.
19. `server.cr:412` (`@disk_free_log.size`) — **TP**: `stats_loop` vs HTTP getter.
20. `server.cr:385` (`@sys_time_log.size`) — **TP**: `stats_loop` vs HTTP getter.

### `sweep_raw.json` — `MT007_UNGUARDED_FIELD_ACCESS` (20/40: 16 TP, 4 FP)
- **TP (16):** #1 (`queue.cr:570` `@msg_store`), #2 (`queue.cr:981` `@consumers`), #3 (`queue.cr:166` `@msg_store`), #5 (`channel.cr:746` `@unacked`), #7 (`queue.cr:272` `@consumers`), #9 (`queue.cr:810` `@consumers`), #10 (`queue.cr:574` `@msg_store`), #11 (`channel.cr:772` `@unacked`), #12 (`queue.cr:1007` `@consumers`), #13 (`queue.cr:78` `@consumers`), #14 (`queue.cr:585` `@consumers`), #15 (`queue.cr:487` `@msg_store`), #16 (`queue.cr:160` `@consumers`), #17 (`queue.cr:650` `@msg_store`), #18 (`queue.cr:571` `@msg_store`), #19 (`queue.cr:568` `@consumers`).
- **FP (4):** #4 (`client.cr:156` immutable `@socket` ref read in `read_loop`), #6 (`queue.cr:229` `start` called only from `initialize`), #8 (`client.cr:536` `close_socket` intentionally skips `@write_lock` to unblock stuck writes), #20 (`client.cr:545` immutable `@socket` ref read for timeout).

### `sweep_raw.json` — `RV001_IGNORED_FAILURE_BOOL` (20/32: 3 TP, 17 FP)
- **TP (3):** #1 (`client.cr:768` ignores `DeclareOk` send failure yet updates `@last_queue_name`), #5 (`exchange.cr:232` ignores `q.delay(msg) == false` and still reports `PublishResult::Routed`!), #6 (`channel.cr:393` `Channel#deliver : Nil` hides `@client.deliver` `false` return).
- **FP (17):** #2, #3, #8, #16, #20 (`queue.cr` `close` right before `raise ex` in `rescue MessageStore::Error`), #4 (`queue_expire_loop` `close` before `break`), #12 (`Queue#close` idempotent `delete`), #7, #9, #11, #13, #14, #15, #17, #18 (fire-and-forget `send`, which internally handles `IO::Error` by calling `close_socket`), #10 (`mqtt/session.cr:41` `get_packet` returns `false` when empty), #19 (`consumer.cr:96` `consume_get` returns `false` when empty).

### `sweep_raw.json` — `SG001_MUTATING_HASH_DEFAULT` (6/6: 2 TP, 4 FP)
- **TP (2):** #4 (`message_store.cr:38` `@acks` mutates on read, opens ack file), #5 (`mqtt/retain_store.cr:16` `@files` mutates on read, opens `File`).
- **FP (4):** #1 (`token_claim.cr:74` local), #2 (`definitions_store.cr:207` local), #3 (`definitions_store.cr:208` local), #6 (`schema.cr:97` local migration).

### `sweep_stmt.jsonl` — `MT001` (20/268: 15 TP, 5 FP)
- **TP (15):** #2, #6, #8, #12, #13, #14, #16, #20 (8 `Config#apply` ivars — 1 root cause, SIGHUP reload vs lock-free readers under `-Dpreview_mt`), #3 (`Queue#@reject_on_overflow`, asymmetric `@policy_lock`), #4 (`MQTT::Session#@client`), #5 (`Server#@rss`, HTTP reads getter though witness is same-fiber), #9 & #11 (`VHost` `rate_stats` ivars), #10 (`Server#@flow`), #18 (`Server#@mem_limit`).
- **FP (5):** #1 (`client.cr:171` vs `:175`, same-fiber `read_loop` self-conflict witness), #7 (`queue.cr:451` vs `:452`, same-method `handle_arguments`), #15 (`config.cr:350` `fresh_sni_manager` runs on unshared `dup`), #17 (`shovel/runner.cr:45` vs `:80`, single shovel fiber), #19 (`sni_config.cr:31` vs `:71`, fresh `SNIHost` before publish).

### `sweep_stmt.jsonl` — `MT002` (20/56: 16 TP, 4 FP)
- **TP (16):** #1 (`User#@tags`), #2 & #3 (`Server#@user_time_log`, `@sys_time_log`), #5, #9, #11, #13, #16, #17 (6 `VHost` `rate_stats` logs), #7 (`User#@permissions`), #8 (`UserStore#@users`), #12 (`Server#@disk_free_log`), #14 (`Queue#@deliveries`), #18 (`Server#@listeners`, concurrent TCP/UNIX accept fibers), #19 (`Shovel::Store#@shovels`), #20 (`Federation::Upstream#@ex_links` — `clear_links` vs `link`; note `dup` safety needs caller check).
- **FP (4):** #4 (`queue.cr:430` vs `:432`, same-method `handle_arguments`), #6 (`queue.cr:530` vs `:530`, same-line `close` self-conflict witness), #10 (`checksums.cr:43` vs `:57`, `restore` is init-only), #15 (`sni_config.cr:158` vs `:174`, `add_host` only runs on fresh `SNIManager`).

### `sweep_stmt.jsonl` — `MT005` (11/11: 8 TP, 3 FP under `-Dpreview_mt`; 0 TP cooperative)
- **TP under `-Dpreview_mt` (8):** #2 (`Client#@channels`), #4 (`Upstream#@q_links`), #5 (`UpstreamStore#@upstreams`), #6 (`MQTT::Broker#@clients`), #7 (`MQTT::Brokers#@brokers`), #8 (`MQTT::Client#@closed`), #9 (`Server#@listeners`), #11 (`VHostStore#@vhosts`).
- **FP (3):** #1 (`Channel#@consumers` single `read_loop` fiber), #3 (`Queue#@effective_args` `handle_arguments`), #10 (`Shovel::Runner#@state` single shovel fiber).

### `sweep_stmt.jsonl` — `MT007` (5/5: 3 TP, 2 FP)
- **TP (3):** #1 (`Channel#@unacked`, getter line is poor witness but unlocked reads exist), #3 (`Queue#@consumers` `.dup` unlocked), #4 (`Queue#@msg_store` unlocked in `message_expire_loop`).
- **FP (2):** #2 (`Client#@socket` ref read in `read_loop`), #5 (`MQTT::Client#@socket` getter decl).

### `bug_hunt.jsonl` — `BUG001` (1/1: 1 TP), `BUG002` (5/5: 0 TP, 5 FP), `BUG003` (20/31: 5 TP, 15 FP), `BUG004` (1/1: 1 TP)
- **`BUG001` TP (1):** `shovel/amqp_source.cr:82` (`delivery_tag % ack_batch_size` divides by 0 when `src-prefetch-count = 0`).
- **`BUG002` FP (5):** #1 `client.cr:706` (guarded by `&& @last_queue_name`), #2 `clustering/client.cr:94` (explicit assertion message), #3–#5 `vhost.cr:531,535,581` (all initialized in `VHost#initialize:181-183`).
- **`BUG003` TP (5):** #1 `parameters.cr:190` (`priority.to_i8`), #8 `shovel/store.cr:123` (`src-prefetch-count` `.to_u16`), #11 `deduplication.cr:69` (`x-cache-ttl` `.to_u32 || def_ttl` throws on negative `Int32`), #13 `clustering/client.cr:647` (`@password.bytesize.to_u8`), #14 `federation/upstream_store.cr:82` (`prefetch-count` `.to_u16`).
- **`BUG003` FP (15):** #2, #3, #7, #17, #18, #20 (`.bytesize`/`.size` non-negative), #4, #10 (bitmask/shift to `0..255`), #5, #6, #12 (segment `< 4 GiB`), #9 (`length <= 10_000`; negative rejected by `Bytes.new`), #15 (AMQP shortstr consumer tag), #16 (`http/controller/channels.cr:36` guarded by `unless 0 <= prefetch <= UInt16::MAX; bad_request(...)` which raises `HaltRequest`), #19 (ASCII delimiter contract).
- **`BUG004` TP (1):** `amqp/queue/queue.cr:689` (`Fiber.yield` inside `@msg_store_lock.synchronize`).

### `verify_bugs.jsonl` — `PROVEN_BUG` (20/324: 15 TP, 5 FP), `REFUTED_SAFE` (11/11), `NEEDS_TRIAGE` (5/5: 3 TP, 2 FP)
- **`PROVEN_BUG` TP (15):** #1, #3, #5, #7, #15, #17 (`VHost` `rate_stats`), #2, #4, #8, #9, #11, #19 (`Config#apply`, 1 root cause), #12 (`User#@tags`), #14 (`Channel#@unacked` asymmetric lock), #18 (`Queue#@delivery_limit` asymmetric lock).
- **`PROVEN_BUG` FP (5):** #6 (`Upstream#@msg_ttl` `dup`), #10, #16, #20 (`SNIHost` fresh before publish), #13 (`Queue#@basic_get_unacked` `close` vs `close` witness).
- **`REFUTED_SAFE` (11/11):** Identical 11 `MT005` findings above. Cooperative non-yielding interleaving refutes them, though 8/11 race under `-Dpreview_mt`.
- **`NEEDS_TRIAGE` (5/5):** Identical 5 `MT007` read-only findings above (3 TP, 2 FP).

### `VCGen` — `auto_verify_full.json` `gaps` (20/100: 6 TP, 14 FP)
- **TP (6):** #3 `clustering/client.cr:647` (`@password.bytesize.to_u8`), #5 `federation/upstream_store.cr:82` (`p.as_i.to_u16`), #10 `proxy_protocol.cr:164` (`extract_tlv` `bytes[pos, 2]` OOB), #15 `proxy_protocol.cr:177` (`extract_tlv_ssl` `bytes[pos]` OOB), #16 `shovel/store.cr:123` (`src-prefetch-count` `.to_u16`), #19 `proxy_protocol.cr:208` (`extract_address` `bytes[8, 2]` OOB).
- **FP (14):** #1 `ip_matcher.cr:37` (`times` + fixed 4B), #2 `clustering/client.cr:416` (`len` bounded by read slice), #4 `proxy_protocol.cr:189` (line 189 guarded by `while pos < bytes.size`, though adjacent lines 190–191 are real OOBs), #6 `channel.cr:772` (counter invariant), #7 `proxy_protocol.cr:46` (`Math.min`), #8 `federation/link.cr:136` (`bytesize >= 0`), #9 `client.cr:338` (unreachable with default `frame_max = 131_072`, only if admin sets `0`), #11 `client.cr:352` (`length <= msg.bodysize - pos`), #12 `bytes_token_iterator.cr:11` (ASCII contract), #13 `clustering/client.cr:152` (assertion w/ message), #14 `message_store.cr:698` (filename invariant), #17 `clustering/server.cr:164` (`skip < bytes.bytesize` and `>= 0`), #18 `proxy_protocol.cr:163` (`pos_v2 = 0xffffffff` impossible under `while pos < bytes.size`), #20 `ip_matcher.cr:140` (`target.size == network.size == mask.size` + `times`).
