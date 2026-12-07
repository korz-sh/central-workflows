#!/usr/bin/env bash
# deploy-lambda.yml (aws-multi-account S2.9): a caller that passes image-registry
# deploys a tooling image through two hops (tooling korz-deploy-stage, then the
# staging deploy role), by digest when it passes image-digest. A caller that
# passes neither keeps today's path. Runs the steps' scripts against a stub `aws`
# (fake account 000000000000). No AWS.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/deploy-lambda.yml"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

q() {   # python expression over `job` (deploy-staging) -> stdout
  python3 - "$WF" "$1" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
job = wf["jobs"]["deploy-staging"]
call = wf[True]["workflow_call"]
step = lambda key: next((s for s in job["steps"] if key in (s.get("id"), s.get("name"))), {})
print(eval(sys.argv[2]))
PY
}

[ "$(q 'call["inputs"]["image-registry"]["default"]')" = "" ] && [ "$(q 'call["inputs"]["image-digest"]["default"]')" = "" ] \
  && ok "image-registry and image-digest are optional, empty by default" || fail "new inputs missing or not empty by default"
[ "$(q 'call["secrets"]["AWS_ROLE_ARN_DEPLOY_HUB"]["required"]')" = "False" ] && ok "hub secret optional" || fail "hub secret not optional"
[ "$(q 'step("Configure AWS credentials (staging)")["with"]["role-to-assume"]')" = "\${{ inputs.image-registry != '' && secrets.AWS_ROLE_ARN_DEPLOY_HUB || secrets.AWS_ROLE_ARN_STAGING }}" ] \
  && ok "first hop: hub only with image-registry" || fail "first hop role expression"
[ "$(q 'step("hop")["if"]')" = "inputs.image-registry != ''" ] && [ "$(q 'step("hop")["with"]["role-chaining"]')" = "True" ] \
  && [ "$(q 'step("hop")["with"]["role-to-assume"]')" = '${{ secrets.AWS_ROLE_ARN_STAGING }}' ] \
  && ok "second hop chains into the staging role, only with image-registry" || fail "second hop"

W="$(mktemp -d)"; mkdir -p "$W/bin"
cat > "$W/bin/aws" <<'SH'
#!/usr/bin/env bash
[ "$*" = "sts get-caller-identity --query Account --output text" ] && { echo 000000000000; exit 0; }
printf '%s\n' "$*" >> "$STUB/calls"
SH
chmod +x "$W/bin/aws"
run() {   # $1 step key, rest env -> runs the step's script in $W
  local key="$1"; shift
  : > "$W/out"; : > "$W/calls"
  (cd "$W" && env PATH="$W/bin:$PATH" STUB="$W" AWS_REGION=us-east-2 GITHUB_OUTPUT="$W/out" "$@" bash -c "$(q "step(\"$key\")[\"run\"]")")
}

run login-ecr IMAGE_REGISTRY=
[ "$(cat "$W/out")" = "registry=000000000000.dkr.ecr.us-east-2.amazonaws.com" ] && ok "no image-registry: caller account registry" || fail "default registry: $(cat "$W/out")"
run login-ecr IMAGE_REGISTRY=111111111111.dkr.ecr.us-east-2.amazonaws.com
[ "$(cat "$W/out")" = "registry=111111111111.dkr.ecr.us-east-2.amazonaws.com" ] && ok "image-registry wins" || fail "image-registry ignored: $(cat "$W/out")"

run "Update Lambda function (staging)" LAMBDA_FUNCTION=fn REGISTRY=r.example ECR_REPO=web-api IMAGE_DIGEST= REGION=us-east-2 >/dev/null
grep -q -- '--image-uri r.example/web-api:latest' "$W/calls" && ok "no digest: :latest as today" || fail "default image uri: $(cat "$W/calls")"
run "Update Lambda function (staging)" LAMBDA_FUNCTION=fn REGISTRY=r.example ECR_REPO=web-api IMAGE_DIGEST=sha256:abc REGION=us-east-2 >/dev/null
grep -q -- '--image-uri r.example/web-api@sha256:abc' "$W/calls" && ok "digest replaces :latest" || fail "digest ignored: $(cat "$W/calls")"

[ "$fails" -eq 0 ] && echo "all deploy-hub cases passed" || { echo "$fails case(s) failed"; exit 1; }
