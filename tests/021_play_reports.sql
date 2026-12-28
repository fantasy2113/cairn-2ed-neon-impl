DO $$
BEGIN
  IF (SELECT api_version FROM cairn.instant_start)<>21 OR (SELECT api_version FROM cairn.start_context)<>21 THEN
    RAISE EXCEPTION 'expected API 21'; END IF;
  IF (SELECT instructions FROM cairn.instant_start) NOT LIKE '%turn.place_key%kurzweg%rationen%verband%silbermoos%zuwendung%'
    OR cairn.play_help('gepäck') NOT LIKE '%drop%rations%release%pending%'
    OR cairn.play_help('handel') NOT LIKE '%rationen%' THEN
    RAISE EXCEPTION 'missing guidance for new and resumed games'; END IF;
END $$;

-- Short, free local walks and timed map links are distinct. Retry the
-- exact arrival, test conflicts, reserve travel for connected locations.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb; bad jsonb; a jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Minute clock","hero":"Merle","difficulty":"mittel"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'location_add','Port','{"key":"quay","name":"Quay","description":"The boats."}');
  PERFORM cairn.play(cid,3,'location_add','Tower','{"key":"tower","name":"Tower","description":"Above the bay."}');
  FOR bad IN SELECT value FROM jsonb_array_elements('[{"minutes":0},{"minutes":721},{"minutes":"30"},{"minutes":3.5},{"hours":1,"minutes":30}]') LOOP
    BEGIN
      PERFORM cairn.play(cid,4,'link_add','Invalid','{"from":"quay","to":"tower"}'::jsonb||bad);
      RAISE SQLSTATE 'PC210' USING MESSAGE='invalid link duration accepted';
    EXCEPTION WHEN raise_exception THEN NULL; END;
  END LOOP;
  PERFORM cairn.play(cid,4,'link_add','Trail','{"from":"quay","to":"tower","minutes":30}');
  s:=cairn.play(cid,5,'travel','Start','{"to":"quay"}')->'turn';
  IF (s @> '{"clock":{"day":1,"hour":8,"minute":0},"place":"Quay"}') IS NOT TRUE
     OR (cairn.world_snapshot(cid) @> '{"neighbors":[{"key":"tower","travel_hours":0,"travel_minutes":30}]}') IS NOT TRUE THEN
    RAISE EXCEPTION 'expected free placement and half-hour trail'; END IF;
  PERFORM cairn.play(cid,6,'scene','A gull.');
  IF cairn.turn(cid)->'clock' IS DISTINCT FROM s->'clock' THEN RAISE EXCEPTION 'scene changed time'; END IF;
  z:=cairn.play(cid,7,'travel','Climb','{"to":"tower"}');
  IF z IS DISTINCT FROM cairn.play(cid,7,'travel','Climb','{"to":"tower"}') OR
     z->'turn' IS DISTINCT FROM cairn.turn(cid) OR
     (z @> '{"result":{"time":{"time_advanced_minutes":30,"supplies_used":0}},"turn":{"place":"Tower","scene":"Above the bay.","clock":{"day":1,"hour":8,"minute":30}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'half hour arrival %',z->'result'; END IF;
  BEGIN
    PERFORM cairn.play(cid,7,'short_walk','Wrong version','{"minutes":30}');
    RAISE SQLSTATE 'PC210' USING MESSAGE='accepted stale walk';
  EXCEPTION WHEN serialization_failure THEN NULL; END;
  FOR bad IN SELECT value FROM jsonb_array_elements('[{},{"minutes":0},{"minutes":60},{"minutes":true},{"minutes":15,"to":"quay"}]') LOOP
    BEGIN
      PERFORM cairn.play(cid,8,'short_walk','Not local',bad);
      RAISE SQLSTATE 'PC210' USING MESSAGE='accepted invalid local time';
    EXCEPTION WHEN raise_exception THEN NULL; END;
  END LOOP;
  s:=cairn.play(cid,8,'travel','Descend','{"to":"quay"}')->'turn';
  IF (s @> '{"clock":{"hour":9,"minute":0},"place":"Quay"}') IS NOT TRUE THEN RAISE EXCEPTION 'minute carry'; END IF;
  a:=cairn.play(cid,9,'short_walk','To the jetty','{"minutes":30}');
  IF a IS DISTINCT FROM cairn.play(cid,9,'short_walk','To the jetty','{"minutes":30}') OR
      (a @> '{"turn":{"clock":{"hour":9,"minute":30},"place":"Quay","scene":"To the jetty"}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'local trip'; END IF;
  PERFORM cairn.play(cid,10,'enter','Cellar','{"room":"Cellar"}');
  BEGIN
    PERFORM cairn.play(cid,11,'short_walk','Bypass','{"minutes":1}');
    RAISE SQLSTATE 'PC210' USING MESSAGE='ignored dungeon';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'use dungeon turns%' THEN RAISE; END IF; END;
  PERFORM cairn.play(cid,11,'leave','Back');
  PERFORM cairn.play(cid,12,'wilderness','Hills','{"season":"summer"}');
  BEGIN
    PERFORM cairn.play(cid,13,'short_walk','Bypass','{"minutes":1}');
    RAISE SQLSTATE 'PC210' USING MESSAGE='ignored watch';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'use watch%' THEN RAISE; END IF; END;
  IF cairn.turn(cid)->'clock' IS DISTINCT FROM a#>'{turn,clock}' THEN RAISE EXCEPTION 'failed action advanced time'; END IF;
  RAISE SQLSTATE 'PC211' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PC211' THEN NULL; END;
END $$;

-- Existing full-hour rules and the new remainder agree at meal boundaries,
-- midnight, after a rest and on interrupted journeys.
DO $$
DECLARE cid uuid:=gen_random_uuid(); z jsonb; a jsonb; h int;
BEGIN
 BEGIN
  PERFORM cairn.create_campaign(cid,'Clock','Nell',1,1,0,'Road');
  PERFORM cairn.play(cid,0,'short_walk','Approach','{"minutes":30}');
  PERFORM cairn.play(cid,1,'rest','Shelter');
  IF (cairn.clock_snapshot(cid) @> '{"hour":14,"minute":30,"effort_minutes":0,"effort_remainder":0,"next_ration_in_minutes":330}') IS NOT TRUE
    THEN RAISE EXCEPTION 'rest did not separate effort from clock'; END IF;
  PERFORM cairn.play(cid,2,'explore','Slope','{"hours":2}');
  PERFORM cairn.play(cid,3,'short_walk','Trail','{"minutes":30}');
  IF (cairn.clock_snapshot(cid) @> '{"hour":17,"minute":0,"fatigue":0,"effort_minutes":30,"effort_remainder":2}') IS NOT TRUE
    THEN RAISE EXCEPTION 'effort rounded up'; END IF;
  PERFORM cairn.play(cid,4,'short_walk','Spring','{"minutes":30}');
  PERFORM cairn.play(cid,5,'wait','Sunset','{"hours":2}');
  IF (cairn.clock_snapshot(cid) @> '{"hour":19,"minute":30,"fatigue":1,"effort_minutes":0,"effort_remainder":0,"next_ration_in_minutes":30}') IS NOT TRUE
    THEN RAISE EXCEPTION 'hour carry'; END IF;
  z:=cairn.play(cid,6,'short_walk','Brook','{"minutes":30}');
  IF z IS DISTINCT FROM cairn.play(cid,6,'short_walk','Brook','{"minutes":30}')
   OR (z @> '{"result":{"time":{"supplies_used":1}},"turn":{"clock":{"hour":20,"minute":0},"supplies":2}}') IS NOT TRUE
   THEN RAISE EXCEPTION 'meal boundary %',z->'result'; END IF;
  PERFORM cairn.play(cid,7,'wait','Dark','{"hours":3}');
  PERFORM cairn.play(cid,8,'short_walk','Moon','{"minutes":59}');
  z:=cairn.play(cid,9,'short_walk','Midnight','{"minutes":1}');
  IF (z @> '{"turn":{"clock":{"day":2,"hour":0,"minute":0}}}') IS NOT TRUE THEN RAISE EXCEPTION 'midnight'; END IF;
  PERFORM cairn.play(cid,10,'location_add','A','{"key":"west","name":"West","description":"By the quay."}');
  PERFORM cairn.play(cid,11,'location_add','B','{"key":"east","name":"East","description":"At sea."}');
  PERFORM cairn.play(cid,12,'link_add','Ferry','{"from":"east","to":"west","minutes":90}');
  PERFORM cairn.play(cid,13,'travel','Old wharf','{"to":"west"}');
  UPDATE cairn.campaigns SET elapsed_hours=23,minute=45,health=1,supplies=0 WHERE id=cid;
  z:=cairn.play(cid,14,'travel','Sail','{"to":"east"}');
  IF (z @> '{"result":{"outcome":"travel_interrupted","time":{"time_advanced_minutes":15,"missed_rations":1}},"turn":{"place":"West","health":0,"clock":{"day":2,"hour":8,"minute":0}}}') IS NOT TRUE
    THEN RAISE EXCEPTION 'journey not stopped at meal boundary %',z->'result'; END IF;
  RAISE SQLSTATE 'PC212' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PC212' THEN NULL; END;
END $$;

-- An agreed scene or dungeon exit does not set the mechanical location.
-- The first placement is free. Accepting a late gift is a separate choice.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb; before_coins int; after_coins int;
  gift jsonb:='{"key":"dank","coins":7,"supplies":0,"quantity":0}';
  claim jsonb:='{"key":"dank"}';
  loc jsonb:='{"key":"haven","name":"Haven","description":"The harbor is safe."}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','A town','{"name":"Sky","hero":"Mara","difficulty":"leicht"}');
  s:=cairn.play(cid,1,'ready','Begin')->'turn';
  IF (s->>'next' LIKE '%location_add%travel%') IS NOT TRUE OR s->>'place_key' IS NOT NULL THEN
    RAISE EXCEPTION 'missing placement hint or location assumed'; END IF;
  PERFORM cairn.play(cid,2,'enter','Below','{"room":"Gate"}');
  s:=cairn.play(cid,3,'leave','Back')->'turn';
  IF (s->>'next' LIKE '%location_add%travel%') IS NOT TRUE THEN RAISE EXCEPTION 'missing exit hint'; END IF;
  s:=cairn.play(cid,4,'scene','The harbor is safe.')->'turn';
  before_coins:=(s->>'coins')::int;
  BEGIN
    PERFORM cairn.play(cid,5,'loot_register','A gift',gift);
    RAISE SQLSTATE 'PE211' USING MESSAGE='granted a gift based only on the narrative';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE '%location_add%travel%' THEN RAISE; END IF;
  END;
  IF cairn.turn(cid) IS DISTINCT FROM s OR EXISTS(SELECT FROM cairn.rewards WHERE campaign_id=cid)
    THEN RAISE EXCEPTION 'failed registration changed the game'; END IF;
  z:=cairn.play(cid,5,'location_add','The port',loc);
  IF z#>>'{turn,place_key}' IS NOT NULL OR z#>>'{turn,place}' IS NOT NULL THEN
    RAISE EXCEPTION 'adding a location moved the hero'; END IF;
  z:=cairn.play(cid,6,'travel','Set actual location','{"to":"haven"}');
  IF z#>>'{turn,place_key}' IS DISTINCT FROM 'haven' OR z#>>'{turn,place}' IS DISTINCT FROM 'Haven'
      OR z#>'{turn,clock}' IS DISTINCT FROM s->'clock' OR z#>'{turn,scene}' IS DISTINCT FROM s->'scene'
      OR z#>'{turn,supplies}' IS DISTINCT FROM s->'supplies'
      OR z IS DISTINCT FROM cairn.play(cid,6,'travel','Set actual location','{"to":"haven"}')
    THEN RAISE EXCEPTION 'first placement or retry'; END IF;
  z:=cairn.play(cid,7,'loot_register','A gift',gift);
  IF (z#>>'{turn,coins}')::int IS DISTINCT FROM before_coins
      OR z IS DISTINCT FROM cairn.play(cid,7,'loot_register','A gift',gift)
      OR (cairn.economy_snapshot(cid)->'claimable' @> '[{"source_key":"dank","location_key":"haven","coins":7}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'gift unavailable or paid without acceptance'; END IF;
  -- Player explicitly accepts the offered amount.
  z:=cairn.play(cid,8,'loot_claim','Accept gift',claim);
  after_coins:=(z#>>'{turn,coins}')::int;
  IF after_coins IS DISTINCT FROM before_coins+7 OR z IS DISTINCT FROM cairn.play(cid,8,'loot_claim','Accept gift',claim)
      OR (cairn.economy_snapshot(cid) @> '{"claimable":[],"unclaimed_reward_count":0}') IS NOT TRUE
    THEN RAISE EXCEPTION 'incorrect payout or receipt replay'; END IF;
  BEGIN
    PERFORM cairn.play(cid,9,'loot_claim','Again',claim);
    RAISE SQLSTATE 'PE211' USING MESSAGE='repeated payout';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'reward already claimed' THEN RAISE; END IF; END;
  BEGIN
    PERFORM cairn.play(cid,9,'loot_register','A second offer with the same key',gift);
    RAISE SQLSTATE 'PE211' USING MESSAGE='repeated registration';
  EXCEPTION WHEN unique_violation THEN NULL; END;
  IF cairn.turn(cid) IS DISTINCT FROM z->'turn'
    OR NOT EXISTS(SELECT FROM cairn.rewards WHERE campaign_id=cid AND source_key='dank' AND claimed_version=9)
    THEN RAISE EXCEPTION 'claim history changed after rejected duplicates'; END IF;
  IF cairn.play_help('welt') NOT LIKE '%turn.place_key%location_add%travel%'
    OR cairn.play_help('handel') NOT LIKE '%turn.place_key%zuwendung%'
    OR cairn.play_help('zuwendung') NOT LIKE '%claimed_version%loot_register%Annahme%loot_claim%'
    THEN RAISE EXCEPTION 'missing reward guidance'; END IF;
  RAISE SQLSTATE 'PE212' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PE212' THEN NULL; END;
END $$;

-- Creation and map setup are distinct. A later scene must not teleport
-- the party or replace an existing map position on leaving a dungeon.
DO $$
DECLARE cid uuid:=gen_random_uuid(); s jsonb;
BEGIN
 BEGIN
  s:=cairn.play(cid,-1,'abenteuer','A town','{"name":"Sky","background":11,"difficulty":"mittel"}')->'turn';
  IF s->>'next' LIKE '%location_add%' THEN RAISE EXCEPTION 'placement before confirmation'; END IF;
  UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||'{"bonds":[]}'::jsonb,'["torch"]')
    WHERE campaign_id=cid;
  s:=cairn.play(cid,2,'finish','Start','{"hero":"Mara"}')->'turn';
  IF (s->>'next' LIKE '%location_add%travel%') IS NOT TRUE OR s->>'place_key' IS NOT NULL THEN
    RAISE EXCEPTION 'finish did not identify missing map position'; END IF;
  PERFORM cairn.play(cid,3,'location_add','Port','{"key":"haven","name":"Haven","description":"The harbor"}');
  PERFORM cairn.play(cid,4,'travel','Set actual location','{"to":"haven"}');
  PERFORM cairn.play(cid,5,'enter','Below','{"room":"Gate"}');
  s:=cairn.play(cid,6,'leave','Back')->'turn';
  IF s->>'place_key' IS DISTINCT FROM 'haven' OR s->>'next' LIKE '%location_add%' THEN
    RAISE EXCEPTION 'mapped exit asked for free relocation'; END IF;
  s:=cairn.play(cid,7,'scene','A different shore')->'turn';
  IF s->>'place_key' IS DISTINCT FROM 'haven' THEN RAISE EXCEPTION 'scene changed map position'; END IF;
  RAISE SQLSTATE 'PE213' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PE213' THEN NULL; END;
END $$;

-- Bandages can name a cooperative non-party patient. Neither power silently
-- heals the hero or pays for a dungeon turn. The next delve does that once.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb; base jsonb; bad jsonb;
  band jsonb:='{"key":"bandages","target":"Guest"}';
  moss jsonb:='{"key":"kit_silbermoos","target":"Find the boat","near_water":true}';
  act jsonb:='{"action":"act"}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'abenteuer','Wood','{"name":"Cave","background":2,"difficulty":"mittel"}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit((data-'market')||jsonb_build_object(
    'stories',cairn.origin_plan(2,5,6,true)->'stories',
    'questions','[]'::jsonb,'bonds','[{"face":5}]'::jsonb),'["bandages","kit_silbermoos"]') WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
  PERFORM cairn.play(cid,3,'enter','Descend','{"room":"Grotto"}');
  base:=cairn.play(cid,4,'light','Skylight','{"source":"ambient"}')->'turn';
  IF (base @> '{"dungeon":{"turns":0},"powers":{"options":{"bandages":{"uses":3,"ready":true},
      "kit_silbermoos":{"period":"once","uses":1,"ready":true}}}}') IS NOT TRUE
     OR base#>>'{powers,options,kit_silbermoos,target}' NOT LIKE '%near_water%'
     OR base#>>'{powers,options,bandages,target}' NOT LIKE '%verband%' THEN
    RAISE EXCEPTION 'missing initial choices'; END IF;
  FOREACH bad IN ARRAY ARRAY[band||'{"ally":"a"}',band||'{"target":" "}',band||'{"target":42}',
     band||'{"near_water":true}',moss-'near_water',moss||'{"near_water":false}',moss||'{"near_water":"true"}',
     moss||'{"target":null}',moss||'{"ally":"a"}'] LOOP
    BEGIN
      PERFORM cairn.play(cid,5,'power','Invalid',bad);
      RAISE SQLSTATE 'PX210' USING MESSAGE='accepted invalid power';
    EXCEPTION WHEN raise_exception THEN NULL; END;
  END LOOP;
  IF cairn.turn(cid) IS DISTINCT FROM base THEN RAISE EXCEPTION 'invalid target spent a charge'; END IF;
  z:=cairn.play(cid,5,'power','Treat willing patient',band);
  s:=z->'turn';
  IF (z @> '{"result":{"version":6,"detail":{"target":"Guest","narrative":true,"remaining":2}},
    "turn":{"dungeon":{"turns":0,"pending":null},"powers":{"options":{"bandages":{"uses":2}}}}}') IS NOT TRUE
    OR s->'fighter' IS DISTINCT FROM base->'fighter' OR s->'party' IS DISTINCT FROM base->'party'
    OR s->'clock' IS DISTINCT FROM base->'clock' OR s->'dungeon' IS DISTINCT FROM base->'dungeon'
    OR z IS DISTINCT FROM cairn.play(cid,5,'power','Treat willing patient',band)
    OR EXISTS(SELECT FROM cairn.allies WHERE campaign_id=cid)
    OR EXISTS(SELECT FROM cairn.npcs WHERE campaign_id=cid) THEN RAISE EXCEPTION 'bandage target, replay or side effect'; END IF;
  BEGIN
    PERFORM cairn.play(cid,5,'power','Different choice',band);
    RAISE SQLSTATE 'PX210' USING MESSAGE='stale bandage accepted';
  EXCEPTION WHEN serialization_failure THEN NULL; END;
  z:=cairn.play(cid,6,'delve','Tend',act);
  IF z#>>'{turn,dungeon,turns}' IS DISTINCT FROM '1'
    OR z IS DISTINCT FROM cairn.play(cid,6,'delve','Tend',act)
    OR z#>>'{turn,powers,options,bandages,uses}' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'bandage time'; END IF;
  base:=z->'turn';
  z:=cairn.play(cid,7,'power','Ask the Naiad by the pool',moss);
  s:=z->'turn';
  IF (z @> '{"result":{"version":8,"detail":{"target":"Find the boat","narrative":true,"remaining":0,
    "bond":5,"near_water":true}},"turn":{"dungeon":{"turns":1,"pending":null}}}') IS NOT TRUE
    OR s#>'{powers,options}'?'kit_silbermoos' OR EXISTS(SELECT FROM cairn.inventory WHERE campaign_id=cid AND item_code='kit_silbermoos')
    OR s->'fighter' IS DISTINCT FROM base->'fighter' OR s->'party' IS DISTINCT FROM base->'party'
    OR s->'clock' IS DISTINCT FROM base->'clock' OR s->'dungeon' IS DISTINCT FROM base->'dungeon'
    OR z IS DISTINCT FROM cairn.play(cid,7,'power','Ask the Naiad by the pool',moss) THEN
    RAISE EXCEPTION 'moss request, water, one use or side effect'; END IF;
  BEGIN
    PERFORM cairn.play(cid,7,'power','Different choice',moss);
    RAISE SQLSTATE 'PX210' USING MESSAGE='stale moss accepted';
  EXCEPTION WHEN serialization_failure THEN NULL; END;
  z:=cairn.play(cid,8,'delve','Call',act);
  IF z#>>'{turn,dungeon,turns}' IS DISTINCT FROM '2' OR z#>>'{result,detail,event,face}' IS NULL
    OR z IS DISTINCT FROM cairn.play(cid,8,'delve','Call',act)
    OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid AND result#>>'{detail,event,face}' IS NOT NULL)<>1
    OR cairn.play(cid,7,'power','Ask the Naiad by the pool',moss)->'turn' IS DISTINCT FROM z->'turn' THEN
    RAISE EXCEPTION 'second turn, replay or duplicate event'; END IF;
  RAISE SQLSTATE 'PX211' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PX211' THEN NULL; END;
