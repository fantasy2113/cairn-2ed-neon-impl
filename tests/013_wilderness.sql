DO $$
BEGIN
  IF (SELECT api_version FROM cairn.instant_start)<>13 OR (SELECT api_version FROM cairn.start_context)<>13 THEN
    RAISE EXCEPTION 'expected API 13'; END IF;
END $$;

-- Check the full printed weather grid, with and without a preceding extreme.
DO $$
DECLARE
  row_data record;
  n int;
  prior boolean;
  rolled text;
  effective text;
  expected jsonb;
  actual jsonb;
BEGIN
  BEGIN
    IF (SELECT count(*) FROM cairn.weather_table)<>24 THEN
      RAISE EXCEPTION 'expected exactly 24 weather entries';
    END IF;
    FOR row_data IN SELECT * FROM (VALUES
      ('spring',ARRAY['nice','fair','fair','unpleasant','inclement','extreme']),
      ('summer',ARRAY['nice','nice','fair','unpleasant','inclement','extreme']),
      ('fall',ARRAY['fair','fair','unpleasant','inclement','inclement','extreme']),
      ('winter',ARRAY['fair','unpleasant','inclement','inclement','extreme','extreme'])
    ) AS seasons(season,faces) LOOP
      FOR n IN 1..6 LOOP
        rolled := row_data.faces[n];
        IF (SELECT weather FROM cairn.weather_table WHERE season=row_data.season AND face=n)
            IS DISTINCT FROM rolled THEN
          RAISE EXCEPTION 'weather grid error for % roll %',row_data.season,n;
        END IF;
        FOREACH prior IN ARRAY ARRAY[false,true] LOOP
          effective := CASE WHEN prior AND rolled='extreme' THEN 'catastrophic' ELSE rolled END;
          SELECT to_jsonb(e) INTO STRICT expected FROM (VALUES
            ('nice','Schön',false,false,0,0,0),
            ('fair','Mild',false,false,0,0,0),
            ('unpleasant','Unangenehm',true,false,0,0,0),
            ('inclement','Unwirtlich',true,false,1,0,0),
            ('extreme','Extrem',false,false,1,1,1),
            ('catastrophic','Katastrophal',false,true,0,0,0)
          ) AS e(weather,name,choice,blocked,terrain_step,delay,fatigue) WHERE e.weather=effective;
          expected := expected||jsonb_build_object('season',row_data.season,'face',n,'raw',rolled);
          actual := cairn.weather_result(row_data.season,n,prior);
          IF actual IS DISTINCT FROM expected THEN
            RAISE EXCEPTION 'wrong weather for % roll %, previous extreme % (expected %, got %)',
              row_data.season,n,prior,expected,actual;
          END IF;
        END LOOP;
      END LOOP;
    END LOOP;

    FOR row_data IN SELECT * FROM (VALUES
      (NULL,1,false),('autumn',1,false),('Winter',1,false),('summer',NULL,true),
      ('winter',0,false),('spring',7,false),('fall',6,NULL)
    ) AS invalid(season,face,prev) LOOP
      BEGIN
        PERFORM cairn.weather_result(row_data.season,row_data.face,row_data.prev);
        RAISE SQLSTATE 'PW130' USING MESSAGE='accepted invalid weather '||row_data::text;
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;

    IF (SELECT array_agg(face ORDER BY face) FROM cairn.wild_events)
         IS DISTINCT FROM ARRAY[1,2,3,4,5,6]
       OR (SELECT array_agg(kind ORDER BY face) FROM cairn.wild_events)
         IS DISTINCT FROM ARRAY['encounter','sign','environment','loss','exhaustion','discovery']
       OR (SELECT array_agg(name ORDER BY face) FROM cairn.wild_events)
         IS DISTINCT FROM ARRAY['Begegnung','Spur','Veränderung','Verlust','Erschöpfung','Entdeckung']
       OR EXISTS (SELECT FROM cairn.wild_events WHERE cairn.has_content(guidance) IS NOT TRUE) THEN
      RAISE EXCEPTION 'incomplete wilderness event table';
    END IF;
    RAISE SQLSTATE 'PW131' USING MESSAGE='roll back weather and event checks';
  EXCEPTION WHEN SQLSTATE 'PW131' THEN NULL;
  END;
END $$;

-- Every profile with omitted extra and each explicit value. Reject forged
-- results, malformed profiles and numeric strings before computing costs.
DO $$
DECLARE
  r record;
  profile jsonb;
  expected jsonb;
  bad jsonb;
BEGIN
  BEGIN
    FOR r IN
      SELECT * FROM (VALUES ('road',0,0),('trail',1,2),('wild',2,3)) AS p(path,cost,risk)
      CROSS JOIN (VALUES ('short',1),('medium',2),('long',3)) AS d(distance,watches)
      CROSS JOIN (VALUES ('easy',0),('tough',1),('perilous',2)) AS t(terrain,terrain_rank)
      CROSS JOIN (VALUES (NULL),(0),(1),(2)) AS x(extra)
    LOOP
      profile := jsonb_strip_nulls(jsonb_build_object(
        'path',r.path,'distance',r.distance,'terrain',r.terrain,'extra',r.extra));
      expected := profile||jsonb_build_object('base',r.cost+r.watches+r.terrain_rank+coalesce(r.extra,0),
        'terrain_rank',r.terrain_rank,'risk',r.risk);
      IF cairn.route_stats(profile) IS DISTINCT FROM expected THEN
        RAISE EXCEPTION 'wrong route calculation for %',profile;
      END IF;
    END LOOP;
    profile := '{"path":"trail","distance":"medium","terrain":"tough"}';
    FOREACH bad IN ARRAY ARRAY[
      NULL::jsonb,'null','false','2','"trail"','[]','{}',jsonb_build_array(profile),
      profile-'path',profile-'distance',profile-'terrain',
      profile||'{"path":null}',profile||'{"distance":null}',profile||'{"terrain":null}',
      profile||'{"path":"river"}',profile||'{"distance":"far"}',profile||'{"terrain":"hard"}',
      profile||'{"path":["road"]}',profile||'{"distance":1}',profile||'{"terrain":false}',
      profile||'{"extra":null}',profile||'{"extra":"1"}',profile||'{"extra":true}',
      profile||'{"extra":-1}',profile||'{"extra":3}',profile||'{"extra":1.5}',
      profile||'{"extra":2147483648}',profile||'{"key":"pass"}',profile||'{"base":0}',
      profile||'{"terrain_rank":0}',profile||'{"risk":0}'
    ] LOOP
      BEGIN
        PERFORM cairn.route_stats(bad);
        RAISE SQLSTATE 'PW130' USING MESSAGE='accepted invalid route '||coalesce(bad::text,'SQL NULL');
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    RAISE SQLSTATE 'PW131' USING MESSAGE='roll back route checks';
  EXCEPTION WHEN SQLSTATE 'PW131' THEN NULL;
  END;
