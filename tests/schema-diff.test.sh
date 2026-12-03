#!/usr/bin/env bash
# tests/schema-diff.test.sh (db-migrations-discipline 3.1, design 6, spec db-schema-parity): the normalizer.
# Each case writes two pg_dump-shaped files and asserts the summary line and the exit code. Case 1 is the one a
# mutation of the normalizer (keeping \restrict lines) turns red.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
NORM="$HERE/../scripts/migrate/schema-diff.sh"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

# 1. Restrict keys and comment headers differ, nothing else: 0 differences (spec "Restrict keys differ").
cat > "$W/a1.sql" <<'SQL'
--
-- PostgreSQL database dump
--

\restrict aaaaKEY1
SET statement_timeout = 0;
SELECT pg_catalog.set_config('search_path', '', false);

CREATE TABLE public.t (id integer NOT NULL, u integer);

\unrestrict aaaaKEY1
SQL
cat > "$W/b1.sql" <<'SQL'
-- PostgreSQL database dump
-- Dumped by pg_dump version 17.11

\restrict bbbbKEY2
SET statement_timeout = 5000;

CREATE TABLE public.t (id integer NOT NULL, u integer);

\unrestrict bbbbKEY2
SQL
out="$(bash "$NORM" "$W/a1.sql" "$W/b1.sql")"; rc=$?
if [ "$rc" -eq 0 ] && grep -qx 'schema-diff: 0 differences' <<<"$out"; then ok "restrict keys and comment headers: 0 differences, exit 0"
else fail "restrict keys: rc=$rc out=$out"; fi

# 2. One FK is CASCADE in one dump and RESTRICT in the other (spec "A constraint differs"): reported, names the FK.
cat > "$W/a2.sql" <<'SQL'
CREATE TABLE public.p (id integer NOT NULL);
CREATE TABLE public.t (id integer NOT NULL, u integer);
ALTER TABLE ONLY public.t ADD CONSTRAINT t_u_fkey FOREIGN KEY (u) REFERENCES public.p(id) ON DELETE CASCADE;
SQL
sed 's/ON DELETE CASCADE/ON DELETE RESTRICT/' "$W/a2.sql" > "$W/b2.sql"
out="$(bash "$NORM" "$W/a2.sql" "$W/b2.sql")"; rc=$?
if [ "$rc" -eq 1 ] && grep -q 'schema-diff: [1-9][0-9]* differences' <<<"$out" && grep -q 't_u_fkey' <<<"$out"; then
  ok "CASCADE vs RESTRICT: reported, names t_u_fkey, exit 1"
else fail "cascade: rc=$rc out=$out"; fi

# 3. An index that only one side has: exactly one difference.
cat > "$W/a3.sql" <<'SQL'
CREATE TABLE public.t (id integer NOT NULL, u integer);
SQL
printf 'CREATE TABLE public.t (id integer NOT NULL, u integer);\nCREATE INDEX t_u_idx ON public.t USING btree (u);\n' > "$W/b3.sql"
out="$(bash "$NORM" "$W/a3.sql" "$W/b3.sql")"; rc=$?
if [ "$rc" -eq 1 ] && grep -qx 'schema-diff: 1 differences' <<<"$out" && grep -q 't_u_idx' <<<"$out"; then
  ok "extra index: 1 difference naming t_u_idx, exit 1"
else fail "extra index: rc=$rc out=$out"; fi

# 4. Identical dumps: 0, exit 0.
out="$(bash "$NORM" "$W/a3.sql" "$W/a3.sql")"; rc=$?
if [ "$rc" -eq 0 ] && grep -qx 'schema-diff: 0 differences' <<<"$out"; then ok "identical dumps: 0 differences"
else fail "identical: rc=$rc out=$out"; fi

# 5. Usage: two files are required.
bash "$NORM" "$W/a3.sql" >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "one argument: usage error, exit 2"; else fail "usage exit $rc"; fi

# 6. Server-stamped pg_attver (PostgreSQL writes it on ALTER COLUMN; live has it, from-zero does not): 0 differences.
#    A real column option (SET (n_distinct=...)) is still a difference, so it must not be swallowed.
cat > "$W/a6.sql" <<'SQL'
CREATE TABLE public.t (id integer NOT NULL, u integer);
SQL
cat > "$W/b6.sql" <<'SQL'
CREATE TABLE public.t (id integer NOT NULL, u integer);
ALTER TABLE ONLY public.t ALTER COLUMN u SET (pg_attver=2);
SQL
out="$(bash "$NORM" "$W/a6.sql" "$W/b6.sql")"; rc=$?
if [ "$rc" -eq 0 ] && grep -qx 'schema-diff: 0 differences' <<<"$out"; then ok "pg_attver stamp: 0 differences, exit 0"
else fail "pg_attver stamp: rc=$rc out=$out"; fi
printf 'CREATE TABLE public.t (id integer NOT NULL, u integer);\nALTER TABLE ONLY public.t ALTER COLUMN u SET (n_distinct=5);\n' > "$W/b6b.sql"
out="$(bash "$NORM" "$W/a6.sql" "$W/b6b.sql")"; rc=$?
if [ "$rc" -eq 1 ] && grep -qx 'schema-diff: 1 differences' <<<"$out" && grep -q 'n_distinct=5' <<<"$out"; then
  ok "real SET (n_distinct=...) column option: 1 difference, not swallowed"
else fail "n_distinct option swallowed or miscounted: rc=$rc out=$out"; fi

echo
[ "$fails" -eq 0 ] && echo "all schema-diff cases passed" || { echo "$fails case(s) failed"; exit 1; }
