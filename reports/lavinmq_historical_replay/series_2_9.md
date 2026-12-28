# LavinMQ Historical Replay — Series `2.9` (`v2.9.0`–`v2.9.5`)

## Compatibility & Phase A Summary

Toolchain: Crystal `1.22.3` (LLVM `18.1.3`), Lean `4.16.0`, `crystal-verifier` `1e21a04c`, manifest `targets/lavinmq_replay.toml`.

| Tag | Commit | Status | `COMPLETED_AT` (UTC) | Types / Fns | `sweep_raw` | `sweep_stmt` | `bug_hunt` | `verify_bugs` (`PROVEN`/`REFUTED`/`TRIAGE`) | `check` (8 slices: dis/total, gaps A/B, lean_err) |
|---|---|---|---|---:|---:|---:|---:|---|---|
| `v2.9.0` | `8ab1bfa6` | `COMPILER_INCOMPATIBLE` | `2026-12-26T21:07:18+00:00` | — | — | — | — | — | — (`lib/amq-protocol 1.3.0`: `IO::Memory#@writeable`) |
| `v2.9.1` | `aa11a9e4` | `COMPILER_INCOMPATIBLE` | `2026-12-26T21:07:49+00:00` | — | — | — | — | — | — (`lib/amq-protocol 1.3.0`: `IO::Memory#@writeable`) |
| `v2.9.2` | `22ee61ee` | `OK` | `2026-12-26T21:16:11+00:00` | 359 / 3,327 | 582 | 340 | 38 | 324 / 11 / 5 | 69/351, gaps 282 (86/196), lean_err 41 |
| `v2.9.3` | `f4aad89a` | `OK` | `2026-12-26T21:23:56+00:00` | 364 / 3,414 | 638 | 384 | 39 | 368 / 11 / 5 | 70/367, gaps 297 (84/213), lean_err 43 |
| `v2.9.4` | `3e9d15eb` | `OK` | `2026-12-26T21:30:56+00:00` | 365 / 3,421 | 638 | 384 | 39 | 368 / 11 / 5 | 71/371, gaps 300 (85/215), lean_err 43 |
| `v2.9.5` | `311ab89a` | `OK` | `2026-12-26T21:37:25+00:00` | 365 / 3,423 | 638 | 384 | 39 | 368 / 11 / 5 | 71/371, gaps 300 (85/215), lean_err 43 |

- All 6 output directories passed `sha256sum -c SHA256SUMS` (`SHA_BAD=NONE`).
- `v2.9.0` and `v2.9.1` failed Crystal `1.22.3` semantic analysis identically at `lib/amq-protocol/src/amq/protocol/table.cr:340:14` (`can't infer the type of instance variable '@writeable' of IO::Memory. Did you mean '@writable'?`), because Crystal `1.22.3` renamed `IO::Memory#@writeable` to `@writable`. Full verbatim logs are saved in `raw_outputs/v2.9.{0,1}/compiler_compat.log`. `v2.9.2` bumped `amq-protocol` to `1.3.1`, resolving the incompatibility.
- No crashes, OOMs, or timeouts occurred on `v2.9.2`–`v2.9.5`. Note `check` exits `1` whenever gaps are non-empty (expected).

### Per-Rule Breakdown (`sweep_raw`, `sweep_stmt`, `bug_hunt`)

- **`v2.9.2`:**
  - `sweep_raw` (582): `MT000`=23, `MT001`=48, `MT002`=424, `MT007`=40, `SG001`=6, `RV001`=32, `CH001`=9.
  - `sweep_stmt` / `sweep_agent` (340): `MT001`=268, `MT002`=56, `MT005`=11, `MT007`=5.
  - `bug_hunt` (38): `BUG001`=1, `BUG002`=5, `BUG003`=31, `BUG004`=1.
- **`v2.9.3`–`v2.9.5`:**
  - `sweep_raw` (638): `MT000`=23, `MT001`=51, `MT002`=472, `MT007`=39, `SG001`=6, `RV001`=38, `CH001`=9.
  - `sweep_stmt` (384): `MT001`=297, `MT002`=71, `MT005`=11, `MT007`=5.
  - `bug_hunt` (39): `BUG001`=1, `BUG002`=5, `BUG003`=32, `BUG004`=1.

