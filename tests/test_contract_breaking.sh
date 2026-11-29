#!/usr/bin/env bash
# Tests for scripts/contract-breaking.sh. Plain bash, no framework.
#
# The fixtures are a real service document (rbac-api's, OpenAPI 3.1.0) plus the
# breaks that hurt us. Each case builds a throwaway git repo whose base commit
# holds base.json, puts the case's document in the working tree, and runs the
# gate the way a producer repo does.
#
# A gate that can only say "pass" proves nothing, so half of these cases must
# FAIL for the right reason. To prove this file itself can go red, break the
# script on purpose (see the mutation note in the PR).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
GATE="$HERE/../scripts/contract-breaking.sh"
FIX="$HERE/fixtures/openapi"
fails=0

new_repo() {                       # $1 = dir, $2 = committed document or "none"
  mkdir -p "$1" && cd "$1" || exit 2
  git init -q . && git config user.email t@example.invalid && git config user.name t
  git config commit.gpgsign false
  if [ "$2" != none ]; then cp "$FIX/$2" openapi.json; git add openapi.json; fi
  git commit -q --allow-empty -m base
}

# expect NAME WANT_EXIT WANT_TEXT -- runs the gate in the current dir
expect() {
  local name="$1" want="$2" text="$3" out rc
  out="$(bash "$GATE" --base HEAD 2>&1)"; rc=$?
  if [ "$rc" -ne "$want" ] || ! printf '%s' "$out" | grep -qF -- "$text"; then
    echo "FAIL  $name: exit $rc (want $want), wanted text: $text"
    printf '%s\n' "$out" | sed 's/^/        /' | head -15
    fails=$((fails + 1))
  else
    echo "ok    $name"
  fi
}

# expect_args NAME WANT_EXIT WANT_TEXT ARGS... -- runs the gate with explicit args
expect_args() {
  local name="$1" want="$2" text="$3" out rc; shift 3
  out="$(bash "$GATE" "$@" 2>&1)"; rc=$?
  if [ "$rc" -ne "$want" ] || ! printf '%s' "$out" | grep -qF -- "$text"; then
    echo "FAIL  $name: exit $rc (want $want), wanted text: $text"
    printf '%s\n' "$out" | sed 's/^/        /' | head -15
    fails=$((fails + 1))
  else
    echo "ok    $name"
  fi
}

# a repo whose history is base.json -> (second commit) $2; HEAD is the second commit
two_commits() {
  new_repo "$1" base.json; cp "$FIX/$2" openapi.json
  git commit -q -am change
}

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

# --- the four breaks, each named by operation and field -----------------------
new_repo "$T/a" base.json; cp "$FIX/rm_prop.json"   openapi.json
expect "response property removed" 1 'userCount'
new_repo "$T/b" base.json; cp "$FIX/rm_op.json"     openapi.json
expect "operation removed" 1 'DELETE /tenants/{tenantId}/roles/{roleId}'
new_repo "$T/c" base.json; cp "$FIX/req_field.json" openapi.json
expect "request field became required" 1 'permissions'
new_repo "$T/d" base.json; cp "$FIX/retype.json"    openapi.json
expect "response property retyped" 1 'userCount'

# --- things that must pass ----------------------------------------------------
new_repo "$T/e" base.json
expect "document unchanged" 0 'no changes'
new_repo "$T/f" base.json; cp "$FIX/additive.json"  openapi.json
expect "additive change" 0 'No breaking changes'
new_repo "$T/g" none; cp "$FIX/base.json" openapi.json
expect "no document at base" 0 'new document'

# --- waivers ------------------------------------------------------------------
WAIVER='DELETE /tenants/{tenantId}/roles/{roleId} API removed without deprecation'
new_repo "$T/h" base.json; cp "$FIX/rm_op.json" openapi.json
printf '# web-api updated in #1\n%s\n' "$WAIVER" > openapi.breaking-allowed.txt
expect "waived break" 0 'waived'

