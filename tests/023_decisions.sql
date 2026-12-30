DO $$
BEGIN
 IF (SELECT api_version FROM cairn.instant_start)<>23 OR (SELECT api_version FROM cairn.start_context)<>23 THEN
   RAISE EXCEPTION 'expected API 23'; END IF;
END $$;

-- The deterministic probe cannot consume the connection's next random
-- value or persist its marker, an event, or a simulated ally.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; s jsonb; expected double precision;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Street','{"name":"Probe","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  s:=cairn.turn(cid);
  PERFORM setseed(0.176);
  expected:=random();
  PERFORM setseed(0.176);
  PERFORM cairn.actions(cid,'combat');
  q:=cairn.preview(cid,2,'hire','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
  IF random()<>expected OR q#>>'{changes,rolls_on_execution}' IS DISTINCT FROM 'true'
     OR q#>>'{changes,contract,paid_until}' IS DISTINCT FROM '24'
     OR EXISTS(SELECT FROM cairn.action_probes WHERE backend=pg_backend_pid())
     OR cairn.turn(cid) IS DISTINCT FROM s OR EXISTS(SELECT FROM cairn.allies WHERE campaign_id=cid) THEN
    RAISE EXCEPTION 'probe leak %',q; END IF;
  PERFORM cairn.cancel_quote(cid,q->>'action_id');
  IF cairn.execute(cid,2,q->>'action_id')->>'code' IS DISTINCT FROM 'CANCELLED_OFFER'
     OR cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'refusal mutated game'; END IF;
  RAISE SQLSTATE 'PC230';
 EXCEPTION WHEN SQLSTATE 'PC230' THEN NULL; END;
END $$;

-- Every active enemy is discoverable. Choose attack, help and counter targets
-- before rolling. No second group volley on a repeated confirmation.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); s jsonb; opts jsonb; q jsonb; r jsonb; x jsonb; n int;
  foe jsonb:='{"name":"Scout","hp":90,"str":10,"wil":10,"armor":1,"die":4}';
  act jsonb:='{"target":"a","support":{"ida":"b"},"targets":{"a":"ida"}}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Guards","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET coins=20 WHERE id=cid;
  PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
  UPDATE cairn.allies SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
  UPDATE cairn.fighters SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
  PERFORM cairn.play(cid,3,'fight','Guards',jsonb_build_object('name','Guards','members',jsonb_build_object('a',foe,'b',foe)));
  s:=cairn.turn(cid);
  SELECT count(*) INTO n FROM cairn.events WHERE campaign_id=cid;
  opts:=cairn.actions(cid,'combat');
  IF s->>'mandatory_action' IS DISTINCT FROM 'combat'
     OR (opts->'available' @> '[{"option":"attack","data":{"target":"a"}},{"option":"attack","data":{"target":"b"}}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'missing live group targets %',opts; END IF;
  FOR x IN SELECT value FROM jsonb_array_elements('[
    {}, {"target":"missing"}, {"target":"a","support":{"ida":"missing"}},
    {"target":"b","targets":{"b":"ghost"}}, {"target":"a","damage":80}]') LOOP
    IF cairn.preview(cid,4,'attack',x)->>'allowed' IS DISTINCT FROM 'false' THEN
      RAISE EXCEPTION 'accepted invalid combat data %',x; END IF;
  END LOOP;
  q:=cairn.preview(cid,4,'attack',act);
  IF q->>'allowed' IS DISTINCT FROM 'true' OR cairn.turn(cid) IS DISTINCT FROM s
     OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>n THEN
    RAISE EXCEPTION 'combat planning altered the fight or refused a legal attack %',q; END IF;
  r:=cairn.execute(cid,4,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"version":5}}') IS NOT TRUE
     OR r#>'{result,attacks,a,dice,@}' IS NULL OR r#>'{result,attacks,b,dice,ida}' IS NULL
     OR r#>'{result,counters,ida,dice,a}' IS NULL OR r#>'{result,counters,@,dice,b}' IS NULL
     OR (r#>>'{turn,foe,members,a,hp}')::int IS DISTINCT FROM 90-(r#>>'{result,attacks,a,net}')::int
     OR (r#>>'{turn,fighter,hp}')::int IS DISTINCT FROM (s#>>'{fighter,hp}')::int-(r#>>'{result,counters,@,net}')::int
     OR cairn.execute(cid,4,q->>'action_id')->'result' IS DISTINCT FROM r->'result'
     OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>n+1 THEN
    RAISE EXCEPTION 'group action, counter or replay mismatch %',r; END IF;
  RAISE SQLSTATE 'PC231';
 EXCEPTION WHEN SQLSTATE 'PC231' THEN NULL; END;
END $$;

-- Distinct effects for a charged relic, a spellbook and a scroll.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); s jsonb; q jsonb; r jsonb; opts jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Library","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'magic_find','Knot','{"key":"knot","code":"breeze_knot"}');
  PERFORM cairn.play(cid,3,'magic_find','Book','{"key":"rune","code":"thicket"}');
  PERFORM cairn.play(cid,4,'magic_find','Scroll','{"key":"eye","code":"arcane_eye"}');
  s:=cairn.turn(cid); opts:=cairn.actions(cid,'magic');
  IF (opts->'available' @> '[{"option":"cast","data":{"key":"knot"}},{"option":"cast","data":{"key":"eye","aloud":true}},
        {"option":"cast","data":{"key":"rune","aloud":true}}]') IS NOT TRUE
     OR opts->'available' @> '[{"option":"recharge"}]'
     OR cairn.preview(cid,5,'cast','{"key":"eye"}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,5,'cast','{"key":"knot","charges":9}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'unexpected spell availability %',opts; END IF;
  q:=cairn.preview(cid,5,'cast','{"key":"knot"}');
  IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'planning spent a relic charge'; END IF;
  r:=cairn.execute(cid,5,q->>'action_id');
  IF (r#>'{turn,magic}' @> '[{"key":"knot","charges":2}]') IS NOT TRUE
     OR cairn.execute(cid,5,q->>'action_id')->'result' IS DISTINCT FROM r->'result'
     OR (cairn.turn(cid)->'magic' @> '[{"key":"knot","charges":2}]') IS NOT TRUE
     OR cairn.preview(cid,6,'recharge','{"key":"knot","fulfilled":false}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'relic charge or recharge condition %',r; END IF;
  q:=cairn.preview(cid,6,'recharge','{"key":"knot","fulfilled":true}');
  r:=cairn.execute(cid,6,q->>'action_id');
  IF (r#>'{turn,magic}' @> '[{"key":"knot","charges":3}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'relic not recharged %',r; END IF;
  q:=cairn.preview(cid,7,'cast','{"key":"rune","aloud":true}');
  r:=cairn.execute(cid,7,q->>'action_id');
  IF r#>>'{turn,pack,fatigue}' IS DISTINCT FROM '1'
     OR cairn.execute(cid,7,q->>'action_id')->'result' IS DISTINCT FROM r->'result' THEN
    RAISE EXCEPTION 'book fatigue %',r; END IF;
  q:=cairn.preview(cid,8,'cast','{"key":"eye","aloud":true}');
  r:=cairn.execute(cid,8,q->>'action_id');
  IF r#>>'{turn,version}' IS DISTINCT FROM '9' OR r#>'{turn,magic}' @> '[{"key":"eye"}]'
     OR r#>>'{turn,pack,fatigue}' IS DISTINCT FROM '1'
     OR cairn.preview(cid,9,'cast','{"key":"eye","aloud":true}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'scroll consumption %',r; END IF;
  RAISE SQLSTATE 'PC232';
 EXCEPTION WHEN SQLSTATE 'PC232' THEN NULL; END;
END $$;

-- Critical care takes priority. The separate week of paid care must be
-- affordable and charge once, even on a delayed repeat.
DO $$
DECLARE cid uuid:=gen_random_uuid(); s jsonb; q jsonb; r jsonb; opts jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Healer","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET coins=49 WHERE id=cid;
  UPDATE cairn.fighters SET unit=unit||'{"status":"critical","hp":0,"str":2}' WHERE campaign_id=cid;
  opts:=cairn.actions(cid,'combat');
  IF (opts->'available' @> '[{"option":"aid"},{"option":"expire"}]') IS NOT TRUE
     OR EXISTS(SELECT FROM jsonb_array_elements(opts->'available') o WHERE o->>'option' NOT IN ('aid','expire'))
     OR cairn.preview(cid,2,'breathe','{"safe_water":true}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'critical aid priority %',opts; END IF;
  q:=cairn.preview(cid,2,'aid','{"treated":true}');
  r:=cairn.execute(cid,2,q->>'action_id');
  IF r#>>'{turn,status}' IS DISTINCT FROM 'active'
     OR cairn.preview(cid,3,'care','{"supplied_healer":true,"medical":true}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'aid or insufficient funds %',r; END IF;
  UPDATE cairn.campaigns SET coins=52 WHERE id=cid;
  s:=cairn.turn(cid);
  q:=cairn.preview(cid,3,'care','{"supplied_healer":true,"medical":true}');
  IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'preview charged for medical care'; END IF;
  r:=cairn.execute(cid,3,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"version":4,"coins":2,"clock":{"day":8}}}') IS NOT TRUE
     OR r#>'{turn,fighter,str}' IS DISTINCT FROM s#>'{fighter,max_str}'
     OR cairn.execute(cid,3,q->>'action_id')->'result' IS DISTINCT FROM r->'result' THEN
    RAISE EXCEPTION 'paid care settlement %',r; END IF;
  RAISE SQLSTATE 'PC233';
 EXCEPTION WHEN SQLSTATE 'PC233' THEN NULL; END;
END $$;

-- A one-use bond power requires the actual item and its circumstance.
DO $$
DECLARE cid uuid:=gen_random_uuid(); s jsonb; q jsonb; r jsonb;
  moss jsonb:='{"key":"kit_silbermoos","near_water":true,"target":"Find the boat"}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'abenteuer','Wood','{"name":"Pool","background":2,"difficulty":"mittel"}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit((data-'market')||jsonb_build_object(
    'stories',cairn.origin_plan(2,5,6,true)->'stories',
    'questions','[]'::jsonb,'bonds','[{"face":5}]'::jsonb),'["bandages","kit_silbermoos"]') WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
  s:=cairn.turn(cid);
  IF (cairn.actions(cid,'powers')->'available' @> '[{"option":"power","data":{"key":"kit_silbermoos","near_water":true}}]') IS NOT TRUE
     OR cairn.preview(cid,3,'power',moss-'near_water')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'missing bond choice or circumstance'; END IF;
  q:=cairn.preview(cid,3,'power',moss);
  IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'planning consumed the moss'; END IF;
  r:=cairn.execute(cid,3,q->>'action_id');
  IF r#>>'{result,detail,remaining}' IS DISTINCT FROM '0'
     OR r#>>'{result,detail,narrative}' IS DISTINCT FROM 'true'
     OR cairn.execute(cid,3,q->>'action_id')->'result' IS DISTINCT FROM r->'result'
     OR cairn.preview(cid,4,'power',moss)->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'one-use bond power %',r; END IF;
  RAISE SQLSTATE 'PC234';
 EXCEPTION WHEN SQLSTATE 'PC234' THEN NULL; END;
END $$;

-- The ordinary clock retains minutes, even across a meal boundary. Only
-- linked destinations are advertised after the first free placement.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); s jsonb; opts jsonb; q jsonb; r jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Crossing","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'location_add','Port','{"key":"a","name":"Port","description":"Masts"}');
  PERFORM cairn.play(cid,3,'location_add','Lake','{"key":"b","name":"Lake","description":"Pier"}');
  PERFORM cairn.play(cid,4,'location_add','Hill','{"key":"c","name":"Hill","description":"Pines"}');
  PERFORM cairn.play(cid,5,'link_add','Walk','{"from":"a","to":"b","minutes":30}');
  q:=cairn.preview(cid,6,'travel','{"to":"a"}');
  r:=cairn.execute(cid,6,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"place_key":"a","clock":{"hour":8,"minute":0}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'free placement % %',q,r; END IF;
  UPDATE cairn.campaigns SET elapsed_hours=11,minute=45,supplies=2 WHERE id=cid;
  s:=cairn.turn(cid);
  opts:=cairn.actions(cid,'travel')->'available';
  IF (opts @> '[{"option":"travel","data":{"to":"b"}},{"option":"short_walk"},{"option":"wait"},{"option":"explore"}]') IS NOT TRUE
     OR opts @> '[{"option":"travel","data":{"to":"c"}}]'
     OR cairn.preview(cid,7,'travel','{"to":"c"}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,7,'travel','{"to":"b","minutes":1}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,7,'short_walk','{"minutes":60}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,7,'explore','{"hours":7}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'travel prerequisites %',opts; END IF;
  q:=cairn.preview(cid,7,'travel','{"to":"b"}');
  IF cairn.turn(cid) IS DISTINCT FROM s OR q->>'allowed' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'travel quote %',q; END IF;
  r:=cairn.execute(cid,7,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"place_key":"b","clock":{"hour":20,"minute":15},"supplies":1},
             "result":{"time":{"time_advanced_minutes":30,"supplies_used":1}}}') IS NOT TRUE
     OR cairn.execute(cid,7,q->>'action_id')->'result' IS DISTINCT FROM r->'result' THEN
    RAISE EXCEPTION 'travel settlement %',r; END IF;
  q:=cairn.preview(cid,8,'short_walk','{"minutes":45}');
  r:=cairn.execute(cid,8,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"place_key":"b","clock":{"hour":21,"minute":0},"supplies":1}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'short walk %',r; END IF;
  RAISE SQLSTATE 'QT231' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QT231' THEN NULL; END;
END $$;

-- A night purchase produces one real event. Resolve that event through
-- the quote interface and retry both IDs without replaying either effect.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); s jsonb; opts jsonb; q jsonb; r jsonb; q2 jsonb; r2 jsonb; data jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Night market","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET elapsed_hours=16,coins=14,supplies=0 WHERE id=cid;
  PERFORM cairn.play(cid,2,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,3,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,4,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  PERFORM cairn.play(cid,5,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}');
  PERFORM cairn.play(cid,6,'wilderness','Forest','{"season":"summer"}');
  q:=cairn.preview(cid,7,'buy','{"npc":"ada","product":"supplies","quantity":1}');
  IF q#>>'{changes,minutes}' IS DISTINCT FROM '480' THEN RAISE EXCEPTION 'night cost %',q; END IF;
  r:=cairn.execute(cid,7,q->>'action_id');
  s:=r->'turn';
  IF (s @> '{"version":8,"coins":4,"supplies":3,"mandatory_action":"wild_event",
       "wild":{"day":2,"watch":"morning"},"pack":{"fatigue":1}}') IS NOT TRUE
     OR jsonb_array_length(s#>'{wild,pending}') IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'night resupply %',r; END IF;
  opts:=cairn.actions(cid,'wilderness')->'available';
  data:=CASE WHEN s#>>'{wild,pending,0,face}' IN ('4','5') THEN '{"choice":"fatigue"}'::jsonb ELSE '{}'::jsonb END;
  IF (opts @> jsonb_build_array(jsonb_build_object('option','wild_event','data',data))) IS NOT TRUE
     OR EXISTS(SELECT FROM jsonb_array_elements(opts) x WHERE x->>'option'<>'wild_event')
     OR cairn.preview(cid,8,'watch','{"action":"explore"}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'missing mandatory wilderness decision %',opts; END IF;
  q2:=cairn.preview(cid,8,'wild_event',data);
  IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'event changed during preview'; END IF;
  r2:=cairn.execute(cid,8,q2->>'action_id');
  IF (r2 @> '{"ok":true,"turn":{"version":9,"coins":4,"supplies":3}}') IS NOT TRUE
     OR r2#>'{turn,wild,pending}' IS DISTINCT FROM '[]'::jsonb
     OR r2#>'{result,detail,face}' IS DISTINCT FROM s#>'{wild,pending,0,face}'
     OR cairn.execute(cid,7,q->>'action_id')->'result' IS DISTINCT FROM r->'result'
     OR cairn.execute(cid,8,q2->>'action_id')->'result' IS DISTINCT FROM r2->'result'
     OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid) IS DISTINCT FROM 24
     OR (SELECT count(*) FROM cairn.weather_days WHERE campaign_id=cid)<>2
     OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid AND version>=8)<>2 THEN
    RAISE EXCEPTION 'repeated night costs or event %',r2; END IF;
  RAISE SQLSTATE 'QT232' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QT232' THEN NULL; END;
END $$;

-- A real route in unpleasant weather needs an explicit price choice.
-- Check travel rolls and delay debt, including the forced follow-up watch.
DO $$
DECLARE cid uuid:=gen_random_uuid(); opts jsonb; q jsonb; r jsonb; s jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Rain","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'location_add','Port','{"key":"a","name":"Port","description":"Masts"}');
  PERFORM cairn.play(cid,3,'location_add','Lake','{"key":"b","name":"Lake","description":"Pier"}');
  PERFORM cairn.play(cid,4,'link_add','Walk','{"from":"a","to":"b"}');
  PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,6,'wilderness','Forest','{"season":"summer"}');
  UPDATE cairn.weather_days SET data=cairn.weather_result('summer',4,false) WHERE campaign_id=cid;
  q:=cairn.preview(cid,7,'route','{"to":"b","path":"road","terrain":"easy","distance":"short"}');
  IF (q @> '{"allowed":true,"changes":{"minutes":0,"course":{"risk":0,"remaining":1}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'route plan %',q; END IF;
  r:=cairn.execute(cid,7,q->>'action_id');
  IF r#>'{turn,wild,course}' IS DISTINCT FROM q#>'{changes,course}' THEN RAISE EXCEPTION 'route terms %',r; END IF;
  s:=cairn.turn(cid);
  opts:=cairn.actions(cid,'wilderness')->'available';
  IF (opts @> '[{"option":"watch","data":{"action":"travel","weather":"delay"}},
                  {"option":"watch","data":{"action":"travel","weather":"fatigue"}}]') IS NOT TRUE
     OR cairn.preview(cid,8,'watch','{"action":"travel"}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,8,'travel','{"to":"b"}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'missing weather choice %',opts; END IF;
  q:=cairn.preview(cid,8,'watch','{"action":"travel","weather":"fatigue"}');
  IF (q->'changes' @> '{"weather_fatigue":1,"terrain_delay":0,"minutes":480,"risk":0,"event_count":1}') IS NOT TRUE
     OR cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'wrong watch preview %',q; END IF;
  r:=cairn.execute(cid,8,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"place_key":"b","pack":{"fatigue":1},"mandatory_action":"wild_event"},
       "result":{"detail":{"weather_fatigue":1,"terrain_delay":0,"time_advanced":8,"arrived":"b"}}}') IS NOT TRUE
     OR ((r#>>'{result,detail,roll}')::int BETWEEN 1 AND 6) IS NOT TRUE
     OR cairn.execute(cid,8,q->>'action_id')->'result' IS DISTINCT FROM r->'result' THEN
    RAISE EXCEPTION 'weather settlement % %',q,r; END IF;
  UPDATE cairn.expeditions SET pending='[{"face":4}]' WHERE campaign_id=cid;
  q:=cairn.preview(cid,9,'wild_event','{"choice":"delay"}');
  r:=cairn.execute(cid,9,q->>'action_id');
  opts:=cairn.actions(cid,'wilderness')->'available';
  IF r#>>'{turn,mandatory_action}' IS DISTINCT FROM 'delay'
     OR (opts @> '[{"option":"watch","data":{"action":"delay"}}]') IS NOT TRUE
     OR jsonb_array_length(opts)<>1 THEN RAISE EXCEPTION 'unforced delay % %',r,opts; END IF;
  q:=cairn.preview(cid,10,'watch','{"action":"delay"}');
  r:=cairn.execute(cid,10,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"wild":{"debt":0},"mandatory_action":"wild_event"}}') IS NOT TRUE
     OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid) IS DISTINCT FROM 16 THEN
    RAISE EXCEPTION 'delay settlement %',r; END IF;
  RAISE SQLSTATE 'QT233' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QT233' THEN NULL; END;
END $$;

-- The detached group has a separate pack and catches up to the same
-- watch. Neither its food nor its hours can be charged to the hero.
DO $$
DECLARE cid uuid:=gen_random_uuid(); opts jsonb; q jsonb; r jsonb;
  camp jsonb:='{"team":"east","action":"camp","sleep":true,"feed":["ida"]}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Two paths","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET coins=20 WHERE id=cid;
  PERFORM cairn.play(cid,2,'hire','Tracker','{"key":"ida","name":"Ida","role":"tracker","days":3}');
  PERFORM cairn.play(cid,3,'location_add','Woods','{"key":"a","name":"Woods","description":"Pines"}');
  PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,5,'wilderness','Forest','{"season":"summer"}');
  q:=cairn.preview(cid,6,'team_split','{"team":"east","members":["ida"],"supplies":2}');
  r:=cairn.execute(cid,6,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"supplies":2,"wild":{"teams":{"east":{"supplies":2}}}}}') IS NOT TRUE
     OR cairn.preview(cid,7,'team_watch',camp)->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'split or early detached watch %',r; END IF;
  PERFORM cairn.play(cid,7,'watch','Search','{"action":"explore"}');
  UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
  PERFORM cairn.play(cid,8,'wild_event','Birds');
  opts:=cairn.actions(cid,'wilderness')->'available';
  IF (opts @> jsonb_build_array(jsonb_build_object('option','team_watch','data',camp))) IS NOT TRUE
     OR cairn.preview(cid,9,'watch','{"action":"explore"}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'missing detached camp choice %',opts; END IF;
  q:=cairn.preview(cid,9,'team_watch',camp);
  r:=cairn.execute(cid,9,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"mandatory_action":"team_event","supplies":2,
        "wild":{"teams":{"east":{"supplies":1,"hour":8}}}}}') IS NOT TRUE
     OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid)<>8
     OR cairn.execute(cid,9,q->>'action_id')->'result' IS DISTINCT FROM r->'result' THEN
    RAISE EXCEPTION 'detached camp repeated hours or food %',r; END IF;
  UPDATE cairn.expeditions SET teams=jsonb_set(teams,'{east,pending}','[{"face":4}]') WHERE campaign_id=cid;
  q:=cairn.preview(cid,10,'team_event','{"team":"east","choice":"ration"}');
  r:=cairn.execute(cid,10,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"supplies":2,"wild":{"teams":{"east":{"supplies":0}}}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'misapplied team loss %',r; END IF;
  q:=cairn.preview(cid,11,'team_join','{"team":"east"}');
  r:=cairn.execute(cid,11,q->>'action_id');
  IF r#>'{turn,wild,teams}' IS DISTINCT FROM '{}'::jsonb OR r#>>'{turn,party,ida,available}' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'reunion %',r; END IF;
  RAISE SQLSTATE 'QT234' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QT234' THEN NULL; END;
END $$;

-- Search, ignition, and a forced dungeon decision. A replay cannot
-- ignite another torch, repeat the event roll or spend another meal.
DO $$
DECLARE cid uuid:=gen_random_uuid(); opts jsonb; q jsonb; r jsonb; s jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Steps','{"name":"Crypt","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'take','Torch','{"item":"torch","quantity":1}');
  q:=cairn.preview(cid,3,'enter','{"room":"Crypt"}');
  r:=cairn.execute(cid,3,q->>'action_id');
  opts:=cairn.actions(cid,'dungeon')->'available';
  IF (opts @> '[{"option":"light","data":{"source":"torch"}}]') IS NOT TRUE
     OR opts @> '[{"option":"light","data":{"source":"lamp"}}]'
     OR cairn.preview(cid,4,'wait','{"hours":1}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,4,'delve','{"action":"move","feet":41}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,4,'delve','{"action":"act","trap":{"trigger":"chance","attribute":"str","die":6,"price":0}}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'dungeon guards % %',r,opts; END IF;
  q:=cairn.preview(cid,4,'light','{"source":"torch"}');
  r:=cairn.execute(cid,4,q->>'action_id');
  IF r#>>'{turn,dungeon,light,torch_uses}' IS DISTINCT FROM '2'
     OR cairn.execute(cid,4,q->>'action_id')->'turn' IS DISTINCT FROM r->'turn' THEN
    RAISE EXCEPTION 'ignition %',r; END IF;
  q:=cairn.preview(cid,5,'delve','{"action":"search","target":"Altar","steps":2}');
  r:=cairn.execute(cid,5,q->>'action_id');
  s:=r->'turn';
  opts:=cairn.actions(cid,'dungeon')->'available';
  IF (opts @> '[{"option":"delve","data":{"action":"search","target":"Altar"}}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'missing search continuation %',opts; END IF;
  q:=cairn.preview(cid,6,'delve','{"action":"search","target":"Altar"}');
  IF cairn.turn(cid) IS DISTINCT FROM s OR q#>>'{changes,rolls_on_execution}' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'search preview %',q; END IF;
  r:=cairn.execute(cid,6,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"dungeon":{"turns":2,"search":{"complete":true}}}}') IS NOT TRUE
     OR ((r#>>'{result,detail,event,face}')::int BETWEEN 1 AND 6) IS NOT TRUE
     OR cairn.execute(cid,6,q->>'action_id')->'result' IS DISTINCT FROM r->'result' THEN
    RAISE EXCEPTION 'dungeon roll or replay %',r; END IF;
  UPDATE cairn.dungeons SET pending='{"face":5}',last_event='{"face":5}' WHERE campaign_id=cid;
  opts:=cairn.actions(cid,'dungeon')->'available';
  IF (opts @> '[{"option":"resolve","data":{"choice":"ration"}},{"option":"resolve","data":{"choice":"fatigue"}},
                 {"option":"resolve","data":{"choice":"rest","safe":true}}]') IS NOT TRUE
     OR EXISTS(SELECT FROM jsonb_array_elements(opts) x WHERE x->>'option'<>'resolve')
     OR cairn.preview(cid,7,'leave','{}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'forced dungeon options %',opts; END IF;
  q:=cairn.preview(cid,7,'resolve','{"choice":"ration"}');
  r:=cairn.execute(cid,7,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"supplies":3,"dungeon":{"turns":2,"pending":null}}}') IS NOT TRUE
     OR cairn.execute(cid,7,q->>'action_id')->'turn' IS DISTINCT FROM r->'turn' THEN
    RAISE EXCEPTION 'dungeon payment %',r; END IF;
  RAISE SQLSTATE 'QT235' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QT235' THEN NULL; END;
END $$;

-- Prepayment, a later renewal, a real save and replay of the original hire.
DO $$
DECLARE cid uuid:=gen_random_uuid(); s jsonb; q jsonb; r jsonb; original jsonb; x jsonb;
  terms jsonb:='{"key":"ida","name":"Ida","role":"local_guide","days":1}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','A safe stop','{"name":"Contract","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET coins=20 WHERE id=cid;
  s:=cairn.turn(cid);
  IF cairn.preview(cid,2,'hire',terms||'{"rate":0}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,2,'hire',terms||'{"days":5}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'accepted unauthorized wages or unaffordable term'; END IF;
  q:=cairn.preview(cid,2,'hire',terms);
  IF q->>'action_id' IS NULL OR cairn.turn(cid) IS DISTINCT FROM s
     OR EXISTS(SELECT FROM cairn.allies WHERE campaign_id=cid) THEN
    RAISE EXCEPTION 'invalid or binding hire preview %',q; END IF;
  original:=cairn.execute(cid,2,q->>'action_id');
  IF (original @> '{"ok":true,"turn":{"coins":15,"version":3,"party":{"ida":{"paid_until":24,"rate":5}}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'wrong wage or duration %',original; END IF;
  x:=cairn.actions(cid,'party');
  IF (x->'available' @> '[{"option":"renew","data":{"key":"ida","days":1}},
                          {"option":"ally_save","data":{"key":"ida","attribute":"dex"}}]') IS NOT TRUE
     OR x->'available' @> '[{"option":"feed_ally"}]' THEN
    RAISE EXCEPTION 'wrong guide options %',x; END IF;
  x:=cairn.preview(cid,3,'renew','{"key":"ida","days":2}');
  r:=cairn.execute(cid,3,x->>'action_id');
  IF (r @> '{"ok":true,"turn":{"coins":5,"version":4,"party":{"ida":{"paid_until":72}}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'renewal did not extend paid contract %',r; END IF;
  x:=cairn.preview(cid,4,'ally_save','{"key":"ida","attribute":"dex"}');
  r:=cairn.execute(cid,4,x->>'action_id');
  IF ((r#>>'{result,detail,roll}')::int BETWEEN 1 AND 20) IS NOT TRUE
     OR r#>'{result,detail,target}' IS DISTINCT FROM original#>'{turn,party,ida,unit,dex}'
     OR cairn.execute(cid,4,x->>'action_id')->'result' IS DISTINCT FROM r->'result'
     OR cairn.execute(cid,2,q->>'action_id')->'result' IS DISTINCT FROM original->'result'
     OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>6
     OR cairn.turn(cid)#>'{party,ida,unit}' IS DISTINCT FROM original#>'{turn,party,ida,unit}' THEN
    RAISE EXCEPTION 'wrong save or rerolled hireling %',r; END IF;
  RAISE SQLSTATE 'QP231' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QP231' THEN NULL; END;
END $$;

-- Standalone camp cannot silently provide paid board or invent free meals.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; s jsonb; r jsonb; bad jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','The river','{"name":"Meals","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET coins=60,supplies=4 WHERE id=cid;
  PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
  PERFORM cairn.play(cid,3,'mount','Mule','{"key":"fen","name":"Fen","role":"mule"}');
  INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES(cid,'animal_feed',1);
  s:=cairn.turn(cid);
  FOREACH bad IN ARRAY ARRAY['{"safe_rest":true}'::jsonb,
    '{"safe_rest":true,"feed":["board:ida"]}','{"safe_rest":true,"feed":["stable:fen"]}',
    '{"safe_rest":true,"feed":["fen","fodder:fen"]}','{"safe_rest":true,"feed":["ghost"]}']
  LOOP
    IF cairn.preview(cid,4,'camp',bad)->>'allowed' IS DISTINCT FROM 'false' THEN
      RAISE EXCEPTION 'invalid standalone camp %',bad; END IF;
  END LOOP;
  r:=cairn.actions(cid,'rest');
  IF (r->'available' @> '[{"option":"camp","data":{"feed":["ida","fodder:fen"]}}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'missing fodder option %',r; END IF;
  q:=cairn.preview(cid,4,'camp','{"safe_rest":true,"feed":["fodder:fen"]}');
  IF q->>'action_id' IS NULL OR cairn.turn(cid) IS DISTINCT FROM s
     OR (SELECT remaining FROM cairn.power_stock WHERE campaign_id=cid AND item='animal_feed') IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'camp preview altered time or feed %',q; END IF;
  r:=cairn.execute(cid,4,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"version":5,"coins":25,"supplies":3,"party":{"ida":{"unit":{"hungry":true}}}}}') IS NOT TRUE
     OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid)<>8
     OR cairn.execute(cid,4,q->>'action_id')->'result' IS DISTINCT FROM r->'result'
     OR (SELECT remaining FROM cairn.power_stock WHERE campaign_id=cid AND item='animal_feed') IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'wrong watch, hunger or remaining fodder %',r; END IF;
  q:=cairn.preview(cid,5,'feed_ally','{"key":"ida"}');
  r:=cairn.execute(cid,5,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"version":6,"supplies":2,"party":{"ida":{"available":true}}}}') IS NOT TRUE
     OR cairn.preview(cid,6,'stow','{"key":"ida","item":"animal_feed","quantity":1}')->>'allowed'
        IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'feeding or opened package guard failed %',r; END IF;
  RAISE SQLSTATE 'QP232' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QP232' THEN NULL; END;
END $$;

-- Milestones use their recorded price, even after a negotiated change.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; r jsonb; data jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Workshop','{"name":"Milestone","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET coins=8 WHERE id=cid;
  q:=cairn.preview(cid,2,'downtime','{"type":"custom","goal":"Repair the well","safe":true}');
  r:=cairn.execute(cid,2,q->>'action_id');
  IF r#>>'{turn,downtime,stage}' IS DISTINCT FROM 'plan' THEN RAISE EXCEPTION 'project not started %',q; END IF;
  q:=cairn.preview(cid,3,'plan','{"steps":[{"task":"Buy stones","cost":{"gold":3}}]}');
  r:=cairn.execute(cid,3,q->>'action_id');
  IF r#>>'{turn,downtime,stage}' IS DISTINCT FROM 'work' THEN RAISE EXCEPTION 'missing work %',q; END IF;
  q:=cairn.preview(cid,4,'discount','{"reason":"Guild","pay":{"gold":2},"safe":true}');
  r:=cairn.execute(cid,4,q->>'action_id');
  IF r#>>'{turn,coins}' IS DISTINCT FROM '8'
     OR cairn.preview(cid,5,'work','{"safe":true,"pay":{"gold":3}}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'discount collected payment or stale price accepted %',r; END IF;
  SELECT a->'data' INTO STRICT data FROM jsonb_array_elements(cairn.actions(cid,'downtime')->'available') a
    WHERE a->>'option'='work';
  IF data IS DISTINCT FROM '{"safe":true,"pay":{"gold":2}}'::jsonb THEN RAISE EXCEPTION 'wrong current price %',data; END IF;
  q:=cairn.preview(cid,5,'work',data);
  r:=cairn.execute(cid,5,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"version":6,"coins":6,"last_project":{"stage":"complete"}}}') IS NOT TRUE
     OR cairn.execute(cid,5,q->>'action_id')->'result' IS DISTINCT FROM r->'result' THEN
    RAISE EXCEPTION 'milestone failed or charged twice %',r; END IF;
  RAISE SQLSTATE 'QP233' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QP233' THEN NULL; END;
END $$;
