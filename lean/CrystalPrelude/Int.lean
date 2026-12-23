import CrystalPrelude.Basic

namespace CrystalVerifier

/-- Minimum signed integer value for width `w > 0`. -/
def signedMin (w : Nat) : Int := -(2 ^ (w - 1) : Int)

/-- Maximum signed integer value for width `w > 0`. -/
def signedMax (w : Nat) : Int := (2 ^ (w - 1) - 1 : Int)

/-- Maximum unsigned integer value for width `w`. -/
def unsignedMax (w : Nat) : Int := (2 ^ w - 1 : Int)

/-- Wrap an unbounded `Int` into `BitVec w`. -/
def intToBitVec (w : Nat) (n : Int) : BitVec w :=
  BitVec.ofInt w n

/-- Checked conversion from `Int` to signed `BitVec w`. Raises `OverflowError`. -/
def checkedSigned (w : Nat) (n : Int) : Except CrystalExn (BitVec w) :=
  if n < signedMin w || n > signedMax w then
    .error .overflowError
  else
    .ok (BitVec.ofInt w n)

/-- Checked conversion from `Int` to unsigned `BitVec w`. Raises `OverflowError`. -/
def checkedUnsigned (w : Nat) (n : Int) : Except CrystalExn (BitVec w) :=
  if n < 0 || n > unsignedMax w then
    .error .overflowError
  else
    .ok (BitVec.ofInt w n)

/-- Crystal checked signed arithmetic (`+`, `-`, `*`). Receiver width determines result width. -/
def addSignedChecked {w : Nat} (a : BitVec w) (b : Int) : Except CrystalExn (BitVec w) :=
  checkedSigned w (a.toInt + b)

def subSignedChecked {w : Nat} (a : BitVec w) (b : Int) : Except CrystalExn (BitVec w) :=
  checkedSigned w (a.toInt - b)

def mulSignedChecked {w : Nat} (a : BitVec w) (b : Int) : Except CrystalExn (BitVec w) :=
  checkedSigned w (a.toInt * b)

/-- Crystal wrapping signed/unsigned arithmetic (`&+`, `&-`, `&*`). -/
def addWrap {w : Nat} (a b : BitVec w) : BitVec w := a + b
def subWrap {w : Nat} (a b : BitVec w) : BitVec w := a - b
def mulWrap {w : Nat} (a b : BitVec w) : BitVec w := a * b

/-- Crystal checked unsigned arithmetic (`+`, `-`, `*`). Receiver width determines result width. -/
def addUnsignedChecked {w : Nat} (a : BitVec w) (b : Int) : Except CrystalExn (BitVec w) :=
  checkedUnsigned w (Int.ofNat a.toNat + b)

def subUnsignedChecked {w : Nat} (a : BitVec w) (b : Int) : Except CrystalExn (BitVec w) :=
  checkedUnsigned w (Int.ofNat a.toNat - b)

def mulUnsignedChecked {w : Nat} (a : BitVec w) (b : Int) : Except CrystalExn (BitVec w) :=
  checkedUnsigned w (Int.ofNat a.toNat * b)

/-- Floored integer division (`//`) matching Crystal 1.22.3 `/usr/share/crystal/src/int.cr:111-118`.
    `Int::MIN // -1` raises `ArgumentError` (NOT `OverflowError`). -/
def floorDivSigned {w : Nat} (a b : BitVec w) : Except CrystalExn (BitVec w) :=
  if b.toInt == 0 then
    .error .divisionByZeroError
  else if a.toInt == signedMin w && b.toInt == -1 then
    .error .argumentError
  else
    .ok (BitVec.ofInt w (Int.fdiv a.toInt b.toInt))

/-- Floored modulo (`%`) matching Crystal 1.22.3.
    `Int::MIN % -1` returns `0` without raising. -/
def floorModSigned {w : Nat} (a b : BitVec w) : Except CrystalExn (BitVec w) :=
  if b.toInt == 0 then
    .error .divisionByZeroError
  else if a.toInt == signedMin w && b.toInt == -1 then
    .ok (0 : BitVec w)
  else
    .ok (BitVec.ofInt w (Int.fmod a.toInt b.toInt))

/-- Truncated division (`tdiv`) matching Crystal 1.22.3.
    `Int::MIN.tdiv(-1)` raises `ArgumentError`. -/
def truncDivSigned {w : Nat} (a b : BitVec w) : Except CrystalExn (BitVec w) :=
  if b.toInt == 0 then
    .error .divisionByZeroError
  else if a.toInt == signedMin w && b.toInt == -1 then
    .error .argumentError
  else
    .ok (BitVec.ofInt w (Int.tdiv a.toInt b.toInt))

