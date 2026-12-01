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
  printf '%s\n' "$@" > "$stub/statuses"
  OUT="$(cd "$repo" && PATH="$W/bin:$PATH" STUB="$stub" DB_ENV=stage AWS_REGION=us-east-2 \
    MIGRATE_COMMAND='psql "host=$DB_HOST" -f scripts/seed-history.sql && ./scripts/migrate.sh' \
    GITHUB_REPOSITORY=korz-sh/rbac-api GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=2 \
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
[ "$names" = "migrations/ migrations/001.sql scripts/ scripts/migrate.sh" ] && ok "zip holds scripts/ and migrations/ only" || fail "zip contents: $names"

for terminal in FAILED FAULT STOPPED TIMED_OUT; do
  run IN_PROGRESS "$terminal"
  if [ "$RC" -ne 0 ] && grep -q "$terminal" <<<"$OUT"; then ok "$terminal fails and says so"; else fail "$terminal exited $RC"; fi
done

WAIT=0 run IN_PROGRESS
[ "$RC" -ne 0 ] && ok "no terminal status before the deadline fails" || fail "deadline passed with exit 0"

run ""
[ "$RC" -ne 0 ] && ok "an unreadable status fails" || fail "empty status exited 0"

# The reusable workflow: interface, runner, and that it runs this script from the central checkout.
python3 - "$WF" <<'PY' && ok "workflow wiring" || fail "workflow wiring"
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
call = (d.get(True) or d["on"])["workflow_call"]
assert set(call["inputs"]) == {"env", "ref", "migrate-command", "aws-region"}, call["inputs"]
assert call["inputs"]["migrate-command"]["default"] == "./scripts/migrate.sh"
assert list(call["secrets"]) == ["AWS_ROLE_ARN"]
(job,) = d["jobs"].values()
assert job["runs-on"] == "${{ fromJSON(vars.KORZ_UTILITY_RUNNER_LABELS || '\"korz-cloud-utility\"') }}", job["runs-on"]
assert job["timeout-minutes"] == 25
steps = job["steps"]
assert steps[0]["with"]["ref"] == "${{ inputs.ref }}"
assert steps[1]["with"]["repository"] == "korz-sh/central-workflows" and steps[1]["with"]["ref"] == "${{ github.job_workflow_sha }}"
run = steps[-1]
assert run["run"].strip() == "bash .central-workflows/scripts/db-migrate.sh", run
assert run["env"]["MIGRATE_COMMAND"] == "${{ inputs.migrate-command }}" and run["env"]["DB_ENV"] == "${{ inputs.env }}"
assert not [s for s in steps if "docker" in (s.get("run") or "") + str(s.get("uses"))]
PY

grep -nE '^[^#]*\bdocker\b' "$SCRIPT" && fail "the script calls docker" || ok "no docker in the script"

[ "$fails" -eq 0 ] && echo "all db-migrate cases passed" || { echo "$fails case(s) failed"; exit 1; }
