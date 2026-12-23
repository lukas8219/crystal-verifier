namespace CrystalVerifier

/-- Exact exception classes modeled for Crystal 1.22.3 conformance. -/
inductive CrystalExn where
  | overflowError
  | divisionByZeroError
  | argumentError
  | indexError
  | keyError
  | nilAssertionError
  | typeCastError
  | userExn (tag : String)
  deriving DecidableEq, Repr

def CrystalExn.className : CrystalExn → String
  | .overflowError       => "OverflowError"
  | .divisionByZeroError => "DivisionByZeroError"
  | .argumentError       => "ArgumentError"
  | .indexError          => "IndexError"
  | .keyError            => "KeyError"
  | .nilAssertionError   => "NilAssertionError"
  | .typeCastError       => "TypeCastError"
  | .userExn tag         => tag

/-- Result encoding for differential conformance runner output. -/
def formatOutcome (r : Except CrystalExn String) : String :=
  match r with
  | .ok v    => "{\"ok\":true,\"value\":" ++ v ++ "}"
  | .error e => "{\"ok\":false,\"exception\":\"" ++ e.className ++ "\"}"

/-- Smoke theorem checking positive preconditions cleanly. -/
theorem smoke_pos_succ (x : Nat) (h : x > 0) : x + 1 > 1 := by
  omega

/-- Non-vacuity witness for `smoke_pos_succ`. -/
theorem smoke_pos_succ_nonvacuous : ∃ x : Nat, x > 0 :=
  ⟨1, by omega⟩

end CrystalVerifier
