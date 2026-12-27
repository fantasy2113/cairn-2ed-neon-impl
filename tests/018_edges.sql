DO $$
BEGIN
  IF (SELECT api_version FROM cairn.instant_start)<>18 OR (SELECT api_version FROM cairn.start_context)<>18 THEN
    RAISE EXCEPTION 'expected API 18'; END IF;
END $$;

-- Outside combat an injury backlash damages STR directly, even when
-- armor and HP could absorb the entire hit. Test survival and death.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; injury jsonb; damage int;
  strength int; attempt int; before_cast jsonb;
  payload jsonb := '{"key":"mind","aloud":true,"danger":true,"risk":"injury","hurt_die":4}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Backlash","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'magic_find','Book','{"key":"mind","code":"read_mind"}');
    FOREACH strength IN ARRAY ARRAY[16,1] LOOP
      BEGIN
        UPDATE cairn.fighters SET unit=unit||'{"wil":1,"hp":8,"max_hp":8,"armor":3,"max_str":16}'::jsonb||
             jsonb_build_object('str',strength) WHERE campaign_id=cid;
        before_cast := cairn.turn(cid);
        -- A natural one always succeeds. Undo that fixture and retry
        -- with fresh dice so the injury path itself is exercised.
        FOR attempt IN 1..20 LOOP
          BEGIN
            z := cairn.play(cid,3,'cast','Injury',payload);
            IF z#>>'{result,wil_save,success}'='true' THEN
              RAISE SQLSTATE 'PB181' USING MESSAGE='natural one'; END IF;
            EXIT;
          EXCEPTION WHEN SQLSTATE 'PB181' THEN NULL;
          END;
        END LOOP;
        injury := z#>'{result,injury}';
        damage := (injury->>'damage')::int;
        IF z IS DISTINCT FROM cairn.play(cid,3,'cast','Injury',payload)
           OR (z @> '{"result":{"backlash":"injury","wil_save":{"success":false}},
              "turn":{"version":4,"pack":{"fatigue":1},"fighter":{"hp":8}}}') IS NOT TRUE
           OR (injury @> '{"attribute":"str","armor":0,"triggered":true}') IS NOT TRUE
           OR (damage BETWEEN 1 AND 4) IS NOT TRUE
           OR (injury->>'loss')::int IS DISTINCT FROM least(strength,damage)
           OR (injury->>'remaining')::int IS DISTINCT FROM greatest(0,strength-damage)
           OR z#>'{turn,fighter,str}' IS DISTINCT FROM injury->'remaining'
           OR z#>'{turn,fighter,scars}' IS DISTINCT FROM before_cast#>'{fighter,scars}'
           OR z#>>'{turn,status}' IS DISTINCT FROM (CASE WHEN strength=1 THEN 'dead' ELSE 'active' END)
           OR z#>>'{turn,health}' IS DISTINCT FROM (CASE WHEN strength=1 THEN '0' ELSE '6' END)
           OR injury ?| ARRAY['hp_loss','critical_save','scar','unit'] THEN
          RAISE EXCEPTION 'wrong out-of-combat injury %',z->'result'; END IF;
        RAISE SQLSTATE 'PB182' USING MESSAGE='undo injury';
      EXCEPTION WHEN SQLSTATE 'PB182' THEN NULL;
      END;
    END LOOP;
    RAISE SQLSTATE 'PB183' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PB183' THEN NULL;
  END;
END $$;

