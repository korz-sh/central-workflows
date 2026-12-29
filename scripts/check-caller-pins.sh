#!/usr/bin/env bash
# Fails on any reference to this repo's workflows or actions that is not pinned to a full commit
# sha (git flow stage 1, korz-root change 2026-12-29-git-flow-develop-master, C6 and design 10.1.8).
#
# Callers pin `korz-sh/central-workflows/...@<40-hex sha>` of a main release. `@main` (or a tag, or
# a short sha) makes every merge to main live in that caller at once, with no review on its side.
# Run it on a caller's workflows directory: korz-dev drift and each caller's own CI can call it.
#
# usage: check-caller-pins.sh <dir> [<dir> ...]   (scans *.yml and *.yaml, comments ignored)
# exit: 0 all pinned, 1 unpinned references (printed as file:line: ref), 2 usage error
set -euo pipefail

[ "$#" -ge 1 ] || { echo "usage: check-caller-pins.sh <dir> [<dir> ...]" >&2; exit 2; }
bad=0; seen=0
for dir in "$@"; do
  [ -d "$dir" ] || { echo "check-caller-pins: no such directory: $dir" >&2; exit 2; }
  while IFS= read -r -d '' f; do
    n=0
    while IFS= read -r line || [ -n "$line" ]; do
      n=$((n + 1))
      code="${line%%#*}"
      [[ "$code" =~ uses:[[:space:]]*[\"\']?korz-sh/central-workflows/([^@[:space:]\"\']+)@([^[:space:]\"\']*) ]] || continue
      seen=$((seen + 1))
      path="${BASH_REMATCH[1]}"; ref="${BASH_REMATCH[2]}"
      if ! [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
        echo "$f:$n: korz-sh/central-workflows/$path@$ref is not pinned to a full commit sha"
        bad=$((bad + 1))
      fi
    done < "$f"
  done < <(find "$dir" -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 | sort -z)
done
if [ "$bad" -gt 0 ]; then
  echo "$bad of $seen central-workflows reference(s) not pinned. Pin the full sha of a central-workflows main release."
  exit 1
fi
echo "$seen central-workflows reference(s), all pinned to a full sha"
