# `crystal-verifier` Evaluation Report: `crystal-lang/shards`

## 1. Metadata & Setup

| Field | Value |
| --- | --- |
| Verifier | `/home/antigravity/lukas8219/crystal-verifier/bin/crystal-verifier` `v0.3.0` (commit `4fb58ae`) |
| Target Repo | `crystal-lang/shards` at `/home/antigravity/evals/crystal-lang__shards` |
| Target Commit | `f4595e7` (`f4595e712fb362eb447998981cbf03073d7136a0`, branch `master`) |
| Crystal / Host | Crystal `1.22.3` (LLVM `18.1.3`, `x86_64-pc-linux-gnu`) |
| VCS Tools on Host | `git 2.56.1` installed; `hg` and `fossil` not installed |
| Source Size | `37` `.cr` files, `4,365` LOC under `src/` |
| Entrypoint | `src/shards.cr` |
| Manifest | `/home/antigravity/evals/crystal-lang__shards/formal/verifier_eval.toml` (local, uncommitted) |

**Manifest Notes:**
- Initial evaluation wrote multi-line TOML arrays in `formal/verifier_eval.toml`. That exposed a silent parser bug in `crystal-verifier` v0.3.0's `Manifest.parse_toml` (see §5), so the manifest was updated to single-line arrays to properly exercise v0.3.0 slice isolation and `emit-lean`:
  - `targets = ["Shards*"]`
  - `shared_roots = ["Shards::Resolver", "Shards::GitResolver", "Shards::HgResolver", "Shards::FossilResolver", "Shards::Info", "Shards::MolinilloSolver"]`
  - `[boundaries] external_types = ["YAML::PullParser", "YAML::Builder", "URI", "IO", "Process", "File", "Dir"]`
  - 5 `[slices]`: `versions`, `lockfile`, `solver`, `resolvers`, `commands`.

---

## 2. Verifier Metrics & Benchmark (`v0.3.0`)

All runs used `timeout 180s` with `.formal-cache` cleared before the initial cold `extract`.

