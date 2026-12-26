# `crystal-verifier` Evaluation Report: `mint-lang/mint`

## Metadata & Setup

| Field | Value |
|---|---|
| Target Repository | `mint-lang/mint` (~4.3k stars) |
| Target Path | `/home/antigravity/evals/mint-lang__mint` |
| Commit SHA | `ff057f7` (`Replace component context with with / provide. (#843)`) |
| `.cr` Files (`src/`) | 724 |
| LOC (`src/*.cr` + subdirs) | 34,226 |
| Entrypoint | `src/mint.cr` (`Mint::Cli.run`) |
| Crystal Version | `Crystal 1.22.3 (2026-11-13)`, LLVM 18.1.3, `x86_64-pc-linux-gnu` |
| `crystal-verifier` Version | `0.2.0` (commit `efe5561`) |
| Manifests Created (local) | `formal/verifier.toml` (full `Mint*` + slices), `formal/verifier_utils.toml`, `formal/verifier_location.toml`, `formal/verifier_lsp_parser.toml`, `formal/verifier_mt.toml`, `formal/verifier_eval_mt.toml`, `formal/verifier_semver.toml` |
| Minimal MT/Utility Driver | `eval_driver_mt.cr` (isolates `Mint::Watcher`, `LSP::MessageParser`, `Mint::VLQ`, `Mint::TimeFormat`, `Mint::Installer::Semver` to bypass full-AST `sweep` blowup) |

### Full-Repo (`src/mint.cr`) Compatibility Notes

- `analyze_closed_world` **parses and type-checks `src/mint.cr` without any missing build-time asset or Crystal 1.22.3 compile error** (including `baked_file_system`).
- However, **3 concrete `crystal-verifier` limitations** blocked full-target `Mint*` `extract` and `sweep`:
  1. **JSON nesting limit (100):** `extract --manifest formal/verifier.toml --no-cache -o /tmp/mint_cir.json` completed semantic analysis in `60.85s` (`55.54s` user) and then crashed with a deep stack trace in `to_pretty_json` (`src/cli.cr:602`). `sweep --manifest formal/verifier.toml` and `sweep --manifest formal/verifier_mt.toml` both crashed in `CirCache.save` (`src/frontend/cir_cache.cr:58:24`) with:
     ```text
     Unhandled exception: Nesting of 100 is too deep (JSON::Error)
       from /usr/share/crystal/src/json/builder.cr:404:7 in 'increase_indent'
     ```
  2. **Cache-key collision ignoring `--slice`:** `load_cir_cached` (`src/cli.cr:234-235`) hashes the raw `manifest_path` file content and ignores `--slice`. Running `check --manifest formal/verifier.toml --slice lsp_parser` after `--slice utils` silently reused the `utils` cache (`7498432bb4e025ec.cir.json`, 88,856 bytes) and reported `Mint::SourceMapGenerator` and `Mint::VLQ` gaps under `lsp_parser`! Dedicated single-target manifests worked around this.
  3. **`sweep` scalability on full compiler AST:** `sweep --manifest formal/verifier.toml --no-cache` ran >11 min at 10.6% RAM (orphaned after task cancellation, manually killed); `sweep --manifest formal/verifier_mt.toml --no-cache` (where `Mint::Workspace` pulls in `TypeChecker` / `Parser` / `Core.ast`) ran >2m40s at 100% CPU / 10.6% RAM before cancellation. Isolating concurrent/utility types in `eval_driver_mt.cr` completed both `sweep` and `check` in ~9s total.

---

## Tool & Signal/Noise Benchmark Table

> Note: VM CPU was shared with concurrent evaluation runs, so both wall (`real`) and CPU (`user`) times are recorded.

