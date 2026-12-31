#!/usr/bin/env bash
# deploy-prod.yml (prod-provisioning 2.2-2.4, design 15): the one prod release workflow.
# guard (dispatch from a release-* tag, digest pinned, no AWS) -> promote (tag the digest in the
# tooling ECR) -> migrate (db-migrate.yml env prod, two hops) -> deploy (digest to each function,
# health without the AccessDenied escape) -> record. Static YAML assertions plus each step's
# script run against a stub `aws` (fake account 000000000000). No AWS.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/deploy-prod.yml"
PR_CHECK="$HERE/../.github/workflows/pr-check.yml"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

q() {   # python expression over wf/call/jobs, step(job, key), creds(job) -> stdout
  python3 - "$WF" "$1" <<'PY'
import sys, yaml
try:
    wf = yaml.safe_load(open(sys.argv[1]))
    call = wf[True]["workflow_call"]
    jobs = wf["jobs"]
    step = lambda j, key: next((s for s in jobs[j].get("steps", []) if key in (s.get("id"), s.get("name"))), {})
    creds = lambda j: [s for s in jobs[j].get("steps", []) if str(s.get("uses", "")).startswith("aws-actions/configure-aws-credentials@")]
    RUNS = "${{ fromJSON(vars.KORZ_UTILITY_RUNNER_LABELS || '\"korz-cloud-utility\"') }}"
    print(eval(sys.argv[2]))
except Exception as e:
    print(f"<error {type(e).__name__}: {e}>")
PY
}
check() {   # check "<description>" "<python expr>" "<expected stdout>"
  local got; got="$(q "$2")"
  [ "$got" = "$3" ] && ok "$1" || fail "$1 (got: $got)"
}

[ -f "$WF" ] || { echo "FAIL  .github/workflows/deploy-prod.yml does not exist"; exit 1; }

# ── interface ────────────────────────────────────────────────────────────
check "inputs are the settled set" 'sorted(call["inputs"])' \
  "['aws-region', 'ecr-repo', 'health-path', 'image-digest', 'lambda-functions', 'migrate-service', 'promote-only']"
check "ecr-repo and image-digest required" '[call["inputs"][k].get("required") for k in ("ecr-repo", "image-digest")]' "[True, True]"
check "optional input defaults" \
  '[call["inputs"][k].get("default") for k in ("lambda-functions", "migrate-service", "health-path", "promote-only", "aws-region")]' \
  "['', '', '/health', False, 'us-east-2']"
check "promote-only is a boolean" 'call["inputs"]["promote-only"]["type"]' "boolean"
check "secrets: release role and prod deploy role, both required" \
  'sorted((k, v.get("required")) for k, v in call["secrets"].items())' \
  "[('KORZ_PROD_DEPLOY_ROLE_ARN', True), ('KORZ_RELEASE_ROLE_ARN', True)]"
grep -nE 'AWS_ROLE_ARN_(STAGING|PROD)' "$WF" >/dev/null \
  && fail "names AWS_ROLE_ARN_STAGING/AWS_ROLE_ARN_PROD" || ok "never names AWS_ROLE_ARN_STAGING/AWS_ROLE_ARN_PROD"
check "output image-uri is the promote job's tooling digest URI" 'call["outputs"]["image-uri"]["value"]' '${{ jobs.promote.outputs.image-uri }}'
check "jobs" 'list(jobs)' "['guard', 'promote', 'migrate', 'deploy', 'record']"
check "release-role step jobs run on ubuntu-24.04, the others on the utility runner (t_d2b986c8)" \
  '[(k, v.get("runs-on")) for k, v in jobs.items() if "steps" in v] == [("guard", RUNS), ("promote", "ubuntu-24.04"), ("deploy", "ubuntu-24.04"), ("record", RUNS)]' "True"
check "AWS jobs get id-token: write and contents: read" \
  '[jobs[j].get("permissions") for j in ("promote", "migrate", "deploy")]' \
  "[{'id-token': 'write', 'contents': 'read'}, {'id-token': 'write', 'contents': 'read'}, {'id-token': 'write', 'contents': 'read'}]"