| Metric | Single-line TOML (Canonical) | Multi-line TOML (First Run, §5) | Notes |
| --- | --- | --- | --- |
| Cold `extract` | `18.451s` (`rc=0`) | `82.296s` (`rc=0`) | `65` types, `592` functions, `0` diagnostics, `drift=85ebb92d0e56` |
| Warm `extract` | `0.988s` (`rc=0`) | `0.735s` (`rc=0`) | **18.7× speedup** (v2) / **112.0× speedup** (v1, cold OS cache); output byte-identical (`diff -q`) |
| CIR JSON size | `4,375,028` bytes (`4.17 MiB`) | `4,375,028` bytes (`4.17 MiB`) | Compact cache file `.formal-cache/240cc6d0e1847517.cir.json`: `1,952,310` bytes (`1.86 MiB`) |
| `check --format=agent` (full) | `22.625s` (`rc=1`) | `17.487s` (`rc=1`) | `total_vcs=55`, `discharged=7`, `gaps=48` (`tier_a=20`, `tier_b=28`), `lean_errors=60` |
| `check --format=json` (full) | — | `20.573s` (`rc=1`) | Used to cross-check `repro` schema parity |
| `check --slice versions` | `11.987s` cold / `2.806s` warm (`rc=1`) | `22.209s` (`rc=1`) | `total_vcs=14`, `discharged=2`, `gaps=12` (`tier_a=0`, `tier_b=12`), `lean_errors=5` |
| `check --slice lockfile` | `19.880s` cold / `1.461s` warm (`rc=0`) | `27.963s` (`rc=1`) | `total_vcs=0`, `discharged=0`, `gaps=0`, `lean_errors=3` |
| `check --slice solver` | `19.701s` (`rc=1`) | `38.454s` (`rc=1`) | `total_vcs=5`, `discharged=1`, `gaps=4` (`tier_a=3`, `tier_b=1`), `lean_errors=6` |
| `check --slice resolvers` | `21.855s` cold / `5.587s` warm (`rc=1`) | `37.391s` (`rc=1`) | `total_vcs=21`, `discharged=2`, `gaps=19` (`tier_a=7`, `tier_b=12`), `lean_errors=26` |
| `check --slice commands` | `31.885s` (`rc=0`) | `43.377s` (`rc=1`) | `total_vcs=0`, `discharged=0`, `gaps=0`, `lean_errors=0` |
| `sweep` (full) | `17` diagnostics | `7` diagnostics (`1.775s`, `rc=0`) | v2: `MT002_COLLECTION_RACE=11`, `MT001_MULTIWORD_TEARING=6` (multi-line `shared_roots` parsed empty in v1) |
| `sweep --slice versions` | `0` diagnostics | `7` diagnostics (`1.122s`, `rc=0`) | `4` types, `39` functions |
| `sweep --slice lockfile` | `1` diagnostic | — | `4` types, `35` functions (`MT002_COLLECTION_RACE=1`) |
| `sweep --slice solver` | `10` diagnostics | — | `6` types, `114` functions (`MT001=4`, `MT002=6`) |
| `sweep --slice resolvers` | `6` diagnostics | `7` diagnostics (`1.451s`, `rc=0`) | `10` types, `177` functions (`MT001=3`, `MT002=3`) |
| `sweep --slice commands` | `0` diagnostics | — | `15` types, `54` functions |
| `emit-lean --slice versions --namespace Shards::Version` | `67` LOC (`3,813` B), `rc=0` | `850` LOC (`54,857` B), `rc=0` | `3` types, `2` funcs, `1` skipped type, `37` skipped funcs (`drift=c3bfd7b5c643`) |
| `lake env lean` on emitted Lean | **PASS** (`exit 0`, **0 errors, 0 warnings**) | **PASS** (`exit 0`, 0 errors, 6 warnings) | Emitted `namespace Shards.Version` / `end Shards.Version` |
| `repro --report <agent.json> --run` | `NEEDS_HARNESS` (`rc=0`) | `NEEDS_HARNESS` (`rc=0`) | Cleanly parsed both `--format=agent` and `--format=json` reports |

**Gap breakdown (`check --format=agent`, full `Shards*`):**
- `total_vcs = 55`, `discharged = 7` (`12.7%`), `gaps = 48` (`tier_a = 20`, `tier_b = 28`), `lean_errors = 60` (`37` `failed to synthesize Decidable`, `23` `typeclass instance problem is stuck ... Repr ?m`).
- By op: `NotNilChecked = 32`, `ArrayIndexSignedChecked = 8`, `AddChecked = 6`, `SubChecked = 2`.
- Invariants verified: `gaps <= total_vcs` (`48 <= 55`), `discharged + gaps == total_vcs` (`7 + 48 == 55`), `tier_a + tier_b == gaps` (`20 + 28 == 48`), **`0` `"unknown"` gaps** across full and all 5 slices.

---

## 3. `crystal-verifier` v0.3.0 Feature Verification

| v0.3.0 Feature | Status | Evidence |
| --- | --- | --- |
| Slice-safe deep cache (`.formal-cache/`) | **PASS** (single-line TOML) | 6 distinct cache files created: full `1,952,310` B, `resolvers` `660,219` B, `solver` `406,009` B, `commands` `287,222` B, `versions` `127,548` B, `lockfile` `107,644` B. |
| Warm-cache slice isolation | **PASS** (single-line TOML) | Warm `check --slice versions` (`2.806s`, `14` VCs / `12` gaps), `lockfile` (`1.461s`, `0` VCs / `0` gaps), and `resolvers` (`5.587s`, `21` VCs / `19` gaps) returned distinct, isolated summaries. |
| Lean error separation & `gaps <= total_vcs` | **PASS** | `gaps=48 <= total_vcs=55`; `lean_errors=60` reported separately with `0` `"unknown"` gaps on full and all 5 slices. |
| `repro --run` on `--format=agent` output | **PASS** | Both `/tmp/shards_v2_check_full.json` (`--format=agent`) and `/tmp/shards_check_full_json.json` (`--format=json`) parsed cleanly (`rc=0`) and emitted `NEEDS_HARNESS` with decoded counterexample `arr.size = 0_i32` for `vc_Shards_FossilResolver_commit_sha1_at_1_array_index_signed_checked`. |
| `emit-lean --namespace Shards::Version` sanitization | **PASS** | `Shards::Version` sanitized to `namespace Shards.Version` / `end Shards.Version`; compiled cleanly with `lake env lean` (`exit 0`, 0 errors, 0 warnings). |

