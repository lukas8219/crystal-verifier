---
name: crystal-formal-verify
description: Use crystal-verifier to detect concurrency races, checked arithmetic/cast/bounds bugs, scaffold Lean 4 proofs, and verify diffs in Crystal repositories.
---

# Crystal Formal Verification Workflow

Use `crystal-verifier` to keep both multi-threaded safety (`sweep`) and panic-freedom / domain invariants (`check`, `scaffold`, `verify`) green on Crystal repositories.

## Quick Loop (Zero-Config)

When `formal/verifier.toml` exists in the repo, no `-m` or `--crystal-path` flags are needed:

```bash
# 1. Check only changed files in compact agent JSON, prioritizing external boundaries (Tier A)
crystal-verifier check --git-diff main --format=agent --only-external

# 2. Run the unified verification gate (sweep + check ratchet + drift + Lean audit)
crystal-verifier verify --diff main --format=agent
```

## Triage & Reproduce

For every Tier A gap returned by `check --format=agent`:

1. Read `location`, `snippet`, `active_guards`, and `counterexample` (exact Crystal literals).
2. Generate or run a minimal reproducer:
   ```bash
   crystal-verifier repro --report formal/check_report.json --vc <vc_id> --run
   ```
3. Classify:
   - `CONFIRMED_RUNTIME` → fix the root cause (widen integer, add guard, use `to_u16?` / `[]?`) and add a regression spec.
   - `BLOCKED_BY_CALLER_PRECONDITION` → add `@[Requires("...")]` (or `[contracts]` in `formal/verifier.toml`) so callers must prove the precondition.
   - `NEEDS_HARNESS` → write a targeted `crystal spec` invoking the method with the decoded counterexample.

## Deep Invariants (Lean 4)

Use Lean 4 proofs only when unit tests are insufficient (lock-free atomics, consensus/replication, crash recovery, or subtle pure algorithms):

```bash
# Scaffold theorem + *_nonvacuous witness (auto-emits pure defs when eligible)
crystal-verifier scaffold --slice <name> --fn <Type#method> --out formal/lean/<Slice>Proofs.lean --check-goals

# Use CrystalPrelude.ArithLemmas + `crystal_bv_arith` to avoid BitVec boilerplate
# Then verify soundness (zero sorry, axiom whitelist, lean4checker --fresh):
crystal-verifier verify --force-lean
```

## Differential Trace Replay

For stateful systems modeled manually in Lean (e.g. Raft, MessageStore, prefetch state machines):

```bash
crystal-verifier diff-test --builtin-prefetch --seed 42 --steps 200 --traces-out tmp/prefetch.jsonl --driver-out spec/diff_prefetch_spec.cr
```

## Soundness Rules

- Never add `sorry`, `admit`, `native_decide`, `unsafe`, `partial def`, custom `axiom`, or `opaque`.
- Every conditional theorem requires a matching `*_nonvacuous` witness.
- Never suppress a real bug in `formal/mt_baseline.json` or `formal/vc_baseline.json`.
