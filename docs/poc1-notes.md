# PoC #1 Engineering Notes — Extracting & Verifying Production LavinMQ M1 Slices

## CIR & Compiler Hook Edge Cases Discovered on `lavinmq` (`22e14a3b`)

1. **Untyped stdlib annotations:** Crystal's `Annotation#type` raises `BUG: @[Deprecated(...)] has no type` when inspecting stdlib types during closed-world traversal. Resolved in `src/frontend/cir_dumper.cr` by using `ann.type?.try(&.to_s) || ann.path.to_s`.
2. **Template vs. instantiated `Def` bodies:** `Type#defs` stores uninstantiated method templates whose `body.type?` may remain `nil`. Resolved via `InstantiatedDefCollector` walking `Call#target_defs` and `Call#expanded` on the post-semantic AST.
3. **Top-level generic classes:** `RingConsistentHasher(T)` lives at the top-level namespace (not `LavinMQ::RingConsistentHasher`), and its `type.to_s` includes type parameters (`RingConsistentHasher(T)`). Resolved by stripping generic argument suffixes in `Manifest#matches_target?`.
4. **Compiler load order & `markd`:** Loading `compiler/requires.cr` directly pulls in `compiler/crystal/tools/doc` (`markd`). Requiring the core semantic/codegen files in `compiler/requires.cr` order with a minimal `Crystal::Command::Exit` enum preserves exact `MacroInterpreter` dispatch while avoiding `markd`.
5. **Ground-truth recall (3/3 Part A bugs):**
   - `RingConsistentHasher#get` line 38 (`@ring.first.last` wrap-around): reproduced in `PoC1_ConsistentHasher.lean` (`wrap_around_bug_reproduced`), fixed variant proved in isolated fixture.
   - `Deduper#dedup_ttl` & `MemoryCache#insert`: reproduced (`OverflowError` on negative `x-cache-ttl`, premature eviction on full-cache key update) and fixed invariants proved in `PoC1_Regressions.lean`.
   - `ConsumerOffsets.trim_to_size`: reproduced (`IndexError` when `max_size <= 0`) and fixed guard proved panic-free in `PoC1_Regressions.lean`.
6. **Functional PoCs & `check_byte` collision audit:**
   - `TopicBindingKey` / `RkIterator` (`PoC1_Topic.lean`): copy-by-value iterator equivalence to declarative AMQP 0-9-1 wildcards + tight polynomial step bound (`<= p.length * (w.length + 1)`).
   - `PacketIdLog` (`PoC1_PacketIdLog.lean`): MSB-always-set proof rejecting zero-filled crash tails, framing injectivity, and explicit XOR/MSB-mask collision witnesses documenting why non-zero torn tails can collide.
