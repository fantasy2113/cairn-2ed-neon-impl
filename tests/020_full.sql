DO $$
BEGIN
  IF (SELECT api_version FROM cairn.instant_start)<>20 OR (SELECT api_version FROM cairn.start_context)<>20 THEN
    RAISE EXCEPTION 'expected API 20'; END IF;
END $$;

-- Player's Guide pp. 12–13, 23. Deterministic kit and bond fixtures.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'abenteuer','Wood','{"name":"Heart","background":2,"difficulty":"mittel"}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||
      jsonb_build_object('stories',cairn.origin_plan(2,5,1,true)->'stories',
       'bonds','[{"face":10},{"face":15}]'::jsonb,'questions','[]'::jsonb),
       '["kit_schelmgeist","chainmail","gambeson","kit_sturmsamenextrakt"]') WHERE campaign_id=cid;
    s:=cairn.play(cid,2,'finish','Start','{"hero":"Mara"}')->'turn';
    IF (s @> '{"fighter":{"gear":{},"armor":1,"stone_since":0}}') IS NOT TRUE THEN RAISE EXCEPTION 'missing skin or stone'; END IF;
    s:=cairn.play(cid,3,'equip','Metal','{"body":"chainmail"}')->'turn';
    IF s#>>'{fighter,armor}' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'skin under metal'; END IF;
    s:=cairn.play(cid,4,'equip','Cloth','{"body":"gambeson"}')->'turn';
    IF s#>>'{fighter,armor}' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'skin + cloth'; END IF;
    z:=cairn.play(cid,5,'exhaust','First effort');
    IF (z @> '{"result":{"outcome":"spirit_absorbed"},"turn":{"pack":{"fatigue":0},"fighter":{"spirit_day":1,"spirit_at":6}}}') IS NOT TRUE
       OR z IS DISTINCT FROM cairn.play(cid,5,'exhaust','First effort') THEN RAISE EXCEPTION 'first effort or retry'; END IF;
    s:=cairn.play(cid,6,'exhaust','Second effort')->'turn';
    IF s#>>'{pack,fatigue}' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'spirit reused'; END IF;
    UPDATE cairn.campaigns SET elapsed_hours=16 WHERE id=cid;
    z:=cairn.play(cid,7,'power','Sprint','{"key":"kit_sturmsamenextrakt"}');
    IF (z @> '{"turn":{"pack":{"fatigue":2},"fighter":{"spirit_day":2,"spirit_at":8}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'double charge and reset'; END IF;
    UPDATE cairn.campaigns SET elapsed_hours=719 WHERE id=cid;
    s:=cairn.play(cid,8,'scene','Before')->'turn';
    IF s#>>'{fighter,extra_load}' IS DISTINCT FROM '0' THEN RAISE EXCEPTION 'early growth'; END IF;
    UPDATE cairn.fighters SET pack_fatigue=10-(SELECT item_slots+coin_slots FROM cairn.carry_state WHERE id=cid)
      WHERE campaign_id=cid;
    UPDATE cairn.campaigns SET elapsed_hours=720 WHERE id=cid;
    z:=cairn.play(cid,9,'scene','After');
    IF (z @> '{"turn":{"pack":{"used":10,"pending":true},"fighter":{"release_bound":true,"load_due":1}}}') IS NOT TRUE
      THEN RAISE EXCEPTION 'missing weight choice %',z#>'{turn,pack}'; END IF;
    s:=cairn.play(cid,10,'release','Lose chainmail','{"item":"chainmail"}')->'turn';
    IF s#>>'{pack,fatigue}' IS DISTINCT FROM z#>>'{turn,pack,fatigue}'
       OR (s @> '{"pack":{"used":9,"pending":false},"fighter":{"extra_load":1}}') IS NOT TRUE
      THEN RAISE EXCEPTION 'extra load mistaken for fatigue'; END IF;
    BEGIN
      PERFORM cairn.play(cid,11,'settle_debt','No');
      RAISE SQLSTATE 'PH200' USING MESSAGE='missing consent accepted';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z:=cairn.play(cid,11,'settle_debt','Debt fulfilled','{"fulfilled":true}');
    IF z IS DISTINCT FROM cairn.play(cid,11,'settle_debt','Debt fulfilled','{"fulfilled":true}')
       OR (z @> '{"turn":{"pack":{"used":8},"fighter":{"extra_load":0,"debt_paid":12}}}') IS NOT TRUE
       OR cairn.stone_rescue(cid,(z#>'{turn,fighter}')||'{"status":"dead"}') ->>'status' IS DISTINCT FROM 'dead' THEN
      RAISE EXCEPTION 'stone curse persists after settlement'; END IF;
    RAISE SQLSTATE 'PH201' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PH201' THEN NULL; END;
END $$;

-- First lethal trap, emergency care and debt resolution. Non-combat
-- injuries bypass HP and the Everbloom Band. Legacy health stays intact.
DO $$
DECLARE cid uuid:=gen_random_uuid(); z jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'abenteuer','Wood','{"name":"Spirit","background":11,"difficulty":"hart"}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||'{"bonds":[{"face":15}]}','["torch"]')
      WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
    PERFORM cairn.play(cid,3,'enter','Cellar','{"room":"Flur"}');
    UPDATE cairn.fighters SET unit=unit||'{"str":1}'::jsonb WHERE campaign_id=cid;
    z:=cairn.play(cid,4,'trap','Pit','{"attribute":"str","trigger":"certain","die":4}');
    IF (z @> '{"turn":{"status":"critical","health":6,"fighter":{"hp":0,"str":1,"stone_saved":true}}}') IS NOT TRUE
      THEN RAISE EXCEPTION 'unprotected trap %',z#>'{turn,fighter}'; END IF;
    z:=cairn.play(cid,5,'aid','Help','{"treated":true}');
    IF z#>>'{turn,status}' IS DISTINCT FROM 'active' OR z#>'{turn,fighter}' ? 'stone_saved' THEN RAISE EXCEPTION 'failed treatment'; END IF;
    PERFORM cairn.play(cid,6,'settle_debt','Settled','{"fulfilled":true}');
    z:=cairn.play(cid,7,'trap','Pit','{"attribute":"str","trigger":"certain","die":4}');
    IF z#>>'{turn,status}' IS DISTINCT FROM 'dead' THEN RAISE EXCEPTION 'heart incorrectly still active'; END IF;
    RAISE SQLSTATE 'PH202' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PH202' THEN NULL; END;
END $$;

-- Player's Guide pp. 22, 62 and 66. Field medicine is rejected before use.
DO $$
DECLARE cid uuid:=gen_random_uuid(); z jsonb; s jsonb; n int;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Aid","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Leech','{"item":"kit_blutegel","quantity":1}');
    UPDATE cairn.fighters SET unit=unit||'{"str":6,"max_str":10}'::jsonb WHERE campaign_id=cid;
    s:=cairn.play(cid,3,'deprive','Thirst','{"need":"water"}')->'turn';
    BEGIN
      PERFORM cairn.play(cid,4,'power','Leech','{"key":"kit_blutegel"}');
      RAISE SQLSTATE 'PH200' USING MESSAGE='healing while deprived';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM NOT LIKE 'resolve deprivation%' THEN RAISE; END IF;
    END;
    IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'consumed medicine despite rejection'; END IF;
    PERFORM cairn.play(cid,4,'relieve','Water','{"need":"water"}');
    z:=cairn.play(cid,5,'power','Leech','{"key":"kit_blutegel"}');
    IF z#>>'{turn,fighter,str}' IS DISTINCT FROM '7' THEN RAISE EXCEPTION 'missing healing'; END IF;
    FOREACH n IN ARRAY ARRAY[8,10] LOOP
      z:=cairn.take_scar('{"wil":1,"max_wil":1,"scars":[],"_quick":true}',n);
      IF z#>>'{scar,wil_save,automatic}' IS DISTINCT FROM 'kit_quecksilber'
         OR z#>'{scar,wil_save}' ? 'roll' OR (z#>>'{unit,max_wil}')::int<2 THEN RAISE EXCEPTION 'quicksilver scar'; END IF;
    END LOOP;
    RAISE SQLSTATE 'PH203' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PH203' THEN NULL; END;
END $$;

-- Player's Guide p. 31. Exercise the real failed save and the first
-- counterattack with a circlet. A passing natural save leaves it intact.
DO $$
DECLARE cid uuid:=gen_random_uuid(); z jsonb; f jsonb:='{"name":"Guard","hp":90,"str":9,"wil":9,"armor":1,"die":4}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Band","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Band','{"item":"kit_immerbluhender_stirnreif","quantity":1}');
    UPDATE cairn.fighters SET unit=unit||'{"str":5,"max_str":5,"dex":1,"hp":0}'::jsonb WHERE campaign_id=cid;
    FOR attempt IN 1..60 LOOP
      BEGIN
        z:=cairn.play(cid,3,'fight','Opening',f);
        IF z#>>'{result,band_consumed}' IS DISTINCT FROM 'true' THEN
          RAISE SQLSTATE 'PH204' USING MESSAGE='retry'; END IF;
        IF z IS DISTINCT FROM cairn.play(cid,3,'fight','Opening',f)
           OR (z @> '{"result":{"counter":{"critical_save":{"success":true,"rolled_success":false}}},"turn":{"status":"active"}}') IS NOT TRUE
           OR (z#>>'{turn,fighter,str}')::int>=5 OR z#>'{turn,fighter}' ?| ARRAY['_quick','_spent_band','_band']
           OR EXISTS(SELECT FROM cairn.inventory WHERE campaign_id=cid AND item_code='kit_immerbluhender_stirnreif') THEN
          RAISE EXCEPTION 'circlet resolution or replay'; END IF;
        EXIT;
      EXCEPTION WHEN SQLSTATE 'PH204' THEN
        IF attempt=60 THEN RAISE EXCEPTION 'failed to exercise the band'; END IF;
      END;
    END LOOP;
    RAISE SQLSTATE 'PH205' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PH205' THEN NULL; END;
END $$;

-- Every product in the printed marketplace must have an available action.
-- Inventory goods go through ordinary offers with campaign-local stock.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb; r record; v int:=5; offer jsonb;
BEGIN
 BEGIN
  IF (SELECT jsonb_object_agg(category,n) FROM (SELECT category,count(*) n FROM cairn.handbook_market GROUP BY 1) m)
     IS DISTINCT FROM '{"weapon":15,"armor":6,"gear":47,"hireling":12,"service":4,"transport":6,"provisions":2}'::jsonb
     OR (SELECT count(DISTINCT code) FROM cairn.handbook_market)<>92
     OR EXISTS(SELECT FROM cairn.handbook_market m JOIN cairn.guide_prices g USING(code) WHERE m.buy_price<>g.buy_price) THEN
    RAISE EXCEPTION 'incomplete handbook market'; END IF;
  PERFORM cairn.play(cid,-1,'start','Market','{"name":"Market test","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,3,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,4,'npc_add','Merchant','{"key":"ada","name":"Ada","description":"Trade","location":"a"}');
  UPDATE cairn.campaigns SET coins=999 WHERE id=cid;
  FOR r IN SELECT * FROM cairn.handbook_market WHERE action='shop_offer' ORDER BY code LOOP
    offer:=jsonb_build_object('npc','ada','product',r.code,'quantity',1);
    z:=cairn.play(cid,v,'shop_offer','Offer',offer||'{"pricing":"guide"}');
    IF (z#>>'{result,detail,buy_price}')::int IS DISTINCT FROM r.buy_price THEN
      RAISE EXCEPTION 'wrong handbook price %',r.code; END IF;
    v:=v+1;
    IF r.code IN ('chainmail','plate','kit_armbrust','kit_kompass','chalk','animal_feed','spear','kit_olkanne') THEN
      s:=cairn.turn(cid);
      z:=cairn.play(cid,v,'buy','Buy',offer);
      IF z IS DISTINCT FROM cairn.play(cid,v,'buy','Buy',offer)
         OR (z#>>'{turn,coins}')::int IS DISTINCT FROM (s->>'coins')::int-r.buy_price
         OR NOT (z#>'{turn,inventory}' @> jsonb_build_array(jsonb_build_object('code',r.code,'quantity',1)))
         OR (SELECT quantity FROM cairn.market_offers WHERE campaign_id=cid AND product_code=r.code)<>0 THEN
        RAISE EXCEPTION 'wrong buy %',r.code; END IF;
      v:=v+1;
      z:=cairn.play(cid,v,'sell','Sell',offer);
      IF z#>'{turn,inventory}' IS DISTINCT FROM s->'inventory'
         OR (z#>>'{turn,coins}')::int IS DISTINCT FROM (s->>'coins')::int-r.buy_price+r.sell_price THEN
        RAISE EXCEPTION 'wrong sell %',r.code; END IF;
      v:=v+1;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM cairn.market_offers WHERE campaign_id=cid)<>70
     OR NOT (cairn.economy_snapshot(cid)->'local_shop' @> '[{"product_code":"chainmail","buy_price":40,"quantity":1,"pricing":"guide","units_per_pack":1}]') THEN
    RAISE EXCEPTION 'missing inventory or offer details'; END IF;
  RAISE SQLSTATE 'PM201' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PM201' THEN NULL;
 END;
END $$;

-- Distinct vehicle loads, hand use and capacity, failure atomicity,
-- service payments and old command replay after retiring the owner.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb; first_cart jsonb;
  cart jsonb:='{"key":"c","product":"cart","confirm":true}';
  load jsonb:='{"key":"c","item":"coil_rope","quantity":4}';
  rec record;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Yard','{"name":"Cart","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET coins=410 WHERE id=cid;
  first_cart:=cairn.play(cid,2,'vehicle','Cart',cart);
  PERFORM cairn.play(cid,3,'vehicle','Wagon','{"key":"w","product":"wagon","confirm":true}');
  PERFORM cairn.play(cid,4,'take','Ropes','{"item":"coil_rope","quantity":5}');
  PERFORM cairn.play(cid,5,'take','Sword','{"item":"sword","quantity":1}');
  s:=cairn.play(cid,6,'load_vehicle','Load',load)->'turn';
  IF (s @> '{"vehicles":{"c":{"capacity":4,"used":4},"w":{"capacity":8}},"coins":180,"pack":{"used":3}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'cart load or price %',s; END IF;
  BEGIN
    PERFORM cairn.play(cid,7,'load_vehicle','Too much',load||'{"quantity":1}');
    RAISE SQLSTATE 'PM200' USING MESSAGE='overloaded a cart';
  EXCEPTION WHEN raise_exception THEN NULL; END;
  s:=cairn.play(cid,7,'pull_cart','Pull','{"key":"c","pull":true}')->'turn';
  IF s#>>'{pack,used}' IS DISTINCT FROM '5' THEN RAISE EXCEPTION 'cart slots'; END IF;
  FOR rec IN SELECT * FROM (VALUES
    ('equip','{"weapon":"sword"}'::jsonb),
    ('unload_vehicle',load||'{"quantity":5}'),
    ('vehicle','{"key":"w2","product":"wagon","confirm":true}'),
    ('service','{"product":"passage","confirm":false}')
  ) x(kind,data) LOOP
    BEGIN
      PERFORM cairn.play(cid,8,rec.kind,'Invalid',rec.data);
      RAISE SQLSTATE 'PM200' USING MESSAGE='invalid vehicle operation accepted';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'failed vehicle command mutated state'; END IF;
  END LOOP;
  PERFORM cairn.play(cid,8,'pull_cart','Park','{"key":"c","pull":false}');
  PERFORM cairn.play(cid,9,'equip','Wield','{"weapon":"sword"}');
  PERFORM cairn.play(cid,10,'unload_vehicle','Get ropes',load);
  z:=cairn.play(cid,11,'service','Passage','{"product":"passage","confirm":true}');
  IF (z->'turn' @> '{"vehicles":{"c":{"used":0}},"coins":170,"pack":{"used":7}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'unloading or service fee'; END IF;
  s:=cairn.play(cid,12,'retire','New hero','{"name":"Ben","vigor":1,"finesse":1,"insight":0}')->'turn';
  IF s->'vehicles' IS DISTINCT FROM '{}'::jsonb OR
     (cairn.play(cid,2,'vehicle','Cart',cart)->'result') IS DISTINCT FROM first_cart->'result' THEN
    RAISE EXCEPTION 'vehicle ownership leaked or old purchase repeated'; END IF;
  RAISE SQLSTATE 'PM202' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PM202' THEN NULL;
 END;
END $$;

-- Existing and new vehicle-granting origins plus service, lodging and feed.
DO $$
DECLARE
  cid uuid; bg int; z jsonb; s jsonb;
BEGIN
 BEGIN
  FOREACH bg IN ARRAY ARRAY[4,16] LOOP
    cid:=gen_random_uuid();
    PERFORM cairn.play(cid,-1,'begin','Road',jsonb_build_object('name','Wagon','background',bg));
    -- Force the burial wagon roll before confirmation and standardise
    -- starter load. The actual finish action grants the vehicle once.
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(jsonb_set(data-'market','{stories,0,face}','4')||'{"questions":[],"answers":[]}'::jsonb,'["torch"]')
      WHERE campaign_id=cid;
    s:=cairn.play(cid,2,'finish','Start','{"hero":"Mara"}')->'turn';
    IF bg=4 THEN
      IF (s @> '{"vehicles":{"burial":{"capacity":6}},"party":{"donkey":{"capacity":4}}}') IS NOT TRUE THEN
        RAISE EXCEPTION 'missing funeral wagon'; END IF;
      s:=cairn.play(cid,3,'saddle','Pull','{"key":"donkey","mode":"wagon"}')->'turn';
      IF s#>>'{party,donkey,capacity}' IS DISTINCT FROM '2' OR s#>>'{vehicles,burial,capacity}' IS DISTINCT FROM '6' THEN
        RAISE EXCEPTION 'donkey and wagon must have separate capacity'; END IF;
    ELSIF s#>>'{vehicles,cart,capacity}' IS DISTINCT FROM '4' THEN RAISE EXCEPTION 'missing cart'; END IF;
  END LOOP;
  cid:=gen_random_uuid();
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Stay","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET coins=250 WHERE id=cid;
  PERFORM cairn.play(cid,2,'mount','Mule','{"key":"pony","role":"mule","name":"Flint"}');
  PERFORM cairn.play(cid,3,'hire','Guide','{"key":"ida","role":"local_guide","name":"Ida","days":2}');
  PERFORM cairn.play(cid,4,'take','Feed','{"item":"animal_feed","quantity":1}');
  s:=cairn.turn(cid);
  BEGIN
    PERFORM cairn.play(cid,5,'camp','Bad stay','{"safe_rest":true,"feed":["board:ida","stable:pony"],"room":"room"}');
    RAISE SQLSTATE 'PM200' USING MESSAGE='single room paid for two';
  EXCEPTION WHEN raise_exception THEN NULL; END;
  IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'lodging side effects'; END IF;
  z:=cairn.play(cid,5,'camp','Inn','{"safe_rest":true,"room":"private","feed":["board:ida","stable:pony"]}');
  IF z#>>'{turn,coins}' IS DISTINCT FROM '170' OR z#>'{turn,supplies}' IS DISTINCT FROM s->'supplies'
     OR z#>>'{result,detail,paid}' IS DISTINCT FROM '40' THEN RAISE EXCEPTION 'incorrect board fee or meals'; END IF;
  z:=cairn.play(cid,6,'camp','Night','{"safe_rest":true,"room":"room","feed":["ida","fodder:pony"]}');
  IF z#>>'{turn,coins}' IS DISTINCT FROM '160' OR z#>>'{turn,powers,options,animal_feed,uses}' IS DISTINCT FROM '2'
     OR (z#>>'{turn,supplies}')::int IS DISTINCT FROM (s->>'supplies')::int-1 THEN
     RAISE EXCEPTION 'incorrect feed consumption %',z->'result'; END IF;
  UPDATE cairn.fighters SET unit=jsonb_set(unit,'{str}','1') WHERE campaign_id=cid;
  z:=cairn.play(cid,7,'care','Physician','{"supplied_healer":true,"medical":true}');
  IF z#>>'{turn,coins}' IS DISTINCT FROM '110' OR z#>>'{result,paid}' IS DISTINCT FROM '50'
     OR z#>'{turn,fighter,str}' IS DISTINCT FROM z#>'{turn,fighter,max_str}' THEN RAISE EXCEPTION 'medical fee or cure'; END IF;
  PERFORM cairn.play(cid,8,'vehicle','Cart','{"key":"c","product":"cart","confirm":true}');
  BEGIN
    PERFORM cairn.play(cid,9,'load_vehicle','Open sack','{"key":"c","item":"animal_feed","quantity":1}');
    RAISE SQLSTATE 'PM200' USING MESSAGE='opened animal feed transferred';
  EXCEPTION WHEN raise_exception THEN NULL; END;
  PERFORM cairn.play(cid,9,'take','Feed','{"item":"animal_feed","quantity":1}');
  s:=cairn.play(cid,10,'load_vehicle','Fresh sack','{"key":"c","item":"animal_feed","quantity":1}')->'turn';
  IF s#>>'{powers,options,animal_feed,uses}' IS DISTINCT FROM '2'
     OR s#>>'{vehicles,c,used}' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'opened package duplicated'; END IF;
  RAISE SQLSTATE 'PM203' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PM203' THEN NULL;
 END;
END $$;

-- Single formation, multiple targets on both sides, a free maneuver and a custom spell.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb;
  foe jsonb:='{"name":"Pikes","str":15,"wil":6,"hp":99,"armor":1,"die":4,"detachment":true,"area":["@","ida"]}';
  team jsonb:='{"name":"Coven","members":{"a":{"name":"A","hp":90,"str":20,"wil":9,"armor":1,"die":6,"blast":true},
      "b":{"name":"B","hp":90,"str":20,"wil":9,"armor":1,"die":8,"detachment":true}},"targets":{"a":["@","ida"]}}';
  cast_data jsonb:='{"key":"mist","aloud":true,"risk":"none","blast_area":{"die":8,"foes":["a","b"],"party":["@","ida"]},"targets":{"a":["@","ida"]}}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Battle","hero":"Mara","difficulty":"leicht"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'hire','Guide','{"role":"local_guide","key":"ida","name":"Ida","days":1}');
  PERFORM cairn.play(cid,3,'magic_find','Scroll','{"form":"scroll","key":"mist","name":"Mist","effect":"Blast"}');
  PERFORM cairn.play(cid,4,'take','Sword','{"item":"sword","quantity":1}');
  PERFORM cairn.play(cid,5,'equip','Sword','{"weapon":"sword"}');
  UPDATE cairn.fighters SET unit=unit||'{"hp":99,"max_hp":99,"dex":12}' WHERE campaign_id=cid;
  UPDATE cairn.allies SET unit=unit||'{"hp":99,"max_hp":99}' WHERE campaign_id=cid;
  BEGIN
    z:=cairn.play(cid,6,'fight','Ranks',foe);
    z:=cairn.play(cid,7,'attack','Blade','{"area":["@","ida"]}');
    IF z#>>'{result,attack,mode}' IS DISTINCT FROM 'impaired' OR (z#>>'{result,attack,dice,0}')::int>4
       OR z#>>'{result,counters,ida,modes,foe}' IS DISTINCT FROM 'enhanced'
       OR z#>>'{result,counters,@,modes,foe}' IS DISTINCT FROM 'enhanced'
       OR z IS DISTINCT FROM cairn.play(cid,7,'attack','Blade','{"area":["@","ida"]}') THEN
      RAISE EXCEPTION 'formation dice or retry %',z->'result'; END IF;
    z:=cairn.play(cid,8,'maneuver','Leap','{"attribute":"dex","counter_mode":"impaired"}');
    IF z#>>'{result,maneuver,roll}' IS NULL OR z#>>'{result,counters,@,modes,foe}' IS DISTINCT FROM 'impaired' THEN
      RAISE EXCEPTION 'maneuver risk or cover'; END IF;
    RAISE SQLSTATE 'PB201' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PB201' THEN NULL; END;
  PERFORM cairn.play(cid,6,'equip','Empty','{}');
  PERFORM cairn.play(cid,7,'fight','Meet',team);
  z:=cairn.play(cid,8,'cast','Mist',cast_data);
  IF z#>>'{result,area,hits,a,net}' IS NULL OR z#>>'{result,area,hits,b,net}' IS NULL
    OR z#>>'{result,area,party,ida,highest}' IS NULL OR z#>>'{result,area,party,@,highest}' IS NULL
    OR z#>>'{result,counters,@,dice,b,0}' IS NULL OR z#>>'{result,counters,ida,dice,a,0}' IS NULL
    OR z IS DISTINCT FROM cairn.play(cid,8,'cast','Mist',cast_data) THEN RAISE EXCEPTION 'spell area %',z->'result'; END IF;
  s:=cairn.combat_damage((foe-'area')||'{"hp":0,"str":1,"status":"ready"}',6,'foe');
  IF s->>'detachment' IS DISTINCT FROM 'dead' THEN RAISE EXCEPTION 'not destroyed'; END IF;
  RAISE SQLSTATE 'PB202' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PB202' THEN NULL; END;
END $$;

-- Contact with blood powers exactly one subsequent attack. A rejected
-- roll or replay never consumes the charge. One STR and no HP makes
-- the first hit fatal without depending on the random damage die.
DO $$
DECLARE
  cid uuid; z jsonb; s jsonb; sample record; shot jsonb;
  weak jsonb:='{"name":"Scout","hp":0,"str":1,"wil":10,"armor":0,"die":4}';
  strong jsonb:='{"name":"Giant","hp":99,"str":15,"wil":10,"armor":0,"die":4}';
  team jsonb:=jsonb_build_object('name','Giants','members',jsonb_build_object('a',strong,'b',strong));
BEGIN
 BEGIN
  FOR sample IN SELECT * FROM (VALUES
    ('kit_blutiges_knochenmesser','knife_ready'),
    ('kit_blutrebenpeitsche','vine_ready')) t(code,flag) LOOP
    cid:=gen_random_uuid();
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Charge","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Weapon',jsonb_build_object('item',sample.code,'quantity',1));
    PERFORM cairn.play(cid,3,'equip','Wield',jsonb_build_object('weapon',sample.code));
    UPDATE cairn.fighters SET unit=unit||'{"hp":99,"max_hp":99}' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,4,'fight','Scout',weak);
    z:=cairn.play(cid,5,'attack','Draw blood');
    IF z#>>ARRAY['turn','fighter',sample.flag] IS DISTINCT FROM 'true'
       OR z#>>'{result,final_foe,status}' IS DISTINCT FROM 'dead' OR z->'result' ? 'counter'
       OR z IS DISTINCT FROM cairn.play(cid,5,'attack','Draw blood') THEN
      RAISE EXCEPTION 'missing charge for %',sample.code; END IF;
    IF sample.flag='knife_ready' THEN
      s:=cairn.play(cid,6,'fight','Giant',strong)->'turn';
      shot:='{}';
    ELSE
      s:=cairn.play(cid,6,'fight','Giants',team)->'turn';
      shot:='{"target":"a","blast":["b"],"exposed":["@"]}';
    END IF;
    BEGIN
      PERFORM cairn.play(cid,7,'attack','Invalid mode',shot||'{"mode":"invalid"}');
      RAISE SQLSTATE 'PX200' USING MESSAGE='invalid charge attack accepted';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'lost charge on rejection'; END IF;
    z:=cairn.play(cid,7,'attack','Use charge',shot);
    IF z IS DISTINCT FROM cairn.play(cid,7,'attack','Use charge',shot)
       OR z->'turn'->'fighter' ? sample.flag THEN RAISE EXCEPTION 'charge retained'; END IF;
    IF sample.flag='knife_ready' THEN
      IF z#>>'{result,attack,mode}' IS DISTINCT FROM 'enhanced' OR
        cairn.play(cid,8,'attack','Normal')#>>'{result,attack,mode}' IS DISTINCT FROM 'normal' THEN
        RAISE EXCEPTION 'knife must enhance exactly one attack'; END IF;
    ELSE
      IF (z#>'{result,attacks}' ?& ARRAY['a','b']) IS NOT TRUE OR
         ((z#>>'{result,exposed,@,highest}')::int BETWEEN 1 AND 8) IS NOT TRUE THEN
        RAISE EXCEPTION 'whip must reach both foes and exposed allies'; END IF;
      BEGIN
        PERFORM cairn.play(cid,8,'attack','No blast',shot-'exposed');
        RAISE SQLSTATE 'PX200' USING MESSAGE='whip retained blast';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM z->'turn' THEN RAISE EXCEPTION 'failed blast mutated state'; END IF;
    END IF;
  END LOOP;
  RAISE SQLSTATE 'PX201' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PX201' THEN NULL;
 END;
END $$;

-- A war bow only has blast on the opening shot. Quicksilver ensures
-- initiative. Two enemy areas overlap on the hero and the same guide.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb; miss jsonb; dst text; hit jsonb; high int;
  strong jsonb:='{"name":"Giant","hp":99,"str":15,"wil":10,"armor":0,"die":6}';
  team jsonb:=jsonb_build_object('name','Giants','members',jsonb_build_object(
     'a',strong||'{"blast":true}','b',strong||'{"detachment":true}','c',strong));
  shot jsonb:='{"target":"a","blast":["b"],"targets":{"a":["@","ida"],"b":["ida","@"],"c":"ida"}}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'begin','Road','{"name":"War bow","background":7}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit(jsonb_set(data-'market','{stories,0,face}','1')
    ||'{"questions":[],"answers":[]}'::jsonb,'["kit_eibenbogen","kit_quecksilber"]') WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
  UPDATE cairn.campaigns SET coins=20 WHERE id=cid;
  PERFORM cairn.play(cid,3,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
  PERFORM cairn.play(cid,4,'power','Drink','{"key":"kit_quecksilber"}');
  PERFORM cairn.play(cid,5,'equip','Bow','{"weapon":"kit_eibenbogen"}');
  UPDATE cairn.fighters SET unit=unit||'{"hp":99,"max_hp":99}' WHERE campaign_id=cid;
  UPDATE cairn.allies SET unit=unit||'{"hp":99,"max_hp":99,"armor":0}' WHERE campaign_id=cid;
  s:=cairn.play(cid,6,'fight','Giants',team)->'turn';
  FOR miss IN SELECT value FROM jsonb_array_elements('[
      {"a":[]},{"b":["ida","ida"]},{"b":["missing"]},{"c":["@","ida"]},
      {"a":[1]},{"a":[null]},{"a":{"ida":true}},{"missing":"@"}]') LOOP
    BEGIN
      PERFORM cairn.play(cid,7,'attack','Invalid targets',shot||jsonb_build_object('targets',miss));
      RAISE SQLSTATE 'PX200' USING MESSAGE='invalid counter area accepted';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid target spent opening shot'; END IF;
  END LOOP;
  z:=cairn.play(cid,7,'attack','Opening shot',shot);
  IF (z#>'{result,attacks}' ?& ARRAY['a','b']) IS NOT TRUE OR z#>'{result,attacks}' ? 'c'
     OR z#>>'{turn,foe,round}' IS DISTINCT FROM '2' OR z IS DISTINCT FROM cairn.play(cid,7,'attack','Opening shot',shot) THEN
    RAISE EXCEPTION 'war bow opening shot'; END IF;
  FOREACH dst IN ARRAY ARRAY['@','ida'] LOOP
    hit:=z#>ARRAY['result','counters',dst];
    high:=greatest((hit#>>'{dice,a,0}')::int,(hit#>>'{dice,b,0}')::int,(hit#>>'{dice,c,0}')::int);
    IF (hit->'dice' ?& ARRAY['a','b']) IS NOT TRUE OR (hit->'dice' ? 'c') IS DISTINCT FROM (dst='ida')
       OR hit#>>'{modes,b}' IS DISTINCT FROM 'enhanced' OR hit#>>'{modes,a}' IS DISTINCT FROM 'normal'
       OR (hit->>'highest')::int IS DISTINCT FROM high OR (hit->>'hp_loss')::int IS DISTINCT FROM high
       OR (CASE dst WHEN '@' THEN z#>>'{turn,fighter,hp}' ELSE z#>>'{turn,party,ida,unit,hp}' END)::int IS DISTINCT FROM 99-high THEN
      RAISE EXCEPTION 'overlapping enemy areas for % %',dst,hit; END IF;
  END LOOP;
  BEGIN
    PERFORM cairn.play(cid,8,'attack','Too late',shot);
    RAISE SQLSTATE 'PX200' USING MESSAGE='opening bow blast repeated';
  EXCEPTION WHEN raise_exception THEN NULL; END;
  IF z->'turn' IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'failed bow attack mutated state'; END IF;
  z:=cairn.play(cid,8,'maneuver','Cover','{"counter_mode":"impaired","attribute":"wil"}');
  IF z#>>'{result,maneuver,automatic}' IS DISTINCT FROM 'kit_quecksilber'
     OR z#>'{result,counters,@,modes}' IS DISTINCT FROM '{"a":"impaired","b":"impaired","c":"impaired"}'::jsonb THEN
    RAISE EXCEPTION 'cover or automatic will check ignored'; END IF;
  RAISE SQLSTATE 'PX202' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PX202' THEN NULL;
 END;
END $$;

-- A target of the hero's own blast can still be hit by a later
-- counterattack. Apply damage to the updated ally and skip a dead ally.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb; fragile boolean; hp int;
  strong jsonb:='{"name":"Giant","hp":99,"str":15,"wil":10,"armor":0,"die":4}';
  shot jsonb:='{"exposed":["ida"],"counter_target":"ida"}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Exposed","hero":"Mara","difficulty":"leicht"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
  PERFORM cairn.play(cid,3,'take','Bombs','{"item":"kit_samenbomben","quantity":1}');
  PERFORM cairn.play(cid,4,'equip','Wield','{"weapon":"kit_samenbomben"}');
  UPDATE cairn.fighters SET unit=unit||'{"hp":99,"max_hp":99}' WHERE campaign_id=cid;
  PERFORM cairn.play(cid,5,'fight','Giant',strong);
  FOREACH fragile IN ARRAY ARRAY[false,true] LOOP
    BEGIN
      UPDATE cairn.allies SET unit=unit||CASE WHEN fragile THEN '{"hp":0,"str":1,"armor":0}'::jsonb
        ELSE '{"hp":99,"max_hp":99,"armor":0}'::jsonb END WHERE campaign_id=cid;
      z:=cairn.play(cid,6,'attack','Exposed guide',shot);
      s:=z#>'{turn,party,ida,unit}';
      IF z IS DISTINCT FROM cairn.play(cid,6,'attack','Exposed guide',shot)
         OR z#>>'{result,spent,weapon,remaining}' IS DISTINCT FROM '2'
         OR z#>>'{result,exposed,ida,damage}' IS NULL THEN RAISE EXCEPTION 'blast stock or retry'; END IF;
      IF fragile THEN
        IF s->>'status' IS DISTINCT FROM 'dead' OR z#>>'{result,counter,target}'='ida' THEN
          RAISE EXCEPTION 'counter targeted a dead ally'; END IF;
      ELSE
        hp:=99-(z#>>'{result,exposed,ida,hp_loss}')::int-(z#>>'{result,counter,hp_loss}')::int;
        IF z#>>'{result,counter,target}' IS DISTINCT FROM 'ida' OR (s->>'hp')::int IS DISTINCT FROM hp THEN
          RAISE EXCEPTION 'counter forgot blast damage on ally. expected %, got %',hp,s->>'hp'; END IF;
      END IF;
      RAISE SQLSTATE 'PX203' USING MESSAGE='rollback';
    EXCEPTION WHEN SQLSTATE 'PX203' THEN NULL; END;
  END LOOP;
  RAISE SQLSTATE 'PX204' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PX204' THEN NULL;
 END;
END $$;

-- A malformed area, a missing target or a predefined non-area spell
-- must fail before any lasting charge or turn changes. One valid scroll
-- can destroy a lone one-STR detachment without an enemy response.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb; miss jsonb;
  foe jsonb:='{"name":"Rabble","hp":0,"str":1,"wil":10,"armor":0,"die":4,"detachment":true}';
  spell jsonb:='{"key":"hail","aloud":true,"risk":"none","blast_area":{"die":4,"foes":["@"]}}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Hail","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'magic_find','Scroll','{"form":"scroll","key":"hail","name":"Hail","effect":"Blast"}');
  PERFORM cairn.play(cid,3,'magic_find','Scroll','{"key":"eye","code":"arcane_eye"}');
  UPDATE cairn.fighters SET unit=unit||'{"hp":99,"max_hp":99}' WHERE campaign_id=cid;
  s:=cairn.play(cid,4,'fight','Ranks',foe)->'turn';
  FOR miss IN SELECT value FROM jsonb_array_elements('[
      {"key":"eye"},{"blast_area":{"die":4}},{"blast_area":{"die":4,"foes":["@","@"]}},
      {"blast_area":{"die":4,"foes":["missing"]}},{"blast_area":{"die":4,"party":["@","@"]}},
      {"blast_area":{"die":20,"foes":["@"]}},{"blast_area":{"die":4,"party":["missing"]}},
      {"blast_area":{"die":4,"party":[null]}},{"blast_area":{"die":4,"foes":[]}},
      {"blast_area":{"die":"4","foes":["@"]}},{"blast_area":{"die":4,"foes":"@"}},
      {"blast_area":null},{"area":["@","@"]},{"area":["missing"]}]') LOOP
    BEGIN
      PERFORM cairn.play(cid,5,'cast','Invalid area',spell||miss);
      RAISE SQLSTATE 'PX200' USING MESSAGE='invalid spell area accepted';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid spell changed state'; END IF;
  END LOOP;
  z:=cairn.play(cid,5,'cast','Hail',spell);
  IF z IS DISTINCT FROM cairn.play(cid,5,'cast','Hail',spell) OR z->'result' ?| ARRAY['counter','counters']
     OR z#>>'{result,area,hits,@,detachment}' IS DISTINCT FROM 'dead'
     OR z#>>'{result,final_foe,status}' IS DISTINCT FROM 'dead'
     OR (SELECT status FROM cairn.magic_items WHERE campaign_id=cid AND key='hail') IS DISTINCT FROM 'spent' THEN
    RAISE EXCEPTION 'fatal scroll, response or consumption'; END IF;
  RAISE SQLSTATE 'PX205' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PX205' THEN NULL;
 END;
END $$;

-- Player's Guide pp. 43, 65. Deterministic vows on the current hero only.
DO $$
DECLARE cid uuid; z jsonb; s jsonb; d jsonb; loss int;
BEGIN
  BEGIN
    FOR n IN 1..6 LOOP
      cid:=gen_random_uuid();
      PERFORM cairn.play(cid,-1,'abenteuer','Wood','{"name":"Order","background":12,"difficulty":"mittel"}');
      d:=cairn.origin_plan(12,1,n,true);
      UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||
        jsonb_build_object('stories',d->'stories','questions',d->'questions','bonds','[]'::jsonb,
          'answers',CASE WHEN n IN (1,4) THEN '["Klingen"]'::jsonb ELSE '[]'::jsonb END),d->'codes')
        WHERE campaign_id=cid;
      PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
      UPDATE cairn.fighters SET unit=unit||'{"str":18,"max_str":18,"wil":18,"max_wil":18}' WHERE campaign_id=cid;
      s:=cairn.play(cid,3,'exhaust','Effort')->'turn';
      IF n=5 AND s#>>'{powers,options,charity,ready}' IS DISTINCT FROM 'true'
        THEN RAISE EXCEPTION 'missing original charity'; END IF;
      BEGIN
        PERFORM cairn.play(cid,4,'break_vow','No consent');
        RAISE SQLSTATE 'PG200' USING MESSAGE='vow broken without consent';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      z:=cairn.play(cid,4,'break_vow','Consent','{"confirm":true}');
      IF z IS DISTINCT FROM cairn.play(cid,4,'break_vow','Consent','{"confirm":true}')
         OR (z#>>'{turn,fighter,broken_vow}')::int IS DISTINCT FROM n
         OR (z#>>'{result,vow}')::int IS DISTINCT FROM n THEN RAISE EXCEPTION 'vow % or replay %',n,z->'result'; END IF;
      loss:=(z#>>'{result,damage}')::int;
      IF n IN (1,3) THEN
        IF (loss BETWEEN 1 AND CASE n WHEN 1 THEN 4 ELSE 6 END) IS NOT TRUE
          OR (z#>>'{turn,fighter,wil}')::int IS DISTINCT FROM 18-loss THEN RAISE EXCEPTION 'vow % WIL',n; END IF;
      ELSIF n=2 THEN
        IF (loss BETWEEN 1 AND 12) IS NOT TRUE OR (z#>>'{turn,fighter,str}')::int IS DISTINCT FROM 18-loss
          OR NOT EXISTS(SELECT FROM cairn.magic_items WHERE campaign_id=cid AND code='disassemble' AND status='destroyed')
          THEN RAISE EXCEPTION 'poverty book or STR'; END IF;
      ELSIF n=4 THEN
        IF lower(z#>>'{result,forbidden}') IS DISTINCT FROM 'klingen' THEN RAISE EXCEPTION 'weapon type lost'; END IF;
      ELSIF n=5 THEN
        IF (z#>>'{turn,pack,used}')::int IS DISTINCT FROM (s#>>'{pack,used}')::int+1
          OR z#>>'{turn,powers,options,charity,ready}'='true' THEN RAISE EXCEPTION 'charity or slot retained'; END IF;
        BEGIN
          PERFORM cairn.play(cid,5,'power','Charity','{"key":"charity"}');
          RAISE SQLSTATE 'PG200' USING MESSAGE='charity after vow broken';
        EXCEPTION WHEN raise_exception THEN NULL; END;
      ELSIF z#>>'{turn,status}' IS DISTINCT FROM 'dead' THEN RAISE EXCEPTION 'survived broken valor'; END IF;
      BEGIN
        PERFORM cairn.play(cid,5,'break_vow','Again','{"confirm":true}');
        RAISE SQLSTATE 'PG200' USING MESSAGE='vow broken twice';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    RAISE SQLSTATE 'PG201' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PG201' THEN NULL; END;
END $$;

-- Non-combat damage, pain band, treatment and Herbology (pp. 49, 65, 82).
DO $$
DECLARE cid uuid:=gen_random_uuid(); z jsonb; s jsonb;
  recipe jsonb:='{"ingredients":"Three bitter herbs","safe":true,"spent":true}';
  ring jsonb:='{"ally":"ida","confirm":true}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Test","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'hire','Guide','{"role":"local_guide","key":"ida","name":"Ida","days":1}');
    PERFORM cairn.play(cid,3,'take','Ring','{"item":"kit_schmerzring","quantity":1}');
    UPDATE cairn.fighters SET unit=unit||'{"hp":6,"max_hp":6,"str":13,"max_str":13,"dex":15,"max_dex":15}' WHERE campaign_id=cid;
    UPDATE cairn.allies SET unit=unit||'{"str":5,"max_str":8}' WHERE campaign_id=cid AND key='ida';
    BEGIN
      PERFORM cairn.play(cid,4,'harm','Ambiguous','{"attribute":"str","amount":2,"die":4}');
      RAISE SQLSTATE 'PG200' USING MESSAGE='fixed and rolled harm';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z:=cairn.play(cid,4,'harm','Cut','{"attribute":"str","amount":1}');
    IF (z @> '{"turn":{"health":6,"fighter":{"str":12,"hp":6}}}') IS NOT TRUE
      OR z IS DISTINCT FROM cairn.play(cid,4,'harm','Cut','{"attribute":"str","amount":1}') THEN
      RAISE EXCEPTION 'attribute damage or replay'; END IF;
    BEGIN
      UPDATE cairn.allies SET unit=unit||'{"deprived":true}' WHERE campaign_id=cid AND key='ida';
      PERFORM cairn.play(cid,5,'pain_band','Deprived ally',ring);
      RAISE SQLSTATE 'PG200' USING MESSAGE='ring healed deprived ally';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM NOT LIKE 'resolve deprivation%' THEN RAISE; END IF;
    END;
    BEGIN
      UPDATE cairn.fighters SET unit=unit||'{"str":8,"deprived":true}' WHERE campaign_id=cid;
      PERFORM cairn.play(cid,5,'pain_band','Deprived hero',ring);
      RAISE SQLSTATE 'PG200' USING MESSAGE='ring healed deprived hero';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM NOT LIKE 'resolve deprivation%' THEN RAISE; END IF;
    END;
    z:=cairn.play(cid,5,'pain_band','Exchange',ring);
    IF (z @> '{"turn":{"fighter":{"str":10,"ring_spent":true}},"result":{"hero_wounds":3,"ally_wounds":1}}') IS NOT TRUE
      OR NOT EXISTS(SELECT FROM cairn.allies WHERE campaign_id=cid AND key='ida' AND unit->>'str'='7')
      OR z IS DISTINCT FROM cairn.play(cid,5,'pain_band','Exchange',ring) THEN RAISE EXCEPTION 'ring exchange'; END IF;
    BEGIN
      PERFORM cairn.play(cid,6,'pain_band','Again',ring);
      RAISE SQLSTATE 'PG200' USING MESSAGE='ring used twice';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    BEGIN
      PERFORM cairn.play(cid,6,'pain_band','Recharge','{"recharge":true,"confirm":true}');
      RAISE SQLSTATE 'PG200' USING MESSAGE='recharge while wounded';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    UPDATE cairn.fighters SET unit=unit||'{"str":13}' WHERE campaign_id=cid;
    s:=cairn.play(cid,6,'pain_band','Recharge','{"recharge":true,"confirm":true}')->'turn';
    IF s->'fighter' ? 'ring_spent' OR (s @> '{"fighter":{"str":12,"max_str":12}}') IS NOT TRUE
      THEN RAISE EXCEPTION 'permanent recharge cost'; END IF;
    BEGIN
      PERFORM cairn.play(cid,7,'herbology','Untrained',recipe);
      RAISE SQLSTATE 'PG200' USING MESSAGE='salve without training';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    INSERT INTO cairn.learned(campaign_id,generation,key,description) VALUES(cid,1,'herbology','Healing Salve');
    BEGIN
      PERFORM cairn.play(cid,7,'herbology','No ingredients',recipe-'ingredients');
      RAISE SQLSTATE 'PG200' USING MESSAGE='salve without ingredients';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z:=cairn.play(cid,7,'herbology','Mix',recipe);
    IF z IS DISTINCT FROM cairn.play(cid,7,'herbology','Mix',recipe) OR
      z#>>'{turn,powers,options,kit_heilsalbe,uses}' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'herbology yield'; END IF;
    PERFORM cairn.play(cid,8,'harm','Wound','{"attribute":"str","amount":4}');
    z:=cairn.play(cid,9,'power','Apply','{"key":"kit_heilsalbe"}');
    IF ((z#>>'{turn,fighter,str}')::int BETWEEN 9 AND 12) IS NOT TRUE
      OR EXISTS(SELECT FROM cairn.inventory WHERE campaign_id=cid AND item_code='kit_heilsalbe')
      THEN RAISE EXCEPTION 'healing salve use'; END IF;
    z:=cairn.play(cid,10,'harm','Frost','{"attribute":"dex","die":6}');
    IF ((z#>>'{result,damage}')::int BETWEEN 1 AND 6) IS NOT TRUE OR
      (z#>>'{turn,fighter,dex}')::int IS DISTINCT FROM 15-(z#>>'{result,damage}')::int
      OR z IS DISTINCT FROM cairn.play(cid,10,'harm','Frost','{"attribute":"dex","die":6}')
      THEN RAISE EXCEPTION 'rolled noncombat damage'; END IF;
    z:=cairn.play(cid,11,'harm','Fall','{"attribute":"str","amount":20}');
    IF z#>>'{turn,status}' IS DISTINCT FROM 'dead' THEN RAISE EXCEPTION 'survived zero STR'; END IF;
    RAISE SQLSTATE 'PG202' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PG202' THEN NULL; END;
END $$;

-- Fieldwarden werewolf (p. 30). Quicksilver makes return and initiative
-- deterministic. Check the first surviving target, bite and normal claws.
DO $$
DECLARE cid uuid:=gen_random_uuid(); z jsonb; s jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'abenteuer','Wood','{"name":"Moon","background":6,"difficulty":"mittel"}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||
      jsonb_build_object('stories',cairn.origin_plan(6,5,4,true)->'stories',
       'bonds','[]'::jsonb,'questions','[]'::jsonb),
       '["kit_quecksilber","sword"]') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
    PERFORM cairn.play(cid,3,'power','Mercury','{"key":"kit_quecksilber"}');
    UPDATE cairn.fighters SET unit=unit||'{"hp":6,"max_hp":6,"str":11,"max_str":12,"dex":10,"max_dex":10,"wil":9,"max_wil":9}'
      WHERE campaign_id=cid;
    BEGIN
      PERFORM cairn.play(cid,4,'shift','False profile','{"confirm":true,"wolf":{"hp":1,"str":5,"dex":4,"die":4}}');
      RAISE SQLSTATE 'PG200' USING MESSAGE='changed werewolf scores';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z:=cairn.play(cid,4,'shift','Transform','{"confirm":true}');
    IF (z @> '{"turn":{"fighter":{"form":"werewolf","str":14,"max_str":15,"hp":8,"dex":14,"wil":9,"die":6,"second_die":6}}}') IS NOT TRUE
      OR z IS DISTINCT FROM cairn.play(cid,4,'shift','Transform','{"confirm":true}') THEN RAISE EXCEPTION 'wolf profile or replay'; END IF;
    BEGIN
      PERFORM cairn.play(cid,5,'equip','Blade','{"weapon":"sword"}');
      RAISE SQLSTATE 'PG200' USING MESSAGE='equipped while transformed';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    BEGIN
      PERFORM cairn.play(cid,5,'fight','Prey','{"name":"Guard","hp":90,"str":10,"wil":9,"armor":1,"die":4}');
      z:=cairn.play(cid,6,'attack','Bite','{"bite":true}');
      IF z#>>'{result,bite}' IS DISTINCT FROM 'true'
        OR z#>>'{result,infection_saves,@,success}' IS NULL
        OR jsonb_array_length(z#>'{result,attack,dice}') IS DISTINCT FROM 1
        OR ((z#>>'{result,attack,dice,0}')::int BETWEEN 1 AND 8) IS NOT TRUE
        OR (z @> '{"turn":{"fighter":{"die":6,"second_die":6}}}') IS NOT TRUE
        OR z IS DISTINCT FROM cairn.play(cid,6,'attack','Bite','{"bite":true}')
        THEN RAISE EXCEPTION 'bite, infection or replay %',z->'result'; END IF;
      z:=cairn.play(cid,7,'attack','Claws');
      IF z#>>'{result,bite}' IS DISTINCT FROM 'false'
        OR z#>'{result,infection_saves}' IS DISTINCT FROM '{}'::jsonb
        OR jsonb_array_length(z#>'{result,attack,dice}') IS DISTINCT FROM 2
        OR (z#>>'{result,attack,dice,0}')::int>6 OR (z#>>'{result,attack,dice,1}')::int>6
        THEN RAISE EXCEPTION 'claws or repeat save %',z->'result'; END IF;
      RAISE SQLSTATE 'PG203' USING MESSAGE='rollback';
    EXCEPTION WHEN SQLSTATE 'PG203' THEN NULL; END;
    PERFORM cairn.play(cid,5,'harm','Briars','{"attribute":"str","amount":2}');
    z:=cairn.play(cid,6,'shift','Human','{"confirm":true}');
    IF z#>>'{result,return_save,automatic}' IS DISTINCT FROM 'kit_quecksilber'
      OR z#>'{turn,fighter}' ?| ARRAY['human','form']
      OR (z @> '{"turn":{"fighter":{"hp":6,"str":9,"max_str":12,"dex":10,"wil":9,"die":4,"second_die":0}}}') IS NOT TRUE
      THEN RAISE EXCEPTION 'return lost injury or form %',z->'result'; END IF;
    BEGIN
      PERFORM cairn.play(cid,7,'shift','Twice','{"confirm":true}');
      RAISE SQLSTATE 'PG200' USING MESSAGE='shifted twice in one day';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    RAISE SQLSTATE 'PG204' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PG204' THEN NULL; END;
END $$;

-- Hexenbane, order of Canaas (p. 42). Keep the agreed profile, require
-- the chain to come back, and never allow rerolling the wolf profile.
DO $$
DECLARE cid uuid:=gen_random_uuid(); z jsonb;
  profile jsonb:='{"confirm":true,"wolf":{"str":10,"dex":11,"hp":4,"die":6}}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'abenteuer','Wood','{"name":"Wolf","background":12,"difficulty":"mittel"}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||
      jsonb_build_object('stories',cairn.origin_plan(12,5,3,true)->'stories',
       'bonds','[]'::jsonb,'questions','[]'::jsonb),
       '["kit_quecksilberkette"]') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
    BEGIN
      PERFORM cairn.play(cid,3,'shift','No profile','{"confirm":true}');
      RAISE SQLSTATE 'PG200' USING MESSAGE='invented stats for Canaas';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z:=cairn.play(cid,3,'shift','Wolf',profile);
    IF (z @> '{"turn":{"fighter":{"form":"wolf","str":10,"dex":11,"hp":4,"die":6}}}') IS NOT TRUE
      THEN RAISE EXCEPTION 'Canaas profile'; END IF;
    BEGIN
      DELETE FROM cairn.inventory WHERE campaign_id=cid AND item_code='kit_quecksilberkette';
      PERFORM cairn.play(cid,4,'shift','Chain missing','{"confirm":true}');
      RAISE SQLSTATE 'PG200' USING MESSAGE='returned without chain';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM NOT LIKE 'quicksilver chain needed%' THEN RAISE; END IF;
    END;
    z:=cairn.play(cid,4,'shift','Human','{"confirm":true}');
    IF z#>'{turn,fighter}' ? 'form' OR z#>>'{result,return_save,success}' IS DISTINCT FROM 'true'
      THEN RAISE EXCEPTION 'Canaas return'; END IF;
    UPDATE cairn.campaigns SET elapsed_hours=16 WHERE id=cid;
    BEGIN
      PERFORM cairn.play(cid,5,'shift','New profile',profile);
      RAISE SQLSTATE 'PG200' USING MESSAGE='changed agreed scores';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z:=cairn.play(cid,5,'shift','Wolf again','{"confirm":true}');
    IF (z @> '{"turn":{"fighter":{"form":"wolf","str":10,"dex":11,"hp":4,"die":6}}}') IS NOT TRUE
      THEN RAISE EXCEPTION 'profile forgotten'; END IF;
    RAISE SQLSTATE 'PG205' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PG205' THEN NULL; END;
END $$;

-- Confirmed origin choices, attack tags and learned abilities work together.
DO $$
DECLARE
  cid uuid; z jsonb; s jsonb; a jsonb; benefit int; skill int;
  strong jsonb:='{"name":"Sword","hp":90,"str":20,"wil":9,"die":8,"armor":1,"melee":true,"weapon_type":"Klingen"}';
  weak jsonb:='{"name":"Blade","hp":0,"str":1,"wil":6,"die":4,"armor":0}';
BEGIN
 BEGIN
  FOREACH benefit IN ARRAY ARRAY[1,3,4,6,0] LOOP
    cid:=gen_random_uuid();
    PERFORM cairn.play(cid,-1,'abenteuer','Wood','{"name":"Vows","background":12,"difficulty":"hart"}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||
       jsonb_build_object('stories',cairn.origin_plan(12,1,greatest(1,benefit),true)->'stories',
       'bonds','[]'::jsonb,'questions','[]'::jsonb),'["sword","kit_quecksilber"]') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Pledge','{"hero":"Mara"}');
    UPDATE cairn.character_origins SET data=data||'{"answers":["Klingen"]}' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,3,'equip','Blade','{"weapon":"sword"}');
    UPDATE cairn.fighters SET unit=unit||'{"hp":30,"max_hp":30}' WHERE campaign_id=cid;
    IF benefit=3 THEN
      IF cairn.play(cid,4,'influence','Charm')#>>'{result,influence,automatic}' IS DISTINCT FROM 'selflessness'
        THEN RAISE EXCEPTION 'influence not resisted'; END IF;
      CONTINUE;
    END IF;
    PERFORM cairn.play(cid,4,'power','Quick','{"key":"kit_quecksilber"}');
    IF benefit=0 THEN
      INSERT INTO cairn.learned VALUES(cid,1,'parry','Parry'),(cid,1,'weapon_sword','Sword');
      z:=cairn.play(cid,5,'fight','Sword',weak);
      skill:=(z#>>'{result,parry}')::int;
      IF (skill BETWEEN 1 AND 4) IS NOT TRUE OR (z#>>'{turn,fighter,max_hp}')::int IS DISTINCT FROM 30+skill
         THEN RAISE EXCEPTION 'missing parry %',z->'result'; END IF;
      z:=cairn.play(cid,6,'attack','Trained');
      IF z#>>'{result,attack,mode}' IS DISTINCT FROM 'enhanced' THEN RAISE EXCEPTION 'weapon training'; END IF;
      IF (SELECT unit?'parry_hp' OR unit->>'max_hp'<>'30' FROM cairn.fighters WHERE campaign_id=cid) THEN
        RAISE EXCEPTION 'temporary HP leaked'; END IF;
    ELSIF benefit=6 THEN
      PERFORM cairn.play(cid,5,'fight','Blade',weak);
      z:=cairn.play(cid,6,'attack','Valor');
      IF ((z#>>'{result,valor}')::int BETWEEN 1 AND 4) IS NOT TRUE
       OR z#>>'{turn,fighter,max_hp}' IS DISTINCT FROM '30' OR z#>'{turn,fighter}'?'valor_hp'
       THEN RAISE EXCEPTION 'valor or cap %',z->'result'; END IF;
    ELSE
      BEGIN
        PERFORM cairn.play(cid,5,'fight','Sword',strong);
        z:=cairn.play(cid,6,'attack','Strike');
        IF (benefit=1 AND z#>>'{result,counter,mode}' IS DISTINCT FROM 'impaired')
          OR (benefit=4 AND z#>>'{result,attack,mode}' IS DISTINCT FROM 'enhanced') THEN
          RAISE EXCEPTION 'missing weapon effect % %',benefit,z->'result'; END IF;
        RAISE SQLSTATE 'PG206' USING MESSAGE='rollback';
      EXCEPTION WHEN SQLSTATE 'PG206' THEN NULL; END;
      IF benefit=1 THEN
        PERFORM cairn.play(cid,5,'fight','Two',jsonb_build_object('name','Two','members',jsonb_build_object('a',strong,'b',strong-'weapon_type')));
        z:=cairn.play(cid,6,'maneuver','Dodge');
        IF z#>'{result,counters,@,modes}' IS DISTINCT FROM '{"a":"impaired","b":"normal"}'::jsonb THEN
          RAISE EXCEPTION 'honesty per foe %',z->'result'; END IF;
      ELSE
        PERFORM cairn.play(cid,5,'break_vow','Betrayal','{"confirm":true}');
        PERFORM cairn.play(cid,6,'fight','Sword',strong);
        BEGIN
          PERFORM cairn.play(cid,7,'attack','Forbidden blade');
          RAISE SQLSTATE 'PG200' USING MESSAGE='forbidden weapon used';
        EXCEPTION WHEN raise_exception THEN NULL; END;
      END IF;
    END IF;
  END LOOP;
  RAISE SQLSTATE 'PG207' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PG207' THEN NULL; END;
END $$;
-- Protect against the direct death / Critical Damage ambiguity and ensure
-- ash bow armor is temporary, even on a fully blocked roll of one.
DO $$
DECLARE cid uuid:=gen_random_uuid(); z jsonb; s jsonb; sample jsonb;
  foe jsonb:='{"status":"ready","melee":true,"die":4}';
  hero jsonb:='{"hp":9,"max_hp":9,"str":6,"dex":8,"wil":10,"armor":0,"gear":{"weapon":"kit_weieschenbogen"},"status":"ready","scars":[]}';
  c cairn.campaigns;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'abenteuer','Wood','{"name":"Two protections","background":6,"difficulty":"mittel"}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||
     jsonb_build_object('stories',cairn.origin_plan(6,5,6,true)->'stories',
       'bonds','[{"face":15}]'::jsonb,'questions','[]'::jsonb),'["kit_immerbluhender_stirnreif"]')
      WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Pledge','{"hero":"Mara"}');
  SELECT * INTO STRICT c FROM cairn.campaigns WHERE id=cid;
  s:=cairn.combat_damage(hero||'{"hp":6,"stone_since":0,"_band":true}',12,'hero');
  IF s?'critical_save' OR (cairn.stone_rescue(cid,s->'unit') @>
     '{"status":"critical","stone_saved":true,"str":1,"_band":true}') IS NOT TRUE THEN
    RAISE EXCEPTION 'a direct death must not consume a critical save'; END IF;
  FOR i IN 1..16 LOOP
    z:=cairn.area_volley(c,hero,jsonb_build_object('a',foe),'{}','normal');
    IF (z @> '{"unit":{"armor":0},"counters":{"@":{"guard":1,"armor":1}}}') IS NOT TRUE
      OR (z#>>'{unit,hp}')::int IS DISTINCT FROM 10-(z#>>'{counters,@,highest}')::int THEN
      RAISE EXCEPTION 'bow defense %',z; END IF;
  END LOOP;
  RAISE SQLSTATE 'PG208' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PG208' THEN NULL; END;
END $$;

-- Village supplies use one watch in the wild, even on a retry. Other
-- commerce and the regular clock remain independent of this charge.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb;
  buy_data jsonb:='{"npc":"ada","product":"supplies","quantity":1}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Market","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'camp','Rest','{"safe_rest":true}');
    PERFORM cairn.play(cid,3,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
    PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,5,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
    PERFORM cairn.play(cid,6,'loot_register','Purse','{"key":"cache","coins":20,"supplies":0,"quantity":0}');
    PERFORM cairn.play(cid,7,'loot_claim','Purse','{"key":"cache"}');
    PERFORM cairn.play(cid,8,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":3,"pricing":"guide"}');
    PERFORM cairn.play(cid,9,'wilderness','Forest','{"season":"summer"}');
    z:=cairn.play(cid,10,'buy','Resupply in village',buy_data);
    IF z IS DISTINCT FROM cairn.play(cid,10,'buy','Resupply in village',buy_data)
       OR (z @> '{"result":{"version":11,"detail":{"resupply":{"time_advanced":8}}},
          "turn":{"supplies":6,"coins":15,"wild":{"watch":"night"}}}') IS NOT TRUE
       OR jsonb_array_length(z#>'{turn,wild,pending}') IS DISTINCT FROM 1
       OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid)<>16 THEN
      RAISE EXCEPTION 'missing or duplicated village watch'; END IF;
    UPDATE cairn.campaigns SET supplies=3 WHERE id=cid;
    s:=cairn.turn(cid);
    BEGIN
      PERFORM cairn.play(cid,11,'buy','Ignore event',buy_data);
      RAISE SQLSTATE 'PF209' USING MESSAGE='bypassed village event';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'failed resupply changed state'; END IF;
    UPDATE cairn.expeditions SET pending='[{"face":2}]',slept_day=NULL WHERE campaign_id=cid;
    PERFORM cairn.play(cid,11,'wild_event','Birds');
    z:=cairn.play(cid,12,'buy','Night provisions',buy_data);
    IF (z @> '{"turn":{"wild":{"day":2,"watch":"morning"},"pack":{"fatigue":1,"deprived":true}}}') IS NOT TRUE
       OR (SELECT count(*) FROM cairn.weather_days WHERE campaign_id=cid)<>2
       OR jsonb_array_length(z#>'{turn,wild,pending}') IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'nighttime shopping bypassed sleep or weather'; END IF;
    RAISE SQLSTATE 'PF201' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PF201' THEN NULL; END;
END $$;

-- The player may lose a spare item. Equipped items stay protected.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); s jsonb; z jsonb; bad jsonb;
  loss jsonb:='{"choice":"item","item":"coil_rope"}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Cost","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Ropes','{"item":"coil_rope","quantity":2}');
    PERFORM cairn.play(cid,3,'take','Weapon','{"item":"sword","quantity":1}');
    PERFORM cairn.play(cid,4,'equip','Equip','{"weapon":"sword"}');
    PERFORM cairn.play(cid,5,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
    PERFORM cairn.play(cid,6,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,7,'wilderness','Forest','{"season":"summer"}');
    UPDATE cairn.expeditions SET pending='[{"face":4},{"face":5}]' WHERE campaign_id=cid;
    s:=cairn.turn(cid);
    FOR bad IN SELECT value FROM jsonb_array_elements('[{"choice":"item","item":"sword"},
        {"choice":"item","item":"bow"},{"choice":"item","item":"coil_rope","quantity":2}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,8,'wild_event','Bad loss',bad);
        RAISE SQLSTATE 'PF209' USING MESSAGE='invalid loss was accepted';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid loss changed pack'; END IF;
    z:=cairn.play(cid,8,'wild_event','One rope',loss);
    IF z IS DISTINCT FROM cairn.play(cid,8,'wild_event','One rope',loss)
       OR (z @> '{"turn":{"inventory":[{"code":"coil_rope","quantity":1}],"wild":{"pending":[{"face":5}]}}}') IS NOT TRUE OR
       jsonb_array_length(z#>'{turn,wild,pending}')<>1 THEN RAISE EXCEPTION 'bad item loss or replay'; END IF;
    BEGIN
      PERFORM cairn.play(cid,9,'wild_event','Invalid item for exhaustion',loss);
      RAISE SQLSTATE 'PF209' USING MESSAGE='equipment loss accepted for exhaustion';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF cairn.play_help('ereignis') LIKE '%Mangel oder zehn belegten Plätzen nicht verfügbar%'
       OR cairn.play_help('ereignis') NOT LIKE '%bleiben HP unverändert%' THEN
      RAISE EXCEPTION 'misleading exhaustion guidance'; END IF;
    UPDATE cairn.expeditions SET pending='[]' WHERE campaign_id=cid;
    INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES(cid,'torch',1),(cid,'bandages',1);
    PERFORM cairn.spend_power_item(cid,1,'bandages');
    PERFORM cairn.play(cid,9,'wild_light','Ignite','{"source":"torch"}');
    UPDATE cairn.expeditions SET pending='[{"face":4}]' WHERE campaign_id=cid;
    BEGIN
      PERFORM cairn.play(cid,10,'wild_event','Burning torch','{"choice":"item","item":"torch"}');
      RAISE SQLSTATE 'PF209' USING MESSAGE='lost active torch';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    PERFORM cairn.play(cid,10,'wild_event','Lost bandages','{"choice":"item","item":"bandages"}');
    IF EXISTS(SELECT FROM cairn.power_charges WHERE campaign_id=cid AND item='bandages') THEN
      RAISE EXCEPTION 'left spent uses for an absent package'; END IF;
    RAISE SQLSTATE 'PF202' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PF202' THEN NULL; END;
END $$;

-- Two routes in parallel, synchronized watches, no meals shared by
-- remote parties. Roster, navigation and event queues survive retries.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb;
  plan jsonb:='{"to":"b","path":"road","terrain":"easy","distance":"short"}';
  split_data jsonb:='{"team":"east","members":["ida"],"supplies":2}';
  join_data jsonb:='{"team":"east"}';
  travel_data jsonb:='{"team":"east","action":"travel"}';
  sleep_data jsonb:='{"team":"east","action":"camp","sleep":true,"feed":["ida"]}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Two paths","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.campaigns SET coins=20 WHERE id=cid;
    PERFORM cairn.play(cid,2,'hire','Tracker','{"key":"ida","name":"Ida","role":"tracker","days":3}');
    PERFORM cairn.play(cid,3,'location_add','Woods','{"key":"a","name":"Woods","description":"Pines"}');
    PERFORM cairn.play(cid,4,'location_add','Lake','{"key":"b","name":"Lake","description":"Pier"}');
    PERFORM cairn.play(cid,5,'link_add','Road','{"from":"a","to":"b"}');
    PERFORM cairn.play(cid,6,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,7,'wilderness','Forest','{"season":"summer"}');
    UPDATE cairn.weather_days SET data=cairn.weather_result('summer',1,false) WHERE campaign_id=cid;
    z:=cairn.play(cid,8,'team_split','Two parties',split_data);
    IF z IS DISTINCT FROM cairn.play(cid,8,'team_split','Two parties',split_data)
       OR z#>'{turn,party}' ? 'ida' OR (z @> '{"turn":{"supplies":2,"wild":{"teams":{"east":{
         "position":"a","members":["ida"],"due":false,"supplies":2}}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'bad split'; END IF;
    BEGIN
      PERFORM cairn.play(cid,9,'team_watch','Jump ahead',sleep_data);
      RAISE SQLSTATE 'PF209' USING MESSAGE='unsynchronized watch';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    BEGIN
      PERFORM cairn.play(cid,9,'end_wild','Leave Ida');
      RAISE SQLSTATE 'PF209' USING MESSAGE='abandoned team';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    BEGIN
      PERFORM cairn.play(cid,9,'watch','Remote assistance','{"action":"supply","helpers":["ida"]}');
      RAISE SQLSTATE 'PF209' USING MESSAGE='remote foraging';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    PERFORM cairn.play(cid,9,'team_route','Path to lake',plan||join_data);
    PERFORM cairn.play(cid,10,'watch','Explore','{"action":"explore"}');
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    s:=cairn.play(cid,11,'wild_event','Birds')->'turn';
    IF s#>>'{wild,teams,east,due}' IS DISTINCT FROM 'true' OR s->>'next' NOT LIKE '%team_watch%' THEN
      RAISE EXCEPTION 'missing parallel action hint'; END IF;
    BEGIN
      PERFORM cairn.play(cid,12,'watch','Skip the team','{"action":"explore"}');
      RAISE SQLSTATE 'PF209' USING MESSAGE='skipped a team';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z:=cairn.play(cid,12,'team_watch','Reach lake',travel_data);
    IF z IS DISTINCT FROM cairn.play(cid,12,'team_watch','Reach lake',travel_data)
       OR (z @> '{"turn":{"wild":{"position":"a","teams":{"east":{"position":"b","hour":8,"due":false}}}}}') IS NOT TRUE
       OR jsonb_array_length(z#>'{turn,wild,teams,east,pending}')<>1 THEN
      RAISE EXCEPTION 'bad parallel travel or replay'; END IF;
    UPDATE cairn.expeditions SET teams=jsonb_set(teams,'{east,pending}','[{"face":4}]') WHERE campaign_id=cid;
    s:=cairn.play(cid,13,'team_event','Wet food',join_data||'{"choice":"ration"}')->'turn';
    IF (s @> '{"supplies":2,"wild":{"teams":{"east":{"supplies":1}}}}') IS NOT TRUE THEN
       RAISE EXCEPTION 'shared team loss'; END IF;
    BEGIN
      PERFORM cairn.play(cid,14,'team_join','Across the map',join_data);
      RAISE SQLSTATE 'PF209' USING MESSAGE='remote reunion';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    PERFORM cairn.play(cid,14,'route','To lake',plan);
    PERFORM cairn.play(cid,15,'watch','Follow Ida','{"action":"travel"}');
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,16,'wild_event','Clue');
    z:=cairn.play(cid,17,'team_watch','Ida sleeps',sleep_data);
    IF z IS DISTINCT FROM cairn.play(cid,17,'team_watch','Ida sleeps',sleep_data)
       OR z#>>'{turn,wild,teams,east,supplies}' IS DISTINCT FROM '0'
       OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid)<>16 THEN
      RAISE EXCEPTION 'incorrect detached camp'; END IF;
    UPDATE cairn.expeditions SET teams=jsonb_set(teams,'{east,pending}','[{"face":2}]') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,18,'team_event','Birds',join_data);
    z:=cairn.play(cid,19,'team_join','Together',join_data);
    IF z IS DISTINCT FROM cairn.play(cid,19,'team_join','Together',join_data)
       OR z#>'{turn,wild,teams}' IS DISTINCT FROM '{}'::jsonb
       OR z#>>'{turn,party,ida,available}' IS DISTINCT FROM 'true'
       OR z#>>'{turn,supplies}' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'bad reunion'; END IF;
    PERFORM cairn.play(cid,20,'end_wild','Shore');
    RAISE SQLSTATE 'PF203' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PF203' THEN NULL; END;
END $$;

-- Night travel always rolls twice. Pace is a separate, explicit ruling.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb;
  plan jsonb:='{"to":"b","path":"road","terrain":"easy","distance":"short"}';
  march jsonb:='{"action":"travel"}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Moonlight","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Woods','{"key":"a","name":"Woods","description":"Pines"}');
    PERFORM cairn.play(cid,3,'location_add','Lake','{"key":"b","name":"Lake","description":"Pier"}');
    PERFORM cairn.play(cid,4,'link_add','Road','{"from":"a","to":"b"}');
    PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
    UPDATE cairn.campaigns SET elapsed_hours=16 WHERE id=cid;
    PERFORM cairn.play(cid,6,'wilderness','Forest','{"season":"summer"}');
    UPDATE cairn.weather_days SET data=cairn.weather_result('summer',1,false) WHERE campaign_id=cid;
    PERFORM cairn.play(cid,7,'route','To lake',plan);
    BEGIN
      PERFORM cairn.play(cid,8,'watch','Too much',march||'{"night_delay":3}');
      RAISE SQLSTATE 'PF209' USING MESSAGE='unchecked night delay';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    BEGIN
      z:=cairn.play(cid,8,'watch','The moon is bright',march||'{"night_delay":0}');
      IF z#>>'{turn,wild,position}' IS DISTINCT FROM 'b'
         OR jsonb_array_length(z#>'{turn,wild,pending}') IS DISTINCT FROM 2 THEN
        RAISE EXCEPTION 'wrong pace in moonlight'; END IF;
      RAISE SQLSTATE 'PF207' USING MESSAGE='rollback';
    EXCEPTION WHEN SQLSTATE 'PF207' THEN NULL; END;
    z:=cairn.play(cid,8,'watch','March in darkness',march);
    IF z IS DISTINCT FROM cairn.play(cid,8,'watch','March in darkness',march)
       OR (z @> '{"result":{"detail":{"night_delay":1}},"turn":{"wild":{
          "day":2,"position":"a","course":{"remaining":1}}}}') IS NOT TRUE
       OR jsonb_array_length(z#>'{turn,wild,pending}') IS DISTINCT FROM 2 THEN
      RAISE EXCEPTION 'night travel did not slow down or rerolled'; END IF;
    -- Camp in daylight. The second night completes the half-step.
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,9,'wild_event','Birds');
    UPDATE cairn.weather_days SET data=cairn.weather_result('summer',1,false) WHERE campaign_id=cid AND day=2;
    PERFORM cairn.play(cid,10,'watch','Sleep','{"action":"camp","sleep":true}');
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,11,'wild_event','Birds');
    PERFORM cairn.play(cid,12,'watch','Wait here','{"action":"explore"}');
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,13,'wild_event','Birds');
    z:=cairn.play(cid,14,'watch','Night again',march);
    IF (z @> '{"result":{"detail":{"night_delay":0}},"turn":{"wild":{"day":3,"position":"b"}}}') IS NOT TRUE
       OR jsonb_array_length(z#>'{turn,wild,pending}') IS DISTINCT FROM 2 THEN
      RAISE EXCEPTION 'travel only at night never progressed'; END IF;
    RAISE SQLSTATE 'PF204' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PF204' THEN NULL; END;
END $$;

-- Origin and ability fixtures exercise actual travel actions and replays.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; bad jsonb; sample record; plan jsonb;
  road jsonb:='{"to":"b","path":"wild","terrain":"tough","distance":"medium"}';
  march jsonb:='{"action":"travel","weather":"delay"}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Clouds","background":17}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data,'[]') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Set out','{"hero":"Eva"}');
    PERFORM cairn.play(cid,3,'location_add','A','{"key":"a","name":"Farm","description":"Mill"}');
    PERFORM cairn.play(cid,4,'location_add','B','{"key":"b","name":"Ford","description":"Water"}');
    PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,6,'link_add','Road','{"from":"a","to":"b"}');
    PERFORM cairn.play(cid,7,'wilderness','Forest','{"season":"summer"}');
    UPDATE cairn.weather_days SET data=cairn.weather_result('summer',5,false) WHERE campaign_id=cid;
    UPDATE cairn.allies SET profile=profile||'{"variant":6}' WHERE campaign_id=cid;
    FOR bad IN SELECT value FROM jsonb_array_elements('[{"beast_land":true},{"metal_foot":true},
        {"aid":"kit_kompass"},{"storm_navigation":true},{"aid":null}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,8,'route','No such help',road||bad);
        RAISE SQLSTATE 'PK209' USING MESSAGE='accepted a missing route benefit';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES
      (cid,'kit_kompass',1),(cid,'kit_reisekarte',1),(cid,'kit_dorn_und_schnur',1),(cid,'kit_stachelstiefel',1);
    FOR sample IN SELECT * FROM (VALUES
      (17,1,1,'{}'::jsonb,3,5),
      (17,1,6,'{"ride":"horse"}',3,4),
      (7,6,1,'{}',2,5),
      (3,1,4,'{}',3,5),
      (3,1,4,'{"beast_land":true}',2,5),
      (2,2,1,'{"metal_foot":true}',3,4),
      (7,6,1,'{"aid":"kit_kompass"}',1,5),
      (7,1,1,'{"aid":"kit_reisekarte"}',2,5),
      (7,1,1,'{"aid":"kit_dorn_und_schnur"}',3,4),
      (7,1,1,'{"aid":"kit_stachelstiefel"}',2,6)
    ) AS t(b,first_story,second_story,extras,risk,remaining) LOOP
      BEGIN
        UPDATE cairn.character_origins SET data=jsonb_set(jsonb_set(jsonb_set(data,'{id}',to_jsonb(sample.b)),
          '{stories,0,face}',to_jsonb(sample.first_story)),'{stories,1,face}',to_jsonb(sample.second_story)) WHERE campaign_id=cid;
        plan:=road||sample.extras;
        z:=cairn.play(cid,8,'route','Choose the path',plan);
        IF z IS DISTINCT FROM cairn.play(cid,8,'route','Choose the path',plan)
           OR (z#>>'{turn,wild,course,risk}')::int IS DISTINCT FROM sample.risk
           OR (z#>>'{turn,wild,course,remaining}')::int IS DISTINCT FROM sample.remaining THEN
          RAISE EXCEPTION 'route modifier failed for %',sample; END IF;
        RAISE SQLSTATE 'PK208' USING MESSAGE='reset';
      EXCEPTION WHEN SQLSTATE 'PK208' THEN NULL; END;
    END LOOP;
    PERFORM cairn.play(cid,8,'route','Storm ahead',road);
    FOR sample IN SELECT * FROM (VALUES
      (false,5,3),(true,1,3),(true,5,2)
    ) AS t(trained,weather,risk) LOOP
      BEGIN
        IF sample.trained THEN
          INSERT INTO cairn.learned(campaign_id,generation,key,description)
            VALUES(cid,1,'storm_navigation','Navigate in inclement or extreme weather');
        END IF;
        UPDATE cairn.weather_days SET data=cairn.weather_result('summer',sample.weather,false) WHERE campaign_id=cid;
        plan:=CASE WHEN sample.weather=5 THEN march ELSE march-'weather' END;
        z:=cairn.play(cid,9,'watch','Crossing',plan);
        IF z IS DISTINCT FROM cairn.play(cid,9,'watch','Crossing',plan)
           OR (z#>>'{result,detail,risk}')::int IS DISTINCT FROM sample.risk
           OR z#>>'{turn,wild,course,risk}' IS DISTINCT FROM '3' THEN
          RAISE EXCEPTION 'weather training affected the wrong watch'; END IF;
        RAISE SQLSTATE 'PK208' USING MESSAGE='reset';
      EXCEPTION WHEN SQLSTATE 'PK208' THEN NULL; END;
    END LOOP;
    RAISE SQLSTATE 'PK201' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PK201' THEN NULL; END;
END $$;

-- A roster records who kept watch and in which order. It never allows
-- remote help and does not decide on the player's behalf whether they slept.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; look jsonb;
  camp jsonb:='{"action":"camp","sleep":true}';
  teamcamp jsonb:='{"action":"camp","team":"east","sleep":false,"feed":["ida"],"lookouts":["ida"]}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"At night","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.campaigns SET coins=20 WHERE id=cid;
    PERFORM cairn.play(cid,2,'hire','Tracker','{"key":"ida","name":"Ida","role":"tracker","days":3}');
    PERFORM cairn.play(cid,3,'location_add','Woods','{"key":"a","name":"Woods","description":"Pines"}');
    PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,5,'wilderness','Forest','{"season":"summer"}');
    BEGIN
      look:=camp||'{"feed":["ida"],"lookouts":["ida","@"]}';
      z:=cairn.play(cid,6,'watch','Rotate',look);
      IF z IS DISTINCT FROM cairn.play(cid,6,'watch','Rotate',look)
         OR z#>'{turn,wild,last_action,lookouts}' IS DISTINCT FROM look->'lookouts' THEN
        RAISE EXCEPTION 'lookout order changed'; END IF;
      RAISE SQLSTATE 'PK208' USING MESSAGE='reset';
    EXCEPTION WHEN SQLSTATE 'PK208' THEN NULL; END;
    PERFORM cairn.play(cid,6,'team_split','Two parties','{"team":"east","members":["ida"],"supplies":1}');
    FOR look IN SELECT value FROM jsonb_array_elements('[["ida"],["@","@"],["elf"],[null]]') LOOP
      BEGIN
        PERFORM cairn.play(cid,7,'watch','Wrong lookout',camp||jsonb_build_object('lookouts',look));
        RAISE SQLSTATE 'PK209' USING MESSAGE='invalid roster was accepted';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    z:=cairn.play(cid,7,'watch','No guards',camp||'{"lookouts":[]}');
    IF z#>>'{turn,wild,last_action,unguarded}' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'missing risk'; END IF;
    UPDATE cairn.expeditions SET pending='[{"face":2}]' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,8,'wild_event','Birds');
    BEGIN
      PERFORM cairn.play(cid,9,'team_watch','Hero elsewhere',teamcamp||'{"lookouts":["@"]}');
      RAISE SQLSTATE 'PK209' USING MESSAGE='absent hero stood guard';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z:=cairn.play(cid,9,'team_watch','Ida is awake',teamcamp);
    IF z IS DISTINCT FROM cairn.play(cid,9,'team_watch','Ida is awake',teamcamp)
       OR (z#>'{turn,wild,teams,east,last_action}' @> '{"lookouts":["ida"],"slept":false,"unguarded":false}') IS NOT TRUE THEN
      RAISE EXCEPTION 'lost interrupted detached watch'; END IF;
    RAISE SQLSTATE 'PK202' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PK202' THEN NULL; END;
END $$;

-- Player's Guide pp. 4–5, 70–74, 86–87. Read-only prompts combine the
-- actual rolls, live gear and live power keys of the current hero only.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; s jsonb;
BEGIN
  BEGIN
    IF (SELECT count(*) FROM cairn.vald_guide)<>11
       OR (SELECT count(*) FROM cairn.vald_guide WHERE pages IN ('86','87'))<>6
       OR cairn.play_help('vald') NOT LIKE '%cairn.vald_guide%'
       OR cairn.play_help('talente') NOT LIKE '%cairn.origin_guide%'
       OR cairn.play_help('türen') NOT LIKE '%Marschordnung%'
       OR cairn.play_help('?') NOT LIKE '%vald%' THEN RAISE EXCEPTION 'missing Vald advice'; END IF;
    PERFORM cairn.play(cid,-1,'abenteuer','Wood','{"name":"Vald","background":11,"difficulty":"mittel"}');
    IF EXISTS(SELECT FROM cairn.origin_guide WHERE campaign_id=cid) THEN RAISE EXCEPTION 'preview is not a hero'; END IF;
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||
      jsonb_build_object('stories',cairn.origin_plan(11,6,6,true)->'stories',
       'bonds','[]'::jsonb,'questions','[]'::jsonb,'secret_omen','{"text":"private_omen"}'::jsonb),
       '["@thicket","kit_hexenstein_in_eisendose"]') WHERE campaign_id=cid;
    s:=cairn.play(cid,2,'finish','Start','{"hero":"Mara"}')->'turn';
    SELECT jsonb_agg(to_jsonb(g) ORDER BY story) INTO z FROM cairn.origin_guide g WHERE campaign_id=cid;
    IF jsonb_array_length(z) IS DISTINCT FROM 3 OR z::text LIKE '%private_omen%'
       OR (z->0 @> '{"story":0,"held":{"@thicket":1,"torch":0}}') IS NOT TRUE
       OR (z->1 @> '{"story":1,"face":6,"power_keys":["true_name"]}') IS NOT TRUE
       OR (z->2 @> '{"story":2,"face":6,"held":{"kit_hexenstein_in_eisendose":1},"power_keys":["kit_hexenstein_in_eisendose"]}') IS NOT TRUE THEN
      RAISE EXCEPTION 'incorrect origin guide %',z;
    END IF;
    PERFORM cairn.play(cid,3,'power','Capture spell','{"key":"kit_hexenstein_in_eisendose"}');
    IF NOT EXISTS(SELECT FROM cairn.origin_guide WHERE campaign_id=cid AND story=2
      AND version=4 AND held @> '{"kit_hexenstein_in_eisendose":0}' AND power_keys='[]')
      THEN RAISE EXCEPTION 'expended gear still offered'; END IF;
    PERFORM cairn.play(cid,4,'retire','Retire','{"name":"Ben","vigor":1,"finesse":1,"insight":0}');
    IF EXISTS(SELECT FROM cairn.origin_guide WHERE campaign_id=cid) THEN RAISE EXCEPTION 'retired hero leaked'; END IF;
    RAISE SQLSTATE 'PV200' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PV200' THEN NULL; END;
END $$;
