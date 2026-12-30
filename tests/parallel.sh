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
for version in 0{01..25}; do
  for directory in migrations tests; do
    files=("$directory"/"${version}"_*.sql)
    if [[ ${#files[@]} != 1 || ! -f "${files[0]}" ]]; then
      echo "Expected exactly one $directory/${version}_*.sql" >&2
      exit 1
    fi
    echo "Running ${files[0]}"
    "${client[@]}" -f "${files[0]}"
  done
  if [[ "$version" == 022 ]]; then
    # Carry a populated game, a receipt and a pending offer across subsequent upgrades.
    "${client[@]}" <<'SQL'
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; a jsonb;
BEGIN
  PERFORM cairn.create_campaign(cid,'Upgrade fixture','Mara',1,1,0,'Square');
  PERFORM cairn.play(cid,0,'location_add','Square','{"key":"a","name":"Square","description":"Plaza"}');
  PERFORM cairn.play(cid,1,'travel','Arrive','{"to":"a"}');
  PERFORM cairn.play(cid,2,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  PERFORM cairn.play(cid,3,'shop_offer','Food','{"npc":"ada","product":"supplies","quantity":2}');
  q:=cairn.preview(cid,4,'buy','{"npc":"ada","product":"supplies","quantity":1}');
  a:=cairn.execute(cid,4,q->>'action_id');
  q:=cairn.preview(cid,5,'sell','{"npc":"ada","product":"supplies","quantity":1}');
  IF a->>'ok' IS DISTINCT FROM 'true' OR q->>'action_id' IS NULL THEN RAISE EXCEPTION 'upgrade fixture'; END IF;
END $$;
CREATE TABLE cairn.qa_history AS
  SELECT c.id,to_jsonb(c) AS game,
    (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.version) FROM cairn.events e WHERE e.campaign_id=c.id) AS ledger,
    (SELECT q.result FROM cairn.action_quotes q WHERE q.campaign_id=c.id AND version=4) AS purchase
  FROM cairn.campaigns c WHERE c.name='Upgrade fixture';
SQL
  fi
done

"${client[@]}" <<'SQL'
DO $$
DECLARE h cairn.qa_history; buy text; sale text; a jsonb;
BEGIN
  SELECT * INTO STRICT h FROM cairn.qa_history;
  IF h.game IS DISTINCT FROM (SELECT to_jsonb(c) FROM cairn.campaigns c WHERE id=h.id) OR
     h.ledger IS DISTINCT FROM (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.version) FROM cairn.events e WHERE e.campaign_id=h.id)
    THEN RAISE EXCEPTION 'upgrade changed old game or events'; END IF;
  SELECT action_id::text INTO STRICT buy FROM cairn.action_quotes WHERE campaign_id=h.id AND version=4;
  SELECT action_id::text INTO STRICT sale FROM cairn.action_quotes WHERE campaign_id=h.id AND version=5;
  SET LOCAL ROLE cairn_player;
  a:=cairn.execute(h.id,5,sale);
  IF (a @> '{"ok":true,"turn":{"coins":4,"supplies":4,"version":6}}') IS NOT TRUE OR
     cairn.execute(h.id,4,buy)->'result' IS DISTINCT FROM h.purchase THEN
    RAISE EXCEPTION 'upgrade lost receipt or pending terms %',a; END IF;
END $$;
SQL

# The previous suites also exercise the current API. Substitute only their
# version assertion in the pipeline, leaving the original test files intact.
for test in tests/00[1-9]_*.sql tests/01[0-9]_*.sql tests/02[0-4]_*.sql; do
  echo "Regression on API 25: $test"
  sed -E 's/(api_version FROM cairn\.(start_context|instant_start)\))<>(2[0-4]|1[0-9]|[2-9])/\1<>25/g; s/(api_version FROM cairn\.(start_context|instant_start)\)) IS DISTINCT FROM (7|22|23|24)/\1 IS DISTINCT FROM 25/g' "$test" | "${client[@]}"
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

# Two independent clients submit one committed quote. A holds its purchase
# open until the server confirms B is blocked by A. The wait loops just
# poll observed conditions, with a timeout if the child fails or races past.
"${client[@]}" <<'SQL'
SET statement_timeout = '30s';
CREATE TABLE cairn.qa_replies (attempt int PRIMARY KEY, reply jsonb NOT NULL);
GRANT INSERT ON cairn.qa_replies TO cairn_player;
CREATE FUNCTION cairn.qa_timeout(cid uuid, aid text) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
  BEGIN
    PERFORM cairn.execute(cid,7,aid);
    RAISE EXCEPTION 'expected a blocked purchase';
  EXCEPTION WHEN lock_not_available THEN
    RETURN;
  END;
END $$;
GRANT EXECUTE ON FUNCTION cairn.qa_timeout(uuid,text) TO cairn_player;
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb;
BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Quote concurrency","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'camp','Rest','{"safe_rest":true}');
  UPDATE cairn.campaigns SET coins=14 WHERE id=cid;
  PERFORM cairn.play(cid,3,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,5,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  PERFORM cairn.play(cid,6,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}');
  q:=cairn.preview(cid,7,'buy','{"npc":"ada","product":"supplies","quantity":1}');
  IF q->>'action_id' IS NULL THEN RAISE EXCEPTION 'Missing purchase quote %',q; END IF;
END $$;
SELECT c.id AS cid, q.action_id AS aid FROM cairn.campaigns c
  JOIN cairn.action_quotes q ON q.campaign_id=c.id WHERE c.name='Quote concurrency' \gset
\setenv QA_CAMPAIGN :cid
\setenv QA_QUOTE :aid
BEGIN ISOLATION LEVEL READ COMMITTED;
SET LOCAL ROLE cairn_player;
INSERT INTO cairn.qa_replies VALUES (1,cairn.execute(:'cid',7,:'aid'));
RESET ROLE;
\! psql -X -qw -v ON_ERROR_STOP=1 -c "SET ROLE cairn_player; SET lock_timeout='150ms'; SELECT cairn.qa_timeout('$QA_CAMPAIGN','$QA_QUOTE')" >/dev/null
\if :SHELL_ERROR
  DO $$ BEGIN RAISE EXCEPTION 'lock timeout check failed'; END $$;
\endif
\! PGAPPNAME=cairn-retry psql -X -qw -v ON_ERROR_STOP=1 -c "SET ROLE cairn_player; INSERT INTO cairn.qa_replies VALUES (2,cairn.execute('$QA_CAMPAIGN',7,'$QA_QUOTE'))" </dev/null >/dev/null &
DO $$
BEGIN
  LOOP
    PERFORM pg_stat_clear_snapshot();
    EXIT WHEN EXISTS (SELECT FROM pg_stat_activity
      WHERE application_name='cairn-retry' AND pg_backend_pid()=ANY(pg_blocking_pids(pid)));
    PERFORM pg_sleep(0.01);
  END LOOP;
END $$;
COMMIT;

DO $$
BEGIN
  WHILE NOT EXISTS (SELECT FROM cairn.qa_replies WHERE attempt=2) LOOP
    PERFORM pg_sleep(0.01);
  END LOOP;
END $$;
SELECT cairn.play(:'cid',8,'scene','Later at the market') AS scene \gset
SET ROLE cairn_player;
INSERT INTO cairn.qa_replies VALUES (3,cairn.execute(:'cid',7,:'aid'));
RESET ROLE;
DO $$
DECLARE cid uuid; first_reply jsonb;
BEGIN
  SELECT id INTO STRICT cid FROM cairn.campaigns WHERE name='Quote concurrency';
  SELECT reply INTO STRICT first_reply FROM cairn.qa_replies WHERE attempt=1;
  IF (first_reply @> '{"ok":true,"result":{"version":8,"outcome":"bought"},"turn":{"coins":4,"supplies":6}}') IS NOT TRUE
     OR first_reply->>'receipt' IS NULL
     OR EXISTS (SELECT FROM cairn.qa_replies WHERE reply->>'ok' IS DISTINCT FROM 'true'
          OR reply->'result' IS DISTINCT FROM first_reply->'result'
          OR reply->'receipt' IS DISTINCT FROM first_reply->'receipt'
          OR (reply#>>'{turn,version}')::int IS DISTINCT FROM CASE WHEN attempt=3 THEN 9 ELSE 8 END)
     OR (SELECT version FROM cairn.campaigns WHERE id=cid AND coins=4 AND supplies=6) IS DISTINCT FROM 9
     OR (SELECT quantity FROM cairn.market_offers WHERE campaign_id=cid) IS DISTINCT FROM 3
     OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid AND request->>'kind'='buy')<>1 THEN
    RAISE EXCEPTION 'Concurrent submit or delayed replay returned different terms or charged twice';
  END IF;
END $$;
SQL
echo 'Passed migrations and tests 001–025, timestamp ordering, lock timeout and concurrent quote replay.'
