#!/usr/bin/env bash
# Writes the staging receipt (korz-root change 2026-12-29-git-flow-develop-master, design 5.2).
# Called by .github/workflows/staging-receipt.yml, from the caller's checkout of its staging
# branch (full history). Tested by tests/staging-receipt.test.sh.
#
# The receipt says: this repo's staging, deployed from <staging_branch> by run <run_id> of
# workflow <staging_workflow>, runs commit <commit> (git tree <tree>) with these image digests.
# The production proof (stage 2) finds the develop commit whose tree equals the production
# commit's tree and reads this file from that commit's successful staging run.
#
# Trust: every field but `images` is either taken from the github context by the workflow, or
# computed here (tree), or bound to the triggering event (commit, branch). `images` is the only
# caller data and is checked strictly. Nothing here prints author-controlled text (commit
# messages, branch names beyond the validated one).
#
# Env (all set by the workflow): REPO STAGING_BRANCH COMMIT STAGING_WORKFLOW WORKFLOW_REF RUN_ID
# RUN_ATTEMPT IMAGES EVENT_NAME EVENT_REF EVENT_SHA WR_HEAD_SHA WR_HEAD_BRANCH WR_EVENT
# WR_HEAD_REPO WR_CONCLUSION OUT_DIR; GITHUB_OUTPUT and GITHUB_STEP_SUMMARY from the runner.
set -euo pipefail

die() { echo "::error::staging-receipt: $*. No receipt written."; exit 1; }

REPO="${REPO:-}"; STAGING_BRANCH="${STAGING_BRANCH:-}"; COMMIT="${COMMIT:-}"
STAGING_WORKFLOW="${STAGING_WORKFLOW:-}"; WORKFLOW_REF="${WORKFLOW_REF:-}"
RUN_ID="${RUN_ID:-}"; RUN_ATTEMPT="${RUN_ATTEMPT:-}"; IMAGES="${IMAGES:-}"
EVENT_NAME="${EVENT_NAME:-}"; EVENT_REF="${EVENT_REF:-}"; EVENT_SHA="${EVENT_SHA:-}"
WR_HEAD_SHA="${WR_HEAD_SHA:-}"; WR_HEAD_BRANCH="${WR_HEAD_BRANCH:-}"; WR_EVENT="${WR_EVENT:-}"
WR_HEAD_REPO="${WR_HEAD_REPO:-}"; WR_CONCLUSION="${WR_CONCLUSION:-}"
OUT_DIR="${OUT_DIR:?OUT_DIR is not set}"

# --- shapes ([[ =~ ]], not grep: grep matches per line, so "valid\nanything" would pass) ---
[[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "repo is not owner/name"
[[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "commit is not a full 40-hex sha"
# A branch name: refname characters only, no leading '-', no '..', no trailing '/' or '.lock'.
if ! [[ "$STAGING_BRANCH" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || [[ "$STAGING_BRANCH" == *..* ]] \
   || [[ "$STAGING_BRANCH" == */ ]] || [[ "$STAGING_BRANCH" == *.lock ]]; then
  die "staging-branch is not a plain branch name"
fi
[[ "$RUN_ID" =~ ^[0-9]{1,20}$ ]] || die "run id is not a number"
[[ "$RUN_ATTEMPT" =~ ^[0-9]{1,6}$ ]] || die "run attempt is not a number"
[ -n "$STAGING_WORKFLOW" ] || die "the staging workflow has no name"
case "$WORKFLOW_REF" in
  "$REPO/.github/workflows/"*) ;;
  *) die "workflow_ref does not name a workflow of $REPO" ;;
esac

# --- the event this receipt is written for -------------------------------------------
case "$EVENT_NAME" in
  workflow_run)
    # A deploy triggered by Build. Only a Build of this repo that ran on a push (or a dispatch)
    # of the staging branch and succeeded: a pull_request Build (a fork can name its branch
    # develop) deployed nothing, and its head is not on the branch.
    case "$WR_EVENT" in push|workflow_dispatch) ;; *) die "the triggering Build ran on '$WR_EVENT', not push or workflow_dispatch" ;; esac
    [ "$WR_HEAD_REPO" = "$REPO" ] || die "the triggering Build ran for another repository"
    [ "$WR_CONCLUSION" = success ] || die "the triggering Build did not succeed"
    [ "$WR_HEAD_SHA" = "$COMMIT" ] || die "commit is not the head of the triggering Build"
    [ "$WR_HEAD_BRANCH" = "$STAGING_BRANCH" ] || die "the triggering Build did not run on the staging branch"
    ;;
  push)
    # An inline staging workflow (build and deploy in one run on push).
    [ "$EVENT_REF" = "refs/heads/$STAGING_BRANCH" ] || die "the push is not to the staging branch"
    [ "$EVENT_SHA" = "$COMMIT" ] || die "commit is not the pushed commit"
    ;;
  workflow_dispatch)
    # A manual staging re-deploy: from the staging branch only. The commit may be older; it
    # must still be on the branch (checked below).
    [ "$EVENT_REF" = "refs/heads/$STAGING_BRANCH" ] || die "the dispatch is not from the staging branch"
    ;;
  *) die "event '$EVENT_NAME' does not deploy staging" ;;
