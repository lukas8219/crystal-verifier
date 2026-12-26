# Precision Audit on `upstream/main` (`22e14a3b`)

Manual source-level audit of `crystal-verifier` (`1e21a04c`) findings on `cloudamqp/lavinmq` `upstream/main` (`22e14a3be8c2bf6c35dc084bc1844d863060b230`), sampling up to `20` findings per rule/category (`random.seed(42)` when `total > 20`, full census when `total <= 20`). Total audited: **`221`** findings across `16` buckets.

## Summary Table

| Bucket | Total | Sampled | TP | FP | FP Rate | Dominant FP Root Cause |
|---|---:|---:|---:|---:|---:|---|
| `RAW MT000` (`MT000_CHANNEL_ALIAS_AFTER_SEND`) | `11` | `11` | `10` | `1` | `9.1%` | `Atomic` publication in `clustering/runner.cr:111` |
| `RAW MT001` (`MT001_MULTIWORD_TEARING`) | `47` | `20` | `6` | `14` | `70.0%` | `Raft::Core` owner-lock (`5`), `SNIHost` init-only (`3`), `Config` startup/rare-reload (`6`) |
| `RAW MT002` (`MT002_COLLECTION_RACE`) | `315` | `20` | `6` | `14` | `70.0%` | HTTP local `params` Hash (`5`), `Raft::Core`/`@settle` owner-lock (`6`), single-fiber `Replication::Client#@file_digests` (`3`) |
| `RAW MT005` (`MT005_REENTRANT_HOLD_ACROSS_CALL`) | `316` | `20` | `0` | `20` | `100.0%` | Inner reentrant exit treated as unlock while outer depth >= 1 still holds `@definitions_lock` |
| `RAW MT007` (`MT007_UNGUARDED_FIELD_ACCESS`) | `32` | `20` | `13` | `7` | `35.0%` | `Atomic(Bool)` `failed?` (`3`), init-only (`1`), lock passed to callee (`1`), immutable `BoolChannel` (`1`), manifest mismatch `MQTT::Client#@write_lock` (`1`) |
| `RAW SG001` (`SG001_MUTATING_HASH_DEFAULT`) | `8` | `8` | `2` | `6` | `75.0%` | Local temporary `Hash` inside single method (`6`); only `2` instance ivars (`@files`, `@acks`) create files on `[]` |
| `RAW CH001` (`CH001_IGNORED_TRY_SEND`) | `8` | `8` | `3` | `5` | `62.5%` | Unbuffered `try_send?` paired with `ensure_*_fiber` coalescing (`5`); `3` lack `ensure_*_fiber` (`client.cr:880` = P0 `#2969`, `queue.cr:1397,1469`) |
| `RAW RV001` (`RV001_IGNORED_FAILURE_BOOL`) | `42` | `20` | `3` | `17` | `85.0%` | Harmless `false` on already-closed/deleted `send`/`close`/`delete` (`17`); `3` real protocol bugs (`client.cr:904,953,1024`) |
| `BH BUG001` (`UNCHECKED_DIV_BY_ZERO`) | `3` | `3` | `0` | `3` | `100.0%` | Interprocedural validators (`>= 1`) and `@ring.null?` constructor guard |
| `BH BUG002` (`UNCHECKED_NOT_NIL`) | `6` | `6` | `0` | `6` | `100.0%` | Intentional fail-fast `.not_nil!("...")` / lock-established invariant (`# ameba:disable Lint/NotNil`) |
| `BH BUG003` (`NARROWING_OR_SIGNED_CAST`) | `45` | `20` | `4` | `16` | `80.0%` | Safe `bytesize`/`size`/`& 0xFF`/`.clamp(...)`/guarded `channels.cr:42`; all `4` TPs are JSON `as_i.to_u16` / `as_i64.to_u64` |
| `BH BUG004` (`LOCK_HELD_ACROSS_YIELD`) | `2` | `2` | `1` | `1` | `50.0%` | `queue.cr:1232` holds `@msg_store_lock` across `Fiber.yield`; `broker_service.cr:109` startup yield |
| `VB PROVEN_BUG` (`verify-bugs`) | `288` | `20` | `9` | `11` | `55.0%` | `config.cr:295/582` macro expansion (`6/20 = 30%`), `SNIHost` init-only (`2`), `Raft::Node#@transport` pre-spawn (`1`), setter properties (`2`) |
| `VB REFUTED_SAFE` (`verify-bugs`) | `3` | `3` | `0` | `3` | `100.0%` | All 3 refute `MT005` on **actually unlocked** ivars (`@q_links`, `@metadata_username`, `@vhosts`) after only 13 states |
| `VC Tier A` (`A_external`) | `164` | `20` | `6` | `14` | `70.0%` | Unrealizable `Int32::MAX` `bytesize`, dropped constants (`packet_id_log.cr`), non-returning `not_found`, missed `== 2 \|\| == 3` / `bytes.empty?` guards |
| `VC Tier B` (`B_internal`) | `429` | `20` | `0` | `20` | `100.0%` | `rate_stats`/`_stats_resize`/`update_rates` macro boilerplate (`12/20 = 60%`) and unreachable `Int32/64::MAX` / negative OS counts |

