#!/usr/bin/env bash
# staging-receipt.yml + scripts/staging-receipt.sh (git flow stage 1, korz-root change
# 2026-12-29-git-flow-develop-master, task C2, design 5.2): after a green staging deploy the
# caller writes an artifact `staging-receipt` that says which commit and tree staging runs and
# which digest each image has. The production proof (C3, stage 2) reads it later.
#
# What may be trusted: the receipt asserts facts, so as few of them as possible come from the
# caller. repo, run id, attempt, workflow name and workflow file come from the github context,
# and so do event, trigger_run_id and trigger_workflow_path (the Build run stage 2 re-reads
# from the API); the tree is computed from git; the commit must be bound to the triggering
# event and be on the staging branch. Only `images` is caller data, and it is validated
# strictly: one JSON document, unique names in ECR syntax. A refusal or a failed write leaves
# no receipt.json.
#
# Static YAML checks plus the script run against throwaway git repos. No AWS, no network.
# Usage: staging-receipt.test.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/.."
WF="$ROOT/.github/workflows/staging-receipt.yml"
SCRIPT="$ROOT/scripts/staging-receipt.sh"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

[ -f "$WF" ] || { echo "FAIL  .github/workflows/staging-receipt.yml does not exist"; exit 1; }
[ -f "$SCRIPT" ] || { echo "FAIL  scripts/staging-receipt.sh does not exist"; exit 1; }

