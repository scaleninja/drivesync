#!/usr/bin/env bash
# Refresh the third-party notices bundled with the app.
#
#   Tools/update-notices.sh [path-to-dsync-repo]
#
# The default is the dsync repo this app folder lives in, or else a checkout beside it (../drive).
#
# DriveSync ships dsync inside its bundle, so it also distributes the Rust crates dsync links,
# and their licences have to travel with it. The notices are generated in the dsync repo, which
# is where the dependency graph lives; this copies them in for the two macOS architectures the
# helper is built for.
#
# Run it whenever bin/dsync is replaced with a build from a different dsync version.
set -euo pipefail

app=$(cd "$(dirname "$0")/.." && pwd)
repo=${1:-}
for candidate in "$app/.." "$app/../drive"; do
  if [ -z "$repo" ] && [ -x "$candidate/scripts/third-party-notices.sh" ]; then
    repo=$(cd "$candidate" && pwd)
  fi
done
generator=${repo:-}/scripts/third-party-notices.sh
out=$app/DriveSync/THIRD-PARTY-NOTICES.md

if [ ! -x "$generator" ]; then
  echo "dsync's generator not found at ${generator:-<unset>}" >&2
  echo "usage: $0 [path-to-dsync-repo]" >&2
  exit 1
fi

"$generator" x86_64-apple-darwin aarch64-apple-darwin > "$out"
echo "wrote $out ($(wc -c < "$out" | tr -d ' ') bytes, $(grep -c '^### ' "$out") licence texts)"
