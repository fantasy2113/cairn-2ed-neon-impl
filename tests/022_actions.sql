DO $$
BEGIN
  IF (SELECT api_version FROM cairn.instant_start) IS DISTINCT FROM 22 OR
     (SELECT api_version FROM cairn.start_context) IS DISTINCT FROM 22 THEN
    RAISE EXCEPTION 'expected API 22';
  END IF;
END $$;

-- Reproduce the reported intent in the worked town example. A pack is
-- three meals for 10 gold. Neither discovery nor a quote is a purchase.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); s jsonb; z jsonb; q jsonb; r jsonb; before_count int;
  order_data jsonb:='{"npc":"ada","product":"supplies","quantity":1}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'abenteuer','A town','{"name":"Provisions","background":11,"difficulty":"mittel"}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||'{"bonds":[],"questions":[]}'::jsonb,'["torch"]')
    WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
  UPDATE cairn.campaigns SET coins=14,supplies=0 WHERE id=cid;
  UPDATE cairn.fighters SET pack_fatigue=6-(SELECT item_slots FROM cairn.carry_state WHERE id=cid)
    WHERE campaign_id=cid;
  z:=cairn.actions(cid,'food');
  IF z->'available' @> '[{"option":"buy"}]' OR
     (cairn.preview(cid,3,'buy',order_data)->>'allowed') IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'no purchase before first placement'; END IF;
  PERFORM cairn.play(cid,3,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,5,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  PERFORM cairn.play(cid,6,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}');
  s:=cairn.turn(cid);
  SELECT count(*) INTO before_count FROM cairn.events WHERE campaign_id=cid;
  IF (s->'action_categories' ?& ARRAY['trade','food','inventory']) IS NOT TRUE OR
     NOT (s ? 'mandatory_action') OR s->>'mandatory_action' IS NOT NULL THEN
    RAISE EXCEPTION 'missing normal action categories'; END IF;
  z:=cairn.actions(cid,'food');
  IF (z @> '{"version":7,"available":[{"option":"buy",
       "data":{"npc":"ada","product":"supplies","quantity":1},
       "offer":{"merchant":"Ada","product":"supplies","pricing":"guide","units_per_pack":3,
                "stock":4,"quantity":1,"unit_price":10,"currency":"gold","total_gold":10}}]}') IS NOT TRUE THEN
    RAISE EXCEPTION 'wrong discovery %',z; END IF;
  IF EXISTS(SELECT FROM jsonb_array_elements(z->'available') a
       WHERE a->>'option'='buy' AND (a#>>'{offer,unit_price}')::int IS DISTINCT FROM 10) THEN
    RAISE EXCEPTION 'invented price'; END IF;
  q:=cairn.preview(cid,7,'buy',order_data);
  IF (q @> '{"version":7,"allowed":true,"confirmation_required":true,
       "offer":{"npc":"ada","quantity":1,"product":"supplies","pricing":"guide","units_per_pack":3,"total_gold":10},
       "changes":{"coins":{"before":14,"after":4},"supplies":{"before":0,"after":3},
                  "stock":{"before":4,"after":3},"slots":{"before":6,"after":7},"minutes":0}}') IS NOT TRUE
     OR q->>'action_id' IS NULL OR (q->>'description' LIKE '%10 Gold%') IS NOT TRUE
     OR (q->>'description' LIKE '%3%') IS NOT TRUE THEN
    RAISE EXCEPTION 'incorrect town preview %',q; END IF;
  IF cairn.turn(cid) IS DISTINCT FROM s
     OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>before_count
     OR (SELECT quantity FROM cairn.market_offers WHERE campaign_id=cid) IS DISTINCT FROM 4 THEN
    RAISE EXCEPTION 'preview spent resources or recorded a game event'; END IF;
  r:=cairn.execute(cid,7,q->>'action_id');
  IF (r @> '{"ok":true,"result":{"version":8,"outcome":"bought","detail":{"unit_price":10,
       "quantity":1,"stock":3,"units_per_pack":3}},"turn":{"version":8,"coins":4,"supplies":3,"pack":{"used":7}}}') IS NOT TRUE
     OR r->'receipt' IS DISTINCT FROM q OR r#>'{turn,clock}' IS DISTINCT FROM s->'clock'
     OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>before_count+1 THEN
    RAISE EXCEPTION 'town settlement diverged from quote %',r; END IF;
  PERFORM cairn.play(cid,8,'scene','Later at the market');
  z:=cairn.execute(cid,7,q->>'action_id');
  IF z->'result' IS DISTINCT FROM r->'result' OR z->'receipt' IS DISTINCT FROM q
     OR z->'turn' IS DISTINCT FROM cairn.turn(cid)
     OR (z @> '{"ok":true,"turn":{"version":9,"coins":4,"supplies":3}}') IS NOT TRUE
     OR (SELECT quantity FROM cairn.market_offers WHERE campaign_id=cid) IS DISTINCT FROM 3
     OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>before_count+2 THEN
    RAISE EXCEPTION 'delayed retry returned a changed receipt or recharged the player'; END IF;
  RAISE SQLSTATE 'QA221' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QA221' THEN NULL; END;
END $$;

