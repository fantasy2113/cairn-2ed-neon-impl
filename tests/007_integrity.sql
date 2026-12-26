-- API 7 regression. Run only on an isolated test database.
-- One transaction intentionally covers creation and every mutation API.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  other_id uuid := gen_random_uuid();
  scene_id uuid := gen_random_uuid();
  claim_id uuid := gen_random_uuid();
  claim_version integer;
  n integer := 0;
  m integer := 0;
  rejected boolean;
  multiline text := E'First line.\n\tSecond line.';
  successor jsonb := '{"name":"Next","vigor":1,"finesse":1,"insight":0}';
  scene_result jsonb;
  claim_result jsonb;
  snap jsonb;
  visible_keys text[];
  problem record;
BEGIN
  BEGIN
    IF (SELECT api_version FROM cairn.start_context) IS DISTINCT FROM 7 THEN
      RAISE EXCEPTION 'expected startup API 7';
    END IF;

    IF (SELECT position('and cairn.d20_action.' IN rules) FROM cairn.start_context) = 0 THEN
      RAISE EXCEPTION 'missing d20 API in startup instructions';
    END IF;
    IF cairn.has_content(U&'\00A0\200B\202F\2800\3164\FE0F\FEFF') OR NOT cairn.has_content('Öl') THEN
      RAISE EXCEPTION 'invalid Unicode whitespace classification';
    END IF;
    -- Check valid payloads with exactly one blank field each.
    rejected := false;
    BEGIN
      PERFORM cairn.create_campaign(cid,'Test',E'\t',1,1,0,'Road');
    EXCEPTION WHEN check_violation OR invalid_parameter_value OR raise_exception THEN
      rejected := true;
    END;
    IF NOT rejected THEN RAISE EXCEPTION 'tab-only hero accepted'; END IF;
    PERFORM cairn.create_campaign(cid,'Test','Traveler',1,1,0,'Road');

    rejected := false;
    BEGIN
      PERFORM cairn.act(cid,n,gen_random_uuid(),'scene',E'\n');
    EXCEPTION WHEN check_violation OR invalid_parameter_value OR raise_exception THEN
      rejected := true;
    END;
    IF NOT rejected THEN RAISE EXCEPTION 'newline-only scene accepted'; END IF;

    rejected := false;
    BEGIN
      PERFORM cairn.lifecycle_action(cid,n,gen_random_uuid(),'retire','Hand over',
        successor || jsonb_build_object('name',E' \r\n\t '));
    EXCEPTION WHEN check_violation OR invalid_parameter_value OR raise_exception THEN
      rejected := true;
    END;
    IF NOT rejected OR EXISTS (SELECT 1 FROM cairn.character_history WHERE campaign_id=cid)
       OR (SELECT scene FROM cairn.campaigns WHERE id=cid) IS DISTINCT FROM 'Road' THEN
      RAISE EXCEPTION 'blank successor accepted or failed command changed state';
    END IF;

    scene_result := cairn.act(cid,n,scene_id,'scene',multiline);
    n := n+1;
    IF scene_result #>> '{state,scene}' IS DISTINCT FROM multiline
       OR (SELECT scene FROM cairn.campaign_context WHERE id=cid) IS DISTINCT FROM multiline THEN
      RAISE EXCEPTION 'valid multiline scene was changed';
    END IF;

    -- A giverless quest needs no location. Its bundle must fit as a whole.
    PERFORM cairn.world_action(cid,n,gen_random_uuid(),'quest_add','Find a path',
      '{"key":"path","title":"Path","objective":"Reach the pass","target":1}');
    n := n+1;
    PERFORM cairn.economy_action(cid,n,gen_random_uuid(),'quest_offer','Agree on payment',
      '{"key":"path","coins":1,"supplies":2,"item":"walking_staff","quantity":1}');
    n := n+1;
    IF cairn.economy_snapshot(cid)->'claimable' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'unfinished quest shown as claimable';
    END IF;
    PERFORM cairn.world_action(cid,n,gen_random_uuid(),'quest_step','Reach the pass','{"key":"path"}');
    n := n+1;
    IF cairn.economy_snapshot(cid) #>> '{claimable,0,source_key}' IS DISTINCT FROM 'path' THEN
      RAISE EXCEPTION 'completed quest missing';
    END IF;
    PERFORM cairn.manage(cid,n,gen_random_uuid(),'take','Find rope','coil_rope',7);
    n := n+1;
    IF cairn.economy_snapshot(cid)->'claimable' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'seven weight units plus a two-unit staff should not fit';
    END IF;
    PERFORM cairn.manage(cid,n,gen_random_uuid(),'drop','Leave rope','coil_rope',1);
    n := n+1;

    -- Only this test campaign is adjusted to exercise exact balance boundaries.
    UPDATE cairn.campaigns SET supplies=5 WHERE id=cid;
    IF cairn.economy_snapshot(cid)->'claimable' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'reward exceeding the supply limit shown as claimable';
    END IF;
    UPDATE cairn.campaigns SET supplies=4, coins=999 WHERE id=cid;
    IF cairn.economy_snapshot(cid)->'claimable' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'reward exceeding the coin limit shown as claimable';
    END IF;
    UPDATE cairn.campaigns SET coins=998 WHERE id=cid;
    SELECT economy INTO STRICT snap FROM cairn.campaign_context WHERE id=cid;
    IF snap #>> '{claimable,0,source_key}' IS DISTINCT FROM 'path' THEN
      RAISE EXCEPTION 'reward fitting all three limits exactly is missing';
    END IF;
    claim_version := n;
    claim_result := cairn.economy_action(cid,claim_version,claim_id,'quest_claim','Collect','{"key":"path"}');
    n := n+1;
    IF (claim_result #>> '{state,coins}')::int IS DISTINCT FROM 999
       OR (claim_result #>> '{state,supplies}')::int IS DISTINCT FROM 6
       OR (claim_result #>> '{inventory,used}')::int IS DISTINCT FROM 8
       OR claim_result #> '{economy,claimable}' IS DISTINCT FROM '[]'::jsonb
       OR (claim_result #>> '{economy,unclaimed_reward_count}')::int IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'exact-fit claim returned an incorrect balance or snapshot';
    END IF;

    -- Leave a fresh reward pending across incapacitation, succession and closure.
    PERFORM cairn.lifecycle_action(cid,n,gen_random_uuid(),'retire','Hand over',successor);
    n := n+1;
    PERFORM cairn.world_action(cid,n,gen_random_uuid(),'quest_add','Look for shelter',
      '{"key":"hut","title":"Hut","objective":"Find shelter","target":1}');
    n := n+1;
    PERFORM cairn.economy_action(cid,n,gen_random_uuid(),'quest_offer','Reward',
      '{"key":"hut","coins":1,"supplies":0,"quantity":0}');
    n := n+1;
    PERFORM cairn.world_action(cid,n,gen_random_uuid(),'quest_step','Find shelter','{"key":"hut"}');
    n := n+1;
    IF cairn.economy_snapshot(cid) #>> '{claimable,0,source_key}' IS DISTINCT FROM 'hut' THEN
      RAISE EXCEPTION 'pending quest missing or previously collected quest returned';
    END IF;
    FOR i IN 1..10 LOOP
      PERFORM cairn.clock_action(cid,n,gen_random_uuid(),'wait','Wait out the storm',12);
      n := n+1;
    END LOOP;
    SELECT economy INTO STRICT snap FROM cairn.campaign_context WHERE id=cid AND health=0;
    IF snap->'claimable' IS DISTINCT FROM '[]'::jsonb OR (snap->>'unclaimed_reward_count')::int IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'zero health should hide but preserve the pending reward';
    END IF;
    BEGIN
      PERFORM cairn.d20_action(cid,n,gen_random_uuid(),'roll','No roll at zero HP','{}');
      RAISE SQLSTATE 'PZ009' USING MESSAGE='accepted roll while incapacitated';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM <> 'character incapacitated' THEN RAISE; END IF;
    END;
    PERFORM cairn.lifecycle_action(cid,n,gen_random_uuid(),'replace','A new traveler arrives',
      successor || '{"name":"Third"}'::jsonb);
    n := n+1;
    IF cairn.economy_snapshot(cid) #>> '{claimable,0,source_key}' IS DISTINCT FROM 'hut' THEN
      RAISE EXCEPTION 'eligible successor cannot see the pending reward';
    END IF;
    PERFORM cairn.lifecycle_action(cid,n,gen_random_uuid(),'close','The end','{}');
    n := n+1;
    SELECT economy INTO STRICT snap FROM cairn.campaign_context WHERE id=cid AND status='closed';
    IF snap->'claimable' IS DISTINCT FROM '[]'::jsonb OR (snap->>'unclaimed_reward_count')::int IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'closure should hide but preserve the pending reward';
    END IF;
    IF cairn.act(cid,0,scene_id,'scene',multiline) IS DISTINCT FROM scene_result
       OR cairn.economy_action(cid,claim_version,claim_id,'quest_claim','Collect','{"key":"path"}') IS DISTINCT FROM claim_result THEN
      RAISE EXCEPTION 'historical replay changed a stored result';
    END IF;

    -- Apply the display limit after eligibility filtering, in creation order.
    PERFORM cairn.create_campaign(other_id,'Loot','Scout',1,1,0,'Camp');
    PERFORM cairn.world_action(other_id,m,gen_random_uuid(),'location_add','Camp',
      '{"key":"camp","name":"Camp","description":"The camp."}');
    m := m+1;
    PERFORM cairn.world_action(other_id,m,gen_random_uuid(),'travel','Reach camp','{"to":"camp"}');
    m := m+1;
    PERFORM cairn.economy_action(other_id,m,gen_random_uuid(),'loot_register','Too many supplies',
      '{"key":"bulky","coins":0,"supplies":3,"quantity":0}');
    m := m+1;
    FOR i IN 1..21 LOOP
      PERFORM cairn.economy_action(other_id,m,gen_random_uuid(),'loot_register','A coin',
        jsonb_build_object('key','coin_'||i,'coins',1,'supplies',0,'quantity',0));
      m := m+1;
    END LOOP;
    SELECT economy INTO STRICT snap FROM cairn.campaign_context WHERE id=other_id;
    SELECT array_agg(item->>'source_key' ORDER BY ord) INTO visible_keys
      FROM jsonb_array_elements(snap->'claimable') WITH ORDINALITY AS x(item,ord);
    IF visible_keys IS DISTINCT FROM ARRAY(SELECT 'coin_'||i FROM generate_series(1,20) AS g(i) ORDER BY i)
       OR (snap->>'unclaimed_reward_count')::int IS DISTINCT FROM 22 THEN
      RAISE EXCEPTION 'incorrect first page of eligible loot: %',visible_keys;
    END IF;
    snap := cairn.economy_action(other_id,m,gen_random_uuid(),'loot_claim','Collect','{"key":"coin_1"}')->'economy';
    m := m+1;
    SELECT array_agg(item->>'source_key' ORDER BY ord) INTO visible_keys
      FROM jsonb_array_elements(snap->'claimable') WITH ORDINALITY AS x(item,ord);
    IF visible_keys IS DISTINCT FROM ARRAY(SELECT 'coin_'||i FROM generate_series(2,21) AS g(i) ORDER BY i)
       OR (snap->>'unclaimed_reward_count')::int IS DISTINCT FROM 21 THEN
      RAISE EXCEPTION 'claim did not advance the eligible loot list: %',visible_keys;
    END IF;
    PERFORM cairn.manage(other_id,m,gen_random_uuid(),'open_encounter','Guard',NULL,NULL,'Guard',2);
    m := m+1;
    SELECT economy INTO STRICT snap FROM cairn.campaign_context WHERE id=other_id AND encounter IS NOT NULL;
    IF snap->'claimable' IS DISTINCT FROM '[]'::jsonb OR (snap->>'unclaimed_reward_count')::int IS DISTINCT FROM 21 THEN
      RAISE EXCEPTION 'combat should hide but preserve pending loot';
    END IF;

    -- Creation returns the campaign itself. All subsequent results nest it in state.
    SELECT * INTO problem FROM (
      SELECT e.campaign_id,e.version,e.created_at,
             lag(e.created_at) OVER (PARTITION BY e.campaign_id ORDER BY e.version) AS prior_stamp,
             CASE WHEN e.version=0 THEN e.result ELSE e.result->'state' END AS event_state
      FROM cairn.events e WHERE e.campaign_id IN (cid,other_id)
    ) history
    WHERE created_at IS DISTINCT FROM (event_state->>'updated_at')::timestamptz
       OR version IS DISTINCT FROM (event_state->>'version')::int
       OR (version>0 AND (prior_stamp IS NULL OR prior_stamp>=created_at))
    LIMIT 1;
    IF FOUND THEN RAISE EXCEPTION 'invalid event timestamp or version in % at v%',problem.campaign_id,problem.version; END IF;
    IF EXISTS (
      SELECT 1 FROM (VALUES (cid,n),(other_id,m)) AS expected(id,last_version)
      LEFT JOIN cairn.campaigns c ON c.id=expected.id
      LEFT JOIN cairn.events e ON e.campaign_id=c.id AND e.version=expected.last_version
      WHERE c.version IS DISTINCT FROM expected.last_version
         OR c.updated_at IS DISTINCT FROM e.created_at
         OR (SELECT count(*) FROM cairn.events h WHERE h.campaign_id=c.id)<>expected.last_version+1
    ) THEN RAISE EXCEPTION 'campaign version, timestamp or event count disagrees with ledger'; END IF;

    RAISE SQLSTATE 'PZ007' USING MESSAGE='tests passed; roll back fixtures';
  EXCEPTION WHEN SQLSTATE 'PZ007' THEN NULL;
  END;
  IF EXISTS (SELECT 1 FROM cairn.campaigns WHERE id IN (cid,other_id)) THEN
    RAISE EXCEPTION 'test campaign survived rollback';
  END IF;
END $$;

DO $$
DECLARE
  cid uuid := gen_random_uuid();
  roll_id uuid := gen_random_uuid();
  save_id uuid := gen_random_uuid();
  pair jsonb := '{"first":"str","second":"dex"}';
  will jsonb := '{"attribute":"wil"}';
  rolled jsonb;
  changed jsonb;
  saved jsonb;
  key_name text;
  faces jsonb;
  die int;
  goal int;
  bad record;
BEGIN
  BEGIN
    -- Check all 420 pairs, including the natural 1 and 20 overrides.
    IF EXISTS (
      SELECT FROM generate_series(1,20) r CROSS JOIN generate_series(0,20) t
      WHERE cairn.save_success(r,t) IS DISTINCT FROM (r=1 OR (r<20 AND r<=t))
    ) THEN RAISE EXCEPTION 'incorrect d20 threshold'; END IF;

    PERFORM cairn.create_campaign(cid,'Test','Traveler',1,1,0,'Road');
    IF (SELECT d20 FROM cairn.campaign_context WHERE id=cid) IS NOT NULL THEN
      RAISE EXCEPTION 'unexpected initial profile';
    END IF;
    BEGIN
      PERFORM cairn.d20_action(cid,0,gen_random_uuid(),'save','Before roll',will);
      RAISE SQLSTATE 'PZ009' USING MESSAGE='accepted save before roll';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    rolled := cairn.d20_action(cid,0,roll_id,'roll','Attributes','{}');
    IF rolled IS DISTINCT FROM cairn.d20_action(cid,0,roll_id,'roll','Attributes','{}')
       OR rolled #> '{d20,can_swap}' IS DISTINCT FROM 'true'::jsonb THEN
      RAISE EXCEPTION 'incorrect roll replay or swap eligibility';
    END IF;
    FOREACH key_name IN ARRAY ARRAY['str','dex','wil'] LOOP
      faces := rolled->'dice'->key_name;
      IF jsonb_array_length(faces) IS DISTINCT FROM 3
         OR EXISTS (SELECT FROM jsonb_array_elements_text(faces) f WHERE f::int NOT BETWEEN 1 AND 6 OR f IS NULL)
         OR (rolled->'d20'->>key_name)::int IS DISTINCT FROM
            (SELECT sum(f::int) FROM jsonb_array_elements_text(faces) f) THEN
        RAISE EXCEPTION 'incorrect 3d6 for %',key_name;
      END IF;
    END LOOP;

    FOR bad IN SELECT * FROM (VALUES
      ('roll','{}'::jsonb), ('swap','{"first":"str","second":"str"}'),
      ('save',NULL), ('save','{"attribute":null}'), ('save','{"attribute":"other"}'),
      ('save','{"attribute":"str","target":20}')
    ) AS invalid(kind,payload) LOOP
      BEGIN
        PERFORM cairn.d20_action(cid,1,gen_random_uuid(),bad.kind,'Invalid',bad.payload);
        RAISE SQLSTATE 'PZ009' USING MESSAGE='accepted reroll or malformed d20 action';
      EXCEPTION WHEN raise_exception OR invalid_parameter_value THEN NULL;
      END;
    END LOOP;
    BEGIN
      PERFORM cairn.d20_action(cid,0,gen_random_uuid(),'save','Stale',will);
      RAISE EXCEPTION 'accepted stale version';
    EXCEPTION WHEN serialization_failure THEN NULL;
    END;
    changed := cairn.d20_action(cid,1,gen_random_uuid(),'swap','Swap',pair);
    IF changed->'d20' IS DISTINCT FROM jsonb_build_object(
         'str',rolled #> '{d20,dex}', 'dex',rolled #> '{d20,str}',
         'wil',rolled #> '{d20,wil}', 'can_swap',false)
       OR changed->'d20' IS DISTINCT FROM (SELECT d20 FROM cairn.campaign_context WHERE id=cid) THEN
      RAISE EXCEPTION 'incorrect swap or resume';
    END IF;
    BEGIN
      PERFORM cairn.d20_action(cid,2,gen_random_uuid(),'swap','Again',pair);
      RAISE SQLSTATE 'PZ009' USING MESSAGE='accepted second swap';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;

    PERFORM cairn.lifecycle_action(cid,2,gen_random_uuid(),'retire','Successor',
      '{"name":"Scout","vigor":1,"finesse":0,"insight":1}');
    IF (SELECT d20 FROM cairn.campaign_context WHERE id=cid) IS NOT NULL THEN
      RAISE EXCEPTION 'successor inherited d20 profile';
    END IF;
    changed := cairn.d20_action(cid,3,gen_random_uuid(),'roll','Scout attributes','{}');
    saved := cairn.d20_action(cid,4,save_id,'save','Resist',will);
    die := (saved #>> '{dice,0}')::int;
    goal := (changed #>> '{d20,wil}')::int;
    IF jsonb_array_length(saved->'dice') IS DISTINCT FROM 1 OR die IS NULL OR die NOT BETWEEN 1 AND 20
       OR goal IS NULL OR (saved->>'target')::int IS DISTINCT FROM goal
       OR saved->>'outcome' IS DISTINCT FROM (CASE WHEN die<=goal THEN 'success' ELSE 'failure' END)
       OR saved #> '{d20,can_swap}' IS DISTINCT FROM 'false'::jsonb
       OR ((saved->'state') - 'version' - 'updated_at') IS DISTINCT FROM
          ((changed->'state') - 'version' - 'updated_at') THEN
      RAISE EXCEPTION 'incorrect save result or unintended state change';
    END IF;
    BEGIN
      PERFORM cairn.d20_action(cid,4,save_id,'save','Resist','{"attribute":"str"}');
      RAISE SQLSTATE 'PZ009' USING MESSAGE='accepted changed replay';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    BEGIN
      PERFORM cairn.d20_action(cid,5,gen_random_uuid(),'swap','Late',pair);
      RAISE SQLSTATE 'PZ009' USING MESSAGE='accepted swap after save';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.manage(cid,5,gen_random_uuid(),'open_encounter','Guard',NULL,NULL,'Guard',2);
    BEGIN
      PERFORM cairn.d20_action(cid,6,gen_random_uuid(),'save','Bypass',will);
      RAISE SQLSTATE 'PZ009' USING MESSAGE='accepted save during encounter';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.lifecycle_action(cid,6,gen_random_uuid(),'close','End','{}');
    BEGIN
      PERFORM cairn.d20_action(cid,7,gen_random_uuid(),'save','Closed',will);
      RAISE SQLSTATE 'PZ009' USING MESSAGE='accepted save after closure';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM <> 'campaign closed' THEN RAISE; END IF;
    END;
    IF cairn.d20_action(cid,0,roll_id,'roll','Attributes','{}') IS DISTINCT FROM rolled
       OR cairn.d20_action(cid,4,save_id,'save','Resist',will) IS DISTINCT FROM saved
       OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>8 THEN
      RAISE EXCEPTION 'historical d20 replay or event count failed';
    END IF;
    RAISE SQLSTATE 'PZ008' USING MESSAGE='tests passed, roll back d20 fixtures';
  EXCEPTION WHEN SQLSTATE 'PZ008' THEN NULL;
  END;
END $$;
