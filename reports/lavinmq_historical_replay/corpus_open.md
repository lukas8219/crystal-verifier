# Open & Manual Audit Bug Corpus (`main` @ `22e14a3b`)

Harvested read-only from GitHub (`cloudamqp/lavinmq` open issues and `lukas8219/lavinmq` `#2`, `#4`–`#16`, plus closed `#1` reconciliation) and cross-checked against `/home/antigravity/lukas8219/lavinmq` `main` (`22e14a3be8c2bf6c35dc084bc1844d863060b230`). Every entry has `pre_fix_tag = "main"` and `fixed_in_tag = null` (fixes on fork branch `audit-triage-fixes` are unmerged on `upstream/main`).

## 1. Headline Counts & Reconciliation

| Funnel Stage | Count | Notes |
|---|---:|---|
| `cloudamqp/lavinmq` open items (`state=open`) | 250 | 91 PRs filtered out |
| `cloudamqp/lavinmq` open issues (issues only) | 159 | All 159 individually classified |
| — Excluded non-bug features / UI / enhancements / ideas | 76 | See Section 4 |
| — Excluded borderline / design / umbrella / docs | 14 | Itemized in Section 4 |
| — Excluded already fixed on `main` (`22e14a3b`) | 7 | Verified directly in `src/` (Section 4) |
| **Included upstream open bug issues** | **62** | Includes `#2969` and `#2967` |
| **Upstream JSONL entries (`OPEN-001`..`OPEN-063`)** | **63** | `#2967` split into 2 distinct root-cause entries (`OPEN-061` = `bug02`, `OPEN-062` = `bug03`) |
| `lukas8219/lavinmq` raw manual findings (`#2`: 16 + `#4`–`#15`: 12 + `#16`: 89) | 117 | `#4`–`#15` are 100% subsets of `#16` (`16 + 89 = 105`) |
| — Cross-issue overlaps inside fork (`#4`–`#15` in `#16`) | -12 | Preserved in `refs` |
| — Overlap inside fork (`#2` `bug15` = `#16` `AMQP-MT-04`) | -1 | Kept once as `MAN-037` with both `refs` |
| — Overlap inside fork (`#2` `bug14` negative `x-cache-ttl` ⊂ `#16` `AMQP-D1`) | 0* | Split cleanly: `MAN-012` (`bug14`), `MAN-041` (`AMQP-D1` remaining 2 items) |
| — Overlap with upstream open `#2967` (`#2` `bug02` + `bug03`) | -2 | Merged into `OPEN-061` and `OPEN-062` with both `refs` |
| — Overlap with upstream open (`#16` `AMQP-MT-05` = `#2085`, `CA-MT-05` = `#2141`, `AMQP-MT-03` = `#2931`+`#2932`) | -3 | Merged into `OPEN-008`, `OPEN-011`, `OPEN-056`, `OPEN-057` with both `refs` |
| **Unique manual JSONL entries (`MAN-001`..`MAN-099`)** | **99** | 13 from `#2` + 86 remaining from `#16` |
| **Total deduplicated corpus (`corpus_open.jsonl`)** | **162** | **155** `is_crystal_scope=true`, **7** `is_crystal_scope=false` |

> **Key Denominator Note:** `cloudamqp/lavinmq#2967` covers both `bug02` and `bug03` from `lukas8219/lavinmq#2`, and `lukas8219/lavinmq#16` overlaps 3 upstream open issues (`#2085`, `#2141`, `#2931`/`#2932`). Without splitting `#2967`, `OPEN` would be `62` issues (`63` bug rows). Also note `AMQP-D1` (`MAN-041`) retains the 2 non-`bug14` items (`StreamOffset.from_int` and `find_cc_queues`).

## 2. Breakdown by Severity, Mode (ST/MT), Scope, and Submodule

### By Severity (Strict P0–P4 Rubric)
| Severity | `upstream_open` | `manual_fork_audit` | Total |
|---|---:|---:|---:|
| `P0` | 7 | 1 | **8** |
| `P1` | 18 | 18 | **36** |
| `P2` | 28 | 52 | **80** |
| `P3` | 10 | 24 | **34** |
| `P4` | 0 | 4 | **4** |
| **Total** | **63** | **99** | **162** |

### By Concurrency Mode (ST vs MT)
| Mode | `upstream_open` | `manual_fork_audit` | Total |
|---|---:|---:|---:|
| `ST` | 58 | 68 | **126** |
| `MT` | 5 | 30 | **35** |
| `ST+MT` | 0 | 1 | **1** |

### By `is_crystal_scope`
| Scope | `upstream_open` | `manual_fork_audit` | Total |
|---|---:|---:|---:|
| `true` (Crystal `src/`) | 57 | 98 | **155** |
| `false` (JS/CSS/OpenAPI/RPM/external shard) | 6 | 1 | **7** |

### By Submodule
| Submodule | `upstream_open` | `manual_fork_audit` | Total |
|---|---:|---:|---:|
| `amqp_client_channel` | 17 | 10 | **27** |
| `auth_vhost` | 3 | 14 | **17** |
| `clustering_other` | 4 | 2 | **6** |
| `dead_lettering` | 0 | 4 | **4** |
| `definitions` | 2 | 1 | **3** |
| `federation_shovel` | 7 | 11 | **18** |
| `http_mgmt` | 9 | 22 | **31** |
| `mqtt` | 2 | 6 | **8** |
| `other` | 1 | 3 | **4** |
| `queue_lifecycle` | 11 | 4 | **15** |
| `raft_replication` | 2 | 13 | **15** |
| `storage` | 5 | 9 | **14** |

### Severity Adjustments vs. Issue-Stated Priority

On `main` (`22e14a3b`), `Fiber::ExecutionContext.default` runs with `Parallel` capacity `1` (only `Persister`, `Raft::Node`, and `Etcd::Lease` spawn separate OS threads). Under the strict rubric, MT races that require `Parallel(>1)` (tracked upstream in `#2762`) are adjusted from `P1` to `P2` ("real bug or MT race under uncommon but plausible operational triggers"). All adjustments:

