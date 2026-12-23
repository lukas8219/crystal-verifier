# PoC #2 — LavinMQ `-Dpreview_mt` Full-Codebase Audit Report

- **Target:** `/home/antigravity/lukas8219/lavinmq/src/lavinmq.cr` (baseline commit `22e14a3be8c2bf6c35dc084bc1844d863060b230`)
- **Manifest:** `targets/lavinmq_m2_mt.toml`
- **AST Drift Hash:** `2968b735068d`
- **Scope:** **493 types, 5,319 functions** extracted via closed-world `Program#semantic(node, cleanup: true)` (`no_codegen = true`).
- **Machine-readable output:** `reports/lavinmq_m2_mt_report.json`

## Summary Counts

| Diagnostic | Count |
| --- | --- |
| `MT002_COLLECTION_RACE` | 168 |
| `MT001_MULTIWORD_TEARING` | 73 |
| `MT007_UNGUARDED_FIELD_ACCESS` | 38 |
| **Total** | **279** |

## Representative Findings

- **`MT007_UNGUARDED_FIELD_ACCESS`:**
  - `LavinMQ::AMQP::Channel#@unacked` read without holding `@unacked_lock` (matches Management HTTP read hazard in `lukas8219/lavinmq#1`).
  - `LavinMQ::AMQP::Consumer#@has_capacity` read without holding `@capacity_lock` (paired with TOCTOU stall proved in `lean/LavinMQ/PoC2_Prefetch.lean`).
  - `LavinMQ::MQTT::Client#@socket` read outside `@write_lock`.
- **`MT002_COLLECTION_RACE`:**
  - Unsynchronized `Hash#[]=`, `Hash#[]?`, and `Hash#clear` on shared `LavinMQ::Auth::PermissionCache#@cache`.
- **`MT001_MULTIWORD_TEARING`:**
  - Multi-word union / struct ivars across shared singletons (`SNIHost#@amqp_tls_context`, `#@http_tls_context`, `#@mqtt_tls_context`, etc.).

## Lean 4 Proof (`lean/LavinMQ/PoC2_Prefetch.lean`)

- **`baseline_toctou_stall_trace` & `baseline_toctou_stall_of_pos`:** Formally reproduces the permanent consumer delivery stall (`hasCapacity = false ∧ unacked < prefetchCount`) under the two-step baseline transition.
- **`sync_deliver_preserves_inv`, `sync_ack_preserves_inv`, `sync_never_stalls`, `sync_no_drop_no_double_count`:** Proves the synchronized isolated state machine preserves `unacked ≤ prefetchCount`, `(hasCapacity = true ↔ unacked < prefetchCount)`, and `delivered = acked + unacked`.
- **`restore_unacked_preserves_strict_mono`:** Proves `UnackedDeque` stays strictly monotonic under `basic_recover` / `restore_unacked` (required for `bsearch_index`).
- Audited with `lean4checker --fresh`, zero `sorry`, strictly `{propext, Quot.sound}`.
