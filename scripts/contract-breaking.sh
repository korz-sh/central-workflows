#!/usr/bin/env bash
# The breaking-change gate for a producer's committed OpenAPI document.
#
#   contract-breaking.sh [--document openapi.json]
#                        [--ignore-file openapi.breaking-allowed.txt]
#                        [--base <git rev>]
#                        [--before <sha>] [--deployed <sha>]
#
# Run from the root of the producer repo. Compares the document in the working
# tree with the one at the merge base and fails when the change removes or
# narrows something a consumer may rely on (oasdiff's ERR level).
#
# One definition, two callers: the reusable workflow
# .github/workflows/contract-breaking.yml (CI) and korz-dev's `make verify`
# (local). Both run THIS file, so they cannot disagree.
#
# Exit: 0 pass, 1 the gate failed (breaking change, or a waiver that matches
# nothing), 2 the tool could not run (download, checksum, bad input). A tooling
# failure is never reported as a pass.
#
# Deploy mode (--before / --deployed): the gate runs on the commit that reached
# the default branch, before it deploys. The base is the push's `before` sha, or
# else the sha of the last successful deploy. A `before` of all zeros (first
# push) or one that is no longer an ancestor (force push) is skipped in favour of
# `deployed`; a `deployed` that is no longer an ancestor is compared at the
# merge base. With nothing usable, it passes with a notice. Failing to LOOK UP
# those shas is the caller's to report (exit 2), never a pass.
#
# Waivers: a line in the ignore file excuses ONE reported change, in oasdiff's
# format `<METHOD> <path> <message or id>`. A line ADDED by this change that
# excuses nothing fails the gate, so a waiver cannot be added "just in case".
# Lines left over from earlier merged PRs match nothing and are inert.
set -u

# Pinned by version AND checksum. The sha256 values come from the release's own
# checksums.txt. v1.38.0 was the newest release older than two weeks at the time.
OASDIFF_VERSION=1.38.0
declare -A OASDIFF_SHA=(
  [linux_amd64]=613037fd6a1d3362a1b742d6d86c338c0eb5ab3511f4942ce3948e78720ea2da
  [linux_arm64]=a5ebb16d90f729f6b436a92d3054c11ba5633ddfb639dfdfb64b0023cd03680c
  [darwin_all]=8a85428df3b00e76e7d41c49d222533c9beec813e9cbdc8162f3a6e776604c18
)

DOC=openapi.json
IGNORE=openapi.breaking-allowed.txt
BASE=
DEPLOY=0; BEFORE=; DEPLOYED=
while [ $# -gt 0 ]; do
  case "$1" in
    --document) DOC="$2"; shift 2 ;;
    --ignore-file) IGNORE="$2"; shift 2 ;;
    --base) BASE="$2"; shift 2 ;;
    --before) BEFORE="$2"; DEPLOY=1; shift 2 ;;
    --deployed) DEPLOYED="$2"; DEPLOY=1; shift 2 ;;
    *) echo "contract-breaking: unknown argument $1" >&2; exit 2 ;;
  esac
done

die() { echo "contract-breaking: $*" >&2; exit 2; }

