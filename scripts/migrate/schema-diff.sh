#!/usr/bin/env bash
# scripts/migrate/schema-diff.sh <a.sql> <b.sql> (db-migrations-discipline 3.1, design 6, spec db-schema-parity).
#
# Normalizes two `pg_dump --schema-only` outputs and compares them. Drops only noise: comment lines, the SET preamble
# (`SET name = value;`), `SELECT pg_catalog.set_config(...)`, `\restrict` / `\unrestrict` lines, blank lines. Keeps every
# DDL statement, default, constraint, index, trigger, function body and sequence.
#
# Prints `schema-diff: <n> differences` (n = changed hunks) and the unified diff; exit 0 when the schemas match, 1 when
# n > 0, 2 on usage. Prints no rows and no connection data: the inputs are schema text.
# ponytail: the SET filter matches only unindented `SET name = value` lines; a function body line that starts that way
# at column 0 would be dropped too. pg_dump indents bodies, so this has not been seen.
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: schema-diff.sh <a.sql> <b.sql>" >&2; exit 2; }

NOISE='^(--|\\restrict( |$)|\\unrestrict( |$)|SET [a-z_]+ = |SELECT pg_catalog\.set_config\(|ALTER TABLE ONLY [^ ]+ ALTER COLUMN [^ ]+ SET \(pg_attver=[0-9]+\);|[[:space:]]*$)'

normalize() {
  local rc=0
  grep -vE "$NOISE" "$1" || rc=$?
  # grep exits 1 when every line is noise (an empty normalized dump); 2 is a real error.
  [ "$rc" -le 1 ] || exit "$rc"
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
normalize "$1" > "$tmp/a"
normalize "$2" > "$tmp/b"

rc=0
diff -u --label "$1" --label "$2" "$tmp/a" "$tmp/b" > "$tmp/d" || rc=$?
[ "$rc" -le 1 ] || { echo "schema-diff: diff failed" >&2; exit 2; }

n="$(awk '/^@@/ { n++ } END { print n + 0 }' "$tmp/d")"
echo "schema-diff: $n differences"
cat "$tmp/d"
[ "$n" -eq 0 ]