esac

# --- commit and tree, from git ----------------------------------------------------------
tip="$(git rev-parse -q --verify "refs/remotes/origin/$STAGING_BRANCH^{commit}" 2>/dev/null)" \
  || die "the checkout has no origin/$STAGING_BRANCH (fetch-depth 0 needed)"
git cat-file -e "$COMMIT^{commit}" 2>/dev/null || die "commit $COMMIT is not in the repository"
git merge-base --is-ancestor "$COMMIT" "$tip" || die "commit $COMMIT is not on $STAGING_BRANCH"
tree="$(git rev-parse --verify "$COMMIT^{tree}")"
[[ "$tree" =~ ^[0-9a-f]{40}$ ]] || die "could not read the tree of $COMMIT"

# --- images: {"<image>": "sha256:<64 hex>"}, 1 to 64 entries ----------------------------
# \A and \z, not ^ and $: jq's ^/$ also match at a newline, so "sha256:...\n" would pass.
[ -n "$IMAGES" ] || die "images is empty"
[ "${#IMAGES}" -le 16384 ] || die "images is longer than 16 KiB"
images="$(printf '%s' "$IMAGES" | jq -ce '
  if type == "object" and length >= 1 and length <= 64
     and all(to_entries[];
       (.key | test("\\A[a-z0-9][a-z0-9._/-]{0,127}\\z"))
       and (.value | type == "string" and test("\\Asha256:[0-9a-f]{64}\\z")))
  then . else false end' 2>/dev/null)" \
  || die 'images is not a JSON object of 1-64 "<image>": "sha256:<64 hex>" entries'

mkdir -p "$OUT_DIR"
jq -n \
  --arg repo "$REPO" --arg branch "$STAGING_BRANCH" --arg commit "$COMMIT" --arg tree "$tree" \
  --arg workflow "$STAGING_WORKFLOW" --arg workflow_ref "$WORKFLOW_REF" \
  --argjson run_id "$RUN_ID" --argjson run_attempt "$RUN_ATTEMPT" --argjson images "$images" \
  --arg created_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{schema: 1, repo: $repo, staging_branch: $branch, commit: $commit, tree: $tree,
    staging_workflow: $workflow, workflow_ref: $workflow_ref, run_id: $run_id,
    run_attempt: $run_attempt, images: $images, created_at: $created_at}' > "$OUT_DIR/receipt.json"

echo "tree=$tree" >> "$GITHUB_OUTPUT"
{
  echo "### Staging receipt"
  echo
  echo "| field | value |"
  echo "|---|---|"
  echo "| repo | \`$REPO\` |"
  echo "| staging branch | \`$STAGING_BRANCH\` |"
  echo "| commit | \`$COMMIT\` |"
  echo "| tree | \`$tree\` |"
  echo "| run | $RUN_ID attempt $RUN_ATTEMPT |"
  printf '%s' "$images" | jq -r 'to_entries[] | "| image `\(.key)` | `\(.value)` |"'
} >> "$GITHUB_STEP_SUMMARY"
echo "staging receipt: $REPO $STAGING_BRANCH $COMMIT tree $tree"
printf '%s' "$images" | jq -r 'to_entries[] | "  \(.key)@\(.value)"'
