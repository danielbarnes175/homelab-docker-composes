#!/usr/bin/env bash
set -euo pipefail

# --- config / knobs ---
MAX_PARALLEL=${MAX_PARALLEL:-10}   # number of apps deployed in parallel
ONLY_APP=${ONLY_APP:-}            # e.g. ONLY_APP=bazarr
# ----------------------

if ! [[ "$MAX_PARALLEL" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: MAX_PARALLEL must be a positive integer (received: $MAX_PARALLEL)"
  exit 2
fi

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

mapfile -t compose_files < <(find "$APPS_DIR" -type f -name 'docker-compose.yml' | sort)

if [ ${#compose_files[@]} -eq 0 ]; then
  echo "No docker-compose.yml files found"
  exit 0
fi

if [ -n "$ONLY_APP" ]; then
  app_found=false
  for compose in "${compose_files[@]}"; do
    if [ "$(basename "$(dirname "$compose")")" = "$ONLY_APP" ]; then
      app_found=true
      break
    fi
  done

  if [ "$app_found" = false ]; then
    echo "ERROR: app not found: $ONLY_APP"
    exit 2
  fi
fi

# Authenticate sudo once before parallel Docker workers start.
if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  RUN="sudo"
  sudo -v
else
  RUN=""
fi

echo "Repo root: $REPO_ROOT"
echo "Apps dir : $APPS_DIR"
echo "Found ${#compose_files[@]} compose file(s)."
echo "Parallelism: $MAX_PARALLEL"
[ -n "$ONLY_APP" ] && echo "Filtering to ONLY_APP=$ONLY_APP"
echo

updated_count=0
unchanged_count=0
disabled_count=0
skip_count=0
fail_count=0
updated_apps=()
disabled_apps=()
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
  local -a docker_cmd
  if [ -n "$RUN" ]; then
    docker_cmd=("$RUN" docker)
  else
    docker_cmd=(docker)
  fi

  dc_cmd=("${docker_cmd[@]}" compose -f "$abs_compose")

  echo "──> [$appdir] Starting"

  if [ -f "$app_env" ]; then
    dc_cmd+=("--env-file" "$app_env")
  fi

  # Deploy unprofiled services and services explicitly marked as enabled.
  # Services marked only as disabled remain excluded, even with ONLY_APP.
  dc_cmd+=(--profile enabled)

  if ! "${dc_cmd[@]}" config --quiet; then
    echo "    [$appdir] Config validation failed"
    echo "FAIL:$appdir" >"$tmp_dir/$appdir.result"
    return
  fi

  if [ -z "$("${dc_cmd[@]}" config --services)" ]; then
    echo "    [$appdir] Disabled (change its profile to enabled to deploy)"
    echo "DISABLED:$appdir" >"$tmp_dir/$appdir.result"
    return
  fi

  local before_images after_images image image_id
  before_images="$tmp_dir/$appdir.images.before"
  after_images="$tmp_dir/$appdir.images.after"

  while IFS= read -r image; do
    image_id="$("${docker_cmd[@]}" image inspect --format "{{.Id}}" "$image" 2>/dev/null || printf MISSING)"
    printf "%s=%s\n" "$image" "$image_id"
  done < <("${dc_cmd[@]}" config --images | sort -u) >"$before_images"

  if ! "${dc_cmd[@]}" pull; then
    echo "    [$appdir] Image pull failed"
    echo "FAIL:$appdir" >"$tmp_dir/$appdir.result"
    return
  fi

  while IFS= read -r image; do
    image_id="$("${docker_cmd[@]}" image inspect --format "{{.Id}}" "$image" 2>/dev/null || printf MISSING)"
    printf "%s=%s\n" "$image" "$image_id"
  done < <("${dc_cmd[@]}" config --images | sort -u) >"$after_images"

  image_state=UNCHANGED
  if ! cmp -s "$before_images" "$after_images"; then
    image_state=UPDATED
  fi

  if "${dc_cmd[@]}" up -d --remove-orphans; then
    echo "    [$appdir] $image_state"
    echo "$image_state:$appdir" >"$tmp_dir/$appdir.result"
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
  result="$(cat "$f")"

  case "$result" in
    UPDATED:*)
      updated_count=$((updated_count+1))
      updated_apps+=("${result#UPDATED:}")
      ;;
    UNCHANGED:*)
      unchanged_count=$((unchanged_count+1))
      ;;
    DISABLED:*)
      disabled_count=$((disabled_count+1))
      disabled_apps+=("${result#DISABLED:}")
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
echo "Summary: updated=$updated_count unchanged=$unchanged_count disabled=$disabled_count skipped=$skip_count failed=$fail_count"

if [ "$updated_count" -gt 0 ]; then
  echo
  echo "Updated images:"
  for app in "${updated_apps[@]}"; do
    echo "  - $app"
  done
fi

if [ "$disabled_count" -gt 0 ]; then
  echo
  echo "Disabled apps:"
  for app in "${disabled_apps[@]}"; do
    echo "  - $app"
  done
fi

if [ "$fail_count" -gt 0 ]; then
  echo
  echo "Failed apps:"
  for app in "${failed_apps[@]}"; do
    echo "  - $app"
  done
  exit 1
fi
