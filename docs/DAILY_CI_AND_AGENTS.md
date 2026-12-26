# Daily CI, Human Review UX, and AI-Agent Workflow

Teinaguard (`crystal-verifier`) ships two complementary tools built on the same typed CIR frontend:

1. **ST → MT Migration Auditor** (`sweep` + `verify-bugs`) — detects races, tearing, `CanYield` reentrancy, lock-order deadlocks, and asymmetric locks when moving from `parallelism = 1` to `Fiber::ExecutionContext::Parallel`, and runs a bounded 2-fiber interleaving simulator to synthesize shortest concrete traces (`PROVEN_BUG`, `REFUTED_SAFE`, `NEEDS_TRIAGE`).
2. **Bug Finder + Automated Formal Verification** (`bug-hunt` + `auto-verify`) — detects general runtime/concurrency bugs (`BUG001`–`BUG005`) and runs **zero-manual-Lean** formal verification by emitting total Lean 4 definitions (`PureFunctionEmitter`), path-sensitive panic-freedom VCs (`VCGen` + `bv_decide`), and monitor obligations (`@[GuardedBy]`/`@[Invariant]`) outside `lean/`.

## Output Formats

All four analysis commands (`sweep`, `verify-bugs`, `bug-hunt`, `auto-verify`) support both machine- and human-friendly formats:

| Format | Flag | Audience | Purpose |
|---|---|---|---|
| JSONL | `--format=jsonl` | Scripts / benchmarks | One record per line (corpus telemetry, CI diffs) |
| JSON | `--format=json` | Scripts / APIs | Structured payload with metadata |
| Text | `--format=text` | Terminal review | Compact human-readable diagnostics with traces |
| SARIF 2.1.0 | `--format=sarif` | GitHub Code Scanning / IDEs | Inline PR annotations with `partialFingerprints` & `relatedLocations` |
| Markdown | `--format=markdown` | PR comments / daily summaries | Summary table, Formal Coverage Matrix, top proven bugs |
| HTML | `--format=html` | Human reviewers | Self-contained single-file interactive dashboard (client-side filtering, traces, Lean counterexamples, snippets, XSS-escaped) |
| Agent JSON | `--format=agent-json` | AI agents | Unified schema with stable fingerprints, `context_snippet`, `recommended_action`, and prioritized `next_steps` |

## Persistent Feedback Memory (`.teinaguard-feedback.json`)

Humans and AI agents record triage verdicts keyed by **line-insensitive SHA-256 fingerprints**, so editing unrelated lines does not invalidate prior triage:

```bash
# Record a confirmed false positive (automatically suppressed on future runs)
./bin/crystal-verifier feedback record \
  --store .teinaguard-feedback.json \
  --fp <sha256> \
  --rule MT001 \
  --root "App::Config#@port" \
  --verdict fp_boot \
  --actor human \
  --note "Mutated only before HTTP server starts"

# Record a confirmed true positive
./bin/crystal-verifier feedback record \
  --store .teinaguard-feedback.json \
  --fp <sha256> \
  --rule MT002 \
  --root "Chat#:sockets" \
  --verdict tp \
  --actor agent

# Inspect recorded entries and learned tool-improvement buckets
./bin/crystal-verifier feedback list --store .teinaguard-feedback.json
./bin/crystal-verifier feedback stats --store .teinaguard-feedback.json
```

Allowed verdicts:
- **Non-suppressing:** `tp`, `fixed`
- **Suppressing:** `fp_boot`, `fp_move`, `fp_wrapper`, `fp_dead`, `fp_alias`, `fp_vc`, `fp_other`, `wontfix`

Flag aliases for `feedback record`: `--fingerprint` (for `--fp`), `--state-root` (for `--root`), `--reason` (for `--note`), and `-q` / `--quiet` (suppress JSON echo). Pass `--help`/`-h` to any subcommand (`sweep`, `verify-bugs`, `bug-hunt`, `auto-verify`, `feedback <action>`, `agent-digest`) for usage; invalid flags or verdicts print a concise error and exit `1` without a stacktrace.

Pass `--feedback .teinaguard-feedback.json` to `sweep`, `verify-bugs`, or `bug-hunt` to suppress previously triaged false positives. Both `bug-hunt` and `auto-verify` skip third-party `lib/` shard files by default; pass `--include-deps` to include them. `learned_tool_improvements` tailors recommendations per `(rule_id, verdict)` (for example, region-isolation / ownership transfer tracking for `fp_move`, VCGen precision for `fp_vc`, and nil-guard tracking for `BUG002`/`fp_wrapper`).

## AI-Agent Daily Digest (`agent-digest`)

`agent-digest` merges findings across `sweep`/`verify-bugs`/`bug-hunt` JSONL outputs and `auto-verify` JSON coverage summaries, backfills omitted `rule_id`s in feedback stats from `--inputs`/`--coverage` by fingerprint, filters suppressed fingerprints, **deduplicates `BUG001`/`BUG002`/`BUG003` against all Lean VCs (discharged, active, or feedback-suppressed) at the same `{file, line}`**, **excludes `REFUTED_SAFE` entries from `active_findings`** (reporting `refuted_safe_count` separately), and emits either:
- a signal-density-ranked `priority_action_queue` (default cap `--queue-limit=50`, `<=0` for unlimited; breaks ties by `-suppressed_sites_count`; exposes `total_queue_items`, `queue_truncated`, `migration_tier`, `witness_write_method`, `locks_on_write`/`locks_on_read` for sweep/verify findings, plus `message`, `conflict_location`, `conflict_method`, `suppressed_sites_count`, `counterexample`, `vc_id`, and `lean_location` when present) plus `top_fp_buckets`, `learned_tool_improvements`, and `coverage_summary` (`vcs_total`, `vcs_discharged`, `vcs_failed_gaps`, `fns_with_failed_vcs`) (`--format=json`), or
- any unified report (`--format=markdown|sarif|html|agent-json`).