-- A hireling paid through the entire night misses camp with the hero.
-- Renewing the expired contract does not erase the lost sleep. Another
-- hireling whose contract ended before the watch did not accompany them.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb;
  night jsonb := '{"action":"explore"}';
  renew jsonb := '{"key":"ida","days":1}';
  sleep jsonb := '{"action":"camp","sleep":true,"feed":["ida"]}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Night watch","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.campaigns SET coins=15 WHERE id=cid;
    PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
    PERFORM cairn.play(cid,3,'hire','Sailor','{"key":"bert","name":"Bert","role":"sailor","days":1}');
    PERFORM cairn.play(cid,4,'location_add','Brook','{"key":"a","name":"Brook","description":"Cold water"}');
    PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
    UPDATE cairn.allies SET paid_until=16 WHERE campaign_id=cid AND key='bert';
    UPDATE cairn.campaigns SET elapsed_hours=16 WHERE id=cid;
    s := cairn.play(cid,6,'wilderness','Spring','{"season":"spring"}')->'turn';
    IF (s @> '{"party":{"ida":{"hours_left":8,"available":true},"bert":{"hours_left":0,"available":false}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong initial attendance'; END IF;
    z := cairn.play(cid,7,'watch','Night',night);
    IF z IS DISTINCT FROM cairn.play(cid,7,'watch','Night',night)
       OR (z @> '{"result":{"detail":{"missed_camp":true}},"turn":{"pack":{"fatigue":1},
          "party":{"ida":{"hours_left":0,"available":false,"used":2,"unit":{"fatigue":1}}}}}') IS NOT TRUE
       OR z#>'{turn,party,bert,unit}' IS DISTINCT FROM s#>'{party,bert,unit}' THEN
      RAISE EXCEPTION 'wrong missed camp attendance at the contract boundary'; END IF;
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,8,'wild_event','Birds');
    s := cairn.play(cid,9,'renew','New day',renew)->'turn';
    IF (s @> '{"coins":0,"party":{"ida":{"hours_left":24,"available":false,"unit":{"fatigue":1}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'renewal erased missed sleep'; END IF;
    z := cairn.play(cid,10,'watch','Sleep',sleep);
    IF z IS DISTINCT FROM cairn.play(cid,10,'watch','Sleep',sleep)
       OR (z @> '{"turn":{"party":{"ida":{"used":1,"hours_left":16,"available":true}},"pack":{"fatigue":0},"supplies":2}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'fed rest failed after renewal'; END IF;
    RAISE SQLSTATE 'PB184' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PB184' THEN NULL;
  END;
END $$;

-- A safe, lit pause resolves exhaustion even when the hero cannot heal.
-- It leaves meals and Fatigue untouched. A new 5 is a new choice.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; state text; face int;
  pause jsonb := '{"choice":"rest","safe":true}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Brief rest","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'enter','Threshold','{"room":"Gate"}');
    PERFORM cairn.play(cid,3,'light','Window','{"source":"ambient"}');
    PERFORM cairn.play(cid,4,'delve','Search','{"action":"search","target":"Window"}');
    UPDATE cairn.dungeons SET pending='{"face":5,"name":"Erschöpfung","turn":1}',
      last_event='{"face":5,"name":"Erschöpfung","turn":1}' WHERE campaign_id=cid;
    FOREACH state IN ARRAY ARRAY['full','deprived','both','lit','dark','panic','unsafe'] LOOP
      BEGIN
        UPDATE cairn.fighters SET
          unit=unit||jsonb_build_object('hp',0,'max_hp',4,'deprived',state IN ('deprived','both'),
            'panicked',state='panic'),
          needs=CASE WHEN state IN ('deprived','both') THEN ARRAY['water'] ELSE '{}'::text[] END,
          pack_fatigue=CASE WHEN state IN ('full','both') THEN 10 ELSE 1 END
          WHERE campaign_id=cid;
        IF state='dark' THEN UPDATE cairn.dungeons SET light='dark' WHERE campaign_id=cid; END IF;
        s := cairn.turn(cid);
        IF state IN ('dark','panic','unsafe') THEN
          IF state<>'unsafe' AND s->>'next' LIKE '%"choice":"rest"%' THEN
            RAISE EXCEPTION 'offered impossible rest for %',state; END IF;
          BEGIN
            PERFORM cairn.play(cid,5,'resolve','Blocked',CASE WHEN state='unsafe' THEN
              pause||'{"safe":false}' ELSE pause END);
            RAISE SQLSTATE 'PB185' USING MESSAGE='accepted unsafe pause '||state;
          EXCEPTION WHEN raise_exception THEN NULL; END;
          IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'unsafe pause changed state'; END IF;
        ELSE
          IF s->>'next' NOT LIKE '%"choice":"rest"%' OR
             (s->>'next' LIKE '%ohne HP-Gewinn%') IS DISTINCT FROM (state<>'lit') THEN
            RAISE EXCEPTION 'misleading exhaustion prompt for %',state; END IF;
          z := cairn.play(cid,5,'resolve','Pause',pause);
          face := (z#>>'{result,detail,event,face}')::int;
          IF z IS DISTINCT FROM cairn.play(cid,5,'resolve','Pause',pause)
             OR (z @> '{"result":{"detail":{"choice":"rest","event":{"turn":2,"reasons":["reroll"]}}},
                "turn":{"version":6,"dungeon":{"turns":2}}}') IS NOT TRUE
             OR (face BETWEEN 1 AND 6) IS NOT TRUE
             OR z#>'{turn,dungeon,pending}' IS DISTINCT FROM
                (CASE WHEN face=6 THEN 'null'::jsonb ELSE z#>'{result,detail,event}' END)
             OR z#>'{turn,supplies}' IS DISTINCT FROM s->'supplies'
             OR z#>'{turn,pack,fatigue}' IS DISTINCT FROM s#>'{pack,fatigue}'
             OR z#>'{turn,pack,needs}' IS DISTINCT FROM s#>'{pack,needs}'
             OR z#>'{turn,clock}' IS DISTINCT FROM s->'clock'
             OR (z#>>'{turn,fighter,hp}')::int IS DISTINCT FROM (CASE WHEN state='lit' THEN 4 ELSE 0 END)
             OR z#>'{result,detail,hp_restored}' IS DISTINCT FROM z#>'{turn,fighter,hp}' THEN
            RAISE EXCEPTION 'wrong exhaustion pause for %',state; END IF;
        END IF;
        RAISE SQLSTATE 'PB186' USING MESSAGE='undo rest fixture';
      EXCEPTION WHEN SQLSTATE 'PB186' THEN NULL;
      END;
    END LOOP;
    RAISE SQLSTATE 'PB187' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PB187' THEN NULL;
  END;
END $$;

-- Every optional price and unit conversion. The same product can be
-- sold under two independent terms, without changing past event results.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; old_offer jsonb; listing jsonb; t record;
  guide jsonb := '{"npc":"ada","product":"supplies","quantity":2,"pricing":"guide"}';
  classic jsonb := '{"npc":"bert","product":"supplies","quantity":2}';
  buy_one jsonb := '{"npc":"ada","product":"supplies","quantity":1}';
BEGIN
  BEGIN
    IF (SELECT jsonb_object_agg(code,buy_price) FROM cairn.guide_prices) IS DISTINCT FROM
      '{"walking_staff":5,"wood_axe":10,"coil_rope":5,"storm_lamp":10,"supplies":10,
        "sword":10,"dagger":5,"bow":20,"halberd":20,"shield":10,"helmet":10,"gambeson":15,
        "brigandine":20,"gloves":20,"whistle":15,"cloak":15,"tent":20,"torch":5,
        "bandages":30,"waterskin":10}'::jsonb
       OR EXISTS(SELECT FROM cairn.guide_prices WHERE units_per_pack<>
                 CASE WHEN code='supplies' THEN 3 ELSE 1 END OR sell_price<>buy_price/2) THEN
      RAISE EXCEPTION 'wrong handbook prices'; END IF;
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Market","background":11}');
    -- Fix carried gear so the success case always has room for a
    -- second bundle. The full-pack rejection is exercised separately.
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data,'["torch"]') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Begin','{"hero":"Mara"}');
    UPDATE cairn.campaigns SET coins=20 WHERE id=cid;
    PERFORM cairn.play(cid,3,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
    PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,5,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
    PERFORM cairn.play(cid,6,'npc_add','Bert','{"key":"bert","name":"Bert","description":"Food","location":"a"}');
    old_offer := cairn.play(cid,7,'shop_offer','Meals',classic);
    IF old_offer#>'{result,detail}' IS DISTINCT FROM
       '{"npc_key":"bert","product_code":"supplies","quantity":2}'::jsonb THEN
      RAISE EXCEPTION 'changed legacy offer shape'; END IF;
    z := cairn.play(cid,8,'shop_offer','Bundles',guide);
    s := z->'turn';
    listing := cairn.economy_snapshot(cid)->'local_shop';
    IF z IS DISTINCT FROM cairn.play(cid,8,'shop_offer','Bundles',guide)
       OR (listing->0 @> '{"npc_key":"ada","buy_price":10,"sell_price":5,"pricing":"guide",
                            "units_per_pack":3,"quantity":2}') IS NOT TRUE
       OR (listing->1 @> '{"npc_key":"bert","buy_price":2,"sell_price":1,"quantity":2}') IS NOT TRUE
       OR (listing->1) ?| ARRAY['pricing','units_per_pack'] THEN
      RAISE EXCEPTION 'wrong concurrent offers %',listing; END IF;
    FOR t IN SELECT * FROM (VALUES
      ('buy',guide),('sell',guide),('buy',buy_one||'{"unit_price":1}'),
      ('shop_offer',guide||'{"pricing":null}'),('shop_offer',guide||'{"pricing":"half"}'),
      ('shop_offer',guide||'{"product":"sealed_parcel"}'),
      ('buy',buy_one||'{"quantity":3}'),('sell',buy_one||'{"quantity":2}')) v(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,9,t.kind,'Invalid',t.data);
        RAISE SQLSTATE 'PT181' USING MESSAGE='accepted invalid trade '||t.data;
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s OR cairn.economy_snapshot(cid)->'local_shop' IS DISTINCT FROM listing THEN
        RAISE EXCEPTION 'failed trade changed stock or balances'; END IF;
    END LOOP;
    BEGIN
      PERFORM cairn.play(cid,9,'shop_offer','Reprice',guide-'pricing');
      RAISE SQLSTATE 'PT181' USING MESSAGE='replaced an existing offer';
    EXCEPTION WHEN unique_violation THEN NULL; END;
    BEGIN
      UPDATE cairn.campaigns SET coins=9 WHERE id=cid;
      PERFORM cairn.play(cid,9,'buy','Unaffordable',buy_one);
      RAISE SQLSTATE 'PT181' USING MESSAGE='bought a bundle without enough funds';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    BEGIN
      UPDATE cairn.fighters SET pack_fatigue=10-(SELECT item_slots FROM cairn.carry_state WHERE id=cid)
        WHERE campaign_id=cid;
      PERFORM cairn.play(cid,9,'buy','Too heavy',buy_one);
      RAISE SQLSTATE 'PT181' USING MESSAGE='overfilled the backpack';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z := cairn.play(cid,9,'buy','One bundle',buy_one);
    IF z IS DISTINCT FROM cairn.play(cid,9,'buy','One bundle',buy_one)
       OR (z @> '{"turn":{"coins":10,"supplies":6,"pack":{"ration_slots":2}},
                  "result":{"detail":{"quantity":1,"stock":1,"unit_price":10,"units_per_pack":3}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong purchase or replay'; END IF;
    z := cairn.play(cid,10,'sell','One bundle',buy_one);
    IF z IS DISTINCT FROM cairn.play(cid,10,'sell','One bundle',buy_one)
       OR (z @> '{"turn":{"coins":15,"supplies":3,"pack":{"ration_slots":1}},
                  "result":{"detail":{"stock":2,"unit_price":5}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong sale or replay'; END IF;
    z := cairn.play(cid,11,'buy','Two meals',classic);
    IF (z @> '{"turn":{"coins":11,"supplies":5},"result":{"detail":{"stock":0,"unit_price":2}}}') IS NOT TRUE
       OR cairn.play(cid,7,'shop_offer','Meals',classic)->'result' IS DISTINCT FROM old_offer->'result'
       OR cairn.turn(cid) IS DISTINCT FROM z->'turn' THEN
      RAISE EXCEPTION 'legacy offer or old replay changed'; END IF;
    RAISE SQLSTATE 'PT182' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PT182' THEN NULL;
  END;
END $$;

-- Non-food items must still use single units at the handbook price.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb;
  rope jsonb := '{"npc":"ada","product":"coil_rope","quantity":2}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Equipment","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.campaigns SET coins=10 WHERE id=cid;
    PERFORM cairn.play(cid,2,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
    PERFORM cairn.play(cid,3,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,4,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Ropes","location":"a"}');
    PERFORM cairn.play(cid,5,'shop_offer','Ropes',rope||'{"pricing":"guide"}');
    z := cairn.play(cid,6,'buy','Two ropes',rope);
    IF (z @> '{"turn":{"coins":0,"supplies":4,"inventory":[{"code":"coil_rope","quantity":2}]},
       "result":{"detail":{"stock":0,"unit_price":5,"units_per_pack":1}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong handbook item transfer'; END IF;
    z := cairn.play(cid,7,'sell','Two ropes',rope);
    IF (z @> '{"turn":{"coins":4,"supplies":4},"result":{"detail":{"unit_price":2,"stock":2}}}') IS NOT TRUE
       OR z#>'{turn,inventory}' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'wrong sale of handbook gear'; END IF;
    RAISE SQLSTATE 'PT183' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PT183' THEN NULL;
  END;
END $$;

-- Map drops are not available after leaving a point. Both voluntary
-- and forced drops in transit preserve their leg and watch number.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; bad jsonb;
  item jsonb := '{"key":"mind"}'; recovered jsonb := '{"key":"mind","found":true}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Book","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','A','{"key":"a","name":"Farm","description":"Mill"}');
    PERFORM cairn.play(cid,3,'location_add','B','{"key":"b","name":"Ford","description":"Water"}');
    PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,5,'link_add','Road','{"from":"a","to":"b"}');
    PERFORM cairn.play(cid,6,'magic_find','Book','{"key":"mind","code":"read_mind"}');
    PERFORM cairn.play(cid,7,'magic_find','Other','{"key":"other","code":"read_mind"}');
    PERFORM cairn.play(cid,8,'magic_drop','Leave at the farm','{"key":"other"}');
    PERFORM cairn.play(cid,9,'wilderness','Road','{"season":"spring"}');
    PERFORM cairn.play(cid,10,'route','On foot','{"to":"b","path":"road","terrain":"easy","distance":"medium"}');
    UPDATE cairn.weather_days SET data=cairn.weather_result('spring',1,false) WHERE campaign_id=cid;
    PERFORM cairn.play(cid,11,'watch','March','{"action":"travel"}');
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,12,'wild_event','Birds');
    BEGIN
      UPDATE cairn.fighters SET pack_fatigue=9 WHERE campaign_id=cid;
      PERFORM cairn.play(cid,13,'exhaust','Tired');
      z := cairn.play(cid,14,'release','Drop book','{"magic":"mind"}');
      IF z#>>'{result,detail,site}' IS DISTINCT FROM '@a/b/1' OR
        (SELECT dropped_at FROM cairn.magic_items WHERE campaign_id=cid AND key='mind') IS DISTINCT FROM '@a/b/1' THEN
        RAISE EXCEPTION 'forced loss returned to farm'; END IF;
      RAISE SQLSTATE 'PD181' USING MESSAGE='undo loss';
    EXCEPTION WHEN SQLSTATE 'PD181' THEN NULL; END;
    z := cairn.play(cid,13,'magic_drop','At the oak',item);
    s := z->'turn';
    IF z#>>'{result,site}' IS DISTINCT FROM '@a/b/1' OR z IS DISTINCT FROM cairn.play(cid,13,'magic_drop','At the oak',item)
       OR NOT cairn.same_leg('@a/b/1','@b/a/3') OR cairn.same_leg('@a/b/1','@a/c/1') THEN
      RAISE EXCEPTION 'wrong site, reverse direction or replay'; END IF;
    FOR bad IN SELECT value FROM jsonb_array_elements('[
      {"key":"mind"},{"key":"other"},{"key":"other","found":true},{"key":"mind","found":"true"}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,14,'magic_pickup','Wrong',bad);
        RAISE SQLSTATE 'PD182' USING MESSAGE='accepted invalid retrieval';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'lost book moved'; END IF;
    END LOOP;
    BEGIN
      PERFORM cairn.play(cid,14,'watch','Arrive','{"action":"travel"}');
      UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
      PERFORM cairn.play(cid,15,'wild_event','Birds');
      BEGIN
        PERFORM cairn.play(cid,16,'magic_pickup','Not here',recovered);
        RAISE SQLSTATE 'PD182' USING MESSAGE='picked up a roadside item at destination';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      RAISE SQLSTATE 'PD183' USING MESSAGE='undo arrival';
    EXCEPTION WHEN SQLSTATE 'PD183' THEN NULL; END;
    z := cairn.play(cid,14,'magic_pickup','Found at tree',recovered);
    IF z IS DISTINCT FROM cairn.play(cid,14,'magic_pickup','Found at tree',recovered)
        OR z#>>'{turn,magic,0,key}' IS DISTINCT FROM 'mind' THEN RAISE EXCEPTION 'missing book'; END IF;
    RAISE SQLSTATE 'PD184' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PD184' THEN NULL; END;
END $$;

-- Warden and player see the limits of automatic initiative and item use.
DO $$
DECLARE cid uuid := gen_random_uuid(); z jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Cues","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    z := cairn.play(cid,2,'take','Herb','{"item":"kit_milchblume","quantity":1}');
    IF z#>>'{turn,next}' NOT LIKE '%powers.options%' OR cairn.play_help('kampf') NOT LIKE '%Quecksilber%'
      OR cairn.play_help('gegner') NOT LIKE '%Quecksilber%' OR cairn.play_help('fläche') NOT LIKE '%reload%'
      OR cairn.play_help('ereignis') NOT LIKE '%Mangel%' OR cairn.play_help('handel') NOT LIKE '%guide_prices%' THEN
      RAISE EXCEPTION 'incomplete help'; END IF;
    RAISE SQLSTATE 'PD185' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PD185' THEN NULL; END;
END $$;

-- An explicit hero target is equivalent to leaving the assignment out.
-- The War background allows only the opening bow shot to affect an area.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb;
  shot jsonb := '{"target":"a","blast":["b"],"targets":{"a":"@","b":"@"}}';
  foes jsonb := '{"name":"Robbers","targets":{"b":"@"},"members":{
    "a":{"name":"A","hp":30,"str":10,"wil":9,"armor":0,"die":4},
    "b":{"name":"B","hp":30,"str":10,"wil":9,"armor":0,"die":4}}}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"War","background":7}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||jsonb_build_object(
      'stories',cairn.origin_plan(7,1,1,true)->'stories','questions','[]'::jsonb),'["kit_eibenbogen"]')
      WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Confirm','{"hero":"Eva"}');
    UPDATE cairn.fighters SET unit=unit||'{"hp":30,"max_hp":30}' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,3,'equip','Bow','{"weapon":"kit_eibenbogen"}');
    PERFORM cairn.play(cid,4,'fight','Road',foes);
    UPDATE cairn.fighters SET foe=jsonb_set(foe,'{round}','1') WHERE campaign_id=cid;
    z := cairn.play(cid,5,'attack','First',shot);
    s := z->'turn';
    IF z IS DISTINCT FROM cairn.play(cid,5,'attack','First',shot)
      OR (z#>'{result,counters,@,dice}' ?& ARRAY['a','b']) IS NOT TRUE
      OR (z#>'{result,attacks}' ?& ARRAY['a','b']) IS NOT TRUE THEN RAISE EXCEPTION 'missing explicit hero volley'; END IF;
    BEGIN
      PERFORM cairn.play(cid,6,'attack','Too late',shot);
      RAISE SQLSTATE 'PD186' USING MESSAGE='war blast after first round';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'invalid shot changed state'; END IF;
    RAISE SQLSTATE 'PD187' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PD187' THEN NULL; END;
END $$;

-- Roll the hero's die separately for each affected foe, pool support
-- only on its declared target, and spend one use for the whole attack.
DO $$
DECLARE
  cid uuid; sample record; k text; z jsonb; s jsonb; hit jsonb; bad jsonb;
  face int; high int; net int; stock_left int;
  foe jsonb := '{"name":"Scout","hp":90,"str":11,"wil":9,"armor":2,"die":4}';
  shot jsonb := '{"target":"a","blast":["b","c"],"support":{"ida":"b"}}';
BEGIN
  BEGIN
    FOR sample IN SELECT * FROM (VALUES
      ('kit_sprengkugel',12,1),('kit_feuereier',8,6),
      ('kit_beutel_feuersamen',8,4),('kit_samenbomben',6,3)
    ) f(code,sides,uses) LOOP
      cid := gen_random_uuid();
      PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Blast","background":17}');
      UPDATE cairn.character_origins SET data=cairn.prepare_kit(data,jsonb_build_array(sample.code))
        WHERE campaign_id=cid;
      PERFORM cairn.play(cid,2,'finish','Set out','{"hero":"Eva"}');
      UPDATE cairn.fighters SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
      UPDATE cairn.campaigns SET coins=5 WHERE id=cid;
      PERFORM cairn.play(cid,3,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
      PERFORM cairn.play(cid,4,'equip','Draw',jsonb_build_object('weapon',sample.code));
      s := cairn.play(cid,5,'fight','Scouts',jsonb_build_object('name','Scouts','members',
        jsonb_build_object('a',foe,'b',foe,'c',foe,'d',foe)))->'turn';
      FOR bad IN SELECT value FROM jsonb_array_elements('[
         [],["a"],["b","b"],["b","missing"],[1],["c",null],null,{"b":true},"b"]') LOOP
        BEGIN
          PERFORM cairn.play(cid,6,'attack','Invalid area',shot||jsonb_build_object('blast',bad));
          RAISE SQLSTATE 'PB181' USING MESSAGE='accepted invalid blast area';
        EXCEPTION WHEN raise_exception THEN NULL; END;
        IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'invalid area changed state'; END IF;
      END LOOP;
      z := cairn.play(cid,6,'attack','Throw',shot);
      SELECT coalesce(sum(remaining),0) INTO stock_left FROM cairn.power_stock
        WHERE campaign_id=cid AND item=sample.code;
      IF z IS DISTINCT FROM cairn.play(cid,6,'attack','Throw',shot)
         OR (z#>>'{result,spent,weapon,remaining}')::int IS DISTINCT FROM sample.uses-1
         OR stock_left<>sample.uses-1
         OR (z#>'{turn,fighter,gear}' ? 'weapon') IS DISTINCT FROM (sample.uses>1)
         OR z#>'{result,attacks}' ? 'd'
         OR z#>'{turn,foe,members,d}' IS DISTINCT FROM s#>'{foe,members,d}'
         OR (z#>'{result,counters,@,dice}' ?& ARRAY['a','b','c','d']) IS NOT TRUE
         OR (z#>>'{turn,foe,round}')::int IS DISTINCT FROM (s#>>'{foe,round}')::int+1 THEN
        RAISE EXCEPTION 'wrong expenditure, range or reply for %',sample.code; END IF;
      FOREACH k IN ARRAY ARRAY['a','b','c'] LOOP
        hit := z#>ARRAY['result','attacks',k];
        face := (hit#>>'{dice,@,0}')::int;
        high := greatest(face,(hit#>>'{dice,ida,0}')::int);
        net := greatest(0,high-2);
        IF jsonb_array_length(hit#>'{dice,@}') IS DISTINCT FROM 1
           OR (face BETWEEN 1 AND sample.sides) IS NOT TRUE
           OR (hit->'dice' ? 'ida') IS DISTINCT FROM (k='b')
           OR (hit->>'damage')::int IS DISTINCT FROM high OR (hit->>'net')::int IS DISTINCT FROM net
           OR (z#>>ARRAY['turn','foe','members',k,'hp'])::int IS DISTINCT FROM 90-net THEN
          RAISE EXCEPTION 'wrong damage pool for % at %',sample.code,k; END IF;
      END LOOP;
      IF sample.uses=1 THEN
        BEGIN
          PERFORM cairn.play(cid,7,'attack','Empty hands',shot);
          RAISE SQLSTATE 'PB181' USING MESSAGE='unarmed blast accepted';
        EXCEPTION WHEN raise_exception THEN NULL; END;
        IF cairn.turn(cid) IS DISTINCT FROM z->'turn' THEN RAISE EXCEPTION 'free blast changed state'; END IF;
      END IF;
    END LOOP;
    RAISE SQLSTATE 'PB182' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PB182' THEN NULL;
  END;
END $$;

-- The blunderbuss remains equipped. Even a single-target follow-up
-- shot requires an entire reload round with one enemy volley.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; bad jsonb;
  shot jsonb := '{"target":"a","blast":["b"]}';
  foes jsonb := '{"name":"Guards","members":{
    "a":{"name":"A","hp":90,"str":10,"wil":9,"armor":0,"die":4},
    "b":{"name":"B","hp":90,"str":10,"wil":9,"armor":0,"die":4}}}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Powder","background":17}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data,'["kit_donnerbuchse"]') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Set out','{"hero":"Eva"}');
    UPDATE cairn.fighters SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,3,'equip','Draw','{"weapon":"kit_donnerbuchse"}');
    PERFORM cairn.play(cid,4,'fight','Guards',foes);
    z := cairn.play(cid,5,'attack','Fire',shot);
    s := z->'turn';
    IF z IS DISTINCT FROM cairn.play(cid,5,'attack','Fire',shot)
       OR s#>'{fighter,reload}' IS DISTINCT FROM 'true'::jsonb
       OR s#>>'{fighter,gear,weapon}' IS DISTINCT FROM 'kit_donnerbuchse'
       OR (z#>'{result,attacks}' ?& ARRAY['a','b']) IS NOT TRUE THEN
      RAISE EXCEPTION 'blunderbuss did not require a reload'; END IF;
    FOREACH bad IN ARRAY ARRAY[shot,shot-'blast'] LOOP
      BEGIN
        PERFORM cairn.play(cid,6,'attack','Empty gun',bad);
        RAISE SQLSTATE 'PB183' USING MESSAGE='fired without reloading';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'empty shot changed state'; END IF;
    END LOOP;
    z := cairn.play(cid,6,'reload','Reload');
    IF z IS DISTINCT FROM cairn.play(cid,6,'reload','Reload')
       OR z#>'{turn,fighter,reload}'='true'::jsonb
       OR z#>'{turn,foe,members}' IS DISTINCT FROM s#>'{foe,members}'
       OR (z#>'{result,counters,@,dice}' ?& ARRAY['a','b']) IS NOT TRUE
       OR (z#>>'{turn,foe,round}')::int IS DISTINCT FROM (s#>>'{foe,round}')::int+1
       OR (z#>>'{turn,fighter,hp}')::int IS DISTINCT FROM
          (s#>>'{fighter,hp}')::int-(z#>>'{result,counters,@,net}')::int THEN
      RAISE EXCEPTION 'reload did not consume exactly one action'; END IF;
    z := cairn.play(cid,7,'attack','Second shot',shot);
    IF z#>'{turn,fighter,reload}' IS DISTINCT FROM 'true'::jsonb
       OR (z#>'{result,attacks}' ?& ARRAY['a','b']) IS NOT TRUE THEN
      RAISE EXCEPTION 'cannot fire again after reload'; END IF;
    RAISE SQLSTATE 'PB184' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PB184' THEN NULL;
  END;
END $$;