| Command / Slice | Cold / Cached | Time (`real` / `user`) | Types / Funcs | VCs (Total / Discharged / %) | Gaps (Tier A / Tier B) | `sweep` / `emit-lean` / Notes |
|---|---|---|---|---|---|---|
| `extract` (`Mint*`, full `src/mint.cr`) | Cold (`--no-cache`) | `60.85s` / `55.54s` | — | — | — | Failed at `to_pretty_json` (deep recursion) |
| `extract` (`verifier_utils.toml`) | Cold (`--no-cache`) | `58.44s` / `27.14s` | 5 / 24 | — | — | `0 diagnostics`, `drift=6d899117e067` |
| `extract` (`verifier_utils.toml`) | Cache-populating | `110.68s` / `30.03s` | 5 / 24 | — | — | Wrote `.formal-cache/7498432bb4e025ec.cir.json` |
| `extract` (`verifier_utils.toml`) | **Cached hit** | **`0.502s` / `0.060s`** | 5 / 24 | — | — | **~116× faster wall (~450× CPU)** |
| `check --slice utils` | Cold | `36.64s` / `28.76s` | 5 / 24 | 10 / 4 (**40.0%**) | **16** (0 A / 16 B) | 6 named VCs (2 real `VLQ` bugs, 4 FPs) + **10 `unknown`** Lean synthesis errors |
| `check --slice utils` | Cached | `4.32s` / `1.66s` | 5 / 24 | 10 / 4 (**40.0%**) | **16** (0 A / 16 B) | ~8.5× faster wall than cold |
| `check` (`verifier_lsp_parser.toml`) | Cold | `39.45s` / `26.43s` | 1 / — | 0 / 0 (—) | 0 (0 A / 0 B) | Missed 4 real IO/parsing crashes (no IO/parse VCs) |
| `check` (`verifier_eval_mt.toml`) | Cold | ~5s (combined w/ sweep: 9s) | 6 / 32 | 5 / 3 (**60.0%**) | **6** (0 A / 6 B) | 2 real `VLQ` VCs + **4 `unknown`** Lean synthesis errors |
| `sweep` (`verifier_utils.toml`) | Cached | < 2s | 5 / 24 | — | — | `0 diagnostics {}` (0 FPs) |
| `sweep` (`verifier_eval_mt.toml`) | Cold | ~4s (combined w/ check: 9s) | 6 / 32 | — | — | **`MT002_COLLECTION_RACE: 2`** (2/2 **TRUE positives**, 0 FPs); `MT000, MT001, MT003–MT008, MG*, SG*`: all `0` |
| `emit-lean` (`Mint::Parser::Location`) | Cached/Cold | < 2s | 1 emitted / 0 skipped | — | — | 3 funcs emitted (`column`, `line`, `offset`), 8 skipped; **`lake env lean` exit=0** |
| `emit-lean` (`Mint::Installer::Semver`) | Cached | < 2s | 1 emitted / 0 skipped | — | — | 3 funcs emitted (`major`, `minor`, `patch`), 11 skipped; **`lake env lean` exit=0** |
| `emit-lean` (`--slice utils`) | Cached | < 2s | 0 emitted / 5 skipped | — | — | 0 funcs emitted, 24 skipped (`Hash` fields, `module`, `Float64`, `Time::Span`, `Char`, `AddChecked`); **`lake env lean` exit=0** |
| `repro` (`--format=agent` report) | — | — | — | — | — | **Crashed** with `JSON::SerializableError` (`counterexample` is Array in `agent` format vs `String?` in `json`) |
| `repro` (`--format=json` report) | — | — | — | — | — | Emitted `NEEDS_HARNESS` stub for `Mint::VLQ.to_vlq_signed` with exact counterexample `int = -2147483648_i32 (Int32::MIN)` |

### False Positive & Noise Summary (excluded from Bug Table)

- **`vcgen` named-VC false positives (4 in `utils`):**
  1. `Mint::SourceMapGenerator#get_source_index` (`src/utils/source_map_generator.cr:32:9`, `sources.size - 1`): counterexample `a = Int32::MIN`. Unreachable — `Array#size >= 0` (and `>= 1` immediately after `sources << file.path`).
  2. `Mint::SourceMapGenerator#get_source_name_index` (`src/utils/source_map_generator.cr:39:9`, `source_names.size - 1`): same missing `Array#size >= 0` axiom.
  3. `Mint::SourceMapGenerator#generate` (`src/utils/source_map_generator.cr:58:26`, `column - last`): counterexample `column = 0_i32, last = Int32::MIN`. Practically unreachable for valid non-negative source-map columns.
  4. `Mint::SourceMapGenerator#generate` (`src/utils/source_map_generator.cr:62:17`, `node.from.line - 1`): counterexample `a = Int64::MIN`. Practically unreachable — parser `Location#line` starts at `1` and only increments.
- **`vcgen` `"unknown"` diagnostic noise (10 in `utils`, 4 in `eval_mt`):**
  - Inner-line Lean errors (`failed to synthesize Decidable (a✝ = b✝)` and `typeclass instance problem is stuck ... Repr ?m.1314`) fall outside the `theorem <name>` header span, so `src/backend/vcgen.cr:652` records `vc_id: "unknown"`, inflating `gaps` above `total_vcs` (`16 > 10` in `utils`, `6 > 5` in `eval_mt`).
