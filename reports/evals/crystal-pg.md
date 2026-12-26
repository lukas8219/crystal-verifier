# `crystal-verifier` v0.3.0 Evaluation Report: `will/crystal-pg`

Evaluated `crystal-verifier` `0.3.0` (commit `4fb58ae`, Crystal `1.22.3`, Lean `4.16.0`) against `will/crystal-pg` (commit `dbc942d`, branch `master`, **52** `.cr` files, **4,521** LOC under `src/`).

---

## 1. Repository & Evaluation Metadata

| Field | Value |
|-------|-------|
| Repository | `will/crystal-pg` (`/home/antigravity/evals/will__crystal-pg`) |
| Commit / Branch | `dbc942d` / `master` |
| Source Size | 52 `.cr` files, 4,521 LOC under `src/` |
| Shard Version | `0.32.0` (`db ~> 0.15.0`) |
| Verifier | `crystal-verifier 0.3.0` (`4fb58ae`) |
| Toolchain | Crystal `1.22.3`, LLVM `18.1.3`, Lean `4.16.0` |
| Eval Manifest | `formal/verifier_eval.toml` (local only, untracked) |
| Local Repros | `eval_repros/probe_bugs.cr`, `eval_repros/probe_extra.cr`, `eval_repros/probe_mt.cr`, `eval_repros/probe_mt2.cr` |
| External PG Server | None required (pure unit, `IO::Memory`, and loopback `TCPServer` repros) |

### Eval Manifest (`formal/verifier_eval.toml`)

```toml
name = "crystal-pg"
entrypoint = "src/pg.cr"
targets = ["PG", "PQ"]
shared_roots = ["PG::Decoders", "PQ::Connection", "PG::Connection", "PG::Driver"]
audit_all_classes = false

[slices]
decoders = ["PG::Decoders", "PG::Numeric", "PG::Interval", "PG::Range", "PG::Geo", "PG::EscapeHelper", "PG::Record"]
protocol = ["PQ::Frame", "PQ::ConnInfo", "PQ::PgPass", "PQ::Field", "PQ::Notice", "PQ::Param", "PQ::SSLMode", "PG::Replication"]
connection = ["PG::Connection", "PG::Driver", "PG::Statement", "PG::ResultSet", "PG::ListenConnection", "PQ::Connection", "PQ::ExtendedQuery", "PQ::SimpleQuery"]
```

---

## 2. Verifier Metrics Table

All commands run with `timeout 180s` after clearing `.formal-cache`.

