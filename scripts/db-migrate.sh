#!/usr/bin/env bash
# Runs a service's migrate command inside korz-<env>-db-migrate (postgres-in-aws 3.3, design 9).
#
# From the caller's checkout: zip migrations/ (and scripts/ when the caller has one) plus this repo's runner
# (scripts/migrate/ here, stored as .korz-migrate/ so it is the same commit as the workflow, design 1 and 3), upload to
# korz-<env>-db-migrate-<account>/<repo>/<run>-<attempt>.zip, start-build with that source and MIGRATE_COMMAND, wait for a
# terminal status (CodeBuild has no CLI waiter), print the build log, and fail unless SUCCEEDED. The job never holds a
# database credential: the build resolves it. No Docker. Tested by tests/db-migrate.test.sh.
#
# Env: DB_ENV (stage|prod), DB_SERVICE (service name, ^[a-z]+$), MIGRATE_COMMAND (optional: overrides the default
# "bash ./.korz-migrate/migrate.sh --service <DB_SERVICE>"), AWS_REGION, GITHUB_REPOSITORY, GITHUB_SHA, GITHUB_RUN_ID,
# GITHUB_RUN_ATTEMPT, WAIT_SECONDS (default 1320: under the job's 25 min), POLL_SECONDS (default 10).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
: "${GITHUB_REPOSITORY:?}" "${GITHUB_RUN_ID:?}"
# Exactly the two envs that have a korz-<env>-db-migrate project: a typo must not name a project (or a bucket) at all.
case "${DB_ENV:-}" in stage | prod) ;; *) echo "::error::env must be stage or prod"; exit 2 ;; esac
if [ -z "${MIGRATE_COMMAND:-}" ]; then
  if ! [[ "${DB_SERVICE:-}" =~ ^[a-z]+$ ]]; then
    echo "::error::no migrate command: set the service input (^[a-z]+\$) or migrate-command"; exit 2
  fi
  # bash, not ./path: the zip does not carry the executable bit, so the packaged runner is not relied on to be +x.
  MIGRATE_COMMAND="bash ./.korz-migrate/migrate.sh --service $DB_SERVICE"
fi
export MIGRATE_COMMAND
WAIT_SECONDS="${WAIT_SECONDS:-1320}"
POLL_SECONDS="${POLL_SECONDS:-10}"
project="korz-${DB_ENV}-db-migrate"

[ -d migrations ] || { echo "::error::no migrations/ in $(pwd): nothing to migrate from"; exit 1; }

account="$(aws sts get-caller-identity --query Account --output text)"
echo "::add-mask::$account"
bucket="${project}-${account}"
key="${GITHUB_REPOSITORY#*/}/${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT:-1}.zip"

# The runner comes from this checkout (the workflow's commit), never from the caller's tree: a caller's own
# scripts/migrate/ is not shipped as the runner.
stage="$(mktemp -d)"
cp -R migrations "$stage/migrations"
cp -R "$here/migrate" "$stage/.korz-migrate"
if [ -d scripts ]; then cp -R scripts "$stage/scripts"; fi

# A zip, not a tarball: a CodeBuild S3 source is a ZIP or a folder.
zip="$(mktemp -d)/source.zip"
(cd "$stage" && python3 -m zipfile -c "$zip" migrations .korz-migrate $(if [ -d scripts ]; then echo scripts; fi))
aws s3 cp --only-show-errors "$zip" "s3://$bucket/$key"

# MIGRATE_ACTOR names the run in the history table (applied_by): repo@sha, run id and attempt.
sha="${GITHUB_SHA:-unknown}"
export MIGRATE_ACTOR="${GITHUB_REPOSITORY}@${sha:0:12} run ${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT:-1}"

# JSON, not shorthand: the command has spaces, quotes, '=' and '$'.
overrides="$(python3 -c 'import json, os; print(json.dumps([
  {"name": "MIGRATE_COMMAND", "value": os.environ["MIGRATE_COMMAND"], "type": "PLAINTEXT"},
  {"name": "MIGRATE_ACTOR", "value": os.environ["MIGRATE_ACTOR"], "type": "PLAINTEXT"}]))')"
build_id="$(aws codebuild start-build --project-name "$project" --source-location-override "$bucket/$key" \
  --environment-variables-override "$overrides" --query build.id --output text)"
echo "build: $build_id"

deadline=$((SECONDS + WAIT_SECONDS))
while :; do
  status="$(aws codebuild batch-get-builds --ids "$build_id" --query 'builds[0].buildStatus' --output text)"
  [ "$status" = IN_PROGRESS ] || break
  if [ "$SECONDS" -ge "$deadline" ]; then
    echo "::error::$build_id still IN_PROGRESS after ${WAIT_SECONDS}s; not waiting longer (the build stops at its own 20 min timeout)."
    exit 1
  fi
  sleep "$POLL_SECONDS"
done

print_log() {
  local group stream token="" next tokf
  tokf="$(mktemp)"
  read -r group stream < <(aws codebuild batch-get-builds --ids "$build_id" \
    --query 'builds[0].logs.[groupName,streamName]' --output text) || return 1
  while :; do
    args=(--log-group-name "$group" --log-stream-name "$stream" --start-from-head --output json)
    [ -n "$token" ] && args+=(--next-token "$token")
    aws logs get-log-events "${args[@]}" | python3 -c '
import json, sys
d = json.load(sys.stdin)
for e in d["events"]:
    m = e["message"]
    sys.stdout.write(m if m.endswith("\n") else m + "\n")
open(sys.argv[1], "w").write(d.get("nextForwardToken", ""))' "$tokf" || return 1
    next="$(cat "$tokf")"
    # The last page repeats the token it was given.
    { [ -z "$next" ] || [ "$next" = "$token" ]; } && break
    token="$next"
  done
}

echo "::group::build log ($build_id)"
if ! print_log; then
  echo "::warning::could not read the log of $build_id; its status decides."
fi
echo "::endgroup::"

if [ "$status" != SUCCEEDED ]; then
  echo "::error::migrate build $build_id ended ${status:-without a status}; the image does not ship."
  exit 1
fi
echo "migrate build $build_id SUCCEEDED"
