DO $$
BEGIN
  IF (SELECT api_version FROM cairn.instant_start)<>17 OR (SELECT api_version FROM cairn.start_context)<>17 THEN
    RAISE EXCEPTION 'expected API 17'; END IF;
END $$;

-- Day boundary, exact retry, old turn after replay, a dropped item
-- and a new hero without access to the prior hero's ability.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; bad jsonb; saved jsonb;
  ward jsonb := '{"key":"ward","target":"Wölfe"}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Clearing','{"name":"Silver","background":10}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data,'["kit_garnamulett"]') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Moss"}');
    FOR bad IN SELECT value FROM jsonb_array_elements('[
      {"key":"ward"},{"key":"ward","target":null},{"key":"ward","target":1},{"key":"ward","target":"  "},
      {"key":"ward","target":"Fox","hours":24},{"key":"ward","target":"Fox","ally":"ida"},
      {"key":"animal_trait","target":"Webbed feet"},{"key":"charity"}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,3,'power','Bad ward',bad);
        RAISE SQLSTATE 'PW170' USING MESSAGE='accepted a forged power';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    saved := cairn.play(cid,3,'power','Keeper',ward);
    IF saved IS DISTINCT FROM cairn.play(cid,3,'power','Keeper',ward)
       OR (saved @> '{"turn":{"powers":{"options":{"ward":{"period":"day","ready":false,"ready_in":16}},
         "last":{"key":"ward","target":"Wölfe","version":4}}}}') IS NOT TRUE THEN RAISE EXCEPTION 'day power replay'; END IF;
    PERFORM cairn.play(cid,4,'wait','Evening','{"hours":12}');
    s := cairn.play(cid,5,'wait','Almost','{"hours":3}')->'turn';
    BEGIN
      PERFORM cairn.play(cid,6,'power','Too soon',ward);
      RAISE SQLSTATE 'PW170' USING MESSAGE='early refresh';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF s IS DISTINCT FROM cairn.turn(cid) OR s#>>'{powers,options,ward,ready_in}' IS DISTINCT FROM '1'
       THEN RAISE EXCEPTION 'wrong last hour'; END IF;
    PERFORM cairn.play(cid,6,'wait','New day','{"hours":1}');
    PERFORM cairn.play(cid,7,'power','Again',ward);
    s := cairn.play(cid,8,'drop','No ward','{"item":"kit_garnamulett","quantity":1}')->'turn';
    IF s#>'{powers,options}' ? 'ward' THEN RAISE EXCEPTION 'lost gear still grants power'; END IF;
    z := cairn.play(cid,9,'retire','Retire','{"name":"Ivy","vigor":1,"finesse":1,"insight":0}');
    IF z#>'{turn,powers,last}' IS DISTINCT FROM 'null'::jsonb
       OR cairn.play(cid,3,'power','Keeper',ward) IS DISTINCT FROM jsonb_build_object('result',saved->'result','turn',z->'turn')
       OR (SELECT count(*) FROM cairn.power_uses WHERE campaign_id=cid)<>1 THEN RAISE EXCEPTION 'power passed to successor'; END IF;
    RAISE SQLSTATE 'PW171' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PW171' THEN NULL;
  END;
END $$;

-- Daily gifts, one-use summons, recorded speech, mask and recurring glass.
DO $$
DECLARE
  cid uuid; t record; z jsonb; plan jsonb; req jsonb; s jsonb;
