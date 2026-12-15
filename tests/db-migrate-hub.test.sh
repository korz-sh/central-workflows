#!/usr/bin/env bash
# db-migrate.yml (prod-provisioning 2.4, design 15): a caller that passes the optional
# AWS_ROLE_ARN_HUB secret (deploy-prod.yml passes the tooling release role) migrates through two hops:
# hub role first, then role-chaining into AWS_ROLE_ARN (the prod deploy role). A caller that does not
# pass it (every staging caller) keeps today's single AWS_ROLE_ARN step. Static YAML only. No AWS.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/db-migrate.yml"
PR_CHECK="$HERE/../.github/workflows/pr-check.yml"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

q() {   # python expression over job (migrate), call, step(key), creds, idx(name) -> stdout
  python3 - "$WF" "$1" <<'PY'
import sys, yaml
try:
    wf = yaml.safe_load(open(sys.argv[1]))
    job = wf["jobs"]["migrate"]
    call = wf[True]["workflow_call"]
    steps = job["steps"]
    step = lambda key: next((s for s in steps if key in (s.get("id"), s.get("name"))), {})
    idx = lambda key: next((i for i, s in enumerate(steps) if key in (s.get("id"), s.get("name"))), -1)
    creds = [s for s in steps if str(s.get("uses", "")).startswith("aws-actions/configure-aws-credentials@")]
    print(eval(sys.argv[2]))
except Exception as e:
    print(f"<error {type(e).__name__}: {e}>")
PY
}
check() { local got; got="$(q "$2")"; [ "$got" = "$3" ] && ok "$1" || fail "$1 (got: $got)"; }

check "AWS_ROLE_ARN stays required" 'call["secrets"]["AWS_ROLE_ARN"]["required"]' "True"
check "AWS_ROLE_ARN_HUB is optional" 'call["secrets"]["AWS_ROLE_ARN_HUB"]["required"]' "False"
check "exactly two credentials steps" 'len(creds)' "2"
check "first credentials step: hub role, falls back to AWS_ROLE_ARN" 'creds[0]["with"]["role-to-assume"]' '${{ secrets.AWS_ROLE_ARN_HUB || secrets.AWS_ROLE_ARN }}'
check "first credentials step always runs" 'creds[0].get("if")' "None"
check "first credentials step region from input" 'creds[0]["with"]["aws-region"]' '${{ inputs.aws-region }}'
check "job env resolves the hub secret (step if: cannot read secrets)" 'job.get("env", {}).get("HAS_HUB")' "\${{ secrets.AWS_ROLE_ARN_HUB != '' }}"
check "second credentials step is hop" 'creds[1].get("name")' "hop"
check "hop only runs with the hub secret" 'creds[1].get("if")' "env.HAS_HUB == 'true'"
check "hop chains into AWS_ROLE_ARN" 'creds[1]["with"]["role-to-assume"]' '${{ secrets.AWS_ROLE_ARN }}'
check "hop uses role-chaining" 'creds[1]["with"].get("role-chaining") is True' "True"
check "hop region from input" 'creds[1]["with"]["aws-region"]' '${{ inputs.aws-region }}'
check "hop comes before wake and migrate" \
  'idx("hop") < idx("Wake staging") < idx("Migrate inside korz-${{ inputs.env }}-db-migrate")' "True"
check "no step if: references secrets." '[s.get("name") for s in steps if "secrets." in str(s.get("if", ""))]' "[]"
check "wake stays stage-only" 'step("Wake staging").get("if")' "inputs.env == 'stage'"
check "DB_ENV passes inputs.env through (prod reaches the script)" \
  'step("Migrate inside korz-${{ inputs.env }}-db-migrate")["env"]["DB_ENV"]' '${{ inputs.env }}'

grep -q 'run: bash tests/db-migrate-hub.test.sh' "$PR_CHECK" && ok "pr-check runs this test" || fail "pr-check does not run tests/db-migrate-hub.test.sh"

[ "$fails" -eq 0 ] && echo "all db-migrate-hub cases passed" || { echo "$fails case(s) failed"; exit 1; }