check "no step if: references secrets." \
  '[s.get("name") for j in jobs.values() for s in j.get("steps", []) if "secrets." in str(s.get("if", ""))]' "[]"

# ── guard ────────────────────────────────────────────────────────────────
check "guard makes no AWS call (no credentials, no aws cli)" \
  'creds("guard") == [] and not any("aws " in (s.get("run") or "") for s in jobs["guard"]["steps"])' "True"
check "guard has no id-token" '"id-token" in (jobs["guard"].get("permissions") or {})' "False"

W="$(mktemp -d)"; mkdir -p "$W/bin"
cat > "$W/bin/aws" <<'SH'
#!/usr/bin/env bash
# Stub aws. State in $STUB: calls, mode files. Answers like the real CLI with --output text.
printf '%s\n' "$*" >> "$STUB/calls"
arg() { local want="$1"; shift; while [ $# -gt 0 ]; do [ "$1" = "$want" ] && { echo "$2"; return; }; shift; done; }
case "$1 $2" in
  "sts get-caller-identity") echo 000000000000 ;;
  "ecr describe-images")
    ids="$(arg --image-ids "$@")"
    case "$ids" in
      imageDigest=*)
        [ -f "$STUB/present" ] || { echo "An error occurred (ImageNotFoundException) when calling the DescribeImages operation" >&2; exit 254; }
        echo "${ids#imageDigest=}" ;;
      imageTag=*)
        [ -f "$STUB/tagged" ] || { echo "An error occurred (ImageNotFoundException) when calling the DescribeImages operation" >&2; exit 254; }
        cat "$STUB/tagged" ;;
    esac ;;
  "ecr batch-get-image")
    case "$*" in
      *imageManifestMediaType*) echo "application/vnd.oci.image.index.v1+json" ;;
      *) echo '{"schemaVersion":2,"manifests":[]}' ;;
    esac ;;
  "ecr put-image")
    arg --image-digest "$@" > "$STUB/tagged"; cat "$STUB/tagged" ;;
  "lambda get-function") echo "123456789012.dkr.ecr.us-east-2.amazonaws.com/web-api@sha256:old$(arg --function-name "$@")" ;;
  "lambda update-function-code") echo InProgress ;;
  "lambda wait") : ;;
  "lambda invoke")
    out="${@: -1}"
    case "$(cat "$STUB/invoke" 2>/dev/null)" in
      denied) echo "An error occurred (AccessDeniedException) when calling the Invoke operation: not authorized to perform: lambda:InvokeFunction" >&2; exit 254 ;;
      funcerr) echo '{"errorMessage":"Unable to import module"}' > "$out"; echo '{"StatusCode":200,"FunctionError":"Unhandled"}' ;;
      503) echo '{"statusCode":503,"body":"db down"}' > "$out"; echo '{"StatusCode":200}' ;;
      *) echo '{"statusCode":200,"body":"ok"}' > "$out"; echo '{"StatusCode":200}' ;;
    esac ;;
  *) echo "unexpected aws call: $*" >&2; exit 9 ;;
esac
SH
printf '#!/usr/bin/env bash\nexit 0\n' > "$W/bin/sleep"
chmod +x "$W/bin/aws" "$W/bin/sleep"

# runs <job> <step key> [VAR=value ...]: runs that step's script in a fresh $W/s; sets RC, OUT (stdout+stderr).
runs() {
  local job="$1" key="$2"; shift 2
  local script; script="$(q "step(\"$job\", \"$key\")[\"run\"]")"
  rm -rf "$W/s"; mkdir -p "$W/s/tmp"; : > "$W/s/calls"; : > "$W/s/out"; : > "$W/s/summary"
  for f in present tagged invoke; do [ -n "${PRE[$f]:-}" ] && printf '%s' "${PRE[$f]}" > "$W/s/$f"; done
  OUT="$(cd "$W/s" && env PATH="$W/bin:$PATH" STUB="$W/s" RUNNER_TEMP="$W/s/tmp" AWS_REGION=us-east-2 \
    GITHUB_OUTPUT="$W/s/out" GITHUB_STEP_SUMMARY="$W/s/summary" "$@" timeout 30 bash -c "$script" 2>&1)"
  RC=$?
}
declare -A PRE=()
D="sha256:$(printf 'a%.0s' $(seq 64))"