> **Highest-signal precision rules**: `RAW MT000` (9.1% FP), `RAW MT007` (35% FP), and `VB PROVEN_BUG` (55% FP, dropping to ~35% if `config.cr` macro expansion is suppressed).
> **Highest-yield bug discovery rules despite FP rate**: `CH001` (found P0 `#2969`), `RV001` (found P0 `#2969` + `NEW-1` + `NEW-4`), and `BUG003` (found `MAN-012`, `MAN-076`, `MAN-079`, `NEW-2`, `NEW-3`).

## Bucket-by-Bucket Notes

### `RAW MT000` (`11/11`: `10` TP, `1` FP)
- **TP (`10`)**:
  - `src/lavinmq/client_listeners.cr:286,288,289` (`4` findings): `downstream` comes from `terminate_tls` (may be `OpenSSL::SSL::Socket::Server`), so spawned `IO.copy(target, downstream)` and parent `IO.copy(downstream, target)` run concurrent `SSL_write`/`SSL_read` on the same `SSL*` under `-Dpreview_mt`, and both `ensure` blocks call `.close` concurrently.
  - `src/lavinmq/clustering/etcd_runner.cr:54,58,62` (`3`), `src/lavinmq/clustering/raft/node.cr:168` (`1`), `src/lavinmq/etcd/lease.cr:17` (`1`), `src/lavinmq/shovel/store.cr:152` (`1`): mutable objects retained/returned after `spawn` without synchronization.
- **FP (`1`)**: `src/lavinmq/clustering/runner.cr:111` stores `client` into `@replication_client` (`Atomic`) and returns it without direct local mutation.

### `RAW MT001` (`20/47`: `6` TP, `14` FP)
- **TP (`6`)**: `amqp/client.cr:37,38` (`@last_recv_frame`, `@last_sent_frame`), `server.cr:308` (`@stats_system_collection_duration_seconds`), `vhost.cr:88` (`@max_connections`), `shovel/amqp_source.cr:10` (`@q`), `mqtt/packet_id_log.cr:41` (`@compacted_at`, unlocked if read cross-thread).
- **FP (`14`)**:
  - Owner-lock blindness (`5`): `raft/core.cr:97,111,120,127,130` (`Raft::Core` is confined under `Raft::Node#@core_lock`).
  - Init-time immutable (`3`): `sni_config.cr:37,42,44` (populated before listeners accept connections).
  - Config options (`6`): `config/options.cr:336,339,342,358,379,578` (`tcp_*_buffer_size` startup-only; `http_api_force_close_timeout` test-only; reloadable options lack lock but rarely change).

### `RAW MT002` (`20/315`: `6` TP, `14` FP)
- **TP (`6`)**: `vhost_store.cr:55` (`OPEN-011`), `definitions_store.cr:364` (`MAN-055`), `amqp/client.cr:57` (`MAN-035`), `federation/upstream_store.cr:87,195,206` (`MAN-063`).
- **FP (`14`)**:
  - Request-local HTTP `params` Hash (`5`): `permission_groups.cr:132,147`, `vhost-limits.cr:28`, `parameters.cr:68`, `connections.cr:62`. (Single biggest easy-win fix in `crystal-verifier`!)
  - Owner-lock blindness (`6`): `raft/core.cr:274,295,356,784,790` (`@core_lock`), `shovel/amqp_source.cr:153` (comment line 12: guarded by `@settle`).
  - Single-fiber `Replication::Client#@file_digests` (`3`): `replication/client.cr:586,627,669` (all mutations/reads occur on the `follow_loop` fiber).

### `RAW MT005` (`20/316`: `0` TP, `20` FP)
- All `20/20` sampled diagnostics point to benign expressions (`EventType::ClientDeliver.===`, `@broker_closing.get`, `bytes.bytesize`, `@log.source`, `@publish_count.add`, `io.write_bytes`, `path.to_slice`, `q.exclusive?`, etc.) running after an inner `synchronize` block exited inside `DefinitionsStore#compact!` while the outer caller still held reentrant `@definitions_lock` at depth `1` or `2`. The rule ignores remaining reentrancy depth.

