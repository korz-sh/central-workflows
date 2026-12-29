#!/usr/bin/env bash
# This repo's own branch flow (git flow stage 1, korz-root change 2026-12-29-git-flow-develop-master,
# task C6): `develop` is integration, `main` is the release channel callers pin from.
#
#   - pr-check runs on pushes to develop and on every PR except the ones INTO main: a release PR
#     (release/<name> -> main) carries a tree that already passed on develop and runs nothing;
#     stacked PRs into feature branches keep running;
#   - every test file under tests/ is run by pr-check, so a new test cannot sit unwired;
#   - scripts/check-caller-pins.sh fails on a central-workflows ref that is not a full commit sha.
#
# Static. No network.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/.."
PR="$ROOT/.github/workflows/pr-check.yml"
PINS="$ROOT/scripts/check-caller-pins.sh"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

q() {
  python3 - "$PR" "$1" <<'PY'
import sys, yaml
try:
    wf = yaml.safe_load(open(sys.argv[1]))
    on = wf.get(True) or wf.get("on")
    print(eval(sys.argv[2]))
except Exception as e:
    print(f"<error {type(e).__name__}: {e}>")
PY
}
check() { local got; got="$(q "$2")"; [ "$got" = "$3" ] && ok "$1" || fail "$1 (got: $got)"; }

check "events: pull_request and push only" 'sorted(on)' "['pull_request', 'push']"
check "push runs on develop only (main is a release, not a merge target)" 'on["push"]' "{'branches': ['develop']}"
check "pull_request ignores PRs into main and filters nothing else" 'on["pull_request"]' "{'branches-ignore': ['main']}"

# Every test file is wired into pr-check.yml.
for t in "$ROOT"/tests/*.test.sh "$ROOT"/tests/test_*.sh; do
  n="tests/$(basename "$t")"
  grep -qE "bash $n([[:space:]]|$)" "$PR" && ok "pr-check runs $n" || fail "pr-check does not run $n"
done

# --- check-caller-pins.sh --------------------------------------------------------
[ -f "$PINS" ] || { echo "FAIL  scripts/check-caller-pins.sh does not exist"; exit 1; }
W="$(mktemp -d)"
S="$(printf 'ab12%.0s' $(seq 10))"
mkdir -p "$W/good" "$W/bad" "$W/none" "$W/commented"
printf 'jobs:\n  a:\n    uses: korz-sh/central-workflows/.github/workflows/deploy-lambda.yml@%s\n  b:\n    steps:\n      - uses: korz-sh/central-workflows/.github/actions/semgrep-scan@%s\n      - uses: actions/checkout@v7\n' "$S" "$S" > "$W/good/deploy.yml"
printf 'jobs:\n  a:\n    uses: korz-sh/central-workflows/.github/workflows/deploy-lambda.yml@%s\n  b:\n    uses: "korz-sh/central-workflows/.github/workflows/build-docker-ecr.yml@main"\n' "$S" > "$W/bad/build.yml"
printf 'jobs:\n  c:\n    uses: korz-sh/central-workflows/.github/workflows/db-migrate.yml@%s\n  d:\n    steps:\n      - uses: korz-sh/central-workflows/.github/actions/supply-chain-scan@v1\n' "${S:0:12}" > "$W/bad/security.yaml"
printf 'jobs:\n  a:\n    uses: actions/checkout@v7\n' > "$W/none/ci.yml"
printf '# uses: korz-sh/central-workflows/.github/workflows/deploy-lambda.yml@main\njobs:\n  a:\n    uses: korz-sh/central-workflows/.github/workflows/deploy-lambda.yml@%s\n' "$S" > "$W/commented/x.yml"

out="$(bash "$PINS" "$W/good" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "pins: full shas pass ($out)" || fail "pins good rc=$rc: $out"
out="$(bash "$PINS" "$W/none" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "pins: a repo that calls nothing passes" || fail "pins none rc=$rc: $out"
out="$(bash "$PINS" "$W/commented" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "pins: a comment is not a reference" || fail "pins commented rc=$rc: $out"
out="$(bash "$PINS" "$W/bad" 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q 'build.yml:5: .*@main' <<<"$out" && grep -q 'security.yaml:3: .*@ab12ab12ab12' <<<"$out" \
   && grep -q 'security.yaml:6: .*@v1' <<<"$out" && ! grep -q 'build.yml:3' <<<"$out"; then
  ok "pins: @main, a short sha and a tag fail, named by file:line"
else fail "pins bad rc=$rc: $out"; fi
out="$(bash "$PINS" "$W/missing" 2>&1)"; rc=$?
[ "$rc" -eq 2 ] && ok "pins: a missing directory is an error, not a pass" || fail "pins missing rc=$rc: $out"

[ "$fails" -eq 0 ] && echo "all branch-flow cases passed" || { echo "$fails case(s) failed"; exit 1; }