-- Client fields cannot override the rate, change the payload of an
-- accepted quote or cause a stale quote to be silently repriced.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); other_id uuid:=gen_random_uuid(); bad jsonb; q jsonb; z jsonb;
  s jsonb; before_count int; order_data jsonb:='{"npc":"ada","product":"supplies","quantity":1}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'abenteuer','A town','{"name":"Provisions","background":11,"difficulty":"mittel"}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||'{"bonds":[],"questions":[]}'::jsonb,'["torch"]')
    WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
  UPDATE cairn.campaigns SET coins=14,supplies=0 WHERE id=cid;
  UPDATE cairn.fighters SET pack_fatigue=6-(SELECT item_slots FROM cairn.carry_state WHERE id=cid)
    WHERE campaign_id=cid;
  PERFORM cairn.play(cid,3,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,5,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  PERFORM cairn.play(cid,6,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}');
  s:=cairn.turn(cid);
  SELECT count(*) INTO before_count FROM cairn.events WHERE campaign_id=cid;
  FOR bad IN SELECT value FROM jsonb_array_elements('[
      {"price":3},{"unit_price":3},{"total_gold":3},{"pricing":"legacy"},{"units_per_pack":1},
      {"text":"meal for three gold"},{"quantity":0},{"quantity":"1"},{"quantity":true},{"quantity":null},
      {"quantity":1.5},{"quantity":9},{"quantity":-1},{"npc":[]},{"product":{}}
    ]') LOOP
    z:=cairn.preview(cid,7,'buy',order_data||bad);
    IF z->>'allowed' IS DISTINCT FROM 'false' OR z->>'action_id' IS NOT NULL
       OR z->>'code' IS NULL OR z->>'reason' IS NULL THEN
      RAISE EXCEPTION 'invalid trade field accepted or no explanation % %',bad,z; END IF;
  END LOOP;
  IF cairn.preview(cid,7,'buy',order_data-'quantity')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,7,'meal','{"price":3}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,7,'loot_register','{"coins":3}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,7,'buy',order_data||'{"npc":"unknown"}')->>'code' IS DISTINCT FROM 'NO_LOCAL_OFFER'
     OR cairn.preview(cid,6,'buy',order_data)->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.execute(cid,7,'invalid-id')->>'ok' IS DISTINCT FROM 'false'
     OR cairn.execute(cid,7,gen_random_uuid()::text)->>'ok' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'unknown, stale or incomplete request succeeded'; END IF;
  q:=cairn.preview(cid,7,'buy',order_data);
  IF q IS DISTINCT FROM cairn.preview(cid,7,'buy',order_data) THEN
    RAISE EXCEPTION 'a preview retry created a second token'; END IF;
  z:=cairn.cancel_quote(cid,q->>'action_id');
  IF z->>'ok' IS DISTINCT FROM 'true'
     OR cairn.execute(cid,7,q->>'action_id')->>'code' IS DISTINCT FROM 'CANCELLED_OFFER' THEN
    RAISE EXCEPTION 'refused purchase could still execute'; END IF;
  q:=cairn.preview(cid,7,'buy',order_data);
  PERFORM cairn.preview(cid,7,'drop','{"item":"torch","quantity":1}');
  IF cairn.execute(cid,7,q->>'action_id')->>'code' IS DISTINCT FROM 'CANCELLED_OFFER' THEN
    RAISE EXCEPTION 'a different preview left a superseded token valid'; END IF;
  q:=cairn.preview(cid,7,'buy',order_data);
  UPDATE cairn.action_quotes SET expires_at=now()-interval '1 minute' WHERE action_id=(q->>'action_id')::uuid;
  IF cairn.execute(cid,7,q->>'action_id')->>'code' IS DISTINCT FROM 'EXPIRED_OFFER' THEN
    RAISE EXCEPTION 'expired offer accepted'; END IF;

  PERFORM cairn.play(other_id,-1,'start','A different campaign','{"name":"Other","hero":"Mara"}');
  q:=cairn.preview(cid,7,'buy',order_data);
  IF q->>'action_id' IS NULL OR cairn.execute(other_id,1,q->>'action_id')->>'ok' IS DISTINCT FROM 'false'
     OR (SELECT version FROM cairn.campaigns WHERE id=other_id)<>1 THEN
    RAISE EXCEPTION 'action ID not bound to its campaign'; END IF;
  -- Simulate changed terms even without a campaign version change.
  UPDATE cairn.shop_stock SET pricing='legacy' WHERE campaign_id=cid;
  z:=cairn.execute(cid,7,q->>'action_id');
  IF z->>'ok' IS DISTINCT FROM 'false' OR z->>'code' IS DISTINCT FROM 'STALE_OFFER' THEN
    RAISE EXCEPTION 'offer automatically repriced %',z; END IF;
  UPDATE cairn.shop_stock SET pricing='guide' WHERE campaign_id=cid;
  IF cairn.execute(cid,7,q->>'action_id')->>'ok' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'a rejected offer was reactivated'; END IF;
  IF cairn.turn(cid) IS DISTINCT FROM s
     OR (SELECT quantity FROM cairn.market_offers WHERE campaign_id=cid) IS DISTINCT FROM 4
     OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>before_count THEN
    RAISE EXCEPTION 'declined or failed trade had side effects'; END IF;
  q:=cairn.preview(cid,7,'buy',order_data);
  PERFORM cairn.play(cid,7,'scene','A new scene');
  IF q->>'action_id' IS NULL OR cairn.execute(cid,7,q->>'action_id')->>'ok' IS DISTINCT FROM 'false'
     OR cairn.execute(cid,8,q->>'action_id')->>'ok' IS DISTINCT FROM 'false'
     OR (SELECT version FROM cairn.campaigns WHERE id=cid)<>8 THEN
    RAISE EXCEPTION 'stale offer survived a version change'; END IF;
  RAISE SQLSTATE 'QA222' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QA222' THEN NULL; END;
END $$;