| Command | Scope | Wall Time | Exit | Key Metrics |
|---------|-------|-----------|------|-------------|
| `extract` (cold) | full | `6.596s` | `0` | 149 types, 975 funcs, 0 diagnostics, `drift=2f445a4129a1`, output `3.9M` (`.formal-cache/59c36dba5f0a895f.cir.json` `1.9M`) |
| `extract` (warm) | full | `0.545s` | `0` | **12.1× speedup**; identical 149 types, 975 funcs, `drift=2f445a4129a1` |
| `sweep` | full (warm) | `0.589s` | `0` | 149 types, 975 funcs, **2** diagnostics: `MT002_COLLECTION_RACE=2` (**2/2 TP**) |
| `sweep` | `decoders` (cold) | `6.336s` | `0` | 58 types, 393 funcs, **1** diagnostic: `MT002_COLLECTION_RACE=1` (`@@decoders`, `drift=973f6ba809ef`) |
| `sweep` | `protocol` (cold) | `6.398s` | `0` | 60 types, 402 funcs, **0** diagnostics (`drift=bd375b0d46f8`) |
| `sweep` | `connection` (cold) | `6.218s` | `0` | 11 types, 151 funcs, **1** diagnostic: `MT002_COLLECTION_RACE=1` (`@server_parameters`, `drift=b3efb477d6fd`) |
| `check --format=agent` | full | `7.811s` | `1` | `total_vcs=23`, `discharged=0`, `gaps=23`, `tier_a=16`, `tier_b=7`, `lean_errors=16`, `unknown=0` |
| `check --format=agent` | `decoders` | `3.946s` | `1` | `total_vcs=6`, `discharged=0`, `gaps=6`, `tier_a=6`, `tier_b=0`, `lean_errors=0`, `unknown=0` |
| `check --format=agent` | `protocol` | `3.314s` | `1` | `total_vcs=2`, `discharged=0`, `gaps=2`, `tier_a=2`, `tier_b=0`, `lean_errors=13`, `unknown=0` |
| `check --format=agent` | `connection` | `3.101s` | `1` | `total_vcs=15`, `discharged=0`, `gaps=15`, `tier_a=8`, `tier_b=7`, `lean_errors=0`, `unknown=0` |
| `repro --run` | `decoders` agent JSON | `< 1s` | `0` | All 6 VCs parsed cleanly (`NEEDS_HARNESS`, 0 schema errors) |
| `repro --run` | `connection` (`send_copy_data_message`) | `< 1s` | `0` | Parsed cleanly (`NEEDS_HARNESS`, 0 schema errors) |
| `emit-lean` + `lake env lean` | `decoders` (`--namespace PG::Decoders`) | `< 10s` | `0` / `0` | 42 types, 8 funcs (16 skipped types, 385 skipped funcs), `605` lines, `14` `def`s, `0` `theorem`s; **`lake env lean` PASS (`exit=0`)** |
| `emit-lean` + `lake env lean` | `protocol` (`--namespace PQ::Protocol`) | `< 10s` | `0` / `0` | 40 types, 38 funcs (20 skipped types, 364 skipped funcs), `894` lines; **`lake env lean` PASS (`exit=0`)** |

---

## 3. v0.3.0 Feature Verification Notes

1. **Slice cache isolation — PASS:** Running `sweep` and `check` across `full`, `decoders`, `protocol`, and `connection` created **4 distinct `.cir.json` cache entries**:
   - `59c36dba5f0a895f.cir.json` (`1.9M`, full: 149 types / 975 funcs)
   - `57c50bf557a14b71.cir.json` (`436K`, `connection`: 11 types / 151 funcs)
   - `6be85c1c519f1b43.cir.json` (`781K`, `protocol`: 60 types / 402 funcs)
   - `b68732ca5f82aac3.cir.json` (`644K`, `decoders`: 58 types / 393 funcs)
   - Slice VC counts partition cleanly with zero cross-contamination: `6 (decoders) + 2 (protocol) + 15 (connection) = 23 (full)`.
   - `sweep` also stayed strictly slice-isolated (`decoders`: 1 diag on `@@decoders`, `protocol`: 0 diags, `connection`: 1 diag on `@server_parameters`, `full`: 2 diags).
2. **`lean_errors` separation & gap invariants — PASS:**
   - Every `check --format=agent` run satisfied `gaps <= total_vcs` and contained **0** `"unknown"` gaps.
   - All 16 Lean elaboration errors in `full` (10× `failed to synthesize Decidable`, 6× `Repr ?m` metavariable stuck; 13 of which appear in `protocol`) were cleanly separated into `lean_errors` with `"vc_id": null` instead of polluting `gaps`.
   - Note: `--format=json` still emits raw `discharged_vcs` (`0`) vs `--format=agent`'s `summary.discharged` (`0`).
3. **`repro --report <agent.json> --run` schema compatibility — PASS:**
   - Feeding `--format=agent` JSON directly into `repro --report ... --entrypoint src/pg.cr --run` succeeded with `exit=0` and **no** `JSON::SerializableError` (all 6 `decoders` gaps and `vc_PQ_Connection_send_copy_data_message_0_add_checked` emitted valid pending spec stubs with `status: "NEEDS_HARNESS"`).
