#!/usr/bin/env bash
# Runs a service's migrate command inside korz-<env>-db-migrate (postgres-in-aws 3.3, design 9).
#
# From the caller's checkout: zip scripts/ and migrations/, upload to korz-<env>-db-migrate-<account>/<repo>/
# <run>-<attempt>.zip, start-build with that source and MIGRATE_COMMAND, wait for a terminal status (CodeBuild has
# no CLI waiter), print the build log, and fail unless SUCCEEDED. The job never holds a database credential: the
# build resolves it. No Docker. Tested by tests/db-migrate.test.sh.
#
# Env: DB_ENV (stage|prod), MIGRATE_COMMAND, AWS_REGION, GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT,
# WAIT_SECONDS (default 1320: under the job's 25 min), POLL_SECONDS (default 10).
set -euo pipefail

: "${DB_ENV:?}" "${MIGRATE_COMMAND:?}" "${GITHUB_REPOSITORY:?}" "${GITHUB_RUN_ID:?}"
WAIT_SECONDS="${WAIT_SECONDS:-1320}"
POLL_SECONDS="${POLL_SECONDS:-10}"
project="korz-${DB_ENV}-db-migrate"

for d in scripts migrations; do
  [ -d "$d" ] || { echo "::error::no $d/ in $(pwd): nothing to migrate from"; exit 1; }
done

account="$(aws sts get-caller-identity --query Account --output text)"
echo "::add-mask::$account"
bucket="${project}-${account}"
key="${GITHUB_REPOSITORY#*/}/${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT:-1}.zip"

# A zip, not a tarball: a CodeBuild S3 source is a ZIP or a folder.
zip="$(mktemp -d)/source.zip"
python3 -m zipfile -c "$zip" scripts migrations
aws s3 cp --only-show-errors "$zip" "s3://$bucket/$key"

# JSON, not shorthand: the command has spaces, quotes, '=' and '$'.
overrides="$(python3 -c 'import json, os; print(json.dumps([{"name": "MIGRATE_COMMAND", "value": os.environ["MIGRATE_COMMAND"], "type": "PLAINTEXT"}]))')"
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