- **`sweep` false positives:** **0** (both `MT002_COLLECTION_RACE` hits on `Mint::Watcher#@state` are real data races; pure `utils` produced 0 diagnostics).

---

## Bug Table (15 Verified Real Bugs, P0 → P4)

| ID | Severity | Mode (ST/MT) | Source (VCGen/Sweep/Repro/Audit) | File:Line | Verified? | Description (1 line) | Impact (1 line) |
|---|---|---|---|---|---|---|---|
| MINT-01 | P0 | ST | Audit | `src/installer/repository.cr:160,189,218-220` | Yes | `url` and `target` from `mint.json` (and transitive deps) interpolated into `Process.run(..., shell: true)` without escaping. | Arbitrary OS command execution when running `mint install` on an untrusted `mint.json` or dependency. |
| MINT-02 | P0 | ST | Audit | `src/ls/sandbox.cr:37,44` | Yes | `sandbox/reset` and `sandbox/update` RPCs write attacker-supplied `file[0]` via `File.write_p(Path[@directory, file[0]], ...)` with no root check (`ls-web-socket` binds `0.0.0.0:3003`). | Remote arbitrary file write / overwrite outside the sandbox directory. |
| MINT-03 | P1 | ST | Audit | `src/ast/directives/file_based.cr:22-28,65` | Yes | `@inline`, `@asset`, `@svg`, and `@highlight-file` resolve `../` and leading `/` paths via `Path#expand` without containing within the project root before `File.read`. | Arbitrary host file read exfiltrated into compiled bundles (remotely exploitable in sandbox mode). |
| MINT-04 | P1 | ST | Audit | `src/parser.cr:187-196` | Yes | `Parser#word(position)` omits `current += 1` in `while (char = input[current]?) && !char.ascii_whitespace?` (called at `src/parsers/css_definition.cr:25` and `src/message.cr:81`). | Infinite loop and unbounded memory growth (DoS) on malformed CSS missing `;` (e.g., `color: red}`). |
| MINT-05 | P1 | ST | Audit | `src/ls/sandbox.cr:32-34` | Yes | `Sandbox#reset` calls `FileUtils.rm(file)` on every glob match under `@directory/**/*`, including subdirectories created by `File.write_p`. | Uncaught `File::Error` (`Is a directory`) crashes `sandbox/reset` on any multi-directory project. |
| MINT-06 | P1 | MT | Sweep + Audit | `src/utils/watcher.cr:12,25,30,37` | Yes | `Watcher#@state` / `@patterns` lack locking across `patterns=` and spawned `watch` (`MT002_COLLECTION_RACE`), `File.info` lacks TOCTOU rescue, and `@state = current` overwrites re-entrant `patterns=`. | Data race under MT, watcher crash on deleted files, and stale/clobbered watch state. |
| MINT-07 | P1 | MT | Audit | `src/reactor.cr:34,41,54` | Yes | `@sockets` and `@files` are mutated from `HTTP::Server`/`WebSocketHandler` fibers while iterated from `Watcher`'s spawned fiber without locking or rescuing `IO::Error` on `send`. | Single closed socket aborts reload and kills watcher fiber; concurrent delete skips live clients. |
| MINT-08 | P1 | ST | Audit | `src/type_checkers/bracket_access.cr:23,27` | Yes | Tuple bracket access uses raw `index.value.to_i` on `Array#[]?` and computes `index.value.to_i + 1` on error. | Negative index `{"a", 1}[-1]` falsely type-checks as `Number`; huge indices crash with `ArgumentError` or `OverflowError`. |
| MINT-09 | P2 | ST | VCGen | `src/utils/vlq.cr:60,62` | Yes | `VLQ.to_vlq_signed` evaluates `((-int) << 1) + 1` and `int << 1` in `Int32` with no bounds guard (`NegChecked` / `AddChecked` counterexample `Int32::MIN`). | Crashes with `OverflowError` on `Int32::MIN` and silently returns `"A"` (encoding of `0`) on `1 << 30`. |
| MINT-10 | P2 | ST | Audit | `src/installer/semver.cr:9-13` | Yes | `Semver.parse?` checks `chars.all?(&.number?)` (vacuously true for `""` and true for Unicode digits) and calls unchecked `to_i`. | `parse?` raises `ArgumentError` on `"1..2"`, `"١.0.0"`, and `"99999999999.0.0"` instead of returning `nil`. |
| MINT-11 | P2 | ST | Audit | `src/installer/repository.cr:77` | Yes | `Repository#versions` sorts parsed `Semver` values lexicographically via `.sort_by!(&.to_s).reverse!` instead of `Semver#<`. | Selects wrong package versions when double-digit numbers exist (`"9.0.0"` beats `"10.0.0"`, `"1.9.0"` beats `"1.10.0"`). |
| MINT-12 | P2 | ST | Audit | `src/lsp/message_parser.cr:24,26,41` | Yes | `read_header` calls `io.read_line` unguarded and uses `split(':')` instead of `split(':', 2)`; `parse` calls `content_length.to_i` unchecked into `io.read_string`. | Crashes LSP server on EOF (`IO::EOFError`), bad/negative `Content-Length` (`ArgumentError`), and drops headers containing `:`. |
| MINT-13 | P2 | ST | Audit | `src/parser.cr:110-112,431-454` | Yes | `previous_char` evaluates `input[position.offset - 1]?` at offset `0`; `last_non_whitespace_position` loops negatively on whitespace-only input and reads stale `previous_char`. | Wraps around to last character of file at offset `0` and produces negative `Location(@offset=-3, @column=-3)`. |
| MINT-14 | P2 | ST | Audit | `src/test_runner/browser.cr:32,38,95` | Yes | `BROWSER_PATHS[@browser]` indexes a `NamedTuple` with a dynamic `String`; unbuffered `@channel.send(nil)` in `stop` has no guard against duplicate `finish` calls. | Crashes with `KeyError` on unknown browser name (never reaches `:invalid_browser`) and can deadlock on double `finish`. |
| MINT-15 | P2 | ST | Audit | `src/utils/time_format.cr:30` | Yes | `TimeFormat.microseconds` computes `(time_f * MICROSECONDS_IN_SECOND).to_i` in `Int32` without clamping or using `Int64`. | Crashes with `OverflowError` for negative durations such as `TimeFormat.auto(-1.hour)`. |