4. **`emit-lean --namespace PG::Decoders` sanitization — PASS:**
   - `--namespace PG::Decoders` emitted `namespace PG.Decoders` (sanitizing `::` → `.`).
   - `PATH="$HOME/.elan/bin:$PATH" lake env lean /tmp/pg_eval/decoders.lean` run from `crystal-verifier/lean` exited `0` with no errors or warnings (same for `protocol.lean` with `--namespace PQ::Protocol`).
5. **`sweep` precision — 2 / 2 TP (100%):**
   - Both `MT002_COLLECTION_RACE` hits (`src/pg/decoder.cr:531` `@@decoders` and `src/pq/connection.cr:264` `@server_parameters`) reproduced hard runtime crashes under `-Dpreview_mt -Dexecution_context` (`rc=134` Boehm GC double-free abort and `rc=11` `SIGSEGV`).
6. **`check` signal audit (23 VCs):**
   - **3 directly confirmed real runtime bugs** (in bug table): `PathDecoder#decode` (`src/pg/decoder.cr:303`), `RangeDecoding#decode_range` (`src/pg/decoders/range_decoder.cr:12`), and `SaslContext#initialize` (`src/pq/connection.cr:355`).
   - **3 latent / reachable-on-edge-input hits** (not in 15-bug cap): `PQ::Connection#read_one_frame` (`src/pq/connection.cr:240`, `frame_type.not_nil!` on EOF), `PQ::Connection#send_copy_data_message` (`src/pq/connection.cr:593`, `4 + slice.size` if `slice.size > Int32::MAX - 4`), `PQ::Connection#write_chr` (`src/pq/connection.cr:152`, `chr.ord.to_u8` if non-ASCII).
   - **Remaining gaps (false positives / internal invariants):** `PolygonDecoder#decode` line 322 (`pointerof(c).as(Int32*)` is a raw pointer bitcast misclassified as `UnionDowncastChecked`), `SaslContext#generate_client_final_message` line 387 (`client_key[i].as(UInt8)`), `ArrayDecoder#decode` lines 22/25/32, `PG::ResultSet#conn` line 22, `PG::Statement#conn` line 7, `PG::ListenConnection#initialize` line 58, `PG::Replication::Connection#initialize` line 89 & `#reconnect` line 161, `PG::ResultSet#initialize` line 18, and Tier B `.not_nil!` checks on `SaslContext` / `ResultSet#field`.

---

## 4. Verified Bugs Table (15 Real Bugs, 0 False Positives)

Severity scale: **P0** critical, **P1** high, **P2** medium, **P3** low, **P4** Martian backflip cow.  
Totals: **P0 = 0, P1 = 10, P2 = 5, P3 = 0, P4 = 0** (15 / 15 verified with executable proof).