provision_oasdiff() {
  if [ -n "${OASDIFF:-}" ]; then return; fi   # an explicit binary, for tests
  local os arch key cache url tmp
  os=$(uname -s | tr '[:upper:]' '[:lower:]'); arch=$(uname -m)
  case "$os/$arch" in
    linux/x86_64) key=linux_amd64 ;;
    linux/aarch64|linux/arm64) key=linux_arm64 ;;
    darwin/*) key=darwin_all ;;
    *) die "no pinned oasdiff for $os/$arch" ;;
  esac
  cache="${XDG_CACHE_HOME:-$HOME/.cache}/korz/oasdiff-$OASDIFF_VERSION-$key"
  OASDIFF="$cache/oasdiff"
  if [ -x "$OASDIFF" ]; then return; fi
  url="https://github.com/oasdiff/oasdiff/releases/download/v$OASDIFF_VERSION/oasdiff_${OASDIFF_VERSION}_$key.tar.gz"
  tmp=$(mktemp -d)
  curl -fsSL --retry 3 -o "$tmp/o.tgz" "$url" || die "could not download $url"
  echo "${OASDIFF_SHA[$key]}  $tmp/o.tgz" | sha256sum -c --quiet - 2>/dev/null \
    || { [ "$os" = darwin ] && echo "${OASDIFF_SHA[$key]}  $tmp/o.tgz" | shasum -a 256 -c --quiet - ; } \
    || die "sha256 mismatch for oasdiff $OASDIFF_VERSION ($key): refusing to run it"
  mkdir -p "$cache" && tar -xzf "$tmp/o.tgz" -C "$cache" oasdiff || die "could not unpack oasdiff"
  rm -rf "$tmp"
}

# Deploy mode. Sets BASE, or exits 0 with a notice when there is nothing to compare.
resolve_deploy_base() {
  local c mb zeros=0000000000000000000000000000000000000000 skipped=
  if [ -n "$BEFORE" ] && [ "$BEFORE" != "$zeros" ]; then
    if ! git cat-file -e "$BEFORE^{commit}" 2>/dev/null; then
      skipped="before ${BEFORE:0:12} is not in this clone"
    elif git merge-base --is-ancestor "$BEFORE" HEAD; then
      BASE=$BEFORE; return
    else
      skipped="before ${BEFORE:0:12} is not an ancestor of HEAD (force push)"
    fi
    echo "contract-breaking: notice: $skipped."
  fi
  c=$DEPLOYED
  if [ -n "$c" ] && git cat-file -e "$c^{commit}" 2>/dev/null; then
    if git merge-base --is-ancestor "$c" HEAD; then BASE=$c; return; fi
    if mb=$(git merge-base "$c" HEAD); then
      echo "contract-breaking: notice: last deployed ${c:0:12} is not an ancestor of HEAD; comparing at the merge base ${mb:0:12}."
      BASE=$mb; return
    fi
  fi
  echo "contract-breaking: notice: no previous deployed commit to compare with${skipped:+ ($skipped)}; nothing to compare, passing."
  exit 0
}

resolve_base() {
  if [ -n "$BASE" ]; then return; fi
  if [ "$DEPLOY" -eq 1 ]; then resolve_deploy_base; return; fi
  local ref
  if [ -n "${GITHUB_BASE_REF:-}" ]; then
    BASE=$(git merge-base "origin/$GITHUB_BASE_REF" HEAD) \
      || die "no merge base with origin/$GITHUB_BASE_REF (checkout needs fetch-depth: 0)"
    return
  fi
  for ref in origin/HEAD origin/main origin/master; do
    if git rev-parse -q --verify "$ref" >/dev/null; then
      BASE=$(git merge-base "$ref" HEAD) && return
    fi
  done
  die "cannot resolve a base: pass --base or fetch origin"
}

# count of changes oasdiff reports for base vs head, optionally with an ignore file
count_changes() {
  local out
  if [ -n "${1:-}" ]; then
    out=$("$OASDIFF" breaking "$B" "$DOC" --format json --err-ignore "$1" 2>/dev/null)
  else
    out=$("$OASDIFF" breaking "$B" "$DOC" --format json 2>/dev/null)
  fi
  printf '%s' "$out" | grep -o '"fingerprint"' | wc -l
}

[ -f "$DOC" ] || die "$DOC not found (run from the repo root)"
git rev-parse --git-dir >/dev/null 2>&1 || die "not inside a git repository"
resolve_base

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
B="$W/base.json"
if ! git cat-file -e "$BASE:./$DOC" 2>/dev/null; then
  echo "contract-breaking: $DOC did not exist at ${BASE:0:12}: new document, nothing to compare."
  exit 0
fi
git show "$BASE:./$DOC" > "$B"
if cmp -s "$B" "$DOC"; then
  echo "contract-breaking: $DOC has no changes against ${BASE:0:12}."
  exit 0
fi

provision_oasdiff

# Lines this change adds to the ignore file (all of them when it is new).
added="$W/added.txt"; : > "$added"
if [ -f "$IGNORE" ]; then
  old="$W/old-ignore.txt"
  if git cat-file -e "$BASE:./$IGNORE" 2>/dev/null; then git show "$BASE:./$IGNORE" > "$old"; else : > "$old"; fi
  diff --old-line-format='' --unchanged-line-format='' --new-line-format='%L' "$old" "$IGNORE" \
    | grep -vE '^[[:space:]]*(#|$)' > "$added"
fi

# oasdiff does not treat `#` as a comment: a header line that quotes an example
# waiver would waive the real break. Hand it only the real lines.
ignore_args=()
if [ -f "$IGNORE" ]; then
  grep -vE '^[[:space:]]*(#|$)' "$IGNORE" > "$W/ignore.clean" || true
  ignore_args=(--err-ignore "$W/ignore.clean")
fi

"$OASDIFF" breaking "$B" "$DOC" --fail-on ERR "${ignore_args[@]}"
rc=$?
case "$rc" in
  0) ;;
  1) echo
     echo "contract-breaking: FAILED. The change above removes or narrows something a consumer may rely on."
     echo "If it is intended and the consumers are already updated, add one line per entry to $IGNORE"
     echo "(format: <METHOD> <path> <message>) naming the consumers updated, in this same PR."
     exit 1 ;;
  *) die "oasdiff failed to run (exit $rc)" ;;
esac

# A waiver this change adds must excuse something this change introduces.
if [ -s "$added" ]; then
  total=$(count_changes)
  stale=0
  while IFS= read -r line; do
    printf '%s\n' "$line" > "$W/one.txt"
    if [ "$(count_changes "$W/one.txt")" -ge "$total" ]; then
      echo "contract-breaking: FAILED. This waiver excuses no change in this PR: $line" >&2
      stale=1
    fi
  done < "$added"
  [ "$stale" -eq 0 ] || exit 1
  echo "contract-breaking: $(wc -l < "$added" | tr -d ' ') waiver(s) added by this change, all matched (waived)."
fi
exit 0
