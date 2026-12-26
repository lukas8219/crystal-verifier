#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="/usr/lib/llvm-18/bin:${HOME}/.elan/bin:${PATH}"

BIN="${ROOT_DIR}/bin/crystal-verifier"
ENTRYPOINT=""
MANIFEST=""
OUT_DIR="reports/daily"
REPO_NAME=""
COMMIT_SHA=""
CRYSTAL_PATH_ARG=""
BASELINE=""
FEEDBACK=""
MAX_FNS=100
MAX_VCS=50
NO_LEAN=0
LIBRARY_MODE=0
EXTRA_FLAGS=()

usage() {
  cat <<'EOF'
Usage: scripts/daily_ci_audit.sh [options] <entrypoint.cr>
  --manifest <file>        Target manifest (TOML/YAML/JSON)
  --out-dir <dir>          Output directory (default: reports/daily)
  --repo <name>            Repository label
  --commit <sha>           Commit SHA label
  --crystal-path <path>    Override CRYSTAL_PATH
  --baseline <file>        Line-insensitive baseline file (.teinaguard-baseline.json)
  --feedback <file>        Persistent feedback memory (.teinaguard-feedback.json)
  --max-fns <N>            Max functions for auto-verify (default: 100)
  --max-vcs <N>            Max VCs for Lean checking (default: 50)
  --no-lean                Skip invoking lake env lean
  --library-mode           Disable closed-world dead-method pruning
  -D <flag>                Forward compile flag to Crystal::Compiler
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --manifest|-m) MANIFEST="$2"; shift 2 ;;
    --out-dir|-o) OUT_DIR="$2"; shift 2 ;;
    --repo) REPO_NAME="$2"; shift 2 ;;
    --commit) COMMIT_SHA="$2"; shift 2 ;;
    --crystal-path) CRYSTAL_PATH_ARG="$2"; shift 2 ;;
    --baseline) BASELINE="$2"; shift 2 ;;
    --feedback) FEEDBACK="$2"; shift 2 ;;
    --max-fns) MAX_FNS="$2"; shift 2 ;;
    --max-vcs) MAX_VCS="$2"; shift 2 ;;
    --no-lean) NO_LEAN=1; shift ;;
    --library-mode) LIBRARY_MODE=1; shift ;;
    -D) EXTRA_FLAGS+=(-D "$2"); shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      ENTRYPOINT="$1"
      shift
      ;;
  esac
done

if [[ -z "$ENTRYPOINT" && -z "$MANIFEST" ]]; then
  echo "Error: provide an entrypoint .cr file or --manifest" >&2
  usage >&2
  exit 1
fi

if [[ ! -x "$BIN" ]]; then
  echo "Building bin/crystal-verifier..."
  (cd "$ROOT_DIR" && make bin/crystal-verifier)
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

COMMON_ARGS=()
[[ -n "$MANIFEST" ]] && COMMON_ARGS+=(-m "$MANIFEST")
[[ -n "$REPO_NAME" ]] && COMMON_ARGS+=(--repo "$REPO_NAME")
[[ -n "$COMMIT_SHA" ]] && COMMON_ARGS+=(--commit "$COMMIT_SHA")
[[ -n "$CRYSTAL_PATH_ARG" ]] && COMMON_ARGS+=(--crystal-path "$CRYSTAL_PATH_ARG")
[[ "$LIBRARY_MODE" -eq 1 ]] && COMMON_ARGS+=(--library-mode)
[[ "${#EXTRA_FLAGS[@]}" -gt 0 ]] && COMMON_ARGS+=("${EXTRA_FLAGS[@]}")

FILTER_ARGS=()
[[ -n "$BASELINE" ]] && FILTER_ARGS+=(--baseline "$BASELINE")
[[ -n "$FEEDBACK" ]] && FILTER_ARGS+=(--feedback "$FEEDBACK")

FEEDBACK_STORE="${FEEDBACK:-${OUT_DIR}/.teinaguard-feedback.json}"

EP_ARGS=()
[[ -n "$ENTRYPOINT" ]] && EP_ARGS+=("$ENTRYPOINT")

echo "[daily] 1/5 sweep..."
"$BIN" sweep "${EP_ARGS[@]}" "${COMMON_ARGS[@]}" "${FILTER_ARGS[@]}" --format=jsonl -o "${OUT_DIR}/sweep.jsonl" || true