END $$;

-- Existing use history remains authoritative after upgrade. Extra stock
-- does not restore a Naiad's favour or confer an absent origin bond.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb;
  moss jsonb:='{"key":"kit_silbermoos","near_water":true}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'abenteuer','Wood','{"name":"Favour","background":2,"difficulty":"leicht"}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit((data-'market')||jsonb_build_object(
    'stories',cairn.origin_plan(2,5,6,true)->'stories',
    'questions','[]'::jsonb,'bonds','[]'::jsonb),'["bandages","kit_silbermoos","kit_silbermoos"]') WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
  IF cairn.play(cid,3,'power','Bandage','{"key":"bandages"}')#>>'{result,detail,remaining}' IS DISTINCT FROM '2' THEN
    RAISE EXCEPTION 'legacy dressing'; END IF;
  FOR i IN 1..3 LOOP
    IF i=2 THEN
      UPDATE cairn.character_origins SET data=data||'{"bonds":[{"face":5}]}'::jsonb WHERE campaign_id=cid;
      BEGIN
        -- This is the minimal pre-21 consumption record, with no bond field.
        INSERT INTO cairn.power_uses(campaign_id,generation,key,version,used_at,detail)
          VALUES(cid,1,'kit_silbermoos',4,0,'{"key":"kit_silbermoos","remaining":1}');
        BEGIN
          PERFORM cairn.play(cid,4,'power','Old favour',moss);
          RAISE SQLSTATE 'PX210' USING MESSAGE='ignored previous request';
        EXCEPTION WHEN raise_exception THEN NULL; END;
        RAISE SQLSTATE 'PX212' USING MESSAGE='rollback old ledger';
      EXCEPTION WHEN SQLSTATE 'PX212' THEN NULL; END;
      z:=cairn.play(cid,4,'power','Swallow near the river',moss);
      IF z#>>'{result,detail,remaining}' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'one use lost'; END IF;
    ELSE
      z:=cairn.turn(cid);
      IF z#>>'{powers,options,kit_silbermoos,ready}' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'bond visibility'; END IF;
      BEGIN
        PERFORM cairn.play(cid,(z->>'version')::int,'power','Extra moss',moss);
        RAISE SQLSTATE 'PX210' USING MESSAGE='unearned favour';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM z THEN RAISE EXCEPTION 'spent extra moss'; END IF;
    END IF;
  END LOOP;
  IF cairn.play_help('kräfte') NOT LIKE '%bandages%near_water%'
     OR cairn.play_help('verbände') NOT LIKE '%Hilfe verband%'
     OR cairn.play_help('verband') NOT LIKE '%"action":"act"%'
     OR cairn.play_help('silbermoos') NOT LIKE '%Bindung 5%near_water%'
     OR cairn.play_help('magie') NOT LIKE '%Hilfe silbermoos%' THEN RAISE EXCEPTION 'missing power instructions'; END IF;
  RAISE SQLSTATE 'PX213' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PX213' THEN NULL; END;
