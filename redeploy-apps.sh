#!/usr/bin/env bash
set -euo pipefail

# --- config / knobs ---
MAX_PARALLEL=${MAX_PARALLEL:-10}   # number of apps deployed in parallel
ONLY_APP=${ONLY_APP:-}            # e.g. ONLY_APP=bazarr
# ----------------------

# Find repo root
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

# sudo decision
if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  RUN="sudo"
else
  RUN=""
fi

mapfile -t compose_files < <(find "$APPS_DIR" -type f -name 'docker-compose.yml' | sort)

if [ ${#compose_files[@]} -eq 0 ]; then
  echo "No docker-compose.yml files found"
  exit 0
fi

echo "Repo root: $REPO_ROOT"
echo "Apps dir : $APPS_DIR"
echo "Found ${#compose_files[@]} compose file(s)."
echo "Parallelism: $MAX_PARALLEL"
[ -n "$ONLY_APP" ] && echo "Filtering to ONLY_APP=$ONLY_APP"
echo

ok_count=0
fail_count=0
skip_count=0
failed_apps=()

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

deploy_one() {
  local compose="$1"
  local appdir
  appdir="$(basename "$(dirname "$compose")")"

  if [ -n "$ONLY_APP" ] && [ "$appdir" != "$ONLY_APP" ]; then
    echo "SKIP:$appdir" >"$tmp_dir/$appdir.result"
    return
  fi

  local abs_compose compose_dir app_env
  abs_compose="$(readlink -f "$compose" || echo "$compose")"
  compose_dir="$(dirname "$abs_compose")"
  app_env="$compose_dir/.env"

  echo "──> [$appdir] Starting"

  dc_cmd=("$RUN" docker compose -f "$abs_compose")
  if [ -f "$app_env" ]; then
    dc_cmd+=("--env-file" "$app_env")
  fi

  # Explicit app selection also enables profile-gated, on-demand services.
  if [ -n "$ONLY_APP" ]; then
    dc_cmd+=(--profile "*")
  fi

  if ! "${dc_cmd[@]}" config --quiet; then
    echo "    [$appdir] Config validation failed"
    echo "FAIL:$appdir" >"$tmp_dir/$appdir.result"
    return
  fi

  if [ -z "$("${dc_cmd[@]}" config --services)" ]; then
    echo "    [$appdir] Disabled (use ONLY_APP=$appdir to deploy)"
    echo "SKIP:$appdir" >"$tmp_dir/$appdir.result"
    return
  fi

  if ! "${dc_cmd[@]}" pull; then
    echo "    [$appdir] Image pull failed"
    echo "FAIL:$appdir" >"$tmp_dir/$appdir.result"
    return
  fi

  if "${dc_cmd[@]}" up -d --remove-orphans; then
    echo "    [$appdir] OK"
    echo "OK:$appdir" >"$tmp_dir/$appdir.result"
  else
    echo "    [$appdir] Deploy failed"
    echo "FAIL:$appdir" >"$tmp_dir/$appdir.result"
  fi
}

export -f deploy_one
export RUN ONLY_APP tmp_dir

printf "%s\n" "${compose_files[@]}" |
  xargs -n1 -P "$MAX_PARALLEL" bash -c 'deploy_one "$@"' _

# Collect results
for f in "$tmp_dir"/*.result; do
  status="${f##*/}"
  result="$(cat "$f")"

  case "$result" in
    OK:*)
      ok_count=$((ok_count+1))
      ;;
    SKIP:*)
      skip_count=$((skip_count+1))
      ;;
    FAIL:*)
      fail_count=$((fail_count+1))
      failed_apps+=("${result#FAIL:}")
      ;;
  esac
done

echo
echo "Summary: ok=$ok_count skipped=$skip_count failed=$fail_count"

if [ "$fail_count" -gt 0 ]; then
  echo
  echo "Failed apps:"
  for app in "${failed_apps[@]}"; do
    echo "  - $app"
  done
  exit 1
fi
