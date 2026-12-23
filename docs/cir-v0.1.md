# CIR v0.1 — Crystal Intermediate Representation Specification

CIR v0.1 is the typed, post-semantic intermediate representation emitted by `crystal-verifier` after running Crystal 1.22.3's full closed-world semantic pass (`Program#semantic(node, cleanup: true)` with `no_codegen = true`).

## Design Goals

1. **Zero semantic ambiguity:** Every arithmetic, shift, cast, division, indexing, and union operation is represented by an explicit `PrimOp` rather than an overloaded operator name.
2. **Exact source provenance:** Every node carries a `Span { file, line, column }` pointing back to the original Crystal source file for actionable Gap Reports and bug reports.
3. **Deterministic serialization:** Canonical ordering of type definitions, functions, and keys guarantees byte-for-byte identical JSON output for identical inputs.
4. **Drift tracking:** Every CIR module embeds `drift_hash`, the transitive SHA-256 hash of the canonical typed AST of all sliced definitions.
5. **Effect-driven lowering:** Every function carries a least-upper-bound `Effect` bitmask/set from the Effect Lattice so the Lean 4 backend emits the lightest monad required.

## Effect Lattice

The `CIR::Effect` enum defines seven ordered capabilities:

| Effect | Lean 4 Lowering | Meaning |
| --- | --- | --- |
| `Pure` | `α` | Total, deterministic, no exceptions, no mutation, no shared access |
| `MayRaise` | `Except CrystalExn α` | May raise a typed `CrystalExn` |
| `LocalMut` | `ExceptT CrystalExn (StateM σ) α` | Mutates only fiber-local state (`struct` copy-on-pass or local ref) |
| `SharedRead` | Fractional permission `q` (`RWLock` / lease) | Reads state reachable from another fiber |
| `SharedMut` | Exclusive permission `1` (`Mutex` / atomic) | Mutates state reachable from another fiber |
| `CanYield` | Breaks atomic functionalization | May suspend the current fiber (`Fiber.yield`, `Channel`, I/O) |
| `UnsafePtr` | `MFile` lease / `Pointer(T)` contract | Raw pointer, `mmap`, or unchecked FFI access |

The lattice join (`a | b`) takes the union of effect flags; a function with no flags is `Pure`.

## Explicit Primitive Operations (`CIR::PrimOp`)

| `PrimOp` | Crystal 1.22.3 Semantics |
| --- | --- |
| `AddChecked`, `SubChecked`, `MulChecked` | Checked at receiver width/signedness; raises `OverflowError` on overflow |
| `AddWrap`, `SubWrap`, `MulWrap` | Wrapping `&+`, `&-`, `&*` at receiver width/signedness |
| `FloorDiv` | `//` floored integer division; `0` -> `DivisionByZeroError`; `Int::MIN // -1` -> `ArgumentError` |
| `FloorMod` | `%` floored modulo; `0` -> `DivisionByZeroError`; `Int::MIN % -1` -> `0` (no raise) |
| `TruncDiv` | `tdiv` truncated toward zero; `0` -> `DivisionByZeroError`; `Int::MIN.tdiv(-1)` -> `ArgumentError` |
| `TruncMod` | `remainder` truncated modulo; `0` -> `DivisionByZeroError`; `Int::MIN.remainder(-1)` -> `0` |
| `FloatDiv` | `Int#/` returning `Float64` |
| `CrystalShl`, `CrystalShr` | `count < 0` reverses direction via `count.abs` (`OverflowError` on `count::MIN`); `count >= bitwidth` returns `0` even for negative signed integers |
| `IntCastChecked` | Checked cast (`.to_i32`, `.to_u32`, etc.); raises `OverflowError` out of range |
| `IntCmpMixed` | Mixed signed/unsigned comparison guarding `signed < 0` before zero-extension |
| `UnionTagCheck` | `is_a?` closed union tag refinement |
| `UnionDowncastChecked` | `as(T)` raising `TypeCastError` on mismatch |
| `UnionDowncastNilable` | `as?(T)` returning `T | Nil` |
| `NotNilChecked` | `not_nil!` raising `NilAssertionError` on `nil` |
| `SliceIndexChecked` | `Slice`/`StaticArray` indexing checking `0 <= i < size` |
| `ArrayIndexSignedChecked` | `Array`/`Deque` signed indexing resolving `i < 0` to `size + i` before bounds check |
| `RawSpaceship` | Raw `<=>` without implying `LinearOrder` or `LawfulEqOrd` with `==` |

## The 8 Non-Negotiable Semantic Rules

1. Extract only via `Program#semantic(node, cleanup: true)` with `no_codegen = true` from the real closed-world root entrypoint.
2. Preserve `Int#/ : Float64`, floored `//` and `%`, `ArgumentError` on `Int::MIN // -1`, and `0` on `Int::MIN % -1`.
3. Preserve `<<` / `>>` negative-count reversal and `>= bitwidth -> 0` behavior.
4. Mixed-width arithmetic uses receiver width/signedness; mixed signed/unsigned comparisons guard `signed < 0` before `zext`.
5. Never derive `LinearOrder` / `LawfulEqOrd` automatically from `include Comparable`.
6. Model `Hash` / `Set` as insertion-ordered duplicate-free association lists (`h[k] = v` updates in-place); reject mutating `Hash.new { |h, k| ... }`.
7. Model `String` as `ByteArray` (arbitrary non-UTF-8 bytes allowed); apply negative index normalization for `Array` / `Deque`.
8. Preserve copy-on-pass value semantics for mutable `struct`s.

## Top-Level Module Structure

```json
{
  "version": "0.1",
  "entrypoint": "src/example.cr",
  "crystal_version": "1.22.3",
  "endianness": "little",
  "drift_hash": "<sha256-hex>",
  "types": [],
  "functions": [],
  "diagnostics": []
}
```
