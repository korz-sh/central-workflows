#!/usr/bin/env bash
# scripts/migrate/migrate.sh (db-migrations-discipline 1.2, design section 2): the one migration runner for every
# korz service. The service keeps only its migrations/; this file travels with the reusable workflow (db-migrate.yml).
#
# Usage: migrate.sh --service <name> [--dir migrations] [--dry-run | --baseline <id>]
# Env:   DATABASE_URL (libpq keyword string or URL, required), PGPASSWORD (libpq, optional),
#        MIGRATE_PSQL (default "psql", word-split), MIGRATE_ACTOR (default "local"),
#        MIGRATE_LOCK_TIMEOUT (5s), MIGRATE_STATEMENT_TIMEOUT (10min), MIGRATE_ADVISORY_WAIT (15min).
# Exit:  0 ok; 2 usage, or refused before connecting; psql's code (3) on any SQL error, validation included.
#
# One psql session per run. The session advisory lock is the first thing that touches state; validation, adoption
# and the per-file "is it pending" decision all happen after it, inside the same session.
set -euo pipefail

die() { echo "migrate: $*" >&2; exit 2; }

svc=""; dir="migrations"; dry=0; baseline=""
while [ $# -gt 0 ]; do
  case "$1" in
    --service) [ $# -ge 2 ] || die "--service needs a name"; svc="$2"; shift 2 ;;
    --dir) [ $# -ge 2 ] || die "--dir needs a path"; dir="$2"; shift 2 ;;
    --dry-run) dry=1; shift ;;
    --baseline) [ $# -ge 2 ] && [ -n "$2" ] || die "--baseline needs a file id"; baseline="$2"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
if [ "$dry" = 1 ] && [ -n "$baseline" ]; then die "--dry-run and --baseline are exclusive"; fi
mode=run
[ "$dry" = 1 ] && mode=dry
[ -n "$baseline" ] && mode=baseline

[[ "$svc" =~ ^[a-z]+$ ]] || die "--service must match ^[a-z]+\$"
[ -n "${DATABASE_URL:-}" ] || die "DATABASE_URL is required"
dur_re='^[0-9]+(ms|s|min|h)$'
lock_t="${MIGRATE_LOCK_TIMEOUT:-5s}"
stmt_default="${MIGRATE_STATEMENT_TIMEOUT:-10min}"
adv_t="${MIGRATE_ADVISORY_WAIT:-15min}"
for v in "$lock_t" "$stmt_default" "$adv_t"; do
  [[ "$v" =~ $dur_re ]] || die "timeout value must match ^[0-9]+(ms|s|min|h)\$"
done
actor="${MIGRATE_ACTOR:-local}"

# ---- files: read everything and refuse before connecting ----
export LC_ALL=C
[ -d "$dir" ] || die "no directory: $dir"
ids=(); paths=(); sums=(); stmts=(); nts=()
for f in "$dir"/*.sql; do
  [ -f "$f" ] || continue
  id="${f##*/}"; id="${id%.sql}"
  [[ "$id" =~ ^[0-9A-Za-z_]+$ ]] || die "file id must match ^[0-9A-Za-z_]+\$: $f"
  if grep -qE '^[[:space:]]*\\' "$f"; then
    die "$f: a line starts with a psql meta-command (backslash); refused before connecting"
  fi
  nt=0
  if [ "$(head -n1 "$f")" = "-- migrate:no-transaction" ]; then nt=1; fi
  st="$stmt_default"
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "$line" in
      "-- migrate:statement-timeout "*)
        st="${line#-- migrate:statement-timeout }"
        [[ "$st" =~ $dur_re ]] || die "$f: statement-timeout header must match ^[0-9]+(ms|s|min|h)\$" ;;
    esac
    case "$line" in --*) ;; *) break ;; esac
  done < "$f"
  ids+=("$id"); paths+=("$f"); sums+=("$(sha256sum "$f" | cut -d' ' -f1)"); stmts+=("$st"); nts+=("$nt")
done
[ "${#ids[@]}" -gt 0 ] || die "no *.sql files in $dir"

if [ "$mode" = baseline ]; then
  found=0
  for id in "${ids[@]}"; do [ "$id" = "$baseline" ] && found=1; done
  [ "$found" = 1 ] || die "--baseline $baseline is not a file id"
