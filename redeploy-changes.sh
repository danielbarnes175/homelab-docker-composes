#!/usr/bin/env bash
set -euo pipefail

# --- knobs / envs -------------------------------------------------------------
SLEEP_BETWEEN=${SLEEP_BETWEEN:-2}
ONLY_APP=${ONLY_APP:-}
AUTO_STOP=${AUTO_STOP:-true}
DRY_ONLY=${DRY_ONLY:-false}
DIFF_RANGE=${DIFF_RANGE:-}
BASE_COMMIT=${BASE_COMMIT:-}
STATE_FILE=".last_deploy_commit"
# -----------------------------------------------------------------------------

# Repo root
if git_root=$(git rev-parse --show-toplevel 2>/dev/null); then
  REPO_ROOT="$git_root"
else
  SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
  REPO_ROOT="$SCRIPT_DIR"
fi
cd "$REPO_ROOT"
APPS_DIR="$REPO_ROOT/apps"
[ -d "$APPS_DIR" ] || { echo "ERROR: apps dir not found at $APPS_DIR"; exit 1; }

# sudo decision
if [ "${EUID:-$(id -u)}" -ne 0 ]; then RUN="sudo"; else RUN=""; fi

# Diff range
HEAD_COMMIT=$(git rev-parse HEAD)
if [ -n "$DIFF_RANGE" ]; then
  RANGE="$DIFF_RANGE"
elif [ -n "$BASE_COMMIT" ]; then
  RANGE="${BASE_COMMIT}..${HEAD_COMMIT}"
elif [ -s "$STATE_FILE" ]; then
  BASE_COMMIT=$(cat "$STATE_FILE")
  RANGE="${BASE_COMMIT}..${HEAD_COMMIT}"
else
  RANGE="HEAD~1..HEAD"
fi

echo "Repo root : $REPO_ROOT"
echo "Apps dir  : $APPS_DIR"
echo "Git range : $RANGE"
[ -n "$ONLY_APP" ] && echo "Filter    : ONLY_APP=$ONLY_APP"
echo

