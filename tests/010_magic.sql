-- A spell needs both hands and audible reading. Stowing retains worn armor.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  read_book jsonb := '{"key":"rune","aloud":true}';
  read_scroll jsonb := '{"key":"eye","aloud":true}';
  reply jsonb;
  snapshot jsonb;
  spent jsonb;
  bad record;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Library","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Blade','{"item":"sword","quantity":1}');
    PERFORM cairn.play(cid,3,'take','Shield','{"item":"shield","quantity":1}');
    PERFORM cairn.play(cid,4,'take','Helmet','{"item":"helmet","quantity":1}');
    PERFORM cairn.play(cid,5,'equip','Guard','{"weapon":"sword","shield":"shield","helmet":"helmet"}');
    PERFORM cairn.play(cid,6,'magic_find','Book','{"key":"rune","code":"thicket"}');
    reply := cairn.play(cid,7,'magic_find','Scroll','{"key":"eye","code":"arcane_eye"}');
    snapshot := reply->'turn';
    IF (snapshot @> '{"pack":{"used":4,"fatigue":0},"magic":[
          {"key":"rune","code":"thicket","form":"book","slots":1},
          {"key":"eye","code":"arcane_eye","form":"scroll","slots":0}]}') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,7,'magic_find','Scroll','{"key":"eye","code":"arcane_eye"}')
       THEN RAISE EXCEPTION 'magic find, load or retry'; END IF;
    FOR bad IN SELECT * FROM (VALUES
      ('magic_find','{"key":"rune","code":"breeze_knot"}'::jsonb),
      ('cast',read_book),('cast',read_scroll),('cast','{"key":"rune","stow":true}'),
      ('cast','{"key":"eye","aloud":false,"stow":true}')
    ) AS attempts(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,8,bad.kind,'Blocked',bad.data);
        RAISE SQLSTATE 'PZ101' USING MESSAGE='accepted invalid magic command '||bad.data::text;
      EXCEPTION WHEN raise_exception OR unique_violation THEN NULL;
      END;
    END LOOP;
    IF snapshot IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'failed cast changed state'; END IF;
    reply := cairn.play(cid,8,'cast','Thicket',read_book || '{"stow":true}'::jsonb);
    IF (reply->'turn' @> '{"pack":{"used":5,"fatigue":1},"fighter":{"armor":1,"die":4}}') IS NOT TRUE
       OR reply#>'{turn,fighter,gear}' IS DISTINCT FROM '{"helmet":"helmet"}'::jsonb
       OR reply IS DISTINCT FROM cairn.play(cid,8,'cast','Thicket',read_book || '{"stow":true}'::jsonb)
       THEN RAISE EXCEPTION 'stow, armor or book fatigue'; END IF;
    spent := cairn.play(cid,9,'cast','Look',read_scroll);
    IF (spent->'turn' @> '{"pack":{"used":5,"fatigue":1},"magic":[{"key":"rune"}]}') IS NOT TRUE
       OR jsonb_array_length(spent#>'{turn,magic}')<>1
       OR spent IS DISTINCT FROM cairn.play(cid,9,'cast','Look',read_scroll)
       THEN RAISE EXCEPTION 'scroll consumption, cost or replay'; END IF;
    BEGIN
      PERFORM cairn.play(cid,10,'cast','Look again',read_scroll);
      RAISE SQLSTATE 'PZ101' USING MESSAGE='spent scroll cast twice';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    reply := cairn.play(cid,10,'cast','Thicket again',read_book);
    IF (reply#>'{turn,pack}' @> '{"used":6,"fatigue":2}') IS NOT TRUE
       OR cairn.play(cid,9,'cast','Look',read_scroll) IS DISTINCT FROM
          jsonb_build_object('result',spent->'result','turn',reply->'turn')
       THEN RAISE EXCEPTION 'book reuse or historical replay'; END IF;
    RAISE SQLSTATE 'PZ102' USING MESSAGE='roll back books and scrolls';
  EXCEPTION WHEN SQLSTATE 'PZ102' THEN NULL;
  END;
END $$;

-- Each relic has its own charges. No recharge without a fulfilled condition.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  knot jsonb := '{"key":"knot"}';
  charge jsonb := '{"key":"knot","fulfilled":true}';
  reply jsonb;
  snapshot jsonb;
  bad record;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Wind","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'magic_find','Knot','{"key":"knot","code":"breeze_knot"}');
    PERFORM cairn.play(cid,3,'magic_find','Spare','{"key":"spare","code":"breeze_knot"}');
    BEGIN
      PERFORM cairn.play(cid,4,'recharge','Already full',charge);
      RAISE SQLSTATE 'PZ103' USING MESSAGE='recharged full relic';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    FOR v IN 4..6 LOOP
      reply := cairn.play(cid,v,'cast','Breeze',knot);
      IF (reply->'turn' @> '{"pack":{"used":2,"fatigue":0},"magic":[{"key":"spare","charges":3}]}') IS NOT TRUE
         OR (reply->'turn'->'magic' @> jsonb_build_array(knot || jsonb_build_object('form','relic','charges',6-v))) IS NOT TRUE
         OR reply IS DISTINCT FROM cairn.play(cid,v,'cast','Breeze',knot)
         THEN RAISE EXCEPTION 'relic charge or retry at %',v; END IF;
    END LOOP;
    snapshot := cairn.turn(cid);
    FOR bad IN SELECT * FROM (VALUES
      ('cast',knot),('recharge','{}'::jsonb),('recharge',knot),('recharge','{"key":"knot","fulfilled":false}')
    ) AS attempts(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,7,bad.kind,'Blocked',bad.data);
        RAISE SQLSTATE 'PZ103' USING MESSAGE='accepted depleted relic or invalid recharge';
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    IF snapshot IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'rejected command changed relic'; END IF;
    reply := cairn.play(cid,7,'recharge','On a mast in a storm',charge);
    IF (reply#>'{turn,magic}' @> '[{"key":"knot","charges":3}]') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,7,'recharge','On a mast in a storm',charge)
       THEN RAISE EXCEPTION 'recharge or retry'; END IF;
    PERFORM cairn.play(cid,8,'retire','New hero','{"name":"B","vigor":1,"finesse":1,"insight":0}');
    PERFORM cairn.play(cid,9,'roll','Roll');
    reply := cairn.play(cid,10,'ready','Begin');
    IF reply#>'{turn,magic}' IS DISTINCT FROM '[]'::jsonb OR reply#>>'{turn,pack,used}' IS DISTINCT FROM '0'
       THEN RAISE EXCEPTION 'prior hero magic leaked'; END IF;
    BEGIN
      PERFORM cairn.play(cid,11,'cast','Old knot',knot);
      RAISE SQLSTATE 'PZ103' USING MESSAGE='successor used prior relic';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    RAISE SQLSTATE 'PZ104' USING MESSAGE='roll back relics';
  EXCEPTION WHEN SQLSTATE 'PZ104' THEN NULL;
  END;
END $$;

-- Catalog and custom objects, first placement, loss and retrieval, load
-- projections for other APIs, and generations without prior magic.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  reply jsonb;
  snapshot jsonb;
  key_data jsonb := '{"key":"glass"}';
  bad jsonb;
  n int := 0;
  preset record;
BEGIN
  BEGIN
    IF (SELECT api_version FROM cairn.instant_start)<>10 OR (SELECT api_version FROM cairn.start_context)<>10
       OR position('magic_find' IN cairn.play_help('magie'))=0
       OR position('magic_pickup' IN cairn.play_help('fund'))=0 THEN RAISE EXCEPTION 'missing help'; END IF;
    FOR preset IN SELECT * FROM cairn.magic_catalog LOOP
      n := n+1;
      IF (cairn.magic_definition(jsonb_build_object('key','x','code',preset.code))).name
          IS DISTINCT FROM preset.name THEN RAISE EXCEPTION 'incorrect catalog entry'; END IF;
    END LOOP;
    IF n<>16 THEN RAISE EXCEPTION 'incomplete catalog'; END IF;
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Cache","hero":"Mara"}');
    BEGIN
      PERFORM cairn.play(cid,1,'magic_find','Before ready','{"key":"r","code":"cat_ring"}');
      RAISE SQLSTATE 'PM101' USING MESSAGE='accepted magic without a fighter';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.play(cid,1,'ready','Begin');
    FOREACH bad IN ARRAY ARRAY[
       '{"key":"a","code":"unknown"}'::jsonb,'{"key":"a","code":"thicket","slots":0}',
       '{"key":"a","form":"scroll","name":"X","effect":"Y","charges":1}',
       '{"key":"a","form":"relic","name":"X","effect":"Y","slots":3}',
       '{"key":"a","form":"relic","name":"X","effect":"Y","charges":"2"}',
       '{"key":"a","form":"relic","name":"X","effect":"Y","recharge":"Test"}',
       '{"key":"a","form":"book","name":" ","effect":"Y"}','{"key":"@","code":"cat_ring"}'
    ] LOOP
      BEGIN
        PERFORM cairn.play(cid,2,'magic_find','Bad',bad);
        RAISE SQLSTATE 'PM101' USING MESSAGE='accepted malformed object '||bad::text;
      EXCEPTION WHEN raise_exception OR check_violation OR invalid_parameter_value THEN NULL;
      END;
    END LOOP;
    PERFORM cairn.play(cid,2,'magic_find','Huge lens',
        '{"key":"glass","form":"relic","name":"Lens","effect":"See ghosts","slots":2,"charges":2,"recharge":"Moonlight"}');
    PERFORM cairn.play(cid,3,'cast','Look',key_data);
    PERFORM cairn.play(cid,4,'magic_drop','Leave',key_data);
    PERFORM cairn.play(cid,5,'location_add','Port','{"key":"a","name":"Quay","description":"Docks"}');
    PERFORM cairn.play(cid,6,'location_add','Trail','{"key":"b","name":"Trail","description":"Trees"}');
    PERFORM cairn.play(cid,7,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,8,'link_add','Road','{"from":"a","to":"b","hours":2}');
    PERFORM cairn.play(cid,9,'travel','Walk','{"to":"b"}');
    BEGIN
      PERFORM cairn.play(cid,10,'magic_pickup','Wrong place',key_data);
      RAISE SQLSTATE 'PM101' USING MESSAGE='remote retrieval';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.play(cid,10,'travel','Return','{"to":"a"}');
    PERFORM cairn.play(cid,11,'take','Ropes','{"item":"coil_rope","quantity":9}');
    BEGIN
      PERFORM cairn.play(cid,12,'magic_pickup','No space',key_data);
      RAISE SQLSTATE 'PM101' USING MESSAGE='overflow on retrieval';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.play(cid,12,'drop','Free space','{"item":"coil_rope","quantity":1}');
    reply := cairn.play(cid,13,'magic_pickup','Retrieve',key_data);
    IF (reply->'turn' @> '{"pack":{"used":10,"magic_slots":2},"fighter":{"hp":0},"magic":[{"charges":1}]}') IS NOT TRUE THEN
      RAISE EXCEPTION 'recharged or lost object on retrieval'; END IF;
    PERFORM cairn.play(cid,14,'loot_register','Cache','{"key":"reward","coins":0,"supplies":0,"quantity":1,"item":"sword"}');
    IF cairn.economy_snapshot(cid)->'claimable' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'loot omitted magic slots'; END IF;
    snapshot := cairn.turn(cid);
    BEGIN
      PERFORM cairn.manage(cid,15,gen_random_uuid(),'take','Too heavy','coil_rope',1);
      RAISE SQLSTATE 'PM101' USING MESSAGE='manage omitted magic';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    BEGIN
      PERFORM cairn.play(cid,15,'magic_find','No space','{"key":"r","code":"thicket"}');
      RAISE SQLSTATE 'PM101' USING MESSAGE='excess magic';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    IF snapshot IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'failed command changed state'; END IF;
    PERFORM cairn.play(cid,15,'magic_find','Scroll','{"key":"r","form":"scroll","name":"Fog","effect":"Haze"}');
    PERFORM cairn.play(cid,16,'cast','Fog','{"key":"r","aloud":true,"enhance":true}');
    PERFORM cairn.play(cid,17,'close','End');
    IF ((SELECT inventory->'magic' FROM cairn.character_history WHERE campaign_id=cid)
        @> '[{"key":"glass","charges":1}]') IS NOT TRUE THEN RAISE EXCEPTION 'archive lost magic'; END IF;
    BEGIN
      PERFORM cairn.play(cid,18,'cast','Closed',key_data);
      RAISE SQLSTATE 'PM101' USING MESSAGE='closed game';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    RAISE SQLSTATE 'PM102' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PM102' THEN NULL;
  END;
END $$;

-- Danger and deprivation require an explicit ruling, and the adverse
-- result is independent of the spell's intended fictional effect.
DO $$
DECLARE
  cid uuid;
  reply jsonb;
  data jsonb := '{"key":"mind","aloud":true}';
  payload jsonb;
  risk text;
  failed boolean;
  snapshot jsonb;
  command uuid;
BEGIN
  BEGIN
    FOREACH risk IN ARRAY ARRAY['fatigue','destroy','injury','story'] LOOP
      cid := gen_random_uuid();
      PERFORM cairn.play(cid,-1,'start','Road','{"name":"Risk","hero":"Mara"}');
      PERFORM cairn.play(cid,1,'ready','Begin');
      PERFORM cairn.play(cid,2,'magic_find','Book','{"key":"mind","code":"read_mind"}');
      reply := cairn.play(cid,3,'cast','Time and safety',data || '{"enhance":true}'::jsonb);
      IF (reply->'result' @> '{"enhanced":true,"fatigue_cost":1}') IS NOT TRUE
         OR reply->'result' ? 'wil_save' THEN RAISE EXCEPTION 'safe casting'; END IF;
      PERFORM cairn.play(cid,4,'deprive','Thirst','{"need":"water"}');
      UPDATE cairn.fighters SET unit=unit || '{"wil":1}'::jsonb WHERE campaign_id=cid;
      snapshot := cairn.turn(cid);
      FOREACH payload IN ARRAY ARRAY[data,data || '{"danger":true,"enhance":true,"risk":"none"}'::jsonb,
          data || '{"risk":"injury"}'::jsonb,data || '{"risk":"fatigue","hurt_die":4}'::jsonb,
          data || '{"risk":"foo"}'::jsonb,data || '{"risk":true}'::jsonb] LOOP
        BEGIN
          PERFORM cairn.play(cid,5,'cast','Invalid',payload);
          RAISE SQLSTATE 'PM103' USING MESSAGE='accepted invalid risk '||payload::text;
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
      END LOOP;
      IF snapshot IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid cast charged'; END IF;
      payload := data || jsonb_build_object('risk',risk);
      IF risk='injury' THEN payload := payload || '{"hurt_die":6}'::jsonb; END IF;
      command := gen_random_uuid();
      reply := cairn.combat_action(cid,5,command,'cast','Attract attention',payload);
      failed := NOT (reply#>>'{wil_save,success}')::boolean;
      IF reply#>>'{wil_save,target}' IS DISTINCT FROM '1'
         OR failed IS DISTINCT FROM ((reply#>>'{wil_save,roll}')::int<>1)
         OR reply IS DISTINCT FROM cairn.combat_action(cid,5,command,'cast','Attract attention',payload)
         OR (reply ? 'backlash') IS DISTINCT FROM failed
         OR (reply ? 'injury') IS DISTINCT FROM (risk='injury' AND failed)
         OR (reply ? 'consequence') IS DISTINCT FROM (risk='story' AND failed)
         OR (cairn.turn(cid)#>>'{pack,fatigue}')::int IS DISTINCT FROM 2+(failed AND risk='fatigue')::int
         OR (jsonb_array_length(cairn.turn(cid)->'magic')=0) IS DISTINCT FROM (risk='destroy' AND failed)
         OR reply->>'effect' IS NULL THEN RAISE EXCEPTION 'incorrect backlash %',reply; END IF;
      BEGIN
        PERFORM cairn.combat_action(cid,5,command,'cast','Changed',payload);
        RAISE SQLSTATE 'PM103' USING MESSAGE='command ID reused';
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
      BEGIN
        PERFORM cairn.play(cid,5,'cast','Stale',payload);
        RAISE SQLSTATE 'PM103' USING MESSAGE='stale cast';
      EXCEPTION WHEN serialization_failure THEN NULL;
      END;
    END LOOP;
    RAISE SQLSTATE 'PM104' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PM104' THEN NULL;
  END;
END $$;

-- Single-opponent turn order. Casting with both hands removes shield armor
-- before retaliation. Readied items can be drawn on a later attack.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  enemy jsonb := '{"name":"Scout","hp":30,"str":14,"wil":9,"armor":1,"die":4}';
  reply jsonb;
  snapshot jsonb;
  round_before int;
  bad record;
  spell jsonb := '{"key":"song","aloud":true,"stow":true,"risk":"none","response":"impaired"}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Duet","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Sword','{"item":"sword","quantity":1}');
    PERFORM cairn.play(cid,3,'take','Shield','{"item":"shield","quantity":1}');
    PERFORM cairn.play(cid,4,'equip','Wield','{"weapon":"sword","shield":"shield"}');
    PERFORM cairn.play(cid,5,'magic_find','Book','{"key":"song","code":"auditory_illusion"}');
    UPDATE cairn.fighters SET unit=unit || '{"hp":20,"max_hp":20}'::jsonb WHERE campaign_id=cid;
    PERFORM cairn.play(cid,6,'fight','Ambush',enemy);
    snapshot := cairn.turn(cid);
    round_before := (snapshot#>>'{foe,round}')::int;
    FOR bad IN SELECT * FROM (VALUES
      ('magic_find','{"key":"x","code":"sun_stick"}'::jsonb),
      ('magic_drop','{"key":"song"}'),('cast',spell-'risk'),
      ('cast',spell || '{"enhance":true}'::jsonb),('cast',spell-'stow')
    ) t(kind,payload) LOOP
      BEGIN
        PERFORM cairn.play(cid,7,bad.kind,'Blocked',bad.payload);
        RAISE SQLSTATE 'PM105' USING MESSAGE='duel bypass';
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    IF snapshot IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'changed combat'; END IF;
    reply := cairn.play(cid,7,'cast','Distract the scout',spell);
    IF (reply#>'{result,counter}' @> '{"armor":0,"mode":"impaired"}') IS NOT TRUE
       OR (reply#>>'{turn,foe,round}')::int IS DISTINCT FROM round_before+1
       OR reply#>>'{turn,pack,fatigue}' IS DISTINCT FROM '1'
       OR reply IS DISTINCT FROM cairn.play(cid,7,'cast','Distract the scout',spell) THEN
      RAISE EXCEPTION 'wrong counter or replay %',reply; END IF;
    BEGIN
      PERFORM cairn.play(cid,8,'attack','Equip armor','{"draw":{"body":"plate"}}');
      RAISE SQLSTATE 'PM105' USING MESSAGE='drew armor';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    reply := cairn.play(cid,8,'attack','Draw sword','{"draw":{"weapon":"sword","shield":"shield"}}');
    IF (reply->'turn' @> '{"fighter":{"die":8,"armor":1}}') IS NOT TRUE
       OR reply#>>'{result,counter,armor}' IS DISTINCT FROM '1'
       OR (reply#>>'{turn,foe,round}')::int IS DISTINCT FROM round_before+2 THEN
      RAISE EXCEPTION 'draw or counter'; END IF;
    UPDATE cairn.fighters SET unit=unit || '{"str":1,"hp":0}'::jsonb WHERE campaign_id=cid;
    reply := cairn.play(cid,9,'cast','Last word',spell);
    IF reply#>>'{turn,status}' IS DISTINCT FROM 'dead' OR cairn.active_encounter(cid) IS NOT NULL
       OR reply#>>'{turn,health}' IS DISTINCT FROM '0'
       OR reply IS DISTINCT FROM cairn.play(cid,9,'cast','Last word',spell) THEN
      RAISE EXCEPTION 'fatal retaliation or retry'; END IF;
    RAISE SQLSTATE 'PM106' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PM106' THEN NULL;
  END;
END $$;

-- Pending Fatigue during a duel. The first release may itself need another
-- choice. No extra enemy response and no automatic equipment loss.
DO $$
DECLARE
  cid uuid;
  answer jsonb;
  scene jsonb;
  payload jsonb := '{"key":"wood","aloud":true,"risk":"fatigue","response":"blocked"}';
  expected int;
  round_before int;
  selected jsonb;
  v int;
  two_slots boolean;
BEGIN
  BEGIN
    FOREACH two_slots IN ARRAY ARRAY[false,true] LOOP
      cid := gen_random_uuid();
      PERFORM cairn.play(cid,-1,'start','Road','{"name":"Thorns","hero":"Mara"}');
      PERFORM cairn.play(cid,1,'ready','Begin');
      PERFORM cairn.play(cid,2,'magic_find','Book','{"key":"wood","code":"thicket"}');
      PERFORM cairn.play(cid,3,'magic_find','Scroll','{"key":"eye","code":"arcane_eye"}');
      PERFORM cairn.play(cid,4,'take','Ropes','{"item":"coil_rope","quantity":7}');
      UPDATE cairn.fighters SET unit=unit || '{"hp":9,"max_hp":9,"wil":1}'::jsonb WHERE campaign_id=cid;
      PERFORM cairn.play(cid,5,'fight','Scout','{"name":"Scout","hp":10,"str":15,"armor":0,"wil":10,"die":4}');
      -- Set a full load without making the initiative roll lethal.
      INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES(cid,'tent',1);
      UPDATE cairn.fighters SET unit=unit || '{"hp":0}'::jsonb WHERE campaign_id=cid;
      round_before := (cairn.turn(cid)#>>'{foe,round}')::int;
      answer := cairn.play(cid,6,'cast','Close the path',payload);
      expected := CASE WHEN answer#>>'{result,wil_save,success}'='true' THEN 1 ELSE 2 END;
      IF (answer#>>'{turn,pack,pending_count}')::int IS DISTINCT FROM expected
         OR (answer#>>'{turn,foe,round}')::int IS DISTINCT FROM round_before+1
         OR answer#>>'{result,counter_prevented}' IS DISTINCT FROM 'true'
         OR answer->'result' ? 'counter' OR answer IS DISTINCT FROM cairn.play(cid,6,'cast','Close the path',payload)
         THEN RAISE EXCEPTION 'double charge or missing pending cost %',answer; END IF;
      scene := cairn.play(cid,7,'scene','A wall of thorns');
      BEGIN
        PERFORM cairn.play(cid,8,'attack','Bypass');
        RAISE SQLSTATE 'PM107' USING MESSAGE='skipped pending loss';
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
      BEGIN
        PERFORM cairn.play(cid,8,'release','Petty','{"magic":"eye"}');
        RAISE SQLSTATE 'PM107' USING MESSAGE='discarded petty magic for space';
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
      IF scene->'turn' IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'state mutated'; END IF;
      selected := CASE WHEN two_slots THEN '{"item":"tent"}'::jsonb ELSE '{"magic":"wood"}'::jsonb END;
      answer := cairn.play(cid,8,'release','Discard',selected);
      IF answer IS DISTINCT FROM cairn.play(cid,8,'release','Discard',selected) THEN RAISE EXCEPTION 'retry'; END IF;
      v := 9;
      IF expected=2 AND NOT two_slots THEN
        IF answer#>>'{turn,pack,pending_count}' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'second choice'; END IF;
        answer := cairn.play(cid,9,'release','One more','{"item":"coil_rope"}');
        v := 10;
      END IF;
      IF (answer#>>'{turn,pack,fatigue}')::int IS DISTINCT FROM expected
         OR answer#>>'{turn,pack,pending}' IS DISTINCT FROM 'false'
         OR (answer#>>'{turn,foe,round}')::int IS DISTINCT FROM round_before+1
         OR (answer#>>'{turn,pack,used}')::int>10 THEN RAISE EXCEPTION 'wrong final cost %',answer; END IF;
      PERFORM cairn.play(cid,v,'attack','Continue');
    END LOOP;
    RAISE SQLSTATE 'PM108' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PM108' THEN NULL;
  END;
END $$;

-- The Death Whistle tests both listeners. A fleeing side ends the duel.
DO $$
DECLARE
  cid uuid;
  ans jsonb;
  caster boolean;
  foe boolean;
  payload jsonb;
BEGIN
  BEGIN
    FOR i IN 1..4 LOOP
      cid := gen_random_uuid();
      PERFORM cairn.play(cid,-1,'start','Road','{"name":"Scream","hero":"Mara"}');
      PERFORM cairn.play(cid,1,'ready','Begin');
      PERFORM cairn.play(cid,2,'magic_find','Whistle','{"key":"w","code":"death_whistle"}');
      UPDATE cairn.fighters SET unit=unit || '{"hp":10,"max_hp":10,"wil":1}'::jsonb WHERE campaign_id=cid;
      PERFORM cairn.play(cid,3,'fight','Scout','{"name":"Scout","hp":10,"str":15,"armor":0,"wil":1,"die":4}');
      payload := jsonb_build_object('key','w','ears_covered',i IN (2,4),'foe_deaf',i IN (3,4));
      ans := cairn.play(cid,4,'cast','Whistle',payload);
      caster := ans#>>'{result,caster_hearing,success}'='false';
      foe := ans#>>'{result,enemy_hearing,success}'='false';
      IF (ans->'result' ? 'caster_hearing') IS DISTINCT FROM (i IN (1,3))
         OR (ans->'result' ? 'enemy_hearing') IS DISTINCT FROM (i IN (1,2))
         OR ans#>>'{result,charges}' IS DISTINCT FROM '0'
         OR (ans->'result' ? 'counter') IS DISTINCT FROM (NOT coalesce(caster,false) AND NOT coalesce(foe,false))
         OR (cairn.active_encounter(cid) IS NULL) IS DISTINCT FROM (coalesce(caster,false) OR coalesce(foe,false))
         OR ans IS DISTINCT FROM cairn.play(cid,4,'cast','Whistle',payload) THEN
        RAISE EXCEPTION 'listener or lock mismatch %',ans; END IF;
    END LOOP;
    RAISE SQLSTATE 'PM110' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PM110' THEN NULL;
  END;
END $$;
