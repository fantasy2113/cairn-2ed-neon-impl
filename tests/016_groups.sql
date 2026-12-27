DO $$
BEGIN
  IF (SELECT api_version FROM cairn.instant_start)<>16 OR (SELECT api_version FROM cairn.start_context)<>16 THEN
    RAISE EXCEPTION 'expected API 16'; END IF;
END $$;

-- HP alone is never a group casualty. At the first death a pair also
-- reaches half strength. Only the survivor rolls, once.
DO $$
DECLARE
  g jsonb := '{"first":false,"half":false,"members":{
    "a":{"status":"ready","hp":0,"wil":4},"b":{"status":"ready","hp":7,"wil":18}}}';
  z jsonb; again jsonb; bad jsonb; die_face int; saved boolean;
BEGIN
  BEGIN
    z := cairn.group_morale(g);
    IF z IS DISTINCT FROM jsonb_build_object('group',g,'checks','[]'::jsonb,'thresholds','[]'::jsonb) THEN
      RAISE EXCEPTION 'a zero HP enemy triggered group morale'; END IF;
    g := jsonb_set(g,'{members,a,status}','"dead"');
    z := cairn.group_morale(g);
    die_face := (z#>>'{checks,0,roll}')::int;
    saved := cairn.save_success(die_face,18);
    g := jsonb_set(g, '{members,b,status}', CASE WHEN saved THEN '"ready"' ELSE '"fled"' END::jsonb)
         ||'{"first":true,"half":true}'::jsonb;
    IF z->'thresholds' IS DISTINCT FROM '["first","half"]'::jsonb
       OR jsonb_array_length(z->'checks') IS DISTINCT FROM 1
       OR z#>'{checks,0}' IS DISTINCT FROM jsonb_build_object(
            'key','b','source','b','target',18,'roll',die_face,'success',saved)
       OR saved IS NULL OR z->'group' IS DISTINCT FROM g THEN
      RAISE EXCEPTION 'wrong simultaneous morale result'; END IF;
    again := cairn.group_morale(g);
    IF again IS DISTINCT FROM jsonb_build_object('group',g,'checks','[]'::jsonb,'thresholds','[]'::jsonb) THEN
      RAISE EXCEPTION 'morale was checked twice'; END IF;
    FOR bad IN SELECT v FROM (VALUES (NULL::jsonb), ('{}'::jsonb),
       (g||'{"half":1}'), (g||'{"leader":"missing"}'), (g#-'{members,b}'),
       (jsonb_set(g,'{members,b,wil}','"18"')), (jsonb_set(g,'{members,b,wil}','21')),
       (jsonb_set(g,'{members,b,status}','"other"'))) x(v) LOOP
      BEGIN
        PERFORM cairn.group_morale(bad);
        RAISE SQLSTATE 'PM161' USING MESSAGE='accepted malformed morale input';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    RAISE SQLSTATE 'PM162' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PM162' THEN NULL;
  END;
END $$;

-- Morale is simultaneous. Use the living leader's WIL throughout
-- this batch, then the survivors' own scores once their leader is gone.
DO $$
DECLARE
  g jsonb := '{"first":false,"half":false,"leader":"a","members":{
    "a":{"status":"ready","wil":1},"b":{"status":"ready","wil":13},
    "c":{"status":"ready","wil":11},"d":{"status":"ready","wil":15},
    "e":{"status":"dead","wil":5}}}';
  z jsonb; k text; c jsonb; passed boolean; test_state text;