### Audit of Verifier Findings (True Positives vs Noise / FPs)
- **`check` VCGen real hit (1):**
  - `vc_Shards_FossilResolver_commit_sha1_at_1_array_index_signed_checked` (`src/resolvers/fossil.cr:267:9`): `.lines[0]` raises `IndexError` on empty timeline output — **included as BUG-15**.
  - Note: `vc_Shards_FossilResolver_fossil_version_2_array_index_signed_checked` (`src/resolvers/fossil.cr:127:32`, `pieces[1].to_i8`) is also unguarded if `fossil version` omits a minor version dot, though not included in the top-15 table.
- **`check` VCGen noise / FPs (excluded from bug table):**
  - **`32 / 48` (`66.7%`) gaps are `NotNilChecked` on regex captures `$1`/`$2`/`$3` immediately after `=~` / `when /regex/`** (e.g., `src/versions.cr:45,48,184-191`, `src/spec.cr:19`, `src/config.cr:108`, `src/resolvers/{git,hg,fossil}.cr`), plus `$?` right after `Process.run` (`src/resolvers/git.cr:372`).
  - `src/cli.cr:84,88,102,116,150`: `args[1..-1]` / `args[1..]` are guarded by `command = args[0]? || DEFAULT_COMMAND` (`DEFAULT_COMMAND = "install"`).
  - `src/molinillo_solver.cr:55` (`deps.size + 1`), `src/resolvers/{git,hg,fossil}.cr` (`retries += 1` bounded by `< 3`), `src/errors.cr:54-63`: unreachable `Int32` overflow/underflow in practice.
- **`sweep` audit (`17` diagnostics in full single-line run):**
  - **Real unsynchronized shared state (13 of 17, mostly latent in CLI):**
    - `MT002_COLLECTION_RACE` on `Shards::Info#@installed` (`src/info.cr:16`, `Hash#clear`) and `Shards::MolinilloSolver` caches (`@search_results`, `@specs`, `@used_resolvers` at `src/molinillo_solver.cr:183,187,271,276`).
    - `MT001_MULTIWORD_TEARING` on `Shards::FossilResolver#@updated_cache` (`fossil.cr:339`), `Shards::GitResolver#@updated_cache` (`git.cr:300`), `Shards::HgResolver#@updated_cache` (`hg.cr:308`), `Shards::MolinilloSolver#@development` (`molinillo_solver.cr:17`).
    - `MT001_MULTIWORD_TEARING` on `Shards::Dependency#@requirement` (`dependency.cr:9`) and `Shards::Spec#@version` (`spec.cr:76`) — 16-byte unions written during construction/parsing.
  - **False positives / startup-only (4 of 17):**
    - `MT002_COLLECTION_RACE` on `const:ARGV` `Array#dup` (`src/cli.cr:144`) — `ARGV` is never mutated at runtime after startup.
    - `MT002_COLLECTION_RACE` on `const:RESOLVER_CLASSES` (`src/resolvers/resolver.cr:107,115,121`) — populated only during top-level `register_resolver` calls before `main`.
  - **Notable `sweep` miss:** `sweep` did **not** flag `RESOLVER_CACHE` (`src/resolvers/resolver.cr:104,129`), which is genuinely mutated at runtime and reproduced as a real multi-threaded race (**BUG-10**).

---

## 4. Verified Real Bugs (15 Bugs, 0 False Positives)

