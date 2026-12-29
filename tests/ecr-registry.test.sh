#!/usr/bin/env bash
# deploy-lambda.yml computes the ECR registry without Docker.
#
# aws-actions/amazon-ecr-login shells out to `docker login`, which cannot run on
# the Fargate runners, and the deploy jobs only ever used its `registry` output.
# Runs each job's `login-ecr` step script against a stub `aws` (fake account
# 000000000000) and checks the output the later steps read.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/deploy-lambda.yml"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

job_field() {   # $1 = job, $2 = "runs-on" | "login-ecr" (that step's run: script)
  python3 - "$WF" "$1" "$2" <<'PY'
import sys, yaml
job = yaml.safe_load(open(sys.argv[1]))["jobs"][sys.argv[2]]
if sys.argv[3] == "runs-on":
    print(job["runs-on"])
else:
    print(next((s.get("run", "") for s in job["steps"] if s.get("id") == "login-ecr"), ""))
PY
}

W="$(mktemp -d)"; mkdir -p "$W/bin"
cat > "$W/bin/aws" <<'SH'
#!/usr/bin/env bash
[ "$*" = "sts get-caller-identity --query Account --output text" ] && { echo 000000000000; exit 0; }
echo "unexpected aws call: $*" >&2; exit 1
SH
chmod +x "$W/bin/aws"
WANT_RUNS_ON='${{ fromJSON(vars.KORZ_UTILITY_RUNNER_LABELS || '"'"'"korz-cloud-utility"'"'"') }}'

# deploy-prod is gone (staging only, git flow C4: tests/deploy-lambda-staging-only.test.sh).
for job in deploy-staging; do
  script="$(job_field "$job" login-ecr)"
  : > "$W/out"
  if [ -z "$script" ]; then
    fail "$job: step login-ecr has no run: script"
  elif ! (cd "$W" && PATH="$W/bin:$PATH" AWS_REGION=us-east-2 GITHUB_OUTPUT="$W/out" bash -c "$script"); then
    fail "$job: step login-ecr exited non-zero"
  elif [ "$(cat "$W/out")" = "registry=000000000000.dkr.ecr.us-east-2.amazonaws.com" ]; then
    ok "$job: registry output from sts"
  else
    fail "$job: wrong GITHUB_OUTPUT: $(cat "$W/out")"
  fi

  if [ "$(job_field "$job" runs-on)" = "$WANT_RUNS_ON" ]; then
    ok "$job: runs on the utility chain"
  else
    fail "$job: runs-on is not the utility chain: $(job_field "$job" runs-on)"
  fi
done

if grep -n 'amazon-ecr-login' "$WF" | grep -v '^[0-9]*:[[:space:]]*#'; then
  fail "deploy-lambda.yml still uses amazon-ecr-login (needs Docker)"
else
  ok "no amazon-ecr-login"
fi

[ "$fails" -eq 0 ] && echo "all ecr-registry cases passed" || { echo "$fails case(s) failed"; exit 1; }
