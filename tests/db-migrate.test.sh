#!/usr/bin/env bash
# scripts/db-migrate.sh (postgres-in-aws 3.3, design 9): upload, start-build, wait, print the log, fail unless
# SUCCEEDED. Runs the script against a stub `aws` (fake account 000000000000) that serves a scripted
# sequence of build statuses, and checks the exit code and the calls it made. No AWS.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../scripts/db-migrate.sh"
WF="$HERE/../.github/workflows/db-migrate.yml"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

W="$(mktemp -d)"; mkdir -p "$W/bin"
cat > "$W/bin/aws" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB/calls"
case "$1 $2" in
  "sts get-caller-identity") echo 000000000000 ;;
  "s3 cp") cp "${@: -2:1}" "$STUB/uploaded.zip" ;;
  "codebuild start-build")
    # keep the overrides JSON verbatim for the command check
    while [ $# -gt 0 ]; do [ "$1" = --environment-variables-override ] && printf '%s' "$2" > "$STUB/overrides"; shift; done
    echo "korz-stage-db-migrate:build-1" ;;
  "codebuild batch-get-builds")
    case "$*" in
      *logs*) printf 'grp\tstrm\n' ;;
      *)
        n=$(cat "$STUB/polls" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB/polls"
        line=$(sed -n "${n}p" "$STUB/statuses"); [ -n "$line" ] || line=$(tail -1 "$STUB/statuses")
        echo "$line" ;;
    esac ;;
  "logs get-log-events")
    case "$*" in
      *--next-token*) echo '{"events":[],"nextForwardToken":"f/2"}' ;;
      *) echo '{"events":[{"message":"[Container] psql (PostgreSQL) 17.11\n"},{"message":"migrations OK (9 files)"}],"nextForwardToken":"f/2"}' ;;
    esac ;;
  *) echo "unexpected aws call: $*" >&2; exit 9 ;;
esac
SH
chmod +x "$W/bin/aws"

# run <statuses...>: fresh repo dir and stub state; sets RC and OUT.
run() {
  local repo="$W/repo" stub="$W/stub"
  rm -rf "$repo" "$stub"; mkdir -p "$repo/scripts" "$repo/migrations" "$stub"
  echo 'echo hi' > "$repo/scripts/migrate.sh"; echo 'select 1;' > "$repo/migrations/001.sql"; echo x > "$repo/README.md"
  mkdir -p "$repo/scripts/migrate"; echo 'echo caller-copy' > "$repo/scripts/migrate/migrate.sh"
  printf '%s\n' "$@" > "$stub/statuses"
  OUT="$(cd "$repo" && PATH="$W/bin:$PATH" STUB="$stub" DB_ENV=stage AWS_REGION=us-east-2 \
    MIGRATE_COMMAND='psql "host=$DB_HOST" -f scripts/seed-history.sql && ./scripts/migrate.sh' \
    GITHUB_REPOSITORY=korz-sh/rbac-api GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=2 GITHUB_SHA=0123456789abcdef \
    WAIT_SECONDS="${WAIT:-60}" POLL_SECONDS=0 timeout 30 bash "$SCRIPT" 2>&1)"
  RC=$?
  STUB_DIR="$stub"
}

run IN_PROGRESS IN_PROGRESS SUCCEEDED
if [ "$RC" -eq 0 ]; then ok "IN_PROGRESS then SUCCEEDED passes"; else fail "SUCCEEDED exited $RC: $OUT"; fi
grep -q "migrations OK (9 files)" <<<"$OUT" && ok "prints the build log" || fail "build log not printed: $OUT"
grep -q "korz-stage-db-migrate:build-1" <<<"$OUT" && ok "prints the build id" || fail "build id not printed"
grep -qE '^s3 cp --only-show-errors [^ ]+\.zip s3://korz-stage-db-migrate-000000000000/rbac-api/42-2\.zip$' "$STUB_DIR/calls" \
  && ok "uploads to <project>-<account>/<repo>/<run>-<attempt>.zip" || fail "upload call: $(grep '^s3' "$STUB_DIR/calls")"