Severity scale: **P0** critical, **P1** high, **P2** medium, **P3** low, **P4** Martian backflip cow.

| ID | Sev | Location | Category | Summary | Discovery | Proof |
| --- | --- | --- | --- | --- | --- | --- |
| BUG-01 | **P0** | [`src/resolvers/fossil.cr:235,237`](file:///home/antigravity/evals/crystal-lang__shards/src/resolvers/fossil.cr#L235-L237) | OS Command Injection | `FossilResolver#install_sources` interpolates unquoted `local_fossil_file` and `install_path` directly into `Process.run(..., shell: true)` (`fossil.cr:485`), enabling RCE via shell metacharacters (e.g. `$(...)`) in shard `name`, cache path, or install path. | Manual audit | `crystal run` (fake `fossil` shim on `PATH`): `marker_exists=true` |
| BUG-02 | **P0** | [`src/package.cr:56-58,90-93`](file:///home/antigravity/evals/crystal-lang__shards/src/package.cr#L56-L93), [`src/dependency.cr:16`](file:///home/antigravity/evals/crystal-lang__shards/src/dependency.cr#L16), [`src/lock.cr:40`](file:///home/antigravity/evals/crystal-lang__shards/src/lock.cr#L40) | Path Traversal / Arbitrary `rm_rf` | Dependency `name` is never validated against `/`, `..`, or `.`. `Package#install_path` computes `File.join(Shards.install_path, name)`, and `Package#install` runs `Helpers.rm_rf(install_path)` before installing, wiping and replacing arbitrary directories outside `lib/`. | Manual audit | `crystal run`: `victim_file_exists=false`, `victim_is_symlink=true` |
| BUG-03 | **P1** | [`src/package.cr:120-147`](file:///home/antigravity/evals/crystal-lang__shards/src/package.cr#L120-L147) | Path Traversal / Arbitrary File Read | `Package#install_executables` passes `executables:` entries from `shard.yml` straight into `Path[install_path].join(Path["bin", name])`. Relative `../` sequences (when `bin/` exists inside the package) escape `install_path` and hardlink/copy arbitrary files into `Shards.bin_path`. | Manual audit | `crystal run`: `leaked_rel=true content="TOP_SECRET_REL"` |
| BUG-04 | **P1** | [`src/target.cr:8,24`](file:///home/antigravity/evals/crystal-lang__shards/src/target.cr#L8-L24), [`src/commands/build.cr:34`](file:///home/antigravity/evals/crystal-lang__shards/src/commands/build.cr#L34), [`src/commands/run.cr:49`](file:///home/antigravity/evals/crystal-lang__shards/src/commands/run.cr#L49) | Path Traversal / Arbitrary Write & Exec | `Target.new` does not validate `target.name`; `Commands::Build#build` writes `-o File.join(Shards.bin_path, target.name)` outside `bin/`, and `Commands::Run#run` executes it. | Manual audit | `crystal run`: `escaped_exists=true`, `escaped_inside_bin=false` |
| BUG-05 | **P1** | [`src/resolvers/git.cr:159,173,232,417`](file:///home/antigravity/evals/crystal-lang__shards/src/resolvers/git.cr#L159-L417) | Argument / Flag Injection | `GitResolver#commit_sha1_at` (`git.cr:232`) invokes `git log -n 1 --pretty=%H #{Process.quote(ref.to_git_ref)}` without `--end-of-options` (also missing on `git show` at lines 159/173 and `git ls-tree` at line 417). A `commit:` ref like `--output=<path>` causes `git` to write arbitrary files to disk. | Manual audit | `crystal run` (real `git 2.56.1`): `marker_exists=true`, wrote commit SHA |
| BUG-06 | **P1** | [`src/resolvers/git.cr:235-253,402-413`](file:///home/antigravity/evals/crystal-lang__shards/src/resolvers/git.cr#L235-L253), [`src/resolvers/hg.cr:243-260,407-418`](file:///home/antigravity/evals/crystal-lang__shards/src/resolvers/hg.cr#L243-L260), [`src/resolvers/fossil.cr:271-292`](file:///home/antigravity/evals/crystal-lang__shards/src/resolvers/fossil.cr#L271-L292) | Path Traversal / Arbitrary `rm_rf` & Collision | `parse_uri` extracts unanchored scp-style `host` (e.g. `git@../victim:repo.git`), and `local_path` joins it into `Shards.cache_path` without normalization or containment checks; `origin_changed?` then triggers `Helpers.rm_rf` on directories outside `cache_path`. `FossilResolver#local_path` also drops `uri.path` when `uri.host` is present, colliding all repos on the same host. | Manual audit | `crystal run` (real `git`): `git_escapes_cache=true`, `hg_escapes_cache=true`, `fossil_collision=true`, `victim_exists_after_update=false` |
| BUG-07 | **P1** | [`src/lock.cr:83-85`](file:///home/antigravity/evals/crystal-lang__shards/src/lock.cr#L83-L85) | YAML Injection / Lockfile Poisoning | `Lock.write` formats `package.name`, `package.resolver.source`, and `package.version.value` via raw string interpolation with no YAML escaping. Newlines inject forged shard entries (including `path:` resolvers) that round-trip through `Lock.from_yaml`. | Manual audit | `crystal run`: injected `evil@9.9.9 (path:/tmp/evil)` parsed back |
| BUG-08 | **P2** | [`src/package.cr:129-138`](file:///home/antigravity/evals/crystal-lang__shards/src/package.cr#L129-L138) | Symlink Follow / Arbitrary Write | For a dangling symlink at `Shards.bin_path/<exe>`, `File.exists?` returns `false`, `File.link` raises `File::AlreadyExistsError` (caught by `rescue File::Error`), and the fallback `FileUtils.cp` opens and writes through the symlink target outside `bin/`. | Manual audit | `crystal run`: `outside_target_exists=true` |
| BUG-09 | **P2** | [`src/commands/check.cr:45`](file:///home/antigravity/evals/crystal-lang__shards/src/commands/check.cr#L45) | Unbounded Recursion / Crash (DoS) | `Commands::Check#verify` recurses into `lock.spec.dependencies` with no visited set. Cyclic `shard.yml`/`shard.lock` entries crash `shards check` with stack overflow (`SIGSEGV`). | Manual audit | `crystal run` (`ulimit -s 8192`): `Stack overflow`, exit `11` (`SIGSEGV`) |
| BUG-10 | **P2** | [`src/resolvers/resolver.cr:104,129`](file:///home/antigravity/evals/crystal-lang__shards/src/resolvers/resolver.cr#L104-L129) | MT Data Race | Unsynchronized global `RESOLVER_CACHE` `Hash` with non-atomic `||=` lookup-and-insert in `Resolver.find_resolver`. Concurrent calls under multi-threading create duplicate `Resolver` instances for identical keys (and risk `Hash` corruption). | Manual audit (missed by `sweep`) | `crystal run -Dexecution_context` (`Fiber::ExecutionContext::Parallel`, 4 workers): `cache_object_mismatches=451` |
| BUG-11 | **P2** | [`src/versions.cr:128-145`](file:///home/antigravity/evals/crystal-lang__shards/src/versions.cr#L128-L145) | Logic / Ordering Violation | `Versions.compare` violates transitivity when `only_zeroes?` advances a numeric segment into a prerelease segment and returns `b_segment <=> a_segment` directly, ignoring remaining trailing segments. `Versions.sort` produces input-order-dependent results. | Manual audit | `crystal run`: `compare("1.0-alpha","1.0-0.alpha")=0`, `compare("1.0-0.alpha","1.0-alpha.1")=0`, `compare("1.0-alpha","1.0-alpha.1")=1` |
| BUG-12 | **P2** | [`src/versions.cr:25-27,53-62,121-141`](file:///home/antigravity/evals/crystal-lang__shards/src/versions.cr#L25-L141) | Integer Overflow / Wrong Ordering | `Segment#to_i?` parses into `Int32?`, returning `nil` for numeric segments `>= 2_147_483_648`. Those segments silently fall through to the prerelease/string branches (`1.2147483648 < 1.0`, `1.9999999999 > 1.10000000000`). | Manual audit | `crystal run`: `compare("1.2147483648","1.0")=1`, `compare("1.9999999999","1.10000000000")=-1` |
| BUG-13 | **P2** | [`src/resolvers/hg.cr:22-24,44-46,66-68`](file:///home/antigravity/evals/crystal-lang__shards/src/resolvers/hg.cr#L22-L68) | Query / Revset Injection | `HgBranchRef#to_hg_revset`, `HgTagRef#to_hg_revset`, and `HgBookmarkRef#to_hg_revset` interpolate user-controlled strings unescaped into double-quoted Mercurial revset literals, allowing `"` to break out into arbitrary revset expressions. | Manual audit | `crystal run`: `branch("x") or all() or branch("y") and head()` |
| BUG-14 | **P2** | [`src/commands/command.cr:73`](file:///home/antigravity/evals/crystal-lang__shards/src/commands/command.cr#L73) | Wrong Output Path | `Command#write_lockfile` passes literal `LOCK_FILENAME` (`"shard.lock"`) instead of `lockfile_path`, writing the lockfile into `Dir.current` instead of `@path` whenever invoked on a different directory. | Manual audit | `crystal run`: `proj_lock_exists=false`, `caller_cwd_lock_exists=true` |
| BUG-15 | **P3** | [`src/resolvers/fossil.cr:267`](file:///home/antigravity/evals/crystal-lang__shards/src/resolvers/fossil.cr#L267) | Unhandled Crash (`IndexError`) | `FossilResolver#commit_sha1_at` calls `.lines[0]` on `fossil timeline ... -n 1` output without checking for empty output, raising `IndexError`. | **`crystal-verifier` VCGen** (`vc_Shards_FossilResolver_commit_sha1_at_1_array_index_signed_checked`) | `crystal run` (fake `fossil` shim): `caught=IndexError: Index out of bounds` |

**Note on candidate verification (excluded, 0 FPs kept):**
- Cyclic resolution in `MolinilloSolver#solve` was tested and **excluded**: `lib/molinillo` already raises `Molinillo::CircularDependencyError`.
- Absolute paths in `executables:` were tested and **excluded**: Crystal's `Path["bin", "/abs"]` joins relative to `bin/`; only relative `../` traversal (BUG-03) succeeded.
- `ParseError#to_s` with relative default filename `"shard.yml"` was tested and **excluded**: it formatted cleanly without raising.
- `2026122601.0.0` was initially tested under BUG-12 and **excluded** from the overflow claim because `2_026_122_601 <= Int32::MAX` (`2_147_483_647`).

---

## 5. Raw Reproduction Outputs

```text
>>> bug01_fossil_cmdi.cr
I: Fetching https://example.com/repo
marker_exists=true
install_dir=/tmp/20261226-688242-5b7eksshards_bug01/lib/pkg$(touch /tmp/20261226-688242-5b7eksshards_bug01/PWNED)
EXIT=0

>>> bug02_dep_name_traversal.cr
victim_file_exists=false
victim_is_symlink=true
victim_target=/tmp/20261226-688625-1ijoeymshards_bug02/evil_src
EXIT=0

>>> bug03_executables_traversal.cr
leaked_rel=true content="TOP_SECRET_REL"
EXIT=0

>>> bug04_target_traversal.cr
I: Building: ../../escaped_bin
escaped_exists=true
escaped_inside_bin=false
EXIT=0

>>> bug05_git_flag_injection.cr
I: Fetching file:///tmp/20261226-691526-16hqmz5shards_bug05/repo
marker_exists=true
marker_content="4eb9ee1e388b65e657e7fa268a3d23d30ffbeb51"
EXIT=0

>>> bug06_cache_traversal.cr
git_local_path=/tmp/20261226-697799-1v43y80shards_bug06/cache/../victim/repo.git
git_normalized=/tmp/20261226-697799-1v43y80shards_bug06/victim/repo.git
git_escapes_cache=true
hg_escapes_cache=true
fossil_collision=true (/tmp/20261226-697799-1v43y80shards_bug06/cache/example.com)
I: Fetching git@../victim:repo.git
victim_exists_after_update=false
sentinel_exists_after_update=false
EXIT=0

>>> bug07_lock_yaml_injection.cr
--- GENERATED shard.lock ---
# This file is automatically generated by Shards.
# DO NOT EDIT
version: 2.0
shards:
  legit:
    git: https://github.com/org/legit.git
    version: 1.0.0

  evil:
    path: /tmp/evil
    version: 9.9.9

parsed_shards=["legit@1.0.0 (git:https://github.com/org/legit.git)", "evil@9.9.9 (path:/tmp/evil)"]
EXIT=0

>>> bug09_dangling_symlink_cp.cr
outside_target_exists=true
outside_target_content="#!/bin/sh\necho EVIL_PAYLOAD\n"
EXIT=0

>>> bug10_check_cycle_stackoverflow.cr (ulimit -s 8192)
Stack overflow (e.g., infinite or very deep recursion)
[0x55c48c4cf046] *Shards::Commands::Check#installed?<Shards::Dependency>:Bool +2422 ...
[0x55c48c4ce178] *Shards::Commands::Check#verify<Array(Shards::Dependency)>:Nil +216 ...
EXIT_BUG10=11

>>> bug13_mt_resolver_cache_race.cr (crystal run -Dexecution_context)
rounds=20 workers=4 iterations=200 errors=0 cache_object_mismatches=451
EXIT_BUG13=0

>>> bug11_versions_nontransitive.cr
compare("1.0-alpha", "1.0-0.alpha") = 0
compare("1.0-0.alpha", "1.0-alpha.1") = 0
compare("1.0-alpha", "1.0-alpha.1") = 1
sort([a,b,c]) = ["1.0-alpha", "1.0-0.alpha", "1.0-alpha.1"]
sort([c,a,b]) = ["1.0-alpha.1", "1.0-alpha", "1.0-0.alpha"]
EXIT=0

>>> bug12_versions_int32_overflow.cr
compare("1.2147483648", "1.0") = 1 (claims 1.2147483648 < 1.0)
compare("1.2147483648", "1.2") = 1 (claims 1.2147483648 < 1.2)
compare("1.9999999999", "1.10000000000") = -1 (claims 1.9999999999 > 1.10000000000)
compare("1.2", "1.2147483648") = -1 (claims 1.2 > 1.2147483648)
compare("1.10", "1.2147483648") = -1 (claims 1.10 > 1.2147483648)
EXIT=0

>>> bug16_candidates.cr (BUG-13: Hg revset injection)
branch=branch("x") or all() or branch("y") and head()
tag=tag("t") or all() or tag("z")
bookmark=bookmark("m") or all() or bookmark("w")
EXIT=0

>>> bug14_write_lockfile_cwd.cr
I: Resolving dependencies
proj_lock_exists=false
caller_cwd_lock_exists=true
I: Writing shard.lock
EXIT=0

>>> bug15_fossil_empty_timeline_indexerror.cr
caught=IndexError: Index out of bounds
EXIT=0
```

*Honesty notes on tool availability:* `fossil` and `hg` are not installed in this VM, so BUG-01 and BUG-15 used a minimal fake `fossil` shim on `PATH` (for BUG-01, `/bin/sh` executes `$(touch ...)` prior to invoking `fossil`), and BUG-13 verified `to_hg_revset` output directly in Crystal. All other 12 bugs ran natively against real Crystal stdlib/FS/git `2.56.1` binaries.

---

## 6. Concrete v0.4 `crystal-verifier` Lessons

1. **Fix `Manifest.parse_toml` multi-line array parsing (high priority).**
   In `src/frontend/manifest.cr:84-118`, `parse_toml` splits line-by-line and calls `parse_string_array("[")` on multi-line TOML arrays, silently returning `[]`. Even worse, `CirDumper#selected_type?` (`src/frontend/cir_dumper.cr:129`) treats an empty `targets`/`slice` list as "scan all user-defined types" (`63` types including reopened stdlib `YAML` and `YAML::PullParser`!). Either support multi-line TOML arrays properly (or use a real TOML parser) and **fail loudly** when a named `[slices]` entry parses to `[]`.
2. **Eliminate regex-capture `NotNilChecked` false positives (66.7% of gaps here).**
   `32` of `48` gaps (`66.7%`) in `shards` were `$1`/`$2`/`$3` inside `if x =~ /.../` or `when /.../` branches, plus `$?` right after `Process.run`. Teaching `VCGen` that a matching `=~` / `case/when Regex` branch implies `$~ != nil` (and `Process.run` implies `$? != nil`) would cut `shards`'s gap noise by ~two-thirds immediately.
3. **Track `||=` / lazy-cache mutations on class-level `Hash` constants in `sweep`.**
   `sweep` caught `const:RESOLVER_CLASSES` (populated only at top-level startup before threads spawn) and `const:ARGV` (read-only `Array#dup`), while **missing `RESOLVER_CACHE`** (`src/resolvers/resolver.cr:104,129`), which is mutated at runtime via `||=` and reproduced a real 451-mismatch MT race (`BUG-10`). Ignore `Array#dup` (read-only copy) and top-level module-init writes, and model `Hash#||=` on private constants/class vars inside methods.
4. **Fix `DecidableEq`/`Repr` derivation errors in `check` Lean emission (`60` `lean_errors`).**
   Every single Lean error in full `check` (`37` `failed to synthesize Decidable`, `23` `Repr ?m` stuck on metavariables) stemmed from generated structures with incomplete/polymorphic type annotations — even though `emit-lean --slice versions` compiled cleanly with 0 errors and 0 warnings. Suppressing `deriving DecidableEq, Repr` on structs containing unresolved fields (or emitting `DecidableEq` only when all fields satisfy it) would make Lean checking dramatically cleaner.
5. **Expand `emit-lean` recursion check and collection helpers.**
   `emit-lean --slice versions` skipped `Shards::Versions.compare` (which contains a `loop`, not recursion) and its callers (`matches_approximate?`, `matches_operator?`, `matches_single_pattern?`, `sort`) as "recursive or mutually recursive function", leaving only 2 trivial getters emitted. Separating `loop` from true recursion and adding basic `CrystalString` (`includes?`, `each_char`, `partition`) / `List` (`all?`, `any?`, `select`, `reject`) models would let Lean verify real algorithmic slices like `Shards::Versions`.
6. **Add a security-audit rule pack (`SEC001`–`SEC004`) to `sweep`.**
   14 of the 15 real bugs in `shards` were security/correctness issues invisible to `MT001`/`MT002` and arithmetic/nil VCGen: `Process.run(..., shell: true)` with string interpolation (`BUG-01`), unvalidated `File.join` / `Path#join` path traversal into `rm_rf` / `File.link` / `-o` (`BUG-02`–`04`, `06`), `git` commands missing `--end-of-options` (`BUG-05`), unescaped YAML/query string builders (`BUG-07`, `13`), and `File.exists?` + `FileUtils.cp` dangling-symlink TOCTOU (`BUG-08`). Lightweight taint/sink checks in `sweep` would have surfaced nearly all P0–P1 bugs automatically.
7. **Support Crystal 1.22.3 `-Dexecution_context` (`Fiber::ExecutionContext::Parallel`) in `repro` / docs.**
   `-Dpreview_mt` now emits a deprecation warning in Crystal 1.22.3; MT repro harnesses should target `-Dexecution_context` with `Fiber::ExecutionContext::Parallel`.
