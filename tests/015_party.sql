DO $$
BEGIN
  IF (SELECT api_version FROM cairn.instant_start)<>15 OR (SELECT api_version FROM cairn.start_context)<>15 THEN
    RAISE EXCEPTION 'expected API 15'; END IF;
END $$;

-- Verify all twelve daily rates and replay every attribute and trait
-- from its individual dice. Also equip the role's own items as a PC.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); job record; t record;
  sheet jsonb; u jsonb; rolls jsonb; stat text; bad text;
  score int; face int;
BEGIN
  BEGIN
    IF (SELECT count(*) FROM cairn.hire_roles)<>12 OR
       (SELECT jsonb_object_agg(role,rate) FROM cairn.hire_roles) IS DISTINCT FROM
       '{"alchemist":30,"animal_handler":5,"blacksmith":15,"bodyguard":10,"local_guide":5,"lockpick":10,
         "navigator":10,"sailor":5,"scholar":20,"tracker":5,"trapper":5,"veteran_bodyguard":20}'::jsonb THEN
      RAISE EXCEPTION 'wrong hireling roles or daily rates'; END IF;
    PERFORM cairn.play(cid,-1,'start','Market','{"name":"Roles","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    FOR job IN SELECT * FROM cairn.hire_roles LOOP
      sheet := cairn.roll_hireling(job.role);
      u := sheet->'unit';
      rolls := sheet->'rolls';
      DELETE FROM cairn.inventory WHERE campaign_id=cid;
      INSERT INTO cairn.inventory(campaign_id,item_code,quantity)
        SELECT cid,value,count(*) FROM jsonb_each_text(job.gear) GROUP BY value;
      IF cairn.has_content(job.de) IS NOT TRUE OR (u @> cairn.loadout(cid,job.gear)) IS NOT TRUE
         OR (u @> '{"status":"ready","scars":[]}'::jsonb) IS NOT TRUE
         OR ((u->>'hp')::int BETWEEN 1 AND 6) IS NOT TRUE OR u->'hp' IS DISTINCT FROM u->'max_hp'
         OR rolls->'hp' IS DISTINCT FROM u->'hp' THEN RAISE EXCEPTION 'wrong unit for %',job.role; END IF;
      FOREACH stat IN ARRAY ARRAY['str','dex','wil'] LOOP
        SELECT sum(value::int) INTO score FROM jsonb_array_elements_text(rolls->stat)
          HAVING count(*)=3 AND bool_and(value::int BETWEEN 1 AND 6);
        IF score IS NULL OR u->stat IS DISTINCT FROM to_jsonb(score) OR u->('max_'||stat) IS DISTINCT FROM u->stat THEN
          RAISE EXCEPTION 'wrong % roll for %',stat,job.role; END IF;
      END LOOP;
      IF (SELECT count(*) FROM jsonb_object_keys(sheet->'traits'))<>8
         OR (SELECT count(*) FROM jsonb_object_keys(rolls->'traits'))<>8 THEN RAISE EXCEPTION 'incomplete traits'; END IF;
      FOR t IN SELECT * FROM cairn.trait_catalog LOOP
        face := (rolls->'traits'->>t.trait)::int;
        IF (face BETWEEN 1 AND 10) IS NOT TRUE OR sheet->'traits'->t.trait IS DISTINCT FROM t.options->(face-1) THEN
          RAISE EXCEPTION 'wrong trait for %',job.role; END IF;
      END LOOP;
    END LOOP;
    FOREACH bad IN ARRAY ARRAY[NULL::text,'','Local Guide','unknown'] LOOP
      BEGIN
        PERFORM cairn.roll_hireling(bad);
        RAISE SQLSTATE 'PH150' USING MESSAGE='accepted unknown role';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    RAISE SQLSTATE 'PH151' USING MESSAGE='roll back role tests';
  EXCEPTION WHEN SQLSTATE 'PH151' THEN NULL;
  END;
END $$;

-- Check the animal set for every combination of both background tables.
DO $$
DECLARE
  z record; profile record; actual text[]; expected text[]; checked int := 0;
  plan jsonb; kit jsonb; idx int;
BEGIN
  BEGIN
    FOR z IN SELECT b.id, x.face AS first_face, y.face AS second_face,
        cairn.origin_plan(b.id,x.face,y.face,true) AS d
      FROM cairn.backgrounds b CROSS JOIN generate_series(1,6) x(face)
        CROSS JOIN generate_series(1,6) y(face)
    LOOP
      expected := array_remove(ARRAY[
        CASE WHEN z.id=1 AND z.first_face=2 THEN 'ghost_pet'
             WHEN z.id=4 AND z.first_face=4 THEN 'donkey'
             WHEN z.id=7 AND z.first_face=2 THEN 'falcon'
             WHEN z.id=9 AND z.second_face=1 THEN 'glowsnail'
             WHEN z.id=11 AND z.first_face=4 THEN 'raven'
             WHEN z.id=14 AND z.first_face=6 THEN 'donkey'
             WHEN z.id=17 THEN 'horse'
             WHEN z.id=18 AND z.first_face=5 THEN 'hollow_wolf' END,
        CASE WHEN z.id=14 AND z.second_face=6 THEN 'carrion_cat' END
      ],NULL);
      actual := ARRAY(SELECT a.key FROM cairn.origin_allies(z.d) a ORDER BY a.key);
      IF actual IS DISTINCT FROM ARRAY(SELECT unnest(expected) ORDER BY 1) THEN
        RAISE EXCEPTION 'unexpected animals for background %, rolls %, %',z.id,z.first_face,z.second_face; END IF;
      checked := checked+1;
    END LOOP;
    IF checked<>720 THEN RAISE EXCEPTION 'incomplete origin coverage'; END IF;
    FOR z IN SELECT * FROM (VALUES
      (1,2,1,'ghost_pet',0,NULL,NULL,NULL,NULL,0,NULL,NULL),
      (4,4,1,'donkey',4,NULL,NULL,NULL,NULL,0,NULL,NULL),
      (7,2,1,'falcon',0,5,16,4,3,0,6,6),
      (9,1,1,'glowsnail',0,NULL,NULL,NULL,NULL,0,NULL,NULL),
      (11,4,1,'raven',0,3,11,13,8,0,6,NULL),
      (14,6,6,'donkey',4,NULL,NULL,NULL,NULL,0,NULL,NULL),
      (14,6,6,'carrion_cat',0,5,15,12,3,0,NULL,NULL),
      (17,1,1,'horse',2,NULL,NULL,NULL,8,1,10,10),
      (17,1,2,'horse',4,NULL,NULL,NULL,6,0,NULL,NULL),
      (17,1,3,'horse',6,NULL,NULL,NULL,4,0,NULL,NULL),
      (17,1,4,'horse',4,NULL,NULL,NULL,6,0,NULL,NULL),
      (17,1,5,'horse',3,NULL,NULL,NULL,4,0,NULL,NULL),
      (17,1,6,'horse',2,NULL,NULL,NULL,4,0,NULL,NULL),
      (18,5,1,'hollow_wolf',0,11,13,8,5,0,6,NULL)
    ) t(id,x,y,code,slots,str,dex,wil,hp,armor,die,second_die) LOOP
      SELECT * INTO STRICT profile FROM cairn.origin_allies(cairn.origin_plan(z.id,z.x,z.y,true)) a
        WHERE a.key=z.code;
      IF profile.capacity IS DISTINCT FROM z.slots
         OR profile.kind IS DISTINCT FROM (CASE WHEN z.slots>0 THEN 'mount' ELSE 'companion' END)
         OR NOT cairn.has_content(profile.name) OR length(profile.notes) NOT BETWEEN 1 AND 240
         OR profile.unit IS DISTINCT FROM jsonb_build_object('str',z.str,'max_str',z.str,
            'dex',z.dex,'max_dex',z.dex,'wil',z.wil,'max_wil',z.wil,'hp',z.hp,'max_hp',z.hp,
            'armor',z.armor,'die',z.die,'second_die',z.second_die,'status','ready',
            'scars','[]'::jsonb,'gear','{}'::jsonb) THEN
        RAISE EXCEPTION 'wrong profile for % % %',z.id,z.x,z.y; END IF;
    END LOOP;
    plan := cairn.origin_plan(9,1,1,true);
    kit := cairn.prepare_kit(plan-'codes',plan->'codes');
    SELECT (k->>'index')::int INTO STRICT idx FROM jsonb_array_elements(kit->'kit') k
      WHERE k->>'code'='kit_leuchtschnecke';
    IF EXISTS(SELECT FROM cairn.origin_allies(kit||jsonb_build_object('leave',jsonb_build_array(idx))))
       OR NOT EXISTS(SELECT FROM cairn.origin_allies(kit||'{"leave":[1]}'::jsonb) WHERE key='glowsnail') THEN
      RAISE EXCEPTION 'glowsnail must follow the actual kit choice'; END IF;
    RAISE SQLSTATE 'PA151' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PA151' THEN NULL;
  END;
END $$;

-- One day's wages in advance. No automatic charge at expiry, no
-- retroactive pay across a gap, and no refund on early dismissal.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  terms jsonb := '{"key":"ida","role":"local_guide","name":"Ida","days":1}';
  more jsonb := '{"key":"ida","days":1}';
  test jsonb := '{"key":"ida","attribute":"dex"}';
  leave_party jsonb := '{"key":"ida","confirm":true}';
  initial jsonb; z jsonb; s jsonb; unit jsonb; check_data jsonb; rolled int; bad record;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Guides","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.campaigns SET coins=20 WHERE id=cid;
    initial := cairn.play(cid,2,'hire','Guide',terms);
    s := initial->'turn';
    unit := s#>'{party,ida,unit}';
    IF initial IS DISTINCT FROM cairn.play(cid,2,'hire','Guide',terms)
       OR (s @> '{"version":3,"coins":15,"party":{"ida":{"name":"Ida","role":"local_guide","rate":5,
          "paid_until":24,"hours_left":24,"available":true,"capacity":10,"used":1}}}') IS NOT TRUE
       OR s#>'{party,ida,cargo}' IS DISTINCT FROM '{}'::jsonb
       OR unit#>>'{gear,weapon}' IS DISTINCT FROM 'walking_staff' THEN
      RAISE EXCEPTION 'wrong guide, gear, fee or hire replay'; END IF;
    FOR bad IN SELECT * FROM (VALUES
      ('hire',terms),('renew','{"key":"ida","days":"1"}'::jsonb),('renew','{"key":"ida","days":0}'),
      ('renew','{"key":"ida","days":4}'),('ally_save','{"key":"ida","attribute":"luck"}'),
      ('dismiss','{"key":"ida"}'),('dismiss','{"key":"ida","confirm":false}')
    ) AS t(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,3,bad.kind,'Blocked',bad.data);
        RAISE SQLSTATE 'PH152' USING MESSAGE='accepted invalid contract action '||bad.kind;
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'failed action changed guide or balance'; END IF;
    END LOOP;
    z := cairn.play(cid,3,'ally_save','Cross the stream',test);
    check_data := z#>'{result,detail}';
    rolled := (check_data->>'roll')::int;
    IF (rolled BETWEEN 1 AND 20) IS NOT TRUE OR check_data->'target' IS DISTINCT FROM unit->'dex'
       OR (check_data->>'success')::boolean IS DISTINCT FROM cairn.save_success(rolled,(unit->>'dex')::int)
       OR z IS DISTINCT FROM cairn.play(cid,3,'ally_save','Cross the stream',test) THEN
      RAISE EXCEPTION 'wrong ally DEX save or replay'; END IF;
    s := cairn.play(cid,4,'wait','Noon','{"hours":12}')->'turn';
    IF (s @> '{"coins":15,"party":{"ida":{"hours_left":12,"available":true}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'guide did not stay for the full paid day'; END IF;
    s := cairn.play(cid,5,'wait','Expiry','{"hours":12}')->'turn';
    IF (s @> '{"coins":15,"party":{"ida":{"paid_until":24,"hours_left":0,"available":false}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong expiry or unauthorized renewal'; END IF;
    BEGIN
      PERFORM cairn.play(cid,6,'ally_save','Expired',test);
      RAISE SQLSTATE 'PH152' USING MESSAGE='unpaid guide acted';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'expired save changed state'; END IF;
    PERFORM cairn.play(cid,6,'wait','Gap','{"hours":3}');
    z := cairn.play(cid,7,'renew','New day',more);
    IF z IS DISTINCT FROM cairn.play(cid,7,'renew','New day',more)
       OR (z->'turn' @> '{"coins":10,"party":{"ida":{"paid_until":51,"hours_left":24,"available":true}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong late renewal'; END IF;
    s := cairn.play(cid,8,'renew','Extend',more)->'turn';
    IF (s @> '{"coins":5,"party":{"ida":{"paid_until":75,"hours_left":48,"available":true}}}') IS NOT TRUE
       OR s#>'{party,ida,unit}' IS DISTINCT FROM unit THEN RAISE EXCEPTION 'early renewal lost time or rerolled stats'; END IF;
    z := cairn.play(cid,9,'dismiss','Goodbye',leave_party);
    IF z IS DISTINCT FROM cairn.play(cid,9,'dismiss','Goodbye',leave_party)
       OR z#>'{turn,party}' IS DISTINCT FROM '{}'::jsonb OR z#>>'{turn,coins}' IS DISTINCT FROM '5'
       OR cairn.play(cid,2,'hire','Guide',terms) IS DISTINCT FROM jsonb_build_object('result',initial->'result','turn',z->'turn')
       OR cairn.turn(cid) IS DISTINCT FROM z->'turn'
       OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>11 THEN
      RAISE EXCEPTION 'dismissal refunded wages or replay restored a dismissed ally'; END IF;
    RAISE SQLSTATE 'PH153' USING MESSAGE='roll back guide contract';
  EXCEPTION WHEN SQLSTATE 'PH153' THEN NULL;
  END;
END $$;

-- Distinguish invalid periods, insufficient funds, stale versions,
-- exact retries and changed requests under the same command UUID.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); cmd uuid := gen_random_uuid();
  terms jsonb := '{"key":"ida","role":"local_guide","name":"Ida","days":1}';
  bad jsonb; s jsonb; original jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Contracts","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.campaigns SET coins=160 WHERE id=cid;
    s := cairn.turn(cid);
    FOREACH bad IN ARRAY ARRAY[terms||'{"days":0}'::jsonb,terms||'{"days":31}'::jsonb,
       terms||'{"days":"1"}'::jsonb,terms||'{"days":null}'::jsonb,terms||'{"days":1.5}'::jsonb,
       terms||'{"role":"alchemist","days":6}'::jsonb,terms||'{"role":"unknown"}'::jsonb,
       terms||'{"name":1}'::jsonb,terms||'{"rate":0}'::jsonb] LOOP
      BEGIN
        PERFORM cairn.play(cid,2,'hire','Invalid',bad);
        RAISE SQLSTATE 'PH154' USING MESSAGE='invalid hire '||bad;
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'invalid hire changed state'; END IF;
    END LOOP;
    terms := terms||'{"days":30}'::jsonb;
    original := cairn.party_action(cid,2,cmd,'hire','Month',terms);
    s := cairn.turn(cid);
    IF (s @> '{"coins":10,"party":{"ida":{"paid_until":720,"hours_left":720}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong thirty-day price or period'; END IF;
    BEGIN
      PERFORM cairn.party_action(cid,2,cmd,'hire','Changed',terms);
      RAISE SQLSTATE 'PH154' USING MESSAGE='accepted changed UUID payload';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM<>'command ID reused with different payload' THEN RAISE; END IF;
    END;
    BEGIN
      PERFORM cairn.party_action(cid,2,gen_random_uuid(),'renew','Stale','{"key":"ida","days":1}');
      RAISE SQLSTATE 'PH154' USING MESSAGE='accepted stale renewal';
    EXCEPTION WHEN serialization_failure THEN NULL; END;
    IF original IS DISTINCT FROM cairn.party_action(cid,2,cmd,'hire','Month',terms)
       OR s IS DISTINCT FROM cairn.turn(cid) OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>4 THEN
      RAISE EXCEPTION 'direct retry changed contract'; END IF;
    RAISE SQLSTATE 'PH155' USING MESSAGE='roll back contract validation';
  EXCEPTION WHEN SQLSTATE 'PH155' THEN NULL;
  END;
END $$;

-- A friendly NPC suffers critical damage, but does not roll PC scars or
-- the morale of a lone foe. WIL is not needed to resist a physical blow.
DO $$
DECLARE
  u jsonb := '{"hp":3,"str":6,"armor":1,"status":"ready"}';
  z jsonb; passed boolean;
BEGIN
  BEGIN
    z := cairn.combat_damage(u,4,'ally');
    IF (z @> '{"net":3,"str_loss":0,"unit":{"str":6,"hp":0,"status":"ready"}}') IS NOT TRUE
       OR z ?| ARRAY['morale_save','scar','critical_save'] THEN RAISE EXCEPTION 'wrong ally HP transition'; END IF;
    z := cairn.combat_damage(u,6,'ally');
    passed := cairn.save_success((z#>>'{critical_save,roll}')::int,4);
    IF (z @> '{"net":5,"hp_loss":3,"str_loss":2,"unit":{"str":4,"hp":0},"critical_save":{"target":4}}') IS NOT TRUE
       OR z ?| ARRAY['morale_save','scar'] OR passed IS NULL
       OR (z#>>'{critical_save,success}')::boolean IS DISTINCT FROM passed
       OR z#>>'{unit,status}' IS DISTINCT FROM (CASE WHEN passed THEN 'ready' ELSE 'dead' END) THEN
      RAISE EXCEPTION 'wrong ally critical check'; END IF;
    z := cairn.combat_damage(u,10,'ally');
    IF (z @> '{"unit":{"str":0,"hp":0,"status":"dead"}}') IS NOT TRUE OR z ? 'critical_save' THEN
      RAISE EXCEPTION 'ally at zero STR survived'; END IF;
    RAISE SQLSTATE 'PA151' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PA151' THEN NULL;
  END;
END $$;

-- Only the highest roll reaches armor. A declared counter target may
-- also participate in the attack. Its death leaves the fight open.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; snapshot jsonb; k jsonb; bad jsonb;
  p jsonb := '{"allies":["ida","bert"],"counter_target":"bert","mode":"impaired","draw":{"weapon":"walking_staff"}}';
  high int; initial_round int; old_pc jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Party','{"name":"Bridge","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.campaigns SET coins=10 WHERE id=cid;
    PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
    PERFORM cairn.play(cid,3,'hire','Tracker','{"key":"bert","name":"Bert","role":"tracker","days":1}');
    PERFORM cairn.play(cid,4,'take','Staff','{"item":"walking_staff","quantity":1}');
    -- Guarantee a continuing duel on either initiative outcome.
    UPDATE cairn.fighters SET unit=unit||'{"hp":30,"max_hp":30}' WHERE campaign_id=cid;
    UPDATE cairn.allies SET unit=unit||'{"die":10,"second_die":10}' WHERE campaign_id=cid AND key='ida';
    UPDATE cairn.allies SET unit=unit||'{"str":1,"hp":0,"armor":0}' WHERE campaign_id=cid AND key='bert';
    snapshot := cairn.play(cid,5,'fight','Bridge guard','{"name":"Guard","hp":90,"str":12,"wil":10,"armor":2,"die":6}')->'turn';
    initial_round := (snapshot#>>'{foe,round}')::int;
    old_pc := snapshot->'fighter';
    FOR bad IN SELECT value FROM jsonb_array_elements('[
      {"allies":null},{"allies":"ida"},{"allies":[]},{"allies":[1]},{"allies":[null]},
      {"allies":["ida","ida"]},{"allies":["ida","no_such_key"]},
      {"counter_target":null},{"counter_target":3},{"counter_target":"absent"},
      {"allies":["ida"],"counter_target":"absent"},{"allies":["ida"],"mode":"forged"}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,6,'attack','Invalid',bad);
        RAISE SQLSTATE 'PA152' USING MESSAGE='accepted invalid attack '||bad;
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF snapshot IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid attack changed state'; END IF;
    END LOOP;
    z := cairn.play(cid,6,'attack','Together',p);
    k := z#>'{result,attack}';
    high := greatest((k#>>'{dice,0}')::int,(k#>>'{allies,0,dice,0}')::int,
                     (k#>>'{allies,0,dice,1}')::int,(k#>>'{allies,1,dice,0}')::int);
    IF z IS DISTINCT FROM cairn.play(cid,6,'attack','Together',p)
       OR (k#>>'{dice,0}')::int NOT BETWEEN 1 AND 4 OR k->>'mode' IS DISTINCT FROM 'impaired'
       OR jsonb_array_length(k->'allies') IS DISTINCT FROM 2
       OR k#>>'{allies,0,key}' IS DISTINCT FROM 'ida' OR k#>>'{allies,1,key}' IS DISTINCT FROM 'bert'
       OR jsonb_array_length(k#>'{allies,0,dice}') IS DISTINCT FROM 2
       OR jsonb_array_length(k#>'{allies,1,dice}') IS DISTINCT FROM 1
       OR (k->>'damage')::int IS DISTINCT FROM high OR (k->>'net')::int IS DISTINCT FROM greatest(0,high-2)
       OR (z#>>'{turn,foe,hp}')::int IS DISTINCT FROM 90-greatest(0,high-2)
       OR (z#>>'{turn,foe,round}')::int IS DISTINCT FROM initial_round+1
       OR z#>'{turn,fighter,hp}' IS DISTINCT FROM old_pc->'hp'
       OR z#>>'{turn,fighter,gear,weapon}' IS DISTINCT FROM 'walking_staff'
       OR (z#>'{result,counter}' @> '{"target":"bert","status":"dead","str_loss":1}') IS NOT TRUE
       OR (SELECT unit->>'status' FROM cairn.allies WHERE campaign_id=cid AND key='bert') IS DISTINCT FROM 'dead'
       OR cairn.active_encounter(cid) IS NULL THEN RAISE EXCEPTION 'inconsistent attack or counter'; END IF;
    FOR bad IN SELECT value FROM jsonb_array_elements('[{"allies":["bert"]},{"counter_target":"bert"}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,7,'attack','Fallen ally',bad);
        RAISE SQLSTATE 'PA152' USING MESSAGE='dead ally still active';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    -- The target does not have to strike. A defeated foe never responds.
    UPDATE cairn.fighters SET foe=foe||'{"hp":0,"str":1,"armor":0}' WHERE campaign_id=cid;
    z := cairn.play(cid,7,'attack','Finish','{"counter_target":"ida"}');
    IF z->'result' ? 'counter' OR z#>>'{result,final_foe,status}' IS DISTINCT FROM 'dead'
       OR cairn.active_encounter(cid) IS NOT NULL THEN RAISE EXCEPTION 'defeated foe countered'; END IF;
    RAISE SQLSTATE 'PA153' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PA153' THEN NULL;
  END;
END $$;

-- Declaring a counter target is independent of declaring attackers.
-- Time-expired service and missing animal statistics block the relevant use.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; snapshot jsonb; bad jsonb; original jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Party','{"name":"Pass","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
    UPDATE cairn.fighters SET unit=unit||'{"hp":30,"max_hp":30}' WHERE campaign_id=cid;
    UPDATE cairn.allies SET unit=unit||'{"hp":30,"max_hp":30,"armor":0}' WHERE campaign_id=cid RETURNING unit INTO original;
    PERFORM cairn.play(cid,3,'fight','Scout','{"name":"Scout","hp":90,"str":12,"wil":10,"armor":0,"die":6}');
    UPDATE cairn.campaigns SET elapsed_hours=24 WHERE id=cid;
    FOR bad IN SELECT value FROM jsonb_array_elements('[{"allies":["ida"]},{"counter_target":"ida"}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,4,'attack','Expired',bad);
        RAISE SQLSTATE 'PA154' USING MESSAGE='expired ally in combat';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    UPDATE cairn.campaigns SET elapsed_hours=0 WHERE id=cid;
    UPDATE cairn.allies SET unit=unit||'{"die":null,"str":null}' WHERE campaign_id=cid;
    FOR bad IN SELECT value FROM jsonb_array_elements('[{"allies":["ida"]},{"counter_target":"ida"}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,4,'attack','Unknown stats',bad);
        RAISE SQLSTATE 'PA154' USING MESSAGE='missing ally statistics ignored';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    UPDATE cairn.allies SET unit=original WHERE campaign_id=cid;
    snapshot := cairn.turn(cid);
    z := cairn.play(cid,4,'attack','Target only','{"counter_target":"ida"}');
    IF z#>>'{result,counter,target}' IS DISTINCT FROM 'ida'
       OR z#>'{turn,fighter}' IS DISTINCT FROM snapshot->'fighter'
       OR z#>'{result,attack}' ? 'allies'
       OR (SELECT (unit->>'hp')::int FROM cairn.allies WHERE campaign_id=cid)
            IS DISTINCT FROM 30-(z#>>'{result,counter,damage}')::int THEN
      RAISE EXCEPTION 'counter did not hit exactly the named target'; END IF;
    z := cairn.play(cid,5,'attack','Hero defends','{"allies":["ida"]}');
    IF z#>>'{result,attack,allies,0,key}' IS DISTINCT FROM 'ida'
       OR (z#>>'{turn,fighter,hp}')::int IS DISTINCT FROM
          (snapshot#>>'{fighter,hp}')::int-(z#>>'{result,counter,net}')::int THEN
      RAISE EXCEPTION 'missing ordinary counter against hero'; END IF;
    RAISE SQLSTATE 'PA155' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PA155' THEN NULL;
  END;
END $$;

-- A paid tracker with a matching key cannot use the falcon's bite.
-- A real falcon chooses one d8 instead of two d6 for one attack only.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; snapshot jsonb; bad jsonb; k jsonb; faces jsonb;
  foe jsonb := '{"name":"Scout","hp":90,"str":12,"wil":10,"armor":0,"die":6}';
  bite jsonb := '{"allies":["falcon"],"falcon_bite":true}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Party','{"name":"Falconry","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.fighters SET unit=unit||'{"hp":30,"max_hp":30}' WHERE campaign_id=cid;
    BEGIN
      PERFORM cairn.play(cid,2,'hire','Tracker','{"key":"falcon","name":"Falcon","role":"tracker","days":1}');
      snapshot := cairn.play(cid,3,'fight','Scout',foe)->'turn';
      BEGIN
        PERFORM cairn.play(cid,4,'attack','Not a falcon',bite);
        RAISE SQLSTATE 'PA156' USING MESSAGE='accepted a disguised tracker';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF snapshot IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid bite spent a turn'; END IF;
      RAISE SQLSTATE 'PA157' USING MESSAGE='undo tracker';
    EXCEPTION WHEN SQLSTATE 'PA157' THEN NULL;
    END;
    INSERT INTO cairn.allies(campaign_id,generation,key,kind,name,role,capacity,unit,profile)
      SELECT cid,1,x.key,x.kind,x.name,x.key,x.capacity,x.unit,'{"origin":7}'::jsonb
      FROM cairn.origin_allies('{"id":7,"stories":[{"face":2}]}') x;
    PERFORM cairn.play(cid,2,'hire','Tracker','{"key":"ida","name":"Ida","role":"tracker","days":1}');
    snapshot := cairn.play(cid,3,'fight','Scout',foe)->'turn';
    FOR bad IN SELECT value FROM jsonb_array_elements('[
      {"falcon_bite":true},{"allies":["ida"],"falcon_bite":true},
      {"allies":["falcon"],"falcon_bite":"true"},{"allies":["falcon"],"falcon_bite":false},
      {"allies":["falcon"],"falcon_bite":null},{"allies":["falcon"],"bite":true}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,4,'attack','Invalid bite',bad);
        RAISE SQLSTATE 'PA156' USING MESSAGE='accepted invalid bite '||bad;
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF snapshot IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid bite changed state'; END IF;
    END LOOP;
    z := cairn.play(cid,4,'attack','Bite',bite);
    k := z#>'{result,attack}';
    faces := k#>'{allies,0,dice}';
    IF z IS DISTINCT FROM cairn.play(cid,4,'attack','Bite',bite)
       OR k->'falcon_bite' IS DISTINCT FROM 'true'::jsonb
       OR jsonb_array_length(faces) IS DISTINCT FROM 1 OR ((faces->>0)::int BETWEEN 1 AND 8) IS NOT TRUE
       OR (k->>'damage')::int IS DISTINCT FROM greatest((k#>>'{dice,0}')::int,(faces->>0)::int)
       OR z#>'{turn,party,falcon}' IS DISTINCT FROM snapshot#>'{party,falcon}' THEN
      RAISE EXCEPTION 'bad bite roll, replay or persistent modification'; END IF;
    k := cairn.play(cid,5,'attack','Claws',bite-'falcon_bite')#>'{result,attack}';
    faces := k#>'{allies,0,dice}';
    IF k ? 'falcon_bite' OR jsonb_array_length(faces) IS DISTINCT FROM 2
       OR ((faces->>0)::int BETWEEN 1 AND 6 AND (faces->>1)::int BETWEEN 1 AND 6) IS NOT TRUE THEN
      RAISE EXCEPTION 'falcon did not return to its claws'; END IF;
    RAISE SQLSTATE 'PA158' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PA158' THEN NULL;
  END;
END $$;

-- A guide's own staff is distinct from the hero's cargo. Both carriers
-- must have room, even when a contract has expired.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); s jsonb; z jsonb; bad record;
  staff jsonb := '{"key":"ida","item":"walking_staff","quantity":1}';
  rope jsonb := '{"key":"ida","item":"coil_rope","quantity":2}';
  rest jsonb := '{"key":"ida","item":"coil_rope","quantity":7}';
  parcels jsonb := '{"item":"sealed_parcel","quantity":9}';
  goodbye jsonb := '{"key":"ida","confirm":true}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Baggage","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","role":"local_guide","name":"Ida","days":1}');
    PERFORM cairn.play(cid,3,'take','Staff',staff-'key');
    s := cairn.play(cid,4,'equip','Wield','{"weapon":"walking_staff"}')->'turn';
    FOR bad IN SELECT * FROM (VALUES ('stow',staff),('retrieve',staff)) t(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,5,bad.kind,'Equipped staff',bad.data);
        RAISE SQLSTATE 'PH156' USING MESSAGE='transferred personal gear';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'changed equipped gear'; END IF;
    END LOOP;
    PERFORM cairn.play(cid,5,'equip','Put down');
    s := cairn.play(cid,6,'stow','Lend staff',staff)->'turn';
    IF (s @> '{"pack":{"used":0},"party":{"ida":{"used":2,"cargo":{"walking_staff":1}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'staff copies merged with personal gear'; END IF;
    PERFORM cairn.play(cid,7,'retrieve','Return staff',staff);
    PERFORM cairn.play(cid,8,'take','Ropes','{"item":"coil_rope","quantity":9}');
    z := cairn.play(cid,9,'stow','Share load',rope);
    IF z IS DISTINCT FROM cairn.play(cid,9,'stow','Share load',rope)
       OR (z->'turn' @> '{"pack":{"used":8},"party":{"ida":{"used":3,"cargo":{"coil_rope":2}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'incorrect stow or repeated transfer'; END IF;
    s := cairn.play(cid,10,'stow','Fill pack',rest)->'turn';
    IF (s @> '{"pack":{"used":1},"party":{"ida":{"used":10,"unit":{"hp":0},"cargo":{"coil_rope":9}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'full guide pack did not reduce HP to zero'; END IF;
    FOR bad IN SELECT * FROM (VALUES ('stow',staff),('dismiss',goodbye)) t(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,11,bad.kind,'Full pack',bad.data);
        RAISE SQLSTATE 'PH156' USING MESSAGE='overloaded or dismissed laden guide';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'cargo lost on rejection'; END IF;
    END LOOP;
    PERFORM cairn.play(cid,11,'take','Parcels',parcels);
    PERFORM cairn.play(cid,12,'wait','Half day','{"hours":12}');
    s := cairn.play(cid,13,'wait','Expiry','{"hours":12}')->'turn';
    IF (s @> '{"pack":{"used":10},"party":{"ida":{"available":false,"cargo":{"coil_rope":9}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong load at expiration'; END IF;
    BEGIN
      PERFORM cairn.play(cid,14,'retrieve','No space',rope);
      RAISE SQLSTATE 'PH156' USING MESSAGE='overloaded hero on retrieval';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'failed retrieval changed state'; END IF;
    PERFORM cairn.play(cid,14,'drop','Make space',parcels);
    z := cairn.play(cid,15,'retrieve','Reclaim ropes',rope);
    IF z IS DISTINCT FROM cairn.play(cid,15,'retrieve','Reclaim ropes',rope)
       OR (z->'turn' @> '{"pack":{"used":3},"party":{"ida":{"used":8,"cargo":{"coil_rope":7}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong retrieval after expiry'; END IF;
    s := cairn.play(cid,16,'retrieve','Reclaim rest',rest)->'turn';
    IF s#>'{party,ida,cargo}' IS DISTINCT FROM '{}'::jsonb OR s#>>'{party,ida,used}' IS DISTINCT FROM '1'
       OR (s->'inventory' @> '[{"code":"walking_staff","quantity":1},{"code":"coil_rope","quantity":9}]') IS NOT TRUE THEN
      RAISE EXCEPTION 'equipment lost on final retrieval'; END IF;
    IF cairn.play(cid,17,'dismiss','Goodbye',goodbye)#>'{turn,party}' IS DISTINCT FROM '{}'::jsonb THEN
      RAISE EXCEPTION 'unladen guide remained'; END IF;
    RAISE SQLSTATE 'PH157' USING MESSAGE='roll back cargo';
  EXCEPTION WHEN SQLSTATE 'PH157' THEN NULL;
  END;
END $$;

-- A purchased mount has no invented scores. Setting known numbers is
-- irreversible, even when the rejected change includes new fields.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; bad record;
  horse jsonb := '{"key":"pippin","role":"horse","name":"Pippin"}';
  mule jsonb := '{"key":"puck","role":"mule","name":"Puck"}';
  scores jsonb := '{"key":"pippin","str":15,"dex":10,"hp":6,"die":8}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Mounts","hero":"Mara"}');
    s := cairn.play(cid,1,'ready','Begin')->'turn';
    BEGIN
      PERFORM cairn.play(cid,2,'mount','Cannot afford',mule);
      RAISE SQLSTATE 'PM151' USING MESSAGE='bought a mule without funds';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'failed purchase changed balance'; END IF;
    UPDATE cairn.campaigns SET coins=105 WHERE id=cid;
    z := cairn.play(cid,2,'mount','Horse',horse);
    IF z IS DISTINCT FROM cairn.play(cid,2,'mount','Horse',horse)
       OR (z @> '{"result":{"detail":{"paid":75}},"turn":{"coins":30,"party":{"pippin":{
         "kind":"mount","capacity":4,"used":0,"rate":0,"paid_until":null,"available":true,
         "camp_meal":true,"unit":{"str":null,"dex":null,"wil":null,"hp":null,"die":null}}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'horse price, profile or replay'; END IF;
    z := cairn.play(cid,3,'mount','Mule',mule);
    IF z IS DISTINCT FROM cairn.play(cid,3,'mount','Mule',mule)
       OR (z @> '{"result":{"detail":{"paid":30}},"turn":{"coins":0,"party":{"puck":{
         "kind":"mount","capacity":6,"camp_meal":true,"available":true}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'mule price, profile or replay'; END IF;
    z := cairn.play(cid,4,'ally_stats','Established scores',scores);
    s := z->'turn';
    IF z IS DISTINCT FROM cairn.play(cid,4,'ally_stats','Established scores',scores)
       OR (s#>'{party,pippin,unit}' @> '{"str":15,"max_str":15,"dex":10,"max_dex":10,
          "hp":6,"max_hp":6,"wil":null,"die":8}') IS NOT TRUE THEN RAISE EXCEPTION 'wrong mount scores'; END IF;
    FOR bad IN SELECT * FROM (VALUES
      ('ally_stats','{"key":"pippin","str":14,"wil":8}'::jsonb),('ally_stats','{"key":"pippin","hp":6}'),
      ('ally_stats','{"key":"puck","die":7}'),('ally_stats','{"key":"puck","hp":0}'),
      ('ally_stats','{"key":"puck","dex":21}'),('ally_stats','{"key":"puck","str":"9"}'),
      ('ally_stats','{"key":"puck","armor":1}'),('ally_stats','{"key":"puck","hp":null}'),
      ('ally_save','{"key":"pippin","attribute":"wil"}'),('saddle','{"key":"pippin","mode":"double"}'),
      ('renew','{"key":"puck","days":1}')
    ) AS t(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,5,bad.kind,'Blocked',bad.data);
        RAISE SQLSTATE 'PM151' USING MESSAGE='accepted invalid mount action '||bad.data;
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'rejected change affected a mount'; END IF;
    END LOOP;
    z := cairn.play(cid,5,'ally_save','Jump','{"key":"pippin","attribute":"dex"}');
    IF z#>>'{result,detail,target}' IS DISTINCT FROM '10' THEN RAISE EXCEPTION 'wrong mount save'; END IF;
    RAISE SQLSTATE 'PM152' USING MESSAGE='roll back mount purchases';
  EXCEPTION WHEN SQLSTATE 'PM152' THEN NULL;
  END;
END $$;

-- The actual Outrider rolls determine the free horse once, on finish.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); d jsonb; z jsonb; choice jsonb; expected record;
BEGIN
  BEGIN
    z := cairn.play(cid,-1,'begin','Road','{"name":"Outrider","background":17}');
    IF z#>'{turn,party}' IS DISTINCT FROM '{}'::jsonb THEN RAISE EXCEPTION 'horse arrived before finish'; END IF;
    SELECT data INTO STRICT d FROM cairn.character_origins WHERE campaign_id=cid;
    SELECT * INTO STRICT expected FROM cairn.origin_allies(d);
    SELECT jsonb_build_object('hero','Cyra','leave',jsonb_agg(k->'index' ORDER BY k->'index'))
      INTO choice FROM jsonb_array_elements(d->'kit') k WHERE NOT k ? 'bound';
    z := cairn.play(cid,2,'finish','Confirm',choice);
    IF z IS DISTINCT FROM cairn.play(cid,2,'finish','Confirm',choice)
       OR z#>'{turn,coins}' IS DISTINCT FROM d->'coins'
       OR z#>'{turn,party,horse,unit}' IS DISTINCT FROM expected.unit
       OR z#>>'{turn,party,horse,name}' IS DISTINCT FROM expected.name
       OR (z#>>'{turn,party,horse,capacity}')::int IS DISTINCT FROM expected.capacity
       OR (SELECT count(*) FROM cairn.allies WHERE campaign_id=cid)<>1 THEN
      RAISE EXCEPTION 'horse rerolled, charged, missing or duplicated'; END IF;
    z := cairn.play(cid,3,'retire','Pass on','{"name":"Orin","vigor":1,"finesse":1,"insight":0}');
    IF z#>'{turn,party}' IS DISTINCT FROM '{}'::jsonb
       OR (SELECT count(*) FROM cairn.allies WHERE campaign_id=cid)<>1 THEN
      RAISE EXCEPTION 'retirement leaked or deleted the old horse'; END IF;
    RAISE SQLSTATE 'PM153' USING MESSAGE='roll back Outrider';
  EXCEPTION WHEN SQLSTATE 'PM153' THEN NULL;
  END;
END $$;

-- Force the two special mounts. Neither mode may throw away baggage.
DO $$
DECLARE
  cid uuid; t record; z jsonb; s jsonb; plan jsonb; ropes jsonb; change_mode jsonb;
BEGIN
  BEGIN
    FOR t IN SELECT * FROM (VALUES (17,1,3,'horse','double',6),(4,4,1,'donkey','wagon',4))
      AS types(bg,x,y,member,mode,slots) LOOP
      cid := gen_random_uuid();
      PERFORM cairn.play(cid,-1,'begin','Road',jsonb_build_object('name','Saddle','background',t.bg));
      plan := cairn.origin_plan(t.bg,t.x,t.y,true);
      UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||jsonb_build_object(
        'stories',plan->'stories','questions','[]'::jsonb),'["coil_rope","coil_rope","coil_rope"]')
        WHERE campaign_id=cid;
      s := cairn.play(cid,2,'finish','Confirm','{"hero":"Mara"}')->'turn';
      IF (s#>>ARRAY['party',t.member,'capacity'])::int IS DISTINCT FROM t.slots THEN
        RAISE EXCEPTION 'wrong initial mount capacity'; END IF;
      ropes := jsonb_build_object('key',t.member,'item','coil_rope','quantity',3);
      change_mode := jsonb_build_object('key',t.member,'mode',t.mode);
      s := cairn.play(cid,3,'stow','Ropes',ropes)->'turn';
      BEGIN
        PERFORM cairn.play(cid,4,'saddle','Too heavy',change_mode);
        RAISE SQLSTATE 'PM154' USING MESSAGE='lost cargo while changing saddle';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'failed saddle change lost gear'; END IF;
      PERFORM cairn.play(cid,4,'retrieve','One rope',ropes||'{"quantity":1}');
      z := cairn.play(cid,5,'saddle','Reduce',change_mode);
      IF z IS DISTINCT FROM cairn.play(cid,5,'saddle','Reduce',change_mode)
         OR (z#>ARRAY['turn','party',t.member] @> '{"capacity":2,"used":2,"cargo":{"coil_rope":2}}') IS NOT TRUE THEN
        RAISE EXCEPTION 'wrong reduced capacity or lost baggage'; END IF;
      s := cairn.play(cid,6,'saddle','Restore',change_mode||'{"mode":"single"}')->'turn';
      IF (s#>>ARRAY['party',t.member,'capacity'])::int IS DISTINCT FROM t.slots
         OR s#>>ARRAY['party',t.member,'used'] IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'wrong restored capacity'; END IF;
    END LOOP;
    RAISE SQLSTATE 'PM155' USING MESSAGE='roll back saddle changes';
  EXCEPTION WHEN SQLSTATE 'PM155' THEN NULL;
  END;
END $$;

-- Only a living, available hireling can take over, by explicit
-- confirmation after an actual death. Preserve wounds and carried items.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; before_unit jsonb; bad jsonb;
  choice jsonb := '{"hireling":"ida","confirm":true}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Heir","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.campaigns SET coins=50 WHERE id=cid;
    PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
    PERFORM cairn.play(cid,3,'mount','Mule','{"key":"mule","name":"Fen","role":"mule"}');
    PERFORM cairn.play(cid,4,'take','Ropes','{"item":"coil_rope","quantity":2}');
    PERFORM cairn.play(cid,5,'stow','Rope','{"key":"ida","item":"coil_rope","quantity":1}');
    BEGIN
      PERFORM cairn.play(cid,6,'replace','Alive',choice);
      RAISE SQLSTATE 'PS151' USING MESSAGE='accepted a living predecessor';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    UPDATE cairn.allies SET unit=unit||'{"hp":0,"str":2}' WHERE campaign_id=cid AND key='ida'
      RETURNING unit INTO before_unit;
    UPDATE cairn.fighters SET unit=unit||'{"status":"dead","hp":0,"str":0}' WHERE campaign_id=cid;
    UPDATE cairn.campaigns SET health=0 WHERE id=cid;
    s := cairn.turn(cid);
    IF s->>'next' NOT LIKE '%Mietling%' THEN RAISE EXCEPTION 'missing succession prompt'; END IF;
    FOR bad IN SELECT value FROM jsonb_array_elements('[
      {"hireling":"ida"},{"hireling":"ida","confirm":false},{"hireling":"mule","confirm":true},
      {"hireling":"ghost","confirm":true},{"hireling":"ida","confirm":true,"coins":100}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,6,'replace','Invalid',bad);
        RAISE SQLSTATE 'PS151' USING MESSAGE='invalid succession accepted';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'bad succession edited the party'; END IF;
    END LOOP;
    z := cairn.play(cid,6,'replace','Ida takes over',choice);
    s := z->'turn';
    IF z IS DISTINCT FROM cairn.play(cid,6,'replace','Ida takes over',choice)
       OR z#>>'{result,outcome}' IS DISTINCT FROM 'hireling_succeeded'
       OR (s @> '{"version":7,"hero":"Ida","coins":0,"supplies":0,"fighter":{"former_hireling":"ida",
          "hp":0,"str":2,"gear":{"weapon":"walking_staff"}},"d20":{"can_swap":false}}') IS NOT TRUE
       OR s->'party' IS DISTINCT FROM '{}'::jsonb OR s#>'{fighter,max_str}' IS DISTINCT FROM before_unit->'max_str'
       OR s#>'{fighter,traits}' IS DISTINCT FROM (SELECT profile->'traits' FROM cairn.allies WHERE campaign_id=cid AND key='ida')
       OR (SELECT count(*) FROM cairn.inventory WHERE campaign_id=cid AND item_code IN ('walking_staff','coil_rope')
           AND quantity=1)<>2 OR (SELECT count(*) FROM cairn.character_history WHERE campaign_id=cid)<>1
       OR cairn.supply_limit(cid)<>30 OR cairn.supply_room(cid)<>24 THEN
      RAISE EXCEPTION 'wrong successor or ration slots %',s; END IF;
    UPDATE cairn.campaigns SET supplies=24 WHERE id=cid;
    IF cairn.supply_room(cid)<>0 THEN RAISE EXCEPTION 'free rations after succession'; END IF;
    PERFORM cairn.play(cid,7,'exhaust','Tired');
    s := cairn.play(cid,8,'release','Drop one bundle','{"item":"rations"}')->'turn';
    IF (s @> '{"supplies":21,"pack":{"fatigue":1,"pending":false}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'cannot release a ration bundle after succession'; END IF;
    z := cairn.play(cid,9,'save','Hold on','{"attribute":"str"}');
    IF z#>>'{result,target}' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'wrong current STR %',z->'result'; END IF;
    RAISE SQLSTATE 'PS152' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PS152' THEN NULL;
  END;
END $$;

-- A paid helper gives exactly one die step. The mount eats too.
-- Resolve one watch and its event before feeding anyone else.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; bad jsonb;
  forage jsonb := '{"action":"supply","helpers":["ida"]}';
  camp jsonb := '{"action":"camp","sleep":true,"feed":["ida","mule"]}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Meals","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.campaigns SET coins=50 WHERE id=cid;
    PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":2}');
    PERFORM cairn.play(cid,3,'mount','Mule','{"key":"mule","name":"Fen","role":"mule"}');
    PERFORM cairn.play(cid,4,'location_add','Brook','{"key":"a","name":"Brook","description":"Cold water"}');
    PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
    s := cairn.play(cid,6,'wilderness','Fish','{"season":"spring"}')->'turn';
    FOR bad IN SELECT value FROM jsonb_array_elements('[
      {"action":"supply","helpers":["ida","ida"]},{"action":"supply","helpers":["mule"]},
      {"action":"supply","helpers":[1]},{"action":"supply","helpers":null},
      {"action":"explore","helpers":["ida"]},{"action":"camp","sleep":true},
      {"action":"camp","sleep":true,"feed":["ida","ida"]},{"action":"camp","sleep":true,"feed":["stranger"]}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,7,'watch','Invalid',bad);
        RAISE SQLSTATE 'PW151' USING MESSAGE='accepted invalid watch '||bad;
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'invalid watch changed state'; END IF;
    END LOOP;
    z := cairn.play(cid,7,'watch','Forage',forage);
    IF z IS DISTINCT FROM cairn.play(cid,7,'watch','Forage',forage)
       OR (z @> '{"result":{"detail":{"helpers":1,"die":6}},"turn":{"supplies":6}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'bad supply bonus'; END IF;
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,8,'wild_event','Birds');
    BEGIN
      UPDATE cairn.campaigns SET supplies=2 WHERE id=cid;
      PERFORM cairn.play(cid,9,'watch','Overdraw',camp);
      RAISE SQLSTATE 'PW151' USING MESSAGE='fed three from two without confirming hunger';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z := cairn.play(cid,9,'watch','Rest',camp);
    IF z IS DISTINCT FROM cairn.play(cid,9,'watch','Rest',camp)
       OR (z @> '{"result":{"detail":{"supplies_used":3,"party_meals":2}},
            "turn":{"supplies":3,"party":{"ida":{"available":true},"mule":{"available":true}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong party meal cost'; END IF;
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,10,'wild_event','Birds');
    s := cairn.play(cid,11,'watch','No meal for Ida',camp||'{"feed":["mule"]}') ->'turn';
    IF (s @> '{"supplies":1,"party":{"ida":{"available":false,"camp_meal":true,"unit":{"hungry":true}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'hunger lost'; END IF;
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,12,'wild_event','Birds');
    BEGIN
      PERFORM cairn.play(cid,13,'watch','Hungry helper',forage);
      RAISE SQLSTATE 'PW151' USING MESSAGE='unfed helper increased yield';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z := cairn.play(cid,13,'feed_ally','Dinner','{"key":"ida"}');
    IF z IS DISTINCT FROM cairn.play(cid,13,'feed_ally','Dinner','{"key":"ida"}')
       OR (z @> '{"turn":{"supplies":0,"party":{"ida":{"available":true}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong later meal'; END IF;
    RAISE SQLSTATE 'PW152' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PW152' THEN NULL;
  END;
END $$;

-- Skipping camp charges Fatigue even at a full load, never silently
-- discards cargo, and never grants free HP on a subsequent fed rest.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); s jsonb; z jsonb;
  camp jsonb := '{"safe_rest":true,"feed":["ida"]}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Night","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
    PERFORM cairn.play(cid,3,'take','Ropes','{"item":"coil_rope","quantity":9}');
    PERFORM cairn.play(cid,4,'stow','Ropes','{"key":"ida","item":"coil_rope","quantity":9}');
    s := cairn.play(cid,5,'skip_camp','No sleep')->'turn';
    IF (s @> '{"party":{"ida":{"used":11,"available":false,"unit":{"hp":0,"fatigue":1},"cargo":{"coil_rope":9}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'fatigue lost at capacity'; END IF;
    BEGIN
      PERFORM cairn.play(cid,6,'camp','Missing recipients',camp-'feed');
      RAISE SQLSTATE 'PW153' USING MESSAGE='unconfirmed hunger in a safe camp';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    PERFORM cairn.play(cid,6,'retrieve','Recover','{"key":"ida","item":"coil_rope","quantity":2}');
    z := cairn.play(cid,7,'camp','Both sleep',camp);
    IF z IS DISTINCT FROM cairn.play(cid,7,'camp','Both sleep',camp)
       OR (z @> '{"turn":{"party":{"ida":{"used":8,"available":true,"unit":{"hp":0},
          "cargo":{"coil_rope":7}}},"supplies":2},"result":{"detail":{"time_advanced":8,"supplies_used":2}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'camp did not restore service'; END IF;
    RAISE SQLSTATE 'PW154' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PW154' THEN NULL;
  END;
END $$;

-- Medical care uses the game clock. A short rest restores only HP.
-- Ending a contract during treatment never charges another day.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; u jsonb; bad record;
  water jsonb := '{"key":"ida","safe_water":true}';
  treatment jsonb := '{"key":"ida","supplied_healer":true}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Care","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    u := cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}')#>'{turn,party,ida,unit}';
    UPDATE cairn.allies SET unit=unit||'{"hp":0,"str":2}' WHERE campaign_id=cid;
    s := cairn.turn(cid);
    FOR bad IN SELECT * FROM (VALUES
      ('ally_rest',water-'safe_water'),('ally_care',treatment-'supplied_healer'),
      ('ally_rest',water||'{"safe_water":false}'),('ally_care',treatment||'{"supplied_healer":false}')) t(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,3,bad.kind,'Unsafe',bad.data);
        RAISE SQLSTATE 'PC151' USING MESSAGE='unconfirmed treatment';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'unsafe treatment changed state'; END IF;
    END LOOP;
    z := cairn.play(cid,3,'ally_rest','Water',water);
    IF z IS DISTINCT FROM cairn.play(cid,3,'ally_rest','Water',water)
       OR z#>'{turn,party,ida,unit}' IS DISTINCT FROM u||'{"str":2}'::jsonb
       OR z#>>'{turn,party,ida,hours_left}' IS DISTINCT FROM '24' THEN
      RAISE EXCEPTION 'short rest healed STR or changed the clock'; END IF;
    z := cairn.play(cid,4,'ally_care','Healer',treatment);
    IF z IS DISTINCT FROM cairn.play(cid,4,'ally_care','Healer',treatment)
       OR z#>'{turn,party,ida,unit}' IS DISTINCT FROM u
       OR (z @> '{"turn":{"party":{"ida":{"available":false,"hours_left":0}},"coins":0}}') IS NOT TRUE
       OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid)<>168 THEN
      RAISE EXCEPTION 'care failed or extended the contract'; END IF;
    RAISE SQLSTATE 'PC152' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PC152' THEN NULL;
  END;
END $$;