END $$;

-- A Half Witch can carry more than six uses. Keep exactly two free slots
-- before claiming the cache, regardless of the rolled stories and bond.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  state jsonb;
  reply jsonb;
  stock jsonb := '{"npc":"ida","product":"supplies","quantity":6}';
  pair jsonb := '{"npc":"ida","product":"supplies","quantity":2}';
  three jsonb := '{"npc":"ida","product":"supplies","quantity":3}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Rations","background":11}');
    IF cairn.supply_limit(cid) IS DISTINCT FROM 6 THEN
      RAISE EXCEPTION 'a draft changed the supply limit'; END IF;
    state := cairn.play(cid,2,'finish','Confirm','{"hero":"Sabine","leave":[1,3,4]}')->'turn';
    PERFORM cairn.play(cid,3,'take','Fill pack',jsonb_build_object(
      'item','coil_rope','quantity',(state#>>'{pack,free}')::int-2));
    PERFORM cairn.play(cid,4,'location_add','Port','{"key":"port","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,5,'travel','Docks','{"to":"port"}');
    PERFORM cairn.play(cid,6,'npc_add','Trader','{"key":"ida","name":"Ida","location":"port","description":"Trader"}');
    PERFORM cairn.play(cid,7,'shop_offer','Food',stock);
    PERFORM cairn.play(cid,8,'loot_register','Bread','{"key":"cache","coins":4,"supplies":6,"quantity":0}');
    IF cairn.supply_limit(cid) IS DISTINCT FROM 30 OR cairn.supply_room(cid) IS DISTINCT FROM 6
       OR (cairn.turn(cid) @> '{"supplies":3,"pack":{"used":8,"ration_slots":1}}') IS NOT TRUE
       OR cairn.economy_snapshot(cid)#>>'{claimable,0,source_key}' IS DISTINCT FROM 'cache' THEN
      RAISE EXCEPTION 'two free slots should allow six more uses'; END IF;
    reply := cairn.play(cid,9,'loot_claim','Bread','{"key":"cache"}');
    IF (reply->'turn' @> '{"supplies":9,"pack":{"used":10,"ration_slots":3}}') IS NOT TRUE
       OR cairn.supply_room(cid) IS DISTINCT FROM 0
       OR reply IS DISTINCT FROM cairn.play(cid,9,'loot_claim','Bread','{"key":"cache"}') THEN
      RAISE EXCEPTION 'ration claim or replay changed capacity'; END IF;
    reply := cairn.play(cid,10,'wait','Nightfall','{"hours":12}');
    IF (reply @> '{"result":{"time":{"supplies_used":1}},"turn":{"supplies":8,"pack":{"ration_slots":3}}}') IS NOT TRUE
       OR cairn.supply_room(cid) IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'ordinary clock lost the partial ration bundle'; END IF;
    state := cairn.play(cid,11,'sell','One portion','{"npc":"ida","product":"supplies","quantity":1}')->'turn';
    IF (state @> '{"supplies":7,"pack":{"used":10,"ration_slots":3}}') IS NOT TRUE
       OR cairn.supply_room(cid) IS DISTINCT FROM 2 THEN
      RAISE EXCEPTION 'sale should leave two uses free in the last slot'; END IF;
    BEGIN
      PERFORM cairn.play(cid,12,'buy','Overflow',three);
      RAISE SQLSTATE 'PS131' USING MESSAGE='fourth bundle fit a full pack';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM<>'inventory capacity exceeded' THEN RAISE; END IF;
    END;
    IF state IS DISTINCT FROM cairn.turn(cid)
       OR cairn.economy_snapshot(cid)#>>'{local_shop,0,quantity}' IS DISTINCT FROM '7' THEN
      RAISE EXCEPTION 'failed purchase changed balance or stock'; END IF;
    reply := cairn.play(cid,12,'buy','Fill bundle',pair);
    IF (reply->'turn' @> '{"supplies":9,"pack":{"used":10,"ration_slots":3}}') IS NOT TRUE
       OR cairn.supply_room(cid) IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'could not refill a partial bundle at full load'; END IF;

    -- The prior generation still exists. Its origin must not raise either
    -- the ordinary successor's limit or the limit after ready without origin.
    PERFORM cairn.play(cid,13,'retire','Successor','{"name":"Jan","vigor":1,"finesse":1,"insight":0}');
    PERFORM cairn.play(cid,14,'loot_register','Bread','{"key":"extra","coins":0,"supplies":3,"quantity":0}');
    IF cairn.supply_limit(cid) IS DISTINCT FROM 6 OR cairn.supply_room(cid) IS DISTINCT FROM 2
       OR cairn.economy_snapshot(cid)->'claimable' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'successor inherited the prior ration limit'; END IF;
    PERFORM cairn.play(cid,15,'roll','Roll');
    PERFORM cairn.play(cid,16,'ready','Begin');
    state := cairn.play(cid,17,'buy','Six uses',pair)->'turn';
    IF (state @> '{"supplies":6,"pack":{"used":0,"ration_slots":0}}') IS NOT TRUE
       OR cairn.supply_limit(cid) IS DISTINCT FROM 6 OR cairn.supply_room(cid) IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'legacy fighter charged slots or has the wrong limit'; END IF;
    BEGIN
      PERFORM cairn.play(cid,18,'loot_claim','Overflow','{"key":"extra"}');
      RAISE SQLSTATE 'PS131' USING MESSAGE='legacy fighter exceeded six supplies';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM<>'supply balance out of bounds' THEN RAISE; END IF;
    END;
    IF state IS DISTINCT FROM cairn.turn(cid)
       OR cairn.economy_snapshot(cid)->>'unclaimed_reward_count' IS DISTINCT FROM '1' THEN
      RAISE EXCEPTION 'refused reward consumed the claim'; END IF;
    RAISE SQLSTATE 'PS132' USING MESSAGE='roll back ration capacity';
  EXCEPTION WHEN SQLSTATE 'PS132' THEN NULL;
  END;
END $$;

-- A purchase can make space by reducing the purse below 100 coins.
-- Fix an empty starter kit so every slot can be used for food.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  state jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Capacity","background":11}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data,'[]') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Confirm','{"hero":"Sabine"}');
    IF cairn.supply_room(cid) IS DISTINCT FROM 27 THEN
      RAISE EXCEPTION 'empty gear should leave room for 27 more uses'; END IF;
    PERFORM cairn.play(cid,3,'backpack','Remove','{"worn":false}');
    IF cairn.supply_room(cid) IS DISTINCT FROM 9 THEN
      RAISE EXCEPTION 'ignored four-slot capacity'; END IF;
    PERFORM cairn.play(cid,4,'backpack','Restore','{"worn":true}');
    PERFORM cairn.play(cid,5,'location_add','Port','{"key":"port","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,6,'travel','Docks','{"to":"port"}');
    PERFORM cairn.play(cid,7,'npc_add','Trader','{"key":"ida","name":"Ida","location":"port","description":"Trader"}');
    PERFORM cairn.play(cid,8,'shop_offer','Food','{"npc":"ida","product":"supplies","quantity":6}');
    UPDATE cairn.campaigns SET coins=100,supplies=27 WHERE id=cid;
    IF cairn.supply_room(cid) IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'ignored purse'; END IF;
    state := cairn.play(cid,9,'buy','Spend coins','{"npc":"ida","product":"supplies","quantity":3}')->'turn';
    IF (state @> '{"supplies":30,"coins":94,"pack":{"used":10,"ration_slots":10,"coin_slots":0}}') IS NOT TRUE
       OR cairn.supply_room(cid) IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'purchase failed to reuse purse slot'; END IF;
    BEGIN
      PERFORM cairn.play(cid,10,'buy','Overflow','{"npc":"ida","product":"supplies","quantity":1}');
      RAISE SQLSTATE 'PS133' USING MESSAGE='accepted a 31st use';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM<>'supply balance out of bounds' THEN RAISE; END IF;
    END;
    BEGIN
      PERFORM cairn.play(cid,10,'loot_register','Too large','{"key":"big","coins":0,"supplies":7,"quantity":0}');
      RAISE SQLSTATE 'PS133' USING MESSAGE='reward size grew with pack capacity';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    PERFORM cairn.play(cid,10,'wait','Nightfall','{"hours":12}');
    PERFORM cairn.play(cid,11,'exhaust','Climb');
    state := cairn.play(cid,12,'release','Drop two','{"item":"rations"}')->'turn';
    IF (state @> '{"supplies":27,"pack":{"used":10,"ration_slots":9,"fatigue":1}}') IS NOT TRUE
       OR cairn.supply_room(cid) IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'slot released for Fatigue was counted twice'; END IF;
    RAISE SQLSTATE 'PS134' USING MESSAGE='roll back purse exchange';
  EXCEPTION WHEN SQLSTATE 'PS134' THEN NULL;
  END;
END $$;

-- A two-hour legacy link takes two full watches on a medium road journey.
-- Keep real event rolls, but resolve every face without spending supplies.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  season jsonb := '{"season":"spring"}';
  plan jsonb := '{"to":"b","path":"road","terrain":"easy","distance":"medium"}';
  step_data jsonb := '{"action":"travel"}';
  start_state jsonb; reply jsonb; state jsonb; first_result jsonb; answer jsonb;
  face int; bad record; v int := 8;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Crossing","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Mill','{"key":"a","name":"Mill","description":"Wheels"}');
    PERFORM cairn.play(cid,3,'location_add','Port','{"key":"b","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,4,'link_add','Road','{"from":"a","to":"b","hours":2}');
    start_state := cairn.play(cid,5,'travel','First placement','{"to":"a"}')->'turn';
    reply := cairn.play(cid,6,'wilderness','Spring',season);
    IF (reply->'turn' @> '{"version":7,"place":"Mill","wild":{"watch":"morning","pending":[]}}') IS NOT TRUE
       OR jsonb_typeof(reply#>'{turn,wild,weather}') IS DISTINCT FROM 'object'
       OR reply IS DISTINCT FROM cairn.play(cid,6,'wilderness','Spring',season) THEN
      RAISE EXCEPTION 'wrong start of expedition or unstable weather'; END IF;
    UPDATE cairn.weather_days SET data=cairn.weather_result('spring',1,false) WHERE campaign_id=cid;
    IF NOT FOUND THEN RAISE EXCEPTION 'missing day weather'; END IF;
    reply := cairn.play(cid,7,'route','To port',plan);
    IF reply IS DISTINCT FROM cairn.play(cid,7,'route','To port',plan)
       OR reply#>'{turn,clock}' IS DISTINCT FROM start_state->'clock' THEN
      RAISE EXCEPTION 'planning spent time or replayed differently'; END IF;

    -- Try ordinary movement and clock commands both before and during an event.
    FOR n IN 0..2 LOOP
      IF n>0 THEN
        reply := cairn.play(cid,v,'watch','March',step_data);
        face := (reply#>>'{turn,wild,pending,0,face}')::int;
        IF (face BETWEEN 1 AND 6) IS NOT TRUE
           OR reply IS DISTINCT FROM cairn.play(cid,v,'watch','March',step_data) THEN
          RAISE EXCEPTION 'missing or unstable travel event %',n; END IF;
        IF n=1 THEN first_result := reply->'result'; END IF;
        v := v+1;
      END IF;
      state := reply->'turn';
      IF state IS DISTINCT FROM cairn.turn(cid) OR state->'version' IS DISTINCT FROM to_jsonb(v)
         OR state#>>'{wild,watch}' IS DISTINCT FROM (ARRAY['morning','afternoon','night'])[n+1]
         OR jsonb_array_length(state#>'{wild,pending}') IS DISTINCT FROM least(n,1)
         OR (SELECT location_key FROM cairn.world_position WHERE campaign_id=cid)
            IS DISTINCT FROM (CASE WHEN n<2 THEN 'a' ELSE 'b' END)
         OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid) IS DISTINCT FROM 8*n
         OR state->'supplies' IS DISTINCT FROM start_state->'supplies' THEN
        RAISE EXCEPTION 'wrong time, position, supplies or queue after % watches',n; END IF;
      FOR bad IN SELECT * FROM (VALUES
        ('enter','{"room":"Gate"}'::jsonb),('camp','{"safe_rest":true}'),('wait','{"hours":1}'),
        ('explore','{"hours":1}'),('travel',jsonb_build_object('to',CASE WHEN n<2 THEN 'b' ELSE 'a' END)),
        ('watch',step_data),('end_wild','{}')
      ) AS attempts(kind,data) WHERE n>0 OR kind NOT IN ('watch','end_wild') LOOP
        BEGIN
          PERFORM cairn.play(cid,v,bad.kind,'Bypass',bad.data);
          RAISE SQLSTATE 'PJ131' USING MESSAGE='bypassed expedition via '||bad.kind;
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
      END LOOP;
      IF state IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'blocked action changed state'; END IF;
      IF n=0 THEN CONTINUE; END IF;
      answer := CASE WHEN face IN (4,5) THEN '{"choice":"fatigue"}'::jsonb ELSE '{}'::jsonb END;
      reply := cairn.play(cid,v,'wild_event','Deal with event',answer);
      IF reply#>'{turn,wild,pending}' IS DISTINCT FROM '[]'::jsonb
         OR reply#>'{turn,clock}' IS DISTINCT FROM state->'clock'
         OR reply#>'{turn,supplies}' IS DISTINCT FROM state->'supplies'
         OR reply IS DISTINCT FROM cairn.play(cid,v,'wild_event','Deal with event',answer) THEN
        RAISE EXCEPTION 'wrong resolution or replay for face %',face; END IF;
      v := v+1;
    END LOOP;
    reply := cairn.play(cid,v,'end_wild','At the docks');
    IF (reply->'turn' @> '{"version":13,"wild":null,"place":"Port"}') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,v,'end_wild','At the docks')
       OR cairn.play(cid,8,'watch','March',step_data) IS DISTINCT FROM
          jsonb_build_object('result',first_result,'turn',reply->'turn')
       OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>14 THEN
      RAISE EXCEPTION 'exit or historical replay changed journey'; END IF;
    RAISE SQLSTATE 'PJ132' USING MESSAGE='roll back journey';
  EXCEPTION WHEN SQLSTATE 'PJ132' THEN NULL;
  END;
END $$;

-- Distinguish stale actions from UUID collisions and exact retries. Test
-- malformed route fields against a real link before any route is active.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); cmd uuid := gen_random_uuid();
  season jsonb := '{"season":"spring"}';
  plan jsonb := '{"to":"b","path":"road","terrain":"easy","distance":"medium"}';
  original jsonb; state jsonb; bad record;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Path","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Mill','{"key":"a","name":"Mill","description":"Wheels"}');
    PERFORM cairn.play(cid,3,'location_add','Port','{"key":"b","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,4,'link_add','Road','{"from":"a","to":"b"}');
    PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
    FOR bad IN SELECT value FROM jsonb_array_elements('[{"season":null},{"season":12},
          {"season":"unknown"},{"season":"spring","roll":1}]') LOOP
      BEGIN
        PERFORM cairn.wild_action(cid,6,gen_random_uuid(),'wilderness','Spring',bad.value);
        RAISE SQLSTATE 'PJ133' USING MESSAGE='invalid season accepted '||bad.value::text;
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    original := cairn.wild_action(cid,6,cmd,'wilderness','Spring',season);
    BEGIN
      PERFORM cairn.wild_action(cid,6,cmd,'wilderness','Spring','{"season":"winter"}');
      RAISE SQLSTATE 'PJ133' USING MESSAGE='command ID reused';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM<>'command ID reused with different payload' THEN RAISE; END IF;
    END;
    BEGIN
      PERFORM cairn.wild_action(cid,6,gen_random_uuid(),'route','To port',plan);
      RAISE SQLSTATE 'PJ133' USING MESSAGE='stale route accepted';
    EXCEPTION WHEN serialization_failure THEN NULL;
    END;
    UPDATE cairn.weather_days SET data=cairn.weather_result('spring',1,false) WHERE campaign_id=cid;
    state := cairn.turn(cid);
    FOR bad IN SELECT * FROM (VALUES
      ('route',plan||'{"path":"fly"}'::jsonb),('route',plan||'{"terrain":null}'::jsonb),
      ('route',plan||'{"distance":2}'::jsonb),('route',plan||'{"to":"unknown"}'::jsonb),
      ('route',plan||'{"to":"a"}'::jsonb),('route',plan||'{"hours":0}'::jsonb),
      ('watch','{}'),('watch','{"action":"fly"}'),('watch','{"action":"travel"}'),
      ('wild_event','{}')
    ) AS attempts(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,7,bad.kind,'Invalid',bad.data);
        RAISE SQLSTATE 'PJ133' USING MESSAGE='accepted '||bad.kind||' '||bad.data;
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    IF state IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid actions changed state'; END IF;
    state := cairn.play(cid,7,'route','To port',plan)->'turn';
    IF original IS DISTINCT FROM cairn.wild_action(cid,6,cmd,'wilderness','Spring',season)
       OR state IS DISTINCT FROM cairn.turn(cid)
       OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>9 THEN
      RAISE EXCEPTION 'direct replay changed the original roll or rewound state'; END IF;
    RAISE SQLSTATE 'PJ134' USING MESSAGE='roll back expedition guards';
  EXCEPTION WHEN SQLSTATE 'PJ134' THEN NULL;
  END;
END $$;

-- A short road in inclement weather costs one extra terrain step and
-- one chosen delay. Neither charge should repeat on the afternoon watch.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  plan jsonb := '{"to":"b","path":"road","terrain":"easy","distance":"short"}';
  march jsonb := '{"action":"travel","weather":"delay"}';
  reply jsonb; answer jsonb; face int;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Rain","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Mill','{"key":"a","name":"Mill","description":"Wheels"}');
    PERFORM cairn.play(cid,3,'location_add','Port','{"key":"b","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,4,'link_add','Road','{"from":"a","to":"b"}');
    PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,6,'wilderness','Spring','{"season":"spring"}');
    UPDATE cairn.weather_days SET data=cairn.weather_result('spring',5,false) WHERE campaign_id=cid;
    PERFORM cairn.play(cid,7,'route','To port',plan);
    BEGIN
      PERFORM cairn.play(cid,8,'watch','Ignore weather','{"action":"travel"}');
      RAISE SQLSTATE 'PJ135' USING MESSAGE='bypassed weather choice';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    reply := cairn.play(cid,8,'watch','Wade through mud',march);
    face := (reply#>>'{turn,wild,pending,0,face}')::int;
    IF (reply->'turn' @> '{"place":"Mill","pack":{"fatigue":0},"wild":{"watch":"afternoon",
         "course":{"remaining":2},"debt":0,"weather":{"weather":"inclement"}}}') IS NOT TRUE
       OR (face BETWEEN 1 AND 6) IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,8,'watch','Wade through mud',march) THEN
      RAISE EXCEPTION 'wrong weather delay, terrain cost or replay'; END IF;
    answer := CASE WHEN face IN (4,5) THEN '{"choice":"fatigue"}'::jsonb ELSE '{}'::jsonb END;
    PERFORM cairn.play(cid,9,'wild_event','Deal with event',answer);
    reply := cairn.play(cid,10,'watch','Carry on','{"action":"travel"}');
    IF (reply->'turn' @> '{"place":"Mill","wild":{"watch":"night","course":{"remaining":1}}}') IS NOT TRUE
       OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid) IS DISTINCT FROM 16 THEN
      RAISE EXCEPTION 'repeat weather penalty on same journey'; END IF;
    RAISE SQLSTATE 'PJ136' USING MESSAGE='roll back inclement travel';
  EXCEPTION WHEN SQLSTATE 'PJ136' THEN NULL;
  END;
END $$;

-- Re-enter on the same day. Two consecutive choices of delay must cost
-- two separate watches, each followed by a fresh event before proceeding.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); v int := 9;
  season jsonb := '{"season":"spring"}';
  weather_data jsonb := cairn.weather_result('spring',1,false);
  choice jsonb := '{"choice":"delay"}'; cost jsonb := '{"action":"delay"}';
  reply jsonb; answer jsonb; face int;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Obstacles","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Mill','{"key":"a","name":"Mill","description":"Wheels"}');
    PERFORM cairn.play(cid,3,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,4,'wilderness','Spring',season);
    UPDATE cairn.weather_days SET data=weather_data WHERE campaign_id=cid;
    PERFORM cairn.play(cid,5,'end_wild','Pause');
    reply := cairn.play(cid,6,'wilderness','Continue',season);
    IF reply#>'{turn,wild,weather}' IS DISTINCT FROM weather_data
       OR (SELECT count(*) FROM cairn.weather_days WHERE campaign_id=cid)<>1 THEN
      RAISE EXCEPTION 'new weather on same-day return'; END IF;
    UPDATE cairn.expeditions SET pending='[{"face":5},{"face":4}]' WHERE campaign_id=cid;
    reply := cairn.play(cid,7,'wild_event','Wait out obstacle',choice);
    IF reply#>'{turn,wild,pending}' IS DISTINCT FROM '[{"face":4}]'::jsonb
       OR reply#>>'{turn,wild,debt}' IS DISTINCT FROM '1'
       OR reply IS DISTINCT FROM cairn.play(cid,7,'wild_event','Wait out obstacle',choice) THEN
      RAISE EXCEPTION 'first delay skipped queue or counted twice'; END IF;
    reply := cairn.play(cid,8,'wild_event','Recover lost time',choice);
    IF (reply#>'{turn,wild}' @> '{"debt":2,"watch":"morning","pending":[]}') IS NOT TRUE
       OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid) IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'delays did not stack or spent time early'; END IF;
    FOR n IN 1..2 LOOP
      BEGIN
        PERFORM cairn.play(cid,v,'end_wild','Skip delay');
        RAISE SQLSTATE 'PJ137' USING MESSAGE='abandoned unpaid delay';
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
      reply := cairn.play(cid,v,'watch','Wait',cost);
      face := (reply#>>'{turn,wild,pending,0,face}')::int;
      IF (face BETWEEN 1 AND 6) IS NOT TRUE
         OR jsonb_array_length(reply#>'{turn,wild,pending}') IS DISTINCT FROM 1
         OR reply#>'{turn,wild,debt}' IS DISTINCT FROM to_jsonb(2-n)
         OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid) IS DISTINCT FROM n*8
         OR reply IS DISTINCT FROM cairn.play(cid,v,'watch','Wait',cost) THEN
        RAISE EXCEPTION 'wrong delay cost or missing event %',n; END IF;
      answer := CASE WHEN face IN (4,5) THEN '{"choice":"fatigue"}'::jsonb ELSE '{}'::jsonb END;
      reply := cairn.play(cid,v+1,'wild_event','Deal with event',answer);
      IF reply#>'{turn,wild,pending}' IS DISTINCT FROM '[]'::jsonb
         OR reply#>'{turn,wild,debt}' IS DISTINCT FROM to_jsonb(2-n) THEN
        RAISE EXCEPTION 'ordinary event resolution changed debt'; END IF;
      v := v+2;
    END LOOP;
    reply := cairn.play(cid,v,'end_wild','Clear road');
    IF (reply->'turn' @> '{"version":14,"place":"Mill","wild":null}') IS NOT TRUE THEN
      RAISE EXCEPTION 'unable to end after two delays'; END IF;
    RAISE SQLSTATE 'PJ138' USING MESSAGE='roll back delays';
  EXCEPTION WHEN SQLSTATE 'PJ138' THEN NULL;
  END;
END $$;

-- A wild path with +3 risk always loses the way. Travel still advances
-- the course. Finding the way again can complete the last leg, never two.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  plan jsonb := '{"to":"b","path":"wild","terrain":"easy","distance":"short","risk_delta":3}';
  march jsonb := '{"action":"travel"}'; orient jsonb := '{"action":"orient"}';
  reply jsonb; answer jsonb; face int; left_before int;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Thicket","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Mill','{"key":"a","name":"Mill","description":"Wheels"}');
    PERFORM cairn.play(cid,3,'location_add','Port','{"key":"b","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,4,'link_add','Road','{"from":"a","to":"b"}');
    PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,6,'wilderness','Spring','{"season":"spring"}');
    UPDATE cairn.weather_days SET data=cairn.weather_result('spring',1,false) WHERE campaign_id=cid;
    reply := cairn.play(cid,7,'route','To port',plan);
    IF reply#>>'{turn,wild,course,remaining}' IS DISTINCT FROM '3' THEN
      RAISE EXCEPTION 'wrong initial wild path length'; END IF;
    FOREACH left_before IN ARRAY ARRAY[3,1] LOOP
      BEGIN
        IF left_before=1 THEN
          UPDATE cairn.expeditions SET course=jsonb_set(course,'{remaining}','1') WHERE campaign_id=cid;
        END IF;
        reply := cairn.play(cid,8,'watch','Into the woods',march);
        face := (reply#>>'{turn,wild,pending,0,face}')::int;
        IF (reply->'turn' @> '{"place":"Mill","wild":{"lost":true,"watch":"afternoon"}}') IS NOT TRUE
           OR reply#>'{turn,wild,course,remaining}' IS DISTINCT FROM to_jsonb(left_before-1)
           OR (face BETWEEN 1 AND 6) IS NOT TRUE
           OR reply IS DISTINCT FROM cairn.play(cid,8,'watch','Into the woods',march) THEN
          RAISE EXCEPTION 'lost travel discarded progress or arrived early'; END IF;
        answer := CASE WHEN face IN (4,5) THEN '{"choice":"fatigue"}'::jsonb ELSE '{}'::jsonb END;
        PERFORM cairn.play(cid,9,'wild_event','Deal with event',answer);
        BEGIN
          PERFORM cairn.play(cid,10,'watch','Ignore navigation',march);
          RAISE SQLSTATE 'PJ139' USING MESSAGE='travelled while lost';
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
        reply := cairn.play(cid,10,'watch','Find the way',orient);
        IF (reply#>'{turn,wild}' @> '{"watch":"night","lost":false}') IS NOT TRUE
           OR jsonb_array_length(reply#>'{turn,wild,pending}') IS DISTINCT FROM 1
           OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid) IS DISTINCT FROM 16
           OR (SELECT location_key FROM cairn.world_position WHERE campaign_id=cid)
               IS DISTINCT FROM (CASE WHEN left_before=1 THEN 'b' ELSE 'a' END)
           OR (left_before=1 AND reply#>'{turn,wild,course}' IS DISTINCT FROM 'null'::jsonb)
           OR (left_before=3 AND reply#>>'{turn,wild,course,remaining}' IS DISTINCT FROM '2')
           OR reply IS DISTINCT FROM cairn.play(cid,10,'watch','Find the way',orient) THEN
          RAISE EXCEPTION 'orientation changed journey incorrectly, initial watches %',left_before; END IF;
        RAISE SQLSTATE 'PJ13A' USING MESSAGE='roll back navigation branch';
      EXCEPTION WHEN SQLSTATE 'PJ13A' THEN NULL;
      END;
    END LOOP;
    RAISE SQLSTATE 'PJ13B' USING MESSAGE='roll back navigation';
  EXCEPTION WHEN SQLSTATE 'PJ13B' THEN NULL;
  END;
END $$;

-- Night travel, extreme weather and the deprivation clock all cause
-- Fatigue on the same watch. Each release has its own player decision.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  march jsonb := '{"action":"travel"}';
  loss jsonb := '{"item":"coil_rope"}';
  reply jsonb;
  state jsonb;
  queued jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Demo","background":11}');
    -- Nine removable items plus the starting bundle make ten slots.
    UPDATE cairn.character_origins
      SET data=cairn.prepare_kit(data,to_jsonb(array_fill('coil_rope'::text,ARRAY[9])))
      WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Confirm','{"hero":"Test"}');
    PERFORM cairn.play(cid,3,'location_add','Mill','{"key":"a","name":"Mill","description":"Wheels"}');
    PERFORM cairn.play(cid,4,'location_add','Port','{"key":"b","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,5,'link_add','Road','{"from":"a","to":"b"}');
    PERFORM cairn.play(cid,6,'travel','First placement','{"to":"a"}');
    UPDATE cairn.campaigns SET elapsed_hours=16 WHERE id=cid;
    PERFORM cairn.play(cid,7,'wilderness','Spring','{"season":"spring"}');
    UPDATE cairn.weather_days SET data=cairn.weather_result('spring',6,false) WHERE campaign_id=cid;
    PERFORM cairn.play(cid,8,'route','To port','{"to":"b","path":"road","distance":"short","terrain":"easy"}');
    UPDATE cairn.fighters SET needs=ARRAY['water'],unit=unit||'{"deprived":true}'::jsonb,
      next_fatigue_at=24 WHERE campaign_id=cid;
    IF (cairn.turn(cid) @> '{"wild":{"watch":"night","pending":[]},"pack":{"used":10,
        "deprived":true,"needs":["water"],"due_in":8,"fatigue":0,"pending":false}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'expected a full pack with deprivation due after the night watch'; END IF;

    reply := cairn.play(cid,9,'watch','Night march',march);
    queued := reply#>'{turn,wild,pending}';
    IF jsonb_array_length(queued) IS DISTINCT FROM 2
       OR reply IS DISTINCT FROM cairn.play(cid,9,'watch','Night march',march) THEN
      RAISE EXCEPTION 'expected two stable night events'; END IF;
    FOR n IN 0..3 LOOP
      IF n>0 THEN
        reply := cairn.play(cid,9+n,'release','Leave rope',loss);
        IF reply IS DISTINCT FROM cairn.play(cid,9+n,'release','Leave rope',loss) THEN
          RAISE EXCEPTION 'release replay changed loss %',n; END IF;
      END IF;
      state := reply->'turn';
      IF state IS DISTINCT FROM cairn.turn(cid)
         OR state#>'{wild,pending}' IS DISTINCT FROM queued
         OR (state#>>'{pack,pending_count}')::int IS DISTINCT FROM 3-n
         OR (state#>>'{pack,pending}')::boolean IS DISTINCT FROM (n<3)
         OR (state#>>'{pack,fatigue}')::int IS DISTINCT FROM n
         OR (state#>>'{pack,used}')::int IS DISTINCT FROM 10
         OR (state#>>'{inventory,0,quantity}')::int IS DISTINCT FROM 9-n
         OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid) IS DISTINCT FROM 24 THEN
        RAISE EXCEPTION 'wrong Fatigue, load, time or event queue after % releases',n; END IF;
    END LOOP;
    RAISE SQLSTATE 'PW139' USING MESSAGE='roll back three simultaneous losses';
  EXCEPTION WHEN SQLSTATE 'PW139' THEN NULL;
  END;
END $$;

-- Day sleep counts, an interrupted night does not. No additional meals
-- at the old 12-hour boundary. No reroll or road bypass in a catastrophe.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; k jsonb; p jsonb; i int; bad jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Rest","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Mill','{"key":"a","name":"Mill","description":"Wheels"}');
    PERFORM cairn.play(cid,3,'location_add','Port','{"key":"b","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,4,'link_add','Road','{"from":"a","to":"b"}');
    PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,6,'wilderness','Winter','{"season":"winter"}');
    UPDATE cairn.weather_days SET data=cairn.weather_result('winter',6,true) WHERE campaign_id=cid;
    PERFORM cairn.play(cid,7,'route','To port','{"to":"b","path":"road","terrain":"easy","distance":"short"}');
    FOR bad IN SELECT value FROM jsonb_array_elements('[{"action":"travel"},{"action":"travel","weather":"delay"},
      {"action":"supply","boost":5},{"action":"supply","boost":"1"},{"action":"explore","boost":1},{"action":"camp"},
      {"action":"camp","sleep":"true"},{"action":"camp","sleep":false,"hungry":true},{"action":"orient"},{"action":"delay"}]')
    LOOP
      BEGIN
        PERFORM cairn.play(cid,8,'watch','Blocked',bad);
        RAISE SQLSTATE 'PJ13C' USING MESSAGE='accepted '||bad;
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    UPDATE cairn.fighters SET pack_fatigue=2,needs=ARRAY['sleep'],unit=unit||'{"deprived":true}' WHERE campaign_id=cid;
    FOR i IN 0..2 LOOP
      p := CASE WHEN i=0 THEN '{"action":"camp","sleep":true}'::jsonb ELSE '{"action":"explore"}'::jsonb END;
      z := cairn.play(cid,8+2*i,'watch','Stop',p);
      IF z IS DISTINCT FROM cairn.play(cid,8+2*i,'watch','Stop',p)
        OR (z->'turn' @> '{"place":"Mill","supplies":3,"pack":{"needs":[],"fatigue":0,"deprived":false}}') IS NOT TRUE
        OR jsonb_array_length(z#>'{turn,wild,pending}') IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'daytime camp or exploration charged an extra cost'; END IF;
      UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
      PERFORM cairn.play(cid,9+2*i,'wild_event','A track');
    END LOOP;
    IF z#>>'{turn,wild,day}' IS DISTINCT FROM '2'
       OR (SELECT count(*) FROM cairn.weather_days WHERE campaign_id=cid)<>2
       OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid)<>24 THEN
      RAISE EXCEPTION 'wrong weather rollover'; END IF;
    UPDATE cairn.campaigns SET elapsed_hours=40,supplies=0 WHERE id=cid;
    z := cairn.play(cid,14,'watch','No sleep','{"action":"camp","sleep":false,"hungry":true}');
    IF (z->'turn' @> '{"supplies":0,"pack":{"needs":["sleep","food"],"fatigue":1,"deprived":true},
      "wild":{"day":3,"watch":"morning"}}') IS NOT TRUE THEN RAISE EXCEPTION 'missed sleep or hunger'; END IF;
    UPDATE cairn.expeditions SET pending='[{"face":1}]' WHERE campaign_id=cid;
    p := '{"reaction":true,"encounters":["A","B","C","D","E","F"]}';
    z := cairn.play(cid,15,'wild_event','A traveler',p);
    k := z#>'{result,detail}';
    IF z IS DISTINCT FROM cairn.play(cid,15,'wild_event','A traveler',p)
       OR (k ? 'reaction') IS NOT TRUE OR k->'encounter' IS NULL
       OR k->'encounter' IS DISTINCT FROM p->'encounters'->((k->>'encounter_roll')::int-1) THEN
      RAISE EXCEPTION 'inconsistent encounter'; END IF;
    RAISE SQLSTATE 'PJ13D' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PJ13D' THEN NULL;
  END;
END $$;

-- Background effects, d12 cap, overflow, one-meal payment, torch and
-- indoor/outdoor fuel continuity. Seed the two known story bonuses.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); p jsonb; z jsonb; k jsonb; b int;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Bounty","background":11}');
    PERFORM cairn.play(cid,2,'finish','Set out','{"hero":"Eva"}');
    PERFORM cairn.play(cid,3,'location_add','Mill','{"key":"a","name":"Mill","description":"Wheels"}');
    PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,5,'wilderness','Hunt','{"season":"fall"}');
    FOREACH b IN ARRAY ARRAY[7,15,11] LOOP
      BEGIN
        IF b<>11 THEN UPDATE cairn.character_origins SET
          data=jsonb_set(jsonb_set(data,'{id}',to_jsonb(b)),'{stories,0,face}',to_jsonb(CASE b WHEN 7 THEN 3 ELSE 1 END))
          WHERE campaign_id=cid; END IF;
        p := '{"action":"supply"}';
        z := cairn.play(cid,6,'watch','Hunt',p);
        k := z#>'{result,detail}';
        IF z IS DISTINCT FROM cairn.play(cid,6,'watch','Hunt',p)
          OR (k->>'die')::int IS DISTINCT FROM (CASE WHEN b=11 THEN 4 ELSE 6 END)
          OR ((k->>'gained')::int+(k->>'left_behind')::int=3*(k->>'bundles')::int) IS NOT TRUE
          OR (z#>>'{turn,supplies}')::int IS DISTINCT FROM 3+(k->>'gained')::int THEN
          RAISE EXCEPTION 'wrong supply die or balance'; END IF;
        RAISE SQLSTATE 'PJ13E' USING MESSAGE='reset';
      EXCEPTION WHEN SQLSTATE 'PJ13E' THEN NULL; END;
    END LOOP;
    UPDATE cairn.fighters SET pack_fatigue=cairn.supply_room(cid)/3 WHERE campaign_id=cid;
    z := cairn.play(cid,6,'watch','Gather','{"action":"supply","boost":4}');
    IF (z#>'{result,detail}' @> '{"die":12,"gained":0}') IS NOT TRUE OR (z#>>'{result,detail,left_behind}')::int<3 THEN
      RAISE EXCEPTION 'full pack or die cap'; END IF;
    UPDATE cairn.expeditions SET pending='[{"face":4}]' WHERE campaign_id=cid;
    z := cairn.play(cid,7,'wild_event','Give a meal','{"choice":"ration"}');
    IF z#>>'{turn,supplies}' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'wrong payment'; END IF;
    z := cairn.play(cid,8,'wild_light','Torch','{"source":"torch"}');
    IF z#>>'{turn,wild,light,torch_uses}' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'torch ignition'; END IF;
    PERFORM cairn.play(cid,9,'end_wild','Outside');
    z := cairn.play(cid,10,'enter','Threshold','{"room":"Gate"}');
    IF (z#>'{turn,dungeon,light}' @> '{"source":"dark","torch_uses":2}') IS NOT TRUE THEN
      RAISE EXCEPTION 'light reset on entry'; END IF;
    PERFORM cairn.play(cid,11,'light','Torch','{"source":"torch"}');
    PERFORM cairn.play(cid,12,'leave','Outside');
    z := cairn.play(cid,13,'wilderness','Back','{"season":"fall"}');
    IF z#>>'{turn,wild,light,torch_uses}' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'lost dungeon ignition'; END IF;
    PERFORM cairn.play(cid,14,'wild_light','Torch','{"source":"torch"}');
    PERFORM cairn.play(cid,15,'wild_light','Snuff','{"source":"dark"}');
    IF EXISTS(SELECT FROM cairn.inventory WHERE campaign_id=cid AND item_code='torch') THEN
      RAISE EXCEPTION 'spent torch not removed'; END IF;
    RAISE SQLSTATE 'PJ13F' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PJ13F' THEN NULL;
  END;
END $$;

-- A hero carrying only Fatigue must be able to eat the food found here.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; p jsonb := '{"action":"camp","sleep":true,"foraged":true}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Stranded","background":11}');
    PERFORM cairn.play(cid,2,'finish','Set out','{"hero":"Eva"}');
    PERFORM cairn.play(cid,3,'location_add','Mill','{"key":"a","name":"Mill","description":"Wheels"}');
    PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,5,'wilderness','Hunt','{"season":"fall"}');
    DELETE FROM cairn.inventory WHERE campaign_id=cid;
    DELETE FROM cairn.magic_items WHERE campaign_id=cid;
    UPDATE cairn.campaigns SET supplies=0 WHERE id=cid;
    UPDATE cairn.fighters SET pack_fatigue=10,needs=ARRAY['food'],unit=unit||'{"deprived":true,"hp":0}'
      WHERE campaign_id=cid;
    BEGIN
      PERFORM cairn.play(cid,6,'watch','Invent food',p);
      RAISE SQLSTATE 'PJ13G' USING MESSAGE='accepted fictional food without a find';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z := cairn.play(cid,6,'watch','Berries','{"action":"supply"}');
    IF (z->'turn' @> '{"supplies":0,"wild":{"camp_meal":true,"supply_room":0}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'full pack lost a meal'; END IF;
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,7,'wild_event','A spoor');
    z := cairn.play(cid,8,'watch','Eat here',p);
    IF z IS DISTINCT FROM cairn.play(cid,8,'watch','Eat here',p)
      OR (z->'turn' @> '{"supplies":0,"pack":{"fatigue":0,"needs":[],"deprived":false},
        "wild":{"camp_meal":false,"supply_room":30}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'field meal failed to release Fatigue'; END IF;
    RAISE SQLSTATE 'PJ13H' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PJ13H' THEN NULL;
  END;
END $$;

-- A completed ordinary camp counts for this day. The last point's
-- uncollected loot is no longer within reach after departure.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; bad record;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Leave","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Mill','{"key":"a","name":"Mill","description":"Wheels"}');
    PERFORM cairn.play(cid,3,'location_add','Port','{"key":"b","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,4,'link_add','Road','{"from":"a","to":"b"}');
    PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,6,'camp','Rest','{"safe_rest":true}');
    PERFORM cairn.play(cid,7,'loot_register','Cache','{"key":"box","coins":2,"supplies":0,"quantity":0}');
    PERFORM cairn.play(cid,8,'wilderness','Summer','{"season":"summer"}');
    UPDATE cairn.weather_days SET data=cairn.weather_result('summer',1,false) WHERE campaign_id=cid;
    PERFORM cairn.play(cid,9,'route','To port','{"to":"b","path":"road","terrain":"easy","distance":"medium"}');
    IF jsonb_array_length(cairn.economy_snapshot(cid)->'claimable')<>1 THEN RAISE EXCEPTION 'missing cache'; END IF;
    PERFORM cairn.play(cid,10,'watch','Road','{"action":"travel"}');
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,11,'wild_event','A spoor');
    IF jsonb_array_length(cairn.economy_snapshot(cid)->'claimable')<>0 THEN RAISE EXCEPTION 'cache still advertised'; END IF;
    FOR bad IN SELECT * FROM (VALUES ('loot_claim','{"key":"box"}'::jsonb),
       ('check','{"attribute":"vigor","cost":"health"}')) AS t(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,12,bad.kind,'Blocked',bad.data);
        RAISE SQLSTATE 'PJ13I' USING MESSAGE='bypass '||bad.kind;
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    z := cairn.play(cid,12,'watch','Night',CASE WHEN (SELECT api_version FROM cairn.instant_start)>=20
      THEN '{"action":"travel","night_delay":0}'::jsonb ELSE '{"action":"travel"}'::jsonb END);
    IF (z->'turn' @> '{"place":"Port","pack":{"fatigue":0,"needs":[]},"wild":{"slept_day":1,"day":2}}') IS NOT TRUE
       OR jsonb_array_length(z#>'{turn,wild,pending}')<>2 THEN RAISE EXCEPTION 'did not count earlier camp'; END IF;
    RAISE SQLSTATE 'PJ13J' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PJ13J' THEN NULL;
  END;
END $$;
