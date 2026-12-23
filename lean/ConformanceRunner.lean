import CrystalPrelude

namespace CrystalVerifier.Conformance

open CrystalVerifier

/-- Minimal JSONL line dispatcher; extended in M1-M4 as prelude/stdlib/PoCs grow. -/
def evalLine (line : String) : String :=
  let s := line.trim
  if s.isEmpty then
    ""
  else if s == "{\"op\":\"smoke_ok\",\"x\":41}" then
    formatOutcome (.ok "42")
  else if s == "{\"op\":\"smoke_exn\",\"kind\":\"OverflowError\"}" then
    formatOutcome (.error .overflowError)
  else if s == "{\"op\":\"smoke_exn\",\"kind\":\"ArgumentError\"}" then
    formatOutcome (.error .argumentError)
  else if s == "{\"op\":\"smoke_exn\",\"kind\":\"DivisionByZeroError\"}" then
    formatOutcome (.error .divisionByZeroError)
  else if s == "{\"op\":\"smoke_exn\",\"kind\":\"IndexError\"}" then
    formatOutcome (.error .indexError)
  else if s == "{\"op\":\"smoke_exn\",\"kind\":\"KeyError\"}" then
    formatOutcome (.error .keyError)
  else if s == "{\"op\":\"smoke_exn\",\"kind\":\"NilAssertionError\"}" then
    formatOutcome (.error .nilAssertionError)
  else if s == "{\"op\":\"smoke_exn\",\"kind\":\"TypeCastError\"}" then
    formatOutcome (.error .typeCastError)
  else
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
