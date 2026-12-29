#!/usr/bin/env bash
# contract-breaking.yml deploy mode takes its base branch from the caller (git flow stage 1,
# korz-root change 2026-12-29-git-flow-develop-master, task C5).
#
# Deploy mode compares the deployed commit with the last successful run of the caller's workflow
# on a branch. That branch was `github.event.repository.default_branch`. Once a repo deploys
# staging from `develop` and production from its production branch, the default branch is the
# wrong answer for one of the two, so the caller names it: `base-branch: develop` for staging, the
# production branch for production. Empty in deploy mode fails closed; PR mode ignores it.
#
# Static YAML checks plus the lookup step run against a stub `gh`. No network.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/contract-breaking.yml"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

q() {
  python3 - "$WF" "$1" <<'PY'
import sys, yaml
try:
    wf = yaml.safe_load(open(sys.argv[1]))
    call = (wf.get(True) or wf.get("on"))["workflow_call"]
    steps = wf["jobs"]["breaking"]["steps"]
    step = lambda key: next((s for s in steps if key in (s.get("id"), s.get("name"))), {})
    code = [l for l in open(sys.argv[1]).read().splitlines() if not l.lstrip().startswith("#")]
    print(eval(sys.argv[2]))
except Exception as e:
    print(f"<error {type(e).__name__}: {e}>")
PY
}
check() { local got; got="$(q "$2")"; [ "$got" = "$3" ] && ok "$1" || fail "$1 (got: $got)"; }

check "input base-branch: optional string, empty by default" \
  '(call["inputs"]["base-branch"].get("required"), call["inputs"]["base-branch"]["type"], call["inputs"]["base-branch"].get("default"))' \
  "(False, 'string', '')"
check "the PR-mode inputs are unchanged" 'sorted(call["inputs"])' "['base-branch', 'base_ref', 'deploy', 'document', 'ignore-file', 'ref']"
check "the lookup reads BRANCH from inputs.base-branch" 'step("deployed")["env"]["BRANCH"]' '${{ inputs.base-branch }}'
check "the default branch is not read anywhere (outside comments)" '[l for l in code if "default_branch" in l]' "[]"
check "the lookup still runs in deploy mode only" 'step("deployed").get("if")' "inputs.deploy"

SCRIPT="$(q 'step("deployed")["run"]')"
W="$(mktemp -d)"; mkdir -p "$W/bin"
cat > "$W/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB/calls"
[ -f "$STUB/gh-fails" ] && { echo "HTTP 403" >&2; exit 1; }
echo 1111111111111111111111111111111111111111
SH
chmod +x "$W/bin/gh"
H="$(printf 'c%.0s' $(seq 40))"
run() {
  : > "$W/calls"; : > "$W/out"
  OUT="$(cd "$W" && env -i PATH="$W/bin:$PATH" STUB="$W" GITHUB_OUTPUT="$W/out" GH_TOKEN=x REPO=korz-sh/web-api \
    WORKFLOW_REF="korz-sh/web-api/.github/workflows/deploy.yml@refs/heads/develop" HEAD_SHA="$H" "$@" \
    bash -e -o pipefail -c "$SCRIPT" 2>&1)"; RC=$?
}

run BRANCH=develop
[ "$RC" -eq 0 ] && grep -q 'repos/korz-sh/web-api/actions/workflows/deploy.yml/runs?status=success&branch=develop&per_page=30' "$W/calls" \
  && grep -qx "sha=1111111111111111111111111111111111111111" "$W/out" \
  && ok "base-branch develop: looks up the last success on develop" || fail "develop rc=$RC calls=$(cat "$W/calls") out=$OUT"
run BRANCH=main
grep -q '&branch=main&' "$W/calls" && ok "base-branch main: looks up main" || fail "main: $(cat "$W/calls")"
run BRANCH=release/2026-12-30-x
[ "$RC" -eq 0 ] && grep -q '&branch=release/2026-12-30-x&' "$W/calls" && ok "a branch with / is accepted" || fail "slash branch rc=$RC: $OUT"

refuse() {
  local what="$1"; shift
  run "$@"
  if [ "$RC" -eq 2 ] && [ ! -s "$W/calls" ] && grep -q '::error::' <<<"$OUT"; then ok "refused before any API call: $what"
  else fail "$what: rc=$RC calls=$(cat "$W/calls") out=$OUT"; fi
}
refuse "empty base-branch in deploy mode" BRANCH=
grep -q "Pass base-branch" <<<"$OUT" && ok "empty base-branch: the error says to pass base-branch" || fail "empty base-branch message: $OUT"
refuse "a base-branch with a query string" 'BRANCH=main&status=failure'
refuse "a base-branch with a space" 'BRANCH=a b'
refuse "a base-branch starting with -" BRANCH=-x
refuse "a base-branch with .." BRANCH=a..b
refuse "a base-branch with a newline" BRANCH=$'main\nx'
refuse "an empty ref" BRANCH=develop HEAD_SHA=
touch "$W/gh-fails"; run BRANCH=develop; rm -f "$W/gh-fails"
[ "$RC" -eq 2 ] && grep -q 'did NOT run' <<<"$OUT" && ok "a failed lookup still fails the job" || fail "lookup failure rc=$RC: $OUT"

[ "$fails" -eq 0 ] && echo "all contract-breaking base-branch cases passed" || { echo "$fails case(s) failed"; exit 1; }
