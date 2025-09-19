#!/usr/bin/env bash
set -euo pipefail

# --- knobs / envs -------------------------------------------------------------
SLEEP_BETWEEN=${SLEEP_BETWEEN:-2}         # seconds between installs
ONLY_APP=${ONLY_APP:-}                    # e.g. ONLY_APP=bazarr
# Choose how to find the diff:
# 1) DIFF_RANGE="abc123..def456"  (takes precedence)
# 2) BASE_COMMIT="abc123"         (compares BASE_COMMIT..HEAD)
# 3) State file fallback: .last_deploy_commit (compares that..HEAD)
# 4) Final fallback: HEAD~1..HEAD
DIFF_RANGE=${DIFF_RANGE:-}
BASE_COMMIT=${BASE_COMMIT:-}
STATE_FILE=".last_deploy_commit"          # stored at repo root
# -----------------------------------------------------------------------------

# Find repo root
if git_root=$(git rev-parse --show-toplevel 2>/dev/null); then
  REPO_ROOT="$git_root"
else
  SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
  REPO_ROOT="$SCRIPT_DIR"
fi
cd "$REPO_ROOT"

APPS_DIR="$REPO_ROOT/apps"

if [ ! -d "$APPS_DIR" ]; then
  echo "ERROR: apps directory not found at: $APPS_DIR"
  exit 1
fi

# sudo decision for casaos-cli
if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  RUN="sudo"
else
  RUN=""
fi

# Work out diff range
HEAD_COMMIT=$(git rev-parse HEAD)

if [ -n "$DIFF_RANGE" ]; then
  RANGE="$DIFF_RANGE"
elif [ -n "$BASE_COMMIT" ]; then
  RANGE="${BASE_COMMIT}..${HEAD_COMMIT}"
elif [ -f "$STATE_FILE" ]; then
  BASE_COMMIT=$(cat "$STATE_FILE" || true)
  if [ -n "$BASE_COMMIT" ]; then
    RANGE="${BASE_COMMIT}..${HEAD_COMMIT}"
  else
    RANGE="HEAD~1..HEAD"
  fi
else
  RANGE="HEAD~1..HEAD"
fi

echo "Repo root : $REPO_ROOT"
echo "Apps dir  : $APPS_DIR"
echo "Git range : $RANGE"
[ -n "$ONLY_APP" ] && echo "Filter    : ONLY_APP=$ONLY_APP"
echo

# Collect changed compose files in the range
mapfile -t changed_files < <(
  git diff --name-only --diff-filter=ACMRT $RANGE \
    | grep -E '^apps/[^/]+/docker-compose\.yml$' || true
)

if [ ${#changed_files[@]} -eq 0 ]; then
  echo "No changed compose files in $RANGE. Nothing to do."
  exit 0
fi

# Optionally filter to a single app
filtered=()
for f in "${changed_files[@]}"; do
  app="$(basename "$(dirname "$f")")"
  if [ -n "$ONLY_APP" ] && [ "$app" != "$ONLY_APP" ]; then
    continue
  fi
  filtered+=("$f")
done

if [ ${#filtered[@]} -eq 0 ]; then
  echo "No changed compose files match ONLY_APP filter."
  exit 0
fi

echo "Changed compose files:"
printf '  - %s\n' "${filtered[@]}"
echo

fail_count=0
skip_count=0
ok_count=0

for rel in "${filtered[@]}"; do
  app="$(basename "$(dirname "$rel")")"
  compose="$REPO_ROOT/$rel"
  abs_compose="$(readlink -f "$compose" || echo "$compose")"

  echo "──> Checking: $app ($abs_compose)"

  # Dry-run first to avoid pointless pulls / port conflicts
  if ! $RUN casaos-cli app-management install --dry-run -f "$abs_compose" 2>dryrun.err; then
    echo "    Dry-run failed:"
    sed 's/^/    /' dryrun.err || true
    if grep -qi 'ports in use' dryrun.err; then
      echo "    Skipping $app (ports in use). Stop/uninstall existing instance or change ports, then rerun."
      # Best-effort show ports declared in compose
      echo "    Ports in compose (best-effort):"
      awk '/ports:/,/^[^[:space:]-]/ { if ($1 ~ /^-\s*"?[0-9]/) print "      " $0 }' "$abs_compose" || true
      skip_count=$((skip_count+1))
      rm -f dryrun.err
      echo
      continue
    fi
    echo "    Skipping $app due to dry-run error."
    skip_count=$((skip_count+1))
    rm -f dryrun.err
    echo
    continue
  fi
  rm -f dryrun.err

  echo "    Installing..."
  if $RUN casaos-cli app-management install -f "$abs_compose"; then
    ok_count=$((ok_count+1))
  else
    echo "    Install FAILED for $app"
    fail_count=$((fail_count+1))
  fi

  sleep "$SLEEP_BETWEEN"
  echo
done

echo "Summary: ok=$ok_count skipped=$skip_count failed=$fail_count"

# Update state file only if there were no failures.
if [ $fail_count -eq 0 ]; then
  echo "$HEAD_COMMIT" > "$STATE_FILE"
  echo "Updated state file: $STATE_FILE -> $HEAD_COMMIT"
else
  echo "Not updating $STATE_FILE because failures occurred."
fi