GOOD=(EVENT_NAME=workflow_dispatch REF_TYPE=tag REF_NAME=release-2026-12-15 IMAGE_DIGEST="$D")
runs guard check "${GOOD[@]}"
[ "$RC" -eq 0 ] && ok "guard: dispatch from release-* tag with a pinned digest passes" || fail "guard good case rc=$RC: $OUT"
for bad in "REF_TYPE=branch REF_NAME=release-2026-12-15" "REF_NAME=main" "REF_NAME=v1.2.3" "REF_NAME=release-x;id" "EVENT_NAME=push" \
           "EVENT_NAME=workflow_call" "IMAGE_DIGEST=sha256:abc" "IMAGE_DIGEST=web-api:latest" \
           "IMAGE_DIGEST=sha256:$(printf 'A%.0s' $(seq 64))" "IMAGE_DIGEST=" "IMAGE_DIGEST=${D}x"; do
  # shellcheck disable=SC2086
  runs guard check "${GOOD[@]}" $bad
  [ "$RC" -ne 0 ] && ok "guard refuses: $bad" || fail "guard passed: $bad"
done

# ── promote ──────────────────────────────────────────────────────────────
check "promote needs guard" 'jobs["promote"]["needs"] in ("guard", ["guard"])' "True"
check "promote assumes the tooling release role only" \
  '[s["with"]["role-to-assume"] for s in creds("promote")]' "['\${{ secrets.KORZ_RELEASE_ROLE_ARN }}']"
check "promote outputs image-uri/registry/digest from step tag" \
  'jobs["promote"]["outputs"]' \
  "{'image-uri': '\${{ steps.tag.outputs.image-uri }}', 'registry': '\${{ steps.tag.outputs.registry }}', 'digest': '\${{ steps.tag.outputs.digest }}'}"
check "promote does not mask the account id (would drop the registry output)" \
  'creds("promote")[0]["with"].get("mask-aws-account-id")' "False"
grep -qi skopeo "$WF" && fail "mentions skopeo (no copy in A2)" || ok "no skopeo copy"

P=(ECR_REPO=web-api DIGEST="$D" RELEASE_TAG=release-2026-12-15 REGION=us-east-2)
PRE=([present]=1)
runs promote tag "${P[@]}"
if [ "$RC" -eq 0 ] && grep -qE -- "^ecr put-image .*--image-tag release-2026-12-15" "$W/s/calls" \
   && grep -qE -- "^ecr put-image .*--image-digest $D" "$W/s/calls"; then
  ok "digest present: put-image tags the same digest with the release tag"
else fail "present case rc=$RC calls=$(cat "$W/s/calls") out=$OUT"; fi
grep -q "^image-uri=000000000000.dkr.ecr.us-east-2.amazonaws.com/web-api@$D$" "$W/s/out" \
  && grep -q "^registry=000000000000.dkr.ecr.us-east-2.amazonaws.com$" "$W/s/out" && grep -q "^digest=$D$" "$W/s/out" \
  && ok "outputs: tooling registry, digest, digest URI" || fail "outputs: $(cat "$W/s/out")"
grep -qE '000000000000|dkr\.ecr' <<<"$OUT" && fail "promote log prints the account id/registry: $OUT" || ok "promote log has no account id or registry host"
grep -qE '000000000000|dkr\.ecr' "$W/s/summary" && fail "promote summary prints the registry" || ok "promote summary has no account id or registry host"
[ "$(grep -c '^ecr describe-images .*imageTag=release-2026-12-15' "$W/s/calls")" -ge 1 ] \
  && ok "the release tag is confirmed after put-image" || fail "tag not confirmed: $(cat "$W/s/calls")"
grep -q -- '--accepted-media-types' "$W/s/calls" && grep -q 'application/vnd.oci.image.index.v1+json' "$W/s/calls" \
  && ok "batch-get-image accepts index manifests (multi-arch/attested images)" || fail "batch-get-image media types: $(grep batch-get "$W/s/calls")"

