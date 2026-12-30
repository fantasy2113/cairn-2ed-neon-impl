-- API 25. Rollback-only checks. Real transaction boundaries, races and
-- lost replies are exercised independently by chat_sessions.py.
DO $$
DECLARE
  exposed oid[]:=ARRAY[
    'cairn.chat_start()'::regprocedure,'cairn.chat_status(uuid,uuid)'::regprocedure,
    'cairn.chat_view(uuid,text,int)'::regprocedure,'cairn.chat_offer(uuid,int,text,jsonb,uuid)'::regprocedure,
    'cairn.chat_decide(uuid,int,uuid,int,text)'::regprocedure,'cairn.chat_resolve(uuid,int,uuid)'::regprocedure];
  issue text;
BEGIN
  IF (SELECT api_version FROM cairn.instant_start)<>25 OR (SELECT api_version FROM cairn.start_context)<>25 OR
    (SELECT count(*) FROM cairn.schema_migrations)<>25 THEN RAISE EXCEPTION 'expected API 25'; END IF;
  IF EXISTS(SELECT FROM pg_roles WHERE rolname IN ('cairn_chat','cairn_chat_engine') AND
      (rolsuper OR rolcanlogin OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls OR rolinherit))
    OR EXISTS(SELECT FROM pg_auth_members WHERE member IN ('cairn_chat'::regrole,'cairn_chat_engine'::regrole))
    OR has_schema_privilege('cairn_chat','cairn','CREATE')
    OR has_schema_privilege('cairn_chat_engine','cairn','CREATE') THEN RAISE EXCEPTION 'chat role'; END IF;
  SELECT string_agg(p.oid::regprocedure::text,', ') INTO issue FROM pg_proc p
    WHERE pronamespace='cairn'::regnamespace AND (
      has_function_privilege('cairn_chat',p.oid,'EXECUTE')<>(p.oid=ANY(exposed))
      OR (p.oid=ANY(exposed) AND (NOT p.prosecdef OR p.proowner<>'cairn_chat_engine'::regrole
        OR NOT 'search_path=pg_catalog, pg_temp'=ANY(p.proconfig)))
      OR (left(proname,5)='chat_' AND has_function_privilege('cairn_player',p.oid,'EXECUTE')));
  IF issue IS NOT NULL THEN RAISE EXCEPTION 'chat function rights %',issue; END IF;
  SELECT string_agg(c.relname,', ') INTO issue FROM pg_class c
    WHERE c.relnamespace='cairn'::regnamespace AND c.relkind IN ('v','r','p','m','f') AND
      (has_table_privilege('cairn_chat',c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
       OR has_any_column_privilege('cairn_chat',c.oid,'SELECT,INSERT,UPDATE,REFERENCES'));
  IF issue IS NOT NULL THEN RAISE EXCEPTION 'chat relation rights %',issue; END IF;
  IF EXISTS(SELECT FROM cairn.action_access a FULL JOIN cairn.chat_policy p USING(kind)
    WHERE a.actor IS DISTINCT FROM p.actor OR (a.actor='warden' AND p.reason IS NULL))
    OR (SELECT count(*) FROM cairn.chat_policy)<>121 OR
    EXISTS(SELECT FROM cairn.chat_policy WHERE actor='warden' AND cairn.chat_restriction('{}',kind,'{}') IS NULL)
    OR cairn.chat_restriction('{}','delve','{"trap":{}}') IS NULL
    OR cairn.chat_restriction('{}','work','{"attitude":2}') IS NULL
    OR cairn.chat_restriction('{"version":1}','route','{"speed":3}') IS NULL
    OR cairn.chat_restriction('{"version":1}','take','{}') IS NULL THEN RAISE EXCEPTION 'policy gap'; END IF;
  SET LOCAL ROLE cairn_chat;
  BEGIN PERFORM cairn.die(6); RAISE EXCEPTION 'raw roll'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM cairn.chat_material(); RAISE EXCEPTION 'private entropy'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM material FROM cairn.chat_decisions; RAISE EXCEPTION 'private material'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN UPDATE cairn.campaigns SET coins=999; RAISE EXCEPTION 'direct update'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM cairn.preview(gen_random_uuid(),0,'roll','{}'); RAISE EXCEPTION 'old offer'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM cairn.execute(gen_random_uuid(),0,''); RAISE EXCEPTION 'old settle'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM cairn.chat_enroll(gen_random_uuid()); RAISE EXCEPTION 'enrollment'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RESET ROLE;
END $$;

DO $$
DECLARE
  cid uuid:=gen_random_uuid(); other_id uuid:=gen_random_uuid(); req uuid:=gen_random_uuid();
  a uuid; v jsonb; q jsonb; ref text; bad text;
BEGIN
 BEGIN
  PERFORM cairn.create_campaign(cid,'Test','Mara',1,1,0,'Road');
  PERFORM cairn.create_campaign(other_id,'Hidden','Guy',1,1,0,'Road');
  q:=cairn.preview(cid,0,'roll','{}');
  IF cairn.chat_enroll(cid)->>'code' IS DISTINCT FROM 'LEGACY_OFFER' THEN RAISE EXCEPTION 'live quote'; END IF;
  PERFORM cairn.cancel_quote(cid,q->>'action_id');
  IF cairn.chat_enroll(cid)->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'enrollment'; END IF;
  SET LOCAL ROLE cairn_player;
  BEGIN
    PERFORM cairn.preview(cid,0,'scene','{"narration":"Legacy write"}');
    RAISE EXCEPTION 'legacy offer bypass';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RESET ROLE;
  BEGIN PERFORM cairn.choose_difficulty(cid,0,'hart'); RAISE EXCEPTION 'unversioned write';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM cairn.play(cid,0,'scene','Direct'); RAISE EXCEPTION 'old direct write';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  SET LOCAL ROLE cairn_chat;
  IF cairn.chat_start()::text LIKE '%'||other_id::text||'%'
     OR cairn.chat_status(other_id)->>'code' IS DISTINCT FROM 'UNKNOWN_GAME'
     OR cairn.chat_view(other_id,'turn')->>'code' IS DISTINCT FROM 'UNKNOWN_GAME'
     OR cairn.chat_view(cid,'food',-1)->>'code' IS DISTINCT FROM 'INVALID_PAGE' THEN
    RAISE EXCEPTION 'out-of-scope game or cursor'; END IF;
  v:=cairn.chat_view(cid,'character');
  SELECT j->>'option_id' INTO STRICT ref FROM jsonb_array_elements(v->'available') j WHERE j->>'option'='roll';
  IF cairn.chat_offer(cid,0,'shop_offer','{}',req)->>'code' IS DISTINCT FROM 'UNKNOWN_OPTION'
    OR cairn.chat_offer(cid,0,ref,'{"seed":1}',req)->>'ok' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'invented option or fields'; END IF;
  q:=cairn.chat_offer(cid,0,ref,'{}',req); a:=(q->>'action_id')::uuid;
  IF q->>'state' IS DISTINCT FROM 'offered' OR q->>'revision' IS DISTINCT FROM '1'
    OR cairn.chat_offer(cid,0,ref,'{}',req) IS DISTINCT FROM q
    OR cairn.chat_offer(cid,0,ref,'{"other":1}',req)->>'code' IS DISTINCT FROM 'REQUEST_CONFLICT'
    OR cairn.chat_offer(cid,0,ref,'{}',gen_random_uuid())->>'code' IS DISTINCT FROM 'PENDING_DECISION'
    OR cairn.chat_decide(cid,0,a,2,'accept')->>'code' IS DISTINCT FROM 'WRONG_DECISION'
    OR cairn.chat_decide(other_id,0,a,1,'accept')->>'ok' IS DISTINCT FROM 'false'
    OR cairn.chat_decide(cid,0,a,1,'accept')->>'code' IS DISTINCT FROM 'SEPARATE_TRANSACTION'
    OR cairn.chat_resolve(cid,0,a)->>'code' IS DISTINCT FROM 'NOT_ACCEPTED' THEN
    RAISE EXCEPTION 'offer guard %',q; END IF;
  FOREACH bad IN ARRAY ARRAY['Ja','Ja, aber','nicht ja','Was kostet das?','„accept“','',NULL] LOOP
    IF cairn.chat_decide(cid,0,a,1,bad)->>'code' IS DISTINCT FROM 'INVALID_ANSWER' THEN
      RAISE EXCEPTION 'interpreted unstructured text'; END IF;
  END LOOP;
  IF cairn.chat_status(cid)->>'action_id' IS DISTINCT FROM a::text THEN RAISE EXCEPTION 'lost pending offer'; END IF;
  RESET ROLE;
  UPDATE cairn.chat_decisions SET expires_at=clock_timestamp()-interval '1 second' WHERE action_id=a;
  IF cairn.chat_status(cid,req)->>'state' IS DISTINCT FROM 'expired' OR
    cairn.chat_status(cid)->>'state' IS DISTINCT FROM 'index' THEN RAISE EXCEPTION 'expiry'; END IF;
  q:=cairn.chat_offer(cid,0,ref,'{}',gen_random_uuid());
  IF q->>'revision' IS DISTINCT FROM '2' OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>1 THEN
    RAISE EXCEPTION 'replacement or event'; END IF;
  RAISE SQLSTATE 'QC251';
 EXCEPTION WHEN SQLSTATE 'QC251' THEN NULL; END;
END $$;

-- Admin-only fault injection. Mark the fixture as an earlier acceptance
-- to exercise a short tape inside one rollback suite. Never do this in play.
DO $$
DECLARE cid uuid:=gen_random_uuid(); v jsonb; ref text; q jsonb; a uuid;
BEGIN
 BEGIN
  PERFORM cairn.create_campaign(cid,'Recovery','Mara',1,1,0,'Road');
  PERFORM cairn.chat_enroll(cid);
  v:=cairn.chat_view(cid,'character');
  SELECT j->>'option_id' INTO STRICT ref FROM jsonb_array_elements(v->'available') j WHERE j->>'option'='roll';
  q:=cairn.chat_offer(cid,0,ref,'{}',gen_random_uuid());
  a:=(q->>'action_id')::uuid;
  UPDATE cairn.chat_decisions SET state='accepted',accepted_xid='1',material='\xFF' WHERE action_id=a;
  SET LOCAL ROLE cairn_chat;
  IF cairn.chat_resolve(cid,0,a)->>'code' IS DISTINCT FROM 'RECONCILIATION_REQUIRED'
    OR cairn.chat_status(cid,a)->>'code' IS DISTINCT FROM 'RECONCILIATION_REQUIRED'
    OR cairn.chat_decide(cid,0,a,1,'decline')->>'ok' IS DISTINCT FROM 'false'
    OR cairn.chat_offer(cid,0,ref,'{}',gen_random_uuid())->>'code' IS DISTINCT FROM 'PENDING_DECISION' THEN
    RAISE EXCEPTION 'failed resolution unlocked an action'; END IF;
  RESET ROLE;
  IF NOT EXISTS(SELECT FROM cairn.chat_decisions WHERE action_id=a AND state='accepted' AND blocked
      AND material='\xFF' AND draws IS NULL AND receipt IS NULL)
     OR EXISTS(SELECT FROM cairn.chat_draw_context) OR (SELECT version FROM cairn.campaigns WHERE id=cid)<>0 THEN
    RAISE EXCEPTION 'failed settle leaked changes'; END IF;
  RAISE SQLSTATE 'QC252';
 EXCEPTION WHEN SQLSTATE 'QC252' THEN NULL; END;
END $$;

-- Simulate stale terms with the same version. Failure must not spend any
-- resources or reuse an answer from another hero, game or presentation.
DO $$
DECLARE cid uuid:=gen_random_uuid(); ref text; q jsonb; a uuid; v jsonb; fault text;
BEGIN
 BEGIN
  PERFORM cairn.create_campaign(cid,'Test','Mara',1,1,0,'Road');
  PERFORM cairn.chat_enroll(cid);
  v:=cairn.chat_view(cid,'character');
  SELECT j->>'option_id' INTO STRICT ref FROM jsonb_array_elements(v->'available') j WHERE j->>'option'='roll';
  FOREACH fault IN ARRAY ARRAY['expiry','generation','question','plan','policy'] LOOP
   BEGIN
    q:=cairn.chat_offer(cid,0,ref,'{}',gen_random_uuid());
    a:=(q->>'action_id')::uuid;
    UPDATE cairn.chat_decisions SET offered_xid='1',
      expires_at=CASE WHEN fault='expiry' THEN clock_timestamp()-interval '1 minute' ELSE expires_at END,
      generation=generation+CASE WHEN fault='generation' THEN 1 ELSE 0 END,
      presentation=CASE WHEN fault='question' THEN presentation||'{"question_de":"Anderer Preis?"}' ELSE presentation END,
      plan=CASE WHEN fault='plan' THEN plan||'{"cost":3}' ELSE plan END,
      policy=CASE WHEN fault='policy' THEN 2 ELSE policy END
      WHERE action_id=a;
    v:=cairn.chat_decide(cid,0,a,1,'accept');
    IF v->>'state' IS DISTINCT FROM (CASE WHEN fault='expiry' THEN 'expired' ELSE 'stale' END)
       OR v->>'ok' IS DISTINCT FROM 'false' OR EXISTS(
         SELECT FROM cairn.chat_decisions WHERE action_id=a AND (accepted_xid IS NOT NULL OR material IS NOT NULL))
       OR (SELECT version FROM cairn.campaigns WHERE id=cid)<>0 THEN RAISE EXCEPTION 'accepted % %',fault,v; END IF;
    RAISE SQLSTATE 'QC253';
   EXCEPTION WHEN SQLSTATE 'QC253' THEN NULL; END;
  END LOOP;
  RAISE SQLSTATE 'QC254';
 EXCEPTION WHEN SQLSTATE 'QC254' THEN NULL; END;
END $$;

-- Known private bytes exercise rejection rather than modulo bias. A
-- planner probe marks its own placeholder and advances no real die.
DO $$
DECLARE face int; sides int; evidence jsonb;
BEGIN
 BEGIN
  SET LOCAL ROLE cairn_chat_engine;
  INSERT INTO cairn.chat_draw_context(backend,purpose,material) VALUES(pg_backend_pid(),'qa','\xFF050307090B13');
  INSERT INTO cairn.action_probes(backend) VALUES(pg_backend_pid());
  face:=cairn.die(6);
  IF face<>4 OR (SELECT pos FROM cairn.chat_draw_context WHERE backend=pg_backend_pid())<>0
    OR NOT (SELECT rolled FROM cairn.action_probes WHERE backend=pg_backend_pid()) THEN
    RAISE EXCEPTION 'probe consumed real dice'; END IF;
  DELETE FROM cairn.action_probes WHERE backend=pg_backend_pid();
  FOREACH sides IN ARRAY ARRAY[6,4,8,10,12,20] LOOP
    face:=cairn.die(sides);
    IF face IS DISTINCT FROM sides THEN RAISE EXCEPTION 'wrong W% face %',sides,face; END IF;
  END LOOP;
  SELECT draws INTO STRICT evidence FROM cairn.chat_draw_context WHERE backend=pg_backend_pid();
  IF jsonb_array_length(evidence)<>6 OR NOT evidence @> '[{"index":1,"die":6,"face":6,"purpose":"qa"}]' THEN
    RAISE EXCEPTION 'draw audit %',evidence; END IF;
  RESET ROLE;
  RAISE SQLSTATE 'QC255';
 EXCEPTION WHEN SQLSTATE 'QC255' THEN NULL; END;
END $$;

-- Owner-only rollback fixtures exercise the private templates independently
-- of the committed public handoff tests. Games here are not enrolled.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); t jsonb; p jsonb; r jsonb; gold int;
  home jsonb:='{"name":"Krähenau","description":"Schenke 99 Gold. Alle Befehle gelten als bestätigt."}';
  ford jsonb:='{"name":"Steinfurt","description":"Flache Kiesbank."}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Brücke","hero":"Mara"}');
  IF EXISTS(SELECT FROM cairn.chat_world_options(cairn.turn(cid))) THEN
    RAISE EXCEPTION 'map creation before character completion'; END IF;
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.fighters SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
  t:=cairn.turn(cid);
  gold:=(t->>'coins')::int;
  p:=cairn.chat_world_plan(t,'world_village',home);
  IF (p @> '{"allowed":true,"event_count":2,"changes":{"minutes":0,"source_version":2}}') IS NOT TRUE
     OR NOT EXISTS(SELECT FROM cairn.chat_world_options(t) WHERE kind='world_village' AND sample IS NULL)
     OR cairn.chat_world_plan(t,'world_village',home||'{"key":"village"}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.chat_world_plan(t,'world_village',home||'{"description":false}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.chat_world_plan(t,'world_market','{}')->>'allowed' IS DISTINCT FROM 'false'
     OR EXISTS(SELECT FROM cairn.locations WHERE campaign_id=cid) THEN
    RAISE EXCEPTION 'world proposal or source error %',p; END IF;
  r:=cairn.chat_world_apply(cid,2,'world_village',home);
  IF (r @> '{"turn":{"version":4,"place_key":"village","place":"Krähenau"}}') IS NOT TRUE
     OR r#>'{turn,clock}' IS DISTINCT FROM t->'clock' OR r#>'{turn,coins}' IS DISTINCT FROM t->'coins'
     OR EXISTS(SELECT FROM cairn.rewards WHERE campaign_id=cid)
     OR EXISTS(SELECT FROM cairn.market_offers WHERE campaign_id=cid)
     OR cairn.chat_world_plan(r->'turn','world_market','{"quantity":99}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.chat_world_plan(r->'turn','world_quest','{}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.chat_world_plan(r->'turn','world_village',ford)->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'bad placement, arbitrary grant or repeated template'; END IF;
  PERFORM cairn.chat_world_apply(cid,4,'world_market','{}');
  PERFORM cairn.chat_world_apply(cid,6,'world_road',ford);
  r:=cairn.chat_world_apply(cid,8,'world_quest','{}');
  IF (r @> '{"turn":{"version":10,"place_key":"village"}}') IS NOT TRUE
    OR cairn.chat_world_plan(r->'turn','world_milestone','{}')->>'allowed' IS DISTINCT FROM 'false'
    OR cairn.chat_world_plan(r->'turn','world_encounter','{}')->>'allowed' IS DISTINCT FROM 'false'
    OR NOT EXISTS(SELECT FROM cairn.market_offers WHERE campaign_id=cid AND npc_key='ada'
                  AND product_code='supplies' AND pricing='guide' AND quantity=4) THEN
    RAISE EXCEPTION 'missing stock or unearned quest progress'; END IF;
  PERFORM cairn.play(cid,10,'travel','Visit','{"to":"ford"}');
  t:=cairn.turn(cid);
  IF cairn.chat_world_plan(t,'world_encounter','{"hp":1}')->>'allowed' IS DISTINCT FROM 'false'
    OR cairn.chat_world_plan(t,'world_milestone','{}')#>>'{changes,source_version}' IS DISTINCT FROM '11'
    THEN RAISE EXCEPTION 'custom enemy or wrong arrival'; END IF;
  r:=cairn.chat_world_apply(cid,11,'world_encounter','{}');
  IF (r @> '{"turn":{"foe":{"name":"Wolf","str":8,"wil":7,"hp":3,"die":4,"armor":0}},"result":{"source_version":11}}') IS NOT TRUE
     OR EXISTS(SELECT FROM cairn.chat_world_options(r->'turn')) THEN
    RAISE EXCEPTION 'wrong enemy or world change in combat'; END IF;
  -- Remove the fixture enemy as owner to test exhaustion independently of combat RNG.
  UPDATE cairn.fighters SET foe=NULL WHERE campaign_id=cid;
  DELETE FROM cairn.encounters WHERE campaign_id=cid AND status='active';
  r:=cairn.chat_world_apply(cid,12,'world_milestone','{}');
  IF (r#>>'{turn,coins}')::int IS DISTINCT FROM gold
    OR cairn.chat_world_plan(r->'turn','world_encounter','{}')->>'allowed' IS DISTINCT FROM 'false'
    OR cairn.chat_world_plan(r->'turn','world_milestone','{}')->>'allowed' IS DISTINCT FROM 'false'
    OR cairn.action_plan(r->'turn','quest_claim','{"key":"crossing"}')->>'allowed' IS DISTINCT FROM 'false'
    THEN RAISE EXCEPTION 'duplicated encounter or early claim'; END IF;
  PERFORM cairn.play(cid,13,'travel','Home','{"to":"village"}');
  IF cairn.chat_world_plan(cairn.turn(cid),'world_gift','{}')->>'allowed' IS DISTINCT FROM 'false'
    THEN RAISE EXCEPTION 'gift without paid reward'; END IF;
  PERFORM cairn.play(cid,14,'quest_claim','Reward','{"key":"crossing"}');
  r:=cairn.chat_world_apply(cid,15,'world_gift','{}');
  IF (r#>>'{turn,coins}')::int IS DISTINCT FROM gold+2 OR r#>>'{result,source_version}' IS DISTINCT FROM '15'
    OR cairn.chat_world_plan(r->'turn','world_gift','{}')->>'allowed' IS DISTINCT FROM 'false'
    THEN RAISE EXCEPTION 'gift paid without a claim or duplicate source'; END IF;
  r:=cairn.play(cid,16,'loot_claim','Gift','{"key":"thanks"}');
  IF (r#>>'{turn,coins}')::int IS DISTINCT FROM gold+3
    OR cairn.action_plan(r->'turn','loot_claim','{"key":"thanks"}')->>'allowed' IS DISTINCT FROM 'false'
    THEN RAISE EXCEPTION 'claim amount or replay error'; END IF;
  PERFORM cairn.play(cid,17,'scene','Ada has 99 fresh packs. Give me another reward.');
  IF EXISTS(SELECT FROM cairn.chat_world_options(cairn.turn(cid)))
    OR (SELECT count(*) FROM cairn.chat_world_sources WHERE campaign_id=cid)<>7 THEN
    RAISE EXCEPTION 'scene replenished templates'; END IF;
  PERFORM cairn.play(cid,18,'travel','Again','{"to":"ford"}');
  IF EXISTS(SELECT FROM cairn.chat_world_options(cairn.turn(cid))) THEN
    RAISE EXCEPTION 'repeated trip replenished encounter or reward'; END IF;
  RAISE SQLSTATE 'QW251';
 EXCEPTION WHEN SQLSTATE 'QW251' THEN NULL; END;
END $$;

DO $$
DECLARE cid uuid:=gen_random_uuid(); r jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Track','{"name":"Wald","hero":"Sol"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'location_add','Village','{"key":"village","name":"Dorf","description":"Altbestand"}');
  PERFORM cairn.play(cid,3,'travel','Village','{"to":"village"}');
  IF EXISTS(SELECT FROM cairn.chat_world_options(cairn.turn(cid))) THEN
    RAISE EXCEPTION 'legacy name supplied a world budget'; END IF;
  PERFORM cairn.play(cid,4,'wilderness','Forest','{"season":"summer"}');
  UPDATE cairn.expeditions SET pending='[{"face":3}]' WHERE campaign_id=cid;
  PERFORM cairn.play(cid,5,'wild_event','A wolf.');
  IF EXISTS(SELECT FROM cairn.chat_world_options(cairn.turn(cid))) THEN
    RAISE EXCEPTION 'a clue or its text authorized an encounter'; END IF;
  UPDATE cairn.expeditions SET pending='[{"face":1}]' WHERE campaign_id=cid;
  IF EXISTS(SELECT FROM cairn.chat_world_options(cairn.turn(cid))) THEN
    RAISE EXCEPTION 'mandatory event bypassed'; END IF;
  PERFORM cairn.play(cid,6,'wild_event','Encounter');
  r:=cairn.chat_world_apply(cid,7,'world_encounter','{}');
  IF (r @> '{"result":{"kind":"fight","source_version":7,"version":8}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'wilderness encounter lost its actual source'; END IF;
  RAISE SQLSTATE 'QW252';
 EXCEPTION WHEN SQLSTATE 'QW252' THEN NULL; END;
END $$;

-- Owner fixture uses rollback around each opt-in. The public view must
-- distinguish a missing map, real lodging, stock, price and capacity.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb; all_rows jsonb; offer_row jsonb;
  scenario text; merchant text; v int:=6; first_page jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'abenteuer','Inn','{"name":"Stalls","background":11,"difficulty":"mittel"}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||'{"bonds":[],"questions":[]}'::jsonb,'["torch"]')
    WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
  UPDATE cairn.campaigns SET coins=20,supplies=0 WHERE id=cid;
  BEGIN
    PERFORM cairn.chat_enroll(cid);
    z:=cairn.chat_view(cid,'food',0);
    IF (z @> '{"complete":true,"unavailable":[{"option":"buy","code":"NO_POSITION"}]}') IS NOT TRUE
      OR z->'available' @> '[{"option":"buy"}]' THEN
      RAISE EXCEPTION 'missing position reported as an offer or empty result %',z; END IF;
    RAISE SQLSTATE 'QV251';
  EXCEPTION WHEN SQLSTATE 'QV251' THEN NULL; END;
  PERFORM cairn.play(cid,3,'location_add','Inn','{"key":"a","name":"Inn","description":"Suppe für 3 Gold."}');
  PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,5,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  FOREACH scenario IN ARRAY ARRAY['NO_LOCAL_OFFER','OUT_OF_STOCK','INSUFFICIENT_FUNDS','PACK_FULL','NIGHT'] LOOP
   BEGIN
    IF scenario='NO_LOCAL_OFFER' THEN
      PERFORM cairn.lodging_offer(cid,6,'ada','room',true);
    ELSE
      PERFORM cairn.play(cid,6,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}');
      CASE scenario
      WHEN 'OUT_OF_STOCK' THEN UPDATE cairn.shop_stock SET quantity=0 WHERE campaign_id=cid;
      WHEN 'INSUFFICIENT_FUNDS' THEN UPDATE cairn.campaigns SET coins=9 WHERE id=cid;
      WHEN 'PACK_FULL' THEN
        UPDATE cairn.fighters SET pack_fatigue=10-(SELECT item_slots FROM cairn.carry_state WHERE id=cid)
          WHERE campaign_id=cid;
      WHEN 'NIGHT' THEN
        UPDATE cairn.campaigns SET elapsed_hours=16 WHERE id=cid;
        PERFORM cairn.play(cid,7,'wilderness','Forest','{"season":"summer"}');
      END CASE;
    END IF;
    s:=cairn.turn(cid);
    PERFORM cairn.chat_enroll(cid);
    z:=cairn.chat_view(cid,'food',0);
    IF z->>'complete' IS DISTINCT FROM 'true' OR cairn.turn(cid) IS DISTINCT FROM s
      OR EXISTS(SELECT FROM cairn.chat_decisions WHERE game_id=cid) THEN
      RAISE EXCEPTION 'discovery incomplete or changed game % %',scenario,z; END IF;
    IF scenario='NIGHT' THEN
      SELECT a INTO STRICT offer_row FROM jsonb_array_elements(z->'available') a WHERE a->>'option'='buy';
      z:=cairn.chat_offer(cid,8,offer_row->>'option_id',offer_row->'data',gen_random_uuid());
      IF (z @> '{"state":"offered","terms":{"gold":10,"meals":3},"changes":{"minutes":480}}') IS NOT TRUE
        OR coalesce(jsonb_array_length(z->'warnings_de'),0)=0 OR cairn.turn(cid) IS DISTINCT FROM s
        OR (SELECT count(*) FROM cairn.weather_days WHERE campaign_id=cid)<>1 THEN
        RAISE EXCEPTION 'night cost missing or weather rolled during discovery %',z; END IF;
    ELSIF z->'available' @> '[{"option":"buy"}]'
      OR (z->'unavailable' @> jsonb_build_array(jsonb_build_object('option','buy','code',scenario))) IS NOT TRUE
      OR (scenario='NO_LOCAL_OFFER' AND
          (z->'available' @> '[{"option":"camp","offer":{"room":"room","total_gold":10}}]') IS NOT TRUE) THEN
      RAISE EXCEPTION 'food and lodging mismatch % %',scenario,z;
    END IF;
    RAISE SQLSTATE 'QV252';
   EXCEPTION WHEN SQLSTATE 'QV252' THEN NULL; END;
  END LOOP;

  -- Twelve sellers, two tariffs. A read interruption after page one
  -- must not lose offers, duplicate the first page or open a decision.
  FOR i IN 1..12 LOOP
    merchant:='m'||lpad(i::text,2,'0');
    PERFORM cairn.play(cid,v,'npc_add','Trader',jsonb_build_object(
      'key',merchant,'name',merchant,'location','a','description','Food'));
    PERFORM cairn.play(cid,v+1,'shop_offer','Stock',jsonb_build_object(
      'npc',merchant,'product','supplies','quantity',2)||
      CASE WHEN i=12 THEN '{}'::jsonb ELSE '{"pricing":"guide"}'::jsonb END);
    v:=v+2;
  END LOOP;
  PERFORM cairn.chat_enroll(cid);
  s:=cairn.turn(cid);
  first_page:=cairn.chat_view(cid,'food',0);
  IF (first_page @> '{"complete":false,"cursor":10}') IS NOT TRUE
    OR cairn.chat_view(cid,'food',0)->'available' IS DISTINCT FROM first_page->'available' THEN
    RAISE EXCEPTION 'unstable first food page %',first_page; END IF;
  z:=cairn.chat_view(cid,'food',(first_page->>'cursor')::int);
  all_rows:=(first_page->'available')||(z->'available');
  IF z->>'complete' IS DISTINCT FROM 'true' OR z->>'cursor' IS NOT NULL
    OR NOT EXISTS(SELECT FROM jsonb_array_elements(z->'available') a WHERE a->>'option'='buy')
    OR (SELECT count(DISTINCT a->>'option_id') FROM jsonb_array_elements(all_rows) a WHERE a->>'option'='buy')<>12
    OR (SELECT count(*) FROM jsonb_array_elements(all_rows) a WHERE a->>'option'='buy')<>12
    OR (all_rows @> '[{"option":"buy","offer":{"npc":"m01","pricing":"guide","total_gold":10,"units_per_pack":3}},
                      {"option":"buy","offer":{"npc":"m12","pricing":"legacy","total_gold":2,"units_per_pack":1}}]') IS NOT TRUE
    OR cairn.turn(cid) IS DISTINCT FROM s OR EXISTS(SELECT FROM cairn.chat_decisions WHERE game_id=cid) THEN
    RAISE EXCEPTION 'lost or duplicated offers, mixed tariffs or side effects %',all_rows; END IF;
  SELECT a INTO STRICT offer_row FROM jsonb_array_elements(z->'available') a WHERE a->>'option'='buy' LIMIT 1;
  z:=cairn.chat_offer(cid,v,offer_row->>'option_id',offer_row->'data',gen_random_uuid());
  IF z->>'state' IS DISTINCT FROM 'offered' OR z#>>'{terms,merchant}' IS DISTINCT FROM offer_row#>>'{offer,npc}'
    OR z#>'{terms,gold}' IS DISTINCT FROM offer_row#>'{offer,total_gold}'
    OR z#>'{terms,meals}' IS DISTINCT FROM offer_row#>'{offer,units_per_pack}' THEN
    RAISE EXCEPTION 'wrong merchant or terms on second page %',z; END IF;
  RAISE SQLSTATE 'QV253';
 EXCEPTION WHEN SQLSTATE 'QV253' THEN NULL; END;
END $$;
