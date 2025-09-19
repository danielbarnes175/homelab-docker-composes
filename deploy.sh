#!/usr/bin/env bash
set -euo pipefail

REPO=~/casaos-composes
cd "$REPO"
git pull --ff-only

changed_files=$(git diff --name-only HEAD~1 HEAD | grep 'apps/.*/docker-compose.yml' || true)

for f in $changed_files; do
  appdir=$(dirname "$f")
  compose="$REPO/$f"

  # If this app is managed by CasaOS
  if grep -q 'x-casaos' "$compose" || [ -f "$appdir/casaos-app-info.json" ]; then
    echo "Reinstalling CasaOS app from $compose"
    sudo casaos-cli app-management install -f "$compose"
  else
    echo "Redeploying pure compose app in $appdir"
    (cd "$appdir" && docker compose pull && docker compose up -d)
  fi
done