| ID | Sev | Category | Location | Summary | Caught by Verifier? | Proof |
|----|-----|----------|----------|---------|---------------------|-------|
| `PG-01` | P1 | Security / Credential Exposure | `src/pq/pgpass.cr:14-16` | `PQ::PgPass.locate` warns on insecure `.pgpass` permissions (`!= 0600`) but forgets `return`, returning passwords from world-readable (`0644`) files | No | `mode=0644, returned="s3cr3t"` |
| `PG-02` | P1 | Security / SQL Injection | `src/pq/connection.cr:223` | `PQ::Connection#start_replication_frame_loop` interpolates `slot_name` and `publication_name` unescaped into the `START_REPLICATION` wire `'Q'` command | No | Injects `slot1; SELECT 1` and `pub'); DROP TABLE x; --` verbatim |
| `PG-03` | P1 | Security / Config Bypass | `src/pq/connection.cr:57` | `PQ::Connection#initialize` checks `@conninfo.sslmode != :disable` (`PQ::SSLMode` enum vs `Symbol`, always `true`), ignoring `sslmode=disable` and always sending SSLRequest on TCP | No | `(ci.sslmode != :disable)=true`; loopback `sslmode=disable` fails in `process_ssl_message` |
| `PG-04` | P1 | Protocol Corruption | `src/pg/replication/wal_message.cr:50-51` | `WALMessage#read_tuple_data` reads `'t'` (text) columns with null-terminated `read_string(io)` instead of Postgres `Int32`-length-prefixed bytes | No | Valid pgoutput `Insert` with 2 `'t'` cols raises `Unexpected TupleData byte marker: 0x0 ('\0')` |
| `PG-05` | P1 | Wire Framing Corruption | `src/pq/connection.cr:178-179` | `PQ::Connection#startup` sums `arg.size` (char count) instead of `arg.bytesize`, sending a truncated `StartupMessage` length header for UTF-8 args | No | `declared_len=33 actual_len=35 diff=2` |
| `PG-06` | P1 | Wire Framing Corruption | `src/pq/connection.cr:513` | `PQ::Connection#send_password_message` uses `password.size` instead of `password.bytesize`, sending a truncated `PasswordMessage` length header for UTF-8 passwords | No | `declared_len=14 actual_len=19 diff=5` |
| `PG-07` | P1 | Crash on Valid Data | `src/pg_ext/big_decimal.cr:12-13`, `src/pg_ext/big_rational.cr:12` | `PG::Numeric#to_big_d` raises `OverflowError` and `#to_big_r` raises `ArgumentError` on valid PG integers with stripped trailing base-10000 zero groups (e.g., `10000::numeric`) | No | `OverflowError: Arithmetic overflow`; `ArgumentError: Negative exponent isn't supported` |
| `PG-08` | P1 | DoS / OOM | `src/pg/decoders/array_decoder.cr:42-43` | `ArrayDecoder#get_element` allocates `dim + (lbound - 1)` `nil` slots without bound check, allowing a 20-byte valid array header (`lbound=Int32::MAX`) to trigger a 34.3 GB OOM | No | `Out of memory: failed to allocate 34359738352 bytes` |
| `PG-09` | P1 | MT Race / Heap Corruption | `src/pg/decoder.cr:531` | Unsynchronized global `PG::Decoders.@@decoders` `Hash` mutated concurrently via `register_decoder` / `from_oid` under `-Dpreview_mt` | **Yes (`MT002_COLLECTION_RACE`)** | `Duplicate large block deallocation` / `Aborted (rc=134)` |
| `PG-10` | P1 | MT Race / Crash | `src/pq/connection.cr:264` | Unsynchronized `PQ::Connection#@server_parameters` `Hash` mutated in `handle_async_frames(ParameterStatus)` while read by `server_version` under `-Dpreview_mt` | **Yes (`MT002_COLLECTION_RACE`)** | `Invalid memory access (signal 11) at address 0x4` (`rc=11`) |
| `PG-11` | P2 | Auth / Crash | `src/pq/connection.cr:355, 403` | `handle_auth_sasl` + `SaslContext#initialize` unconditionally casts `soc.as(OpenSSL::SSL::Socket::Client)` when a server offers `SCRAM-SHA-256-PLUS` on plaintext TCP | **Yes (Tier A `UnionDowncastChecked`)** | `TypeCastError: Cast from TCPSocket to OpenSSL::SSL::Socket::Client failed` |
| `PG-12` | P2 | Auth Protocol Validation | `src/pq/connection.cr:393` | `SaslContext#verify_server_signature` skips checking the `"v="` prefix (accepts `"XX" + sig`) and raises `IndexError` on `< 2`-byte server-final messages | No | Accepted `"XX" + expected_sig`; `"e"` raises `IndexError` |
| `PG-13` | P2 | Protocol / Numeric Formatting | `src/pq/connection.cr:222` | `start_replication_frame_loop` formats 64-bit PG LSNs using signed right shift `start_lsn >> 32`, emitting negative hex (`-7FFFFFFF/2`) when bit 63 is set | No | `LOGICAL -7FFFFFFF/2` for `0x8000_0001_0000_0002` |
| `PG-14` | P2 | Data Corruption / Numeric | `src/pg/numeric.cr:65-67` | `PG::Numeric#to_f64` computes `Infinity / Infinity = NaN` for finite high-scale values (`ndigits=79, weight=0`, i.e., `1.0` with 312 trailing zeros) | No | `ndigits=79 weight=0 -> to_f64=NaN (expected 1.0)` |
| `PG-15` | P2 | Decoder Crash on Truncation | `src/pg/decoder.cr:303`, `src/pg/decoders/range_decoder.cr:12` | `PathDecoder#decode` and `RangeDecoding#decode_range` call `io.read_byte.not_nil!`, raising `NilAssertionError` on EOF / truncated wire payloads | **Yes (2× Tier A `NotNilChecked`)** | `NilAssertionError: Nil assertion failed` on empty `IO::Memory` |