END $$;

-- A gift uses the meal balance and no time, action die, food relief or Fatigue.
-- Exercise both paths from the same two portions. No real campaign IDs.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb; before_turn jsonb;
  one jsonb:='{"item":"rations","quantity":1}'; bundle jsonb:='{"item":"rations"}';
  bad jsonb; choice text; amount int; n int;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'abenteuer','Brook','{"name":"Gift","background":11,"difficulty":"mittel"}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||'{"bonds":[],"questions":[]}'::jsonb,
    '["torch"]') WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Confirm','{"hero":"Mara"}');
  PERFORM cairn.play(cid,3,'deprive','Hunger','{"need":"food"}');
  PERFORM cairn.play(cid,4,'enter','Threshold','{"room":"Grotto"}');
  z:=cairn.play(cid,5,'drop','First portion',one);
  before_turn:=z->'turn';
  IF (before_turn @> '{"version":6,"supplies":2,"pack":{"pending":false,"deprived":true,"fatigue":0,"ration_slots":1},"dungeon":{"turns":0}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'expected two meals in one slot'; END IF;
  FOREACH choice IN ARRAY ARRAY['drop','release'] LOOP
    BEGIN
      amount:=CASE choice WHEN 'drop' THEN 1 ELSE 2 END;
      z:=cairn.play(cid,6,choice,'Food offered',CASE choice WHEN 'drop' THEN one ELSE bundle END);
      s:=z->'turn';
      IF (z @> '{"result":{"outcome":"rations_given"},"turn":{"version":7,"pack":{"pending":false,"deprived":true,"fatigue":0}}}') IS NOT TRUE
         OR (s->>'supplies')::int IS DISTINCT FROM 2-amount
         OR (s#>>'{pack,ration_slots}')::int IS DISTINCT FROM 2-amount
         OR (z#>>'{result,detail,rations_dropped}')::int IS DISTINCT FROM amount
         OR (z#>>'{result,detail,remaining}')::int IS DISTINCT FROM 2-amount
         OR s->'clock' IS DISTINCT FROM before_turn->'clock' OR s->'dungeon' IS DISTINCT FROM before_turn->'dungeon'
         OR s->'coins' IS DISTINCT FROM before_turn->'coins'
         OR z IS DISTINCT FROM cairn.play(cid,6,choice,'Food offered',CASE choice WHEN 'drop' THEN one ELSE bundle END) THEN
        RAISE EXCEPTION 'gift, side effect or replay %',z->'result'; END IF;
      BEGIN
        PERFORM cairn.play(cid,6,'drop','Stale request',one);
        RAISE SQLSTATE 'PF210' USING MESSAGE='stale gift accepted';
      EXCEPTION WHEN serialization_failure THEN NULL; END;
      IF choice='release' THEN
        BEGIN
          PERFORM cairn.play(cid,7,'release','Empty bundle',bundle);
          RAISE SQLSTATE 'PF210' USING MESSAGE='empty bundle';
        EXCEPTION WHEN raise_exception THEN NULL; END;
      END IF;
      PERFORM cairn.play(cid,7,'scene','Response');
      IF cairn.play(cid,6,choice,'Food offered',CASE choice WHEN 'drop' THEN one ELSE bundle END)->'result' IS DISTINCT FROM z->'result'
         OR (SELECT version FROM cairn.campaigns WHERE id=cid)<>8 THEN RAISE EXCEPTION 'historical gift replay'; END IF;
      RAISE SQLSTATE 'PF211' USING MESSAGE='try other choice';
    EXCEPTION WHEN SQLSTATE 'PF211' THEN NULL; END;
  END LOOP;
  FOR bad IN SELECT value FROM jsonb_array_elements('[{"item":"rations"},{"item":"rations","quantity":"1"},{"item":"rations","quantity":0},
      {"item":"rations","quantity":-1},{"item":"rations","quantity":3},{"item":"rations","quantity":1.5},
      {"item":"rations","quantity":1,"foe":"extra"}]'::jsonb) LOOP
    BEGIN
      PERFORM cairn.play(cid,6,'drop','Invalid',bad);
      RAISE SQLSTATE 'PF210' USING MESSAGE='bad quantity accepted';
    EXCEPTION WHEN raise_exception OR invalid_text_representation THEN NULL; END;
  END LOOP;
  IF cairn.turn(cid) IS DISTINCT FROM before_turn THEN RAISE EXCEPTION 'rejected gift changed state'; END IF;
  FOR n IN 1..8 LOOP
    BEGIN
      UPDATE cairn.campaigns SET supplies=n WHERE id=cid;
      z:=cairn.play(cid,6,'release','Smallest bundle',bundle);
      IF (z#>>'{turn,supplies}')::int IS DISTINCT FROM ((n-1)/3)*3 THEN RAISE EXCEPTION 'wrong bundle at %',n; END IF;
      RAISE SQLSTATE 'PF211' USING MESSAGE='try next size';
    EXCEPTION WHEN SQLSTATE 'PF211' THEN NULL; END;
  END LOOP;
  RAISE SQLSTATE 'PF212' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PF212' THEN NULL; END;
END $$;

-- Pending events and combat still lock voluntary gifts. Existing tests
-- 011/013/015 cover forced ration losses and their Fatigue debt.
DO $$
DECLARE cid uuid:=gen_random_uuid(); z jsonb; d jsonb; choice text; scenario int; v int;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Gate','{"name":"Locks","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.fighters SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
  FOR scenario IN 1..3 LOOP
    BEGIN
      IF scenario=1 THEN
        PERFORM cairn.play(cid,2,'enter','Hall','{"room":"Hall"}');
        UPDATE cairn.dungeons SET pending='{"face":4}' WHERE campaign_id=cid;
        v:=3;
      ELSIF scenario=2 THEN
        PERFORM cairn.play(cid,2,'fight','Guard','{"name":"Guard","hp":12,"str":10,"wil":10,"armor":1,"die":4}');
        v:=3;
      ELSE
        PERFORM cairn.play(cid,2,'location_add','Gate','{"key":"gate","name":"Gate","description":"Arch"}');
        PERFORM cairn.play(cid,3,'travel','Start','{"to":"gate"}');
        PERFORM cairn.play(cid,4,'wilderness','Forest','{"season":"summer"}');
        UPDATE cairn.expeditions SET pending='[{"face":4}]' WHERE campaign_id=cid;
        v:=5;
      END IF;
      z:=cairn.turn(cid);
      FOREACH choice IN ARRAY ARRAY['drop','release'] LOOP
        d:=CASE choice WHEN 'drop' THEN '{"item":"rations","quantity":1}'::jsonb ELSE '{"item":"rations"}'::jsonb END;
        BEGIN
          PERFORM cairn.play(cid,v,choice,'Attempt',d);
          RAISE SQLSTATE 'PF210' USING MESSAGE='bypassed gift lock';
        EXCEPTION WHEN raise_exception THEN
          IF SQLERRM NOT LIKE 'resolve the pending %' AND SQLERRM NOT LIKE 'need a ready hero outside combat%' THEN RAISE; END IF;
        END;
      END LOOP;
      IF z IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'locked request changed state'; END IF;
      RAISE SQLSTATE 'PF213' USING MESSAGE='next lock';
    EXCEPTION WHEN SQLSTATE 'PF213' THEN NULL; END;
  END LOOP;
  RAISE SQLSTATE 'PF214' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PF214' THEN NULL; END;
END $$;