| ID | Ref | Issue-Stated | Rubric | Reason |
|---|---|---|---|---|
| `OPEN-008` | `cloudamqp/lavinmq#2085` | P1 (in #16 AMQP-MT-05) | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `OPEN-011` | `cloudamqp/lavinmq#2141` | P1 (in #16 CA-MT-05) | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `OPEN-056` | `cloudamqp/lavinmq#2931` | P1 (in #16 AMQP-MT-03) | `P2` | Adjusted P1->P2 per strict rubric: MT race requiring concurrent deliver/ack with global prefetch. |
| `OPEN-057` | `cloudamqp/lavinmq#2932` | P1 (in #16 AMQP-MT-03) | `P2` | Adjusted P1->P2 per strict rubric: MT race during concurrent HTTP unacked listing and traffic. |
| `MAN-006` | `lukas8219/lavinmq#2 (bug08)` | P1 [MT] | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-008` | `lukas8219/lavinmq#2 (bug10)` | P1 [MT] | `P2` | Adjusted P1->P2 per strict rubric: latent / narrow cross-thread race (note `@size` reads span `Persister` and `Replication::Server` threads). |
| `MAN-011` | `lukas8219/lavinmq#2 (bug13)` | P1 [MT] | `P2` | Adjusted P1->P2 per strict rubric: requires concurrent purge/error/MT interleaving. |
| `MAN-013` | `lukas8219/lavinmq#2 (bug16)` | P1 [MT] | `P2` | Adjusted P1->P2 per strict rubric: unreachable on `main`'s `Parallel(1)` default scheduler; blocker for `Parallel(>1)`. |
| `MAN-035` | `lukas8219/lavinmq#16 (AMQP-MT-01)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-036` | `lukas8219/lavinmq#16 (AMQP-MT-02)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-037` | `lukas8219/lavinmq#16 (AMQP-MT-04)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-043` | `lukas8219/lavinmq#16 (CA-MT-01)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-044` | `lukas8219/lavinmq#16 (CA-MT-02)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-045` | `lukas8219/lavinmq#16 (CA-MT-03)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-046` | `lukas8219/lavinmq#16 (CA-MT-10)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-055` | `lukas8219/lavinmq#16 (CA-MT-04)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-056` | `lukas8219/lavinmq#16 (CA-MT-06)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-057` | `lukas8219/lavinmq#16 (CA-MT-07)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-058` | `lukas8219/lavinmq#16 (CA-MT-08)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-059` | `lukas8219/lavinmq#16 (CA-MT-09)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler (non-atomic write is ST durability issue). |
| `MAN-062` | `lukas8219/lavinmq#16 (FED-MT-01)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-063` | `lukas8219/lavinmq#16 (FED-MT-02)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |
| `MAN-096` | `lukas8219/lavinmq#16 (SHV-MT-01)` | P1 | `P2` | Adjusted P1->P2 per strict rubric: latent MT race under `Parallel(1)` default scheduler. |

## 3. Closed Issue `lukas8219/lavinmq#1` Reconciliation

`lukas8219/lavinmq#1` is closed with owner comment: *"Consolidated unique findings into #2."* All 7 items accounted for:

| `#1` Item | Disposition |
|---|---|
| 1. `RingConsistentHasher#get` wrap-around (`@ring.first.last`) | Excluded as dup of `cloudamqp/lavinmq#2866` (`OPEN-049`) |
| 2. `Deduper#dedup_ttl` negative `x-cache-ttl` & `MemoryCache#insert` premature eviction | Merged into `#2` (`bug14` → `MAN-012`) |
| 3. `ConsumerOffsets.trim_to_size` `IndexError` when `max_size <= 0` | **Excluded** from `#2`/`#16` and corpus: sole caller (`consumer_offsets.cr:89`) passes constant positive `MAX_FILE_SIZE - MAX_ENTRY_SIZE`, making `max_size <= 0` unreachable except via direct API call (P4). Still unguarded on `main` (`consumer_offsets.cr:152-164`). |
| 4. `@timestamp` backpatch vs `Follower#already_synced` | Merged into `#2` (`bug07` → `MAN-005`) |
| 5. Mutual AB-BA deadlock in Dead-Lettering under reentrant `@msg_store_lock` | **Excluded** from `#2` as covered by open **PR** `cloudamqp/lavinmq#2396` (not an open issue). Still present on `main` (`queue.cr:1330-1375`). |
| 6. `AMQP::Consumer#@unacked` vs `@has_capacity` lost-wakeup race | Merged into `#2` (`bug15`) & `#16` (`AMQP-MT-04` → `MAN-037`) |
| 7. OpenSSL concurrent `SSL_read`/`SSL_write` on `OpenSSL::SSL::Socket` | Merged into `#2` (`bug16` → `MAN-013`) |

## 4. Excluded `cloudamqp/lavinmq` Open Issues

### Already Fixed on `main` (`22e14a3b`) — 7 issues
| Issue | Reason |
|---|---|
| `#1543` | SNIHost#build_tls_contexts builds TLS contexts eagerly on reload (not lazy); remaining SNIManager Hash race is tracked separately as MAN-057 (`CA-MT-07`). |
| `#2066` | `StreamReader` no longer exists on `main`; HTTP stream reads now go through `Stream#each_from` / `read_next(cursor)` with segment leasing. |
| `#2067` | `MQTT::Session#@unacked` Hash no longer exists on `main`; replaced by `@unacked_count` atomic + `PacketIdLog`. |
| `#2314` | Fixed on `main`: `MQTT::Client#receive_qos2_publish` (`src/lavinmq/mqtt/client.cr:284-285,432-450`) replies with `PubRec`. |
| `#2315` | Fixed on `main`: `MQTT::Exchange#publish` (`src/lavinmq/mqtt/exchange.cr:37`) sets `delivery_mode = Math.min(packet.qos, qos)`. |
| `#2499` | Fixed on `main`: `Replication::Client#on_trust` (`src/lavinmq/clustering/replication/client.cr:136-142,227`) + `runner.cr:108` (`service.trust`). |
| `#2938` | Fixed on `main`: `ClientListeners` (`src/lavinmq/client_listeners.cr:89`) passes `backlog: AcceptLoop::BACKLOG` (`4096`) to `UNIXServer.new`. |

### Borderline / Design / Umbrella / Docs — 14 issues
| Issue | Reason |
|---|---|
| `#1203` | Enhancement: expose actual UNIX socket path instead of `ConnectionInfo.local`. |
| `#1256` | Not a bug / docs: maintainer confirmed 401 on HTTP API without a tag is expected (user still works for AMQP). |
| `#1741` | Question / perf optimization: truncating temp `next msg file` ('Or, maybe no action is needed at all'). |
| `#1777` | Enhancement / perf PR-style issue: non-blocking follower action sending. |
| `#1778` | Enhancement / startup polish: defer follower proxy startup until after initial sync (reduces log noise). |
| `#1812` | Design debate: maintainer confirmed increasing prefetch via HTTP API was intentional in PR #1033. |
| `#2058` | Feature / RabbitMQ-parity refactor: optional shovel destination & stricter config validation. |
| `#2064` | UX default change request: default data dir to `./data` instead of `/var/lib/lavinmq`. |
| `#2331` | Performance follow-up: replace `syncfs` in `tx.commit` with per-file `msync` ('Not urgent'). |
| `#2547` | Performance follow-up: fewer WebSocket frames per AMQP delivery ('nothing is broken'). |
| `#2823` | Umbrella tracking issue: persist in-memory state (duplicates #1911 & #2855 + dedup/`x-expires` feature requests). |
| `#2824` | Design question / feature: persist/replicate stats & rate counters ('fine to decide that it will stay in memory'). |
| `#2845` | Feature / perf redesign: single meta file format for write segment startup speedup. |
| `#2850` | Documentation (`documentation` label): release note for streams paused on 2.11 (already noted in 2.12.0 release notes). |

### Non-Bug Features / UI Enhancements / Ideas / Tooling — 76 issues
`#246`, `#569`, `#902`, `#961`, `#993`, `#1006`, `#1011`, `#1070`, `#1097`, `#1137`, `#1141`, `#1147`, `#1149`, `#1190`, `#1196`, `#1222`, `#1239`, `#1264`, `#1285`, `#1291`, `#1293`, `#1308`, `#1312`, `#1328`, `#1350`, `#1351`, `#1422`, `#1425`, `#1453`, `#1538`, `#1541`, `#1542`, `#1602`, `#1633`, `#1688`, `#1706`, `#1715`, `#1728`, `#1750`, `#1770`, `#1775`, `#1776`, `#1782`, `#1784`, `#1789`, `#1797`, `#1835`, `#1861`, `#1914`, `#1927`, `#1949`, `#2021`, `#2022`, `#2023`, `#2048`, `#2050`, `#2158`, `#2208`, `#2231`, `#2251`, `#2253`, `#2294`, `#2378`, `#2379`, `#2433`, `#2480`, `#2518`, `#2624`, `#2734`, `#2743`, `#2751`, `#2759`, `#2770`, `#2844`, `#2927`, `#2950`

## 5. Note on `lukas8219/lavinmq#16` `C2` & External PR Cross-References

- `C2` (`src/lavinmq/http/control_socket.cr:146`) was reverted in Wave 2 of `audit-triage-fixes` after confirming `lavinmqctl/cli.cr:772` intentionally encodes with `URI.encode_www_form` — **not a bug** and excluded from the 89 items in `#16`.
- `#2930`, `#2931`, `#2932`, `#2933` state `Fixed by #2804` (open unmerged PR); all four remain unfixed on `main` (`22e14a3b`) and are included.
- `#2493` (race 1 fixed in `#2528`), `#2533` (store lock fixed in `#2531`), and `#2732` (release-loop fixed in `#2781`) each retain a verified unfixed bug on `main` and are included with their remaining scope.
- `#2816` has a comment stating `Fixed by #2778`, but `src/lavinmq/clustering/etcd_runner.cr:112-114` still calls `run_leader_lost_hook` (async `spawn`) followed immediately by `exit 3` with no yield, so `#2816` is included.
- `#2817` has a comment stating `Fixed by #2778`, but `src/lavinmq/etcd.cr:344-345` still calls `exit 5` immediately on connect failure, so `#2817` is included.
- `is_crystal_scope = false` (7 entries total): `#405` (OpenAPI YAML), `#889`, `#1908`, `#2137`, `#2269` (Management UI JS/CSS), `#2857` (el9 RPM spec), and `MQ-SHARD-01` (external `mqtt-protocol` shard).

## 6. Full Corpus Table (`corpus_open.jsonl`)

| ID | Source | Primary Ref | Sev | Mode | Submodule | Scope | Summary |
|---|---|---|---|---|---|---|---|
| `OPEN-001` | `upstream_open` | `cloudamqp/lavinmq#405` | `P3` | `ST` | `http_mgmt` | `no` | Generated Management API OpenAPI document fails Swagger validation (missing `items` and schema errors). |
| `OPEN-002` | `upstream_open` | `cloudamqp/lavinmq#889` | `P3` | `ST` | `http_mgmt` | `no` | Management UI displays raw `[object Object]` error instead of graceful deleted-entity message on 404. |
| `OPEN-003` | `upstream_open` | `cloudamqp/lavinmq#1738` | `P1` | `ST` | `federation_shovel` | `yes` | HTTP shovel destinations do not validate resolved IPs against loopback/private/link-local ranges, allowing SSRF by policymakers. |
| `OPEN-004` | `upstream_open` | `cloudamqp/lavinmq#1781` | `P2` | `ST` | `queue_lifecycle` | `yes` | `x-delay` values > `UInt32::MAX` fail `.to_u32` and rescue silently to `0u32`, causing immediate delivery. |
| `OPEN-005` | `upstream_open` | `cloudamqp/lavinmq#1788` | `P3` | `ST` | `amqp_client_channel` | `yes` | Exchange-to-exchange and alternate-exchange routing bypass destination `publish()`, leaving destination exchange metrics at zero. |
| `OPEN-006` | `upstream_open` | `cloudamqp/lavinmq#1908` | `P3` | `ST` | `http_mgmt` | `no` | Pure-CSS tooltips overflow viewport horizontally on views narrower than ~1260px. |
| `OPEN-007` | `upstream_open` | `cloudamqp/lavinmq#1911` | `P2` | `ST` | `queue_lifecycle` | `yes` | `MessageStore#@requeued` and `Queue#@deliveries` are memory-only, resetting `redelivered` and `x-delivery-count` across restart. |
| `OPEN-008` | `upstream_open` | `cloudamqp/lavinmq#2085` | `P2` | `MT` | `queue_lifecycle` | `yes` | `MessageStore#@size` is read unlocked in `should_start_expire_fiber?` and `empty?` (and `StreamMessageStore` doesn't sync `@empty`). Latent on `Parallel(1)`. |
| `OPEN-009` | `upstream_open` | `cloudamqp/lavinmq#2086` | `P2` | `MT` | `queue_lifecycle` | `yes` | `ensure_expire_fiber` checks `!closed?` outside `@msg_store_lock`, letting `MessageStore::ClosedError` escape on concurrent close. Latent on `Parallel(1)`. |
| `OPEN-010` | `upstream_open` | `cloudamqp/lavinmq#2137` | `P3` | `ST` | `http_mgmt` | `no` | Column selector popover rows wrap over themselves on mobile viewports due to `form label>span` overlap. |
| `OPEN-011` | `upstream_open` | `cloudamqp/lavinmq#2141` | `P2` | `MT` | `auth_vhost` | `yes` | `VHostStore` guards only `@save_lock`, leaving `@vhosts` Hash unsynchronized across reads and mutations. Latent on `Parallel(1)`. |
| `OPEN-012` | `upstream_open` | `cloudamqp/lavinmq#2151` | `P1` | `ST` | `clustering_other` | `yes` | Leader etcd lease keepalive only checks network while `syncfs` blocks in D-state on a stalled disk, leaving a zombie leader with hung confirms. |
| `OPEN-013` | `upstream_open` | `cloudamqp/lavinmq#2269` | `P3` | `ST` | `http_mgmt` | `no` | Management UI channel close button has no confirm dialog, no success toast, and unhandled 404/403 promise rejections. |
| `OPEN-014` | `upstream_open` | `cloudamqp/lavinmq#2300` | `P1` | `ST` | `amqp_client_channel` | `yes` | `ConsistentHashExchange#stage_arguments` replaces `@hasher` with an empty instance whenever `x-algorithm` is set during any vhost policy change, breaking all routing. |
| `OPEN-015` | `upstream_open` | `cloudamqp/lavinmq#2301` | `P2` | `ST` | `amqp_client_channel` | `yes` | Headers exchange checks `@args_empty` for header-less messages but runs `@pairs.all?` when headers exist, so `{x-match: all}` skips empty headers yet matches unrelated headers. |
| `OPEN-016` | `upstream_open` | `cloudamqp/lavinmq#2302` | `P3` | `ST` | `amqp_client_channel` | `yes` | Headers exchange bindings omitting `x-match` inherit an exchange-level `x-match` argument instead of AMQP 0-9-1 default `all`. |
| `OPEN-017` | `upstream_open` | `cloudamqp/lavinmq#2310` | `P2` | `ST` | `amqp_client_channel` | `yes` | `RkIterator` drops trailing empty word after `.` while `String#split` keeps it on binding keys, so routing keys ending in `.` never match. |
| `OPEN-018` | `upstream_open` | `cloudamqp/lavinmq#2493` | `P0` | `ST` | `raft_replication` | `yes` | `Checksums#restore` truncates the open `@checksum_file` fd (potentially unlinked after `#store` rename) instead of reopening by path, leaving stale hashes so a killed leader rejoins with zero-padded segments and loses confirmed messages. |
| `OPEN-019` | `upstream_open` | `cloudamqp/lavinmq#2533` | `P2` | `ST` | `federation_shovel` | `yes` | Deleting a federation upstream-set parameter does not re-run policies, leaving plain-entry federation links running (store-lock window fixed in #2531). |
| `OPEN-020` | `upstream_open` | `cloudamqp/lavinmq#2537` | `P2` | `ST` | `auth_vhost` | `yes` | Each HTTP user/permission mutation rewrites and fsyncs the entire `users.json`, causing O(N²) I/O and long GC pauses during bulk creation. |
| `OPEN-021` | `upstream_open` | `cloudamqp/lavinmq#2543` | `P2` | `ST` | `federation_shovel` | `yes` | Federation checks only `x-received-from` length against `max-hops` with no visited `(broker, vhost)` check, duplicating messages in loops when `max-hops` exceeds topology distance. |
| `OPEN-022` | `upstream_open` | `cloudamqp/lavinmq#2592` | `P2` | `ST` | `auth_vhost` | `yes` | Deleting a user (or dropping its vhost permissions) does not close existing AMQP/MQTT connections owned by that user. |
| `OPEN-023` | `upstream_open` | `cloudamqp/lavinmq#2643` | `P1` | `ST` | `federation_shovel` | `yes` | Federation acks upstream before the downstream copy is durable even in `on-confirm` mode, risking loss on power cut after upstream segment unlink. |
| `OPEN-024` | `upstream_open` | `cloudamqp/lavinmq#2647` | `P1` | `ST` | `storage` | `yes` | Ack of a moved message (DLX/delayed/retry) is written immediately into mmap ack file without waiting for the destination copy's persister drain, risking loss on power cut. |
| `OPEN-025` | `upstream_open` | `cloudamqp/lavinmq#2649` | `P1` | `ST` | `storage` | `yes` | Legacy priority queue migration deletes old segments before syncing per-priority sub-stores (power-loss data loss) and refuses to resume after mid-migration crash. |
| `OPEN-026` | `upstream_open` | `cloudamqp/lavinmq#2653` | `P1` | `ST` | `raft_replication` | `yes` | `Server#stop`/`#close` closes `@persister` before `@vhosts`, so shutdown segment unlinks replicate to followers without syncing moved copies first. |
| `OPEN-027` | `upstream_open` | `cloudamqp/lavinmq#2665` | `P0` | `ST` | `storage` | `yes` | When `x-max-age` or `x-max-length` retention drops all segments except the active one, restart renumbers stream offsets starting at 1 again. |
| `OPEN-028` | `upstream_open` | `cloudamqp/lavinmq#2719` | `P2` | `ST` | `federation_shovel` | `yes` | `Runner#halt` stops the source before destination confirms are processed, requeueing already-delivered messages on pause. |
| `OPEN-029` | `upstream_open` | `cloudamqp/lavinmq#2732` | `P2` | `ST` | `queue_lifecycle` | `yes` | If `DelayedRetryQueue.create` fails at queue start, the error is logged with no retry path until broker restart (release-loop half fixed by #2781). |
| `OPEN-030` | `upstream_open` | `cloudamqp/lavinmq#2736` | `P1` | `ST` | `amqp_client_channel` | `yes` | Without `TCP_NOTSENT_LOWAT`, `tcp_send_timeout` disconnects slow readers still making progress (<~90 KB/s), and `rescue IO::TimeoutError` is shadowed by `rescue IO::Error`. |
| `OPEN-031` | `upstream_open` | `cloudamqp/lavinmq#2750` | `P1` | `ST` | `clustering_other` | `yes` | After leader failover, a follower occasionally never switches leaders and retries the dead leader indefinitely (likely stalled `/v3/election/observe` stream). |
| `OPEN-032` | `upstream_open` | `cloudamqp/lavinmq#2775` | `P3` | `ST` | `http_mgmt` | `yes` | Requeued redeliveries only increment `redeliver` and are omitted from `lavinmq_detailed_vhost_messages_delivered_total`. |
| `OPEN-033` | `upstream_open` | `cloudamqp/lavinmq#2790` | `P2` | `ST` | `amqp_client_channel` | `yes` | `Connection.CloseOk` is sent before exclusive queues are deleted in `cleanup`, causing `405 RESOURCE_LOCKED` on immediate reconnect/redeclare. |
| `OPEN-034` | `upstream_open` | `cloudamqp/lavinmq#2795` | `P1` | `ST` | `amqp_client_channel` | `yes` | `AMQP::Client#flush` lacks `rescue IO::TimeoutError` / `close_socket`, leaving a timed-out consumer stalled or resending partially flushed bytes as a corrupt frame stream. |
| `OPEN-035` | `upstream_open` | `cloudamqp/lavinmq#2801` | `P1` | `ST` | `amqp_client_channel` | `yes` | `check_consumer_timeout` sends `Channel::Close` without closing the channel broker-side, leaving unacked messages held and emitting repeated `Channel::Close` frames. |
| `OPEN-036` | `upstream_open` | `cloudamqp/lavinmq#2807` | `P1` | `ST` | `federation_shovel` | `yes` | Exchange federation names upstream queues with `System.hostname`, causing a new leader after failover to declare a separate queue and orphan/duplicate buffered messages. |
| `OPEN-037` | `upstream_open` | `cloudamqp/lavinmq#2808` | `P2` | `ST` | `federation_shovel` | `yes` | `VHost#delete` calls `stop_all` via `VHost#close`, leaving exchange federation queues and exchanges orphaned on the upstream broker. |
| `OPEN-038` | `upstream_open` | `cloudamqp/lavinmq#2812` | `P1` | `ST` | `amqp_client_channel` | `yes` | In TX mode, `basic.ack(0, multiple: true)` records the last unacked tag, so prior acks of that tag skip earlier deliveries or raise `BUG: Delivery tag not found` (541). |
| `OPEN-039` | `upstream_open` | `cloudamqp/lavinmq#2814` | `P2` | `ST` | `http_mgmt` | `yes` | `StreamConsumer#deliver_loop` overrides `Consumer` without calling `Channel#increment_deliver_count`, leaving channel/vhost/overview stream delivery stats at 0. |
| `OPEN-040` | `upstream_open` | `cloudamqp/lavinmq#2816` | `P2` | `ST` | `clustering_other` | `yes` | `run_leader_lost_hook` spawns a fiber then immediately calls `exit 3` with no yield, so `on_leader_lost` never runs on etcd lease loss (still present on main despite comment referencing #2778). |
| `OPEN-041` | `upstream_open` | `cloudamqp/lavinmq#2817` | `P1` | `ST` | `clustering_other` | `yes` | `Etcd#connect` exits 5 immediately with no retry and `with_tcp` does not retry `IO::EOFError`, so a brief local etcd member restart restarts LavinMQ. |
| `OPEN-042` | `upstream_open` | `cloudamqp/lavinmq#2819` | `P2` | `ST` | `queue_lifecycle` | `yes` | Delayed exchange delivers ~7% of messages 1–4 ms before their configured `x-delay` expires. |
| `OPEN-043` | `upstream_open` | `cloudamqp/lavinmq#2831` | `P1` | `ST` | `storage` | `yes` | Segment rollover failure raises plain `File::Error` instead of `MessageStore::Error`, closing the publisher connection and losing pending confirms. |
| `OPEN-044` | `upstream_open` | `cloudamqp/lavinmq#2853` | `P2` | `ST` | `http_mgmt` | `yes` | Unpaginated `GET /api/queues` silently truncates at `MAX_PAGE_SIZE` (10,000) with HTTP 200 and only a server WARN log. |
| `OPEN-045` | `upstream_open` | `cloudamqp/lavinmq#2854` | `P1` | `ST` | `definitions` | `yes` | Importing definitions with a disallowed operator-policy key returns HTTP 500 and leaves a partial in-memory/on-disk import (and crashes startup loader). |
| `OPEN-046` | `upstream_open` | `cloudamqp/lavinmq#2855` | `P2` | `ST` | `mqtt` | `yes` | QoS 1 messages redelivered after a broker restart omit the MQTT 3.1.1 DUP flag because redelivery state is in-memory only. |
| `OPEN-047` | `upstream_open` | `cloudamqp/lavinmq#2857` | `P3` | `ST` | `other` | `no` | el9 RPM `%sysusers_create_compat` expands empty `%pre`, leaving no `lavinmq` user when installed without a running systemd. |
| `OPEN-048` | `upstream_open` | `cloudamqp/lavinmq#2865` | `P2` | `ST` | `queue_lifecycle` | `yes` | `GISFilter.to_float64` accepts only `Int32`/`Int64`/`Float32`/`Float64`, rejecting valid `Int8`/`Int16`/unsigned coordinates from clients like amqplib. |
| `OPEN-049` | `upstream_open` | `cloudamqp/lavinmq#2866` | `P2` | `ST` | `amqp_client_channel` | `yes` | `RingConsistentHasher#get` wraps around to `@ring.first.last` (insertion order) instead of `@ring[@sorted_keys.first]`, and adds only `weight` ring points. |
| `OPEN-050` | `upstream_open` | `cloudamqp/lavinmq#2896` | `P0` | `ST` | `queue_lifecycle` | `yes` | `Queue#publish_internal` inserts into `@deduper` before checking `reject_on_overflow?`, so retrying a nacked message confirms and drops it as a duplicate. |
| `OPEN-051` | `upstream_open` | `cloudamqp/lavinmq#2897` | `P1` | `ST` | `http_mgmt` | `yes` | HTTP `DELETE /api/queues/:vhost/:name` checks `if-unused` but ignores `if-empty=true`, deleting non-empty queues and their messages. |
| `OPEN-052` | `upstream_open` | `cloudamqp/lavinmq#2898` | `P0` | `ST` | `mqtt` | `yes` | Duplicate `CONNECT` packet raises `"received unexpected packet: #{packet}"`, logging the client's plaintext MQTT username and password at ERROR level. |
| `OPEN-053` | `upstream_open` | `cloudamqp/lavinmq#2911` | `P2` | `ST` | `amqp_client_channel` | `yes` | Topic exchange treats empty routing key `""` as one empty word instead of zero words, wrongly matching `*`, `#.*`, and `*.#` bindings. |
| `OPEN-054` | `upstream_open` | `cloudamqp/lavinmq#2920` | `P2` | `ST` | `amqp_client_channel` | `yes` | `Exchange#find_queues` shares one destination set across e2e bindings, so an exchange's alternate exchange is skipped when a queue was bound earlier. |
| `OPEN-055` | `upstream_open` | `cloudamqp/lavinmq#2930` | `P2` | `ST` | `amqp_client_channel` | `yes` | `Consumer#accepts?` includes unacked `basic.get` deliveries in global prefetch while `Channel#has_capacity?` excludes them, wrongly returning `immediate` publishes. |
| `OPEN-056` | `upstream_open` | `cloudamqp/lavinmq#2931` | `P2` | `MT` | `amqp_client_channel` | `yes` | `next_delivery_tag` allocates tags before `@unack_lock` and updates `@basic_get_unacked_count` / `@has_capacity` after releasing it; `has_capacity?` reads them unlocked. |
| `OPEN-057` | `upstream_open` | `cloudamqp/lavinmq#2932` | `P2` | `MT` | `amqp_client_channel` | `yes` | Management API iterates `Channel#unacked` Deque and reads `@unacked.size` without holding `@unack_lock`. |
| `OPEN-058` | `upstream_open` | `cloudamqp/lavinmq#2933` | `P2` | `ST` | `amqp_client_channel` | `yes` | `check_consumer_timeout` writes `Channel::Close` to socket while holding `@unack_lock`, stalling ack/reject/delivery and the vhost sweeper if the client reads slowly. |
| `OPEN-059` | `upstream_open` | `cloudamqp/lavinmq#2934` | `P3` | `ST` | `definitions` | `yes` | `Definitions#import_exchanges` reads `e["internal"].as_bool` unconditionally, failing the whole import when external definition files omit `internal`. |
| `OPEN-060` | `upstream_open` | `cloudamqp/lavinmq#2937` | `P1` | `ST` | `queue_lifecycle` | `yes` | Applying a policy iterates every stream synchronously and calls `drop_overflow` + `cleanup_consumer_offsets` without yielding, stalling the broker for up to 56 minutes. |
| `OPEN-061` | `upstream_open` | `cloudamqp/lavinmq#2967` | `P0` | `ST` | `queue_lifecycle` | `yes` | With `prefetch > 1` and automatic offset tracking, `StreamConsumer#ack` persists read-ahead `@cursor.offset`, silently skipping unacked/requeued messages on reconnect. |
| `OPEN-062` | `upstream_open` | `cloudamqp/lavinmq#2967` | `P0` | `ST` | `storage` | `yes` | After ungraceful crash with >=1 stored offset, `restore_positions` resizes `@mfile` past the `0x00` sentinel (erasing post-crash commits) and stores `@positions[ctag]` before `skip(8)` (torn EOF `IO::EOFError`). |
| `OPEN-063` | `upstream_open` | `cloudamqp/lavinmq#2969` | `P0` | `ST` | `queue_lifecycle` | `yes` | `Queue#redeclare` drops `try_send?` once the `x-expires` timer fires yet returns `declare-ok`, `expire_queue` deletes the queue anyway, and `bind_queue` ignores `false` and returns `bind-ok`, silently dropping confirmed publishes. |
| `MAN-001` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug01)` | `P1` | `ST` | `queue_lifecycle` | `yes` | Permanent `StreamConsumer` lost-wakeup deadlock across `Channel.flow(false)` -> >prefetch publishes -> `Channel.flow(true)`. |
| `MAN-002` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug04)` | `P3` | `ST` | `raft_replication` | `yes` | `may_campaign?` and vote vouching trust uncommitted `latest_isr` entries, allowing election of a non-committed-ISR leader (harmful alongside bug06). |
| `MAN-003` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug05)` | `P2` | `ST` | `raft_replication` | `yes` | `serve_as_leader` calls `ensure_in_isr!` after awaiting `stop_following` without checking `role.term` / leadership loss, triggering `exit 3` instead of `StaleLeadership`. |
| `MAN-004` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug06)` | `P1` | `ST` | `raft_replication` | `yes` | `Server#sync_and_serve` commits `update_isr` before follower confirms `sync_to_disk`, and `compare_files` unlinks local files before full sync completes. |
| `MAN-005` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug07)` | `P1` | `MT` | `raft_replication` | `yes` | `snapshot_sizes` can capture `mfile.size` between `0i64` placeholder and timestamp backpatch (or before `erase` rollback), silently truncating replicated segments on failover. |
| `MAN-006` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug08)` | `P2` | `MT` | `storage` | `yes` | `MFile#close` pre-truncates while leased without clearing `truncate_to_size = false`, so a racing `release_lease` triggers a second path-based `LibC.truncate` clobbering a new inode. |
| `MAN-007` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug09)` | `P3` | `ST` | `storage` | `yes` | When `@size == 0` and `@leases > 0`, `MFile#close` skips `truncate(0)` and final `release_lease` calls `close_mapping(truncate_to_size: false)`, leaking sparse capacity on disk. |
| `MAN-008` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug10)` | `P2` | `MT` | `storage` | `yes` | `MFile#lease` increments `@leases` without checking `@close_requested`, and plain `Int64` `@size` is mutated unlocked while read cross-thread by `Persister` and `snapshot_sizes`. |
| `MAN-009` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug11)` | `P2` | `ST` | `amqp_client_channel` | `yes` | Binding one queue with two weights (`3` and `5`) then unbinding `3` removes `q.0..q.2`, silently shrinking weight `5` to 2 points. |
| `MAN-010` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug12)` | `P2` | `ST` | `amqp_client_channel` | `yes` | Non-zero overlapping TX `multiple: true` acks crash with `BUG: Delivery tag not found` (541), and `tx_commit` mutates queues irreversibly before `vhost.sync` (`StaleLeadership`). |
| `MAN-011` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug13)` | `P2` | `MT` | `storage` | `yes` | `purge_all` leaks `@bytesize` on middle segments/errors, unlocked `@unacked_count` races `Queue#purge` unlinking an in-flight segment, and `Deduper#duplicate?`/`#add` split-lock TOCTOU. |
| `MAN-012` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug14)` | `P2` | `ST` | `queue_lifecycle` | `yes` | `dedup_ttl` calls `to_u32` on negative `Int32` `x-cache-ttl` (`OverflowError`), and `MemoryCache#insert` shifts before checking `has_key?`, evicting an unrelated entry on update. |
| `MAN-013` | `manual_fork_audit` | `lukas8219/lavinmq#2 (bug16)` | `P2` | `MT` | `amqp_client_channel` | `yes` | Crystal `OpenSSL::SSL::Socket` invokes `SSL_read` and `SSL_write` on the same `SSL*` without shared locking, causing `SIGSEGV` under `Parallel(>1)` (e.g. TLS 1.3 `KeyUpdate`). |
| `MAN-014` | `manual_fork_audit` | `lukas8219/lavinmq#14` | `P0` | `ST` | `storage` | `yes` | `load_acks_from_disk` pushes duplicate ack positions without deduplicating, so `delete_unused_segments` unlinks live segments with unacked messages. |
| `MAN-015` | `manual_fork_audit` | `lukas8219/lavinmq#13` | `P2` | `ST` | `storage` | `yes` | `MFile#truncate_mapping(0)` truncates disk file to 0 then crashes in `mremap(EINVAL)` leaving inconsistent mmap; negative capacities unvalidated. |
| `MAN-016` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CS3)` | `P2` | `ST` | `storage` | `yes` | `MFile` read/write/slice/erase/resize lack negative, overflow, and past-EOF bounds checks. |
| `MAN-017` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CS4)` | `P2` | `ST` | `storage` | `yes` | `load_acks_from_disk` leaves 1–3 trailing partial bytes in ack files instead of truncating to a `UInt32` boundary, misaligning later appends. |
| `MAN-018` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CS5)` | `P3` | `ST` | `storage` | `yes` | `load_acks_from_disk` lacks filename length (15) and `to_u32?` checks when parsing `acks.*`, crashing startup on unexpected files like `acks.invalid`. |
| `MAN-019` | `manual_fork_audit` | `lukas8219/lavinmq#10` | `P1` | `ST` | `raft_replication` | `yes` | `handle_append_response` accepts unclamped `match_index > last_index` (premature commit) and overflows `match_index + 1` at `Int64::MAX`. |
| `MAN-020` | `manual_fork_audit` | `lukas8219/lavinmq#11` | `P1` | `ST` | `raft_replication` | `yes` | `Raft::Core#propose` replicates empty or learner-only ISRs after filtering against `latest_membership`, permanently disabling elections. |
| `MAN-021` | `manual_fork_audit` | `lukas8219/lavinmq#12` | `P1` | `ST` | `raft_replication` | `yes` | `handle_catch_up` calls `become_follower` before voter and sticky-leader checks and lacks snapshot index overflow guards. |
| `MAN-022` | `manual_fork_audit` | `lukas8219/lavinmq#15` | `P1` | `ST` | `raft_replication` | `yes` | `Checksums#restore` only rescues `IO::EOFError`, crashing startup with `ArgumentError` on non-hex lines and accepting negative sizes in `checksums.sha1`. |
| `MAN-023` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CS1)` | `P2` | `MT` | `raft_replication` | `yes` | `Replication::Client#@created_dirs` (`Set(String)`) is mutated unsynchronized between `follow_loop` and `send_ack_loop`. |
| `MAN-024` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CS2)` | `P2` | `MT` | `raft_replication` | `yes` | `Replication::Client#close` closes `@files` before `@follower_done`, swaps `@acks` unlocked in `stream_changes`, and leaves `@socket`/`@streamed_bytes` non-atomic. |
| `MAN-025` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CS6)` | `P3` | `ST` | `raft_replication` | `yes` | `send_requested_files` divides by `total_time_taken` without `> 0` or `UInt64::MAX` overflow guards when logging transfer speed. |
| `MAN-026` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CS7)` | `P3` | `ST` | `raft_replication` | `yes` | `handle_vote_response` accepts higher-term `VoteResponse` messages from non-voters, allowing unnecessary term bump / step-down. |
| `MAN-027` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CS9)` | `P4` | `ST` | `raft_replication` | `yes` | `Raft::Storage::Client#append` (`len == Int64::MIN`) and `handle_append_entries` (`prev_index + entries.size`) lack guards at `Int64` extremes. |
| `MAN-028` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CS8)` | `P3` | `ST` | `clustering_other` | `yes` | `EtcdCoordinator#parse_isr` raises `ArgumentError` on empty elements in trailing/comma-separated ISR strings. |
| `MAN-029` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CS9-etcd)` | `P4` | `ST` | `clustering_other` | `yes` | `EtcdRunner` passes `rand(Int32::MAX)` where `0` is theoretically possible (`1 / 2^31`). |
| `MAN-030` | `manual_fork_audit` | `lukas8219/lavinmq#4` | `P1` | `ST` | `dead_lettering` | `yes` | `DeadLetterer#update_x_death` indexes `xd["count"]` directly, raising `KeyError` (541) when an `x-death` entry omits `"count"`. |
| `MAN-031` | `manual_fork_audit` | `lukas8219/lavinmq#5` | `P1` | `ST` | `dead_lettering` | `yes` | `DeadLetterer#update_x_death` executes `count + 1` without widening to `Int64`/saturating, raising `OverflowError` (541) on max-width `x-death` counts. |
| `MAN-032` | `manual_fork_audit` | `lukas8219/lavinmq#6` | `P1` | `ST` | `dead_lettering` | `yes` | `DeadLetterer#cycle?` matches exact `(queue, reason)`, missing automatic dead-letter cycles mixing reasons such as `maxlen` and `expired`. |
| `MAN-033` | `manual_fork_audit` | `lukas8219/lavinmq#7` | `P1` | `ST` | `queue_lifecycle` | `yes` | `MemoryCache#insert` calls `@store.shift` on an empty hash when `x-cache-size` is `0`, raising `IndexError` (541). |
| `MAN-034` | `manual_fork_audit` | `lukas8219/lavinmq#8` | `P1` | `ST` | `dead_lettering` | `yes` | `Exchange#should_delay_message?` calls `x_deaths.try(&.first)` instead of `.first?`, raising `Enumerable::EmptyError` (541) on empty `x-death` array. |
| `MAN-035` | `manual_fork_audit` | `lukas8219/lavinmq#16 (AMQP-MT-01)` | `P2` | `MT` | `amqp_client_channel` | `yes` | `AMQP::Client#@channels` Hash is accessed and iterated without synchronization across fibers/threads. |
| `MAN-036` | `manual_fork_audit` | `lukas8219/lavinmq#16 (AMQP-MT-02)` | `P2` | `MT` | `amqp_client_channel` | `yes` | 16-byte `AMQP::Client#@last_sent_frame` (`Time::Instant`) is read/written without atomic or mutex synchronization. |
| `MAN-037` | `manual_fork_audit` | `lukas8219/lavinmq#16 (AMQP-MT-04)` | `P2` | `MT` | `amqp_client_channel` | `yes` | `AMQP::Consumer` updates `@unacked`, `@prefetch_count`, and `@has_capacity` in separate unsynchronized steps, risking lost wakeup and permanent stall under `Parallel(>1)`. |
| `MAN-038` | `manual_fork_audit` | `lukas8219/lavinmq#16 (AMQP-ST-01)` | `P2` | `ST` | `amqp_client_channel` | `yes` | `Consumer#prefetch_count=(0_u16)` sets `@has_capacity` to `false` instead of treating `0` as unlimited, stalling delivery. |
| `MAN-039` | `manual_fork_audit` | `lukas8219/lavinmq#16 (AMQP-ST-02)` | `P2` | `ST` | `amqp_client_channel` | `yes` | `Consumer#deliver` fails to release `@unacked` on `UnrecordedError` for non-recover deliveries, leaking prefetch slots until stalled. |
| `MAN-040` | `manual_fork_audit` | `lukas8219/lavinmq#16 (AMQP-ST-03)` | `P2` | `ST` | `queue_lifecycle` | `yes` | Out-of-range `x-cache-size` / `x-cache-ttl` queue and exchange arguments raise `OverflowError` (541) instead of `406 PRECONDITION_FAILED`. |
| `MAN-041` | `manual_fork_audit` | `lukas8219/lavinmq#16 (AMQP-D1)` | `P3` | `ST` | `amqp_client_channel` | `yes` | Bundled minor items: `UInt64 > Int64::MAX` in `StreamOffset.from_int` and `find_cc_queues` `BCC` pass under `CC` (negative `x-cache-ttl` tracked in `MAN-012`). |
| `MAN-042` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-ST-01)` | `P1` | `ST` | `auth_vhost` | `yes` | `BcryptPassword#verify(Bytes)` passes `to_slice(bytesize + 1)` on non-NUL-terminated slices, causing a 1-byte heap over-read during verification. |
| `MAN-043` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-01)` | `P2` | `MT` | `auth_vhost` | `yes` | `UserStore#@users` Hash is read, iterated, and mutated without synchronization across threads. |
| `MAN-044` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-02)` | `P2` | `MT` | `auth_vhost` | `yes` | `User#@permissions` Hash and 16-byte `@password` (`Password?`) are accessed without locking. |
| `MAN-045` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-03)` | `P2` | `MT` | `auth_vhost` | `yes` | `PermissionCache` reads/writes cached entries without a mutex or revision check. |
| `MAN-046` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-10)` | `P2` | `MT` | `auth_vhost` | `yes` | `JWT::TokenVerifier` stores a mutable `State` struct and `@disabled` flag without locking. |
| `MAN-047` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-ST-02)` | `P2` | `ST` | `auth_vhost` | `yes` | `BcryptPassword#verify(Bytes)` raises `Crypto::Bcrypt::Error` on valid 72-byte passwords and `>72`-byte inputs instead of accepting 72B / returning `false`. |
| `MAN-048` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-ST-03)` | `P2` | `ST` | `auth_vhost` | `yes` | `JWT::TokenVerifier` calls `Time.unix` without rescuing `OverflowError`/`ArgumentError` on malformed `exp`/`nbf`/`iat` claims. |
| `MAN-049` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-11)` | `P2` | `MT` | `auth_vhost` | `yes` | `OAuthUser` accesses `@tags`, `@permissions`, and 16-byte `@expires_at` without locking. |
| `MAN-050` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-12)` | `P2` | `MT` | `auth_vhost` | `yes` | `JWT::PublicKeys` accesses `empty?` and `expires_at` without holding `@mutex`. |
| `MAN-051` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-13)` | `P2` | `MT` | `auth_vhost` | `yes` | `JWKSFetcher` accesses multi-word `@oidc_config` struct without a lock. |
| `MAN-052` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-ST-04)` | `P3` | `ST` | `auth_vhost` | `yes` | `JWKSFetcher` parses `Cache-Control: max-age=...` without safe `to_i?` fallback. |
| `MAN-053` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-D1)` | `P3` | `ST` | `auth_vhost` | `yes` | `JWT::TokenClaim` raises `URI::Error` on invalid percent-encoding (caught upstream by `OAuthAuthenticator`). |
| `MAN-054` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-D2)` | `P4` | `MT` | `auth_vhost` | `yes` | `User#permissions` getter exposes raw `Hash` reference to HTTP/definitions callers. |
| `MAN-055` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-04)` | `P2` | `MT` | `definitions` | `yes` | `DefinitionsStore` collections are accessed/iterated without a leaf lock inner to `@definitions_lock`. |
| `MAN-056` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-06)` | `P2` | `MT` | `amqp_client_channel` | `yes` | `DirectReplyConsumerStore` accesses its consumer map without a mutex. |
| `MAN-057` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-07)` | `P2` | `MT` | `other` | `yes` | `SNIManager` mutates and looks up host TLS mappings without synchronization (distinct from #1543 eager context build). |
| `MAN-058` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-08)` | `P2` | `MT` | `http_mgmt` | `yes` | `Server` accesses 7 `*_log` `Deque`s, 96-byte `@gc_stats`, and 3 `Time::Span` durations without `@stats_lock`. |
| `MAN-059` | `manual_fork_audit` | `lukas8219/lavinmq#16 (CA-MT-09)` | `P2` | `MT` | `auth_vhost` | `yes` | `VHost` accesses 16-byte `max_connections`/`max_queues` unlocked and writes `limits.json` non-atomically. |
| `MAN-060` | `manual_fork_audit` | `lukas8219/lavinmq#16 (C1)` | `P2` | `ST` | `other` | `yes` | `@clustering_heartbeat_interval * 2` overflows `Int32` instead of validating in `Int64` and raising `Config::Error`. |
| `MAN-061` | `manual_fork_audit` | `lukas8219/lavinmq#16 (D2)` | `P3` | `ST` | `other` | `yes` | Minor config gaps: `https` scheme case/host check, `parse_env`/`parse_cli` `ArgumentError`, `tcp_keepalive = 0:0:0`, and unlocked `Config#apply`. |
| `MAN-062` | `manual_fork_audit` | `lukas8219/lavinmq#16 (FED-MT-01)` | `P2` | `MT` | `federation_shovel` | `yes` | `Federation::Upstream` mutates/iterates `@ex_links` and `@q_links` without synchronization. |
| `MAN-063` | `manual_fork_audit` | `lukas8219/lavinmq#16 (FED-MT-02)` | `P2` | `MT` | `federation_shovel` | `yes` | `Federation::UpstreamStore` reads/mutates upstream sets and links without `@change_lock`. |
| `MAN-064` | `manual_fork_audit` | `lukas8219/lavinmq#16 (FED-ST-01)` | `P1` | `ST` | `federation_shovel` | `yes` | `Federation::Link` sends `msg.ack`/`msg.reject` even in `no-ack` mode, causing AMQP `406 PRECONDITION_FAILED` channel crash loops. |
| `MAN-065` | `manual_fork_audit` | `lukas8219/lavinmq#16 (FED-ST-02)` | `P2` | `ST` | `federation_shovel` | `yes` | `ExchangeLink#update_bound_from?` checks `hops == 0` instead of `hops <= 0`, allowing infinite forwarding on `hops: 0` or negative `max_hops`. |
| `MAN-066` | `manual_fork_audit` | `lukas8219/lavinmq#16 (FED-MT-03)` | `P2` | `MT` | `federation_shovel` | `yes` | `Federation::Link` modifies `@run_loop_done`, `@upstream_connection`, and stop state without `@state_lock`. |
| `MAN-067` | `manual_fork_audit` | `lukas8219/lavinmq#16 (FED-ST-03)` | `P3` | `ST` | `federation_shovel` | `yes` | `Federation::Upstream` ignores the configured `consumer_tag` parameter. |
| `MAN-068` | `manual_fork_audit` | `lukas8219/lavinmq#16 (FED-D1)` | `P3` | `ST` | `federation_shovel` | `yes` | `UpstreamStore` does not validate negative `reconnect-delay` values. |
| `MAN-069` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H1)` | `P1` | `ST` | `http_mgmt` | `yes` | `DELETE /api/connections/username/:username` lacks `can_access_connection?`/admin/monitoring authorization check. |
| `MAN-070` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H2)` | `P1` | `ST` | `http_mgmt` | `yes` | `PUT /api/channels/:name` lacks `can_access_connection?` authorization check, allowing unauthorized users to modify others' channels. |
| `MAN-071` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H3)` | `P1` | `ST` | `http_mgmt` | `yes` | `DELETE /api/consumers/:vhost/:conn/:ch/:tag` lacks `can_access_connection?` authorization check. |
| `MAN-072` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H4)` | `P2` | `ST` | `http_mgmt` | `yes` | Non-release/non-baked static file handler lacks `expand_path`, `realpath`, and `\0` checks (path traversal / symlink escape). |
| `MAN-073` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H5)` | `P2` | `ST` | `http_mgmt` | `yes` | `/api/queues/.../get` allocates unbounded `Array.new(get_count)` and lacks negative `count`/`truncate` checks on `/get` and `/stream`. |
| `MAN-074` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H6)` | `P2` | `ST` | `http_mgmt` | `yes` | Pagination divides by `page_size <= 0`, treats `page <= 0` as page 1, and overflows `Int32::MAX` (HTTP 500). |
| `MAN-075` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H7)` | `P2` | `ST` | `http_mgmt` | `yes` | Prometheus exporter does not escape `\`, `"`, `\n` in label values or validate `prefix` characters. |
| `MAN-076` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H8)` | `P2` | `ST` | `http_mgmt` | `yes` | Policy and operator-policy `priority` overflows `Int8`/`Int32` without range validation (HTTP 500). |
| `MAN-077` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H9)` | `P2` | `ST` | `http_mgmt` | `yes` | Definitions import indexes missing `Content-Type` (`KeyError` 500) and does not rescue `FormData::Error` (500). |
| `MAN-078` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H10)` | `P2` | `ST` | `http_mgmt` | `yes` | HTTP exchange publish fails to guard invalid base64, non-object `properties`, or `expiration > Int32::MAX` (HTTP 500). |
| `MAN-079` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H11)` | `P2` | `ST` | `http_mgmt` | `yes` | `DELETE /api/consumers/...` calls `to_i.to_u16` on channel ID without bounds checks (`OverflowError` 500). |
| `MAN-080` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H15)` | `P2` | `ST` | `http_mgmt` | `yes` | VHost limits endpoint casts values `> Int32::MAX` directly without range checking (`OverflowError` 500). |
| `MAN-081` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H12)` | `P3` | `ST` | `http_mgmt` | `yes` | Log SSE endpoint calls `Last-Event-Id.to_i64` unguarded and calls `add_channel` before `upgrade` (leak on failed upgrade). |
| `MAN-082` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H13)` | `P3` | `ST` | `http_mgmt` | `yes` | `PUT /api/channels/:name` parses `prefetch` with `as_i?`, overflowing `Int32` (HTTP 500). |
| `MAN-083` | `manual_fork_audit` | `lukas8219/lavinmq#16 (H14)` | `P3` | `ST` | `http_mgmt` | `yes` | Permissions endpoint performs a redundant `@server.users[u.name]` lookup (`KeyError` 500 if user deleted concurrently). |
| `MAN-084` | `manual_fork_audit` | `lukas8219/lavinmq#16 (C3)` | `P3` | `ST` | `http_mgmt` | `yes` | `Controller#redirect_back` indexes `headers["Referer"]` without `?` (`KeyError` 500 when header omitted). |
| `MAN-085` | `manual_fork_audit` | `lukas8219/lavinmq#16 (E1)` | `P3` | `ST` | `http_mgmt` | `yes` | `ErrorHandler` mutates response status/body even after `wrote_headers?` is true. |
| `MAN-086` | `manual_fork_audit` | `lukas8219/lavinmq#16 (D0)` | `P3` | `ST` | `http_mgmt` | `yes` | `parameters.cr:214` omits the `vhost` argument when calling `refuse_unless_policymaker`. |
| `MAN-087` | `manual_fork_audit` | `lukas8219/lavinmq#16 (D1)` | `P3` | `ST` | `http_mgmt` | `yes` | `oauth.cr` checks `starts_with?("/api/")` despite router slash stripping and accepts negative `expires_in`. |
| `MAN-088` | `manual_fork_audit` | `lukas8219/lavinmq#16 (D3)` | `P3` | `ST` | `http_mgmt` | `yes` | `definitions.cr` uses unchecked `Referer` in `redirect_back`. |
| `MAN-089` | `manual_fork_audit` | `lukas8219/lavinmq#16 (D4)` | `P4` | `ST` | `http_mgmt` | `yes` | Minor error wording (`queue` vs `exchange`) in `bindings.cr` and dead `params["vhost"]?` branch in `users.cr`. |
| `MAN-090` | `manual_fork_audit` | `lukas8219/lavinmq#9` | `P2` | `ST` | `mqtt` | `yes` | `SubscriptionTree` does not require `#` to be terminal (`!filter.next?`), allowing `a/#/extra` to overwrite/delete valid `a/#` subscriptions. |
| `MAN-091` | `manual_fork_audit` | `lukas8219/lavinmq#16 (MQ-MT-01)` | `P2` | `MT` | `mqtt` | `yes` | `MQTT::Session` has torn 16-byte `@max_length`/`@max_length_bytes` and checks `closed?`/`failed?` outside `@msg_store_lock` in `drop_overflow`. |
| `MAN-092` | `manual_fork_audit` | `lukas8219/lavinmq#16 (MQ-MT-02)` | `P2` | `MT` | `mqtt` | `yes` | `MQTT::Session` stores 16-byte `PermissionService::Context` record non-atomically. |
| `MAN-093` | `manual_fork_audit` | `lukas8219/lavinmq#16 (MQ-MT-03)` | `P3` | `MT` | `mqtt` | `yes` | `MQTT::Session#load_state` runs without holding reentrant `@msg_store_lock`, racing `pending_receipts?` right after registration. |
| `MAN-094` | `manual_fork_audit` | `lukas8219/lavinmq#16 (MQ-ST-01)` | `P3` | `ST` | `mqtt` | `yes` | `PacketIdLog#load` does not close/nil `@mfile` on initialization failure, leaking fd and mmap. |
| `MAN-095` | `manual_fork_audit` | `lukas8219/lavinmq#16 (MQ-SHARD-01)` | `P3` | `ST` | `mqtt` | `no` | External `mqtt-protocol` shard `UInt32` subtraction can raise `OverflowError` on truncated wire packets instead of `Error::PacketDecode`. |
| `MAN-096` | `manual_fork_audit` | `lukas8219/lavinmq#16 (SHV-MT-01)` | `P2` | `MT` | `federation_shovel` | `yes` | `Shovel::Store#@shovels` Hash is read, iterated, and mutated without a mutex. |
| `MAN-097` | `manual_fork_audit` | `lukas8219/lavinmq#16 (SHV-ST-01)` | `P1` | `ST` | `federation_shovel` | `yes` | `Shovel::Store#vhost_from_uri` does not URL-decode the vhost segment, causing wrong-vhost RBAC checks on percent-encoded URIs (`%2F`, `%73`). |
| `MAN-098` | `manual_fork_audit` | `lukas8219/lavinmq#16 (SHV-ST-02)` | `P2` | `ST` | `federation_shovel` | `yes` | `AMQPSource` overwrites `@prefetch` directly in queue-length mode instead of using `@effective_prefetch`, shrinking prefetch across reconnects. |
| `MAN-099` | `manual_fork_audit` | `lukas8219/lavinmq#16 (SHV-D1)` | `P3` | `ST+MT` | `federation_shovel` | `yes` | Bundled minor items: `schedule_drain_check` RPC under `@settle`, tight `abort_if_unusable` vs `pause` race, and CRLF header `ArgumentError`. |
