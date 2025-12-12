#!/usr/bin/env bash
set -euo pipefail

# --- config / knobs ---
SLEEP_BETWEEN=${SLEEP_BETWEEN:-2}     # seconds to sleep between installs
ONLY_APP=${ONLY_APP:-}                # set e.g. ONLY_APP=bazarr to run a single app
# ----------------------

# Find repo root (prefer Git root, fallback to script dir)
if git_root=$(git rev-parse --show-toplevel 2>/dev/null); then
  REPO_ROOT="$git_root"
else
  SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
  REPO_ROOT="$SCRIPT_DIR"
fi

APPS_DIR="$REPO_ROOT/apps"

if [ ! -d "$APPS_DIR" ]; then
  echo "ERROR: apps directory not found at: $APPS_DIR"
  exit 1
fi

# decide sudo for casaos-cli (and docker compose, usually same requirement)
if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  RUN="sudo"
else
  RUN=""
fi

# gather compose files
mapfile -t compose_files < <(find "$APPS_DIR" -type f -name 'docker-compose.yml' | sort)

if [ ${#compose_files[@]} -eq 0 ]; then
  echo "No docker-compose.yml files found under $APPS_DIR"
  exit 0
fi

# temp files cleanup
tmp_dir="$(mktemp -d)"
cleanup() { rm -rf "$tmp_dir"; }
trap cleanup EXIT

echo "Repo root: $REPO_ROOT"
echo "Apps dir : $APPS_DIR"
echo "Found ${#compose_files[@]} compose file(s)."
[ -n "$ONLY_APP" ] && echo "Filtering to ONLY_APP=$ONLY_APP"
echo

fail_count=0
skip_count=0
ok_count=0

for compose in "${compose_files[@]}"; do
  appdir="$(basename "$(dirname "$compose")")"
  if [ -n "$ONLY_APP" ] && [ "$appdir" != "$ONLY_APP" ]; then
    continue
  fi

  abs_compose="$(readlink -f "$compose" || echo "$compose")"
  compose_dir="$(dirname "$abs_compose")"
  app_env="$compose_dir/.env"
  rendered="$tmp_dir/${appdir}.rendered.yml"

  echo "──> Checking: $appdir ($abs_compose)"

  # Pre-render the compose file so *Compose* (not bash, not casaos-cli) expands ${VARS}
  # This makes ports/environment/etc fully concrete, regardless of .env formatting quirks.
  if [ -f "$app_env" ]; then
    echo "    Rendering with env: $app_env"
    if ! $RUN docker compose --env-file "$app_env" -f "$abs_compose" config > "$rendered" 2> "$tmp_dir/render.err"; then
      echo "    Render failed. Reason:"
      sed 's/^/    /' "$tmp_dir/render.err" || true
      echo "    Skipping $appdir due to render error."
      skip_count=$((skip_count+1))
      echo
      continue
    fi
  else
    echo "    Rendering (no app .env found at $app_env)"
    if ! $RUN docker compose -f "$abs_compose" config > "$rendered" 2> "$tmp_dir/render.err"; then
      echo "    Render failed. Reason:"
      sed 's/^/    /' "$tmp_dir/render.err" || true
      echo "    Skipping $appdir due to render error."
      skip_count=$((skip_count+1))
      echo
      continue
    fi
  fi

  abs_compose="$rendered"

  # 1) Dry-run first to catch obvious conflicts (ports in use, etc.)
  if ! $RUN casaos-cli app-management install --dry-run -f "$abs_compose" 2> "$tmp_dir/dryrun.err"; then
    echo "    Dry-run failed. Reason:"
    sed 's/^/    /' "$tmp_dir/dryrun.err" || true

    if grep -qi 'ports in use' "$tmp_dir/dryrun.err"; then
      echo "    Skipping $appdir (ports in use). Stop/uninstall the existing instance first, then rerun."
      echo "    Hint: ports in rendered compose (best-effort parse):"
      awk '/ports:/,/^[^[:space:]-]/ { if ($1 ~ /^-\s*"?[0-9]/) print "      " $0 }' "$abs_compose" || true
      skip_count=$((skip_count+1))
      echo
      continue
    fi

    # other errors → report and continue
    echo "    Skipping $appdir due to dry-run error."
    skip_count=$((skip_count+1))
    echo
    continue
  fi

  # 2) Real install
  echo "    Installing..."
  if $RUN casaos-cli app-management install -f "$abs_compose"; then
    ok_count=$((ok_count+1))
  else
    echo "    Install FAILED for $appdir"
    fail_count=$((fail_count+1))
  fi

  # 3) small delay (commands are async)
  sleep "$SLEEP_BETWEEN"
  echo
done

echo "Summary: ok=$ok_count skipped=$skip_count failed=$fail_count"
