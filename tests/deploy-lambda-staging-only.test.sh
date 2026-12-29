#!/usr/bin/env bash
# deploy-lambda.yml is staging only (git flow stage 1, korz-root change
# 2026-12-29-git-flow-develop-master, task C4). Production deploys go through deploy-prod.yml.
#
#   - the inline `deploy-prod` job is gone (it deployed `:latest` with AWS_ROLE_ARN_PROD and never
#     succeeded once); a caller that still asks for it with a non-empty `prod-branch` gets a failing
#     `refuse-prod` job that touches nothing;
#   - `prod-branch`, `create-release-tag`, `aws-region-prod` and the `AWS_ROLE_ARN_PROD` secret stay
#     DECLARED, because a caller that passes an undeclared input or secret fails to parse and every
#     caller passes some of them today (tests/fixtures/deploy-lambda-callers.json). The secret is no
#     longer required and nothing reads it;
#   - `image-digest` stays optional for today's callers (only identity-api passes it), and is
#     required when `staging-branch` is `develop`: a repo that moved to develop deploys by digest.
#
# Static YAML checks, a compatibility check against every current caller, and the digest step run
# like GitHub runs it (bash -e -o pipefail). No AWS.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/deploy-lambda.yml"
CALLERS="$HERE/fixtures/deploy-lambda-callers.json"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

q() {   # python expression over wf/call/jobs/st(job)/step(job, key) -> stdout
  python3 - "$WF" "$CALLERS" "$1" <<'PY'
import json, sys, yaml
try:
    wf = yaml.safe_load(open(sys.argv[1]))
    callers = {k: v for k, v in json.load(open(sys.argv[2])).items() if not k.startswith("_")}
    call = (wf.get(True) or wf.get("on"))["workflow_call"]
    jobs = wf["jobs"]
    st = lambda j: jobs.get(j, {}).get("steps", [])
    step = lambda j, key: next((s for s in st(j) if key in (s.get("id"), s.get("name"))), {})
    creds = lambda j: [i for i, s in enumerate(st(j)) if str(s.get("uses", "")).startswith("aws-actions/configure-aws-credentials@")]
    code = [l for l in open(sys.argv[1]).read().splitlines() if not l.lstrip().startswith("#")]
    RUNS = "${{ fromJSON(vars.KORZ_UTILITY_RUNNER_LABELS || '\"korz-cloud-utility\"') }}"
    print(eval(sys.argv[3]))
except Exception as e:
    print(f"<error {type(e).__name__}: {e}>")
PY
}
check() {   # check "<description>" "<python expr>" "<expected stdout>"
  local got; got="$(q "$2")"
  [ "$got" = "$3" ] && ok "$1" || fail "$1 (got: $got)"
}

# --- no production path ------------------------------------------------------
check "jobs: deploy-staging and refuse-prod only (no deploy-prod)" 'list(jobs)' "['deploy-staging', 'refuse-prod']"
check "nothing reads secrets.AWS_ROLE_ARN_PROD" '[l for l in code if "secrets.AWS_ROLE_ARN_PROD" in l]' "[]"
check "nothing reads LAMBDA_FUNCTION_PROD" '[l for l in code if "LAMBDA_FUNCTION_PROD" in l]' "[]"
check "nothing reads inputs.aws-region-prod or inputs.create-release-tag" \
  '[l for l in code if "inputs.aws-region-prod" in l or "inputs.create-release-tag" in l]' "[]"
check "no job asks for contents: write (the release-tag push is gone)" \
  '[j for j, v in jobs.items() if (v.get("permissions") or {}).get("contents") == "write"]' "[]"
check "refuse-prod runs only when a caller still sets prod-branch" 'jobs["refuse-prod"].get("if")' "inputs.prod-branch != ''"
check "refuse-prod has no permissions, no credentials, no checkout" \
  '(jobs["refuse-prod"].get("permissions"), [s.get("uses") for s in st("refuse-prod") if s.get("uses")])' "({}, [])"
check "refuse-prod runs on the utility runner" 'jobs["refuse-prod"].get("runs-on") == RUNS' "True"

# --- compatibility: today's callers still parse --------------------------------
check "deprecated inputs still declared (callers pass them)" \
  '[k in call["inputs"] for k in ("prod-branch", "create-release-tag", "aws-region-prod")]' "[True, True, True]"
check "deprecated inputs say DEPRECATED" \
  '[str(call["inputs"][k].get("description", "")).startswith("DEPRECATED") for k in ("prod-branch", "create-release-tag", "aws-region-prod")]' \
  "[True, True, True]"
check "AWS_ROLE_ARN_PROD still declared, no longer required, DEPRECATED" \
  '(call["secrets"]["AWS_ROLE_ARN_PROD"].get("required"), str(call["secrets"]["AWS_ROLE_ARN_PROD"].get("description", "")).startswith("DEPRECATED"))' \
  "(False, True)"
check "image-digest still optional, empty by default" \
  '(call["inputs"]["image-digest"].get("required"), call["inputs"]["image-digest"].get("default"))' "(False, '')"
