#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="/usr/lib/llvm-18/bin:${HOME}/.elan/bin:${PATH}"

BIN="${ROOT_DIR}/bin/crystal-verifier"
TARGETS_DIR="${ROOT_DIR}/targets"
CORPUS_DIR="${ROOT_DIR}/tmp/corpus"
RAW_DIR="${ROOT_DIR}/benchmarks/raw"
TUNED_DIR="${ROOT_DIR}/benchmarks/tuned"
TIMEOUT_SECS="${CORPUS_TIMEOUT:-180}"

DO_RAW=0
DO_TUNED=0
DO_REPORT=0
SELECTED_REPOS=()

for arg in "$@"; do
  case "$arg" in
    --ablation-raw) DO_RAW=1 ;;
    --tuned) DO_TUNED=1 ;;
    --report) DO_REPORT=1 ;;
    --all) DO_RAW=1; DO_TUNED=1; DO_REPORT=1 ;;
    -h|--help)
      cat <<'EOF'
Usage: scripts/run_mt_corpus.sh [--ablation-raw] [--tuned] [--report] [--all] [repo ...]
  --ablation-raw  Run sweep with --ablation-raw -> benchmarks/raw/<repo>.jsonl
  --tuned         Run tuned sweep (Blueprints A/B/C) -> benchmarks/tuned/<repo>.jsonl
  --report        Print raw vs. tuned comparison table
  --all           Run --ablation-raw, --tuned, and --report
EOF
      exit 0
      ;;
    -*)
      echo "Unknown flag: $arg" >&2
      exit 1
      ;;
    *)
      SELECTED_REPOS+=("$arg")
      ;;
  esac
done

if [[ "$DO_RAW" -eq 0 && "$DO_TUNED" -eq 0 && "$DO_REPORT" -eq 0 ]]; then
  DO_RAW=1
  DO_TUNED=1
  DO_REPORT=1
fi

DEFAULT_REPOS=(lavinmq invidious kemal marten sidekiq)
if [[ "${#SELECTED_REPOS[@]}" -eq 0 ]]; then
  REPOS=("${DEFAULT_REPOS[@]}")
else
  REPOS=("${SELECTED_REPOS[@]}")
fi

mkdir -p "$CORPUS_DIR" "$RAW_DIR" "$TUNED_DIR"

read_manifest_field() {
  local manifest="$1"
  local field="$2"
  python3 - "$manifest" "$field" <<'PY'
import sys

path, field = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as f:
    lines = f.read().splitlines()

def unquote(s: str) -> str:
    s = s.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in ("'", '"'):
        return s[1:-1]
    return s

for i, raw in enumerate(lines):
    if not raw or raw[0].isspace() or raw.lstrip().startswith("#"):
        continue
    if ":" not in raw:
        continue
    k, v = raw.split(":", 1)
    if k.strip() != field:
        continue
    v = v.strip()
    if v == "[]":
        sys.exit(0)
    if v:
        print(unquote(v))
        sys.exit(0)
    # List field
    for item in lines[i + 1:]:
        stripped = item.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if not item[0].isspace():
            break
        if stripped.startswith("-"):
            print(unquote(stripped[1:].strip()))
    sys.exit(0)
PY
}

ensure_repo() {
  local name="$1"
  local manifest="$2"
  local dest="${CORPUS_DIR}/${name}"
  local commit local_src url

  commit="$(read_manifest_field "$manifest" commit)"
  local_src="$(read_manifest_field "$manifest" local_source)"
  url="$(read_manifest_field "$manifest" url)"

  if [[ ! -d "${dest}/.git" ]]; then
    if [[ -n "$local_src" && -d "$local_src" ]]; then
      echo "[$name] cloning from local source ${local_src}..."
      git clone --no-hardlinks "$local_src" "$dest"
    elif [[ -n "$url" ]]; then
      echo "[$name] cloning from ${url}..."
      git clone "$url" "$dest"
    else
      echo "[$name] ERROR: no local_source or url in ${manifest}" >&2
      return 1
    fi
  fi

  if [[ -n "$commit" ]]; then
    local head
    head="$(git -C "$dest" rev-parse HEAD 2>/dev/null || true)"
    if [[ "$head" != "$commit" ]]; then
      echo "[$name] checking out pinned commit ${commit}..."
      git -C "$dest" checkout --detach "$commit"
    fi
  fi

  if [[ ! -d "${dest}/lib" && -f "${dest}/shard.yml" ]]; then
    echo "[$name] installing shards..."
    (cd "$dest" && shards install --without-development --ignore-crystal-version)
  fi
}