### `RAW MT007` (`20/32`: `13` TP, `7` FP)
- **TP (`13`)**: `queue.cr:848,1055,1056,1058,1059,1061,1651,1673` (`@msg_store.size`/`bytesize`/`empty?` unlocked), `channel.cr:901` (`@unacked.size` after releasing `@unack_lock`, `OPEN-056`), `amqp/client.cr:152,250,597,614` (`@socket` outside `@write_lock`, relevant to TLS/shutdown races under `-Dpreview_mt`).
- **FP (`7`)**: `queue.cr:902,1139,1218` (`MessageStore#failed?` uses `Atomic(Bool)` at `message_store.cr:74-75`), `queue.cr:384` (init-time `restore_state` + `failed?`), `queue.cr:1430` (passes `@msg_store_lock` into `shift_with_lease?`), `queue.cr:277` (immutable `BoolChannel`), `mqtt/client.cr:68` (manifest declared `@write_lock`, which does not exist on `MQTT::Client`).

### `RAW SG001` (`8/8`: `2` TP latent hazard, `6` FP local-only)
- All `8` syntactically match `Hash.new { |h, k| h[k] = ... }`.
- **TP (`2`)**: `replication/client.cr:115` (`@files` creates dirs/files on `[]`) and `message_store.cr:50` (`@acks` opens/creates ack files on `[]`; currently all reads use `[]?`, so latent).
- **FP (`6`)**: `token_claim.cr:72`, `definitions.cr:175`, `definitions_store.cr:374,375,378,379` are method-local hashes never shared across fibers.

### `RAW CH001` (`8/8`: `3` TP, `5` FP/low-risk coalescing)
- **TP (`3`)**: `amqp/client.cr:880` (`OPEN-063` `#2969` P0 data loss), `queue.cr:1397` (`basic_get`), `queue.cr:1469` (`get`) — none calls `ensure_*_fiber` after dropping `try_send?`.
- **FP/low-risk (`5`)**: `delayed_exchange_queue.cr:49`, `delayed_retry_queue.cr:42`, `queue.cr:671,673,1732` immediately call `ensure_expire_fiber` or `ensure_queue_expire_fiber` (though unbuffered `Channel(Nil)` still has a narrow lost-wakeup window between fiber check and `select`).

### `RAW RV001` (`20/42`: `3` TP, `17` FP)
- **TP (`3`)**: `amqp/client.cr:904` (`declare_new_queue`, **NEW-1**), `amqp/client.cr:953` (`bind_queue`, `OPEN-063` `#2969`), `amqp/client.cr:1024` (`bind_exchange`, **NEW-4**).
- **FP (`17`)**: `Client#send` returning `false` on closed sockets (`client.cr:261,659,721,724`, `channel.cr:460,818`), `Session#close`/`delete` returning `false` when already closed/deleted (`session.cr:161,253`, `broker.cr:70,133`), `Channel#deliver` wrapper (`channel.cr:410`), `confirm_writer` (`channel.cr:365`), `receive_pubcomp` (`mqtt/client.cr:234`), `broker_service.cr:62` (cluster fallback), `bindings.cr:191`, `consumer.cr:113`, `connections.cr:75`.

### `BH BUG001` (`3/3`: `0` TP, `3` FP)
- `queue.cr:827` (`cap // mult`), `queue.cr:833` (`cap // delay`): both `mult` and `base_delay`/`cap` are validated `>= 1` by `VALIDATOR_INT*_ONE` (`queue.cr:50-52`), `parameters.cr:268-271`, and `queue.cr:637`.
- `stat_log.cr:136` (`@head % @capacity`): guarded by `@ring.null?` (`:132`).

### `BH BUG002` (`6/6`: `0` TP, `6` FP)
- `replication/client.cr:48` and `vhost.cr:729,733,737,801` are intentional fail-fast `.not_nil!("...")` guards; `mqtt/session.cr:629` is invariant under `@msg_store_lock` + prior `reserve` (marked `# ameba:disable Lint/NotNil`).