### Additional Verified Observations (outside top-15 table)

- `src/utils/terminal_snippet.cr:178` — `TerminalSnippet.render("", "a.mint", 0_i64, 0_i64)` raises `IndexError: Index out of bounds`.
- `src/type_checker.cr:413` — `TypeChecker#ordinal(Int32::MIN)` raises `OverflowError: Arithmetic overflow` (`number.to_i.abs`).
- `src/ext/uri.cr:12` — `URI#file_path` on Unix returns percent-encoded `self.path` (`"/tmp/my%20project/Main.mint"`), breaking workspace paths with spaces.
- `src/reactor.cr:56` & `src/test_runner.cr:109` — `MIME.from_filename?(path).to_s || "text/plain"` evaluates to `""` because empty strings are truthy in Crystal.
- `src/ls/server.cr:31` — class-level `@@workspaces` hash mutated across WebSocket connections without synchronization.
- `src/utils/server.cr:20-22` — `while port_closed?(host, port); port += 1; end` has no upper bound (`65535`).
- `src/utils/cors.cr:9-10` — sets `Access-Control-Allow-Credentials: true` together with `Access-Control-Allow-Origin: *`.

---

## Repro Evidence Snippets (Crystal 1.22.3)

### 1. Core harness (`crystal run repro_mint.cr`)

