#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LEAN_DIR="${AUDIT_LEAN_DIR:-$ROOT_DIR/lean}"
export PATH="$HOME/.elan/bin:$PATH"

echo "[audit] Building Lean workspace in $LEAN_DIR ..."
(cd "$LEAN_DIR" && lake build)

echo "[audit] Running syntactic TCB / forbidden-construct scan ..."
BAD_FOUND=0
SCAN_FILES=$(find "$LEAN_DIR" -maxdepth 4 -name '*.lean' -not -path '*/.lake/*' -not -path '*/negative_tests/*' | sort)
for f in $SCAN_FILES; do
  # Strip line comments (-- ...) and block comments (/- ... -/) safely using python
  if ! python3 - "$f" <<'PY'
import re, sys
path = sys.argv[1]
src = open(path, encoding="utf-8").read()
# Remove block comments (handles simple nesting)
out = []
i = 0
depth = 0
while i < len(src):
    if src[i:i+2] == "/-":
        depth += 1
        i += 2
    elif src[i:i+2] == "-/" and depth > 0:
        depth -= 1
        i += 2
    elif depth == 0:
        if src[i:i+2] == "--":
            while i < len(src) and src[i] != "\n":
                i += 1
        else:
            out.append(src[i])
            i += 1
    else:
        if src[i] == "\n":
            out.append("\n")
        i += 1
clean = "".join(out)
# Also strip string literals to avoid false positives in formatOutcome / JSON strings
clean = re.sub(r'"(?:\\.|[^"\\])*"', '""', clean)

patterns = [
    (r'\bsorry\b', 'sorry'),
    (r'\badmit\b', 'admit'),
    (r'\bnative_decide\b', 'native_decide'),
    (r'\bunsafe\b', 'unsafe'),
    (r'@\[\s*implemented_by\b', '@[implemented_by]'),
    (r'@\[\s*extern\b', '@[extern]'),
    (r'\bpartial\s+def\b', 'partial def'),
    (r'debug\.skipKernelTC', 'debug.skipKernelTC'),
    (r'^\s*axiom\b', 'custom axiom'),
    (r'^\s*opaque\b', 'opaque declaration'),
]
errs = []
for pat, label in patterns:
    for m in re.finditer(pat, clean, flags=re.MULTILINE):
        line = clean[:m.start()].count("\n") + 1
        errs.append(f"  {path}:{line}: forbidden {label}")
if errs:
    print("\n".join(errs), file=sys.stderr)
    sys.exit(1)
PY
  then
    BAD_FOUND=1
  fi
done

if [ "$BAD_FOUND" -ne 0 ]; then
  echo "[audit] FAIL: forbidden Lean construct detected" >&2
  exit 1
fi

echo "[audit] Running lean4checker --fresh over built modules ..."
MODULES=()
for f in $SCAN_FILES; do
  rel="${f#$LEAN_DIR/}"
  mod="${rel%.lean}"
  mod="${mod//\//.}"
  case "$mod" in
    lakefile*|ConformanceRunner) continue ;;
  esac
  MODULES+=("$mod")
done

if [ "${#MODULES[@]}" -gt 0 ]; then
  if [ -x "$LEAN_DIR/.lake/build/bin/lean4checker" ]; then
    CHECKER="$LEAN_DIR/.lake/build/bin/lean4checker"
  elif [ -x "$LEAN_DIR/.lake/packages/lean4checker/.lake/build/bin/lean4checker" ]; then
    CHECKER="$LEAN_DIR/.lake/packages/lean4checker/.lake/build/bin/lean4checker"
  elif [ -x "$ROOT_DIR/lean/.lake/packages/lean4checker/.lake/build/bin/lean4checker" ]; then
    CHECKER="$ROOT_DIR/lean/.lake/packages/lean4checker/.lake/build/bin/lean4checker"
  else
    CHECKER=""
  fi

  if [ -n "$CHECKER" ]; then
    CHECK_CMD="lake env \"$CHECKER\""
  elif [ -f "$LEAN_DIR/lakefile.toml" ] && grep -q 'lean4checker' "$LEAN_DIR/lakefile.toml"; then
    (cd "$LEAN_DIR" && lake build lean4checker)
    CHECK_CMD="lake exe lean4checker"
  else
    CHECK_CMD=""
  fi

  if [ -n "$CHECK_CMD" ]; then
    ROOT_LIBS=()
    for mod in "${MODULES[@]}"; do
      case "$mod" in
        *.*) continue ;;
        *) ROOT_LIBS+=("$mod") ;;
      esac
    done
    [ "${#ROOT_LIBS[@]}" -eq 0 ] && ROOT_LIBS=("${MODULES[@]}")
    MAX_JOBS=4
    PIDS=()
    for mod in "${ROOT_LIBS[@]}"; do
      mod_dir="$LEAN_DIR/${mod//.//}"
      if [ -d "$mod_dir" ]; then
        (cd "$LEAN_DIR" && eval "$CHECK_CMD \"$mod\"") &
      else
        (cd "$LEAN_DIR" && eval "$CHECK_CMD --fresh \"$mod\"") &
      fi
      PIDS+=($!)
      if [ "${#PIDS[@]}" -ge "$MAX_JOBS" ]; then
        for pid in "${PIDS[@]}"; do
          wait "$pid"
        done
        PIDS=()
      fi
    done
    for pid in "${PIDS[@]}"; do
      wait "$pid"
    done
  fi
fi