fi

read -r -a psql_cmd <<< "${MIGRATE_PSQL:-psql}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
sql="$tmp/run.sql"

# tpl: static SQL with @SVC@ replaced by the (validated) service name.
tpl() { sed "s/@SVC@/$svc/g"; }

{
  printf "SET client_min_messages = warning;\n"
  printf "SET lock_timeout = '%s';\n" "$adv_t"
  tpl <<'SQL'
DO $$ BEGIN PERFORM pg_advisory_lock(hashtext('korz-migrate:@SVC@')); END $$;
SQL
  printf "SET lock_timeout = '%s';\n" "$lock_t"
  if [ "$mode" != run ]; then echo "BEGIN;"; fi

  if [ "$mode" = baseline ]; then
    tpl <<'SQL'
DO $$ BEGIN
  IF to_regclass('"__@SVC@_migrations_history"') IS NOT NULL THEN
    IF EXISTS (SELECT 1 FROM "__@SVC@_migrations_history") THEN
      RAISE EXCEPTION 'korz-migrate @SVC@: history has rows; baseline refused';
    END IF;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename NOT LIKE '\_\_%') THEN
    RAISE EXCEPTION 'korz-migrate @SVC@: no application tables in public; baseline refused (empty database)';
  END IF;
END $$;
SQL
  fi

  tpl <<'SQL'
CREATE TABLE IF NOT EXISTS "__@SVC@_migrations_history" (
  "MigrationId" varchar(150) NOT NULL,
  "ProductVersion" varchar(32) NOT NULL,
  CONSTRAINT "PK___@SVC@_migrations_history" PRIMARY KEY ("MigrationId"));
ALTER TABLE "__@SVC@_migrations_history"
  ADD COLUMN IF NOT EXISTS checksum text,
  ADD COLUMN IF NOT EXISTS applied_at timestamptz DEFAULT now(),
  ADD COLUMN IF NOT EXISTS applied_by text,
  ADD COLUMN IF NOT EXISTS execution_ms integer;
CREATE TEMP TABLE korz_mig_files (id text PRIMARY KEY, checksum text NOT NULL);
CREATE TEMP TABLE korz_mig_done (id text);
SQL

  printf "INSERT INTO korz_mig_files VALUES"
  for i in "${!ids[@]}"; do
    if [ "$i" -eq 0 ]; then sep=" "; else sep=","; fi
    printf "%s('%s', '%s')" "$sep" "${ids[$i]}" "${sums[$i]}"
  done
  printf ";\n"

  if [ "$mode" = run ]; then
    tpl <<'SQL'
DO $$ DECLARE bad text; BEGIN
  SELECT string_agg(h."MigrationId" || CASE WHEN f.id IS NULL THEN ' (applied, file missing)' ELSE ' (checksum mismatch)' END, ', ')
    INTO bad
    FROM "__@SVC@_migrations_history" h LEFT JOIN korz_mig_files f ON f.id = h."MigrationId"
   WHERE f.id IS NULL OR (h.checksum IS NOT NULL AND h.checksum <> f.checksum);
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'korz-migrate @SVC@: %', bad; END IF;
END $$;
UPDATE "__@SVC@_migrations_history" h SET checksum = f.checksum
  FROM korz_mig_files f WHERE f.id = h."MigrationId" AND h.checksum IS NULL
  RETURNING 'adopted ' || h."MigrationId";