```text
[B1 cmd_injection via Repository#clone]   ✔ Cloned evil (file:///nonexistent; touch /tmp/20261226-580378-18fiamwmint_eval_/cmd_inj_marker #)
RETURNED: true
[B2 sandbox Path traversal write (src/ls/sandbox.cr:37,44)] RETURNED: "exists=true content=\"pwned\""
[B3 file_based directive traversal (src/ast/directives/file_based.cr:22-28,65)] RETURNED: "TOP_SECRET_VALUE"
[B5 sandbox reset EISDIR (src/ls/sandbox.cr:32-34)] RAISED File::Error: Error deleting file: '/tmp/20261226-580378-18fiamwmint_eval_/sandbox/src': Is a directory
[B7 Watcher#info missing file (src/utils/watcher.cr:37)] RAISED File::NotFoundError: Unable to get file info: '/tmp/20261226-580378-18fiamwmint_eval_/vanished.mint': No such file or directory
[B8a Tuple[-1] type-checker wraparound (src/type_checkers/bracket_access.cr:23)] RETURNED: "PASSED TYPECHECK (should have failed!)"
[B8b Tuple[999999999999] OverflowError (src/type_checkers/bracket_access.cr:23)] RAISED ArgumentError: Invalid Int32: "999999999999"
[B8c Tuple[2147483647] +1 OverflowError (src/type_checkers/bracket_access.cr:27)] RAISED OverflowError: Arithmetic overflow
[B9a VLQ.encode(Int32::MIN) (src/utils/vlq.cr:60)] RAISED OverflowError: Arithmetic overflow
[B9b VLQ.encode(1 << 30) (src/utils/vlq.cr:62)] RETURNED: "A"
[B10a Semver.parse?('1..2') (src/installer/semver.cr:9-13)] RAISED ArgumentError: Invalid Int32: ""
[B10b Semver.parse?('١.0.0') (src/installer/semver.cr:9-13)] RAISED ArgumentError: Invalid Int32: "١"
[B10c Semver.parse?('99999999999.0.0') (src/installer/semver.cr:11)] RAISED ArgumentError: Invalid Int32: "99999999999"
[B11 Semver sort_by!(&.to_s).reverse! (src/installer/repository.cr:77)] RETURNED: ["9.0.0", "10.0.0", "1.9.0", "1.10.0"]
[B12a MessageParser EOF (src/lsp/message_parser.cr:24)] RAISED IO::EOFError: End of file reached
[B12b MessageParser colon in header (src/lsp/message_parser.cr:24,26)] RETURNED: nil
[B12c MessageParser bad Content-Length (src/lsp/message_parser.cr:41)] RAISED ArgumentError: Invalid Int32: "abc"
[B12d MessageParser negative Content-Length (src/lsp/message_parser.cr:41)] RAISED ArgumentError: Negative capacity
[B13a Parser#previous_char at offset 0 (src/parser.cr:111)] RETURNED: '\\'
[B13b Parser#last_non_whitespace_position (src/parser.cr:435)] RETURNED: Mint::Parser::Location(@offset=-3, @line=1, @column=-3)
[B14 TestRunner::Browser.new('safari') (src/test_runner/browser.cr:38)] RAISED KeyError: Missing named tuple key: "safari"
[B15 TimeFormat.auto(-1.hour) (src/utils/time_format.cr:30)] RAISED OverflowError: Arithmetic overflow
[BONUS TerminalSnippet.render('') (src/utils/terminal_snippet.cr:178)] RAISED IndexError: Index out of bounds
[BONUS TypeChecker#ordinal(Int32::MIN) (src/type_checker.cr:413)] RAISED OverflowError: Arithmetic overflow
[BONUS URI#file_path percent-encoded (src/ext/uri.cr:12)] RETURNED: "/tmp/my%20project/Main.mint"
[BONUS MIME fallback empty string (src/reactor.cr:56)] RETURNED: ""
```

### 2. Infinite loop & Watcher re-entrancy (`repro_word_loop.cr`)

```text
=== mode: css ===
Testing Mint::Parser.parse with `color: red}` (no whitespace before `}`)...
exit=124 (124=timeout/infinite loop)
=== mode: direct ===
Testing Mint::Parser#word(Location.new) directly...
exit=124 (124=timeout/infinite loop)
=== mode: reentrant ===
[B7-reentrant] scan(:modified) saw deleted f1? true (events=[{["/tmp/20261226-589704-1i6x2w4mint_mt_/A.mint"], :modified}])
exit=0
```

### 3. `Reactor` `@sockets` abort & concurrent delete (`crystal run repro_reactor_race.cr`)

```text
[MINT-07a closed socket] RAISED IO::Error: Closed stream; s2 received=[]
[MINT-07b concurrent delete] s1=["reload"] s2=[] s3=["reload"] (s2 SKIPPED!)
```

### 4. `sweep` `MT002_COLLECTION_RACE` output (`/tmp/mint_sweep.json`)

