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
- **Suppressing:** `fp_boot`, `fp_wrapper`, `fp_dead`, `fp_alias`, `wontfix`

Pass `--feedback .teinaguard-feedback.json` to `sweep`, `verify-bugs`, or `bug-hunt` to suppress previously triaged false positives.

## AI-Agent Daily Digest (`agent-digest`)

`agent-digest` merges findings across `sweep`/`verify-bugs`/`bug-hunt` JSONL outputs and `auto-verify` JSON coverage summaries, filters suppressed fingerprints, and emits either:
- a prioritized `priority_action_queue` plus `top_fp_buckets` and `learned_tool_improvements` (`--format=json`), or
- any unified report (`--format=markdown|sarif|html|agent-json`).

```bash
./bin/crystal-verifier agent-digest \
  --store .teinaguard-feedback.json \
  --inputs reports/daily/verify.jsonl,reports/daily/bughunt.jsonl \
  --coverage reports/daily/auto_verify.json \
  --format=json \
  -o reports/daily/agent_digest.json
```

Each `UnifiedFinding` includes a `recommended_action` for autonomous triage:
- `fix` — confirmed `PROVEN_BUG`, Lean `bv_decide` counterexample, or static `BUG00x`
- `annotate` — add `@[GuardedBy]`/`@[Invariant]` annotations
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