grep -q -- "start-build --project-name korz-stage-db-migrate --source-location-override korz-stage-db-migrate-000000000000/rbac-api/42-2.zip" "$STUB_DIR/calls" \
  && ok "start-build names the project and the uploaded source" || fail "start-build call: $(grep start-build "$STUB_DIR/calls")"
got="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d[0]["name"], d[0]["type"]); print(d[0]["value"])' "$STUB_DIR/overrides" 2>&1)"
want="$(printf '%s\n%s' 'MIGRATE_COMMAND PLAINTEXT' 'psql "host=$DB_HOST" -f scripts/seed-history.sql && ./scripts/migrate.sh')"
[ "$got" = "$want" ] && ok "MIGRATE_COMMAND reaches the build verbatim" || fail "overrides: $got"
names="$(python3 -c 'import sys,zipfile; print(" ".join(sorted(zipfile.ZipFile(sys.argv[1]).namelist())))' "$STUB_DIR/uploaded.zip" 2>&1)"
case " $names " in *" migrations/001.sql "*" scripts/migrate.sh "*) ok "custom migrate-command: caller scripts/ still zipped with migrations/" ;; *) fail "zip contents: $names" ;; esac

for terminal in FAILED FAULT STOPPED TIMED_OUT; do
  run IN_PROGRESS "$terminal"
  if [ "$RC" -ne 0 ] && grep -q "$terminal" <<<"$OUT"; then ok "$terminal fails and says so"; else fail "$terminal exited $RC"; fi
done

WAIT=0 run IN_PROGRESS
[ "$RC" -ne 0 ] && ok "no terminal status before the deadline fails" || fail "deadline passed with exit 0"

run ""
[ "$RC" -ne 0 ] && ok "an unreadable status fails" || fail "empty status exited 0"

# runx <statuses...>: like run, but the caller env is only what $X names (env -i: nothing leaks in from the shell).
runx() {
  local repo="$W/repo" stub="$W/stub"
  rm -rf "$repo" "$stub"; mkdir -p "$repo/migrations" "$stub"
  echo 'select 1;' > "$repo/migrations/001.sql"
  if [ "${SCRIPTS:-0}" = 1 ]; then mkdir -p "$repo/scripts/migrate"; echo 'echo caller-copy' > "$repo/scripts/migrate/migrate.sh"; fi
  printf '%s\n' "$@" > "$stub/statuses"
  OUT="$(cd "$repo" && env -i PATH="$W/bin:$PATH" STUB="$stub" DB_ENV=stage AWS_REGION=us-east-2 \
    GITHUB_REPOSITORY=korz-sh/rbac-api GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=2 GITHUB_SHA=0123456789abcdef \
    WAIT_SECONDS=60 POLL_SECONDS=0 $X timeout 30 bash "$SCRIPT" 2>&1)"
  RC=$?
  STUB_DIR="$stub"
}
# overrides_value <name>: "<type> <value>" of one build override from the last start-build.
overrides_value() {
  python3 -c 'import json,sys
for o in json.load(open(sys.argv[1])):
    if o["name"] == sys.argv[2]: print(o["type"] + " " + o["value"])' "$STUB_DIR/overrides" "$1"
}

X="DB_SERVICE=rbac"; runx SUCCEEDED
if [ "$RC" -eq 0 ] && [ "$(overrides_value MIGRATE_COMMAND)" = "PLAINTEXT bash ./.korz-migrate/migrate.sh --service rbac" ]; then
  ok "service alone: default command runs the packaged runner for that service"
else fail "service default rc=$RC command=$(overrides_value MIGRATE_COMMAND) out=$OUT"; fi

X=""; runx SUCCEEDED
if [ "$RC" -eq 2 ] && ! grep -qE '^(s3 cp|codebuild start-build)' "$STUB_DIR/calls" 2>/dev/null; then
  ok "no service and no command: exit 2 before any upload or build"
else fail "empty service/command rc=$RC calls=$(cat "$STUB_DIR/calls" 2>/dev/null) out=$OUT"; fi