BEGIN
  BEGIN
    FOR t IN SELECT * FROM (VALUES
      (1,2,1,'ghost_sense',NULL::text,1,NULL::text),
      (1,1,4,'echo','Go north',0,NULL),
      (3,1,6,'animal_trait','Hearing',1,'day'),
      (4,1,1,'ask_dead','Who was there?',1,NULL),
      (7,1,3,'sap',NULL,0,'day'),
      (11,6,1,'true_name','Rescue',0,'once'),
      (12,1,5,'charity',NULL,-1,'day'),
      (13,1,5,'mask_off',NULL,1,NULL),
      (13,1,6,'break_glass',NULL,0,'24h'),
      (20,1,4,'whisper','Beware',0,NULL)
    ) AS sample(bg,a,b,ability,arg,cost,period) LOOP
      cid := gen_random_uuid();
      PERFORM cairn.play(cid,-1,'begin','Clearing',jsonb_build_object('name','Gift','background',t.bg));
      plan := cairn.origin_plan(t.bg,t.a,t.b,true);
      UPDATE cairn.character_origins SET data=cairn.prepare_kit((data-'market')||jsonb_build_object(
        'stories',plan->'stories','questions','[]'::jsonb,'answers','[]'::jsonb),plan->'codes')
        WHERE campaign_id=cid;
      PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Moss"}');
      IF t.cost<0 THEN UPDATE cairn.fighters SET pack_fatigue=1 WHERE campaign_id=cid; END IF;
      req := jsonb_strip_nulls(jsonb_build_object('key',t.ability,'target',t.arg));
      z := cairn.play(cid,3,'power','Gift',req);
      s := z->'turn';
      IF z IS DISTINCT FROM cairn.play(cid,3,'power','Gift',req)
         OR s#>>'{powers,last,key}' IS DISTINCT FROM t.ability
         OR s#>>ARRAY['powers','options',t.ability,'period'] IS DISTINCT FROM t.period
         OR (s#>>'{pack,fatigue}')::int IS DISTINCT FROM greatest(0,t.cost) THEN
        RAISE EXCEPTION 'wrong gift % %',t.ability,s->'powers'; END IF;
      IF t.ability IN ('whisper','echo') THEN
        z := cairn.play(cid,4,'power','Listen',req-'target');
        IF z#>>'{result,detail,heard}' IS DISTINCT FROM t.arg OR z IS DISTINCT FROM cairn.play(cid,4,'power','Listen',req-'target')
          OR (z#>>ARRAY['turn','powers','options',t.ability,'recorded'])::boolean IS DISTINCT FROM (t.ability='echo') THEN
          RAISE EXCEPTION 'lost message or refilled vial'; END IF;
      ELSIF t.period IS NOT NULL THEN
        IF t.period='24h' AND s#>>'{powers,options,break_glass,ready_in}' IS DISTINCT FROM '24' THEN
          RAISE EXCEPTION 'glass regenerated before 24 hours'; END IF;
        BEGIN
          PERFORM cairn.play(cid,4,'power','Again',req);
          RAISE SQLSTATE 'PW172' USING MESSAGE='reused restricted ability';
        EXCEPTION WHEN raise_exception THEN NULL; END;
      END IF;
    END LOOP;
    RAISE SQLSTATE 'PW173' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PW173' THEN NULL;
  END;
END $$;

-- Heal one point, all losses or a die roll capped at the maximum.
-- Missing targets, wrong causes or no injury must leave the item intact.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; bad jsonb; v int := 3;
  t record; req jsonb; attr text; before_val int; after_val int;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Health","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
    FOR t IN SELECT * FROM (VALUES
       ('kit_aqua_vita',6),('kit_wundwachs',-1),('kit_herzwurzsalbe',4),('kit_heilsalbe',4),
       ('kit_wurzelblute',6),('kit_heiltrank',-1),('kit_heilsalbe_fur_w_str',4),
       ('kit_krauterbeutel_fur_str',1),('kit_blutegel',1)) AS sample(code,num) LOOP
      attr := CASE WHEN t.code='kit_wurzelblute' THEN 'wil' ELSE 'str' END;
      UPDATE cairn.fighters SET unit=jsonb_set(unit,ARRAY[attr],unit->('max_'||attr)) WHERE campaign_id=cid;
      s := cairn.play(cid,v,'take','Medicine',jsonb_build_object('item',t.code,'quantity',1))->'turn';
      v := v+1;
      req := jsonb_build_object('key',t.code);
      IF t.code='kit_wundwachs' THEN req := req||'{"target":"fire"}'::jsonb; END IF;
      FOREACH bad IN ARRAY ARRAY[req,req||'{"ally":"ghost"}'::jsonb,req||'{"target":"cold"}'::jsonb] LOOP
        BEGIN
          PERFORM cairn.play(cid,v,'power','Invalid',bad);
          RAISE SQLSTATE 'PW174' USING MESSAGE='accepted invalid healing';
        EXCEPTION WHEN raise_exception THEN NULL; END;
      END LOOP;
      IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid medicine altered state'; END IF;
      UPDATE cairn.fighters SET unit=jsonb_set(unit,ARRAY[attr],to_jsonb((unit->>('max_'||attr))::int-1))
        WHERE campaign_id=cid RETURNING (unit->>attr)::int INTO before_val;
      z := cairn.play(cid,v,'power','Heal',req);
      after_val := (z#>>ARRAY['turn','fighter',attr])::int;
      IF z IS DISTINCT FROM cairn.play(cid,v,'power','Heal',req) OR after_val IS DISTINCT FROM before_val+1
        OR z#>>'{result,detail,healed}' IS DISTINCT FROM '1'
        OR (t.num>1 AND ((z#>>'{result,detail,roll}')::int BETWEEN 1 AND t.num) IS NOT TRUE)
        OR (z#>>'{result,detail,remaining}')::int IS DISTINCT FROM (s#>>ARRAY['powers','options',t.code,'uses'])::int-1
        THEN RAISE EXCEPTION 'invalid healing or double use %',t.code; END IF;
      v := v+1;
    END LOOP;
    UPDATE cairn.allies SET unit=unit||'{"str":1}'::jsonb WHERE campaign_id=cid AND key='ida';
    z := cairn.play(cid,v,'power','Ally','{"key":"kit_blutegel","ally":"ida"}');
    IF z#>>'{turn,party,ida,unit,str}' IS DISTINCT FROM '2'
       OR z#>>'{turn,powers,options,kit_blutegel,uses}' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'wrong patient'; END IF;
    RAISE SQLSTATE 'PW175' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PW175' THEN NULL;
  END;
END $$;

-- A new dose must neither replay a random outcome nor extend a previous
-- request's timer. Clocks survive the last physical use.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; bad record;
  dose jsonb := '{"key":"kit_milchblume"}';
  transfer jsonb := '{"key":"ida","item":"kit_milchblume","quantity":1}';
  direct uuid := gen_random_uuid(); prior jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Milkflower","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
    PERFORM cairn.play(cid,3,'take','Flowers','{"item":"kit_milchblume","quantity":2}');
    prior := cairn.power_action(cid,4,direct,'power','Chew',dose);
    IF prior IS DISTINCT FROM cairn.power_action(cid,4,direct,'power','Chew',dose)
       OR prior#>>'{detail,remaining}' IS DISTINCT FROM '5'
       OR NOT cairn.power_active(cid,'kit_milchblume') THEN RAISE EXCEPTION 'changed effects or uses'; END IF;
    BEGIN
      PERFORM cairn.power_action(cid,4,direct,'power','Changed',dose);
      RAISE SQLSTATE 'PW176' USING MESSAGE='changed payload under same UUID';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM<>'command ID reused with different payload' THEN RAISE; END IF;
    END;
    BEGIN
      PERFORM cairn.power_action(cid,4,gen_random_uuid(),'power','Stale',dose);
      RAISE SQLSTATE 'PW176' USING MESSAGE='stale version';
    EXCEPTION WHEN serialization_failure THEN NULL; END;
    s := cairn.play(cid,5,'stow','Full spare',transfer)->'turn';
    IF s#>>'{powers,options,kit_milchblume,uses}' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'incorrect remaining uses'; END IF;
    BEGIN
      PERFORM cairn.play(cid,6,'stow','Partial',transfer);
      RAISE SQLSTATE 'PW176' USING MESSAGE='handed over partial item as new';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'rejected transfer changed charges'; END IF;
    s := cairn.play(cid,6,'wait','One hour','{"hours":1}')->'turn';
    IF s#>'{powers,active}' IS DISTINCT FROM '{}'::jsonb OR cairn.power_active(cid,'kit_milchblume') THEN
      RAISE EXCEPTION 'timer did not expire'; END IF;
    PERFORM cairn.play(cid,7,'power','Again',dose);
    z := cairn.play(cid,8,'power','Last',dose);
    IF z IS DISTINCT FROM cairn.play(cid,8,'power','Last',dose)
      OR z#>'{turn,powers,options}' ? 'kit_milchblume' OR NOT cairn.power_active(cid,'kit_milchblume')
      OR EXISTS(SELECT FROM cairn.power_charges WHERE campaign_id=cid)
      THEN RAISE EXCEPTION 'empty item retained or active effect removed'; END IF;
    s := cairn.play(cid,9,'retrieve','Full spare',transfer)->'turn';
    IF s#>>'{powers,options,kit_milchblume,uses}' IS DISTINCT FROM '3' THEN RAISE EXCEPTION 'wrong spare stock'; END IF;
    PERFORM cairn.play(cid,10,'power','Open',dose);
    PERFORM cairn.play(cid,11,'drop','Discard',transfer-'key');
    IF EXISTS(SELECT FROM cairn.power_charges WHERE campaign_id=cid) THEN RAISE EXCEPTION 'stale partial'; END IF;
    RAISE SQLSTATE 'PW177' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PW177' THEN NULL;
  END;
END $$;

-- A two-slot Fatigue cost can require two explicit releases. No action
-- can bypass a pending release and depleted doses free space first.
DO $$
DECLARE cid uuid := gen_random_uuid(); z jsonb; s jsonb;
  sprint jsonb := '{"key":"kit_sturmsamenextrakt"}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Wind","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Gale','{"item":"kit_sturmsamenextrakt","quantity":1}');
    PERFORM cairn.play(cid,3,'take','Load','{"item":"coil_rope","quantity":9}');
    z := cairn.play(cid,4,'power','Sprint',sprint);
    IF z IS DISTINCT FROM cairn.play(cid,4,'power','Sprint',sprint)
       OR (z @> '{"turn":{"pack":{"pending_count":2},"powers":{"options":{"kit_sturmsamenextrakt":{"uses":2}}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'sprint did not request two slots'; END IF;
    BEGIN
      PERFORM cairn.play(cid,5,'power','Sprint again',sprint);
      RAISE SQLSTATE 'PW178' USING MESSAGE='bypassed release';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    PERFORM cairn.play(cid,5,'release','Drop one','{"item":"coil_rope"}');
    s := cairn.play(cid,6,'release','Drop two','{"item":"coil_rope"}')->'turn';
    IF (s @> '{"pack":{"pending":false,"fatigue":2,"used":10}}') IS NOT TRUE THEN RAISE EXCEPTION 'failed to pay Fatigue'; END IF;
    RAISE SQLSTATE 'PW179' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PW179' THEN NULL;
  END;
END $$;

-- Oil for prostheses and a lantern comes from one common stock.
DO $$
DECLARE cid uuid := gen_random_uuid(); z jsonb; s jsonb; i int;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Clearing','{"name":"Brass","background":2}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||jsonb_build_object(
      'stories',cairn.origin_plan(2,2,4,true)->'stories','questions','[]'::jsonb),'["kit_olkanne","storm_lamp"]')
      WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Patch"}');
    z := cairn.play(cid,3,'power','Oil foot','{"key":"oil"}');
    IF z IS DISTINCT FROM cairn.play(cid,3,'power','Oil foot','{"key":"oil"}')
       OR z#>>'{turn,powers,options,oil,uses}' IS DISTINCT FROM '5' THEN RAISE EXCEPTION 'double oil cost'; END IF;
    PERFORM cairn.play(cid,4,'enter','Gate','{"room":"Gate"}');
    s := cairn.play(cid,5,'light','Light','{"source":"lamp"}')->'turn';
    IF s#>>'{powers,options,oil,uses}' IS DISTINCT FROM '4' THEN RAISE EXCEPTION 'separate lamp balance'; END IF;
    FOR i IN 6..9 LOOP
      s := cairn.play(cid,i,'power','Oil','{"key":"oil"}')->'turn';
    END LOOP;
    IF s#>'{powers,options}' ? 'oil' OR (SELECT oil_spent FROM cairn.dungeons WHERE campaign_id=cid)<>0
      OR EXISTS(SELECT FROM cairn.inventory WHERE campaign_id=cid AND item_code='kit_olkanne') THEN
      RAISE EXCEPTION 'empty oil can retained'; END IF;
    RAISE SQLSTATE 'PW17A' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PW17A' THEN NULL;
  END;
END $$;

-- Every listed finite-use non-oil item, plus the single healing
-- potion and bandages, shares the actual inventory stack. A spent
-- candle helmet stays in the inventory as unlit armor.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); sample record; left_now int; lines int := 0;
  n int; kept boolean; before_count int;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Stock","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    FOR sample IN
      SELECT o.code,coalesce(o.uses,1) AS uses FROM cairn.origin_items o
        WHERE (o.uses IS NOT NULL OR o.code='kit_heiltrank') AND o.code<>'kit_olkanne'
      UNION ALL SELECT 'bandages',3
    LOOP
      INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES(cid,sample.code,1);
      SELECT remaining INTO STRICT before_count FROM cairn.power_choices(cid) WHERE key=sample.code;
      IF before_count IS DISTINCT FROM sample.uses THEN RAISE EXCEPTION 'wrong issue count %',sample.code; END IF;
      FOR n IN 1..sample.uses LOOP
        left_now := cairn.spend_power_item(cid,1,sample.code);
        IF left_now IS DISTINCT FROM sample.uses-n THEN RAISE EXCEPTION 'wrong uses for %',sample.code; END IF;
      END LOOP;
      kept := EXISTS(SELECT FROM cairn.inventory WHERE campaign_id=cid AND item_code=sample.code);
      IF kept IS DISTINCT FROM (sample.code='kit_kerzenhelm_mit_schwachem_licht') THEN
        RAISE EXCEPTION 'wrong empty package %',sample.code; END IF;
      BEGIN
        PERFORM cairn.spend_power_item(cid,1,sample.code);
        RAISE SQLSTATE 'PW17B' USING MESSAGE='reused empty package';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      lines := lines+1;
    END LOOP;
    IF lines<>(CASE WHEN (SELECT api_version FROM cairn.instant_start)>=20 THEN 71 ELSE 70 END) THEN RAISE EXCEPTION 'incomplete use catalog'; END IF;
    RAISE SQLSTATE 'PW17C' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PW17C' THEN NULL;
  END;
END $$;

-- These cues follow confirmed stories only. No draft, free text,
-- secret omen, earlier generation or other campaign can leak through.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z record; notes jsonb; first_notes jsonb := '{}';
  last_notes jsonb := '{}'; first_key text; last_key text; n int := 0;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Cues","background":11}');
    IF cairn.passive_snapshot(cid) IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'a draft already grants abilities'; END IF;
    PERFORM cairn.play(cid,2,'finish','Arrive','{"hero":"Mara"}');
    IF jsonb_array_length(cairn.passive_snapshot(cid)) IS DISTINCT FROM 2 THEN
      RAISE EXCEPTION 'missing story cues on finish'; END IF;
    FOR z IN SELECT b.id AS bg,x.face AS a,y.face AS b
        FROM cairn.backgrounds b CROSS JOIN generate_series(1,6) x(face)
        CROSS JOIN generate_series(1,6) y(face) ORDER BY 1,2,3 LOOP
      UPDATE cairn.character_origins SET data=data||jsonb_build_object(
        'id',z.bg,'secret_omen','PRIVATE','stories',jsonb_build_array(
          jsonb_build_object('face',z.a,'text','PRIVATE'),jsonb_build_object('face',z.b,'text','PRIVATE')))
        WHERE campaign_id=cid;
      notes := cairn.passive_snapshot(cid);
      first_key := z.bg||'_'||z.a;
      last_key := z.bg||'_'||z.b;
      IF jsonb_array_length(notes) IS DISTINCT FROM 2
         OR notes::text LIKE '%PRIVATE%'
         OR EXISTS(SELECT FROM jsonb_array_elements(notes) v WHERE jsonb_typeof(v)<>'string'
           OR length(v#>>'{}') NOT BETWEEN 10 AND 150)
         OR (first_notes ? first_key AND first_notes->first_key IS DISTINCT FROM notes->0)
         OR (last_notes ? last_key AND last_notes->last_key IS DISTINCT FROM notes->1) THEN
        RAISE EXCEPTION 'invalid or inconsistent cues % % %',z.bg,z.a,z.b; END IF;
      first_notes := first_notes||jsonb_build_object(first_key,notes->0);
      last_notes := last_notes||jsonb_build_object(last_key,notes->1);
      n := n+1;
    END LOOP;
    IF n<>720 OR first_notes->>'1_3' NOT LIKE '%Lügen%'
       OR last_notes->>'12_6' NOT LIKE '%Tapferkeit%'
       OR last_notes->>'17_5' NOT LIKE '%Lindenschimmel%'
       OR last_notes->>'20_6' NOT LIKE '%Echoblatt%'
       OR cairn.passive_snapshot(gen_random_uuid()) IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'missing combinations or wrong reminder'; END IF;
    PERFORM cairn.play(cid,3,'retire','Pass on','{"name":"Orin","vigor":1,"finesse":1,"insight":0}');
    IF cairn.passive_snapshot(cid) IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'old cues reached a successor'; END IF;
    RAISE SQLSTATE 'PS171' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PS171' THEN NULL;
  END;
END $$;

-- Timed benefits apply to the current hero only. No fictional dice.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; act jsonb := '{"attribute":"wil"}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Silver","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Stimulant','{"item":"kit_quecksilber","quantity":1}');
    PERFORM cairn.play(cid,3,'take','Herb','{"item":"kit_milchblume","quantity":1}');
    PERFORM cairn.play(cid,4,'power','Chew','{"key":"kit_milchblume"}');
    z := cairn.play(cid,5,'panic','Fear','{"cause":"darkness","alone":false}');
    IF z#>>'{result,panic,automatic}' IS DISTINCT FROM 'kit_milchblume' THEN RAISE EXCEPTION 'missing immunity'; END IF;
    PERFORM cairn.play(cid,6,'power','Drink','{"key":"kit_quecksilber"}');
    z := cairn.play(cid,7,'save','Resist',act);
    IF z IS DISTINCT FROM cairn.play(cid,7,'save','Resist',act)
       OR (z @> '{"result":{"automatic":"kit_quecksilber","outcome":"success","dice":[]}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'expected automatic WIL %',z->'result'; END IF;
    PERFORM cairn.play(cid,8,'enter','Gate','{"room":"Gate"}');
    z := cairn.play(cid,9,'delve','Resist','{"action":"act","save":"wil"}');
    IF z#>>'{result,detail,save,automatic}' IS DISTINCT FROM 'kit_quecksilber' THEN RAISE EXCEPTION 'missing dungeon WIL'; END IF;
    PERFORM cairn.play(cid,10,'leave','Back');
    BEGIN
      z := cairn.play(cid,11,'fight','Surprise','{"name":"Scout","hp":12,"str":8,"wil":9,"die":4,"armor":0}');
      IF z#>>'{result,initiative,automatic}' IS DISTINCT FROM 'kit_quecksilber' OR z->'result' ? 'counter' THEN
        RAISE EXCEPTION 'wrong initiative'; END IF;
      RAISE SQLSTATE 'PB171' USING MESSAGE='undo fight';
    EXCEPTION WHEN SQLSTATE 'PB171' THEN NULL; END;
    PERFORM cairn.play(cid,11,'wait','One hour','{"hours":1}');
    z := cairn.play(cid,12,'save','Resist again',act);
    IF z->'result' ? 'automatic' OR jsonb_array_length(z#>'{result,dice}')<>1 OR z#>'{turn,powers,active}'<>'{}' THEN
      RAISE EXCEPTION 'expired dose still active'; END IF;
    RAISE SQLSTATE 'PB172' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PB172' THEN NULL; END;
END $$;

DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; sample record;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Camp","background":11}');
    PERFORM cairn.play(cid,2,'finish','Set out','{"hero":"Eva"}');
    PERFORM cairn.play(cid,3,'location_add','Brook','{"key":"a","name":"Brook","description":"Cold water"}');
    PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
    UPDATE cairn.campaigns SET supplies=0 WHERE id=cid;
    FOR sample IN SELECT * FROM (VALUES (4,2),(10,4)) t(bg,face) LOOP
      BEGIN
        UPDATE cairn.character_origins SET data=jsonb_set(jsonb_set(data,'{id}',to_jsonb(sample.bg)),
          '{stories,0,face}',to_jsonb(sample.face)) WHERE campaign_id=cid;
        z := cairn.play(cid,5,'camp','Rest','{"safe_rest":true}');
        IF (z @> '{"result":{"detail":{"supplies_used":0}},"turn":{"needs_meal":false,"supplies":0}}') IS NOT TRUE THEN
          RAISE EXCEPTION 'safe camp needs no food'; END IF;
        PERFORM cairn.play(cid,6,'wilderness','River','{"season":"spring"}');
        z := cairn.play(cid,7,'watch','Sleep','{"action":"camp","sleep":true}');
        IF z#>>'{result,detail,supplies_used}' IS DISTINCT FROM '0' OR z#>'{turn,pack,needs}' ? 'food' THEN
          RAISE EXCEPTION 'false hunger in wilderness'; END IF;
        RAISE SQLSTATE 'PB173' USING MESSAGE='undo origin';
      EXCEPTION WHEN SQLSTATE 'PB173' THEN NULL; END;
    END LOOP;
    RAISE SQLSTATE 'PB174' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PB174' THEN NULL; END;
END $$;

DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; path jsonb := '{"to":"b","path":"road","terrain":"perilous","distance":"medium","ride":"horse"}';
  run jsonb := '{"to":"Stable","ride":"horse"}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Rider","background":17}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data,'["kit_sprengkugel"]') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Set out','{"hero":"Eva"}');
    UPDATE cairn.allies SET profile=profile||'{"variant":2}' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,3,'location_add','A','{"key":"a","name":"Farm","description":"Mill"}');
    PERFORM cairn.play(cid,4,'location_add','B','{"key":"b","name":"Ford","description":"Water"}');
    PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,6,'link_add','Road','{"from":"a","to":"b"}');
    PERFORM cairn.play(cid,7,'wilderness','Road','{"season":"spring"}');
    z := cairn.play(cid,8,'route','Ride',path);
    IF (z#>'{turn,wild,course}' @> '{"terrain_rank":1,"remaining":3,"riding_bonus":1}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong riding benefit %',z#>'{turn,wild,course}'; END IF;
    PERFORM cairn.play(cid,9,'end_wild','Stay here');
    UPDATE cairn.fighters SET unit=unit||'{"hp":30,"max_hp":30}' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,10,'equip','Draw','{"weapon":"kit_sprengkugel"}');
    PERFORM cairn.play(cid,11,'fight','Scout','{"name":"Scout","hp":50,"str":8,"wil":9,"die":4,"armor":0}');
    z := cairn.play(cid,12,'attack','Throw');
    IF z IS DISTINCT FROM cairn.play(cid,12,'attack','Throw') OR z#>>'{result,spent,weapon,remaining}' IS DISTINCT FROM '0'
       OR z#>'{turn,fighter,gear}' ? 'weapon' OR z#>'{turn,powers,options}' ? 'kit_sprengkugel' THEN
      RAISE EXCEPTION 'spent weapon still usable'; END IF;
    BEGIN
      PERFORM cairn.play(cid,13,'escape','Flee',run);
      RAISE SQLSTATE 'PB175' USING MESSAGE='wrong horse bypassed save';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    UPDATE cairn.allies SET profile=profile||'{"variant":5}' WHERE campaign_id=cid;
    z := cairn.play(cid,13,'escape','Flee',run);
    IF z#>>'{result,retreat,automatic}' IS DISTINCT FROM 'horse' OR z->'result' ? 'counter'
       OR z#>'{turn,foe}' IS DISTINCT FROM 'null'::jsonb THEN RAISE EXCEPTION 'bad mounted escape'; END IF;
    RAISE SQLSTATE 'PB176' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PB176' THEN NULL; END;
END $$;