/-- Truncated remainder (`remainder`) matching Crystal 1.22.3.
    `Int::MIN.remainder(-1)` returns `0` without raising. -/
def truncModSigned {w : Nat} (a b : BitVec w) : Except CrystalExn (BitVec w) :=
  if b.toInt == 0 then
    .error .divisionByZeroError
  else if a.toInt == signedMin w && b.toInt == -1 then
    .ok (0 : BitVec w)
  else
    .ok (BitVec.ofInt w (Int.tmod a.toInt b.toInt))

/-- Right shift signed (`>>`) matching Crystal 1.22.3 (`/usr/share/crystal/src/int.cr:272-280`).
    `count < 0` reverses direction via `count.abs` (`OverflowError` if `count == signedMin cw`).
    `count >= w` returns `0` even for negative signed integers (`(-1_i32) >> 32 == 0`). -/
def crystalShrSigned {w : Nat} (x : BitVec w) (count : Int) (countWidth : Nat := 32) :
    Except CrystalExn (BitVec w) :=
  if count < 0 then
    if count == signedMin countWidth then
      .error .overflowError
    else
      let sh := (-count).toNat
      if sh >= w then .ok (0 : BitVec w) else .ok (x <<< sh)
  else
    let sh := count.toNat
    if sh >= w then .ok (0 : BitVec w) else .ok (BitVec.sshiftRight x sh)

/-- Left shift signed (`<<`) matching Crystal 1.22.3 (`/usr/share/crystal/src/int.cr:294-302`). -/
def crystalShlSigned {w : Nat} (x : BitVec w) (count : Int) (countWidth : Nat := 32) :
    Except CrystalExn (BitVec w) :=
  if count < 0 then
    if count == signedMin countWidth then
      .error .overflowError
    else
      let sh := (-count).toNat
      if sh >= w then .ok (0 : BitVec w) else .ok (BitVec.sshiftRight x sh)
  else
    let sh := count.toNat
    if sh >= w then .ok (0 : BitVec w) else .ok (x <<< sh)

/-- Right shift unsigned (`>>`) matching Crystal 1.22.3. -/
def crystalShrUnsigned {w : Nat} (x : BitVec w) (count : Int) (countWidth : Nat := 32) :
    Except CrystalExn (BitVec w) :=
  if count < 0 then
    if count == signedMin countWidth then
      .error .overflowError
    else
      let sh := (-count).toNat
      if sh >= w then .ok (0 : BitVec w) else .ok (x <<< sh)
  else
    let sh := count.toNat
    if sh >= w then .ok (0 : BitVec w) else .ok (x >>> sh)

/-- Mixed signed/unsigned `<` comparison guarding `signed < 0` before zero-extension. -/
def ltSignedUnsigned {ws wu : Nat} (a : BitVec ws) (b : BitVec wu) : Bool :=
  if a.toInt < 0 then
    true
  else
    a.toInt < Int.ofNat b.toNat

/-- Raw spaceship `<=>` returning `-1`, `0`, or `1` without deriving `LinearOrder`. -/
def rawSpaceshipInt (a b : Int) : Int :=
  if a > b then 1 else if a < b then -1 else 0

/-- Key semantic theorem: Crystal `(-1_i32) >> 32 == 0`, unlike `BitVec.sshiftRight`. -/
theorem neg_one_i32_shr_32_eq_zero :
    crystalShrSigned (BitVec.ofInt 32 (-1)) 32 32 = .ok (0 : BitVec 32) := by
  simp [crystalShrSigned]

/-- Key semantic theorem: `Int32::MIN // -1` raises `ArgumentError` (not `OverflowError`). -/
theorem i32_min_fdiv_neg_one_is_argument_error :
    floorDivSigned (BitVec.ofInt 32 (signedMin 32)) (BitVec.ofInt 32 (-1)) =
      .error .argumentError := by
  simp [floorDivSigned, signedMin]

/-- Key semantic theorem: `Int32::MIN % -1` returns `0` without raising. -/
theorem i32_min_fmod_neg_one_is_zero :
    floorModSigned (BitVec.ofInt 32 (signedMin 32)) (BitVec.ofInt 32 (-1)) =
      .ok (0 : BitVec 32) := by
  simp [floorModSigned, signedMin]

/-- Mixed-width comparison theorem: negative `i64` is always `<` any `u64`. -/
theorem neg_i64_lt_any_u64 (a : BitVec 64) (b : BitVec 64) (h : a.toInt < 0) :
    ltSignedUnsigned a b = true := by
  simp [ltSignedUnsigned, h]

theorem neg_i64_lt_any_u64_nonvacuous :
    ∃ (a : BitVec 64), a.toInt < 0 :=
  ⟨BitVec.ofInt 64 (-1), by decide⟩

end CrystalVerifier
