import CrystalPrelude.Basic

namespace CrystalVerifier

/-- Target endianness parameter (`SystemEndian` resolves explicitly, e.g., `little` on x86_64/aarch64). -/
inductive Endianness where
  | little
  | big
  deriving DecidableEq, Repr

/-- Read-only slice (`Slice(UInt8)` / `Bytes`) backed by `ByteArray` with explicit offset and length. -/
structure BytesView where
  data   : ByteArray
  offset : Nat
  len    : Nat

instance : DecidableEq BytesView := fun a b =>
  if hd : a.data.data = b.data.data then
    if ho : a.offset = b.offset then
      if hl : a.len = b.len then
        isTrue (by
          cases a; cases b
          cases ‹ByteArray›; cases ‹ByteArray›
          simp_all)
      else
        isFalse (fun h => hl (by cases h; rfl))
    else
      isFalse (fun h => ho (by cases h; rfl))
  else
    isFalse (fun h => hd (by cases h; rfl))

instance : Repr BytesView where
  reprPrec s prec :=
    Repr.addAppParen
      ("BytesView.mk " ++ reprArg s.data.data.toList ++ " " ++ reprArg s.offset ++ " " ++ reprArg s.len)
      prec

def BytesView.ofArray (xs : List UInt8) : BytesView :=
  let ba := ByteArray.mk xs.toArray
  ⟨ba, 0, ba.size⟩

def BytesView.size (s : BytesView) : Nat := s.len

/-- Bounds-checked byte read `slice[i]`. Raises `IndexError` when out of bounds. -/
def BytesView.get (s : BytesView) (i : Nat) : Except CrystalExn UInt8 :=
  if i >= s.len || s.offset + i >= s.data.size then
    .error .indexError
  else
    .ok (s.data.get! (s.offset + i))

/-- Bounds-checked sub-slicing `slice[start, count]`. -/
def BytesView.subslice (s : BytesView) (start count : Nat) : Except CrystalExn BytesView :=
  if start > s.len || count > s.len - start || s.offset + start + count > s.data.size then
    .error .indexError
  else
    .ok ⟨s.data, s.offset + start, count⟩

/-- Read unsigned 16-bit integer with explicit endianness. -/
def BytesView.readU16 (s : BytesView) (pos : Nat) (endian : Endianness) :
    Except CrystalExn (BitVec 16) := do
  let b0 ← s.get pos
  let b1 ← s.get (pos + 1)
  let v : Nat := match endian with
    | .little => b0.toNat + b1.toNat * 256
    | .big    => b0.toNat * 256 + b1.toNat
  pure (BitVec.ofNat 16 v)

/-- Read unsigned 32-bit integer with explicit endianness. -/
def BytesView.readU32 (s : BytesView) (pos : Nat) (endian : Endianness) :
    Except CrystalExn (BitVec 32) := do
  let b0 ← s.get pos
  let b1 ← s.get (pos + 1)
  let b2 ← s.get (pos + 2)
  let b3 ← s.get (pos + 3)
  let v : Nat := match endian with
    | .little => b0.toNat + b1.toNat * 256 + b2.toNat * 65536 + b3.toNat * 16777216
    | .big    => b0.toNat * 16777216 + b1.toNat * 65536 + b2.toNat * 256 + b3.toNat
  pure (BitVec.ofNat 32 v)

/-- Read unsigned 64-bit integer with explicit endianness. -/
def BytesView.readU64 (s : BytesView) (pos : Nat) (endian : Endianness) :
    Except CrystalExn (BitVec 64) := do
  let lo ← s.readU32 pos endian
  let hi ← s.readU32 (pos + 4) endian
  let v : Nat := match endian with
    | .little => lo.toNat + hi.toNat * (2 ^ 32)
    | .big    => lo.toNat * (2 ^ 32) + hi.toNat
  pure (BitVec.ofNat 64 v)

/-- SystemEndian defaults to little-endian on x86_64/aarch64 targets. -/
def BytesView.readU32System (s : BytesView) (pos : Nat) (targetEndian : Endianness := .little) :
    Except CrystalExn (BitVec 32) :=
  s.readU32 pos targetEndian

/-- Reading past `len` always raises `IndexError`. -/
theorem bytes_get_oob (s : BytesView) (i : Nat) (h : i >= s.len) :
    s.get i = .error .indexError := by
  simp [BytesView.get, h]

theorem bytes_get_oob_nonvacuous :
    ∃ (s : BytesView) (i : Nat), i >= s.len :=
  ⟨BytesView.ofArray [1, 2], 2, by simp [BytesView.ofArray, ByteArray.size]⟩

end CrystalVerifier