X="DB_SERVICE=rbac"; runx SUCCEEDED
actor="$(overrides_value MIGRATE_ACTOR)"
if [ "$actor" = "PLAINTEXT korz-sh/rbac-api@0123456789ab run 42-2" ]; then
  ok "MIGRATE_ACTOR is a plaintext override: repo@sha run id-attempt"
else fail "MIGRATE_ACTOR override: $actor"; fi

SCRIPTS=1 X="DB_SERVICE=rbac" runx SUCCEEDED
if python3 - "$STUB_DIR/uploaded.zip" "$HERE/../scripts/migrate/migrate.sh" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
assert z.read(".korz-migrate/migrate.sh") == open(sys.argv[2], "rb").read(), "runner in zip is not the central copy"
PY
then ok "zip carries the runner from the central checkout, not the caller's copy"
else fail "runner taken from the caller's tree"; fi

# The reusable workflow: interface, runner, and that it runs this script from the central checkout.
python3 - "$WF" <<'PY' && ok "workflow wiring" || fail "workflow wiring"
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
call = (d.get(True) or d["on"])["workflow_call"]
assert set(call["inputs"]) == {"env", "ref", "service", "migrate-command", "aws-region"}, call["inputs"]
assert call["inputs"]["service"]["default"] == "" and call["inputs"]["migrate-command"]["default"] == ""
assert set(call["secrets"]) == {"AWS_ROLE_ARN", "AWS_ROLE_ARN_HUB"}, call["secrets"]
assert call["secrets"]["AWS_ROLE_ARN"]["required"] is True and call["secrets"]["AWS_ROLE_ARN_HUB"]["required"] is False
(job,) = d["jobs"].values()
assert job["runs-on"] == "${{ inputs.env == 'prod' && 'ubuntu-24.04' || fromJSON(vars.KORZ_UTILITY_RUNNER_LABELS || '\"korz-cloud-utility\"') }}", job["runs-on"]  # t_d2b986c8
assert job["timeout-minutes"] == 40
conc = job["concurrency"]
assert "inputs.env" in conc["group"] and "github.repository" in conc["group"], conc
assert conc["cancel-in-progress"] is False, conc
steps = job["steps"]
assert steps[0]["with"]["ref"] == "${{ inputs.ref }}"
assert steps[1]["with"]["repository"] == "korz-sh/central-workflows" and steps[1]["with"]["ref"] == "${{ github.job_workflow_sha }}"
run = steps[-1]
assert run["run"].strip() == "bash .central-workflows/scripts/db-migrate.sh", run
assert run["env"]["MIGRATE_COMMAND"] == "${{ inputs.migrate-command }}" and run["env"]["DB_ENV"] == "${{ inputs.env }}"
assert run["env"]["DB_SERVICE"] == "${{ inputs.service }}", run["env"]
assert not [s for s in steps if "docker" in (s.get("run") or "") + str(s.get("uses"))]
PY

X="DB_ENV=prod DB_SERVICE=rbac"; runx SUCCEEDED
if [ "$RC" -eq 0 ] && grep -q -- "start-build --project-name korz-prod-db-migrate --source-location-override korz-prod-db-migrate-000000000000/rbac-api/42-2.zip" "$STUB_DIR/calls"; then
  ok "env prod targets korz-prod-db-migrate and its bucket"
else fail "prod env rc=$RC calls=$(cat "$STUB_DIR/calls" 2>/dev/null) out=$OUT"; fi

for bad in production dev "stage;x" "" "Prod"; do
  X="DB_ENV=$bad DB_SERVICE=rbac"; runx SUCCEEDED
  if [ "$RC" -eq 2 ] && [ ! -s "$STUB_DIR/calls" ]; then ok "env '$bad' refused before any AWS call"
  else fail "env '$bad' rc=$RC calls=$(cat "$STUB_DIR/calls" 2>/dev/null) out=$OUT"; fi
done

grep -nE '^[^#]*\bdocker\b' "$SCRIPT" && fail "the script calls docker" || ok "no docker in the script"

[ "$fails" -eq 0 ] && echo "all db-migrate cases passed" || { echo "$fails case(s) failed"; exit 1; }
