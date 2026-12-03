#!/usr/bin/env bash
# tests/migrate-runner.test.sh (db-migrations-discipline 1.1, design section 4): cases R1-R12 for
# scripts/migrate/migrate.sh, each against a real Postgres started here. Every case asserts a positive fact
# (the exact resulting state and the output it must print), so an absent runner fails every case instead of
# passing vacuously. Each case gets its own database.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
RUNNER="$HERE/../scripts/migrate/migrate.sh"
IMAGE="${PG_IMAGE:-public.ecr.aws/docker/library/postgres:17-alpine}"
PG="korz-migrate-test-$$-$RANDOM"
PW="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
W="$(mktemp -d)"
fails=0
ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }
cleanup() { docker rm -f "$PG" >/dev/null 2>&1; rm -rf "$W"; }
trap cleanup EXIT

docker run -d --name "$PG" -e POSTGRES_PASSWORD="$PW" "$IMAGE" >/dev/null || { echo "FAIL  cannot start $IMAGE"; exit 1; }
# Bounded readiness (30 s). The official image starts a temporary server first, so require two successes.
ready=0
for _ in $(seq 1 30); do
  if docker exec "$PG" psql -U postgres -tAqc 'select 1' >/dev/null 2>&1; then ready=$((ready + 1)); [ "$ready" -ge 2 ] && break; sleep 1; else ready=0; sleep 1; fi
done
[ "$ready" -ge 2 ] || { echo "FAIL  Postgres not ready after 30 s"; exit 1; }

psqlq()  { docker exec -i "$PG" psql -U postgres -d "$1" -v ON_ERROR_STOP=1 -tAX -c "$2"; }
newdb()  { docker exec "$PG" psql -U postgres -qc "CREATE DATABASE $1" && psqlq "$1" 'CREATE TABLE probe(n int)' >/dev/null; }
hist()   { psqlq "$1" 'SELECT count(*) FROM __mig_migrations_history' 2>/dev/null || echo NA; }
probe()  { psqlq "$1" 'SELECT count(*) FROM probe'; }
exists() { psqlq "$1" "SELECT coalesce(to_regclass('$2')::text, '')"; }   # empty when absent
sha()    { sha256sum "$1" | cut -d' ' -f1; }

# mig <dir> <file> <content>: write one migration file.
mig() { mkdir -p "$1"; printf '%s' "$3" > "$1/$2"; }

# runraw <db> <dir> [args]: the runner against <db>; stdout+stderr to stdout, exit status returned.
runraw() { local db="$1" dir="$2"; shift 2
  MIGRATE_PSQL="docker exec -i $PG psql -U postgres" DATABASE_URL="dbname=$db" \
    bash "$RUNNER" --service mig --dir "$dir" "$@" 2>&1; }
# runmig: same, sets RC and OUT.
runmig() { OUT="$(runraw "$@")"; RC=$?; }

# ---- R1 from zero ----
D=r1; newdb $D; M="$W/r1"
mig "$M" 001_a.sql $'CREATE TABLE a(x int);\nINSERT INTO probe VALUES (1);\n'
mig "$M" 002_b.sql $'CREATE TABLE b(x int);\n'
runmig $D "$M"
got="$(psqlq $D "SELECT \"MigrationId\"||' '||checksum||' '||(applied_at IS NOT NULL)||' '||(applied_by IS NOT NULL)||' '||(execution_ms IS NOT NULL)||' '||\"ProductVersion\" FROM __mig_migrations_history ORDER BY 1")"
want="001_a $(sha "$M/001_a.sql") true true true korz-migrate
002_b $(sha "$M/002_b.sql") true true true korz-migrate"
if [ "$RC" -eq 0 ] && [ "$got" = "$want" ] && [ "$(probe $D)" = 1 ] && grep -q 'applied=2 pending=0 total=2' <<<"$OUT"; then
  ok "R1 from zero: 2 rows with checksum, applied_at/by, execution_ms"
