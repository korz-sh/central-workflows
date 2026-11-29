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

[ "$fails" -eq 0 ] && echo "all contract-breaking cases passed" || { echo "$fails case(s) failed"; exit 1; }