### `auto-verify` Full Summary (`v2.9.2`, `--max-fns 2000 --max-vcs 150`, `rc=0`, `57s`)

- **Functions:** `2,436` live / `2,000` selected: `auto_pure_lean=52` (`pure_lean_kernel_checked=true`, `pure_lean_kernel_ok=true`), `auto_vc_discharged=24`, `auto_vc_failed=55`, `auto_monitor_invariant=162`, `needs_manual_lean=1,707`.
- **VCs:** `50/150` discharged, `100` failed (`vc_lean_kernel_checked=true`).
- **Failed VC breakdown (all `100` `B_internal`):** `counterexample=66`, `opaque_abstraction=34`; by op: `SliceIndexChecked=53`, `IntCastChecked=21`, `ArrayIndexSignedChecked=8`, `NotNilChecked=8`, `SubChecked=5`, `AddChecked=4`, `FloorMod=1`.

## Phase B Strict Scoring (`FIX-001`–`FIX-045`, `n = 45`)

Full row-level output: [series_2_9.jsonl](file:///home/antigravity/lukas8219/crystal-verifier/reports/lavinmq_historical_replay/series_2_9.jsonl).

| Verdict | Count | Bugs |
|---|---:|---|
| `CAUGHT_DIRECT` | **0** | — |
| `CAUGHT_PARTIAL` | **2** | `FIX-035`, `FIX-038` |
| `MISSED` | **20** | `FIX-016`–`FIX-029`, `FIX-033`, `FIX-034`, `FIX-036`, `FIX-037`, `FIX-039`, `FIX-040` |
| `OUT_OF_SCOPE` | **5** | `FIX-002`, `FIX-030`, `FIX-031`, `FIX-032`, `FIX-041` |
| `TOOL_COMPAT_BLOCKED` | **18** | `FIX-001`, `FIX-003`–`FIX-015`, `FIX-042`–`FIX-045` |

### Fix-Delta Summary

- Among `CAUGHT_DIRECT`: `0` (`CONFIRMED_DISAPPEARED=0`, `PERSISTED_NOISE=0`, `CROSS_MINOR_DEFERRED=0`, `BLOCKED=0`).
- Across all 45 rows: `BLOCKED=18`, `NOT_APPLICABLE=5`, `NOT_APPLICABLE_NOT_CAUGHT=20`, `PERSISTED_NOISE=2` (`FIX-035`, `FIX-038`).

### Partial Matches (`CAUGHT_PARTIAL`)

1. **`FIX-035` (`cloudamqp/lavinmq#2293`, `v2.9.3 -> v2.9.4`, P0 `silent_corruption`):**
   - `check_queue_lifecycle.json` @ `v2.9.3` flagged `ArrayIndexSignedChecked` (`A_external`) at `src/lavinmq/amqp/queue/priority_queue.cr:110:15` in `PriorityMessageStore#store_for` (`yield @stores[prio]`).
   - **Why partial (not direct):** counterexample was `prio=0_u8, @max_priority=0_u8, @stores.size=0_i32` (missing `@stores.size == @max_priority + 1` class invariant), whereas the real bug was `push` omitting `Math.min` clamping so `store_for` raised `ArgumentError` for `priority > x-max-priority`.
   - **Fix-Delta (`v2.9.4`):** `PERSISTED_NOISE` — still flagged at `priority_queue.cr:107:15` (`yield @stores[Math.min(prio, @max_priority)]`, `ce: @stores.size=0_i32, i=0_i32`).
2. **`FIX-038` (`cloudamqp/lavinmq#2291`, `v2.9.3 -> v2.9.4`, P2 `duplicate_worker_fiber`):**
   - `sweep_raw.json` @ `v2.9.3` flagged `CH001_IGNORED_TRY_SEND` at `src/lavinmq/amqp/queue/queue.cr:374` inside `AMQP::Queue#apply_policy_argument` (`when "expires"` branch, unbuffered `try_send?` immediately after `spawn queue_expire_loop`), plus `MT001` on `@expires`, `@max_length`, `@max_length_bytes`, and `@delivery_limit`.
   - **Why partial (not direct):** weak adjacent hazard; missed the actual root causes (unbounded duplicate fiber spawning and overflow failure skipping delivery-limit enforcement).
   - **Fix-Delta (`v2.9.4`):** `PERSISTED_NOISE` — still flagged at `queue.cr:426` after `ensure_queue_expire_fiber` replaced direct `spawn`.

### Bonus Cross-Check on Still-Unfixed `v2.9.2`/`v2.9.3` Tags (`FIX-042`–`FIX-045`)

Strictly scored as `TOOL_COMPAT_BLOCKED` above because `pre_fix_tag == v2.9.0` cannot compile under Crystal `1.22.3`. Checked on `v2.9.2`/`v2.9.3` (where `FIX-042`–`FIX-044` remained unfixed until `also_fixed_in_tags: ["v2.9.4"]`, and `FIX-045` remained unfixed through `v2.9.5`):

| Bug | `v2.9.2`/`v2.9.3` Observation | Post-Fix `v2.9.4` Check |
|---|---|---|
| **`FIX-042`** (`#2247`, `MessageStore#purge_all`, P0) | **Caught exact `@size` underflow:** `check_storage.json` reported `SubChecked` (`B_internal`) at `src/lavinmq/message_store.cr:234:11` (`v2.9.2`) and `248:11` (`v2.9.3`) on `@size -= msg_count if seg_id > @rfile_id` (`ce: @size=0_u32, msg_count=2147483648_u32`). Missing `delete(sp)` persistence (resurrection) was NOT detected. | **`PERSISTED_NOISE`:** `v2.9.4/check_storage.json` still reported `SubChecked` at `256:11` on `@size -= Math.min(ready, @size)` (`ce: @size=0_u32, b=2147483648_u32`) because `Math.min` was abstracted as opaque `b` (would downgrade `CAUGHT_DIRECT` to `CAUGHT_PARTIAL`). |
| `FIX-043` (`#2263`, AMQP `reply_text` >255 B, P1) | `MISSED` (overflow occurs in `ShortString#to_io` inside `lib/amq-protocol`; only unrelated `RV001`/`MT001`/`MT002`/`MT007`). | N/A |
| `FIX-044` (`#2264`, case-sensitive `[sni:*]` bools, P0) | `MISSED` (`config.cr` only had 99 unrelated `MT001` `Config#apply` entries). | N/A |
| `FIX-045` (`#2264`, stale `@error` in `Shovel::Runner#run`, P3) | `MISSED` (`runner.cr:61` only had unrelated `MT001` on `@error`). | Deferred (`v2.10.0`). |

### Key Structural Gaps Observed

- **No mmap lifetime / use-after-munmap modeling (`FIX-017` P0):** zero-copy `BytesMessage` escaping `@msg_store_lock` into dead-lettering before segment `munmap` is completely invisible to current rules.
- **No domain/protocol/init-order/persistence modeling:** most `2.9.x` fixes (`FIX-016`, `FIX-019`–`FIX-029`, `FIX-033`, `FIX-036`, `FIX-039`, `FIX-040`) are logic, authorization, stats accounting, init-order, or recovery bugs outside static race/VCGen rule scope.
- **Opaque `Math.min` abstraction (`FIX-042`):** prevented `v2.9.4`'s `@size -= Math.min(ready, @size)` fix from discharging `SubChecked`.
- **No performance / cooperative yield-interval / OS-behavior checks (`FIX-018`, `FIX-034`, `FIX-037`).**
- **Precision audit:** see [precision_oldest.md](file:///home/antigravity/lukas8219/crystal-verifier/reports/lavinmq_historical_replay/precision_oldest.md) for the blind audit of `v2.9.2` (notable blind TPs include `BUG001` `shovel/amqp_source.cr:82` div-by-zero on `src-prefetch-count = 0`, `RV001` `exchange.cr:232` silent delayed-queue drop returning `Routed`, and 3 `proxy_protocol.cr` V2 OOB `IndexError` gaps).