else fail "R1 rc=$RC rows=[$got] probe=$(probe $D) out=$OUT"; fi

# ---- R2 re-run ----
runmig $D "$M"
if [ "$RC" -eq 0 ] && grep -q 'applied=0 pending=0 total=2' <<<"$OUT" && [ "$(probe $D)" = 1 ]; then
  ok "R2 re-run: pending=0, nothing executed"
else fail "R2 rc=$RC probe=$(probe $D) out=$OUT"; fi

# ---- R3 edited applied file ----
D=r3; newdb $D; M="$W/r3"
mig "$M" 001_a.sql $'CREATE TABLE a(x int);\n'
runmig $D "$M"; [ "$RC" -eq 0 ] || fail "R3 setup rc=$RC $OUT"
printf -- '-- edited after apply\n' >> "$M/001_a.sql"
mig "$M" 002_c.sql $'CREATE TABLE c(x int);\n'
runmig $D "$M"
if [ "$RC" -ne 0 ] && grep -q '001_a (checksum mismatch)' <<<"$OUT" && [ -z "$(exists $D c)" ] && [ "$(hist $D)" = 1 ]; then
  ok "R3 edited applied file: refused, names 001_a, new file not applied"
else fail "R3 rc=$RC out=$OUT"; fi

# ---- R4 applied file deleted ----
D=r4; newdb $D; M="$W/r4"
mig "$M" 001_a.sql $'CREATE TABLE a(x int);\n'
mig "$M" 002_b.sql $'CREATE TABLE b(x int);\n'
runmig $D "$M"; [ "$RC" -eq 0 ] || fail "R4 setup rc=$RC $OUT"
rm "$M/001_a.sql"
runmig $D "$M"
if [ "$RC" -ne 0 ] && grep -q '001_a (applied, file missing)' <<<"$OUT" && [ "$(hist $D)" = 2 ]; then
  ok "R4 applied file deleted: refused, names 001_a, history untouched"
else fail "R4 rc=$RC out=$OUT"; fi

# ---- R5 concurrent runs ----
D=r5; newdb $D; M="$W/r5"
mig "$M" 001_slow.sql $'SELECT pg_sleep(2);\nINSERT INTO probe VALUES (1);\n'
runraw $D "$M" > "$W/o5a" 2>&1 & p1=$!
runraw $D "$M" > "$W/o5b" 2>&1 & p2=$!
wait $p1; r1=$?; wait $p2; r2=$?
if [ "$r1" -eq 0 ] && [ "$r2" -eq 0 ] && [ "$(probe $D)" = 1 ] && [ "$(hist $D)" = 1 ]; then
  ok "R5 concurrent runs: both exit 0, executed once, one history row"
else fail "R5 rc=$r1/$r2 probe=$(probe $D) hist=$(hist $D)"; fi

# ---- R6 failing file ----
D=r6; newdb $D; M="$W/r6"
mig "$M" 001_a.sql $'CREATE TABLE a(x int);\n'
mig "$M" 002_bad.sql $'CREATE TABLE b(x int);\nSELECT 1/0;\n'
mig "$M" 003_c.sql $'CREATE TABLE c(x int);\n'
runmig $D "$M"
if [ "$RC" -ne 0 ] && [ "$(hist $D)" = 1 ] && [ -n "$(exists $D a)" ] && [ -z "$(exists $D b)" ] && [ -z "$(exists $D c)" ]; then
  ok "R6 failing file: 001 kept, 002 rolled back alone, 003 not run"
else fail "R6 rc=$RC hist=$(hist $D) out=$OUT"; fi
mig "$M" 002_bad.sql $'CREATE TABLE b(x int);\n'
runmig $D "$M"
if [ "$RC" -eq 0 ] && [ "$(hist $D)" = 3 ] && [ -n "$(exists $D b)" ] && [ -n "$(exists $D c)" ]; then
  ok "R6 fixed re-run applies 002 and 003"