new_repo "$T/i" base.json; cp "$FIX/additive.json" openapi.json
printf '%s\n' "$WAIVER" > openapi.breaking-allowed.txt
expect "waiver added for nothing" 1 "$WAIVER"

# an earlier PR's waiver, already merged: the base contains the line and the
# break it excused, so the line matches nothing now and must stay harmless
new_repo "$T/j" base.json
printf '%s\n' "$WAIVER" > openapi.breaking-allowed.txt
git add openapi.breaking-allowed.txt; git commit -q -m "old waiver"
cp "$FIX/additive.json" openapi.json
expect "old inert waiver" 0 'No breaking changes'

# A COMMENT that quotes a waiver must not waive anything: every producer's header
# shows an example line, and oasdiff itself does not treat `#` as a comment.
new_repo "$T/r" base.json; cp "$FIX/rm_op.json" openapi.json
printf '# example, not a waiver:\n#   %s\n' "$WAIVER" > openapi.breaking-allowed.txt
git add openapi.breaking-allowed.txt; git commit -q -m "header with an example"
cp "$FIX/rm_op.json" openapi.json
expect "waiver quoted in a comment is not a waiver" 1 'DELETE /tenants/{tenantId}/roles/{roleId}'

# --- deploy mode: the base is the push's `before`, or the last deployed sha ----
# A deploy gate runs on the commit that reached the default branch. `before` is
# what the push replaced; `deployed` is the sha of the last successful deploy.
ZERO=0000000000000000000000000000000000000000

two_commits "$T/k" rm_prop.json
expect_args "deploy: break since before" 1 'userCount' --before HEAD~1
two_commits "$T/l" additive.json
expect_args "deploy: additive since before" 0 'No breaking changes' --before HEAD~1

two_commits "$T/m" rm_prop.json
expect_args "deploy: first push (zeros), nothing deployed" 0 'nothing to compare' --before $ZERO
expect_args "deploy: no before, nothing deployed" 0 'nothing to compare'  --deployed ""
expect_args "deploy: zeros falls through to deployed" 1 'userCount' --before $ZERO --deployed HEAD~1

# force push: `before` is a commit that is no longer an ancestor of HEAD
two_commits "$T/n" rm_prop.json
git checkout -q -b old HEAD~1; git commit -q --allow-empty -m rewritten-away; OLD=$(git rev-parse HEAD)
git checkout -q -; git branch -q -D old; git reflog expire --expire=now --all
expect_args "deploy: force push, falls back to deployed" 1 'userCount' --before "$OLD" --deployed HEAD~1
expect_args "deploy: force push, nothing deployed" 0 'not an ancestor' --before "$OLD"
expect_args "deploy: before unknown to the clone" 0 'nothing to compare' --before 1111111111111111111111111111111111111111

# the last deployed sha was rewritten away: compare with the common ancestor
two_commits "$T/o" rm_prop.json
git checkout -q -b side HEAD~1; git commit -q --allow-empty -m side; SIDE=$(git rev-parse HEAD); git checkout -q -
expect_args "deploy: deployed diverged, uses merge base" 1 'userCount' --deployed "$SIDE"

# a waiver added since the last deployed sha excuses the break since then
two_commits "$T/p" rm_op.json
printf '# web-api updated\n%s\n' "$WAIVER" > openapi.breaking-allowed.txt
git add -A; git commit -q -m waiver
expect_args "deploy: waived since deployed" 0 'waived' --deployed HEAD~2
expect_args "deploy: before missing and deployed given" 0 'waived' --before $ZERO --deployed HEAD~2

# a tooling failure is never a pass
two_commits "$T/q" rm_prop.json
expect_args "deploy: no document is a failure" 2 'not found' --before HEAD~1 --document nope.json

[ "$fails" -eq 0 ] && echo "all contract-breaking cases passed" || { echo "$fails case(s) failed"; exit 1; }
