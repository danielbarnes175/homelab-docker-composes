#!/usr/bin/env bash
set -euo pipefail

# --- config / knobs ---
SLEEP_BETWEEN=${SLEEP_BETWEEN:-2}   # seconds between apps
ONLY_APP=${ONLY_APP:-}              # e.g. ONLY_APP=bazarr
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

# decide sudo for docker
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

echo "Repo root: $REPO_ROOT"
echo "Apps dir : $APPS_DIR"
echo "Found ${#compose_files[@]} compose file(s)."
[ -n "$ONLY_APP" ] && echo "Filtering to ONLY_APP=$ONLY_APP"
echo

ok_count=0
skip_count=0
fail_count=0

for compose in "${compose_files[@]}"; do
  appdir="$(basename "$(dirname "$compose")")"

  if [ -n "$ONLY_APP" ] && [ "$appdir" != "$ONLY_APP" ]; then
    continue
  fi

  abs_compose="$(readlink -f "$compose" || echo "$compose")"
  compose_dir="$(dirname "$abs_compose")"
  app_env="$compose_dir/.env"

  echo "──> Deploying: $appdir ($abs_compose)"

  # Build docker compose command
  dc_cmd=("$RUN" docker compose -f "$abs_compose")
  if [ -f "$app_env" ]; then
    echo "    Using env file: $app_env"
    dc_cmd+=("--env-file" "$app_env")
  fi

  # 1) Validate config (cheap dry-run equivalent)
  if ! "${dc_cmd[@]}" config >/dev/null 2>&1; then
    echo "    Compose config validation failed. Skipping $appdir."
    skip_count=$((skip_count+1))
    echo
    continue
  fi

  # 2) Pull images first (helps catch auth / tag errors early)
  echo "    Pulling images..."
  if ! "${dc_cmd[@]}" pull; then
    echo "    Image pull failed for $appdir"
    fail_count=$((fail_count+1))
    echo
    continue
  fi

  # 3) Deploy / upgrade
  echo "    Bringing stack up..."
  if "${dc_cmd[@]}" up -d --remove-orphans; then
    ok_count=$((ok_count+1))
  else
    echo "    Deploy FAILED for $appdir"
    fail_count=$((fail_count+1))
  fi

  sleep "$SLEEP_BETWEEN"
  echo
done

echo "Summary: ok=$ok_count skipped=$skip_count failed=$fail_count"