else fail "R6 fixed rc=$RC hist=$(hist $D) out=$OUT"; fi

# ---- R7 no-transaction marker ----
D=r7a; newdb $D; M="$W/r7a"
mig "$M" 001_a.sql $'CREATE TABLE a(x int);\n'
mig "$M" 002_idx.sql $'CREATE INDEX CONCURRENTLY ia ON a(x);\n'
runmig $D "$M"
if [ "$RC" -ne 0 ] && [ "$(hist $D)" = 1 ] && [ -z "$(exists $D ia)" ]; then
  ok "R7 CONCURRENTLY without marker: fails inside the transaction, not recorded"
else fail "R7a rc=$RC hist=$(hist $D) out=$OUT"; fi
D=r7b; newdb $D; M="$W/r7b"
mig "$M" 001_a.sql $'CREATE TABLE a(x int);\n'
mig "$M" 002_idx.sql $'-- migrate:no-transaction\nCREATE INDEX CONCURRENTLY ia ON a(x);\n'
runmig $D "$M"
valid="$(psqlq $D "SELECT indisvalid FROM pg_index WHERE indexrelid = 'ia'::regclass" 2>/dev/null)"
if [ "$RC" -eq 0 ] && [ "$(hist $D)" = 2 ] && [ "$valid" = t ]; then
  ok "R7 CONCURRENTLY with marker: valid index, recorded"
else fail "R7b rc=$RC hist=$(hist $D) valid=$valid out=$OUT"; fi

# ---- R8 lock timeout ----
D=r8; newdb $D; M="$W/r8"
psqlq $D 'CREATE TABLE lk(x int)' >/dev/null
mig "$M" 001_lk.sql $'ALTER TABLE lk ADD COLUMN y int;\n'
docker exec -d "$PG" psql -U postgres -d $D -qc 'BEGIN; LOCK TABLE lk IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(20); COMMIT;'
sleep 2
t0=$(date +%s)
MIGRATE_LOCK_TIMEOUT=1s runmig $D "$M"
elapsed=$(( $(date +%s) - t0 ))
if [ "$RC" -ne 0 ] && [ "$elapsed" -lt 10 ] && [ "$(hist $D)" = 0 ]; then
  ok "R8 lock timeout: failed in ${elapsed}s, not recorded"
else fail "R8 rc=$RC elapsed=${elapsed}s hist=$(hist $D) out=$OUT"; fi

# ---- R9 adopt a v1 history table ----
D=r9; newdb $D; M="$W/r9"
psqlq $D 'CREATE TABLE __mig_migrations_history ("MigrationId" varchar(150) NOT NULL, "ProductVersion" varchar(32) NOT NULL, CONSTRAINT "PK___mig_migrations_history" PRIMARY KEY ("MigrationId"))' >/dev/null
for i in 1 2 3 4 5 6 7 8 9; do
  id="00${i}_m$i"
  psqlq $D "INSERT INTO __mig_migrations_history VALUES ('$id', '1.0')" >/dev/null
  mig "$M" "$id.sql" 'INSERT INTO probe VALUES (1);
'
done
runmig $D "$M"
cols="$(psqlq $D "SELECT count(*) FROM information_schema.columns WHERE table_name = '__mig_migrations_history' AND column_name IN ('checksum','applied_at','applied_by','execution_ms')")"
nulls="$(psqlq $D 'SELECT count(*) FROM __mig_migrations_history WHERE checksum IS NULL')"
adopted="$(grep -c '^adopted ' <<<"$OUT")"
if [ "$RC" -eq 0 ] && [ "$adopted" = 9 ] && [ "$cols" = 4 ] && [ "$nulls" = 0 ] && [ "$(probe $D)" = 0 ] && grep -q 'applied=0 pending=0 total=9' <<<"$OUT"; then
  ok "R9 adopt v1: 9 adopted, 4 columns added, nothing executed"
