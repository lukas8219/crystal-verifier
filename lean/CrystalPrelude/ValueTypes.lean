import CrystalPrelude.Basic
import CrystalPrelude.Int

namespace CrystalVerifier

/-- Closed nilable union `T | Nil` with `not_nil!`, `is_a?`, and checked `as(T)`. -/
def notNil {α : Type} (x : Option α) : Except CrystalExn α :=
  match x with
  | some v => .ok v
  | none   => .error .nilAssertionError

/-- Closed two-branch union type `A | B`. -/
inductive Union2 (α β : Type) where
  | inl (v : α)
  | inr (v : β)
  deriving DecidableEq, Repr

def Union2.isLeft {α β : Type} : Union2 α β → Bool
  | .inl _ => true
  | .inr _ => false

def Union2.asLeft {α β : Type} : Union2 α β → Except CrystalExn α
  | .inl v => .ok v
  | .inr _ => .error .typeCastError

def Union2.asRight {α β : Type} : Union2 α β → Except CrystalExn β
  | .inl _ => .error .typeCastError
  | .inr v => .ok v

def Union2.asLeft? {α β : Type} : Union2 α β → Option α
  | .inl v => some v
  | .inr _ => none

/-- Model of LavinMQ's `SegmentPosition`-like `Comparable` where `==` includes `priority`
    while `<=>` ignores `priority`. Demonstrates why `LinearOrder` MUST NOT be auto-derived. -/
structure PriorityPos where
  segment  : BitVec 32
  position : BitVec 32
  priority : BitVec 8
  deriving DecidableEq, Repr

def PriorityPos.rawCmp (a b : PriorityPos) : Int :=
  if a.segment.toNat != b.segment.toNat then
    rawSpaceshipInt a.segment.toNat b.segment.toNat
  else
    rawSpaceshipInt a.position.toNat b.position.toNat

/-- Witness showing `rawCmp a b = 0` does NOT imply `a = b` (so `LawfulEqOrd` would prove `False`). -/
theorem comparable_not_antisymmetric :
    ∃ a b : PriorityPos, PriorityPos.rawCmp a b = 0 ∧ a ≠ b :=
  ⟨⟨1, 10, 0⟩, ⟨1, 10, 5⟩, by decide, by decide⟩

/-- Bit-flag enum helper (`@[Flags]`). -/
structure Flags (w : Nat) where
  bits : BitVec w
  deriving DecidableEq, Repr

def Flags.includes {w : Nat} (self mask : Flags w) : Bool :=
  (self.bits &&& mask.bits) == mask.bits

end CrystalVerifier
