#!/usr/bin/env bash
# deploy-agentcore.yml (prod-provisioning 2.5, design 15): `deploy-target` (stage|prod, default stage).
# stage keeps the S2.10 path (optional AWS_ROLE_ARN_DEPLOY_HUB -> AWS_ROLE_ARN_STAGING) and wakes staging;
# AWS_ROLE_ARN_STAGING is optional at the call level (2.9 prod-only callers) but stage fails without it.
# prod assumes KORZ_RELEASE_ROLE_ARN then role-chains into KORZ_PROD_DEPLOY_ROLE_ARN; with either prod
# secret empty it fails before any AWS call, never falling back to a staging role; it does not wake staging.
# Static YAML assertions plus the validation and :latest scripts run locally. No AWS.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/deploy-agentcore.yml"
PR_CHECK="$HERE/../.github/workflows/pr-check.yml"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

q() {   # python expression over job (deploy), call, steps, step(key), idx(key), creds -> stdout
  python3 - "$WF" "$1" <<'PY'
import sys, yaml
try:
    wf = yaml.safe_load(open(sys.argv[1]))
    job = wf["jobs"]["deploy"]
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

check "deploy-target input: string, default stage" \
  '(call["inputs"]["deploy-target"]["type"], call["inputs"]["deploy-target"].get("required", False), call["inputs"]["deploy-target"]["default"])' \
  "('string', False, 'stage')"
check "prod secrets declared optional" \
  '[call["secrets"][k]["required"] for k in ("KORZ_RELEASE_ROLE_ARN", "KORZ_PROD_DEPLOY_ROLE_ARN")]' "[False, False]"
check "job env resolves both prod secrets" 'job["env"].get("HAS_PROD_ROLES")' \
  "\${{ secrets.KORZ_RELEASE_ROLE_ARN != '' && secrets.KORZ_PROD_DEPLOY_ROLE_ARN != '' }}"
check "staging secret optional at call level (prod-only callers omit it, 2.9)" \
  'call["secrets"]["AWS_ROLE_ARN_STAGING"]["required"]' "False"
check "job env resolves the staging secret" 'job["env"].get("HAS_STAGING_ROLE")' \
  "\${{ secrets.AWS_ROLE_ARN_STAGING != '' }}"
check "the target check is the first step, before any credentials" \
  '(idx("target"), "uses" in steps[0], step("target")["env"]["TARGET"])' "(0, False, '\${{ inputs.deploy-target }}')"

check "stage credentials step only for stage, S2.10 role unchanged" \
  '(step("Configure AWS credentials").get("if"), step("Configure AWS credentials")["with"]["role-to-assume"])' \
  "(\"inputs.deploy-target == 'stage'\", '\${{ secrets.AWS_ROLE_ARN_DEPLOY_HUB || secrets.AWS_ROLE_ARN_STAGING }}')"
check "prod release step only for prod, release role, no fallback" \
  '(step("Configure AWS credentials (prod)").get("if"), step("Configure AWS credentials (prod)")["with"]["role-to-assume"], step("Configure AWS credentials (prod)")["with"]["aws-region"])' \
  "(\"inputs.deploy-target == 'prod'\", '\${{ secrets.KORZ_RELEASE_ROLE_ARN }}', '\${{ inputs.aws-region }}')"
check "prod hop only for prod, chains into the prod deploy role" \
  '(step("hop (prod)").get("if"), step("hop (prod)")["with"]["role-to-assume"], step("hop (prod)")["with"].get("role-chaining") is True, step("hop (prod)")["with"]["aws-region"])' \
  "(\"inputs.deploy-target == 'prod'\", '\${{ secrets.KORZ_PROD_DEPLOY_ROLE_ARN }}', True, '\${{ inputs.aws-region }}')"
check "prod hop comes right after the prod release step" 'idx("hop (prod)") == idx("Configure AWS credentials (prod)") + 1' "True"
check "no credentials step that can run on prod names a staging secret" \
  '[s.get("name") for s in creds if "prod" in str(s.get("if", "")) and ("STAGING" in str(s["with"]) or "DEPLOY_HUB" in str(s["with"]) or "||" in str(s["with"]))]' "[]"
check "every credentials step is gated by target or hub env" \
  '[s.get("name") for s in creds if not s.get("if")]' "[]"
check "all credentials steps come before reading the runtime" 'max(steps.index(s) for s in creds) < idx("read")' "True"
check "wake staging only for stage" 'step("Wake staging").get("if")' "inputs.deploy-target == 'stage'"
check "no step if: references secrets." '[s.get("name") for s in steps if "secrets." in str(s.get("if", ""))]' "[]"

# The target check, run locally: it decides before any AWS call.
TARGET_SCRIPT="$(q 'step("target")["run"]')"
vt() { (env -i PATH="$PATH" "$@" bash -c "$TARGET_SCRIPT") >/dev/null 2>&1; echo $?; }
[ "$(vt TARGET=stage HAS_STAGING_ROLE=true HAS_PROD_ROLES=false HAS_DEPLOY_HUB=false)" = 0 ] && ok "stage, no extra secrets: passes" || fail "stage rejected"
[ "$(vt TARGET=stage HAS_STAGING_ROLE=true HAS_PROD_ROLES=false HAS_DEPLOY_HUB=true)" = 0 ] && ok "stage with hub: passes" || fail "stage+hub rejected"
[ "$(vt TARGET=stage HAS_STAGING_ROLE=false HAS_PROD_ROLES=false HAS_DEPLOY_HUB=false)" != 0 ] && ok "stage without the staging secret: fails before AWS" || fail "stage without staging secret passed"
[ "$(vt TARGET=stage HAS_STAGING_ROLE=false HAS_PROD_ROLES=false HAS_DEPLOY_HUB=true)" != 0 ] && ok "stage with hub but no staging secret: fails (hop has no target)" || fail "stage+hub without staging passed"
[ "$(vt TARGET=prod HAS_STAGING_ROLE=false HAS_PROD_ROLES=true HAS_DEPLOY_HUB=false)" = 0 ] && ok "prod with both prod secrets, no staging secret: passes" || fail "prod rejected"
[ "$(vt TARGET=prod HAS_STAGING_ROLE=true HAS_PROD_ROLES=true HAS_DEPLOY_HUB=false)" = 0 ] && ok "prod with a staging secret too: passes (never read on prod)" || fail "prod+staging rejected"
[ "$(vt TARGET=prod HAS_STAGING_ROLE=true HAS_PROD_ROLES=false HAS_DEPLOY_HUB=false)" != 0 ] && ok "prod without the prod secrets: fails before AWS, even with staging" || fail "prod without secrets passed"
[ "$(vt TARGET=prod HAS_STAGING_ROLE=false HAS_PROD_ROLES=true HAS_DEPLOY_HUB=true)" != 0 ] && ok "prod with the staging hub secret: fails (stage hop would run)" || fail "prod+hub passed"
for t in production Prod staging "" "prod;x"; do
  [ "$(vt TARGET="$t" HAS_STAGING_ROLE=true HAS_PROD_ROLES=true HAS_DEPLOY_HUB=false)" != 0 ] && ok "target '$t' refused" || fail "target '$t' passed"
done

LATEST_SCRIPT="$(q 'step("Exigir un tag inmutable")["run"]')"
lt() { (env IMAGE="$1" bash -c "$LATEST_SCRIPT") >/dev/null 2>&1; echo $?; }
[ "$(lt "000000000000.dkr.ecr.us-east-2.amazonaws.com/korz-agents@sha256:$(printf 'a%.0s' $(seq 64))")" = 0 ] \
  && ok ":latest refusal accepts a digest URI" || fail "digest URI refused"
[ "$(lt "000000000000.dkr.ecr.us-east-2.amazonaws.com/korz-agents:latest")" != 0 ] && ok ":latest still refused" || fail ":latest accepted"

grep -q 'run: bash tests/agentcore-prod.test.sh' "$PR_CHECK" && ok "pr-check runs this test" || fail "pr-check does not run tests/agentcore-prod.test.sh"

[ "$fails" -eq 0 ] && echo "all agentcore-prod cases passed" || { echo "$fails case(s) failed"; exit 1; }