PRE=()
runs promote tag "${P[@]}"
if [ "$RC" -ne 0 ] && ! grep -qE '^(ecr put-image|lambda)' "$W/s/calls" && [ ! -s "$W/s/out" ]; then
  ok "digest absent from tooling: fails before tagging, no outputs"
else fail "absent case rc=$RC calls=$(cat "$W/s/calls") out=$OUT"; fi

PRE=([present]=1 [tagged]="$D")
runs promote tag "${P[@]}"
[ "$RC" -eq 0 ] && ! grep -q '^ecr put-image' "$W/s/calls" \
  && ok "re-dispatch: tag already on this digest, no put-image" || fail "re-run case rc=$RC calls=$(cat "$W/s/calls") out=$OUT"
PRE=([present]=1 [tagged]="sha256:$(printf 'b%.0s' $(seq 64))")
runs promote tag "${P[@]}"
[ "$RC" -ne 0 ] && ! grep -q '^ecr put-image' "$W/s/calls" \
  && ok "release tag already on another digest: fails, no retag" || fail "moved-tag case rc=$RC calls=$(cat "$W/s/calls")"

# ── migrate ──────────────────────────────────────────────────────────────
check "migrate calls db-migrate.yml from this repo and commit" 'jobs["migrate"]["uses"]' "./.github/workflows/db-migrate.yml"
check "migrate if: not promote-only and a service" 'jobs["migrate"]["if"]' "\${{ !inputs.promote-only && inputs.migrate-service != '' }}"
check "migrate needs promote" '"promote" in jobs["migrate"]["needs"]' "True"
check "migrate with: env prod, the tag commit, the service, no command" \
  'jobs["migrate"]["with"]' \
  "{'env': 'prod', 'ref': '\${{ github.sha }}', 'service': '\${{ inputs.migrate-service }}', 'migrate-command': '', 'aws-region': '\${{ inputs.aws-region }}'}"
check "migrate secrets: prod deploy role, release role as hub" 'jobs["migrate"]["secrets"]' \
  "{'AWS_ROLE_ARN': '\${{ secrets.KORZ_PROD_DEPLOY_ROLE_ARN }}', 'AWS_ROLE_ARN_HUB': '\${{ secrets.KORZ_RELEASE_ROLE_ARN }}'}"

# ── deploy ───────────────────────────────────────────────────────────────
check "deploy needs promote and migrate" 'sorted(jobs["deploy"]["needs"])' "['migrate', 'promote']"
check "deploy if: not promote-only, promote ok, migrate ok or skipped" 'jobs["deploy"]["if"]' \
  "\${{ !cancelled() && !inputs.promote-only && needs.promote.result == 'success' && (needs.migrate.result == 'success' || needs.migrate.result == 'skipped') }}"
check "deploy creds: release role, then hop into the prod deploy role" \
  '[(s.get("name"), s["with"]["role-to-assume"], s["with"].get("role-chaining"), s.get("if")) for s in creds("deploy")]' \
  "[('Configure AWS credentials (tooling release role)', '\${{ secrets.KORZ_RELEASE_ROLE_ARN }}', None, None), ('hop', '\${{ secrets.KORZ_PROD_DEPLOY_ROLE_ARN }}', True, None)]"
check "deploy outputs the previous digests" 'jobs["deploy"]["outputs"]["previous"]' '${{ steps.previous.outputs.previous }}'

DP=(FUNCTIONS="fn-a fn-b" REGION=us-east-2)
runs deploy previous "${DP[@]}"
[ "$RC" -eq 0 ] && grep -qx "previous=fn-a=sha256:oldfn-a fn-b=sha256:oldfn-b" "$W/s/out" \
  && ok "previous: digest per function, no registry" || fail "previous rc=$RC out=$(cat "$W/s/out") log=$OUT"
grep -qE '123456789012|dkr\.ecr' <<<"$OUT" && fail "previous step prints the image URI" || ok "previous step prints no account id"
runs deploy previous FUNCTIONS="" REGION=us-east-2
[ "$RC" -ne 0 ] && ok "no lambda-functions (and not promote-only): fails" || fail "empty lambda-functions passed"

