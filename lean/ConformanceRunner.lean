import CrystalPrelude
import CrystalStd
import LavinMQ

namespace CrystalVerifier.Conformance

open CrystalVerifier

def fmtBv {w : Nat} (r : Except CrystalExn (BitVec w)) : String :=
  match r with
  | .ok v    => formatOutcome (.ok (toString v.toInt))
  | .error e => formatOutcome (.error e)

def fmtBvU {w : Nat} (r : Except CrystalExn (BitVec w)) : String :=
  match r with
  | .ok v    => formatOutcome (.ok (toString v.toNat))
  | .error e => formatOutcome (.error e)

def fmtBool (b : Bool) : String :=
  formatOutcome (.ok (if b then "true" else "false"))

/-- Simple line-oriented dispatcher covering M0 smoke vectors and M1 BitVec/union edge cases. -/
def evalLine (line : String) : String :=
  let s := line.trim
  if s.isEmpty then
    ""
  else
    let parts := s.splitOn "|"
    match parts with
    | ["smoke_ok", "41"] => formatOutcome (.ok "42")
    | ["smoke_exn", "OverflowError"] => formatOutcome (.error .overflowError)
    | ["smoke_exn", "ArgumentError"] => formatOutcome (.error .argumentError)
    | ["smoke_exn", "DivisionByZeroError"] => formatOutcome (.error .divisionByZeroError)
    | ["smoke_exn", "IndexError"] => formatOutcome (.error .indexError)
    | ["smoke_exn", "KeyError"] => formatOutcome (.error .keyError)
    | ["smoke_exn", "NilAssertionError"] => formatOutcome (.error .nilAssertionError)
    | ["smoke_exn", "TypeCastError"] => formatOutcome (.error .typeCastError)
    | ["fdiv_i32", a, b] =>
      let av := BitVec.ofInt 32 (a.toInt!)
      let bv := BitVec.ofInt 32 (b.toInt!)
      fmtBv (floorDivSigned av bv)
    | ["fmod_i32", a, b] =>
      let av := BitVec.ofInt 32 (a.toInt!)
      let bv := BitVec.ofInt 32 (b.toInt!)
      fmtBv (floorModSigned av bv)
    | ["tdiv_i32", a, b] =>
      let av := BitVec.ofInt 32 (a.toInt!)
      let bv := BitVec.ofInt 32 (b.toInt!)
      fmtBv (truncDivSigned av bv)
    | ["tmod_i32", a, b] =>
      let av := BitVec.ofInt 32 (a.toInt!)
      let bv := BitVec.ofInt 32 (b.toInt!)
      fmtBv (truncModSigned av bv)
    | ["shr_i32", a, c] =>
      let av := BitVec.ofInt 32 (a.toInt!)
      fmtBv (crystalShrSigned av (c.toInt!) 32)
    | ["shl_i32", a, c] =>
      let av := BitVec.ofInt 32 (a.toInt!)
      fmtBv (crystalShlSigned av (c.toInt!) 32)
    | ["shr_u32", a, c] =>
      let av := BitVec.ofNat 32 (a.toNat!)
      fmtBvU (crystalShrUnsigned av (c.toInt!) 32)
    | ["add_i32", a, b] =>
      let av := BitVec.ofInt 32 (a.toInt!)
      fmtBv (addSignedChecked av (b.toInt!))
    | ["add_wrap_u8", a, b] =>
      let av := BitVec.ofNat 8 (a.toNat!)
      let bv := BitVec.ofInt 8 (b.toInt!)
      formatOutcome (.ok (toString (addWrap av bv).toNat))
    | ["add_checked_u8", a, b] =>
      let av := BitVec.ofNat 8 (a.toNat!)
      fmtBvU (addUnsignedChecked av (b.toInt!))
    | ["cast_u32", a] =>
      fmtBvU (checkedUnsigned 32 (a.toInt!))
    | ["lt_i64_u64", a, b] =>
      let av := BitVec.ofInt 64 (a.toInt!)
      let bv := BitVec.ofNat 64 (b.toNat!)
      fmtBool (ltSignedUnsigned av bv)
    | ["union_as_left", tag, v] =>
      let u : Union2 Int Int := if tag == "L" then .inl (v.toInt!) else .inr (v.toInt!)
      match u.asLeft with
      | .ok x    => formatOutcome (.ok (toString x))
      | .error e => formatOutcome (.error e)
    | ["not_nil", tag, v] =>
      let o : Option Int := if tag == "S" then some (v.toInt!) else none
      match notNil o with
      | .ok x    => formatOutcome (.ok (toString x))
      | .error e => formatOutcome (.error e)
    | ["raw_cmp_prio", s1, p1, r1, s2, p2, r2] =>
      let a : PriorityPos := ⟨BitVec.ofNat 32 (s1.toNat!), BitVec.ofNat 32 (p1.toNat!), BitVec.ofNat 8 (r1.toNat!)⟩
      let b : PriorityPos := ⟨BitVec.ofNat 32 (s2.toNat!), BitVec.ofNat 32 (p2.toNat!), BitVec.ofNat 8 (r2.toNat!)⟩
      formatOutcome (.ok (toString (PriorityPos.rawCmp a b)))
    | ["bytes_u32_le", b0, b1, b2, b3] =>
      let bv := BytesView.ofArray [b0.toNat!.toUInt8, b1.toNat!.toUInt8, b2.toNat!.toUInt8, b3.toNat!.toUInt8]
      fmtBvU (bv.readU32 0 .little)
    | ["bytes_u32_be", b0, b1, b2, b3] =>
      let bv := BytesView.ofArray [b0.toNat!.toUInt8, b1.toNat!.toUInt8, b2.toNat!.toUInt8, b3.toNat!.toUInt8]
      fmtBvU (bv.readU32 0 .big)
    | ["bytes_sub_get", start, len, idx] =>
      let bv := BytesView.ofArray [10, 20, 30, 40, 50]
      let r : Except CrystalExn UInt8 := do
        let sub ← bv.subslice (start.toNat!) (len.toNat!)
        sub.get (idx.toNat!)
      match r with
      | .ok v    => formatOutcome (.ok (toString v.toNat))
      | .error e => formatOutcome (.error e)
    | ["find_first_ge", limit, target] =>
      match findFirstGe 64 (limit.toNat!) (target.toNat!) with
      | .ok (some v) => formatOutcome (.ok (toString v))
      | .ok none     => formatOutcome (.ok "null")
      | .error e     => formatOutcome (.error e)
    | ["arr_neg", idx] =>
      let a := CrystalArray.ofList [10, 20, 30]
      match a.get (idx.toInt!) with
      | .ok v    => formatOutcome (.ok (toString v))
      | .error e => formatOutcome (.error e)
    | ["deque_neg", idx] =>
      let d := CrystalDeque.ofList [100, 200, 300]
      match d.get (idx.toInt!) with
      | .ok v    => formatOutcome (.ok (toString v))
      | .error e => formatOutcome (.error e)
    | ["hash_inplace_order"] =>
      let h := (((CrystalHash.empty : CrystalHash String Int).set "a" 1).set "b" 2).set "a" 99
      match h.shift? with
      | some ((k, v), h') => formatOutcome (.ok ("\"" ++ k ++ ":" ++ toString v ++ ":" ++ String.intercalate "," h'.keys ++ "\""))
      | none              => formatOutcome (.ok "null")
    | ["hash_del_reinsert"] =>
      let h := ((((CrystalHash.empty : CrystalHash String Int).set "a" 1).set "b" 2).delete "a").set "a" 3
      formatOutcome (.ok ("\"" ++ String.intercalate "," h.keys ++ "\""))
    | ["str_raw_eq", b1, b2] =>
      let s1 := CrystalString.ofBytes [b1.toNat!.toUInt8]
      let s2 := CrystalString.ofBytes [b2.toNat!.toUInt8]
      fmtBool (s1 == s2)
    | ["ensure_raise"] =>
      let act : ExceptT CrystalExn (StateM Bool) Nat := throw .argumentError
      let fin : ExceptT CrystalExn (StateM Bool) Unit := do set true
      let (res, ran) := (tryFinallyState act fin).run false
      match res with
      | .error e => formatOutcome (.ok ("\"" ++ e.className ++ ":" ++ (if ran then "true" else "false") ++ "\""))
      | .ok v    => formatOutcome (.ok (toString v))
    | ["raft_quorum", n] =>
      let voters := List.range (n.toNat!)
      formatOutcome (.ok (toString (CrystalVerifier.LavinMQ.Raft.quorum voters)))
    | ["raft_next_idx_buggy", m] =>
      fmtBvU (CrystalVerifier.LavinMQ.Raft.computeNextIndexBuggy (BitVec.ofInt 64 (m.toInt!)))
    | ["raft_next_idx_fixed", m, last] =>
      fmtBvU (CrystalVerifier.LavinMQ.Raft.computeNextIndexFixed (BitVec.ofInt 64 (m.toInt!)) (BitVec.ofInt 64 (last.toInt!)))
    | ["v4_u64_le_rt", n] =>
      let bs := CrystalVerifier.LavinMQ.Storage.encodeU64LE (n.toNat!)
      match bs with
      | [b0, b1, b2, b3, b4, b5, b6, b7] =>
        formatOutcome (.ok (toString (CrystalVerifier.LavinMQ.Storage.decodeU64LE b0 b1 b2 b3 b4 b5 b6 b7)))
      | _ => formatOutcome (.error (.userExn "BadLen"))
    | ["repl_already_synced", baseStr, offStr, lenStr] =>
      let base : Option Nat := if baseStr == "none" then none else some (baseStr.toNat!)
      let (skip, nextBase) := CrystalVerifier.LavinMQ.Storage.alreadySynced base (offStr.toNat!) (lenStr.toNat!)
      let nbStr := match nextBase with | none => "none" | some v => toString v
      formatOutcome (.ok ("\"" ++ toString skip ++ ":" ++ nbStr ++ "\""))
    | _ =>
      formatOutcome (.error (.userExn "UnknownVector"))

end CrystalVerifier.Conformance

def main : IO Unit := do
  let stdin ← IO.getStdin
  let stdout ← IO.getStdout
  let mut done := false
  while !done do
    let line ← stdin.getLine
    if line.isEmpty then
      done := true
    else
      let out := CrystalVerifier.Conformance.evalLine line
      if !out.isEmpty then
        stdout.putStrLn out
  stdout.flush
