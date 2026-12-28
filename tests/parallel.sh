#!/usr/bin/env bash
# Run as a non-root user with PostgreSQL 18+ initdb, pg_ctl and psql on PATH.
# Usage: bash tests/parallel.sh. No database URL, existing cluster or TCP port needed.
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
for tool in initdb pg_ctl psql; do
  command -v "$tool" >/dev/null || { echo "Missing $tool on PATH" >&2; exit 1; }
done

# Give both clients the same private Unix socket. Discard inherited libpq
# settings (especially PGHOSTADDR and PGSERVICE) and ignore startup files.
work=$(mktemp -d /tmp/cairn-pg.XXXXXXXX)
cleanup() {
  if [[ -f "$work/data/postmaster.pid" ]]; then
    pg_ctl -D "$work/data" -m fast -w stop >/dev/null || return 1
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
initdb -D "$work/data" -U tester -A trust --no-sync --no-locale -E UTF8 >/dev/null
if (( $(<"$work/data/PG_VERSION") < 18 )); then
  echo "PostgreSQL 18 or newer required" >&2
  exit 1
fi
pg_ctl -D "$work/data" -o "-h '' -k $work -p 5432" -w start >/dev/null
client=(env -i "PATH=$PATH" "HOME=$work" "PGHOST=$work" PGPORT=5432
        PGUSER=tester PGDATABASE=postgres psql -X -qw -v ON_ERROR_STOP=1)

# Each regression file checks its own API version. Run it before upgrading again.
for version in 0{01..21}; do
  for directory in migrations tests; do
    files=("$directory"/"${version}"_*.sql)
    if [[ ${#files[@]} != 1 || ! -f "${files[0]}" ]]; then
      echo "Expected exactly one $directory/${version}_*.sql" >&2
      exit 1
    fi
    echo "Running ${files[0]}"
    "${client[@]}" -f "${files[0]}"
  done
done

# The previous suites also exercise the current API. Substitute only their
# version assertion in the pipeline, leaving the original test files intact.
for test in tests/00[1-9]_*.sql tests/01[0123456789]_*.sql tests/020_*.sql; do
  echo "Regression on API 21: $test"
  sed -E 's/(api_version FROM cairn\.(start_context|instant_start)\))<>(20|1[0-9]|[2-9])/\1<>21/g; s/(api_version FROM cairn\.start_context\)) IS DISTINCT FROM 7/\1 IS DISTINCT FROM 21/g' "$test" | "${client[@]}"
done

# Session A starts first. Its synchronous child B creates and commits the
# campaign before A reads it. This forces an older transaction timestamp
# for the later action, without relying on a sleep or scheduler timing.
"${client[@]}" <<'SQL'
BEGIN ISOLATION LEVEL READ COMMITTED;
\! psql -X -qw -v ON_ERROR_STOP=1 -c "SELECT cairn.create_campaign(gen_random_uuid(),'Timestamp regression','Hero',1,1,0,'Start')" >/dev/null
SELECT id FROM cairn.campaigns WHERE name='Timestamp regression'
  AND version=0 AND created_at > transaction_timestamp() \gset
SELECT cairn.act(:'id',0,gen_random_uuid(),'scene','Later') AS action \gset
COMMIT;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM cairn.campaigns c
    JOIN cairn.events e0 ON e0.campaign_id=c.id AND e0.version=0
    JOIN cairn.events e1 ON e1.campaign_id=c.id AND e1.version=1
    WHERE c.name='Timestamp regression' AND c.version=1 AND c.scene='Later'
      AND c.updated_at > c.created_at AND e1.created_at > e0.created_at
      AND c.created_at = e0.created_at AND c.updated_at = e1.created_at
  ) THEN
    RAISE EXCEPTION 'Missing committed action or reversed campaign/event timestamps';
  END IF;
END $$;
SQL
echo 'Passed migrations and tests 001–021 and the two-session timestamp regression.'
