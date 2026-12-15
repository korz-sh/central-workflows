#!/usr/bin/env bash
# No AWS account id in central-workflows (security-baseline 8.1, spec sec-github GH-1).
#
# This repo is public and every org repo calls it. scripts/check-account-ids.sh fails on any 12-digit number in a
# tracked file, except the documented fake ids 000000000000 and 123456789012, and names file:line only (never the
# id). These cases prove the check can fail: each plants a commit in a throwaway repo, so the real
# history is never touched. No AWS, no network.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
CHECK="$ROOT/scripts/check-account-ids.sh"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
PASS=0 FAILN=0
ok()   { echo "ok    $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL  $1"; FAILN=$((FAILN + 1)); }
# A 12-digit number built at run time, so this file itself never holds one.
PLANT="$(printf '9%.0s' 1 2 3 4 5 6)$(printf '8%.0s' 1 2 3 4 5 6)"
GIT=(git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false)

# a new throwaway repo per case; the real tree is case 1, and its history is never touched
N=0
clone() {
  N=$((N + 1)); R="$W/r$N"
  mkdir -p "$R/.github/workflows" && "${GIT[@]}" -C "$R" init -q && printf 'base\n' > "$R/README.md"
}
commit() { "${GIT[@]}" -C "$R" add -A && "${GIT[@]}" -C "$R" commit -qm plant; }

[ -f "$CHECK" ] || { fail "scripts/check-account-ids.sh exists"; echo "$PASS passed, $FAILN failed"; exit 1; }

# 1. The current tree is clean (git grep from the spec gives no output).
OUT=$(bash "$CHECK" "$ROOT" 2>&1); RC=$?
[ "$RC" -eq 0 ] && ok "current tree has no account id" || fail "current tree rc=$RC: $OUT"

# 2. A PR that adds a comment with a non-allow-listed 12-digit number fails, naming file and line, not the id.
clone; printf 'jobs: {}\n# role in account %s\n' "$PLANT" > "$R/.github/workflows/planted.yml"; commit
OUT=$(bash "$CHECK" "$R" 2>&1); RC=$?
[ "$RC" -ne 0 ] && ok "planted account id fails the check" || fail "planted id passed: $OUT"
grep -q '\.github/workflows/planted\.yml:2' <<<"$OUT" && ok "failure names file:line" || fail "no file:line in: $OUT"
grep -q "$PLANT" <<<"$OUT" && fail "failure message prints the id" || ok "failure message does not print the id"

# 3. The same number next to an allow-listed one on the same line is still caught.
clone; printf '# 000000000000 and %s\n' "$PLANT" > "$R/notes.md"; commit
OUT=$(bash "$CHECK" "$R" 2>&1); RC=$?
[ "$RC" -ne 0 ] && grep -q 'notes\.md:1' <<<"$OUT" && ok "allow-listed id on the line does not hide a real one" \
  || fail "mixed line rc=$RC: $OUT"

# 4. The documented fake ids pass.
clone; printf '# arn:aws:iam::000000000000:role/x\n# arn:aws:iam::123456789012:role/y\n' > "$R/fake.md"; commit
OUT=$(bash "$CHECK" "$R" 2>&1); RC=$?
[ "$RC" -eq 0 ] && ok "allow-listed fake ids pass" || fail "allow-list rc=$RC: $OUT"

# 5. Only whole 12-digit numbers count: 11 or 13 digits pass; *.lock files are excluded as in the spec grep.
clone; printf '# %s1 %s\n' "$PLANT" "${PLANT:0:11}" > "$R/digits.md"; printf '%s\n' "$PLANT" > "$R/deps.lock"; commit
OUT=$(bash "$CHECK" "$R" 2>&1); RC=$?
[ "$RC" -eq 0 ] && ok "13/11-digit numbers and *.lock files pass" || fail "boundaries rc=$RC: $OUT"

# 6. A broken checkout fails loudly instead of reporting clean (git grep exit 128 is not "no match").
OUT=$(bash "$CHECK" "$W/not-a-repo" 2>&1); RC=$?
[ "$RC" -ne 0 ] && ok "not a git tree fails" || fail "not a git tree reported clean: $OUT"

echo "$PASS passed, $FAILN failed"
[ "$FAILN" -eq 0 ]