# Changed compose files
mapfile -t changed_files < <(
  git diff --name-only --diff-filter=ACMRT "$RANGE" \
    | grep -E '^apps/[^/]+/docker-compose\.yml$' || true
)
[ ${#changed_files[@]} -gt 0 ] || { echo "No changed compose files. Nothing to do."; exit 0; }

# Filter to ONLY_APP if set
filtered=()
for f in "${changed_files[@]}"; do
  app="$(basename "$(dirname "$f")")"
  [ -n "$ONLY_APP" ] && [ "$app" != "$ONLY_APP" ] && continue
  filtered+=("$f")
done
[ ${#filtered[@]} -gt 0 ] || { echo "No changed compose files match ONLY_APP filter."; exit 0; }

echo "Changed compose files:"
printf '  - %s\n' "${filtered[@]}"
echo

# --- helpers ------------------------------------------------------------------

# Parse compose: prints lines like "PROJECT=<name>" and "PORT=<hostport>"
parse_compose() {
  local compose="$1"
  python3 - <<'PY' "$compose"
import sys, yaml, os
p = sys.argv[1]
with open(p, 'r') as f:
    data = yaml.safe_load(f) or {}
# project name: top-level "name:" overrides directory-based default
proj = data.get('name')
if not proj:
    # fall back to parent dir name of compose file
    proj = os.path.basename(os.path.dirname(p))
print(f"PROJECT={proj}")

# gather ports in both syntaxes
ports = set()

services = (data.get('services') or {}) if isinstance(data, dict) else {}
for svc_name, svc in services.items():
    if not isinstance(svc, dict): 
        continue
    # short syntax: ["8080:80/tcp", "127.0.0.1:9090:9090"]
    for entry in (svc.get('ports') or []):
        if isinstance(entry, str):
            # strip quotes and spaces
            e = entry.strip().strip('"').strip("'")
            # split "ip:host:container[/proto]" -> get first integer as host
            parts = e.split(':')
            # e.g. ["127.0.0.1","8080","80/tcp"] or ["8080","80"]
            for part in parts:
                if part.isdigit():
                    ports.add(int(part))
                    break
        elif isinstance(entry, dict):
            # long syntax:
            # - target: 80
            #   published: 8080
            #   protocol: tcp
            pub = entry.get('published')
            if isinstance(pub, int) or (isinstance(pub, str) and pub.isdigit()):
                ports.add(int(pub))
    # network_mode: host -> no published ports to parse; handled later by project stop
# emit
for hp in sorted(ports):
    print(f"PORT={hp}")
PY
}

stop_by_port() {
  local port="$1"
  local ids
  ids=$($RUN docker ps -q --filter "publish=$port" || true)
  [ -z "$ids" ] && return 1
  echo "      Stopping container(s) publishing host port $port: $ids"
  $RUN docker stop $ids >/dev/null
  return 0
}

stop_by_project() {
  local project="$1"
  local ids
  ids=$($RUN docker ps -q --filter "label=com.docker.compose.project=$project" || true)
  [ -z "$ids" ] && return 1
  echo "      Stopping container(s) for project '$project': $ids"
  $RUN docker stop $ids >/dev/null
  return 0
}

# -----------------------------------------------------------------------------

fail_count=0
skip_count=0
ok_count=0

for rel in "${filtered[@]}"; do
  app="$(basename "$(dirname "$rel")")"
  compose="$REPO_ROOT/$rel"
  abs_compose="$(readlink -f "$compose" || echo "$compose")"

  echo "──> Processing: $app"
  echo "    Compose: $abs_compose"

  # Parse compose (project + ports)
  meta=$(parse_compose "$abs_compose")
  project=$(echo "$meta" | awk -F= '/^PROJECT=/{print $2}')
  mapfile -t host_ports < <(echo "$meta" | awk -F= '/^PORT=/{print $2}')

  # First dry-run
  if ! $RUN casaos-cli app-management install --dry-run -f "$abs_compose" 2>dryrun.err; then
    echo "    Dry-run failed:"
    sed 's/^/      /' dryrun.err || true

    if grep -qi 'ports in use' dryrun.err && [ "$AUTO_STOP" = "true" ]; then
      echo "    Attempting to free ports / stop existing instance..."
      freed=false
      # Try by ports (if any)
      if [ ${#host_ports[@]} -gt 0 ]; then
        for p in "${host_ports[@]}"; do
          stop_by_port "$p" && freed=true
        done
      fi
      # If no ports parsed or nothing stopped, try by compose project label
      if [ "$freed" = "false" ]; then
        stop_by_project "$project" && freed=true || true
      fi

      sleep 1
      if ! $RUN casaos-cli app-management install --dry-run -f "$abs_compose" 2>dryrun2.err; then
        echo "    Dry-run still failing after stop attempt:"
        sed 's/^/      /' dryrun2.err || true
        skip_count=$((skip_count+1)); rm -f dryrun.err dryrun2.err; echo; continue
      fi
      rm -f dryrun2.err
    elif grep -qi 'ports in use' dryrun.err && [ "$AUTO_STOP" != "true" ]; then
      echo "    AUTO_STOP=false; skipping."
      skip_count=$((skip_count+1)); rm -f dryrun.err; echo; continue
    else
      echo "    Non-port error; skipping."
      skip_count=$((skip_count+1)); rm -f dryrun.err; echo; continue
    fi
  fi
  rm -f dryrun.err

  if [ "$DRY_ONLY" = "true" ]; then
    echo "    DRY_ONLY=true → validated. Skipping real install."
    echo
    continue
  fi

  echo "    Installing updated app..."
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

if [ $fail_count -eq 0 ] && [ "$DRY_ONLY" != "true" ]; then
  echo "$HEAD_COMMIT" > "$STATE_FILE"
  echo "Updated state file: $STATE_FILE -> $HEAD_COMMIT"
else
  echo "Not updating $STATE_FILE due to failures or DRY_ONLY."
fi
