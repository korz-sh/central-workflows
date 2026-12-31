#!/usr/bin/env bash
# deploy-agentcore.yml must hand `lifecycleConfiguration` back to
# UpdateAgentRuntime. It is a PUT: a field not sent is reset to its default, so a
# deploy would silently turn an idle timeout of 120 s back into 900 s.
#
# Runs the workflow's own `read` and `update` step scripts against a stub `aws`
# that serves a fake runtime and records argv. Fake values only.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/deploy-agentcore.yml"
fails=0

step() {   # $1 = step id or name -> its run: script
  python3 - "$WF" "$1" <<'PY'
import sys, yaml
for st in yaml.safe_load(open(sys.argv[1]))["jobs"]["deploy"]["steps"]:
    if sys.argv[2] in (st.get("id"), st.get("name")):
        print(st["run"]); break
PY
}

# run_case NAME LIVE_JSON -> leaves argv in $W/calls and the work dir in $W
run_case() {
  W="$(mktemp -d)"; mkdir -p "$W/bin"
  printf '%s' "$2" > "$W/live-fixture.json"
  cat > "$W/bin/aws" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_DIR/calls"
case "$*" in
  *get-agent-runtime*)    cat "$STUB_DIR/live-fixture.json" ;;
  *update-agent-runtime*) echo '{"agentRuntimeVersion":"2"}' ;;
esac
SH
  chmod +x "$W/bin/aws"
  (
    cd "$W" || exit 2
    export PATH="$W/bin:$PATH" STUB_DIR="$W" GITHUB_OUTPUT="$W/out" GITHUB_STEP_SUMMARY="$W/summary"
    export RID=korz_staging_x_agent-AbC REGION=us-east-2 IMAGE=000000000000.dkr.ecr.us-east-2.amazonaws.com/a:sha
    bash -c "$(step read)" || exit 3
    ROLE="$(sed -n 's/^role=//p' out)" DESC="" bash -c "$(step 'Actualizar el runtime')" || exit 4
  ) || { echo "FAIL  $1: a step script exited non-zero"; fails=$((fails + 1)); return 1; }
}

ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; sed 's/^/        /' "$W/calls"; fails=$((fails + 1)); }

BASE='"roleArn":"arn:aws:iam::000000000000:role/r","protocolConfiguration":{"serverProtocol":"HTTP"},"networkConfiguration":{"networkMode":"PUBLIC"},"agentRuntimeArtifact":{"containerConfiguration":{"containerUri":"old"}}'

# 1. A live lifecycle object is sent back with the same values.
if run_case "lifecycle forwarded" "{$BASE,\"lifecycleConfiguration\":{\"idleRuntimeSessionTimeout\":120,\"maxLifetime\":28800}}"; then
  if grep 'update-agent-runtime' "$W/calls" | grep -q -- '--lifecycle-configuration file://life.json' \
     && [ "$(jq -c . "$W/life.json" 2>/dev/null)" = '{"idleRuntimeSessionTimeout":120,"maxLifetime":28800}' ]; then
    ok "lifecycle forwarded with the live values"
  else
    fail "lifecycle forwarded: update-agent-runtime lacks --lifecycle-configuration file://life.json with the live values"
  fi
fi

# 2. No lifecycle object live: the flag is not sent (an empty file would be rejected).
if run_case "no lifecycle" "{$BASE}"; then
  if ! grep -q 'update-agent-runtime' "$W/calls"; then
    fail "no lifecycle: update-agent-runtime was never called"
  elif grep 'update-agent-runtime' "$W/calls" | grep -q -- '--lifecycle-configuration'; then
    fail "no lifecycle: the flag was sent although the runtime has none"
  else
    ok "no lifecycle object, no flag"
  fi
fi

# 3. The deploy job has no Docker step, so stage runs on the ECS utility runner, with a
#    literal default because org variables do not reach the private callers. prod (the
#    tooling release role) runs on a GitHub-hosted runner (t_d2b986c8 F1.1).
WANT='${{ inputs.deploy-target == '"'"'prod'"'"' && '"'"'ubuntu-24.04'"'"' || fromJSON(vars.KORZ_UTILITY_RUNNER_LABELS || '"'"'"korz-cloud-utility"'"'"') }}'
RUNS_ON="$(python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["jobs"]["deploy"]["runs-on"])' "$WF")"
if [ "$RUNS_ON" = "$WANT" ]; then
  echo "ok    deploy runs on the utility chain"
else
  echo "FAIL  deploy runs-on is not the utility chain: $RUNS_ON"; fails=$((fails + 1))
fi

[ "$fails" -eq 0 ] && echo "all agentcore-lifecycle cases passed" || { echo "$fails case(s) failed"; exit 1; }
