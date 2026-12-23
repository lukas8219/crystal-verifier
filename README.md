# crystal-verifier

Reverse formal verification pipeline for Crystal (`Crystal -> CIR v0.1 -> Lean 4`) with differential conformance testing against Crystal 1.22.3, automated spec-free verification conditions (`simp`/`omega`/`bv_decide`), `-Dpreview_mt` concurrency/monitor/lock-order auditing, fractional permissions, mmap lease contracts, and Crash Hoare Logic.

## Prerequisites

- Crystal 1.22.3 (LLVM 18.1.3)
- `llvm-18-dev` (required because Crystal's compiler links `llvm` for ABI queries; zero LLVM codegen runs during extraction)
- `libgc-dev`
- `elan` with `leanprover/lean4:v4.16.0` (pinned in `lean/lean-toolchain`)

## Quick Start

```bash
make bin/crystal-verifier
make test
make lean
make audit-axioms
make conformance
```

## Architecture

- `src/cir/` — CIR v0.1 typed post-semantic intermediate representation and Effect Lattice (`Pure`, `MayRaise`, `LocalMut`, `SharedRead`, `SharedMut`, `CanYield`, `UnsafePtr`).
- `src/frontend/` — Closed-world `Crystal::Compiler` hook (`no_codegen = true`, `cleanup: true`), target manifest slicer, `yield` inliner, `SubsetGate`, and deterministic CIR dumper with transitive SHA-256 AST drift hash.
- `src/backend/` — Value-type lowering (`BitVec`), control-flow desugaring, Lean 4 emitter, and automated spec-free VCGen.
- `src/analysis/` — `preview_mt` escape analysis, tearing/race/FFI auditors (`MT001`–`MT004`), `@[GuardedBy]` monitor checker, reentrancy detector (`MT005`), and instance-sensitive lock-order graph (`MT006`).
- `src/conformance/` — Differential conformance runner comparing Crystal 1.22.3 binaries against compiled Lean 4 binaries on return values, states, and exact exception classes.
- `lean/` — `CrystalPrelude`, `CrystalStd`, `CrystalVC`, `CrystalCSL`, `CrystalStorage`, and `LavinMQ` verification models and proofs.
- `scripts/audit_axioms.sh` — `lean4checker --fresh`, strict `#print axioms` whitelist (`{propext, Quot.sound, Classical.choice}`), forbidden-construct scan, and non-vacuity witness check.
- `targets/` — External target manifests for auditing real repositories without modifying their source.

## License

Apache-2.0
