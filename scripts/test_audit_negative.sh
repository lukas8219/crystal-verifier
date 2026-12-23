#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HOME/.elan/bin:$PATH"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

run_negative_case() {
  local label="$1"
  local body="$2"
  local case_dir="$TMP_ROOT/$label"
  mkdir -p "$case_dir/CrystalPrelude"
  cp "$ROOT_DIR/lean/lean-toolchain" "$case_dir/"
  cat > "$case_dir/lakefile.toml" <<'TOML'
name = "NegTest"
version = "0.1.0"
defaultTargets = ["CrystalPrelude"]

[[lean_lib]]
name = "CrystalPrelude"
TOML
  printf '%s\n' "import CrystalPrelude.Bad" > "$case_dir/CrystalPrelude.lean"
  printf '%s\n' "$body" > "$case_dir/CrystalPrelude/Bad.lean"

  if AUDIT_LEAN_DIR="$case_dir" "$ROOT_DIR/scripts/audit_axioms.sh" >/dev/null 2>&1; then
    echo "[negative-test] FAIL: audit_axioms.sh unexpectedly ACCEPTED '$label'" >&2
    exit 1
  else
    echo "[negative-test] PASS: rejected '$label'"
  fi
}

run_negative_case "sorry" $'theorem bad : 1 = 2 := by sorry'
run_negative_case "native_decide" $'theorem bad : (1 + 1) = 2 := by native_decide'
run_negative_case "custom_axiom" $'axiom cheat : False\ntheorem bad : False := cheat'
run_negative_case "implemented_by" $'def fake : Nat := 0\n@[implemented_by fake]\ndef real : Nat := 1'
run_negative_case "skip_kernel_tc" $'set_option debug.skipKernelTC true\ntheorem bad : True := trivial'
run_negative_case "missing_nonvacuous" $'theorem cond_thm (x : Nat) (h : x > 0) : x + 1 > 1 := by omega'

echo "[negative-test] All 6 adversarial soundness traps were rejected."