run_sweep_mode() {
  local mode="$1"
  local name="$2"
  local manifest="${TARGETS_DIR}/${name}.yml"
  local dest="${CORPUS_DIR}/${name}"
  local out_dir out_file repo_label commit entry base_cp
  local extra_flags=()

  if [[ ! -f "$manifest" ]]; then
    echo "[$name] ERROR: manifest not found: ${manifest}" >&2
    return 1
  fi

  if ! ensure_repo "$name" "$manifest"; then
    echo "[$name] SKIP (${mode}): failed to prepare repository" >&2
    return 1
  fi

  repo_label="$(read_manifest_field "$manifest" repo)"
  commit="$(read_manifest_field "$manifest" commit)"
  entry="$(read_manifest_field "$manifest" entrypoint)"
  base_cp="$(crystal env CRYSTAL_PATH)"

  if [[ "$mode" == "raw" ]]; then
    out_dir="$RAW_DIR"
    extra_flags+=(--ablation-raw)
  else
    out_dir="$TUNED_DIR"
  fi
  out_file="${out_dir}/${name}.jsonl"

  echo "[$name] running ${mode} sweep (${entry} @ ${commit:0:12}) -> ${out_file}"
  local start_ts end_ts rc=0
  start_ts="$(date +%s)"
  (
    cd "$dest"
    timeout "$TIMEOUT_SECS" "$BIN" sweep \
      -m "$manifest" \
      "$entry" \
      --crystal-path "lib:src:${base_cp}" \
      --format=jsonl \
      --repo "${repo_label:-$name}" \
      --commit "${commit:-unknown}" \
      "${extra_flags[@]}" \
      -o "$out_file"
  ) || rc=$?
  end_ts="$(date +%s)"

  if [[ "$rc" -ne 0 ]]; then
    rm -f "$out_file"
    echo "[$name] FAILED (${mode}, exit=${rc}, ${elapsed:-$((end_ts - start_ts))}s)" >&2
    return 1
  fi
  local lines
  lines="$(wc -l < "$out_file" | tr -d ' ')"
  echo "[$name] OK (${mode}): ${lines} findings in $((end_ts - start_ts))s"
}

if [[ "$DO_RAW" -eq 1 || "$DO_TUNED" -eq 1 ]]; then
  if [[ ! -x "$BIN" ]]; then
    echo "Building bin/crystal-verifier..."
    (cd "$ROOT_DIR" && make bin/crystal-verifier)
  fi
fi

FAILURES=0
if [[ "$DO_RAW" -eq 1 ]]; then
  echo "=== Ablation Raw Sweeps ==="
  for repo in "${REPOS[@]}"; do
    run_sweep_mode raw "$repo" || FAILURES=$((FAILURES + 1))
  done
fi

if [[ "$DO_TUNED" -eq 1 ]]; then
  echo "=== Tuned Sweeps (Blueprints A/B/C) ==="
  for repo in "${REPOS[@]}"; do
    run_sweep_mode tuned "$repo" || FAILURES=$((FAILURES + 1))
  done
fi

if [[ "$DO_REPORT" -eq 1 ]]; then
  echo "=== MT Corpus Report (raw vs. tuned) ==="
  python3 - "$RAW_DIR" "$TUNED_DIR" "${REPOS[@]}" <<'PY'
import collections, json, os, sys

raw_dir, tuned_dir = sys.argv[1], sys.argv[2]
repos = sys.argv[3:]

def load_jsonl(path: str):
    if not os.path.exists(path):
        return None
    items = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                items.append(json.loads(line))
    return items

print(f"{'Repo':<12} {'Raw':>6} {'Tuned':>6} {'Ratio':>8} {'Reduction':>10}  Tuned by tier / rule")
print("-" * 100)
total_raw = 0
total_tuned = 0
for repo in repos:
    raw = load_jsonl(os.path.join(raw_dir, f"{repo}.jsonl"))
    tuned = load_jsonl(os.path.join(tuned_dir, f"{repo}.jsonl"))
    if raw is None or tuned is None:
        r_s = str(len(raw)) if raw is not None else "MISS"
        t_s = str(len(tuned)) if tuned is not None else "MISS"
        print(f"{repo:<12} {r_s:>6} {t_s:>6} {'-':>8} {'-':>10}")
        continue
    nr, nt = len(raw), len(tuned)
    total_raw += nr
    total_tuned += nt
    ratio = f"{nr / nt:.2f}x" if nt > 0 else ("inf" if nr > 0 else "1.00x")
    red = f"{(1.0 - nt / nr) * 100.0:.1f}%" if nr > 0 else "0.0%"
    by_tier = collections.Counter(item.get("migration_tier", "?") for item in tuned)
    by_rule = collections.Counter(item.get("rule_id", "?") for item in tuned)
    tier_str = ", ".join(f"{k}={v}" for k, v in sorted(by_tier.items()))
    rule_str = ", ".join(f"{k}={v}" for k, v in sorted(by_rule.items()))
    print(f"{repo:<12} {nr:>6} {nt:>6} {ratio:>8} {red:>10}  [{tier_str}] ({rule_str})")

print("-" * 100)
ratio = f"{total_raw / total_tuned:.2f}x" if total_tuned > 0 else ("inf" if total_raw > 0 else "1.00x")
red = f"{(1.0 - total_tuned / total_raw) * 100.0:.1f}%" if total_raw > 0 else "0.0%"
print(f"{'TOTAL':<12} {total_raw:>6} {total_tuned:>6} {ratio:>8} {red:>10}")

print("\nRaw breakdown by rule / tier:")
for repo in repos:
    raw = load_jsonl(os.path.join(raw_dir, f"{repo}.jsonl"))
    if raw is None:
        continue
    by_tier = collections.Counter(item.get("migration_tier", "?") for item in raw)
    by_rule = collections.Counter(item.get("rule_id", "?") for item in raw)
    print(f"  {repo:<12}: total={len(raw):>4} tiers={dict(sorted(by_tier.items()))} rules={dict(sorted(by_rule.items()))}")
PY
fi

if [[ "$FAILURES" -gt 0 ]]; then
  echo "Completed with ${FAILURES} failed sweep(s)." >&2
  exit 1
fi