```json
{
  "types_scanned": 6,
  "functions_scanned": 32,
  "total_diagnostics": 2,
  "counts_by_code": {
    "MT002_COLLECTION_RACE": 2
  },
  "diagnostics": [
    {
      "code": "MT002_COLLECTION_RACE",
      "severity": "error",
      "message": "unsynchronized Set#clear on shared Mint::Watcher#@state without a lock (data race under -Dpreview_mt)",
      "span": { "file": ".../src/utils/watcher.cr", "line": 12, "column": 7 }
    },
    {
      "code": "MT002_COLLECTION_RACE",
      "severity": "error",
      "message": "unsynchronized Set#^ on shared Mint::Watcher#@state without a lock (data race under -Dpreview_mt)",
      "span": { "file": ".../src/utils/watcher.cr", "line": 25, "column": 14 }
    }
  ]
}
```

### 5. `CRYSTAL_WORKERS=4` stress test (`repro_mt_watcher_fast.cr`)

`CRYSTAL_WORKERS=4 timeout 15s crystal run -Dpreview_mt repro_mt_watcher_fast.cr` completed without crashing (`errors=0`) over 1,000 iterations because `Dir.glob` dominates wall time, masking the `Set#clear` vs `Set#^` race that `crystal-verifier sweep` caught statically (`MT002_COLLECTION_RACE`).

---

## Concrete `crystal-verifier` Lessons & Improvement Ideas

1. **Raise or remove `JSON::Builder` nesting limit (100) in `CirCache.save` and `extract`:** Deep compiler AST/typechecker functions easily produce CIR expression trees deeper than 100 levels. Use a custom flat/iterative JSON writer or higher max depth (or compact/binary cache format such as MessagePack) so full-repo `extract` and cached `check`/`sweep` work on compiler-scale repos like Mint.
2. **Include `--slice` (and resolved target list) in `CirCache.compute_key`:** Right now `src/cli.cr:234-235` hashes the raw manifest file, causing **silent cross-slice cache poisoning** (`--slice lsp_parser` returned `utils` gaps!). Fix by hashing `manifest.name + slice_targets` (or resolved `Manifest#to_json` after slice selection).
3. **Bound / prune `sweep` MHP & CIR lowering on compiler-scale call graphs:** Mint's `Mint::Workspace` transitively reaches `TypeChecker` / `Parser` / `Core.ast`, causing `sweep --no-cache` to stall >11 min at 10.6% RAM even when `targets` only lists 13 server/IO types. Add `--slice` filtering before interprocedural MHP/MT traversal or add a per-function timeout and progress logger.
4. **Fix `"unknown"` VC attribution in `vcgen.cr:652`:** Map inner-line Lean tactic errors (`failed to synthesize Decidable`, `Repr ?m.1314`) back to the enclosing `theorem <vc_id>` block and tag them as solver/emitter errors rather than inflating `gaps` past `total_vcs`.
5. **Unify `repro` JSON input schema with `--format=agent` (or emit a clear error):** `repro` crashed with `JSON::SerializableError` on `--format=agent` output because `counterexample` changed from `String?` to an array of objects.
6. **Add stdlib collection non-negativity axioms (`Array#size >= 0`, `String#size >= 0`, post-`<<` `size >= 1`):** Eliminates 2 of the 4 named-VC false positives in `utils` immediately (`sources.size - 1`, `source_names.size - 1`).
7. **Expand `emit-lean` coverage for pure utility code:** On `MintUtils`, 24/24 functions were skipped due to `module` kind (no `extend self`/module-method support), `AddChecked` prim op, `Char`, `Float64`, `Time::Span`, and `Hash` fields. Supporting module singleton functions and checked arithmetic ops in `emit-lean` would let `VLQ` and `Semver` emit directly into Lean.
8. **Add security & IO/parser taint/contract checks:** The two P0s (`shell: true` command injection in `Repository`, `Path` traversal in `Sandbox` + `FileBased` directives) and `LSP::MessageParser` crashes (0 VCs generated!) highlight huge high-value recall headroom beyond integer-overflow VCGen and MT collection races.
9. **Support `crystal-verifier` on `Int32` shifts & negative indexing:** `Mint::VLQ.encode(1 << 30)` silently wrapped to `"A"` and `Mint::Parser#previous_char` wrapped `input[0 - 1]?` to the last char — flagging signed shifts and potentially negative `Array#[]?` indices (like `{"a", 1}[-1]`) would catch both classes directly.
10. **Warn on deprecated `-Dpreview_mt` phrasing in `MT002` messages:** Crystal 1.22.3 warns that `-Dpreview_mt` is deprecated in favor of execution contexts; updating the diagnostic text keeps it aligned with Crystal 1.22.x+.