else fail "R9 rc=$RC adopted=$adopted cols=$cols nulls=$nulls probe=$(probe $D) out=$OUT"; fi

# ---- R10 baseline ----
D=r10; newdb $D; M="$W/r10"
psqlq $D 'CREATE TABLE users(x int)' >/dev/null
mig "$M" 001_a.sql 'INSERT INTO probe VALUES (1);
'
mig "$M" 002_b.sql 'INSERT INTO probe VALUES (1);
'
mig "$M" 003_c.sql 'INSERT INTO probe VALUES (1);
'
runmig $D "$M" --baseline 003_c
bl="$(psqlq $D "SELECT count(*) FROM __mig_migrations_history WHERE \"ProductVersion\" = 'baseline'")"
if [ "$RC" -eq 0 ] && [ "$bl" = 3 ] && [ "$(probe $D)" = 0 ]; then
  ok "R10 baseline on live-like DB: 3 rows marked baseline, nothing executed"
else fail "R10 rc=$RC baseline_rows=$bl probe=$(probe $D) out=$OUT"; fi
runmig $D "$M"
if [ "$RC" -eq 0 ] && grep -q 'applied=0 pending=0 total=3' <<<"$OUT"; then
  ok "R10 next run after baseline: pending=0"
else fail "R10 next rc=$RC out=$OUT"; fi
docker exec "$PG" psql -U postgres -qc 'CREATE DATABASE r10e'
runmig r10e "$M" --baseline 003_c
if [ "$RC" -eq 3 ] && [ -z "$(exists r10e __mig_migrations_history)" ]; then
  ok "R10 baseline on empty database: refused, no history table created"
else fail "R10 empty-db guard rc=$RC out=$OUT"; fi

# ---- R11 dry run ----
D=r11; newdb $D; M="$W/r11"
mig "$M" 001_a.sql $'CREATE TABLE a(x int);\n'
runmig $D "$M" --dry-run
if [ "$RC" -eq 0 ] && grep -q 'pending 001_a' <<<"$OUT" && [ -z "$(exists $D a)" ] && [ -z "$(exists $D __mig_migrations_history)" ]; then
  ok "R11 dry run: reports pending, applies nothing"
else fail "R11 rc=$RC out=$OUT"; fi

# ---- R13 dry run after a partial apply: the summary counts what the per-file lines say ----
D=r13; newdb $D; M="$W/r13"
mig "$M" 001_a.sql $'CREATE TABLE a(x int);\n'
runmig $D "$M"; [ "$RC" -eq 0 ] || fail "R13 setup rc=$RC $OUT"
mig "$M" 002_b.sql $'CREATE TABLE b(x int);\n'
runmig $D "$M" --dry-run
if [ "$RC" -eq 0 ] && grep -qx 'dry-run applied 001_a' <<<"$OUT" && grep -qx 'dry-run pending 002_b' <<<"$OUT" \
  && grep -q 'applied=1 pending=1 total=1' <<<"$OUT" && [ -z "$(exists $D b)" ]; then
  ok "R13 dry run after partial apply: summary says applied=1 pending=1 total=1, nothing applied"
else fail "R13 rc=$RC out=$OUT"; fi

# ---- R12 psql meta-command ----
D=r12; newdb $D; M="$W/r12"
mig "$M" 001_a.sql $'CREATE TABLE a(x int);\n\\! true\n'
runmig $D "$M"
if [ "$RC" -eq 2 ] && [ -z "$(exists $D a)" ] && [ -z "$(exists $D __mig_migrations_history)" ]; then
  ok "R12 psql meta-command: refused before connecting, nothing run"
else fail "R12 rc=$RC out=$OUT"; fi

echo
[ "$fails" -eq 0 ] && echo "all migrate-runner cases passed" || { echo "$fails case(s) failed"; exit 1; }
