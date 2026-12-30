-- Authorization is tested against effective rights, including PUBLIC,
-- every overload, legacy wrappers, private helpers, tables and views.
DO $$
DECLARE
  exposed oid[]:=ARRAY[
    'cairn.actions(uuid,text)'::regprocedure,'cairn.turn(uuid)'::regprocedure,
    'cairn.start_menu()'::regprocedure,'cairn.play_help(text)'::regprocedure,
    'cairn.character_sheet(uuid)'::regprocedure,'cairn.cancel_quote(uuid,text)'::regprocedure,
    'cairn.preview(uuid,int,text,jsonb)'::regprocedure,'cairn.execute(uuid,int,text)'::regprocedure];
  problem text; legacy text[]; cid uuid:=gen_random_uuid();
BEGIN
 IF (SELECT api_version FROM cairn.instant_start)<>24 OR (SELECT api_version FROM cairn.start_context)<>24 THEN
   RAISE EXCEPTION 'expected API 24'; END IF;
 IF EXISTS(SELECT FROM pg_roles WHERE rolname IN ('cairn_player','cairn_engine')
    AND (rolcanlogin OR rolsuper OR rolcreatedb OR rolcreaterole OR rolbypassrls OR rolreplication))
    OR pg_has_role('cairn_player','cairn_engine','MEMBER')
    OR has_schema_privilege('cairn_player','cairn','CREATE')
    OR has_schema_privilege('cairn_engine','cairn','CREATE') THEN RAISE EXCEPTION 'unsafe role'; END IF;
 SELECT string_agg(p.oid::regprocedure::text,', ') INTO problem FROM pg_proc p
   WHERE p.pronamespace='cairn'::regnamespace AND (
    has_function_privilege('cairn_player',p.oid,'EXECUTE')<>(p.oid=ANY(exposed))
    OR (p.oid=ANY(exposed) AND (NOT p.prosecdef OR p.proowner<>'cairn_engine'::regrole
      OR p.proconfig IS DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp'])));
 IF problem IS NOT NULL THEN RAISE EXCEPTION 'unexpected function rights %',problem; END IF;
 SELECT string_agg(c.relname,', ') INTO problem FROM pg_class c
   WHERE c.relnamespace='cairn'::regnamespace AND c.relkind IN ('v','r','p','m','f') AND
     (has_table_privilege('cairn_player',c.oid,'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege('cairn_player',c.oid,'INSERT,UPDATE,REFERENCES')
       OR has_any_column_privilege('cairn_player',c.oid,'SELECT')<>(c.relname IN ('instant_start','backgrounds','creation_market')));
 IF problem IS NOT NULL THEN RAISE EXCEPTION 'unexpected relation rights %',problem; END IF;
 -- Extract each top-level WHEN arm from the actual legacy dispatcher.
 SELECT array_agg(DISTINCT op[1]) INTO legacy
   FROM pg_proc p, LATERAL regexp_matches(p.prosrc,'    WHEN ([a-z_'' ,\n]+) THEN','g') arm,
      LATERAL regexp_matches(arm[1],'''([a-z_]+)''','g') op
   WHERE p.oid='cairn.play(uuid,integer,text,text,jsonb)'::regprocedure;
 IF cardinality(legacy) IS DISTINCT FROM 119 OR
    EXISTS(SELECT unnest(legacy) EXCEPT SELECT kind FROM cairn.action_access EXCEPT SELECT 'take')
    OR EXISTS(SELECT kind FROM cairn.action_access EXCEPT SELECT unnest(legacy)
       EXCEPT SELECT unnest(ARRAY['choose_difficulty','use','lodging_offer']))
    OR EXISTS(SELECT FROM cairn.action_access WHERE kind='take') THEN RAISE EXCEPTION 'dispatcher drift %',legacy; END IF;
 BEGIN
  PERFORM cairn.create_campaign(cid,'Audit','Mara',1,1,0,'Market');
  IF EXISTS(SELECT kind FROM cairn.action_access WHERE actor<>'creation'
      EXCEPT SELECT kind FROM cairn.decision_options(cairn.turn(cid))
      EXCEPT SELECT unnest(ARRAY['buy','sell','drop','magic_drop','backpack','equip','release','use'])) THEN
    RAISE EXCEPTION 'classified but not dispatched'; END IF;
  RAISE SQLSTATE 'QA240';
 EXCEPTION WHEN SQLSTATE 'QA240' THEN NULL; END;
END $$;

-- Non-owner connection. Even a known author token does not let the
-- player create resources. Old direct entry points stay private.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; r jsonb; s jsonb; op text; prohibited text[];
BEGIN
 BEGIN
  PERFORM cairn.create_campaign(cid,'Access','Mara',1,1,0,'Road');
  SELECT array_agg(kind) INTO prohibited FROM cairn.action_access WHERE actor='warden';
  q:=cairn.warden_preview(cid,0,'location_add','{"key":"a","name":"Town","description":"Plaza"}');
  IF q->>'action_id' IS NULL THEN RAISE EXCEPTION 'missing world quote %',q; END IF;
  SET LOCAL ROLE cairn_player;
  s:=cairn.turn(cid);
  IF (SELECT api_version FROM cairn.instant_start)<>24 OR cairn.play_help('zugriff') NOT LIKE '%Zustimmung%'
    OR cairn.character_sheet(cid) IS NULL THEN RAISE EXCEPTION 'unreadable player entry points'; END IF;
  BEGIN PERFORM cairn.play(cid,0,'take','Free','{"item":"torch","quantity":1}');
    RAISE EXCEPTION 'legacy write succeeded'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN UPDATE cairn.campaigns SET coins=99 WHERE id=cid;
    RAISE EXCEPTION 'direct write succeeded'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM cairn.warden_execute(cid,0,q->>'action_id');
    RAISE EXCEPTION 'world write succeeded'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM cairn.scene(cid,0,'Fake receipt');
    RAISE EXCEPTION 'scene bypass'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  FOREACH op IN ARRAY prohibited LOOP
    IF cairn.preview(cid,0,op,'{}')->>'code' IS DISTINCT FROM 'WARDEN_ONLY' THEN
      RAISE EXCEPTION 'world option reached player planner %',op; END IF;
  END LOOP;
  IF cairn.preview(cid,0,'take','{"item":"torch","quantity":1}')->>'code' IS DISTINCT FROM 'UNKNOWN_ACTION'
    OR cairn.preview(cid,0,'oracle','{}')->>'code' IS DISTINCT FROM 'WARDEN_PENDING'
    OR cairn.preview(cid,0,'delve','{"action":"act","trap":{}}')->>'code' IS DISTINCT FROM 'WARDEN_ONLY'
    OR cairn.actions(cid,'world')->>'code' IS DISTINCT FROM 'WARDEN_ONLY'
    OR cairn.cancel_quote(cid,q->>'action_id')->>'code' IS DISTINCT FROM 'UNKNOWN_OFFER'
    OR cairn.execute(cid,0,q->>'action_id')->>'code' IS DISTINCT FROM 'UNKNOWN_OFFER'
    OR cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'privilege bypass'; END IF;
  RESET ROLE;
  r:=cairn.warden_execute(cid,0,q->>'action_id');
  IF r->>'ok' IS DISTINCT FROM 'true' OR cairn.warden_execute(cid,0,q->>'action_id') IS DISTINCT FROM r THEN
    RAISE EXCEPTION 'world replay %',r; END IF;
  RAISE SQLSTATE 'QA241';
 EXCEPTION WHEN SQLSTATE 'QA241' THEN NULL; END;
END $$;

-- Creation, cancellation, retry and draft resumption through the same
-- restricted interface. No placeholder game exists before confirmation.
DO $$
DECLARE cid uuid:=gen_random_uuid(); other_id uuid:=gen_random_uuid(); a jsonb; q jsonb; r jsonb; z jsonb;
  d jsonb:='{"name":"Ödland","hero":"Mara","background":11,"difficulty":"mittel","narration":"Brücke"}';
BEGIN
 BEGIN
  SET LOCAL ROLE cairn_player;
  IF cairn.preview(cid,-1,'abenteuer',d-'difficulty')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,-1,'abenteuer',d||'{"coins":50}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'invalid creation terms'; END IF;
  a:=cairn.preview(cid,-1,'abenteuer',d);
  IF a->>'action_id' IS NULL OR a IS DISTINCT FROM cairn.preview(cid,-1,'abenteuer',d)
     OR cairn.execute(other_id,-1,a->>'action_id')->>'code' IS DISTINCT FROM 'UNKNOWN_OFFER'
     OR cairn.cancel_quote(cid,a->>'action_id')->>'cancelled' IS DISTINCT FROM 'true'
     OR cairn.execute(cid,-1,a->>'action_id')->>'code' IS DISTINCT FROM 'CANCELLED_OFFER' THEN
    RAISE EXCEPTION 'creation refusal %',a; END IF;
  q:=cairn.preview(cid,-1,'abenteuer',d);
  RESET ROLE;
  IF EXISTS(SELECT FROM cairn.campaigns WHERE id=cid) THEN RAISE EXCEPTION 'preview created game'; END IF;
  SET LOCAL ROLE cairn_player;
  r:=cairn.execute(cid,-1,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"version":2,"mandatory_action":"origin","warden":{"difficulty":"mittel"}}}') IS NOT TRUE
     OR cairn.execute(cid,-1,q->>'action_id') IS DISTINCT FROM r
     OR cairn.preview(cid,2,'scene','{"narration":"New trail"}')->>'code' IS DISTINCT FROM 'MANDATORY_ACTION'
     OR (cairn.actions(cid,'character')->'available' @> '[{"option":"swap"}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'draft or replay %',r; END IF;
  RESET ROLE;
  UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||'{"bonds":[],"questions":[]}'::jsonb,'["torch"]')
    WHERE campaign_id=cid;
  SET LOCAL ROLE cairn_player;
  a:=cairn.preview(cid,2,'finish','{"hero":"Mara"}');
  z:=cairn.execute(cid,2,a->>'action_id');
  IF z#>>'{turn,version}' IS DISTINCT FROM '3' OR z#>>'{turn,mandatory_action}' IS NOT NULL
    OR cairn.execute(cid,-1,q->>'action_id')->'result' IS DISTINCT FROM r->'result' THEN
    RAISE EXCEPTION 'finish % %',a,z; END IF;
  RESET ROLE;
  IF (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>4 THEN RAISE EXCEPTION 'duplicate creation'; END IF;
  RAISE SQLSTATE 'QA242';
 EXCEPTION WHEN SQLSTATE 'QA242' THEN NULL; END;
END $$;

-- Local gifts and quest rewards. All world changes use their own quotes.
-- The player can neither set the quest progress nor edit a registered price.
DO $$
DECLARE cid uuid:=gen_random_uuid(); second_id uuid:=gen_random_uuid(); pair jsonb; q jsonb; a jsonb; r jsonb;
  s jsonb; v int:=0; claim jsonb:='{"key":"delivery"}';
BEGIN
 BEGIN
  PERFORM cairn.create_campaign(cid,'Test','Mara',1,1,0,'Market');
  PERFORM cairn.create_campaign(second_id,'Other','Lee',1,1,0,'Road');
  FOR pair IN SELECT value FROM jsonb_array_elements('[
    ["location_add",{"key":"a","name":"Town","description":"Plaza"}],
    ["travel",{"to":"a"}],
    ["npc_add",{"key":"ada","name":"Ada","description":"Food","location":"a"}],
    ["shop_offer",{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}],
    ["lodging_offer",{"npc":"ada","room":"room","open":true}],
    ["quest_add",{"key":"delivery","title":"Parcel","objective":"Deliver","target":1,"giver":"ada"}],
    ["quest_offer",{"key":"delivery","coins":2,"supplies":0,"quantity":1,"item":"coil_rope"}],
    ["loot_register",{"key":"gift","coins":5,"supplies":1,"quantity":0,"narration":"Gastgeschenk"}]
  ]') LOOP
    s:=cairn.turn(cid);
    q:=cairn.warden_preview(cid,v,pair->>0,pair->1);
    IF q->>'action_id' IS NULL OR s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'world plan % %',pair,q; END IF;
    r:=cairn.warden_execute(cid,v,q->>'action_id');
    IF r->>'ok' IS DISTINCT FROM 'true' OR cairn.warden_execute(cid,v,q->>'action_id') IS DISTINCT FROM r THEN
      RAISE EXCEPTION 'world booking % %',pair,r; END IF;
    v:=v+1;
  END LOOP;
  SET LOCAL ROLE cairn_player;
  s:=cairn.turn(cid);
  a:=cairn.actions(cid,'quests');
  IF (a->'available' @> '[{"option":"loot_claim","data":{"key":"gift"}},{"option":"quest_abandon"}]') IS NOT TRUE
     OR a->'available' @> '[{"option":"quest_claim"}]'
     OR cairn.preview(cid,v,'quest_claim',claim)->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,v,'loot_claim','{"key":"gift","coins":50}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,v,'quest_step',claim)->>'code' IS DISTINCT FROM 'WARDEN_ONLY'
     OR cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'unearned reward %',a; END IF;
  q:=cairn.preview(cid,v,'loot_claim','{"key":"gift"}');
  IF q#>>'{reward,description}' IS DISTINCT FROM 'Gastgeschenk'
     OR cairn.execute(second_id,v,q->>'action_id')->>'code' IS DISTINCT FROM 'UNKNOWN_OFFER'
     OR cairn.execute(cid,v+1,q->>'action_id')->>'code' IS DISTINCT FROM 'STALE_OFFER' THEN
     RAISE EXCEPTION 'scope %',q; END IF;
  r:=cairn.execute(cid,v,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"coins":10,"supplies":5}}') IS NOT TRUE
     OR cairn.execute(cid,v,q->>'action_id') IS DISTINCT FROM r
     OR cairn.preview(cid,v+1,'loot_claim','{"key":"gift"}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'duplicate gift %',r; END IF;
  RESET ROLE;
  v:=v+1;
  q:=cairn.warden_preview(cid,v,'quest_step',claim);
  IF cairn.warden_execute(cid,v,q->>'action_id')#>>'{result,outcome}' IS DISTINCT FROM 'quest_completed' THEN
    RAISE EXCEPTION 'quest milestone %',q; END IF;
  v:=v+1;
  SET LOCAL ROLE cairn_player;
  q:=cairn.preview(cid,v,'quest_claim',claim);
  IF (q @> '{"allowed":true,"reward":{"coins":2,"item_code":"coil_rope"},"quest":{"status":"completed"}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'reward quote %',q; END IF;
  RESET ROLE;
  UPDATE cairn.rewards SET description='Revised' WHERE campaign_id=cid AND source_kind='quest';
  SET LOCAL ROLE cairn_player;
  IF cairn.execute(cid,v,q->>'action_id')->>'code' IS DISTINCT FROM 'STALE_OFFER' THEN
    RAISE EXCEPTION 'unversioned change accepted'; END IF;
  q:=cairn.preview(cid,v,'quest_claim',claim);
  r:=cairn.execute(cid,v,q->>'action_id');
  IF r#>>'{turn,coins}' IS DISTINCT FROM '12' OR cairn.execute(cid,v,q->>'action_id') IS DISTINCT FROM r
    OR cairn.preview(cid,v+1,'quest_claim',claim)->>'allowed' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'claim %',r; END IF;
  RESET ROLE;
  IF (SELECT quantity FROM cairn.inventory WHERE campaign_id=cid AND item_code='coil_rope') IS DISTINCT FROM 1
     OR (SELECT count(*) FROM cairn.rewards WHERE campaign_id=cid AND claimed_version IS NOT NULL)<>2 THEN
    RAISE EXCEPTION 'award inventory mismatch'; END IF;
  RAISE SQLSTATE 'QA243';
 EXCEPTION WHEN SQLSTATE 'QA243' THEN NULL; END;
END $$;

-- Distinct rejection cases, failed client transaction and late retry.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; r jsonb; d jsonb; s jsonb;
BEGIN
 BEGIN
  PERFORM cairn.create_campaign(cid,'Old rules','Mara',1,1,0,'Road');
  SET LOCAL ROLE cairn_player;
  s:=cairn.turn(cid);
  FOR d IN SELECT value FROM jsonb_array_elements('[null,3,"x",[],{},{"hours":null},{"hours":"2"},
      {"hours":0.5},{"hours":100000000000000000000},{"hours":1,"cost":0},{"hours":true}]') LOOP
    IF cairn.preview(cid,0,'wait',d)->>'allowed' IS DISTINCT FROM 'false' THEN
      RAISE EXCEPTION 'accepted malformed data %',d; END IF;
  END LOOP;
  q:=cairn.preview(cid,0,'wait','{"hours":2}');
  IF q#>>'{changes,minutes}' IS DISTINCT FROM '120' OR cairn.turn(cid) IS DISTINCT FROM s THEN
    RAISE EXCEPTION 'old game %',q; END IF;
  RESET ROLE;
  UPDATE cairn.action_quotes SET expires_at=clock_timestamp()-interval '1 second' WHERE action_id=(q->>'action_id')::uuid;
  SET LOCAL ROLE cairn_player;
  IF cairn.execute(cid,0,q->>'action_id')->>'code' IS DISTINCT FROM 'EXPIRED_OFFER'
    OR cairn.execute(cid,0,'bad id')->>'code' IS DISTINCT FROM 'UNKNOWN_OFFER' THEN RAISE EXCEPTION 'expiry'; END IF;
  q:=cairn.preview(cid,0,'wait','{"hours":2}');
  BEGIN
    r:=cairn.execute(cid,0,q->>'action_id');
    IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'first attempt failed %',r; END IF;
    RAISE SQLSTATE 'QA24R';
  EXCEPTION WHEN SQLSTATE 'QA24R' THEN NULL; END;
  IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'aborted transaction persisted'; END IF;
  r:=cairn.execute(cid,0,q->>'action_id');
  IF r#>>'{turn,version}' IS DISTINCT FROM '1' OR r->>'receipt_text' IS NULL THEN RAISE EXCEPTION 'retry %',r; END IF;
  d:=cairn.preview(cid,1,'scene','{"narration":"Trotz Nebel bleibt der Weg frei."}');
  IF cairn.execute(cid,1,d->>'action_id')#>>'{turn,scene}' IS DISTINCT FROM 'Trotz Nebel bleibt der Weg frei.'
    OR cairn.execute(cid,0,q->>'action_id')->'result' IS DISTINCT FROM r->'result'
    OR cairn.execute(cid,0,q->>'action_id')#>>'{turn,version}' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'late retry'; END IF;
  RESET ROLE;
  IF (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>3 OR
      (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid)<>2 THEN RAISE EXCEPTION 'double time'; END IF;
  RAISE SQLSTATE 'QA244';
 EXCEPTION WHEN SQLSTATE 'QA244' THEN NULL; END;
END $$;


-- Author-only inline hazards, group leadership and assistance at zero DEX.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; r jsonb;
  foe jsonb:='{"name":"Scout","hp":30,"str":10,"wil":10,"armor":1,"die":4}';
  trap_data jsonb:='{"action":"act","trap":{"trigger":"certain","attribute":"str","die":4}}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Danger","hero":"Mara","difficulty":"leicht"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.fighters SET unit=unit||'{"str":18,"max_str":18,"dex":0,"hp":50,"max_hp":50}' WHERE campaign_id=cid;
  IF cairn.turn(cid)->>'mandatory_action' IS DISTINCT FROM 'assistance'
     OR (cairn.actions(cid,'rest')->'available' @> '[{"option":"camp","data":{"assisted":true}}]') IS NOT TRUE
     OR cairn.preview(cid,2,'camp','{"npc":"ada","room":"room","safe_rest":true}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'missing assistance guard'; END IF;
  UPDATE cairn.fighters SET unit=unit||'{"dex":12,"max_dex":12}' WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'enter','Steps','{"room":"Crypt"}');
  q:=cairn.warden_preview(cid,3,'delve',trap_data);
  IF q->>'action_id' IS NULL OR cairn.execute(cid,3,q->>'action_id')->>'code' IS DISTINCT FROM 'UNKNOWN_OFFER' THEN
    RAISE EXCEPTION 'inline trap %',q; END IF;
  PERFORM cairn.warden_cancel(cid,q->>'action_id');
  q:=cairn.warden_preview(cid,3,'fight',jsonb_build_object('name','Guards','leader','a',
    'members',jsonb_build_object('a',foe,'b',foe)));
  r:=cairn.warden_execute(cid,3,q->>'action_id');
  IF r#>>'{turn,foe,leader}' IS DISTINCT FROM 'a' OR r#>>'{turn,mandatory_action}' IS DISTINCT FROM 'combat'
     OR (cairn.actions(cid,'combat')->'available' @> '[{"option":"attack","data":{"target":"a"}}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'group leadership % %',q,r; END IF;
  RAISE SQLSTATE 'QA245';
 EXCEPTION WHEN SQLSTATE 'QA245' THEN NULL; END;
END $$;

-- Existing campaign, explicit level, real W20 and permanent closure.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; r jsonb; old_quote jsonb; old_reply jsonb;
BEGIN
 BEGIN
  PERFORM cairn.create_campaign(cid,'Resume','Mara',1,1,0,'Road');
  SET LOCAL ROLE cairn_player;
  q:=cairn.preview(cid,0,'choose_difficulty','{"difficulty":"leicht"}');
  r:=cairn.execute(cid,0,q->>'action_id');
  IF r#>>'{turn,warden,difficulty}' IS DISTINCT FROM 'leicht'
    OR cairn.preview(cid,1,'choose_difficulty','{"difficulty":"leicht"}')->>'code' IS DISTINCT FROM 'ALREADY_SELECTED' THEN
    RAISE EXCEPTION 'level %',r; END IF;
  q:=cairn.preview(cid,1,'roll','{}');
  r:=cairn.execute(cid,1,q->>'action_id');
  IF r#>>'{turn,d20,str}' IS NULL THEN RAISE EXCEPTION 'missing attributes %',r; END IF;
  old_quote:=cairn.preview(cid,2,'save','{"attribute":"dex","narration":"Bei einem Fehlschlag entkommt die Wache."}');
  old_reply:=cairn.execute(cid,2,old_quote->>'action_id');
  IF old_reply#>>'{turn,version}' IS DISTINCT FROM '3' OR old_reply#>>'{turn,d20,can_swap}' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'save %',old_reply; END IF;
  q:=cairn.preview(cid,3,'close','{}');
  r:=cairn.execute(cid,3,q->>'action_id');
  IF r#>>'{turn,mandatory_action}' IS DISTINCT FROM 'closed' OR r#>'{turn,action_categories}' IS DISTINCT FROM '[]'
    OR cairn.preview(cid,4,'oracle','{}')->>'allowed' IS DISTINCT FROM 'false'
    OR cairn.execute(cid,2,old_quote->>'action_id')->'result' IS DISTINCT FROM old_reply->'result' THEN
    RAISE EXCEPTION 'closed game or replay %',r; END IF;
  RESET ROLE;
  RAISE SQLSTATE 'QA246';
 EXCEPTION WHEN SQLSTATE 'QA246' THEN NULL; END;
END $$;


-- No classified option accepts an extra top-level field. Empty categories
-- have a real result. Unregistered gifts are never presented as offers.
DO $$
DECLARE cid uuid:=gen_random_uuid(); ops text[]; op text; s jsonb; q jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Smoke","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  SELECT array_agg(kind) INTO ops FROM cairn.action_access;
  SET LOCAL ROLE cairn_player;
  s:=cairn.turn(cid);
  PERFORM FROM cairn.creation_market LIMIT 1;
  FOREACH op IN ARRAY ops LOOP
    IF cairn.preview(cid,2,op,'{"unlisted_field":true}')->>'allowed' IS DISTINCT FROM 'false' THEN
      RAISE EXCEPTION 'accepted extra field %',op; END IF;
  END LOOP;
  FOR op IN SELECT jsonb_array_elements_text(s->'action_categories') LOOP
    q:=cairn.actions(cid,op);
    IF q->>'ok' IS DISTINCT FROM 'true' OR jsonb_typeof(q->'available') IS DISTINCT FROM 'array'
       OR (op='quests' AND (q->'available'<>'[]' OR q->'forms'<>'[]')) THEN
      RAISE EXCEPTION 'discovery % %',op,q; END IF;
  END LOOP;
  IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'discovery advanced campaign'; END IF;
  RESET ROLE;
  IF EXISTS(SELECT FROM cairn.action_quotes WHERE campaign_id=cid) THEN RAISE EXCEPTION 'unexpected token'; END IF;
  RAISE SQLSTATE 'QA247';
 EXCEPTION WHEN SQLSTATE 'QA247' THEN NULL; END;
END $$;