q() {   # python expression over wf/call/job/step(key) -> stdout
  python3 - "$WF" "$1" <<'PY'
import sys, yaml
try:
    wf = yaml.safe_load(open(sys.argv[1]))
    call = (wf.get(True) or wf.get("on"))["workflow_call"]
    jobs = wf["jobs"]
    job = jobs.get("receipt", {})
    steps = job.get("steps", [])
    step = lambda key: next((s for s in steps if key in (s.get("id"), s.get("name"))), {})
    uses = lambda prefix: [s for s in steps if str(s.get("uses", "")).startswith(prefix)]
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

# --- interface ---------------------------------------------------------------
check "inputs are commit, staging-branch, images, retention-days" 'sorted(call["inputs"])' \
  "['commit', 'images', 'retention-days', 'staging-branch']"
check "commit, staging-branch and images are required strings" \
  '[(call["inputs"][k].get("required"), call["inputs"][k]["type"]) for k in ("commit", "staging-branch", "images")]' \
  "[(True, 'string'), (True, 'string'), (True, 'string')]"
check "retention-days is a number, 90 by default" \
  '(call["inputs"]["retention-days"]["type"], call["inputs"]["retention-days"].get("default"))' "('number', 90)"
check "no secrets: the receipt needs no credential" 'call.get("secrets")' "None"
check "output tree from the receipt job" 'call["outputs"]["tree"]["value"]' '${{ jobs.receipt.outputs.tree }}'
check "one job, receipt" 'list(jobs)' "['receipt']"
check "runs on the utility runner" 'job.get("runs-on") == RUNS' "True"
check "permissions: contents read only (no id-token, no write)" 'job.get("permissions")' "{'contents': 'read'}"
check "no AWS credentials step" 'uses("aws-actions/")' "[]"
check "no step runs the aws cli" 'any("aws " in (s.get("run") or "") for s in steps)' "False"

# --- checkouts ---------------------------------------------------------------
check "caller checkout: the staging branch, full history, no credentials kept, in caller/" \
  'next((s["with"] for s in uses("actions/checkout@") if "repository" not in s["with"]), None)' \
  "{'ref': 'refs/heads/\${{ inputs.staging-branch }}', 'fetch-depth': 0, 'persist-credentials': False, 'path': 'caller'}"
check "script checkout: this repo at the exact sha of this workflow file" \
  'next((s["with"] for s in uses("actions/checkout@") if "repository" in s["with"]), None)' \
  "{'repository': 'korz-sh/central-workflows', 'ref': '\${{ github.job_workflow_sha }}', 'path': '.central-workflows', 'persist-credentials': False}"

# --- the step that writes it ---------------------------------------------------
check "write step runs the script from the pinned checkout, inside the caller checkout" \
  '(step("write").get("working-directory"), step("write").get("run").strip())' \
  "('caller', 'bash ../.central-workflows/scripts/staging-receipt.sh')"
check "write step env: context facts from github.*, only commit/branch/images from inputs" \
  'sorted(step("write")["env"].items())' \
  "[('COMMIT', '\${{ inputs.commit }}'), ('EVENT_NAME', '\${{ github.event_name }}'), ('EVENT_REF', '\${{ github.ref }}'), ('EVENT_SHA', '\${{ github.sha }}'), ('IMAGES', '\${{ inputs.images }}'), ('OUT_DIR', '\${{ github.workspace }}/staging-receipt'), ('REPO', '\${{ github.repository }}'), ('RUN_ATTEMPT', '\${{ github.run_attempt }}'), ('RUN_ID', '\${{ github.run_id }}'), ('STAGING_BRANCH', '\${{ inputs.staging-branch }}'), ('STAGING_WORKFLOW', '\${{ github.workflow }}'), ('WORKFLOW_REF', '\${{ github.workflow_ref }}'), ('WR_CONCLUSION', '\${{ github.event.workflow_run.conclusion }}'), ('WR_EVENT', '\${{ github.event.workflow_run.event }}'), ('WR_HEAD_BRANCH', '\${{ github.event.workflow_run.head_branch }}'), ('WR_HEAD_REPO', '\${{ github.event.workflow_run.head_repository.full_name }}'), ('WR_HEAD_SHA', '\${{ github.event.workflow_run.head_sha }}'), ('WR_PATH', '\${{ github.event.workflow_run.path }}'), ('WR_RUN_ID', '\${{ github.event.workflow_run.id }}')]"
check "no \${{ }} inside any run: script (everything goes through env)" \
  '[s.get("name") for s in steps if "${{" in (s.get("run") or "")]' "[]"
check "upload: artifact staging-receipt, the file only, fail if missing, re-run replaces it" \
  'next((s["with"] for s in uses("actions/upload-artifact@")), None)' \
  "{'name': 'staging-receipt', 'path': 'staging-receipt/receipt.json', 'if-no-files-found': 'error', 'overwrite': True, 'retention-days': '\${{ inputs.retention-days }}'}"
check "upload comes after the write step" \
  '[i for i, s in enumerate(steps) if s.get("id") == "write"][0] < [i for i, s in enumerate(steps) if str(s.get("uses", "")).startswith("actions/upload-artifact@")][0]' "True"

# --- behaviour of the script -----------------------------------------------------
W="$(mktemp -d)"
G=(git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=develop -c commit.gpgsign=false)
mkrepo() {   # $1 dir: develop with 3 commits, a feature branch with 1 more; origin/develop ref, and
            # origin refs git allows but the script must not (so only its own name check stops them)
  local d="$1"
  mkdir -p "$d"; (cd "$d" && "${G[@]}" init -q . \
    && for i in 1 2 3; do echo "$i" > f; "${G[@]}" add f; "${G[@]}" commit -qm "zq-msg-$i"; done \
    && "${G[@]}" update-ref refs/remotes/origin/develop HEAD \
    && "${G[@]}" update-ref "refs/remotes/origin/develop;id" HEAD && "${G[@]}" update-ref refs/remotes/origin/-x HEAD \
    && "${G[@]}" switch -qc feature && echo x > g && "${G[@]}" add g && "${G[@]}" commit -qm zq-msg-feat \
    && "${G[@]}" switch -q develop)
}
mkrepo "$W/repo"
TIP="$(git -C "$W/repo" rev-parse develop)"
OLD="$(git -C "$W/repo" rev-parse develop~2)"
FEAT="$(git -C "$W/repo" rev-parse feature)"
TIP_TREE="$(git -C "$W/repo" rev-parse "develop^{tree}")"
OLD_TREE="$(git -C "$W/repo" rev-parse "develop~2^{tree}")"
D1="sha256:$(printf 'a%.0s' $(seq 64))"
D2="sha256:$(printf '0123456789abcdef%.0s' 1 2 3 4)"

# run_script VAR=value ...: runs the script like GitHub does (bash -e -o pipefail), in the repo.
run_script() {
  rm -rf "$W/out" "$W/gh"; mkdir -p "$W/gh"; : > "$W/gh/output"; : > "$W/gh/summary"
  OUT="$(cd "$W/repo" && env -i PATH="$PATH" HOME="$W" \
    GITHUB_OUTPUT="$W/gh/output" GITHUB_STEP_SUMMARY="$W/gh/summary" OUT_DIR="$W/out" \
    REPO=korz-sh/payments-service-api STAGING_BRANCH=develop COMMIT="$TIP" \
    STAGING_WORKFLOW="Deploy to Lambda" \
    WORKFLOW_REF="korz-sh/payments-service-api/.github/workflows/deploy.yml@refs/heads/develop" \
    RUN_ID=123456789 RUN_ATTEMPT=1 IMAGES="{\"payments-service\":\"$D1\"}" \
    EVENT_NAME=workflow_run EVENT_REF=refs/heads/develop EVENT_SHA="$TIP" \
    WR_HEAD_SHA="$TIP" WR_HEAD_BRANCH=develop WR_EVENT=push \
    WR_HEAD_REPO=korz-sh/payments-service-api WR_CONCLUSION=success \
    WR_RUN_ID=987654321 WR_PATH=.github/workflows/build.yml \
    "$@" timeout 30 bash -e -o pipefail "$SCRIPT" 2>&1)"
  RC=$?
}
receipt() { jq -c "$1" "$W/out/receipt.json" 2>/dev/null; }

run_script
if [ "$RC" -eq 0 ] && [ -f "$W/out/receipt.json" ]; then ok "workflow_run from a push to develop: receipt written"
else fail "good case rc=$RC: $OUT"; fi
[ "$(receipt 'keys')" = '["commit","created_at","event","images","repo","run_attempt","run_id","schema","staging_branch","staging_workflow","tree","trigger_run_id","trigger_workflow_path","workflow_ref"]' ] \
  && ok "receipt fields are the design 5.2 contract plus workflow_ref, event provenance and created_at" || fail "receipt keys: $(receipt 'keys')"
[ "$(receipt '[.event, .trigger_run_id, .trigger_workflow_path]')" = '["workflow_run",987654321,".github/workflows/build.yml"]' ] \
  && ok "receipt provenance on workflow_run: event, numeric Build run id, Build workflow path" \
  || fail "provenance: $(receipt '[.event, .trigger_run_id, .trigger_workflow_path]')"
ls -A "$W/out" | grep -qvx receipt.json && fail "temp file left next to the receipt: $(ls -A "$W/out")" \
  || ok "only receipt.json in the output dir (the temp file was moved)"
[ "$(receipt '[.schema, .repo, .staging_branch, .commit, .tree, .staging_workflow, .run_id, .run_attempt]')" \
  = "[1,\"korz-sh/payments-service-api\",\"develop\",\"$TIP\",\"$TIP_TREE\",\"Deploy to Lambda\",123456789,1]" ] \
  && ok "receipt values: schema 1, repo, branch, commit, git tree, workflow, numeric run id/attempt" \
  || fail "receipt values: $(receipt '[.schema, .repo, .staging_branch, .commit, .tree, .staging_workflow, .run_id, .run_attempt]')"
[ "$(receipt '.images')" = "{\"payments-service\":\"$D1\"}" ] && ok "receipt images map as given" || fail "images: $(receipt '.images')"
[ "$(receipt '.workflow_ref')" = '"korz-sh/payments-service-api/.github/workflows/deploy.yml@refs/heads/develop"' ] \
  && ok "receipt workflow_ref" || fail "workflow_ref: $(receipt '.workflow_ref')"
receipt '.created_at' | grep -qE '^"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"$' \
  && ok "created_at is UTC ISO-8601" || fail "created_at: $(receipt '.created_at')"
grep -qx "tree=$TIP_TREE" "$W/gh/output" && ok "step output tree" || fail "step output: $(cat "$W/gh/output")"
grep -q "$TIP_TREE" "$W/gh/summary" && grep -q "payments-service" "$W/gh/summary" && grep -q "$D1" "$W/gh/summary" \
  && ok "step summary names tree, image and digest" || fail "summary: $(cat "$W/gh/summary")"

run_script IMAGES="{\"mcp-aws\":\"$D1\",\"mcp-github\":\"$D2\",\"korz-agents/coordinator\":\"$D2\"}"
[ "$RC" -eq 0 ] && [ "$(receipt '.images | length')" = 3 ] && ok "multi-image map (mcp-servers, korz-agents)" || fail "multi-image rc=$RC: $OUT"

run_script COMMIT="$OLD" WR_HEAD_SHA="$OLD"
[ "$RC" -eq 0 ] && [ "$(receipt '.tree')" = "\"$OLD_TREE\"" ] \
  && ok "an older develop commit (later merges landed meanwhile) gets its own tree" || fail "older commit rc=$RC: $OUT"

NOWR=(WR_HEAD_SHA= WR_HEAD_BRANCH= WR_EVENT= WR_HEAD_REPO= WR_CONCLUSION= WR_RUN_ID= WR_PATH=)
run_script EVENT_NAME=push "${NOWR[@]}"
[ "$RC" -eq 0 ] && ok "inline staging (push to develop, commit = github.sha)" || fail "push good rc=$RC: $OUT"
[ "$(receipt '[.event, .trigger_run_id, .trigger_workflow_path]')" = '["push",null,null]' ] \
  && ok "receipt provenance on push: event push, no triggering run" || fail "push provenance: $(receipt '[.event, .trigger_run_id, .trigger_workflow_path]')"
run_script EVENT_NAME=workflow_dispatch COMMIT="$OLD" "${NOWR[@]}"
[ "$RC" -eq 0 ] && ok "dispatch on develop for an older develop commit" || fail "dispatch good rc=$RC: $OUT"
[ "$(receipt '[.event, .trigger_run_id, .trigger_workflow_path]')" = '["workflow_dispatch",null,null]' ] \
  && ok "receipt provenance on dispatch: event workflow_dispatch, no triggering run" || fail "dispatch provenance: $(receipt '[.event, .trigger_run_id, .trigger_workflow_path]')"
L128="$(printf 'a%.0s' $(seq 128))"
run_script IMAGES="{\"$L128\":\"$D1\",\"a.b_c-d/e-f\":\"$D2\",\"x\":\"$D2\"}"
[ "$RC" -eq 0 ] && [ "$(receipt '.images | length')" = 3 ] \
  && ok "image names: 128 chars, single . _ - separators, one-char name" || fail "names good rc=$RC: $OUT"
run_script WR_EVENT=workflow_dispatch
[ "$RC" -eq 0 ] && ok "workflow_run from a dispatched Build" || fail "wr dispatch rc=$RC: $OUT"

# refuse <description> VAR=value ...: must fail, write no receipt, and say why on stderr/stdout.
refuse() {
  local what="$1"; shift
  run_script "$@"
  if [ "$RC" -ne 0 ] && [ ! -e "$W/out/receipt.json" ] && grep -q '::error::' <<<"$OUT"; then ok "refuses: $what"
  else fail "accepted: $what (rc=$RC, receipt $( [ -e "$W/out/receipt.json" ] && echo written || echo absent)): $OUT"; fi
}
NL=$'\n'
# refuse_for <description> <message substring> VAR=value ...: refused, and for that reason.
refuse_for() {
  local what="$1" why="$2"; shift 2
  refuse "$what" "$@"
  grep -qF -- "$why" <<<"$OUT" || fail "refused for another reason: $what (want: $why): $OUT"
}
refuse_for "a pull_request event" "does not deploy staging" EVENT_NAME=pull_request "${NOWR[@]}"
refuse_for "a pull_request_target event" "does not deploy staging" EVENT_NAME=pull_request_target "${NOWR[@]}"
refuse_for "a schedule event" "does not deploy staging" EVENT_NAME=schedule "${NOWR[@]}"
refuse "workflow_run of a pull_request Build" WR_EVENT=pull_request
refuse "workflow_run of a Build from a fork" WR_HEAD_REPO=someone/payments-service-api
refuse "workflow_run of a failed Build" WR_CONCLUSION=failure
refuse "workflow_run: commit is not the Build head" WR_HEAD_SHA="$OLD"
refuse "workflow_run: Build ran on another branch" WR_HEAD_BRANCH=feature
refuse_for "push: ref is not the staging branch" "the push is not to the staging branch" EVENT_NAME=push "${NOWR[@]}" EVENT_REF=refs/heads/feature
refuse_for "push: commit is not github.sha" "commit is not the pushed commit" EVENT_NAME=push "${NOWR[@]}" EVENT_SHA="$OLD"
refuse_for "dispatch from another branch" "the dispatch is not from the staging branch" EVENT_NAME=workflow_dispatch "${NOWR[@]}" EVENT_REF=refs/heads/feature
refuse_for "dispatch from a tag" "the dispatch is not from the staging branch" EVENT_NAME=workflow_dispatch "${NOWR[@]}" EVENT_REF=refs/tags/develop
refuse "a commit that is not on the staging branch" COMMIT="$FEAT" WR_HEAD_SHA="$FEAT"
refuse "a commit that does not exist" COMMIT="$(printf 'b%.0s' $(seq 40))" WR_HEAD_SHA="$(printf 'b%.0s' $(seq 40))"
refuse "a short sha" COMMIT="${TIP:0:12}" WR_HEAD_SHA="${TIP:0:12}"
refuse "an upper-case sha" COMMIT="$(tr a-f A-F <<<"$TIP")" WR_HEAD_SHA="$(tr a-f A-F <<<"$TIP")"
refuse "a branch name as commit" COMMIT=develop WR_HEAD_SHA=develop
refuse "a sha with a trailing newline" COMMIT="$TIP$NL" WR_HEAD_SHA="$TIP$NL"
refuse "no origin ref for the staging branch" STAGING_BRANCH=main WR_HEAD_BRANCH=main EVENT_REF=refs/heads/main
refuse "a staging branch with odd characters" STAGING_BRANCH='develop;id' WR_HEAD_BRANCH='develop;id'
refuse "a staging branch starting with -" STAGING_BRANCH=-x WR_HEAD_BRANCH=-x
refuse "a staging branch with .." STAGING_BRANCH=a..b WR_HEAD_BRANCH=a..b
refuse "an empty staging branch" STAGING_BRANCH= WR_HEAD_BRANCH=
refuse "repo not owner/name" REPO=payments-service-api
refuse "a workflow_ref of another repo" WORKFLOW_REF="korz-sh/other/.github/workflows/deploy.yml@refs/heads/develop"
refuse "an empty workflow name" STAGING_WORKFLOW=
refuse "a non-numeric run id" RUN_ID=12x
refuse "a non-numeric run attempt" RUN_ATTEMPT=
refuse "images: not JSON" IMAGES='payments-service=sha256:abc'
refuse "images: an array" IMAGES="[\"$D1\"]"
refuse "images: an empty object" IMAGES='{}'
refuse "images: empty input" IMAGES=
refuse "images: a short digest" IMAGES='{"payments-service":"sha256:abc"}'
refuse "images: an upper-case digest" IMAGES="{\"payments-service\":\"sha256:$(printf 'A%.0s' $(seq 64))\"}"
refuse "images: a tag instead of a digest" IMAGES='{"payments-service":"latest"}'
refuse "images: a digest followed by a newline" IMAGES="{\"payments-service\":\"$D1\\n\"}"
refuse "images: a digest followed by more text" IMAGES="{\"payments-service\":\"${D1}x\"}"
refuse "images: a number as digest" IMAGES='{"payments-service":1}'
refuse "images: an upper-case name" IMAGES="{\"Payments\":\"$D1\"}"
refuse "images: a name with a space" IMAGES="{\"pay ments\":\"$D1\"}"
refuse "images: a name with a newline" IMAGES="{\"pay\\nments\":\"$D1\"}"
refuse "images: a name with a trailing newline" IMAGES="{\"payments-service\\n\":\"$D1\"}"
refuse "images: an empty name" IMAGES="{\"\":\"$D1\"}"
refuse "images: more than 64 entries" IMAGES="$(jq -nc --arg d "$D1" '[range(65) | {key: "img\(.)", value: $d}] | from_entries')"
# F1: exactly one JSON document.
ONE='images is not one JSON object'; DUP='images has a duplicate image name'
refuse_for "images: two valid documents" "$ONE" IMAGES="{\"a\":\"$D1\"} {\"b\":\"$D2\"}"
refuse_for "images: an invalid then a valid document" "$ONE" IMAGES="{\"a\":\"x\"} {\"b\":\"$D1\"}"
refuse_for "images: a valid document then a number" "$ONE" IMAGES="{\"a\":\"$D1\"} 1"
refuse "images: a valid document then truncated JSON" IMAGES="{\"a\":\"$D1\"} {\"b\":"
# F3: duplicate names (jq would keep the last) and ECR repository syntax.
refuse_for "images: a duplicate name" "$DUP" IMAGES="{\"a\":\"$D1\",\"a\":\"$D2\"}"
refuse_for "images: a duplicate name spelt with a \\u escape" "$DUP" IMAGES="{\"a\":\"$D1\",\"\\u0061\":\"$D2\"}"
refuse_for "images: a duplicate name whose first value is an object" "$DUP" IMAGES="{\"a\":{\"x\":1},\"a\":\"$D2\"}"
refuse_for "images: the same name in two documents" "$DUP" IMAGES="{\"a\":\"$D1\"} {\"a\":\"$D2\"}"
refuse_for "images: a name with .." "$ONE" IMAGES="{\"a/../b\":\"$D1\"}"
refuse_for "images: a name with a .. segment only" "$ONE" IMAGES="{\"a..b\":\"$D1\"}"
refuse_for "images: a name with //" "$ONE" IMAGES="{\"a//b\":\"$D1\"}"
refuse_for "images: a name with a trailing /" "$ONE" IMAGES="{\"a/\":\"$D1\"}"
refuse_for "images: a name with a leading /" "$ONE" IMAGES="{\"/a\":\"$D1\"}"
refuse_for "images: a name with a trailing separator" "$ONE" IMAGES="{\"a-\":\"$D1\"}"
refuse_for "images: a segment starting with a separator" "$ONE" IMAGES="{\"a/-b\":\"$D1\"}"
refuse_for "images: a name with two separators in a row" "$ONE" IMAGES="{\"a-_b\":\"$D1\"}"
refuse_for "images: a name of 129 chars" "$ONE" IMAGES="{\"${L128}a\":\"$D1\"}"
# F2: the triggering Build run comes from the github context and has its shape.
RID='the triggering Build run id is not a number'; WP='the triggering Build workflow path is not'
OUTSIDE='a triggering run is set outside workflow_run'
refuse_for "workflow_run: no triggering run id" "$RID" WR_RUN_ID=
refuse_for "workflow_run: a non-numeric triggering run id" "$RID" WR_RUN_ID=12x
refuse_for "workflow_run: a triggering run id with a trailing newline" "$RID" WR_RUN_ID="987654321$NL"
refuse_for "workflow_run: no triggering workflow path" "$WP" WR_PATH=
refuse_for "workflow_run: a triggering workflow path outside .github/workflows" "$WP" WR_PATH=build.yml
refuse_for "workflow_run: a triggering workflow path with .." "$WP" WR_PATH=.github/workflows/../x.yml
refuse_for "workflow_run: a triggering workflow path with a ref" "$WP" WR_PATH=.github/workflows/build.yml@main
refuse_for "workflow_run: a triggering workflow path with a trailing newline" "$WP" WR_PATH=".github/workflows/build.yml$NL"
refuse_for "push with a triggering run id set" "$OUTSIDE" EVENT_NAME=push "${NOWR[@]}" WR_RUN_ID=1
refuse_for "dispatch with a triggering workflow path set" "$OUTSIDE" EVENT_NAME=workflow_dispatch "${NOWR[@]}" WR_PATH=.github/workflows/build.yml

# F1: a failed write leaves no receipt (temp file, moved only on success). A jq that fails
# while writing the receipt, after printing part of it.
mkdir -p "$W/badjq"
REALJQ="$(command -v jq)"
printf '#!/usr/bin/env bash\ncase " $* " in *" created_at "*) printf "{\\"schema\\":"; exit 5 ;; esac\nexec "%s" "$@"\n' "$REALJQ" > "$W/badjq/jq"
chmod +x "$W/badjq/jq"
SAVEPATH="$PATH"; PATH="$W/badjq:$PATH"
run_script
PATH="$SAVEPATH"
if [ "$RC" -ne 0 ] && grep -q '::error::.*could not write the receipt' <<<"$OUT" && [ ! -e "$W/out/receipt.json" ] \
   && [ -z "$(ls -A "$W/out" 2>/dev/null)" ]; then ok "a failed write leaves no receipt.json and no temp file"
else fail "failed write (rc=$RC, out dir: $(ls -A "$W/out" 2>/dev/null | tr '\n' ' ')): $OUT"; fi

# The script never prints the commit message or anything from git log (author-controlled text).
run_script
grep -q "zq-msg" <<<"$OUT" && fail "script printed a commit message" || ok "no commit message in the log"

[ "$fails" -eq 0 ] && echo "all staging-receipt cases passed" || { echo "$fails case(s) failed"; exit 1; }
