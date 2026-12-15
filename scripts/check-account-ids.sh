#!/usr/bin/env bash
# Fail if any tracked file holds a 12-digit number that could be an AWS account id
# (security-baseline 8.1, spec sec-github GH-1).
#
# This repo is public and is the release channel of every org repo. The staging id that once sat in two comments
# is accepted in history (design 8.1: not a credential, already in forks and cached commit pages, and a force-push
# would break every `uses: ...@<sha>` pin). This check keeps any new one -- prod, tooling or staging -- out.
#
# Same semantics as the spec's check, `git grep -n -E '\b[0-9]{12}\b' -- . ':!*.lock'`, but the allow-list is
# applied per MATCH, not per line, so a documented fake id cannot hide a real one on the same line.
# Allow-list: the documented fake ids only. Use one of them in fixtures and examples.
# Output is path:line only: the id itself is never printed into a public job log.
#
# Usage: check-account-ids.sh [repo-dir]   (default: this repo)
set -u
ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
ALLOW='^(000000000000|123456789012)$'

hits=$(git -C "$ROOT" grep -n -o -I -E '\b[0-9]{12}\b' -- . ':!*.lock')
rc=$?
if [ "$rc" -gt 1 ]; then
  echo "account-id check could not read $ROOT (git grep exit $rc)"
  exit 2
fi

# each hit is path:line:match; the match and the line are the last two fields
bad=$(printf '%s\n' "$hits" | awk -F: -v allow="$ALLOW" 'NF >= 3 {
  id = $NF; line = $(NF - 1); path = $1
  for (i = 2; i <= NF - 2; i++) path = path ":" $i
  if (id !~ allow) print path ":" line
}' | sort -t: -k1,1 -k2,2n -u)

if [ -n "$bad" ]; then
  echo "A 12-digit number (possible AWS account id) is in a tracked file:"
  sed 's/^/  /' <<<"$bad"
  echo
  echo "Remove it, or use a documented fake id (000000000000 or 123456789012) in fixtures and examples."
  exit 1
fi
echo "no AWS account id in the tree (allow-list: 000000000000, 123456789012)"