---

## 5. Raw Reproduction Outputs

### `eval_repros/probe_bugs.cr` (PG-01 through PG-08, PG-12, PG-13, PG-15)

```text
=== PG-01: PgPass insecure permissions (0644) ===
mode=0644, returned="s3cr3t"
2026-12-26T16:18:30.285651Z   WARN - pg: Cannot use pgpass file - permissions are inappropriate must be 0600 or less

=== PG-02 & PG-15: start_replication_frame_loop SQLi + high-bit LSN ===
tag='Q' len=143 cmd="START_REPLICATION SLOT slot1; SELECT 1 LOGICAL -7FFFFFFF/2 (proto_version '1', binary 'true', publication_names 'pub'); DROP TABLE x; --')"

=== PG-03: WALMessage read_tuple_data 't' format ===
EXCEPTION: PG::Error: Unexpected TupleData byte marker: 0x0 ('\0')

=== PG-04: PQ::Connection#startup UTF-8 length ===
declared_len=33 actual_len=35 diff=2

=== PG-05: PQ::Connection#send_password_message UTF-8 length ===
declared_len=14 actual_len=19 diff=5

=== PG-06a: PG::Numeric(10000)#to_big_d ===
EXCEPTION: OverflowError: Arithmetic overflow
=== PG-06b: PG::Numeric(10000)#to_big_r ===
EXCEPTION: ArgumentError: Negative exponent isn't supported

=== PG-10a: SaslContext#verify_server_signature accepts bogus prefix ===
ACCEPTED invalid 'XX' prefix (expected Rejection of non-'v=' server-final-message)!

=== EXTRA-1: PathDecoder NilAssertionError on empty IO ===
EXCEPTION: NilAssertionError: Nil assertion failed
=== EXTRA-2: Int4RangeDecoder NilAssertionError on empty IO ===
EXCEPTION: NilAssertionError: Nil assertion failed

=== EXTRA-9: ArrayDecoder#get_element huge lbound / overflow ===
GC Warning: Failed to expand heap by 33555968 KiB
GC Warning: Failed to expand heap by 33554432 KiB
GC Warning: Out of Memory! Heap size: 1 MiB. Returning NULL!
Out of memory: failed to allocate 34359738352 bytes
```

### `eval_repros/probe_extra.cr` & `crystal eval` (PG-03, PG-11, PG-12, PG-14)

```text
$ crystal eval 'require "./src/pg"; ci = PQ::ConnInfo.from_conninfo_string("postgres://u:p@127.0.0.1:5432/db?sslmode=disable"); puts "sslmode=#{ci.sslmode.inspect} (ci.sslmode != :disable)=#{ci.sslmode != :disable}"'
sslmode=PQ::SSLMode::Disable (ci.sslmode != :disable)=true

=== Numeric#to_f64 NaN on ndigits=79 (1.0 with 312 zeros) ===
ndigits=79 weight=0 -> to_f64=NaN (expected 1.0)

=== SaslContext#verify_server_signature short message ===
EXCEPTION: IndexError: Index out of bounds

=== PQ::Connection#connect SCRAM-SHA-256-PLUS over plaintext TCP ===
EXCEPTION: TypeCastError: Cast from TCPSocket to OpenSSL::SSL::Socket::Client failed, at /home/antigravity/evals/will__crystal-pg/src/pq/connection.cr:355:18
```