DE=(FUNCTIONS="fn-a fn-b" REGISTRY=000000000000.dkr.ecr.us-east-2.amazonaws.com ECR_REPO=web-api DIGEST="$D" REGION=us-east-2 HEALTH_PATH=/health)
PRE=()
runs deploy update "${DE[@]}"
if [ "$RC" -eq 0 ] && [ "$(grep -c -- "^lambda update-function-code --function-name fn-[ab] --image-uri 000000000000.dkr.ecr.us-east-2.amazonaws.com/web-api@$D " "$W/s/calls")" = 2 ]; then
  ok "each function updated to <tooling registry>/<repo>@<digest>"
else fail "update rc=$RC calls=$(cat "$W/s/calls") out=$OUT"; fi
[ "$(grep -c '^lambda wait function-updated --function-name fn-' "$W/s/calls")" = 2 ] && [ "$(grep -c '^lambda invoke --function-name fn-' "$W/s/calls")" = 2 ] \
  && ok "each function waited and health-invoked" || fail "wait/invoke: $(cat "$W/s/calls")"
grep -q '"rawPath":"/health"' <<<"$(grep '^lambda invoke' "$W/s/calls" | sed -n 1p | grep -o -- '--payload [^ ]*' | cut -d' ' -f2 | base64 -d 2>/dev/null)" \
  && ok "health invoke uses health-path" || fail "health payload path"
PRE=([invoke]=denied); runs deploy update "${DE[@]}"
[ "$RC" -ne 0 ] && ! grep -q '::warning::' <<<"$OUT" && ok "AccessDenied on the health invoke fails (no warning escape)" || fail "AccessDenied rc=$RC out=$OUT"
PRE=([invoke]=funcerr); runs deploy update "${DE[@]}"
[ "$RC" -ne 0 ] && ok "FunctionError fails" || fail "FunctionError passed"
PRE=([invoke]=503); runs deploy update "${DE[@]}"
[ "$RC" -ne 0 ] && ok "a non-2xx health fails" || fail "503 passed"
grep -nE 'AccessDenied.*exit 0|::warning::' "$WF" >/dev/null && fail "workflow has a warning escape" || ok "no warning escape anywhere in the workflow"

# ── record ───────────────────────────────────────────────────────────────
check "record if: always and not promote-only" 'jobs["record"]["if"]' '${{ always() && !inputs.promote-only }}'
check "record needs all jobs" 'sorted(jobs["record"]["needs"])' "['deploy', 'guard', 'migrate', 'promote']"
check "record makes no AWS call" 'creds("record") == [] and "id-token" not in (jobs["record"].get("permissions") or {})' "True"
check "record never reads the registry or image URI" \
  '"outputs.registry" in str(jobs["record"]) or "outputs.image-uri" in str(jobs["record"])' "False"
runs record record RELEASE_TAG=release-2026-12-15 COMMIT=0123456789abcdef REPO=korz-sh/web-api DIGEST="$D" \
  PREVIOUS="fn-a=sha256:old1 fn-b=sha256:old2" ACTOR=alice TRIGGERING_ACTOR=bob FUNCTIONS="fn-a fn-b" \
  MIGRATE_SERVICE=web DEPLOY_RESULT=success MIGRATE_RESULT=success PROMOTE_RESULT=success GUARD_RESULT=success
S="$(cat "$W/s/summary")"
miss=""
for want in release-2026-12-15 0123456789abcdef korz-sh/web-api "$D" "fn-a" "sha256:old1" "sha256:old2" alice bob "GitHub Free" convention; do
  grep -qF -- "$want" <<<"$S" || miss="$miss $want"
done
[ "$RC" -eq 0 ] && [ -z "$miss" ] && ok "record: tag, commit, repo, digest, previous digests, dispatcher, Free-plan note" || fail "record rc=$RC missing:$miss summary=$S out=$OUT"
grep -qE '[0-9]{12}|dkr\.ecr' <<<"$S" && fail "record prints an account id/registry" || ok "record has no account id or registry host"

grep -q 'run: bash tests/deploy-prod.test.sh' "$PR_CHECK" && ok "pr-check runs this test" || fail "pr-check does not run tests/deploy-prod.test.sh"

rm -rf "$W"
[ "$fails" -eq 0 ] && echo "all deploy-prod cases passed" || { echo "$fails case(s) failed"; exit 1; }