BEGIN
  BEGIN
    z := cairn.group_morale(g);
    IF z->'thresholds' IS DISTINCT FROM '["first"]'::jsonb
       OR jsonb_array_length(z->'checks') IS DISTINCT FROM 4
       OR (z->'group' @> '{"first":true,"half":false}') IS NOT TRUE THEN
      RAISE EXCEPTION 'first casualty threshold'; END IF;
    FOREACH k IN ARRAY ARRAY['a','b','c','d'] LOOP
      SELECT value INTO STRICT c FROM jsonb_array_elements(z->'checks') WHERE value->>'key'=k;
      passed := cairn.save_success((c->>'roll')::int,1);
      IF (c @> '{"source":"a","target":1}') IS NOT TRUE OR passed IS NULL
         OR c->'success' IS DISTINCT FROM to_jsonb(passed)
         OR z#>>ARRAY['group','members',k,'status'] IS DISTINCT FROM
            (CASE WHEN passed THEN 'ready' ELSE 'fled' END) THEN
        RAISE EXCEPTION 'leader WIL not held for all simultaneous saves'; END IF;
    END LOOP;
    IF cairn.group_morale(z->'group')->'checks' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'flight triggered more checks'; END IF;
    -- Force two deaths with one flight in a five-member roster.
    g := g||'{"first":true}'::jsonb;
    g := jsonb_set(jsonb_set(g,'{members,d,status}','"dead"'),'{members,a,status}','"fled"');
    z := cairn.group_morale(g);
    IF z->'thresholds' IS DISTINCT FROM '[]'::jsonb OR z->'group' IS DISTINCT FROM g THEN
      RAISE EXCEPTION 'rounding down or flight counted towards half'; END IF;
    FOREACH test_state IN ARRAY ARRAY['"dead"','"fled"'] LOOP
      z := cairn.group_morale(CASE WHEN test_state='"dead"' THEN jsonb_set(g,'{members,a,status}',test_state::jsonb)
          ELSE jsonb_set(g,'{members,c,status}','"dead"') END);
      IF z->'thresholds' IS DISTINCT FROM '["half"]'::jsonb
         OR jsonb_array_length(z->'checks') IS DISTINCT FROM (CASE WHEN test_state='"dead"' THEN 2 ELSE 1 END)
         OR (z->'checks' @> '[{"key":"b","source":"b","target":13}]') IS NOT TRUE
         OR EXISTS(SELECT FROM jsonb_array_elements(z->'checks') x
            WHERE x->>'source' IS DISTINCT FROM x->>'key'
              OR x->'target' IS DISTINCT FROM g#>ARRAY['members',x->>'key','wil']) THEN
        RAISE EXCEPTION 'half or fallback after leader death or flight'; END IF;
    END LOOP;
    RAISE SQLSTATE 'PM163' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PM163' THEN NULL;
  END;
END $$;

-- Both sides pool dice per target. The target map is declared before the
-- attack, even for opponents that may not survive to strike back.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; b jsonb; data jsonb; bad jsonb;
  foe jsonb := '{"name":"Scout","hp":90,"str":10,"wil":10,"armor":1,"die":4}';
  act jsonb := '{"target":"a","support":{"ida":"a","bert":"b"},"targets":{"a":"ida","b":"ida"}}';
  k text; x jsonb; high int;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Guards","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.campaigns SET coins=20 WHERE id=cid;
    PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
    PERFORM cairn.play(cid,3,'hire','Tracker','{"key":"bert","name":"Bert","role":"tracker","days":1}');
    UPDATE cairn.allies SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
    UPDATE cairn.fighters SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,4,'enter','Gate','{"room":"Gate"}');
    data := jsonb_build_object('name','Guards','leader','c','members',
      jsonb_build_object('a',foe,'b',foe,'c',foe||'{"second_die":6}'));
    FOR bad IN SELECT value FROM jsonb_array_elements(jsonb_build_array(
       data||'{"leader":"bad"}',data||'{"members":null}',data||'{"targets":{"b":"ghost"}}',
       jsonb_set(data,'{members,b,hp}','-1'),jsonb_set(data,'{members,b,armor}','4'),
       jsonb_set(data,'{members,b,name}','"  "'),jsonb_set(data,'{members,c,second_die}','3'),
       jsonb_set(data,'{members}',jsonb_build_object('a',foe)),data||'{"round":0}')) LOOP
      BEGIN
        PERFORM cairn.play(cid,5,'fight','Bad',bad);
        RAISE SQLSTATE 'PG161' USING MESSAGE='invalid group accepted';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    z := cairn.play(cid,5,'fight','Guards',data);
    s := z->'turn';
    IF z IS DISTINCT FROM cairn.play(cid,5,'fight','Guards',data)
       OR (z#>>'{result,initiative,success}')::boolean IS DISTINCT FROM NOT (z->'result' ? 'counters')
       OR s->>'next' NOT LIKE '%gegner%' THEN RAISE EXCEPTION 'wrong opening turn'; END IF;
    FOR bad IN SELECT value FROM jsonb_array_elements('[
      {},{"target":"wrong"},{"target":"a","targets":{"x":"ida"}},{"target":"a","support":{"@":"b"}},
      {"target":"b","support":{"ida":"x"}},{"target":"b","support":{"unknown":"b"}},
      {"target":"a","targets":null},{"target":"a","support":{"bert":"b"},"falcon_bite":true},
      {"target":"a","mode":null},{"target":"a","allies":["ida"]}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,6,'attack','Bad',bad);
        RAISE SQLSTATE 'PG161' USING MESSAGE='invalid target accepted';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid attack changed state'; END IF;
    END LOOP;
    z := cairn.play(cid,6,'attack','Two targets',act);
    b := z->'result';
    IF z IS DISTINCT FROM cairn.play(cid,6,'attack','Two targets',act)
       OR z->'turn' IS DISTINCT FROM cairn.turn(cid) OR b ? 'counter'
       OR b#>'{morale,checks}' IS DISTINCT FROM '[]'::jsonb
       OR (b#>'{attacks,a,dice}' ?& ARRAY['@','ida']) IS NOT TRUE
       OR (b#>'{attacks,b,dice}' ? 'bert') IS NOT TRUE
       OR (b#>'{counters,ida,dice}' ?& ARRAY['a','b']) IS NOT TRUE
       OR jsonb_array_length(b#>'{counters,@,dice,c}') IS DISTINCT FROM 2 THEN
      RAISE EXCEPTION 'wrong pools %',b; END IF;
    FOR x IN SELECT value FROM jsonb_each(b->'attacks') UNION ALL SELECT value FROM jsonb_each(b->'counters') LOOP
      SELECT max(d::int) INTO high FROM jsonb_each(x->'dice') a, jsonb_array_elements_text(a.value) f(d);
      IF (x->>'damage')::int IS DISTINCT FROM high OR (x->>'net')::int IS DISTINCT FROM greatest(0,high-(x->>'armor')::int)
        THEN RAISE EXCEPTION 'damage per target'; END IF;
    END LOOP;
    IF (z#>>'{turn,party,ida,unit,hp}')::int<>50-(b#>>'{counters,ida,net}')::int
       OR (z#>>'{turn,fighter,hp}')::int<>(s#>>'{fighter,hp}')::int-(b#>>'{counters,@,net}')::int
       OR (z#>>'{turn,foe,members,a,hp}')::int<>90-(b#>>'{attacks,a,net}')::int THEN
      RAISE EXCEPTION 'damage applied twice'; END IF;
    -- Force a simultaneous wipe. No phantom retaliation or second dungeon turn.
    UPDATE cairn.fighters ff SET foe=jsonb_set(ff.foe,'{members}',(
      SELECT jsonb_object_agg(t.key,t.value||'{"hp":0,"str":1,"armor":0}')
      FROM jsonb_each(ff.foe->'members') t)) WHERE campaign_id=cid;
    z := cairn.play(cid,7,'attack','Finish','{"target":"a","support":{"ida":"b","bert":"c"}}');
    IF z->'result' ? 'counters' OR z#>'{turn,foe}' IS DISTINCT FROM 'null'::jsonb
       OR z#>>'{result,final_foe,status}' IS DISTINCT FROM 'defeated'
       OR (SELECT turns FROM cairn.dungeons WHERE campaign_id=cid)<>1
       OR EXISTS(SELECT FROM cairn.encounters WHERE campaign_id=cid AND status='active') THEN
      RAISE EXCEPTION 'wrong group ending %',z->'result'; END IF;
    RAISE SQLSTATE 'PG162' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PG162' THEN NULL;
  END;
END $$;

DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; trial jsonb; passed boolean;
  foes jsonb := '{"name":"Patrol","members":{"a":{"name":"A","hp":0,"str":1,"wil":9,"armor":0,"die":4},
    "b":{"name":"B","hp":20,"str":9,"wil":12,"armor":0,"die":4}}}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Patrol","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.fighters SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'fight','Patrol',foes);
    z := cairn.play(cid,3,'attack','First loss','{"target":"a"}');
    trial := z#>'{result,morale,checks,0}';
    passed := cairn.save_success((trial->>'roll')::int,12);
    IF trial->>'key' IS DISTINCT FROM 'b' OR passed IS NULL
       OR z#>'{result,morale,thresholds}' IS DISTINCT FROM '["first","half"]'::jsonb
       OR z#>'{result,counters,@,dice}' ? 'a'
       OR (z->'result' ? 'counters') IS DISTINCT FROM passed
       OR z IS DISTINCT FROM cairn.play(cid,3,'attack','First loss','{"target":"a"}') THEN
      RAISE EXCEPTION 'wrong survivor %',z->'result'; END IF;
    IF passed THEN
      z := cairn.play(cid,4,'attack','Again','{"target":"b"}');
      IF z#>'{result,morale,checks}' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'repeated morale'; END IF;
    ELSIF z#>>'{result,final_foe,members,b,status}' IS DISTINCT FROM 'fled' THEN
      RAISE EXCEPTION 'failed morale without flight'; END IF;
    RAISE SQLSTATE 'PG163' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PG163' THEN NULL;
  END;
END $$;

-- Death Whistle uses individual hearing checks, even with a leader.
-- Cover the caster's ears. Only listeners who stay may strike back.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; k text; check_roll jsonb; passed boolean;
  remaining int := 0; after_group jsonb; score int;
  enemies jsonb := '{"name":"Pack","leader":"a","members":{
    "a":{"name":"A","hp":6,"str":9,"wil":1,"armor":0,"die":4},
    "b":{"name":"B","hp":6,"str":8,"wil":15,"armor":0,"die":4}}}';
  whistle jsonb := '{"key":"w","ears_covered":true}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Listeners","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'magic_find','Whistle','{"key":"w","code":"death_whistle"}');
    UPDATE cairn.fighters SET unit=unit||'{"hp":20,"max_hp":20}' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,3,'fight','Pack',enemies);
    z := cairn.play(cid,4,'cast','Blow',whistle);
    after_group := coalesce(z#>'{result,final_foe}',z#>'{turn,foe}');
    IF z IS DISTINCT FROM cairn.play(cid,4,'cast','Blow',whistle)
       OR z->'result' ?| ARRAY['caster_hearing','counter','morale']
       OR z#>>'{result,charges}' IS DISTINCT FROM '0'
       OR (after_group @> '{"first":false,"half":false}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong charge, replay, hearing or morale'; END IF;
    FOREACH k IN ARRAY ARRAY['a','b'] LOOP
      score := (enemies#>>ARRAY['members',k,'wil'])::int;
      check_roll := z#>ARRAY['result','enemy_hearing',k];
      passed := cairn.save_success((check_roll->>'roll')::int,score);
      IF passed IS NULL OR (check_roll->>'target')::int IS DISTINCT FROM score
         OR check_roll->'success' IS DISTINCT FROM to_jsonb(passed)
         OR after_group#>>ARRAY['members',k,'status'] IS DISTINCT FROM
             (CASE WHEN passed THEN 'ready' ELSE 'fled' END)
         OR (z#>ARRAY['result','counters','@','dice',k] IS NOT NULL) IS DISTINCT FROM passed THEN
        RAISE EXCEPTION 'wrong listener or retaliation for %',k; END IF;
      remaining := remaining+passed::int;
    END LOOP;
    IF (z->'result' ? 'counters') IS DISTINCT FROM (remaining>0)
       OR (cairn.active_encounter(cid) IS NULL) IS DISTINCT FROM (remaining=0) THEN
      RAISE EXCEPTION 'wrong lock or counter after group flight'; END IF;
    RAISE SQLSTATE 'PG161' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PG161' THEN NULL;
  END;
END $$;

-- A blocked enemy turn still advances the round. A subsequent retreat
-- only incurs a fresh volley on a failed DEX save.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); s jsonb; z jsonb; passed boolean;
  spell jsonb := '{"key":"wood","aloud":true,"risk":"fatigue","response":"blocked"}';
  retreat jsonb := '{"to":"Across the bridge"}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Hedge","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'magic_find','Book','{"key":"wood","code":"thicket"}');
    UPDATE cairn.fighters SET unit=unit||'{"hp":20,"max_hp":20}' WHERE campaign_id=cid;
    s := cairn.play(cid,3,'fight','Pack','{"name":"Pack","members":{
      "a":{"name":"A","hp":6,"str":9,"wil":1,"armor":0,"die":4},
      "b":{"name":"B","hp":6,"str":8,"wil":15,"armor":0,"die":4}}}')->'turn';
    z := cairn.play(cid,4,'cast','Thorns',spell);
    IF z IS DISTINCT FROM cairn.play(cid,4,'cast','Thorns',spell)
       OR z#>>'{result,counter_prevented}' IS DISTINCT FROM 'true'
       OR z->'result' ?| ARRAY['counter','counters']
       OR z#>'{turn,fighter,hp}' IS DISTINCT FROM s#>'{fighter,hp}'
       OR z#>'{turn,foe,members}' IS DISTINCT FROM s#>'{foe,members}'
       OR (z#>>'{turn,foe,round}')::int IS DISTINCT FROM (s#>>'{foe,round}')::int+1 THEN
      RAISE EXCEPTION 'blocked group counter changed HP or spent the wrong number of rounds'; END IF;
    z := cairn.play(cid,5,'escape','Retreat',retreat);
    passed := cairn.save_success((z#>>'{result,retreat,roll}')::int,(s#>>'{fighter,dex}')::int);
    IF z IS DISTINCT FROM cairn.play(cid,5,'escape','Retreat',retreat)
       OR passed IS NULL OR z#>'{result,retreat,success}' IS DISTINCT FROM to_jsonb(passed)
       OR (cairn.active_encounter(cid) IS NULL) IS DISTINCT FROM passed
       OR (z->'result' ? 'counters') IS DISTINCT FROM (NOT passed)
       OR (NOT passed AND (z#>'{result,counters,@,dice}' ?& ARRAY['a','b']) IS NOT TRUE) THEN
      RAISE EXCEPTION 'retreat lock or volley mismatch'; END IF;
    RAISE SQLSTATE 'PG162' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PG162' THEN NULL;
  END;
END $$;