check "the fixture has the seven current callers" 'sorted(callers)' \
  "['entitlement-api', 'identity-api', 'korz-query-api', 'korz-store-api', 'payments-service-api', 'rbac-api', 'web-api']"
check "every input a caller passes is declared" \
  '[(r, k) for r, c in callers.items() for k in c["with"] if k not in call["inputs"]]' "[]"
check "every required input is passed by every caller" \
  '[(r, k) for r, c in callers.items() for k, v in call["inputs"].items() if v.get("required") and k not in c["with"]]' "[]"
check "every secret a caller passes is declared" \
  '[(r, k) for r, c in callers.items() for k in c["secrets"] if k not in call["secrets"]]' "[]"
check "every required secret is passed by every caller" \
  '[(r, k) for r, c in callers.items() for k, v in call["secrets"].items() if v.get("required") and k not in c["secrets"]]' "[]"
check "no current caller trips refuse-prod (prod-branch absent or empty)" \
  '[r for r, c in callers.items() if c["with"].get("prod-branch", "") != ""]' "[]"
check "no current caller deploys staging from develop yet (so none needs the digest today)" \
  '[r for r, c in callers.items() if c["with"]["staging-branch"] == "develop"]' "[]"

# --- the digest step -----------------------------------------------------------
check "digest step exists and comes before any AWS credentials" \
  '[i for i, s in enumerate(st("deploy-staging")) if s.get("id") == "digest"][0] < min(creds("deploy-staging"))' "True"
check "digest step reads staging-branch, image-digest and ecr-repo through env" \
  'sorted(step("deploy-staging", "digest")["env"].items())' \
  "[('ECR_REPO', '\${{ inputs.ecr-repo }}'), ('IMAGE_DIGEST', '\${{ inputs.image-digest }}'), ('STAGING_BRANCH', '\${{ inputs.staging-branch }}')]"
check "no \${{ }} inside any run: script of deploy-staging's digest step" \
  '"${{" in step("deploy-staging", "digest")["run"]' "False"
check "staging-branch says develop in its description" '"develop" in call["inputs"]["staging-branch"]["description"]' "True"

SCRIPT="$(q 'step("deploy-staging", "digest")["run"]')"
REFUSE="$(q 'st("refuse-prod")[0]["run"]')"
W="$(mktemp -d)"
run_digest() { OUT="$(cd "$W" && env -i PATH="$PATH" ECR_REPO=web-api "$@" bash -e -o pipefail -c "$SCRIPT" 2>&1)"; RC=$?; }
D="sha256:$(printf 'ab%.0s' $(seq 32))"
NL=$'\n'
run_digest STAGING_BRANCH=develop IMAGE_DIGEST="$D"
[ "$RC" -eq 0 ] && ok "develop with a digest: passes" || fail "develop+digest rc=$RC: $OUT"
for b in main master; do
  run_digest STAGING_BRANCH="$b" IMAGE_DIGEST=
  [ "$RC" -eq 0 ] && grep -q '::notice::' <<<"$OUT" && ok "$b without a digest: passes as today, with a notice" || fail "$b no digest rc=$RC: $OUT"
  run_digest STAGING_BRANCH="$b" IMAGE_DIGEST="$D"
  [ "$RC" -eq 0 ] && ok "$b with a digest: passes" || fail "$b+digest rc=$RC: $OUT"
done
for bad in "STAGING_BRANCH=develop IMAGE_DIGEST=" "STAGING_BRANCH=develop" "STAGING_BRANCH=develop IMAGE_DIGEST=sha256:abc" \
           "STAGING_BRANCH=main IMAGE_DIGEST=sha256:abc" "STAGING_BRANCH=main IMAGE_DIGEST=web-api:latest" \
           "STAGING_BRANCH=develop IMAGE_DIGEST=${D}x"; do
  # shellcheck disable=SC2086
  run_digest $bad
  [ "$RC" -ne 0 ] && grep -q '::error::' <<<"$OUT" && ok "refused: $bad" || fail "accepted: $bad ($OUT)"
done
run_digest STAGING_BRANCH=develop IMAGE_DIGEST="$D$NL"
[ "$RC" -ne 0 ] && ok "refused: a valid digest followed by a newline" || fail "accepted a digest with a newline"
run_digest STAGING_BRANCH=main IMAGE_DIGEST="$D${NL}x"
[ "$RC" -ne 0 ] && ok "refused: a valid first line followed by more" || fail "accepted a two-line digest"

OUT="$(cd "$W" && env -i PATH="$PATH" PROD_BRANCH=main bash -e -o pipefail -c "$REFUSE" 2>&1)"; RC=$?
[ "$RC" -ne 0 ] && grep -q '::error::' <<<"$OUT" && grep -q 'deploy-prod.yml' <<<"$OUT" \
  && ok "refuse-prod fails and points at deploy-prod.yml" || fail "refuse-prod rc=$RC: $OUT"

[ "$fails" -eq 0 ] && echo "all deploy-lambda staging-only cases passed" || { echo "$fails case(s) failed"; exit 1; }
