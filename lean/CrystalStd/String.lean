import CrystalPrelude.Basic

namespace CrystalVerifier

/-- Model of Crystal `String` backed by raw `ByteArray` (NOT `Lean.String`).
    Crystal strings may contain arbitrary invalid UTF-8 byte sequences; byte identity
    is preserved without Unicode replacement or coercion. -/
structure CrystalString where
  bytes : ByteArray

instance : DecidableEq CrystalString := fun a b =>
  if h : a.bytes.data = b.bytes.data then
    isTrue (by
      cases a; cases b
      congr
      cases ‹ByteArray›; cases ‹ByteArray›
      simp_all)
  else
    isFalse (fun hab => h (by cases hab; rfl))

instance : Repr CrystalString where
  reprPrec s prec := reprPrec s.bytes.data.toList prec

def CrystalString.empty : CrystalString :=
  ⟨ByteArray.empty⟩

def CrystalString.ofBytes (bs : List UInt8) : CrystalString :=
  ⟨ByteArray.mk bs.toArray⟩

def CrystalString.bytesize (s : CrystalString) : Nat :=
  s.bytes.size

def CrystalString.isEmpty (s : CrystalString) : Bool :=
  s.bytes.size == 0

def CrystalString.toBytesList (s : CrystalString) : List UInt8 :=
  s.bytes.data.toList

def CrystalString.append (a b : CrystalString) : CrystalString :=
  ⟨a.bytes ++ b.bytes⟩

/-- Read byte at signed index (matching Crystal's negative byte indexing on raw bytes). -/
def CrystalString.byteAt (s : CrystalString) (idx : Int) : Except CrystalExn UInt8 :=
  let len := s.bytes.size
  let resolved : Int := if idx < 0 then Int.ofNat len + idx else idx
  if resolved < 0 || resolved >= Int.ofNat len then
    .error .indexError
  else
    .ok (s.bytes.get! resolved.toNat)

def CrystalString.startsWithByte (s : CrystalString) (b : UInt8) : Bool :=
  if s.bytes.size == 0 then false else s.bytes.get! 0 == b

/-- Arbitrary invalid UTF-8 bytes remain distinct in `CrystalString` (unlike lossy UTF-8 decoding). -/
theorem invalid_utf8_ff_ne_fe :
    CrystalString.ofBytes [0xFF] ≠ CrystalString.ofBytes [0xFE] := by
  intro h
  have hb : (CrystalString.ofBytes [0xFF]).toBytesList =
            (CrystalString.ofBytes [0xFE]).toBytesList :=
    congrArg CrystalString.toBytesList h
  simp [CrystalString.ofBytes, CrystalString.toBytesList] at hb

/-- Raw byte count is preserved even for invalid UTF-8 sequences. -/
theorem invalid_utf8_bytesize_preserved :
    (CrystalString.ofBytes [0xFF, 0xFE, 0xC0]).bytesize = 3 := by
  simp [CrystalString.ofBytes, CrystalString.bytesize, ByteArray.size]

end CrystalVerifier