*(Note: `spec/pq/pgpass_spec.cr:55` is titled `"refuses to handle a pgpass file with improper permissions"`, confirming PG-01 violates the repo's own intended contract; it only asserts the `WARN` log and omits `ci.password.should be_nil`.)*

### Multi-Threaded Reproductions (`-Dpreview_mt -Dexecution_context`, PG-09 & PG-10)

```text
$ crystal build -Dpreview_mt -Dexecution_context eval_repros/probe_mt2.cr -o /tmp/pg_eval/probe_mt2
=== MT2 MODE: decoders ===
Duplicate large block deallocation of 0x7fb622ec5000
Duplicate large block deallocation
Aborted                 timeout 10s /tmp/pg_eval/probe_mt2 decoders
trial=1 rc=134

$ crystal build -Dpreview_mt -Dexecution_context eval_repros/probe_mt.cr -o /tmp/pg_eval/probe_mt
=== MT MODE: server_params ===
Invalid memory access (signal 11) at address 0x4
[0x55f9dac174da] *Exception::CallStack::print_backtrace:Nil +122 in /tmp/pg_eval/probe_mt
[0x55f9dabd59a6] ~procProc(Int32, Pointer(LibC::SiginfoT), Pointer(Void), Nil) +278 in /tmp/pg_eval/probe_mt
[0x7fdbc28a6330] ?? +140581838414640 in /lib/x86_64-linux-gnu/libc.so.6
[0x55f9dabdff74] *String#==<String>:Bool +52 in /tmp/pg_eval/probe_mt
[0x55f9dad592e4] *Hash(String, String) +116 in /tmp/pg_eval/probe_mt
[0x55f9dad5a538] *Hash(String, String) +408 in /tmp/pg_eval/probe_mt
...
[0x55f9dada9425] *PG::Connection#server_version:(String | Nil) +21 in /tmp/pg_eval/probe_mt
trial=4 rc=11
```

*(Note: when `probe_mt.cr` originally called `DB.connect("postgres://...?sslmode=disable")` against the plaintext loopback server, it ALSO independently triggered PG-03: `PQ::ConnectionError: Unexpected data after SSL response` from `src/pq/connection.cr:104`.)*

---

## 6. Additional Verified Observations (Outside 15-Bug Table Cap)

For completeness (deliberately excluded from the 15-row bug table):
- `src/pg/interval.cr:35-40`: `PG::Interval#to_spans` calls nonexistent `to_time_span` and `to_time_month_span` (fails to compile when invoked).
- `src/pg/numeric.cr:11-15`: `PG::Numeric::Sign.from_value` rejects PostgreSQL 14+ `Infinity` (`0xD000` / `-12288`) with `ArgumentError`.
- `src/pg/decoder.cr:442,444,446`: `TimeDecoder` raises `ArgumentError: Invalid time: seconds out of range` on PG `infinity` / `-infinity` dates and timestamps.
- `src/pq/param.cr:89-91, 233-235`: `encode_array` leaves non-`String` elements (`Char`, `PG::Geo::Point`, `PG::Range`) unquoted (`{,,{,}}`, `{[1,5)}`), and `Range(Int32?, Int32?).new(nil, nil, exclusive: true)` encodes as `"empty"` instead of `"(,)"`.
- `src/pq/connection.cr:438, 450, 455`: `handle_auth_sasl`, `handle_auth_md5`, and `handle_auth_cleartext` never check that the final `Authentication` frame has `type == Type::OK`.
- `src/pg/copy_result.cr:52, 74`: `remaining_row_size` returns `-2` for `CopyData` length `2`, and `write` lacks `check_open` (transmits `'d'` frame after `close`).
- `src/pq/frame.cr:92-95, 234-236` & `src/pq/connection.cr:238-239`: `CommandComplete#command` on empty bytes, `ParameterStatus` missing `\0`, and `read_one_frame` with `size=3` raise `ArgumentError`.
- `src/pg/decoder.cr:129-132, 321-325, 410-416`: `CharDecoder` (`bytesize=0` → `IndexError`), `JsonDecoder` (`jsonb` `bytesize=0` → `ArgumentError`), and `PolygonDecoder` (`count=0xFFFFFFFF` → `ArgumentError: Negative array size: -1`).
- `src/pq/pgpass.cr:22`: `line.split(":")` breaks on escaped colons (`pa\:ss:word` returned `nil`).
- Latent MT gap (not crashed in 5 trials with `UTC`, hence excluded): `PG::Connection.@@location_cache` (`src/pg/connection.cr:83-98`) is an unsynchronized global `Hash` mutated by lazy-default lookup and `clear_time_zone_cache` (`.clear`).

---

## 7. Concrete v0.4 `crystal-verifier` Lessons

1. **Fix `check`'s VC Lean harness deriving `DecidableEq, Repr` on unresolved stub types (`16` `lean_errors` in `full`, `13` in `protocol`):**
   - `emit-lean` on the exact same `protocol` slice already omits `Repr` where `CrystalString` appears and compiles with **0 errors** (`exit=0`). Mirroring that rule in `VCGen`'s harness eliminates all 16 `lean_errors` on `crystal-pg`.
2. **Distinguish pointer bitcasts from union downcasts (`src/pg/decoder.cr:322`):**
   - `pointerof(c).as(Int32*)` is not a union downcast; emitting `UnionDowncastChecked` for `Pointer#as(Ptr)` creates avoidable Tier A noise. Similarly, verify why `client_key[i].as(UInt8)` (`Slice(UInt8)#[]`) produced `UnionDowncastChecked` in `SaslContext#generate_client_final_message`.
3. **Add high-ROI static detectors for real-world Crystal protocol bugs missed here:**
   - **Enum vs Symbol comparison (`PG-03`):** `@conninfo.sslmode != :disable` (`PQ::SSLMode` vs `Symbol`) is trivially detectable via Crystal type metadata in CIR and is always `true` (a classic Crystal footgun).
   - **`.size` instead of `.bytesize` in wire length writes (`PG-05`, `PG-06`):** Flag `write_i32` / framing arithmetic referencing `String#size` near `IO#<<` or `soc.write`.
   - **Dead-branch / log-and-continue guard after permission checks (`PG-01`):** Warn when an `unless (File.info(...).permissions ...).zero?` block logs without returning/raising.
   - **SQL string interpolation (`PG-02`):** Flag unescaped variable interpolation into SQL/replication commands sent via `send_query_message`.
   - **Extend `MT002` beyond `Hash#[]=`:** Detect `Hash#clear` and lazy default-block mutations like `PG::Connection.@@location_cache` (`src/pg/connection.cr:83-98`).
4. **Expand `emit-lean` pure function coverage & `repro` harness generation:**
   - On `decoders`, `emit-lean` skipped `385/393` funcs (98%) and emitted `0` theorems; supporting `PG::Numeric` arithmetic (`Int16`/`Float64`/pure loops) and `IO::Memory` would let `check` prove or refute `PG-07` (`10000::numeric`) and `PG-14` (`to_f64` `NaN`).
   - Adding a lightweight mock `IO::Memory` harness generator in `repro` would convert `NEEDS_HARNESS` into `REPRODUCED` automatically for decoder methods like `PathDecoder#decode` and `RangeDecoding#decode_range`.
5. **Check unreached public methods (optional sweep flag):**
   - `PG::Interval#to_spans` (`src/pg/interval.cr:35-40`) contains an unconditional undefined-method error hidden by Crystal's lazy method instantiation; an optional AST name-resolution lint would catch dead broken public API methods.
