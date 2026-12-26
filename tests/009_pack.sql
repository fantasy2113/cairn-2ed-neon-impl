-- A legacy campaign switches from weight to slots when the hero becomes ready.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  before_turn jsonb;
  reply jsonb;
  rolled jsonb;
  attempt record;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Backpack","hero":"Mara"}');
    PERFORM cairn.manage(cid,1,gen_random_uuid(),'take','Four staves','walking_staff',4);
    IF NOT (cairn.inventory_snapshot(cid) @> '{"capacity":8,"used":8}') THEN
      RAISE EXCEPTION 'changed legacy capacity or staff weight'; END IF;
    BEGIN
      PERFORM cairn.manage(cid,2,gen_random_uuid(),'take','Excess weight','coil_rope',1);
      RAISE SQLSTATE 'PZ911' USING MESSAGE='legacy weight bypass';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    reply := cairn.play(cid,2,'ready','Prepare');
    rolled := reply#>'{turn,fighter,max_hp}';
    IF (reply#>'{turn,pack}' @> '{"capacity":10,"used":4,"free":6,"backpack":true,
                "fatigue":0,"coin_slots":0,"full":false}') IS NOT TRUE
       OR (reply#>'{turn,inventory}' @> '[{"code":"walking_staff","quantity":4,"slots":1}]') IS NOT TRUE
       THEN RAISE EXCEPTION 'incorrect conversion to slots'; END IF;
    reply := cairn.play(cid,3,'backpack','Set down pack','{"worn":false}');
    IF (reply#>'{turn,pack}' @> '{"capacity":4,"used":4,"free":0,"backpack":false}') IS NOT TRUE
       OR reply#>'{turn,fighter,hp}' IS DISTINCT FROM rolled THEN
      RAISE EXCEPTION 'four slots without pack must leave HP intact'; END IF;
    BEGIN
      PERFORM cairn.manage(cid,4,gen_random_uuid(),'take','Too much','wood_axe',1);
      RAISE SQLSTATE 'PZ911' USING MESSAGE='direct manage bypassed backpack limit';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.play(cid,4,'take','Chalk','{"item":"chalk","quantity":2}');
    PERFORM cairn.play(cid,5,'backpack','Wear pack','{"worn":true}');
    PERFORM cairn.play(cid,6,'take','Two axes','{"item":"wood_axe","quantity":2}');
    PERFORM cairn.play(cid,7,'take','Bow','{"item":"bow","quantity":1}');
    PERFORM cairn.play(cid,8,'equip','Use bow','{"weapon":"bow"}');
    PERFORM cairn.manage(cid,9,gen_random_uuid(),'take','Heavy armor','plate',1);
    before_turn := cairn.turn(cid);
    IF (before_turn->'pack' @> '{"capacity":10,"used":10,"free":0,"full":true}') IS NOT TRUE
       OR (before_turn->'inventory' @> '[{"code":"chalk","quantity":2,"slots":0},
          {"code":"wood_axe","quantity":2,"slots":1},{"code":"plate","slots":2},{"code":"bow","slots":2}]') IS NOT TRUE
       OR (before_turn->'fighter' @> '{"hp":0,"scars":[]}') IS NOT TRUE
       OR before_turn#>'{fighter,max_hp}' IS DISTINCT FROM rolled THEN
      RAISE EXCEPTION 'wrong load, HP or scar at ten slots'; END IF;
    FOR attempt IN SELECT * FROM (VALUES
      ('take','{"item":"coil_rope","quantity":1}'::jsonb),
      ('drop','{"item":"bow","quantity":1}'),
      ('breathe','{"safe_water":true}'),('backpack','{"worn":false}'),
      ('backpack','{"worn":"true"}'),('backpack','{"worn":true,"extra":1}')
    ) AS bad(kind,payload) LOOP
      BEGIN
        PERFORM cairn.play(cid,10,attempt.kind,'Reject',attempt.payload);
        RAISE SQLSTATE 'PZ911' USING MESSAGE='unexpected success for '||attempt.kind;
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    IF before_turn IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'rejection mutated turn'; END IF;
    reply := cairn.play(cid,10,'drop','Leave plate','{"item":"plate","quantity":1}');
    IF reply#>>'{turn,pack,free}' IS DISTINCT FROM '2' OR reply#>>'{turn,fighter,hp}' IS DISTINCT FROM '0'
       THEN RAISE EXCEPTION 'unloading freed wrong space or healed automatically'; END IF;
    reply := cairn.play(cid,11,'breathe','Drink','{"safe_water":true}');
    IF reply#>'{turn,fighter,hp}' IS DISTINCT FROM rolled OR reply->'turn' IS DISTINCT FROM cairn.turn(cid)
       THEN RAISE EXCEPTION 'failed to recover after unloading'; END IF;
    RAISE SQLSTATE 'PZ910' USING MESSAGE='roll back pack fixture';
  EXCEPTION WHEN SQLSTATE 'PZ910' THEN NULL;
  END;
END $$;

-- Check the post-transaction purse and items together, including coin-only loot.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  axe jsonb := '{"npc":"trader","product":"wood_axe","quantity":1}';
  reply jsonb;
  prior_turn jsonb;
  offers jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Purse","hero":"Mara"}');
    UPDATE cairn.campaigns SET coins=99 WHERE id=cid;
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Port','{"key":"port","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,3,'travel','Docks','{"to":"port"}');
    PERFORM cairn.play(cid,4,'npc_add','Trader','{"key":"trader","name":"Trader","location":"port","description":"Seller"}');
    PERFORM cairn.play(cid,5,'shop_offer','Axe for sale',axe);
    PERFORM cairn.play(cid,6,'take','Ropes','{"item":"coil_rope","quantity":8}');
    PERFORM cairn.play(cid,7,'take','Swords','{"item":"sword","quantity":2}');
    PERFORM cairn.play(cid,8,'loot_register','Coin','{"key":"coin","coins":1,"supplies":0,"quantity":0}');
    PERFORM cairn.play(cid,9,'loot_register','Cache','{"key":"cache","coins":1,"supplies":0,"item":"walking_staff","quantity":1}');
    prior_turn := cairn.turn(cid);
    IF prior_turn#>>'{pack,coin_slots}' IS DISTINCT FROM '0'
       OR cairn.economy_snapshot(cid)->'claimable' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'coin-only loot needs room at the 100-coin boundary'; END IF;
    BEGIN
      PERFORM cairn.play(cid,10,'loot_claim','Overflow','{"key":"coin"}');
      RAISE SQLSTATE 'PZ913' USING MESSAGE='coin-only overflow accepted';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    BEGIN
      PERFORM cairn.play(cid,10,'buy','Overflow',axe);
      RAISE SQLSTATE 'PZ913' USING MESSAGE='overloaded purchase accepted';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    IF prior_turn IS DISTINCT FROM cairn.turn(cid)
       OR EXISTS (SELECT FROM cairn.rewards WHERE campaign_id=cid AND claimed_version IS NOT NULL)
       OR (SELECT quantity FROM cairn.shop_stock WHERE campaign_id=cid) IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'failed claim or purchase was not atomic'; END IF;
    PERFORM cairn.play(cid,10,'drop','Discard sword','{"item":"sword","quantity":1}');
    offers := cairn.economy_snapshot(cid)->'claimable';
    IF jsonb_array_length(offers) IS DISTINCT FROM 1 OR offers#>>'{0,source_key}' IS DISTINCT FROM 'coin'
       THEN RAISE EXCEPTION 'combined loot must fit both the purse and the staff'; END IF;
    PERFORM cairn.play(cid,11,'breathe','Drink','{"safe_water":true}');
    reply := cairn.play(cid,12,'loot_claim','Coin','{"key":"coin"}');
    IF (reply->'turn' @> '{"coins":100,"pack":{"used":10,"coin_slots":1},"fighter":{"hp":0}}') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,12,'loot_claim','Coin','{"key":"coin"}') THEN
      RAISE EXCEPTION 'claim, HP clamp or replay at 100 coins failed'; END IF;
    -- The purchase simultaneously frees one purse slot and adds a one-slot axe.
    reply := cairn.play(cid,13,'buy','Axe',axe);
    IF (reply->'turn' @> '{"pack":{"used":10,"coin_slots":0},"inventory":[{"code":"wood_axe","quantity":1}]}') IS NOT TRUE
       THEN RAISE EXCEPTION 'purchase ignored freed purse slot'; END IF;
    PERFORM cairn.play(cid,14,'equip','Wield axe','{"weapon":"wood_axe"}');
    BEGIN
      PERFORM cairn.play(cid,15,'sell','Equipped axe',axe);
      RAISE SQLSTATE 'PZ913' USING MESSAGE='sold equipped axe';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.play(cid,15,'equip','Stow axe');
    reply := cairn.play(cid,16,'sell','Sell axe',axe);
    IF reply#>>'{turn,pack,used}' IS DISTINCT FROM '9' OR reply#>>'{result,detail,stock}' IS DISTINCT FROM '1'
       OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>18 THEN
      RAISE EXCEPTION 'sale failed to free item slot or restore stock'; END IF;
    RAISE SQLSTATE 'PZ912' USING MESSAGE='roll back purse fixture';
  EXCEPTION WHEN SQLSTATE 'PZ912' THEN NULL;
  END;
END $$;

-- Strictly more than one day, multiple causes, legacy fatigue and night costs.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  water jsonb := '{"need":"water"}';
  night jsonb := '{"safe_rest":true}';
  reply jsonb;
  command uuid := gen_random_uuid();
  before_turn jsonb;
BEGIN
  BEGIN
    IF (SELECT api_version FROM cairn.instant_start)<>9 OR (SELECT api_version FROM cairn.start_context)<>9
       OR position('release' IN cairn.play_help('gepäck'))=0 THEN RAISE EXCEPTION 'missing help'; END IF;
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Thirst","hero":"Mara"}');
    BEGIN
      PERFORM cairn.play(cid,1,'exhaust','No fighter');
      RAISE SQLSTATE 'PZ915' USING MESSAGE='fatigue before ready';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.fighters SET unit=unit || '{"hp":0,"str":2}'::jsonb WHERE campaign_id=cid;
    reply := cairn.pack_action(cid,2,command,'deprive','Thirst',water);
    IF reply IS DISTINCT FROM cairn.pack_action(cid,2,command,'deprive','Thirst',water) THEN
      RAISE EXCEPTION 'direct replay diverged'; END IF;
    BEGIN
      PERFORM cairn.pack_action(cid,2,command,'relieve','Water',water);
      RAISE SQLSTATE 'PZ915' USING MESSAGE='changed command accepted';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    BEGIN
      PERFORM cairn.pack_action(cid,2,gen_random_uuid(),'relieve','Water',water);
      RAISE SQLSTATE 'PZ915' USING MESSAGE='stale version accepted';
    EXCEPTION WHEN serialization_failure THEN NULL;
    END;
    BEGIN
      PERFORM cairn.combat_action(cid,3,gen_random_uuid(),'breathe','Drink','{"safe_water":true}');
      RAISE SQLSTATE 'PZ915' USING MESSAGE='deprived HP recovery';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    BEGIN
      PERFORM cairn.play(cid,3,'care','Infirmary','{"supplied_healer":true}');
      RAISE SQLSTATE 'PZ915' USING MESSAGE='deprived attribute recovery';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.clock_action(cid,3,gen_random_uuid(),'wait','Wait',12);
    PERFORM cairn.play(cid,4,'deprive','Another need','{"need":"other"}');
    PERFORM cairn.play(cid,5,'relieve','Spring',water);
    reply := cairn.play(cid,6,'wait','Day','{"hours":12}');
    IF (reply#>'{turn,pack}' @> '{"fatigue":0,"due_in":1,"deprived":true,"needs":["other"]}') IS NOT TRUE THEN
      RAISE EXCEPTION '24 h or overlapping deprivation %',reply; END IF;
    reply := cairn.play(cid,7,'wait','Hour','{"hours":1}');
    IF (reply#>'{turn,pack}' @> '{"fatigue":1,"due_in":24,"used":1}') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,7,'wait','Hour','{"hours":1}') THEN
      RAISE EXCEPTION '25 h or repeated clock action'; END IF;
    PERFORM cairn.play(cid,8,'wait','Wait','{"hours":12}');
    reply := cairn.play(cid,9,'wait','Wait','{"hours":11}');
    IF reply#>>'{turn,pack,fatigue}' IS DISTINCT FROM '1' THEN RAISE EXCEPTION '48 h'; END IF;
    reply := cairn.play(cid,10,'explore','Walk','{"hours":1}');
    IF (reply#>'{turn,pack}' @> '{"fatigue":2,"due_in":24}') IS NOT TRUE THEN RAISE EXCEPTION '49 h'; END IF;
    before_turn := cairn.turn(cid);
    BEGIN
      PERFORM cairn.play(cid,11,'camp','No supplies',night);
      RAISE SQLSTATE 'PZ915' USING MESSAGE='unfed camp';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    IF before_turn IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'changed after rejected camp'; END IF;
    UPDATE cairn.campaigns SET supplies=3 WHERE id=cid;
    PERFORM cairn.play(cid,11,'skip_camp','No sleep');
    BEGIN
      PERFORM cairn.play(cid,12,'skip_camp','Still the same night');
      RAISE SQLSTATE 'PZ915' USING MESSAGE='double charge for skipping camp';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    reply := cairn.play(cid,12,'camp','Safe overnight',night);
    IF (reply->'turn' @> '{"supplies":2,"pack":{"fatigue":3,"deprived":true,"needs":["other"]}}') IS NOT TRUE
       OR reply#>>'{result,outcome}' IS DISTINCT FROM 'still_deprived' THEN RAISE EXCEPTION 'other need lost'; END IF;
    PERFORM cairn.play(cid,13,'relieve','Remedy','{"need":"other"}');
    reply := cairn.play(cid,14,'camp','Rest',night);
    IF (reply->'turn' @> '{"supplies":1,"pack":{"fatigue":0,"needs":[],"deprived":false,"due_in":null},"fighter":{"hp":0}}') IS NOT TRUE
       OR (SELECT elapsed_hours FROM cairn.campaigns WHERE id=cid)<>65
       OR (reply#>'{result,detail}' @> '{"from_hour":17,"to_hour":1,"crossed_midnight":true}') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,14,'camp','Rest',night) THEN
      RAISE EXCEPTION 'camp charged twice or healed HP'; END IF;
    PERFORM cairn.play(cid,15,'breathe','Spring','{"safe_water":true}');
    PERFORM cairn.play(cid,16,'exhaust','Fatigue');
    reply := cairn.play(cid,17,'care','Healer','{"supplied_healer":true}');
    IF reply#>>'{turn,pack,fatigue}' IS DISTINCT FROM '0' OR reply#>>'{turn,pack,deprived}'<>'false'
      THEN RAISE EXCEPTION 'provided care or rest did not clear fatigue'; END IF;
    RAISE SQLSTATE 'PZ914' USING MESSAGE='roll back deprivation';
  EXCEPTION WHEN SQLSTATE 'PZ914' THEN NULL;
  END;
END $$;

-- Food deprivation starts at the missed boundary, not the end of the command.
-- Treating scars cannot erase another active need.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  reply jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Hunger","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.campaigns SET supplies=0,elapsed_hours=10 WHERE id=cid;
    reply := cairn.play(cid,2,'wait','Hungry','{"hours":6}');
    IF (reply->'turn' @> '{"health":5,"clock":{"fatigue":1},"pack":{"deprived":true,"needs":["food"],"due_in":21,"fatigue":0}}') IS NOT TRUE
       THEN RAISE EXCEPTION 'missed meal %',reply; END IF;
    UPDATE cairn.fighters SET unit=cairn.take_scar(unit || '{"hp":0}'::jsonb,11)->'unit' WHERE campaign_id=cid;
    reply := cairn.play(cid,3,'heal_scar','Healer','{"index":1}');
    IF (reply->'turn' @> '{"status":"active","fighter":{"hp":0,"deprived":true},"pack":{"deprived":true,"due_in":21}}') IS NOT TRUE
       THEN RAISE EXCEPTION 'scar cleared another need'; END IF;
    UPDATE cairn.campaigns SET supplies=2 WHERE id=cid;
    UPDATE cairn.fighters SET unit=cairn.take_scar(unit,3)->'unit' WHERE campaign_id=cid;
    reply := cairn.play(cid,4,'relieve','Eat','{"need":"food"}');
    IF (reply->'turn' @> '{"supplies":1,"pack":{"deprived":true,"due_in":21}}') IS NOT TRUE
       OR reply#>'{turn,pack,needs}' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'scar deprivation lost'; END IF;
    PERFORM cairn.play(cid,5,'heal_scar','A few hours of rest','{"index":2}');
    reply := cairn.play(cid,6,'skip_camp','No sleep');
    IF (reply#>'{turn,pack}' @> '{"fatigue":1,"due_in":25,"needs":["sleep"]}') IS NOT TRUE THEN
      RAISE EXCEPTION 'missed camp did not start new interval'; END IF;
    reply := cairn.play(cid,7,'camp','Sleep','{"safe_rest":true}');
    IF (reply->'turn' @> '{"supplies":0,"pack":{"fatigue":0,"deprived":false,"due_in":null}}') IS NOT TRUE
       OR reply#>'{turn,pack,needs}' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'sleep remains'; END IF;
    RAISE SQLSTATE 'PZ916' USING MESSAGE='roll back scar and meal fixture';
  EXCEPTION WHEN SQLSTATE 'PZ916' THEN NULL;
  END;
END $$;

-- A safe watch heals scar 3 once, including when thirst persists.
DO $$
DECLARE
  cid uuid;
  answer jsonb;
  rolled int;
  old_max int;
  prior int;
BEGIN
  BEGIN
    FOREACH prior IN ARRAY ARRAY[0,1] LOOP
      cid := gen_random_uuid();
      PERFORM cairn.play(cid,-1,'start','Road','{"name":"Rest","hero":"Mara"}');
      PERFORM cairn.play(cid,1,'ready','Begin');
      PERFORM cairn.play(cid,2,'exhaust','Climb');
      IF prior=1 THEN PERFORM cairn.play(cid,3,'deprive','Thirst','{"need":"water"}'); END IF;
      UPDATE cairn.fighters SET unit=cairn.take_scar(unit || '{"hp":0}'::jsonb,3)->'unit'
        WHERE campaign_id=cid RETURNING (unit->>'max_hp')::int INTO old_max;
      BEGIN
        PERFORM cairn.play(cid,3+prior,'camp','Interrupted','{"safe_rest":false}');
        RAISE SQLSTATE 'PZ923' USING MESSAGE='accepted interrupted camp';
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
      answer := cairn.play(cid,3+prior,'camp','Sleep','{"safe_rest":true}');
      rolled := (answer#>>'{result,detail,healed,0,scar,recovery_dice,0}')::int;
      IF rolled IS NULL OR rolled NOT BETWEEN 1 AND 6
        OR (answer#>>'{turn,fighter,max_hp}')::int IS DISTINCT FROM old_max+rolled
        OR (answer#>>'{turn,pack,fatigue}')::int IS DISTINCT FROM prior
        OR (answer#>>'{turn,pack,deprived}')::boolean IS DISTINCT FROM (prior=1)
        OR (answer#>'{result,detail}' @> '{"from_hour":8,"to_hour":16,"crossed_midnight":false}') IS NOT TRUE
        OR answer IS DISTINCT FROM cairn.play(cid,3+prior,'camp','Sleep','{"safe_rest":true}') THEN
        RAISE EXCEPTION 'scar 3, clock or repeated camp %',answer;
      END IF;
      answer := cairn.play(cid,4+prior,'camp','Second rest','{"safe_rest":true}');
      IF answer#>'{result,detail,healed}' IS DISTINCT FROM '[]'::jsonb
         OR (answer#>>'{turn,fighter,max_hp}')::int IS DISTINCT FROM old_max+rolled THEN
        RAISE EXCEPTION 'healed scar twice'; END IF;
    END LOOP;
    RAISE SQLSTATE 'PZ922' USING MESSAGE='roll back safe camp';
  EXCEPTION WHEN SQLSTATE 'PZ922' THEN NULL;
  END;
END $$;

-- Do not decide a loss for the player. Preserve pending choices across
-- scenes and retries. Dropping the primary weapon promotes the other one.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  picked jsonb := '{"item":"sword"}';
  state jsonb;
  reply jsonb;
  first_result jsonb;
  bad record;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Climb","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Eight ropes','{"item":"coil_rope","quantity":8}');
    PERFORM cairn.play(cid,3,'take','Sword','{"item":"sword","quantity":1}');
    PERFORM cairn.play(cid,4,'take','Dagger','{"item":"dagger","quantity":1}');
    PERFORM cairn.play(cid,5,'take','Petty','{"item":"gloves","quantity":1}');
    PERFORM cairn.play(cid,6,'equip','Wield both','{"weapon":"sword","offhand":"dagger"}');
    reply := cairn.play(cid,7,'exhaust','Climb');
    first_result := reply->'result';
    IF reply#>>'{result,outcome}' IS DISTINCT FROM 'choose_drop' OR
       (reply#>'{turn,pack}' @> '{"pending":true,"used":10,"fatigue":0}') IS NOT TRUE THEN
      RAISE EXCEPTION 'did not wait for a decision'; END IF;
    PERFORM cairn.play(cid,8,'scene','On a ledge');
    state := cairn.turn(cid);
    IF position('release' IN state->>'next')=0 THEN RAISE EXCEPTION 'missing drop prompt'; END IF;
    FOR bad IN SELECT * FROM (VALUES
      ('release','{"item":"gloves"}'::jsonb),('release','{"item":"tent"}'),('release','{"item":"coins"}'),
      ('release','{"item":"sword","quantity":1}'),('drop','{"item":"coil_rope","quantity":1}'),
      ('camp','{"safe_rest":true}'),('save','{"attribute":"wil"}'),('exhaust','{}'),
      ('fight','{"name":"Foe","str":9,"wil":9,"hp":5,"armor":1,"die":4}')
    ) AS badcases(kind,payload) LOOP
      BEGIN
        PERFORM cairn.play(cid,9,bad.kind,'Blocked',bad.payload);
        RAISE SQLSTATE 'PZ919' USING MESSAGE='pending choice bypassed by '||bad.kind;
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    BEGIN
      PERFORM cairn.clock_action(cid,9,gen_random_uuid(),'wait','Wait',1);
      RAISE SQLSTATE 'PZ919' USING MESSAGE='direct API advanced during a pending choice';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    IF state IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'lost pending decision'; END IF;
    reply := cairn.play(cid,9,'release','Leave sword',picked);
    IF (reply->'turn' @> '{"fighter":{"gear":{"weapon":"dagger"},"die":6,"second_die":0,"hp":0},
                         "pack":{"used":10,"pending":false,"fatigue":1}}') IS NOT TRUE
       OR (reply#>'{turn,fighter,gear}') ? 'offhand'
       OR reply IS DISTINCT FROM cairn.play(cid,9,'release','Leave sword',picked)
       OR EXISTS(SELECT 1 FROM cairn.inventory WHERE campaign_id=cid AND item_code='sword')
       OR cairn.play(cid,7,'exhaust','Climb')->'result' IS DISTINCT FROM first_result
       OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>11 THEN
      RAISE EXCEPTION 'release, retry or equipment mismatch %',reply; END IF;
    PERFORM cairn.play(cid,10,'retire','New hero','{"name":"B","vigor":1,"finesse":1,"insight":0}');
    PERFORM cairn.play(cid,11,'roll','Roll');
    reply := cairn.play(cid,12,'ready','Begin');
    IF (reply#>'{turn,pack}' @> '{"fatigue":0,"used":0,"pending":false}') IS NOT TRUE
       OR (SELECT inventory->>'fatigue' FROM cairn.character_history WHERE campaign_id=cid) IS DISTINCT FROM '1'
       OR (SELECT inventory->>'used' FROM cairn.character_history WHERE campaign_id=cid) IS DISTINCT FROM '10' THEN
      RAISE EXCEPTION 'successor or archived load incorrect'; END IF;
    RAISE SQLSTATE 'PZ918' USING MESSAGE='roll back forced drop';
  EXCEPTION WHEN SQLSTATE 'PZ918' THEN NULL;
  END;
END $$;

-- Pending clock charge, purse-only choice and all-Fatigue saturation.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  reply jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Full","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Ten ropes','{"item":"coil_rope","quantity":10}');
    PERFORM cairn.play(cid,3,'deprive','Water','{"need":"water"}');
    PERFORM cairn.play(cid,4,'wait','Wait','{"hours":12}');
    PERFORM cairn.play(cid,5,'wait','Wait','{"hours":12}');
    reply := cairn.play(cid,6,'wait','Thirst','{"hours":1}');
    IF (reply#>'{turn,pack}' @> '{"pending":true,"fatigue":0,"used":10,"due_in":24}') IS NOT TRUE THEN
      RAISE EXCEPTION 'clock forced drop missing'; END IF;
    PERFORM cairn.play(cid,7,'release','One rope','{"item":"coil_rope"}');
    PERFORM cairn.play(cid,8,'drop','Remaining ropes','{"item":"coil_rope","quantity":9}');
    PERFORM cairn.play(cid,9,'relieve','Water','{"need":"water"}');
    PERFORM cairn.play(cid,10,'backpack','Leave pack','{"worn":false}');
    UPDATE cairn.campaigns SET coins=110 WHERE id=cid;
    PERFORM cairn.play(cid,11,'exhaust','Climb');
    PERFORM cairn.play(cid,12,'exhaust','Climb');
    PERFORM cairn.play(cid,13,'exhaust','Climb');
    reply := cairn.play(cid,14,'release','Leave surplus','{"item":"coins"}');
    IF reply#>>'{result,detail,coins_dropped}' IS DISTINCT FROM '11'
       OR (reply->'turn' @> '{"coins":99,"pack":{"used":4,"fatigue":4,"pending":false}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'purse release mismatch'; END IF;
    reply := cairn.play(cid,15,'exhaust','Climb');
    IF reply#>>'{result,outcome}' IS DISTINCT FROM 'fatigue_at_limit' OR
       reply#>>'{turn,pack,pending}' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'no item to drop'; END IF;
    PERFORM cairn.play(cid,16,'backpack','Retrieve pack','{"worn":true}');
    FOR i IN 17..22 LOOP
      reply := cairn.play(cid,i,'exhaust','Climb');
    END LOOP;
    IF (reply->'turn' @> '{"fighter":{"hp":0},"pack":{"used":10,"fatigue":10,"pending":false}}') IS NOT TRUE
      THEN RAISE EXCEPTION 'maximum fatigue'; END IF;
    reply := cairn.play(cid,23,'camp','Rest','{"safe_rest":true}');
    IF (reply#>'{turn,pack}' @> '{"free":10,"fatigue":0}') IS NOT TRUE THEN RAISE EXCEPTION 'stuck at maximum fatigue'; END IF;
    PERFORM cairn.play(cid,24,'close','End');
    BEGIN
      PERFORM cairn.play(cid,25,'exhaust','After closure');
      RAISE SQLSTATE 'PZ921' USING MESSAGE='closed campaign modified';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    RAISE SQLSTATE 'PZ920' USING MESSAGE='roll back saturation';
  EXCEPTION WHEN SQLSTATE 'PZ920' THEN NULL;
  END;
END $$;
