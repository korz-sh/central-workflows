#!/usr/bin/env bash
# deploy-agentcore.yml (aws-multi-account S2.10): a caller that passes the
# optional AWS_ROLE_ARN_DEPLOY_HUB secret deploys through two hops (tooling hub
# role, then role-chaining into the staging deploy role), like deploy-lambda.yml
# S2.9. A caller that does not pass it keeps today's single staging role.
# Static YAML assertions only. No AWS.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/deploy-agentcore.yml"
PR_CHECK="$HERE/../.github/workflows/pr-check.yml"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

q() {   # python expression over `job` (deploy) -> stdout
  python3 - "$WF" "$1" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
job = wf["jobs"]["deploy"]
call = wf[True]["workflow_call"]
step = lambda key: next((s for s in job["steps"] if key in (s.get("id"), s.get("name"))), {})
creds = [s for s in job["steps"] if str(s.get("uses", "")).startswith("aws-actions/configure-aws-credentials@")]
try:
    print(eval(sys.argv[2]))
except Exception as e:
    print(f"<error {type(e).__name__}: {e}>")
PY
}

[ "$(q 'call["secrets"]["AWS_ROLE_ARN_DEPLOY_HUB"]["required"]')" = "False" ] \
  && ok "hub secret is optional" || fail "hub secret missing or required"
# Optional at the call level since prod-provisioning 2.9 (prod-only callers omit it); stage still
# requires it in the target step, asserted in tests/agentcore-prod.test.sh.
[ "$(q 'call["secrets"]["AWS_ROLE_ARN_STAGING"]["required"]')" = "False" ] \
  && ok "staging secret declared (optional at call level)" || fail "staging secret missing or required"

[ "$(q 'creds[0].get("name")')" = "Configure AWS credentials" ] \
  && ok "first credentials step is 'Configure AWS credentials'" || fail "first credentials step name: $(q 'creds[0].get("name") if creds else None')"
[ "$(q 'step("Configure AWS credentials")["with"]["role-to-assume"]')" = '${{ secrets.AWS_ROLE_ARN_DEPLOY_HUB || secrets.AWS_ROLE_ARN_STAGING }}' ] \
  && ok "first hop: hub role, falls back to staging" || fail "first hop role expression"
[ "$(q 'step("Configure AWS credentials")["with"]["aws-region"]')" = '${{ inputs.aws-region }}' ] \
  && ok "first hop region from input" || fail "first hop region"

[ "$(q 'creds[1].get("name")')" = "hop" ] \
  && ok "hop is the second credentials step" || fail "second credentials step is not hop"
# GitHub rejects the whole workflow file if a step `if:` reads `secrets`
# ("Unrecognized named-value: 'secrets'"), so the secret is resolved in the
# job-level env and the hop tests that env var.
[ "$(q 'job.get("env", {}).get("HAS_DEPLOY_HUB")')" = "\${{ secrets.AWS_ROLE_ARN_DEPLOY_HUB != '' }}" ] \
  && ok "job env resolves the hub secret" || fail "job env HAS_DEPLOY_HUB: $(q 'job.get("env", {}).get("HAS_DEPLOY_HUB")')"
[ "$(q 'step("hop")["if"]')" = "env.HAS_DEPLOY_HUB == 'true'" ] \
  && ok "hop only runs with the hub secret (via job env)" || fail "hop condition: $(q 'step("hop").get("if")')"
[ "$(q '[s.get("name") for s in job["steps"] if "secrets." in str(s.get("if", ""))]')" = "[]" ] \
  && ok "no step if: references secrets." || fail "step if: references secrets.: $(q '[s.get("name") for s in job["steps"] if "secrets." in str(s.get("if", ""))]')"
[ "$(q 'step("hop")["with"]["role-to-assume"]')" = '${{ secrets.AWS_ROLE_ARN_STAGING }}' ] \
  && ok "hop chains into the staging role" || fail "hop role"
[ "$(q 'step("hop")["with"]["role-chaining"] is True')" = "True" ] \
  && ok "hop uses role-chaining" || fail "hop role-chaining"
[ "$(q 'step("hop")["with"]["aws-region"]')" = '${{ inputs.aws-region }}' ] \
  && ok "hop region from input" || fail "hop region"

grep -q 'run: bash tests/agentcore-hub.test.sh' "$PR_CHECK" \
  && ok "pr-check runs this test" || fail "pr-check does not run tests/agentcore-hub.test.sh"

[ "$fails" -eq 0 ] && echo "all agentcore-hub cases passed" || { echo "$fails case(s) failed"; exit 1; }