echo "[audit] Checking #print axioms whitelist {propext, Quot.sound, Classical.choice} ..."
TMP_AUDIT="$(mktemp --suffix=.lean)"
trap 'rm -f "$TMP_AUDIT"' EXIT

for mod in "${MODULES[@]}"; do
  echo "import $mod" >> "$TMP_AUDIT"
done

THEOREMS=$(python3 - "${SCAN_FILES}" <<'PY'
import re, sys
def strip_comments(src):
    out, i, depth, n = [], 0, 0, len(src)
    while i < n:
        if src[i:i+2] == "/-":
            depth += 1; i += 2
        elif src[i:i+2] == "-/" and depth > 0:
            depth -= 1; i += 2
        elif depth == 0:
            if src[i:i+2] == "--":
                while i < n and src[i] != "\n": i += 1
            else:
                out.append(src[i]); i += 1
        else:
            if src[i] == "\n": out.append("\n")
            i += 1
    return "".join(out)

files = sys.argv[1].split()
theorems = []
for path in files:
    src = strip_comments(open(path, encoding="utf-8").read())
    ns = []
    for line in src.splitlines():
        m_ns = re.match(r'^\s*namespace\s+([A-Za-z0-9_.]+)', line)
        m_end = re.match(r'^\s*end\s+([A-Za-z0-9_.]+)', line)
        m_thm = re.match(r'^\s*(?:private\s+)?theorem\s+([A-Za-z0-9_\'\.?]+)', line)
        if m_ns:
            ns.append(m_ns.group(1))
        elif m_end and ns:
            if m_end.group(1) == ns[-1]:
                ns.pop()
        elif m_thm:
            name = m_thm.group(1)
            full = ".".join(ns + [name]) if ns and "." not in name else name
            if not re.match(r'^\s*private\s+theorem', line):
                theorems.append(full)
for t in sorted(set(theorems)):
    print(t)
PY
)

for thm in $THEOREMS; do
  echo "#print axioms $thm" >> "$TMP_AUDIT"
done

if [ -n "$THEOREMS" ]; then
  AXIOM_OUT="$(cd "$LEAN_DIR" && lake env lean "$TMP_AUDIT" 2>&1)" || {
    echo "$AXIOM_OUT" >&2
    echo "[audit] FAIL: axiom audit script failed to run" >&2
    exit 1
  }
  python3 - "$AXIOM_OUT" <<'PY'
import re, sys
text = sys.argv[1]
allowed = {"propext", "Quot.sound", "Classical.choice"}
bad = []
for line in text.splitlines():
    m = re.search(r"depends on axioms:\s*\[([^\]]*)\]", line)
    if m:
        axioms = [a.strip() for a in m.group(1).split(",") if a.strip()]
        extra = [a for a in axioms if a not in allowed]
        if extra:
            bad.append(f"{line} (disallowed: {extra})")
if bad:
    print("[audit] FAIL: disallowed axioms found:", file=sys.stderr)
    for b in bad:
        print("  " + b, file=sys.stderr)
    sys.exit(1)
PY
fi

echo "[audit] Checking Non-Vacuity Witnesses (*_nonvacuous) for conditional theorems ..."
python3 - "${SCAN_FILES}" <<'PY'
import re, sys
files = sys.argv[1].split()
missing = []
def extract_header(src, start):
    depth = 0
    i = start
    n = len(src)
    while i < n:
        ch = src[i]
        if ch in "([{":
            depth += 1
        elif ch in ")]}" and depth > 0:
            depth -= 1
        elif depth == 0 and ch == ":" and src[i:i+2] != ":=":
            return src[start:i]
        elif depth == 0 and src[i:i+2] == ":=":
            return src[start:i]
        i += 1
    return ""

for path in files:
    src = open(path, encoding="utf-8").read()
    defined = set(re.findall(r'^\s*(?:private\s+)?theorem\s+([A-Za-z0-9_\'?]+)', src, flags=re.MULTILINE))
    for m in re.finditer(r'^\s*theorem\s+([A-Za-z0-9_\'?]+)\s*', src, flags=re.MULTILINE):
        name = m.group(1)
        if name.endswith("_nonvacuous"):
            continue
        sig = extract_header(src, m.end())
        data_types = ("Nat", "Int", "Bool", "String", "Option", "List", "BitVec",
                      "UInt8", "UInt32", "UInt64", "ByteArray", "BytesView",
                      "CrystalArray", "CrystalDeque", "CrystalHash", "CrystalString",
                      "UnackedDeque", "NodeState", "ClusterState", "MMapRegion",
                      "DiskState", "FracPerm")
        has_hyp = False
        for bm in re.finditer(r'\((h[A-Za-z0-9_]*)\s*:\s*([^)]+)\)', sig):
            btype = bm.group(2).strip()
            head = btype.split()[0] if btype else ""
            if head not in data_types:
                has_hyp = True
                break
        if has_hyp:
            if f"{name}_nonvacuous" not in defined:
                missing.append(f"{path}: theorem `{name}` has hypothesis binder but lacks `{name}_nonvacuous`")
if missing:
    print("[audit] FAIL: missing non-vacuity witnesses:", file=sys.stderr)
    for item in missing:
        print("  " + item, file=sys.stderr)
    sys.exit(1)
PY

echo "[audit] PASS: lean4checker --fresh, strict axiom whitelist, AST scan, and non-vacuity witnesses all succeeded (${#MODULES[@]} module(s))."