Queue ranking prioritizes high-signal concurrency races and high-signal VCs ahead of integer-overflow VCs and telemetry counters:
1. Asymmetric-lock `PROVEN_BUG`
2. `PROVEN_BUG` `MT002` / `MT006` / `PROVEN_COLLECTION_CORRUPTION`
3. `BUG004` (blocking call under lock)
4. Non-`_stats_` `PROVEN_LOST_UPDATE`
5. `MT005` (`CanYield` reentrancy)
6. Remaining non-`_stats_` `MT001` `PROVEN_BUG`
7. High-signal Lean 4 `bv_decide` counterexamples (`VC_FLOORDIV`, `VC_TRUNCDIV`, `VC_FLOORMOD`, `VC_TRUNCMOD`, `VC_INTCASTCHECKED`, `VC_SLICEINDEXCHECKED`, `VC_ARRAYINDEXSIGNEDCHECKED`)
8. `BUG001` / `BUG003` / `BUG005`
9. `BUG002`
10. Other Lean 4 `bv_decide` counterexamples (`VC_ADDCHECKED`, `VC_SUBCHECKED`, `VC_MULCHECKED`, etc.)
11. `@_stats_` `MT001`
12. `MT007` / `UNVERIFIED` / `STATIC_DETECTED`
13. `NEEDS_TRIAGE` (including `LEAN_OPAQUE_VC` and `VC_TOOL_ERROR`)

```bash
./bin/crystal-verifier agent-digest \
  --store .teinaguard-feedback.json \
  --inputs reports/daily/verify.jsonl,reports/daily/bughunt.jsonl \
  --coverage reports/daily/auto_verify.json \
  --root-dir . \
  --queue-limit=50 \
  --format=json \
  -o reports/daily/agent_digest.json
```

Each `UnifiedFinding` includes `location` (`"file:line"` or `"file:line:column"` for VCs), `asymmetric_lock` (`Bool`), optional `column`, `vc_id`, `lean_location`, and `recommended_action`:
- `fix` — confirmed `PROVEN_BUG`, genuine Lean `bv_decide` counterexample (`GapEntry#kind == "counterexample"`), or static `BUG00x`
- `annotate` — add `@[GuardedBy]`/`@[Invariant]` annotations
- `triage` — opaque Lean abstraction (`GapEntry#kind == "opaque_abstraction"`, mapped to `NEEDS_TRIAGE` / `LEAN_OPAQUE_VC`, never `PROVEN_BUG`)
- `report_tool_bug` — verifier/Lean error (`GapEntry#kind == "tool_error"`, mapped to `NEEDS_TRIAGE` / `VC_TOOL_ERROR`, never `PROVEN_BUG`)
- `suppress` — `REFUTED_SAFE` candidate to record in `.teinaguard-feedback.json`
- `write_lean_theorem` — complex stateful/protocol property (e.g., Raft/clustering) requiring hand-written Lean 4 proofs

## Daily CI Pipeline

Run locally or via [`.github/workflows/daily-audit.yml`](file:///home/antigravity/lukas8219/crystal-verifier/.github/workflows/daily-audit.yml):

```bash
./scripts/daily_ci_audit.sh \
  --out-dir reports/daily \
  --manifest targets/lavinmq.yml \
  --max-fns 100 \
  --max-vcs 50 \
  --baseline .teinaguard-baseline.json \
  --feedback .teinaguard-feedback.json \
  tmp/corpus/lavinmq/src/lavinmq.cr
```

Generated artifacts in `--out-dir`:
- `sweep.jsonl`, `verify.jsonl`, `bughunt.jsonl`, `auto_verify.json`
- `lean_certs/` — generated `AutoPure.lean` and `AutoVCs.lean` (always outside protected `lean/`)
- `report.sarif` — uploaded to GitHub Code Scanning
- `report.html` — self-contained interactive human review dashboard
- `report.md` — concise summary report
- `agent.json` & `agent_digest.json` / `agent_digest.md` — structured AI-agent triage inputs

### Continuous Improvement Loop

1. **Daily CI** runs `scripts/daily_ci_audit.sh` and uploads SARIF + HTML + Agent JSON artifacts.
2. **Humans** open `report.html` (or inline GitHub Code Scanning alerts from `report.sarif`) to approve fixes and mark remaining noise.
3. **AI Agents** consume `agent.json` and `agent_digest.json`, fix `PROVEN_BUG` items first using exact interleaving traces or Lean counterexamples, record verdicts via `feedback record`, and inspect `learned_tool_improvements` to target the next verifier precision upgrade.
4. **Formal Proof Boundary**: Pure functions and guarded panic-freedom VCs are verified automatically with zero manual Lean; hand-written Lean theorems under `lean/` remain reserved for complex protocols, raw `mmap` storage, and clustering invariants.
