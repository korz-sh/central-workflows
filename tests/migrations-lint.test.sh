#!/usr/bin/env bash
# tests/migrations-lint.test.sh (db-migrations-discipline 2.1, design 5): one throwaway git repo per fixture case
# under tests/fixtures/migrations-lint/<case>/. The repo gets the base/ files as a base commit, then the pr/ files
# (and the names listed in delete/) as the PR commit. The lint runs against that range. `expect` line 1 is pass or
# fail; for fail, line 2 must appear in the lint output. A pass must exit 0, a fail must exit 1.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
LINT="$HERE/../scripts/migrate/lint.py"
FIX="$HERE/fixtures/migrations-lint"
fails=0; cases=0

for c in "$FIX"/*/; do
  c="${c%/}"; name="$(basename "$c")"; cases=$((cases + 1))
  want="$(sed -n 1p "$c/expect")"; text="$(sed -n 2p "$c/expect")"
  W="$(mktemp -d)"
  if ! (
    cd "$W" && git init -q && git config user.email test@example.invalid && git config user.name test &&
    mkdir migrations && cp -R "$c/base/." migrations/ && git add -A && git commit -qm base
  ); then echo "FAIL  $name: fixture setup"; fails=$((fails + 1)); rm -rf "$W"; continue; fi
  base="$(cd "$W" && git rev-parse HEAD)"
  (
    cd "$W"
    if [ -d "$c/pr" ]; then cp -R "$c/pr/." migrations/; fi
    if [ -f "$c/delete" ]; then while IFS= read -r f; do git rm -q "migrations/$f"; done < "$c/delete"; fi
    git add -A && git commit -qm pr
  )
  out="$(cd "$W" && python3 "$LINT" --base "$base" --dir migrations 2>&1)"; rc=$?
  rm -rf "$W"

  if [ "$want" = pass ]; then
    if [ "$rc" -eq 0 ]; then echo "ok    $name: passes"; else echo "FAIL  $name: expected pass, exit $rc: $out"; fails=$((fails + 1)); fi
  else
    if [ "$rc" -eq 1 ] && grep -qF -- "$text" <<<"$out"; then echo "ok    $name: fails with '$text'"
    else echo "FAIL  $name: expected exit 1 with '$text', got exit $rc: $out"; fails=$((fails + 1)); fi
  fi
done

echo
[ "$fails" -eq 0 ] && echo "all $cases migrations-lint cases passed" || { echo "$fails of $cases migrations-lint case(s) failed"; exit 1; }