echo "[daily] 2/5 verify-bugs..."
VERIFY_FILTER_ARGS=()
[[ -n "$FEEDBACK" ]] && VERIFY_FILTER_ARGS+=(--feedback "$FEEDBACK")
"$BIN" verify-bugs "${EP_ARGS[@]}" "${COMMON_ARGS[@]}" "${VERIFY_FILTER_ARGS[@]}" --format=jsonl -o "${OUT_DIR}/verify.jsonl"

echo "[daily] 3/5 bug-hunt..."
"$BIN" bug-hunt "${EP_ARGS[@]}" "${COMMON_ARGS[@]}" "${VERIFY_FILTER_ARGS[@]}" --format=jsonl -o "${OUT_DIR}/bughunt.jsonl"

echo "[daily] 4/5 auto-verify..."
AV_ARGS=(--max-fns "$MAX_FNS" --max-vcs "$MAX_VCS" --emit-dir "${OUT_DIR}/lean_certs" --format=json -o "${OUT_DIR}/auto_verify.json")
[[ "$NO_LEAN" -eq 1 ]] && AV_ARGS+=(--no-lean)
"$BIN" auto-verify "${EP_ARGS[@]}" "${COMMON_ARGS[@]}" "${AV_ARGS[@]}"

ROOT_ARG="$(pwd)"
if [[ -n "$ENTRYPOINT" ]]; then
  EP_ABS="$(cd "$(dirname "$ENTRYPOINT")" && pwd)/$(basename "$ENTRYPOINT")"
  cur="$(dirname "$EP_ABS")"
  while [[ "$cur" != "/" ]]; do
    if [[ -d "${cur}/.git" || -f "${cur}/shard.yml" ]]; then
      ROOT_ARG="$cur"
      break
    fi
    cur="$(dirname "$cur")"
  done
fi

echo "[daily] 5/5 generating unified human + AI-agent reports & digest..."
# Combine verify + bughunt + auto-verify into SARIF, Markdown, HTML, and agent-json via crystal-verifier agent-digest.
"$BIN" agent-digest \
  --store "$FEEDBACK_STORE" \
  --inputs "${OUT_DIR}/verify.jsonl,${OUT_DIR}/bughunt.jsonl" \
  --coverage "${OUT_DIR}/auto_verify.json" \
  --root-dir "$ROOT_ARG" \
  --format=json \
  --repo "${REPO_NAME}" \
  --commit "${COMMIT_SHA}" \
  -o "${OUT_DIR}/agent_digest.json"

"$BIN" agent-digest \
  --store "$FEEDBACK_STORE" \
  --inputs "${OUT_DIR}/verify.jsonl,${OUT_DIR}/bughunt.jsonl" \
  --coverage "${OUT_DIR}/auto_verify.json" \
  --root-dir "$ROOT_ARG" \
  --format=markdown \
  --repo "${REPO_NAME}" \
  --commit "${COMMIT_SHA}" \
  -o "${OUT_DIR}/agent_digest.md"

"$BIN" agent-digest \
  --store "$FEEDBACK_STORE" \
  --inputs "${OUT_DIR}/verify.jsonl,${OUT_DIR}/bughunt.jsonl" \
  --coverage "${OUT_DIR}/auto_verify.json" \
  --root-dir "$ROOT_ARG" \
  --format=sarif \
  --repo "${REPO_NAME}" \
  --commit "${COMMIT_SHA}" \
  -o "${OUT_DIR}/report.sarif"

"$BIN" agent-digest \
  --store "$FEEDBACK_STORE" \
  --inputs "${OUT_DIR}/verify.jsonl,${OUT_DIR}/bughunt.jsonl" \
  --coverage "${OUT_DIR}/auto_verify.json" \
  --root-dir "$ROOT_ARG" \
  --format=html \
  --repo "${REPO_NAME}" \
  --commit "${COMMIT_SHA}" \
  -o "${OUT_DIR}/report.html"

"$BIN" agent-digest \
  --store "$FEEDBACK_STORE" \
  --inputs "${OUT_DIR}/verify.jsonl,${OUT_DIR}/bughunt.jsonl" \
  --coverage "${OUT_DIR}/auto_verify.json" \
  --root-dir "$ROOT_ARG" \
  --format=agent-json \
  --repo "${REPO_NAME}" \
  --commit "${COMMIT_SHA}" \
  -o "${OUT_DIR}/agent.json"

cp "${OUT_DIR}/agent_digest.md" "${OUT_DIR}/report.md"

echo "[daily] Done! Artifacts written to ${OUT_DIR}"
ls -lh "${OUT_DIR}"