SQL
    for i in "${!ids[@]}"; do
      id="${ids[$i]}"; sum="${sums[$i]}"; st="${stmts[$i]}"; nt="${nts[$i]}"
      printf "SELECT NOT EXISTS (SELECT 1 FROM \"__%s_migrations_history\" WHERE \"MigrationId\" = '%s') AS korz_mig_pending \\gset\n" "$svc" "$id"
      printf '\\if :korz_mig_pending\n'
      printf '\\echo korz-migrate %s: applying %s\n' "$svc" "$id"
      if [ "$nt" = 1 ]; then
        printf "SET statement_timeout = '%s';\n" "$st"
      else
        printf "BEGIN;\nSET LOCAL statement_timeout = '%s';\n" "$st"
      fi
      printf 'SELECT extract(epoch FROM clock_timestamp()) AS korz_mig_t0 \\gset\n'
      cat "${paths[$i]}"; printf '\n'
      printf "INSERT INTO \"__%s_migrations_history\" (\"MigrationId\", \"ProductVersion\", checksum, applied_at, applied_by, execution_ms) VALUES ('%s', 'korz-migrate', '%s', now(), current_user || ' ' || :'korz_mig_actor', ((extract(epoch FROM clock_timestamp()) - :korz_mig_t0) * 1000)::int);\n" "$svc" "$id" "$sum"
      printf "INSERT INTO korz_mig_done VALUES ('%s');\n" "$id"
      if [ "$nt" = 1 ]; then
        printf "RESET statement_timeout;\n"
      else
        printf "COMMIT;\n"
      fi
      printf '\\endif\n'
    done
  fi

  if [ "$mode" = dry ]; then
    for i in "${!ids[@]}"; do
      printf "SELECT 'dry-run ' || CASE WHEN h.\"MigrationId\" IS NULL THEN 'pending' WHEN h.checksum IS NULL THEN 'adopt' WHEN h.checksum <> '%s' THEN 'MISMATCH' ELSE 'applied' END || ' %s' FROM (SELECT 1) s LEFT JOIN \"__%s_migrations_history\" h ON h.\"MigrationId\" = '%s';\n" \
        "${sums[$i]}" "${ids[$i]}" "$svc" "${ids[$i]}"
    done
    tpl <<'SQL'
SELECT 'dry-run missing ' || "MigrationId" FROM "__@SVC@_migrations_history" WHERE "MigrationId" NOT IN (SELECT id FROM korz_mig_files);
SQL
  fi

  if [ "$mode" = baseline ]; then
    printf "INSERT INTO \"__%s_migrations_history\" (\"MigrationId\", \"ProductVersion\", checksum, applied_at, applied_by, execution_ms) VALUES\n" "$svc"
    first=1
    for i in "${!ids[@]}"; do
      if ! [[ "${ids[$i]}" < "$baseline" || "${ids[$i]}" = "$baseline" ]]; then continue; fi
      if [ "$first" = 1 ]; then sep=" "; first=0; else sep=","; fi
      printf "%s('%s', 'baseline', '%s', now(), current_user || ' ' || :'korz_mig_actor', 0)\n" "$sep" "${ids[$i]}" "${sums[$i]}"
    done
    printf ";\n"
  fi

  if [ "$mode" = dry ]; then
    # A dry run executes nothing, so korz_mig_done is empty: count the files the per-file lines call applied
    # (history row with the file's checksum), not the ones this run executed.
    tpl <<'SQL'
SELECT 'korz-migrate @SVC@: applied=' || (SELECT count(*) FROM korz_mig_files f JOIN "__@SVC@_migrations_history" h ON h."MigrationId" = f.id AND h.checksum = f.checksum) || ' pending=' || (SELECT count(*) FROM korz_mig_files f WHERE NOT EXISTS (SELECT 1 FROM "__@SVC@_migrations_history" h WHERE h."MigrationId" = f.id)) || ' total=' || (SELECT count(*) FROM "__@SVC@_migrations_history");
SQL
    echo "ROLLBACK;"
  else
    tpl <<'SQL'
SELECT 'korz-migrate @SVC@: applied=' || (SELECT count(*) FROM korz_mig_done) || ' pending=' || (SELECT count(*) FROM korz_mig_files f WHERE NOT EXISTS (SELECT 1 FROM "__@SVC@_migrations_history" h WHERE h."MigrationId" = f.id)) || ' total=' || (SELECT count(*) FROM "__@SVC@_migrations_history");
SQL
  fi
  if [ "$mode" = baseline ]; then echo "COMMIT;"; fi
} > "$sql"

# One session. ON_ERROR_STOP makes any SQL error exit 3 (validation raises included); the open transaction rolls back
# and the session lock releases when psql exits.
"${psql_cmd[@]}" -X -q -t -A -v ON_ERROR_STOP=1 -v "korz_mig_actor=$actor" "$DATABASE_URL" < "$sql"