### `BH BUG003` (`20/45`: `4` TP, `16` FP)
- **TP (`4`)**: `shovel/store.cr:135` (`src-prefetch-count` `as_i.to_u16`, **NEW-2**), `federation/upstream_store.cr:52,224` (`prefetch-count` `as_i.to_u16`, **NEW-2**), `queue.cr:623` (`consumer-timeout` `value.as_i64.to_u64`).
- **FP (`16`)**: `bytesize`/`size` non-negative (`transport.cr:347`, `stream_message_store.cr:254`, `storage.cr:74`, `exchanges.cr:147`, `retain_store.cr:154`, `mqtt/exchange.cr:30`), local guards missed (`retain_store.cr:156` `size > 1`, `channels.cr:45` `0 <= prefetch <= UInt16::MAX`, `raft/core.cr:847` `keep < 0`, `queue.cr:796` `.clamp(0_i64, UInt32::MAX)`), bitmask (`ip_matcher.cr:111` `& 0xFF`), bounded segment offsets (`message_store.cr:154,223,559`, `delayed_message_store.cr:42`), PEM size (`jwks_fetcher.cr:246`).

### `BH BUG004` (`2/2`: `1` TP, `1` FP/low)
- **TP (`1`)**: `queue.cr:1232` calls `Fiber.yield` every 16,384 drops while holding `@msg_store_lock` (blocks competing queue mutations while yielded).
- **FP/low (`1`)**: `broker_service.cr:109` calls `Fiber.yield` at the end of startup inside `@lock`.

### `VB PROVEN_BUG` (`20/288`: `9` TP, `11` FP)
- **TP (`9`)**: `mfile.cr:230` (`@pos`), `mqtt/session.cr:142` (`@packet_id_log`), `mqtt/session.cr:638` (`@batch`), `shovel/amqp_source.cr:243` (`@prefetch`), `federation/upstream.cr:56` (`@ex_links`), `server.cr:162` (`@user_time_log`), `queue.cr:714` (`@deduper`), `mqtt/session.cr:505` (`@subscriptions`), `server.cr:223` (`@stats_rates_collection_duration_seconds`).
- **FP (`11`)**: `config.cr:295/582` macro loop (`6/20`: `#1,#2,#9,#14,#17,#19`), `sni_config.cr:29,18` init-only (`2`), `raft/node.cr:168` pre-spawn init (`1`), property setter noise (`replication/client.cr:130`, `federation/upstream.cr:15`).

### `VB REFUTED_SAFE` (`3/3`: `0` TP, `3` FP / unsound refutations)
- All `3` (`Federation::Upstream#@q_links`, `MQTT::Session#@metadata_username`, `VHostStore#@vhosts`) actually have **no lock** and correspond to `MT005` findings refuted after `13` states — notably `@q_links` (`MAN-062`) and `@vhosts` (`OPEN-011`) are confirmed real `MT002` `PROVEN_BUG` races!

### `VC Tier A` (`20/164`: `6` TP, `14` FP)
- **TP (`6`)**: `queue.cr:623` (`consumer-timeout` `as_i64.to_u64`), `raft/core.cr:531` (`prev_index + entries.size`, `MAN-027`), `mfile.cr:367` (`skip`, `MAN-016`), `mfile.cr:354` (`seek`, `MAN-016`), `replication/client.cr:819` (`@password.bytesize.to_u8` — validated for builtin backend in `config.cr:159`, unvalidated if written directly to etcd), `message_store.cr:205` (`@size -= 1` relies on external invariant).
- **FP (`14`)**: `exchange.cr:45` safe `self.as(Exchange)` cast, `message.cr:44,156` unrealizable `Int32::MAX` string sizes (`4` hits), `packet_id_log.cr:146,147,250,257` dropped constants `RECORD_SIZE`/`PUBLISH_SENT_SIZE` (`4` hits), `queues.cr:27` non-returning `not_found`, `min_heap.cr:54,57` negative `right`/`idx` counterexamples, `raft/messages.cr:115` missed `bytes.empty?` guard, `token_claim.cr:137` missed `parts.size == 2 || parts.size == 3` guard.

### `VC Tier B` (`20/429`: `0` TP, `20` FP)
- `12/20` (`60%`) come from `rate_stats` / `_stats_resize` / `update_rates` macro boilerplate (`vhost.cr:39`, `channel.cr:82`, `queue.cr:25`, `mqtt/session.cr:30`, `mqtt/client.cr:81`, `amqp/client.cr:39`).
- Remaining `8/20` are unreachable `Int32/64::MAX`/`UInt32::MAX` or negative OS counters (`channel.cr:716,1011`, `persister.cr:282`, `message_store.cr:989`, `raft/core.cr:794,849`, `mfile.cr:132`, `raft/transport.cr:192`).
