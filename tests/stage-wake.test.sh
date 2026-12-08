#!/usr/bin/env bash
# Staging sleeps at night (korz-root openspec 2026-12-08-staging-private-and-sleep, task F.1).
# Every staging deploy/migrate job wakes it (korz-stage-sleeper, hold 60 min) and waits for RDS
# under a deadline BEFORE it updates or migrates. The wait's failure is never swallowed.
# Runs the step's script against a stub `aws` and `timeout`. No AWS.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WFS="$HERE/../.github/workflows"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

# workflow job step-that-must-come-after
CASES="deploy-lambda.yml deploy-staging Update Lambda function (staging)
deploy-agentcore.yml deploy Actualizar el runtime
db-migrate.yml migrate Migrate inside korz-\${{ inputs.env }}-db-migrate"

q() {   # $1 workflow, $2 job, $3 python expr over steps/wake/idx
  python3 - "$WFS/$1" "$2" "$3" <<'PY'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"][sys.argv[2]]["steps"]
idx = lambda name: next((i for i, s in enumerate(steps) if s.get("name") == name), -1)
wake = steps[idx("Wake staging")] if idx("Wake staging") >= 0 else {}
print(eval(sys.argv[3]))
PY
}

while IFS=' ' read -r wf job after; do
  [ "$(q "$wf" "$job" "0 <= idx('Wake staging') < idx('$after')")" = "True" ] \
    && ok "$wf: wake before '$after'" || fail "$wf: no 'Wake staging' step before '$after'"
  run="$(q "$wf" "$job" "wake.get('run', '')")"
  grep -q 'timeout 900 aws rds wait db-instance-available' <<< "$run" && ok "$wf: RDS wait has a deadline" || fail "$wf: RDS wait without timeout 900"
  grep -q '|| true' <<< "$run" && fail "$wf: wake swallows a failure (|| true)" || ok "$wf: no || true"
done <<< "$CASES"

[ "$(q db-migrate.yml migrate "wake.get('if')")" = "inputs.env == 'stage'" ] && ok "db-migrate: wake only for stage" || fail "db-migrate: wake not limited to stage"

# Behaviour of the script (taken from deploy-lambda; the three are the same step).
W="$(mktemp -d)"; mkdir -p "$W/bin"
cat > "$W/bin/aws" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB/calls"
case "$1 $2" in
  "lambda invoke") echo "${FN_ERR:-None}" ;;
  "rds wait") exit "${RDS_RC:-0}" ;;
esac
SH
cat > "$W/bin/timeout" <<'SH'
#!/usr/bin/env bash
printf 'timeout %s\n' "$1" >> "$STUB/calls"; shift; "$@"
SH
chmod +x "$W/bin/aws" "$W/bin/timeout"
SCRIPT="$(q deploy-lambda.yml deploy-staging "wake['run']")"
runw() { : > "$W/calls"; (cd "$W" && env PATH="$W/bin:$PATH" STUB="$W" RUNNER_TEMP="$W" REASON="deploy korz-sh/x@abc" "$@" bash -c "$SCRIPT") >"$W/log" 2>&1; }

runw; rc=$?
[ $rc = 0 ] && ok "happy path exits 0" || fail "happy path exit $rc: $(cat "$W/log")"
grep -q '"action":"wake"' "$W/calls" && grep -q '"hold_minutes":60' "$W/calls" && grep -q 'deploy korz-sh/x@abc' "$W/calls" \
  && ok "invoke payload: wake, 60 min, reason" || fail "payload: $(cat "$W/calls")"
grep -q 'korz-stage-sleeper' "$W/calls" && ok "invokes korz-stage-sleeper" || fail "sleeper not invoked"
[ "$(grep -n 'lambda invoke' "$W/calls" | cut -d: -f1)" -lt "$(grep -n 'rds wait' "$W/calls" | cut -d: -f1)" ] \
  && ok "wake before wait" || fail "order: $(cat "$W/calls")"

runw RDS_RC=124; rc=$?
[ $rc != 0 ] && ok "RDS wait timeout fails the job (exit $rc)" || fail "RDS wait timeout swallowed"
runw FN_ERR=Unhandled; rc=$?
[ $rc != 0 ] && ok "sleeper error fails the job" || fail "sleeper FunctionError swallowed"

rm -rf "$W"
[ $fails = 0 ] && echo "all stage-wake checks passed" || { echo "$fails check(s) failed"; exit 1; }