-- Failures must be visible before selection and checked again at commit.
-- The old quote remains syntactically valid in every case below.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); scenario int; v int; s jsonb; q jsonb; z jsonb; offers jsonb;
  reason text; stock int; before_count int; order_data jsonb:='{"npc":"ada","product":"supplies","quantity":1}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'abenteuer','A town','{"name":"Provisions","background":11,"difficulty":"mittel"}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||'{"bonds":[],"questions":[]}'::jsonb,'["torch"]')
    WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
  UPDATE cairn.campaigns SET coins=14,supplies=0 WHERE id=cid;
  UPDATE cairn.fighters SET pack_fatigue=6-(SELECT item_slots FROM cairn.carry_state WHERE id=cid)
    WHERE campaign_id=cid;
  PERFORM cairn.play(cid,3,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,5,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  PERFORM cairn.play(cid,6,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}');
  q:=cairn.preview(cid,7,'buy',order_data);
  IF q->>'action_id' IS NULL THEN RAISE EXCEPTION 'expected an initial purchase quote'; END IF;
  FOR scenario IN 1..5 LOOP
   BEGIN
    reason:=NULL; v:=7;
    CASE scenario
      WHEN 1 THEN
        UPDATE cairn.campaigns SET coins=9 WHERE id=cid;
        reason:='INSUFFICIENT_FUNDS';
      WHEN 2 THEN
        UPDATE cairn.shop_stock SET quantity=0 WHERE campaign_id=cid;
        reason:='OUT_OF_STOCK';
      WHEN 3 THEN
        UPDATE cairn.fighters SET pack_fatigue=10-(SELECT item_slots FROM cairn.carry_state WHERE id=cid)
          WHERE campaign_id=cid;
        reason:='PACK_FULL';
      WHEN 4 THEN
        UPDATE cairn.fighters SET pending_at=7,pack_fatigue=10-(SELECT item_slots FROM cairn.carry_state WHERE id=cid)
          WHERE campaign_id=cid;
      WHEN 5 THEN
        UPDATE cairn.fighters SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
        PERFORM cairn.play(cid,7,'fight','Guard','{"name":"Guard","hp":12,"str":10,"wil":10,"armor":1,"die":4}');
        v:=8;
    END CASE;
    s:=cairn.turn(cid);
    SELECT count(*) INTO before_count FROM cairn.events WHERE campaign_id=cid;
    SELECT quantity INTO STRICT stock FROM cairn.market_offers WHERE campaign_id=cid;
    offers:=cairn.actions(cid,'food');
    z:=cairn.preview(cid,v,'buy',order_data);
    IF z->>'allowed' IS DISTINCT FROM 'false' OR z->>'action_id' IS NOT NULL
       OR (offers->'available' @> '[{"option":"buy"}]') IS TRUE
       OR (reason IS NOT NULL AND (z->>'code' IS DISTINCT FROM reason OR
         (offers->'unavailable' @> jsonb_build_array(jsonb_build_object('option','buy','code',reason))) IS NOT TRUE))
       OR (scenario>=4 AND s->>'mandatory_action' IS NULL)
       OR cairn.execute(cid,7,q->>'action_id')->>'ok' IS DISTINCT FROM 'false' THEN
      RAISE EXCEPTION 'failed to block purchase, scenario % % %',scenario,z,offers; END IF;
    IF cairn.turn(cid) IS DISTINCT FROM s
       OR (SELECT quantity FROM cairn.market_offers WHERE campaign_id=cid) IS DISTINCT FROM stock
       OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>before_count THEN
      RAISE EXCEPTION 'purchase failure changed resources, scenario %',scenario; END IF;
    RAISE SQLSTATE 'QA223' USING MESSAGE='next scenario';
   EXCEPTION WHEN SQLSTATE 'QA223' THEN NULL; END;
  END LOOP;
  RAISE SQLSTATE 'QA224' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QA224' THEN NULL; END;
END $$;

-- Parallel tariffs, partial ration bundles, whole-pack sales, the purse
-- boundary and the HP warning for the last occupied slot.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; q jsonb;
  guide jsonb:='{"npc":"ada","product":"supplies","quantity":2}';
  legacy jsonb:='{"npc":"bert","product":"supplies","quantity":1}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'abenteuer','A town','{"name":"Provisions","background":11,"difficulty":"mittel"}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||'{"bonds":[],"questions":[]}'::jsonb,'["torch"]')
    WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
  UPDATE cairn.campaigns SET coins=14,supplies=0 WHERE id=cid;
  UPDATE cairn.fighters SET pack_fatigue=6-(SELECT item_slots FROM cairn.carry_state WHERE id=cid)
    WHERE campaign_id=cid;
  PERFORM cairn.play(cid,3,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,5,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  PERFORM cairn.play(cid,6,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}');
  PERFORM cairn.play(cid,7,'npc_add','Bert','{"key":"bert","name":"Bert","description":"Food","location":"a"}');
  PERFORM cairn.play(cid,8,'shop_offer','Meals',legacy);
  UPDATE cairn.campaigns SET coins=104,supplies=1 WHERE id=cid;
  z:=cairn.actions(cid,'food');
  IF (z->'available' @> '[{"option":"buy","offer":{"npc":"ada","pricing":"guide","units_per_pack":3,"total_gold":10}},
                         {"option":"buy","offer":{"npc":"bert","pricing":"legacy","units_per_pack":1,"total_gold":2}}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'expected two normalized prices %',z; END IF;
  q:=cairn.preview(cid,9,'buy',legacy);
  IF (q @> '{"changes":{"slots":{"before":8,"after":8},"coins":{"after":102},"supplies":{"after":2}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'legacy pack previews an unnecessary slot %',q; END IF;
  z:=cairn.execute(cid,9,q->>'action_id');
  IF (z @> '{"turn":{"coins":102,"supplies":2,"pack":{"used":8}}}') IS NOT TRUE
     OR cairn.preview(cid,10,'sell',guide||'{"quantity":1}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'wrong legacy price or partial guide sale accepted'; END IF;
  q:=cairn.preview(cid,10,'buy',guide);
  IF (q @> '{"offer":{"total_gold":20},"changes":{"slots":{"before":8,"after":9},
      "supplies":{"before":2,"after":8},"coins":{"before":102,"after":82}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'expected two new bundles and one released purse slot %',q; END IF;
  z:=cairn.execute(cid,10,q->>'action_id');
  IF (z @> '{"turn":{"coins":82,"supplies":8,"pack":{"used":9}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'incorrect net load'; END IF;
  q:=cairn.preview(cid,11,'buy',guide||'{"quantity":1}');
  IF (q#>>'{changes,slots,after}') IS DISTINCT FROM '10'
     OR coalesce(jsonb_array_length(q->'warnings'),0)=0 THEN
    RAISE EXCEPTION 'missing full pack warning %',q; END IF;
  q:=cairn.preview(cid,11,'sell',guide);
  IF (q @> '{"offer":{"quantity":2,"total_gold":10},"changes":{"coins":{"after":92},
      "supplies":{"after":2},"slots":{"after":7},"stock":{"after":4}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'wrong sale preview %',q; END IF;
  z:=cairn.execute(cid,11,q->>'action_id');
  IF (z @> '{"result":{"outcome":"sold"},"turn":{"coins":92,"supplies":2,"pack":{"used":7}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'wrong whole-pack sale %',z; END IF;
  RAISE SQLSTATE 'QA225' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QA225' THEN NULL; END;
END $$;

-- The economy summary caps local_shop at 30 offers. Discovery still finds
-- row 31. Ordinary equipment uses item quantities and inventory slots.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; q jsonb; v int:=5; item_key text;
  rope jsonb:='{"npc":"ada","product":"coil_rope","quantity":2}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Market','{"name":"Stalls","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET coins=20,supplies=0 WHERE id=cid;
  PERFORM cairn.play(cid,2,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,3,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,4,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  FOR item_key IN SELECT code FROM cairn.handbook_market
      WHERE action='shop_offer' AND code<'supplies' ORDER BY code LIMIT 30 LOOP
    PERFORM cairn.play(cid,v,'shop_offer','Goods',jsonb_build_object(
      'npc','ada','product',item_key,'quantity',2,'pricing','guide'));
    v:=v+1;
  END LOOP;
  PERFORM cairn.play(cid,v,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}');
  v:=v+1;
  IF v<>36 OR cairn.economy_snapshot(cid)->'local_shop' @> '[{"product_code":"supplies"}]' OR
     (cairn.actions(cid,'food')->'available' @> '[{"option":"buy","offer":{"product":"supplies","stock":4}}]') IS NOT TRUE OR
     (cairn.actions(cid,'trade')->'available' @> '[{"option":"buy","offer":{"product":"coil_rope","unit_price":5}}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'did not find the full merchant stock'; END IF;
  q:=cairn.preview(cid,v,'buy',rope);
  z:=cairn.execute(cid,v,q->>'action_id');
  IF (z @> '{"turn":{"inventory":[{"code":"coil_rope","quantity":2}],"pack":{"used":2},"coins":10}}') IS NOT TRUE OR
     (cairn.actions(cid,'trade')->'available' @> '[{"option":"sell","offer":{"product":"coil_rope","unit_price":2}}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'equipment not available for resale %',z; END IF;
  q:=cairn.preview(cid,v+1,'sell',rope);
  z:=cairn.execute(cid,v+1,q->>'action_id');
  IF (z @> '{"turn":{"pack":{"used":0},"coins":14},"result":{"detail":{"stock":2}}}') IS NOT TRUE OR
     z#>'{turn,inventory}' IS DISTINCT FROM '[]'::jsonb THEN
    RAISE EXCEPTION 'incorrect equipment resale %',z; END IF;
  RAISE SQLSTATE 'QA226' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QA226' THEN NULL; END;
END $$;

-- An expedition purchase incurs one watch. Discovery and preview must
-- neither roll a pending event nor advance weather. Repeat across midnight.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); q jsonb; z jsonb; s jsonb; weather int; v int;
  order_data jsonb:='{"npc":"ada","product":"supplies","quantity":1}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Village","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'camp','Rest','{"safe_rest":true}');
  UPDATE cairn.campaigns SET coins=25 WHERE id=cid;
  PERFORM cairn.play(cid,3,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,5,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  PERFORM cairn.play(cid,6,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}');
  PERFORM cairn.play(cid,7,'wilderness','Forest','{"season":"summer"}');
  UPDATE cairn.expeditions SET camp_meal=true WHERE campaign_id=cid;
  FOREACH v IN ARRAY ARRAY[8,10] LOOP
    s:=cairn.turn(cid);
    SELECT count(*) INTO weather FROM cairn.weather_days WHERE campaign_id=cid;
    PERFORM cairn.actions(cid,'food');
    q:=cairn.preview(cid,v,'buy',order_data);
    IF (q @> '{"allowed":true,"changes":{"minutes":480}}') IS NOT TRUE
       OR q#>'{changes,resupply,camp_meal_lost}' IS DISTINCT FROM to_jsonb(v=8)
       OR coalesce(jsonb_array_length(q->'warnings'),0)=0
       OR cairn.turn(cid) IS DISTINCT FROM s
       OR (SELECT count(*) FROM cairn.weather_days WHERE campaign_id=cid)<>weather THEN
      RAISE EXCEPTION 'wrong watch preview %',q; END IF;
    z:=cairn.execute(cid,v,q->>'action_id');
    IF (z @> '{"result":{"detail":{"resupply":{"time_advanced":8}}},"turn":{"supplies":6}}') IS NOT TRUE
       OR jsonb_array_length(z#>'{turn,wild,pending}') IS DISTINCT FROM 1
       OR cairn.execute(cid,v,q->>'action_id')->'result' IS DISTINCT FROM z->'result'
       OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid) IS DISTINCT FROM (CASE WHEN v=8 THEN 16 ELSE 24 END)
       OR z->'turn' IS DISTINCT FROM cairn.turn(cid) THEN
      RAISE EXCEPTION 'incorrect watch settlement or replay %',z; END IF;
    IF v=8 THEN
      UPDATE cairn.campaigns SET supplies=3 WHERE id=cid;
      IF cairn.preview(cid,v+1,'buy',order_data)->>'allowed' IS DISTINCT FROM 'false' OR
         cairn.actions(cid,'food')->'available' @> '[{"option":"buy"}]' THEN
        RAISE EXCEPTION 'ignored pending event'; END IF;
      UPDATE cairn.expeditions SET pending='[{"face":2}]',slept_day=NULL WHERE campaign_id=cid;
      PERFORM cairn.play(cid,v+1,'wild_event','Birds');
    ELSIF (z @> '{"turn":{"coins":5,"wild":{"day":2,"watch":"morning"},"pack":{"fatigue":1,"deprived":true}}}') IS NOT TRUE
       OR (SELECT count(*) FROM cairn.weather_days WHERE campaign_id=cid)<>2 THEN
      RAISE EXCEPTION 'missed sleep or weather was not applied'; END IF;
  END LOOP;
  RAISE SQLSTATE 'QA227' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QA227' THEN NULL; END;
END $$;

-- A gear proposal is a complete loadout. Dropping the last equipped
-- copy is forbidden, and removing the backpack requires a light load.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; r jsonb; s jsonb; bad record;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Inventory","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'take','Sword','{"item":"sword","quantity":1}');
  PERFORM cairn.play(cid,3,'take','Bow','{"item":"bow","quantity":1}');
  PERFORM cairn.play(cid,4,'take','Shield','{"item":"shield","quantity":1}');
  PERFORM cairn.play(cid,5,'take','Rope','{"item":"coil_rope","quantity":1}');
  s:=cairn.turn(cid);
  r:=cairn.actions(cid,'inventory');
  IF (r->'available' @> '[{"option":"equip","data":{"weapon":"sword"}},
      {"option":"drop","data":{"item":"bow","quantity":1}}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'missing inventory options %',r; END IF;
  FOR bad IN SELECT * FROM (VALUES
    ('equip','{"weapon":"bow","shield":"shield"}'::jsonb),
    ('equip','{"weapon":"sword","offhand":"sword"}'),
    ('equip','{"weapon":"hammer"}'),('equip','{"weapon":null}'),
    ('equip','{"weapon":"sword","armor":3}'),('backpack','{"worn":false}'),
    ('drop','{"item":"sword","quantity":2}'),('drop','{"item":"sword","quantity":"1"}'),
    ('drop','{"item":"sword","quantity":1,"price":3}'),('release','{"item":"sword"}'),
    ('take','{"item":"sword","quantity":1}')) t(kind,data)
  LOOP
    q:=cairn.preview(cid,6,bad.kind,bad.data);
    IF q->>'allowed' IS DISTINCT FROM 'false' OR q->>'action_id' IS NOT NULL THEN
      RAISE EXCEPTION 'invalid inventory quote % %',bad,q; END IF;
  END LOOP;
  q:=cairn.preview(cid,6,'equip','{"weapon":"sword","shield":"shield"}');
  IF s IS DISTINCT FROM cairn.turn(cid) OR (q @> '{"allowed":true,"changes":{
      "equipment":{"after":{"weapon":"sword","shield":"shield"}},"slots":{"before":5,"after":5}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'gear preview mutated state or changed load %',q; END IF;
  r:=cairn.execute(cid,6,q->>'action_id');
  IF r#>'{turn,fighter,gear}' IS DISTINCT FROM q#>'{changes,equipment,after}'
     OR (cairn.actions(cid,'inventory')->'available' @> '[{"option":"equip","data":{"weapon":"bow"}}]') IS NOT TRUE
     OR (cairn.preview(cid,7,'drop','{"item":"sword","quantity":1}')->>'code') IS DISTINCT FROM 'EQUIPPED' THEN
    RAISE EXCEPTION 'could discard equipped sword %',r; END IF;
  q:=cairn.preview(cid,7,'equip','{}');
  r:=cairn.execute(cid,7,q->>'action_id');
  IF r#>'{turn,fighter,gear}' IS DISTINCT FROM '{}'::jsonb THEN RAISE EXCEPTION 'unequip failed %',r; END IF;
  q:=cairn.preview(cid,8,'drop','{"item":"sword","quantity":1}');
  r:=cairn.execute(cid,8,q->>'action_id');
  IF (q @> '{"changes":{"item":{"code":"sword","before":1,"after":0},"slots":{"before":5,"after":4}}}') IS NOT TRUE
     OR r#>>'{turn,pack,used}' IS DISTINCT FROM '4'
     OR EXISTS(SELECT FROM cairn.inventory WHERE campaign_id=cid AND item_code='sword') THEN
    RAISE EXCEPTION 'drop did not free the quoted space % %',q,r; END IF;
  q:=cairn.preview(cid,9,'backpack','{"worn":false}');
  r:=cairn.execute(cid,9,q->>'action_id');
  IF (q @> '{"changes":{"capacity":{"before":10,"after":4}}}') IS NOT TRUE
     OR r#>>'{turn,pack,capacity}' IS DISTINCT FROM '4' THEN
    RAISE EXCEPTION 'backpack capacity % %',q,r; END IF;
  RAISE SQLSTATE 'PXI01' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PXI01' THEN NULL; END;
END $$;

-- Only exhausted packages disappear. Narrative dressing targets do not
-- receive a free mechanical heal. Retry never consumes another dose.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; r jsonb; s jsonb; bad jsonb; v int;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Dressings","hero":"Ada"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'take','Bandages','{"item":"bandages","quantity":1}');
  s:=cairn.turn(cid);
  IF (cairn.actions(cid,'inventory')->'available' @> '[{"option":"power","data":{"key":"bandages"}}]') IS NOT TRUE
    THEN RAISE EXCEPTION 'missing finite-use item'; END IF;
  FOR bad IN SELECT x FROM jsonb_array_elements('[{"key":"ward"},{"key":"kit_heiltrank"},
      {"key":"bandages","target":null},{"key":"bandages","target":" "},
      {"key":"bandages","ally":"ada"},{"key":"bandages","remaining":99}]') x LOOP
    IF cairn.preview(cid,3,'use',bad)->>'allowed' IS DISTINCT FROM 'false' THEN
      RAISE EXCEPTION 'unsupported item use %',bad; END IF;
  END LOOP;
  FOR v IN 3..5 LOOP
    q:=cairn.preview(cid,v,'use','{"key":"bandages","target":"Gast"}');
    IF q#>>'{changes,uses,before}' IS DISTINCT FROM (6-v)::text
       OR q#>>'{changes,uses,after}' IS DISTINCT FROM (5-v)::text
       OR q#>>'{changes,slots,after}' IS DISTINCT FROM (v<5)::int::text
       OR (q->>'description' LIKE '%Gast%') IS NOT TRUE OR cairn.turn(cid) IS DISTINCT FROM s THEN
      RAISE EXCEPTION 'use preview mismatch %',q; END IF;
    r:=cairn.execute(cid,v,q->>'action_id');
    IF (r @> '{"ok":true,"result":{"outcome":"used","detail":{"target":"Gast","narrative":true}}}') IS NOT TRUE
       OR r#>>'{result,detail,remaining}' IS DISTINCT FROM (5-v)::text
       OR r#>'{turn,fighter}' IS DISTINCT FROM s->'fighter'
       OR r->'result' IS DISTINCT FROM cairn.execute(cid,v,q->>'action_id')->'result' THEN
      RAISE EXCEPTION 'dressing consumption %',r; END IF;
    s:=r->'turn';
  END LOOP;
  IF EXISTS(SELECT FROM cairn.inventory WHERE campaign_id=cid AND item_code='bandages')
     OR cairn.preview(cid,6,'power','{"key":"bandages"}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'spent bandages still available'; END IF;
  RAISE SQLSTATE 'PXI02' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PXI02' THEN NULL; END;
END $$;

-- Preview bounds a possible roll. Only execution rolls and spends the salve.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; r jsonb; s jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Salve","hero":"Ada"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'take','Salve','{"item":"kit_heilsalbe","quantity":1}');
  IF cairn.preview(cid,3,'power','{"key":"kit_heilsalbe"}')->>'code' IS DISTINCT FROM 'NO_INJURY' THEN
    RAISE EXCEPTION 'salve at full strength'; END IF;
  UPDATE cairn.fighters SET unit=unit||'{"str":8,"max_str":10}'::jsonb WHERE campaign_id=cid;
  s:=cairn.turn(cid);
  q:=cairn.preview(cid,3,'power','{"key":"kit_heilsalbe"}');
  IF (q @> '{"changes":{"healing":{"attribute":"str","before":8,"minimum":1,"maximum":2,"die":4}}}') IS NOT TRUE
     OR q#>'{changes,healing}' ? 'roll' OR cairn.turn(cid) IS DISTINCT FROM s THEN
    RAISE EXCEPTION 'invalid salve preview %',q; END IF;
  r:=cairn.execute(cid,3,q->>'action_id');
  IF ((r#>>'{turn,fighter,str}')::int BETWEEN 9 AND 10) IS NOT TRUE
     OR ((r#>>'{result,detail,roll}')::int BETWEEN 1 AND 4) IS NOT TRUE
     OR r#>>'{turn,pack,used}' IS DISTINCT FROM '0'
     OR r->'result' IS DISTINCT FROM cairn.execute(cid,3,q->>'action_id')->'result' THEN
    RAISE EXCEPTION 'salve execution or replay %',r; END IF;
  RAISE SQLSTATE 'PXI03' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PXI03' THEN NULL; END;
END $$;

-- Mandatory space can be provided by a weapon or magic book, never
-- a zero-slot item. Releasing a weapon promotes the other one.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; r jsonb; s jsonb;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Full","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'take','Ropes','{"item":"coil_rope","quantity":7}');
  PERFORM cairn.play(cid,3,'take','Sword','{"item":"sword","quantity":1}');
  PERFORM cairn.play(cid,4,'take','Dagger','{"item":"dagger","quantity":1}');
  PERFORM cairn.play(cid,5,'take','Gloves','{"item":"gloves","quantity":1}');
  PERFORM cairn.play(cid,6,'equip','Both','{"weapon":"sword","offhand":"dagger"}');
  PERFORM cairn.play(cid,7,'magic_find','Book','{"key":"rune","code":"thicket"}');
  PERFORM cairn.play(cid,8,'exhaust','Climb');
  s:=cairn.turn(cid);
  r:=cairn.actions(cid,'inventory');
  IF s->>'mandatory_action' IS DISTINCT FROM 'release'
     OR (r->'available' @> '[{"option":"release","data":{"item":"sword"}},
          {"option":"release","data":{"magic":"rune"}}]') IS NOT TRUE
     OR EXISTS(SELECT FROM jsonb_array_elements(r->'available') o
        WHERE o->>'option'<>'release' OR o#>>'{data,item}'='gloves')
     OR cairn.preview(cid,9,'drop','{"item":"coil_rope","quantity":1}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,9,'release','{"item":"gloves"}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'invalid mandatory choices %',r; END IF;
  q:=cairn.preview(cid,9,'release','{"item":"sword"}');
  IF (q @> '{"changes":{"fatigue_added":1,"slots":{"before":10,"after":10},
      "equipment":{"after":{"weapon":"dagger"}}}}') IS NOT TRUE OR cairn.turn(cid) IS DISTINCT FROM s THEN
    RAISE EXCEPTION 'inaccurate release preview %',q; END IF;
  r:=cairn.execute(cid,9,q->>'action_id');
  IF (r @> '{"ok":true,"turn":{"mandatory_action":null,"pack":{"used":10,"fatigue":1,"pending":false}}}') IS NOT TRUE
     OR r#>'{turn,fighter,gear}' IS DISTINCT FROM '{"weapon":"dagger"}'::jsonb THEN
    RAISE EXCEPTION 'release diverged %',r; END IF;
  q:=cairn.preview(cid,10,'magic_drop','{"key":"rune"}');
  r:=cairn.execute(cid,10,q->>'action_id');
  IF q#>>'{changes,slots,after}' IS DISTINCT FROM '9' OR r#>>'{turn,pack,used}' IS DISTINCT FROM '9'
    OR EXISTS(SELECT FROM cairn.magic_items WHERE campaign_id=cid AND status='held') THEN
    RAISE EXCEPTION 'magic drop % %',q,r; END IF;
  RAISE SQLSTATE 'PXI04' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PXI04' THEN NULL; END;
END $$;

-- A voluntary gift names an exact quantity. A partial fourth meal
-- frees one slot, whereas dropping another one keeps a partial pack.
DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; r jsonb; used int; v int;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'abenteuer','Town','{"name":"Meals","background":11,"difficulty":"mittel"}');
  UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||'{"bonds":[],"questions":[]}'::jsonb,'["torch"]')
    WHERE campaign_id=cid;
  PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
  UPDATE cairn.campaigns SET supplies=4 WHERE id=cid;
  used:=(cairn.turn(cid)#>>'{pack,used}')::int;
  IF cairn.preview(cid,3,'drop','{"item":"rations","quantity":5}')->>'allowed' IS DISTINCT FROM 'false'
    THEN RAISE EXCEPTION 'offered more than the meal balance'; END IF;
  FOR v IN 3..4 LOOP
    q:=cairn.preview(cid,v,'drop','{"item":"rations","quantity":1}');
    r:=cairn.execute(cid,v,q->>'action_id');
    IF q#>>'{changes,slots,after}' IS DISTINCT FROM (used-1)::text
       OR q#>>'{changes,supplies,after}' IS DISTINCT FROM (6-v)::text
       OR r#>>'{turn,pack,used}' IS DISTINCT FROM (used-1)::text
       OR r#>>'{turn,supplies}' IS DISTINCT FROM (6-v)::text
       OR r#>>'{result,outcome}' IS DISTINCT FROM 'rations_given' THEN
      RAISE EXCEPTION 'gift preview mismatch % %',q,r; END IF;
  END LOOP;
  RAISE SQLSTATE 'PXI05' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'PXI05' THEN NULL; END;
END $$;

-- Hunger, stocks, and lodging are three separate decisions. Scene text
-- and the handbook alone cannot create a purchase or a reservation.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); z jsonb; q jsonb; s jsonb;
  room jsonb:='{"npc":"ada","room":"room","safe_rest":true}';
BEGIN
 BEGIN
  IF (SELECT instructions FROM cairn.instant_start) NOT LIKE '%cairn.actions%preview%execute%'
    OR cairn.play_help('aktionen') NOT LIKE '%Zustimmung%'
    OR cairn.play_help('handel') LIKE '%Altpreise siehe cairn.guide_prices%' THEN
    RAISE EXCEPTION 'missing action guidance'; END IF;
  PERFORM cairn.play(cid,-1,'start','Market','{"name":"At the inn","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET coins=20,supplies=0 WHERE id=cid;
  PERFORM cairn.play(cid,2,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,3,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,4,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  PERFORM cairn.play(cid,5,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}');
  s:=cairn.scene(cid,6,'Ein Gast spricht von einer Suppe für drei Gold.');
  IF (s @> '{"turn":{"place_key":"a","coins":20,"supplies":0,"version":7}}') IS NOT TRUE
     OR cairn.preview(cid,7,'camp',room)->>'code' IS DISTINCT FROM 'NO_LOCAL_OFFER'
     OR cairn.preview(cid,7,'relieve','{"need":"food"}')->>'code' IS DISTINCT FROM 'NOT_HUNGRY' THEN
    RAISE EXCEPTION 'scene or catalog granted a mechanical benefit'; END IF;
  PERFORM cairn.play(cid,7,'deprive','Hunger','{"need":"food"}');
  IF cairn.preview(cid,8,'relieve','{"need":"food"}')->>'code' IS DISTINCT FROM 'NO_RATIONS' THEN
    RAISE EXCEPTION 'ate from empty pack'; END IF;
  q:=cairn.preview(cid,8,'buy','{"npc":"ada","product":"supplies","quantity":1}');
  z:=cairn.execute(cid,8,q->>'action_id');
  IF (z @> '{"turn":{"pack":{"needs":["food"]},"coins":10,"supplies":3}}') IS NOT TRUE
     OR (cairn.actions(cid,'food')->'available' @> '[{"option":"relieve"}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'buy incorrectly relieved hunger %',z; END IF;
  q:=cairn.preview(cid,9,'relieve','{"need":"food"}');
  z:=cairn.execute(cid,9,q->>'action_id');
  IF (z @> '{"turn":{"pack":{"deprived":false},"coins":10,"supplies":2}}') IS NOT TRUE
     OR cairn.preview(cid,10,'relieve','{"need":"water"}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'incorrect meal %',z; END IF;
  s:=cairn.lodging_offer(cid,10,'ada','room',true);
  IF s IS DISTINCT FROM cairn.lodging_offer(cid,10,'ada','room',true)
     OR (cairn.actions(cid,'food')->'available' @> '[{"option":"camp","offer":{"total_gold":10}}]') IS NOT TRUE
     OR cairn.preview(cid,11,'camp',room||'{"safe_rest":false}')->>'allowed' IS DISTINCT FROM 'false'
     OR cairn.preview(cid,11,'camp',room||'{"price":3}')->>'allowed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'invalid lodging lookup or validation'; END IF;
  q:=cairn.preview(cid,11,'camp',room);
  IF (q @> '{"changes":{"minutes":480,"coins":{"after":0},"supplies":{"after":2}}}') IS NOT TRUE
     OR s->'turn' IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'wrong lodging preview %',q; END IF;
  z:=cairn.execute(cid,11,q->>'action_id');
  IF (z @> '{"turn":{"coins":0,"supplies":2,"version":12},"result":{"detail":{"time_advanced":8,"paid":10}}}') IS NOT TRUE
     OR cairn.execute(cid,11,q->>'action_id') IS DISTINCT FROM z
     OR cairn.cancel_quote(cid,q->>'action_id')->>'code' IS DISTINCT FROM 'ALREADY_EXECUTED' THEN
    RAISE EXCEPTION 'overnight stay charged incorrectly %',z; END IF;
  PERFORM cairn.lodging_offer(cid,12,'ada','room',false);
  IF cairn.preview(cid,13,'camp',room)->>'code' IS DISTINCT FROM 'NO_LOCAL_OFFER' THEN
    RAISE EXCEPTION 'room still available after withdrawal'; END IF;
  RAISE SQLSTATE 'QAR01' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QAR01' THEN NULL; END;
END $$;

DO $$
DECLARE cid uuid:=gen_random_uuid(); q jsonb; z jsonb; bad jsonb;
  room jsonb:='{"npc":"ada","room":"private","safe_rest":true}';
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Road','{"name":"Accommodation","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  UPDATE cairn.campaigns SET coins=200 WHERE id=cid;
  PERFORM cairn.play(cid,2,'mount','Mule','{"key":"pony","role":"mule","name":"Flint"}');
  PERFORM cairn.play(cid,3,'hire','Guide','{"key":"ida","role":"local_guide","name":"Ida","days":2}');
  PERFORM cairn.play(cid,4,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,5,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,6,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
  PERFORM cairn.lodging_offer(cid,7,'ada','private',true);
  UPDATE cairn.campaigns SET coins=80,supplies=1 WHERE id=cid;
  IF cairn.preview(cid,8,'camp',room)->>'code' IS DISTINCT FROM 'CHOOSE_FEED' THEN
    RAISE EXCEPTION 'skipped decision about party'; END IF;
  FOR bad IN SELECT value FROM jsonb_array_elements('[null,{},["board:pony"],["ida","board:ida"],["stable:ida"],["ida","pony"],[3]]') LOOP
    IF cairn.preview(cid,8,'camp',room||jsonb_build_object('feed',bad))->>'allowed' IS DISTINCT FROM 'false' THEN
      RAISE EXCEPTION 'invalid feeding choice %',bad; END IF;
  END LOOP;
  q:=cairn.preview(cid,8,'camp',room||'{"feed":["board:ida","stable:pony"]}');
  IF (q @> '{"offer":{"total_gold":40},"changes":{"minutes":480,"coins":{"after":40},"supplies":{"after":1}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'wrong private room price %',q; END IF;
  z:=cairn.execute(cid,8,q->>'action_id');
  IF (z @> '{"turn":{"coins":40,"supplies":1},"result":{"detail":{"paid":40,"stalls":1}}}') IS NOT TRUE THEN
    RAISE EXCEPTION 'wrong private room settlement %',z; END IF;
  PERFORM cairn.play(cid,9,'take','Feed','{"item":"animal_feed","quantity":1}');
  q:=cairn.preview(cid,10,'camp',room||'{"feed":["ida","fodder:pony"]}');
  z:=cairn.execute(cid,10,q->>'action_id');
  IF (z @> '{"turn":{"coins":5,"supplies":0},"result":{"detail":{"paid":35,"party_meals":1}}}') IS NOT TRUE
    OR (SELECT remaining FROM cairn.power_stock WHERE campaign_id=cid AND item='animal_feed') IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'wrong fodder settlement % %',q,z; END IF;
  RAISE SQLSTATE 'QAR02' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QAR02' THEN NULL; END;
END $$;

-- Every stockable handbook product must settle at the displayed rate in
-- both directions. The configured inventory stays empty between products.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); data jsonb; q jsonb; z jsonb; g record; v int:=5; n int:=0;
BEGIN
 BEGIN
  PERFORM cairn.play(cid,-1,'start','Market','{"name":"Prices","hero":"Mara"}');
  PERFORM cairn.play(cid,1,'ready','Begin');
  PERFORM cairn.play(cid,2,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,3,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,4,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Stock","location":"a"}');
  FOR g IN SELECT * FROM cairn.handbook_market WHERE action='shop_offer' ORDER BY code LOOP
    UPDATE cairn.campaigns SET coins=999,supplies=0 WHERE id=cid;
    data:=jsonb_build_object('npc','ada','product',g.code,'quantity',1);
    PERFORM cairn.play(cid,v,'shop_offer','Goods',data||'{"pricing":"guide"}');
    q:=cairn.preview(cid,v+1,'buy',data);
    z:=cairn.execute(cid,v+1,q->>'action_id');
    IF (q#>>'{offer,total_gold}')::int IS DISTINCT FROM g.buy_price
      OR (z#>>'{turn,coins}')::int IS DISTINCT FROM 999-g.buy_price
      OR z#>>'{result,detail,stock}' IS DISTINCT FROM '0' THEN
      RAISE EXCEPTION 'buy price or stock diverged % %',g.code,q; END IF;
    q:=cairn.preview(cid,v+2,'sell',data);
    z:=cairn.execute(cid,v+2,q->>'action_id');
    IF (q#>>'{offer,total_gold}')::int IS DISTINCT FROM g.sell_price
      OR (z#>>'{turn,coins}')::int IS DISTINCT FROM 999-g.buy_price+g.sell_price
      OR z#>>'{result,detail,stock}' IS DISTINCT FROM '1'
      OR z#>'{turn,inventory}' IS DISTINCT FROM '[]'::jsonb OR z#>>'{turn,supplies}' IS DISTINCT FROM '0' THEN
      RAISE EXCEPTION 'sell price or stock diverged % %',g.code,q; END IF;
    v:=v+3; n:=n+1;
  END LOOP;
  IF n<>70 THEN RAISE EXCEPTION 'incomplete handbook coverage'; END IF;
  RAISE SQLSTATE 'QAR03' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QAR03' THEN NULL; END;
END $$;

-- Existing pre-fighter games still use weight. A combat decision, absent
-- campaign or malformed request must never look like an empty shop.
DO $$
DECLARE
  cid uuid:=gen_random_uuid(); q jsonb; z jsonb; data jsonb:='{"npc":"ada","product":"coil_rope","quantity":1}';
BEGIN
 BEGIN
  IF cairn.actions(cid,'food')->>'code' IS DISTINCT FROM 'UNKNOWN_CAMPAIGN' THEN
    RAISE EXCEPTION 'unavailable game reported as empty'; END IF;
  PERFORM cairn.create_campaign(cid,'Test','Mara',1,1,0,'Market');
  PERFORM cairn.play(cid,0,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
  PERFORM cairn.play(cid,1,'travel','First placement','{"to":"a"}');
  PERFORM cairn.play(cid,2,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Stock","location":"a"}');
  PERFORM cairn.play(cid,3,'shop_offer','Goods',data);
  IF cairn.actions(cid,NULL)->>'code' IS DISTINCT FROM 'UNKNOWN_CATEGORY'
    OR cairn.preview(cid,4,'buy','null')->>'code' IS DISTINCT FROM 'INVALID_DATA'
    OR cairn.preview(cid,4,NULL,NULL)->>'code' IS DISTINCT FROM 'INVALID_DATA' THEN
    RAISE EXCEPTION 'accepted malformed input'; END IF;
  q:=cairn.preview(cid,4,'buy',data);
  z:=cairn.execute(cid,4,q->>'action_id');
  IF q#>>'{changes,load_unit}' IS DISTINCT FROM 'weight' OR z#>>'{turn,coins}' IS DISTINCT FROM '2'
    OR (cairn.actions(cid,'inventory')->'available' @> '[{"option":"drop"}]') IS NOT TRUE THEN
    RAISE EXCEPTION 'legacy buy % %',q,z; END IF;
  PERFORM cairn.play(cid,5,'open_encounter','Fight','{"foe":"Bandit","threat":1}');
  IF cairn.turn(cid)->>'mandatory_action' IS DISTINCT FROM 'combat'
     OR cairn.actions(cid,'trade')->'available' IS DISTINCT FROM '[]'::jsonb
     OR cairn.preview(cid,6,'sell',data)->>'code' IS DISTINCT FROM 'MANDATORY_ACTION' THEN
    RAISE EXCEPTION 'traded in legacy encounter'; END IF;
  RAISE SQLSTATE 'QAR04' USING MESSAGE='rollback';
 EXCEPTION WHEN SQLSTATE 'QAR04' THEN NULL; END;
END $$;
