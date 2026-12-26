-- Two quiet searches in the same room produce one event. The original roll
-- must survive retries, including a retry after the dungeon has been left.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  entry jsonb := '{"room":"Krypta"}';
  search_data jsonb := '{"action":"search","target":"Altar"}';
  reply jsonb;
  rolled jsonb;
  state jsonb;
  answer jsonb;
  face int;
  v int := 6;
  bad record;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Crypt","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    reply := cairn.play(cid,2,'enter','Descend',entry);
    IF (reply->'turn' @> '{"version":3,"dungeon":{"room":"Krypta","turns":0,"room_turns":0,
        "light":{"source":"dark"},"pending":null}}') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,2,'enter','Descend',entry) THEN
      RAISE EXCEPTION 'wrong initial dungeon or duplicate entry'; END IF;
    reply := cairn.play(cid,3,'light','Skylight','{"source":"ambient"}');
    IF (reply#>'{turn,dungeon}' @> '{"turns":0,"room_turns":0,"light":{"source":"ambient"},"pending":null}') IS NOT TRUE
       OR reply#>>'{result,detail,event}' IS NOT NULL THEN RAISE EXCEPTION 'ambient light spent a turn'; END IF;
    reply := cairn.play(cid,4,'delve','Inspect',search_data);
    IF (reply#>'{turn,dungeon}' @> '{"turns":1,"room_turns":1,"pending":null}') IS NOT TRUE
       OR reply#>>'{result,detail,event}' IS NOT NULL THEN RAISE EXCEPTION 'first quiet search rolled'; END IF;
    rolled := cairn.play(cid,5,'delve','Inspect',search_data);
    state := rolled->'turn';
    face := (rolled#>>'{result,detail,event,face}')::int;
    IF (face BETWEEN 1 AND 6) IS NOT TRUE
       OR rolled#>'{result,detail,event,reasons}' IS DISTINCT FROM '["linger"]'::jsonb
       OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid AND version BETWEEN 3 AND 6
           AND result#>>'{detail,event,face}' IS NOT NULL)<>1
       OR (state @> '{"version":6,"dungeon":{"turns":2,"room_turns":2}}') IS NOT TRUE
       OR state IS DISTINCT FROM cairn.turn(cid)
       OR rolled IS DISTINCT FROM cairn.play(cid,5,'delve','Inspect',search_data) THEN
      RAISE EXCEPTION 'missing or unstable second-turn roll %',rolled; END IF;
    IF face<6 THEN
      IF state#>'{dungeon,pending,face}' IS DISTINCT FROM to_jsonb(face) THEN
        RAISE EXCEPTION 'unresolved event was lost'; END IF;
      FOR bad IN SELECT * FROM (VALUES ('delve',search_data),('leave','{}'::jsonb)) AS attempts(kind,data) LOOP
        BEGIN
          PERFORM cairn.play(cid,v,bad.kind,'Bypass',bad.data);
          RAISE SQLSTATE 'PD121' USING MESSAGE='bypassed pending event via '||bad.kind;
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
      END LOOP;
      answer := CASE face WHEN 4 THEN '{"choice":"other"}'::jsonb
                          WHEN 5 THEN '{"choice":"ration"}'::jsonb ELSE '{}'::jsonb END;
      reply := cairn.play(cid,v,'resolve','The party deals with the disturbance',answer);
      IF (reply#>'{turn,dungeon}' @> '{"turns":2,"room_turns":2,"pending":null}') IS NOT TRUE
         OR reply IS DISTINCT FROM cairn.play(cid,v,'resolve','The party deals with the disturbance',answer) THEN
        RAISE EXCEPTION 'event resolution changed counters or replay'; END IF;
      v := v+1;
    ELSIF state#>'{dungeon,pending}' IS DISTINCT FROM 'null'::jsonb THEN
      RAISE EXCEPTION 'face six should leave no pending event';
    END IF;
    reply := cairn.play(cid,v,'leave','Outside');
    IF reply#>'{turn,dungeon}' IS DISTINCT FROM 'null'::jsonb
       OR reply IS DISTINCT FROM cairn.play(cid,v,'leave','Outside')
       OR cairn.play(cid,5,'delve','Inspect',search_data) IS DISTINCT FROM
          jsonb_build_object('result',rolled->'result','turn',reply->'turn')
       OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>v+2 THEN
      RAISE EXCEPTION 'exit or historical replay changed dungeon history'; END IF;
    RAISE SQLSTATE 'PD122' USING MESSAGE='roll back dungeon replay';
  EXCEPTION WHEN SQLSTATE 'PD122' THEN NULL;
  END;
END $$;

-- The ordinary clock and healing commands cannot bypass dungeon turns.
-- Give the fighter missing HP, one Fatigue and a valid travel destination.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  rest_data jsonb := '{"action":"rest","safe":true}';
  state jsonb;
  reply jsonb;
  bad record;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Shelter","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Port','{"key":"port","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,3,'exhaust','Climb');
    UPDATE cairn.fighters SET unit=unit || '{"hp":0}'::jsonb WHERE campaign_id=cid;
    PERFORM cairn.play(cid,4,'enter','Descend','{"room":"Krypta"}');
    BEGIN
      PERFORM cairn.play(cid,5,'delve','Rest in darkness',rest_data);
      RAISE SQLSTATE 'PD123' USING MESSAGE='restored HP in darkness';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    state := cairn.play(cid,5,'light','Skylight','{"source":"ambient"}')->'turn';
    FOR bad IN SELECT * FROM (VALUES
      ('camp','{"safe_rest":true}'::jsonb),('rest','{}'),('breathe','{"safe_water":true}'),
      ('travel','{"to":"port"}'),('wait','{"hours":1}'),('explore','{"hours":1}'),
      ('resolve','{}'),('delve','{"action":"rest"}'),('delve','{"action":"rest","safe":false}')
    ) AS attempts(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,6,bad.kind,'Bypass',bad.data);
        RAISE SQLSTATE 'PD123' USING MESSAGE='accepted '||bad.kind||' '||bad.data;
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    IF state IS DISTINCT FROM cairn.turn(cid) OR (state @> '{"fighter":{"hp":0},"pack":{"fatigue":1}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'blocked action changed state'; END IF;
    reply := cairn.play(cid,6,'delve','Safe alcove',rest_data);
    IF reply#>'{turn,fighter,hp}' IS DISTINCT FROM state#>'{fighter,max_hp}'
       OR (reply->'turn' @> '{"pack":{"fatigue":1},"dungeon":{"turns":1,"room_turns":1}}') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,6,'delve','Safe alcove',rest_data) THEN
      RAISE EXCEPTION 'wrong dungeon rest or retry'; END IF;
    RAISE SQLSTATE 'PD124' USING MESSAGE='roll back dungeon rest';
  EXCEPTION WHEN SQLSTATE 'PD124' THEN NULL;
  END;
END $$;

-- A room change restarts the local count while the expedition continues.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  state jsonb;
  bad jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Passage","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'enter','Descend','{"room":"Krypta"}');
    state := cairn.play(cid,3,'light','Skylight','{"source":"ambient"}')->'turn';
    FOR bad IN SELECT value FROM jsonb_array_elements('[
      {},{"action":"fly"},{"action":"search"},{"action":"move"},
      {"action":"move","feet":-1},{"action":"move","feet":41},
      {"action":"move","feet":"40"},{"action":"move","feet":0},{"action":"search","target":"Altar","room":"Hall"},
      {"action":"rush"},{"action":"rush","feet":0},{"action":"rush","feet":121},
      {"action":"move","feet":1,"zone":"false"},{"action":"move","feet":1,"noisy":1},
      {"action":"move","feet":1,"reckless":[]}
    ]') LOOP
      BEGIN
        PERFORM cairn.play(cid,4,'delve','Invalid',bad);
        RAISE SQLSTATE 'PD125' USING MESSAGE='invalid delve accepted '||bad;
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    IF state IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid movement mutated dungeon'; END IF;
    PERFORM cairn.play(cid,4,'delve','Cross','{"action":"move","feet":40}');
    state := cairn.play(cid,5,'delve','Door','{"action":"move","feet":1,"room":"Hall"}')->'turn';
    IF (state->'dungeon' @> '{"room":"Hall","turns":2,"room_turns":1,"pending":null}') IS NOT TRUE THEN
      RAISE EXCEPTION 'quiet room change inherited the old counter'; END IF;
    state := cairn.play(cid,6,'delve','Run','{"action":"rush","feet":120,"room":"Vault","noisy":true,"reckless":true}');
    IF (state#>'{turn,dungeon}' @> '{"room":"Vault","turns":3,"room_turns":1}') IS NOT TRUE
       OR (state#>'{result,detail,event,reasons}' @> '["rush","noisy","reckless"]') IS NOT TRUE
       OR ((state#>>'{result,detail,event,face}')::int BETWEEN 1 AND 6) IS NOT TRUE THEN
      RAISE EXCEPTION 'rush lost its destination, turn or event'; END IF;
    RAISE SQLSTATE 'PD126' USING MESSAGE='roll back dungeon movement';
  EXCEPTION WHEN SQLSTATE 'PD126' THEN NULL;
  END;
END $$;

-- A third ignition still provides light and occupies a slot. Leaving
-- extinguishes the flame and preserves any partial stack for the next visit.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  v int := 4;
  reply jsonb;
  bad text;
  info jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Torches","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Prepare');
    PERFORM cairn.play(cid,2,'take','Two torches','{"item":"torch","quantity":2}');
    PERFORM cairn.play(cid,3,'enter','Steps','{"room":"Krypta"}');
    SELECT cairn.light_info(d) INTO STRICT info FROM cairn.dungeons d WHERE campaign_id=cid;
    IF (info @> '{"source":"dark","torch_uses":6,"oil_uses":0,"lamp":false}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong initial light %',info; END IF;
    FOR n IN 1..6 LOOP
      reply := cairn.play(cid,v,'light','Ignite','{"source":"torch"}');
      IF reply IS DISTINCT FROM cairn.play(cid,v,'light','Ignite','{"source":"torch"}') THEN
        RAISE EXCEPTION 'unstable ignition replay'; END IF;
      v := v+1;
      IF n=1 THEN
        FOREACH bad IN ARRAY ARRAY['torch','ambient','lamp'] LOOP
          BEGIN
            PERFORM cairn.play(cid,v,'light','Switch',jsonb_build_object('source',bad));
            RAISE SQLSTATE 'PZ121' USING MESSAGE='switched burning torch to '||bad;
          EXCEPTION WHEN raise_exception THEN NULL;
          END;
        END LOOP;
      END IF;
      SELECT cairn.light_info(d) INTO STRICT info FROM cairn.dungeons d WHERE campaign_id=cid;
      IF (info @> jsonb_build_object('source','torch','torch_uses',6-n)) IS NOT TRUE
         OR reply#>'{result,detail,light}' IS DISTINCT FROM info
         OR (reply#>>'{turn,pack,used}')::int IS DISTINCT FROM 2-(n-1)/3 THEN
        RAISE EXCEPTION 'wrong torch stock while lit on ignition %',n; END IF;
      IF n IN (1,3) THEN
        PERFORM cairn.play(cid,v,'leave','Back outside');
        v := v+1;
        PERFORM cairn.play(cid,v,'enter','Return','{"room":"Krypta"}');
      ELSIF n=6 THEN
        -- Force the loss event on the final ignition for a deterministic check.
        UPDATE cairn.dungeons SET pending='{"face":4,"kind":"loss"}',last_event='{"face":4,"kind":"loss"}'
          WHERE campaign_id=cid;
        reply := cairn.play(cid,v,'resolve','Wind','{"choice":"dark"}');
        IF reply IS DISTINCT FROM cairn.play(cid,v,'resolve','Wind','{"choice":"dark"}') OR
           (reply#>'{result,detail,light}' @> '{"source":"dark","torch_uses":0}') IS NOT TRUE THEN
          RAISE EXCEPTION 'event loss or replay did not consume the last torch exactly once'; END IF;
      ELSE
        reply := cairn.play(cid,v,'light','Snuff','{"source":"dark"}');
        IF reply IS DISTINCT FROM cairn.play(cid,v,'light','Snuff','{"source":"dark"}') THEN
          RAISE EXCEPTION 'unstable snuff replay'; END IF;
      END IF;
      v := v+1;
      SELECT cairn.light_info(d) INTO STRICT info FROM cairn.dungeons d WHERE campaign_id=cid;
      IF (info @> jsonb_build_object('source','dark','torch_uses',6-n)) IS NOT TRUE
         OR (cairn.inventory_snapshot(cid)->>'used')::int IS DISTINCT FROM 2-n/3 THEN
        RAISE EXCEPTION 'wrong stock after snuffing torch on ignition %',n; END IF;
    END LOOP;
    FOREACH bad IN ARRAY ARRAY['torch','dark','firefly',NULL] LOOP
      BEGIN
        PERFORM cairn.play(cid,v,'light','Invalid source',jsonb_build_object('source',bad));
        RAISE SQLSTATE 'PZ121' USING MESSAGE='invalid light accepted';
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    PERFORM cairn.play(cid,v,'light','Daylight','{"source":"ambient"}');
    SELECT cairn.light_info(d) INTO STRICT info FROM cairn.dungeons d WHERE campaign_id=cid;
    IF (info @> '{"source":"ambient","torch_uses":0,"oil_uses":0}') IS NOT TRUE THEN
      RAISE EXCEPTION 'ambient light changed stock'; END IF;
    RAISE SQLSTATE 'PZ120' USING MESSAGE='roll back torches';
  EXCEPTION WHEN SQLSTATE 'PZ120' THEN NULL;
  END;
END $$;

-- Empty oil cans disappear immediately. The lamp survives the last use.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  v int := 5;
  reply jsonb;
  info jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Lamp","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Prepare');
    PERFORM cairn.play(cid,2,'take','Oil','{"item":"kit_olkanne","quantity":2}');
    PERFORM cairn.play(cid,3,'enter','Steps','{"room":"Krypta"}');
    BEGIN
      PERFORM cairn.play(cid,4,'light','Oil alone','{"source":"lamp"}');
      RAISE SQLSTATE 'PZ121' USING MESSAGE='lit lamp with oil alone';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.play(cid,4,'take','Lamp','{"item":"storm_lamp","quantity":1}');
    FOR n IN 1..12 LOOP
      reply := cairn.play(cid,v,'light','Lamp','{"source":"lamp"}');
      IF reply IS DISTINCT FROM cairn.play(cid,v,'light','Lamp','{"source":"lamp"}') THEN
        RAISE EXCEPTION 'unstable lamp replay'; END IF;
      SELECT cairn.light_info(d) INTO STRICT info FROM cairn.dungeons d WHERE campaign_id=cid;
      IF (info @> jsonb_build_object('source','lamp','oil_uses',12-n,'lamp',true)) IS NOT TRUE
         OR reply#>'{result,detail,light}' IS DISTINCT FROM info
         OR (reply#>>'{turn,pack,used}')::int IS DISTINCT FROM 3-n/6 THEN
        RAISE EXCEPTION 'wrong oil or slots on ignition %',n; END IF;
      PERFORM cairn.play(cid,v+1,'light','Snuff','{"source":"dark"}');
      v := v+2;
    END LOOP;
    BEGIN
      PERFORM cairn.play(cid,v,'light','Lamp alone','{"source":"lamp"}');
      RAISE SQLSTATE 'PZ121' USING MESSAGE='lit lamp with no oil';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    RAISE SQLSTATE 'PZ120' USING MESSAGE='roll back lamp';
  EXCEPTION WHEN SQLSTATE 'PZ120' THEN NULL;
  END;
END $$;

-- Direct API calls share the inventory guard. Losing a spare keeps partial
-- uses, losing the entire unlit stack clears them, including between visits.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  trade jsonb := '{"npc":"trader","product":"torch","quantity":1}';
  saved jsonb;
  info jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Stock","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Prepare');
    PERFORM cairn.play(cid,2,'location_add','Port','{"key":"port","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,3,'travel','Docks','{"to":"port"}');
    PERFORM cairn.play(cid,4,'npc_add','Trader','{"key":"trader","name":"Trader","location":"port","description":"Seller"}');
    PERFORM cairn.play(cid,5,'shop_offer','Torches',trade);
    PERFORM cairn.play(cid,6,'take','Torches','{"item":"torch","quantity":2}');
    PERFORM cairn.play(cid,7,'take','Oil','{"item":"kit_olkanne","quantity":2}');
    PERFORM cairn.play(cid,8,'take','Lamp','{"item":"storm_lamp","quantity":1}');
    PERFORM cairn.play(cid,9,'enter','Steps','{"room":"Krypta"}');
    PERFORM cairn.play(cid,10,'light','Ignite','{"source":"torch"}');
    PERFORM cairn.play(cid,11,'drop','Spare torch','{"item":"torch","quantity":1}');
    saved := cairn.turn(cid);
    BEGIN
      PERFORM cairn.manage(cid,12,gen_random_uuid(),'drop','Burning torch','torch',1);
      RAISE SQLSTATE 'PZ121' USING MESSAGE='dropped burning torch';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    BEGIN
      PERFORM cairn.economy_action(cid,12,gen_random_uuid(),'sell','Burning torch',trade);
      RAISE SQLSTATE 'PZ121' USING MESSAGE='sold burning torch';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    SELECT cairn.light_info(d) INTO STRICT info FROM cairn.dungeons d WHERE campaign_id=cid;
    IF saved IS DISTINCT FROM cairn.turn(cid) OR (info @> '{"source":"torch","torch_uses":2}') IS NOT TRUE
       OR (SELECT quantity FROM cairn.shop_stock WHERE campaign_id=cid) IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'lit torch protection, partial stack or atomicity failed'; END IF;
    PERFORM cairn.play(cid,12,'leave','Back outside');
    PERFORM cairn.play(cid,13,'sell','Old torch',trade);
    PERFORM cairn.play(cid,14,'take','New torch','{"item":"torch","quantity":1}');
    PERFORM cairn.play(cid,15,'enter','Return','{"room":"Krypta"}');
    PERFORM cairn.play(cid,16,'light','Ignite lamp','{"source":"lamp"}');
    BEGIN
      PERFORM cairn.play(cid,17,'drop','Burning lamp','{"item":"storm_lamp","quantity":1}');
      RAISE SQLSTATE 'PZ121' USING MESSAGE='dropped burning lamp';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.play(cid,17,'drop','Spare oil','{"item":"kit_olkanne","quantity":1}');
    SELECT cairn.light_info(d) INTO STRICT info FROM cairn.dungeons d WHERE campaign_id=cid;
    IF (info @> '{"source":"lamp","torch_uses":3,"oil_uses":5}') IS NOT TRUE THEN
      RAISE EXCEPTION 'incorrect remaining uses after changing stacks %',info; END IF;
    PERFORM cairn.play(cid,18,'drop','Last oil','{"item":"kit_olkanne","quantity":1}');
    PERFORM cairn.play(cid,19,'take','Fresh oil','{"item":"kit_olkanne","quantity":1}');
    SELECT cairn.light_info(d) INTO STRICT info FROM cairn.dungeons d WHERE campaign_id=cid;
    IF (info @> '{"source":"lamp","oil_uses":6}') IS NOT TRUE THEN
      RAISE EXCEPTION 'losing the can extinguished lamp or charged new can'; END IF;
    PERFORM cairn.play(cid,20,'light','Snuff','{"source":"dark"}');
    PERFORM cairn.play(cid,21,'light','Torch','{"source":"torch"}');
    PERFORM cairn.play(cid,22,'leave','Back outside');
    PERFORM cairn.play(cid,23,'retire','Rest','{"name":"Ben","vigor":1,"finesse":1,"insight":0}');
    PERFORM cairn.play(cid,24,'roll','Roll');
    PERFORM cairn.play(cid,25,'ready','Prepare');
    PERFORM cairn.play(cid,26,'take','New torch','{"item":"torch","quantity":1}');
    PERFORM cairn.play(cid,27,'enter','Return','{"room":"Krypta"}');
    SELECT cairn.light_info(d) INTO STRICT info FROM cairn.dungeons d WHERE campaign_id=cid AND generation=2;
    IF (info @> '{"source":"dark","torch_uses":3,"oil_uses":0,"lamp":false}') IS NOT TRUE
       OR EXISTS(SELECT FROM cairn.dungeons d WHERE campaign_id=cid AND generation=1 AND cairn.light_info(d) IS NOT NULL)
       THEN RAISE EXCEPTION 'fuel leaked across generations'; END IF;
    RAISE SQLSTATE 'PZ120' USING MESSAGE='roll back stock';
  EXCEPTION WHEN SQLSTATE 'PZ120' THEN NULL;
  END;
END $$;

-- Pending Fatigue prevents normal snuffing. Explicitly releasing the last
-- burning item must remain possible and remove its light in the same event.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  reply jsonb;
  info jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Release","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Prepare');
    PERFORM cairn.play(cid,2,'take','Torches','{"item":"torch","quantity":2}');
    PERFORM cairn.play(cid,3,'enter','Steps','{"room":"Krypta"}');
    PERFORM cairn.play(cid,4,'light','Ignite','{"source":"torch"}');
    PERFORM cairn.play(cid,5,'take','Fill pack','{"item":"coil_rope","quantity":8}');
    PERFORM cairn.play(cid,6,'exhaust','Cost');
    PERFORM cairn.play(cid,7,'release','Spare','{"item":"torch"}');
    SELECT cairn.light_info(d) INTO STRICT info FROM cairn.dungeons d WHERE campaign_id=cid;
    IF (info @> '{"source":"torch","torch_uses":2}') IS NOT TRUE THEN
      RAISE EXCEPTION 'release of spare altered lit torch'; END IF;
    PERFORM cairn.play(cid,8,'exhaust','Cost');
    reply := cairn.play(cid,9,'release','Last torch','{"item":"torch"}');
    SELECT cairn.light_info(d) INTO STRICT info FROM cairn.dungeons d WHERE campaign_id=cid;
    IF (info @> '{"source":"dark","torch_uses":0}') IS NOT TRUE
       OR (reply#>'{turn,pack}' @> '{"pending":false,"fatigue":2,"used":10}') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,9,'release','Last torch','{"item":"torch"}') THEN
      RAISE EXCEPTION 'final release did not clear light and pending loss atomically'; END IF;
    RAISE SQLSTATE 'PZ120' USING MESSAGE='roll back release';
  EXCEPTION WHEN SQLSTATE 'PZ120' THEN NULL;
  END;
END $$;

-- Panic outside combat uses current WIL. A subsequent calm attempt
-- never restores HP, even on a success. No profile means no panic action.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  risk jsonb := '{"cause":"darkness"}';
  bad record;
  before_turn jsonb;
  reply jsonb;
  passed boolean;
  expected jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Tunnel","hero":"Mara"}');
    BEGIN
      PERFORM cairn.play(cid,1,'panic','No profile',risk);
      RAISE SQLSTATE 'PP121' USING MESSAGE='accepted panic without a fighter';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.fighters SET unit=unit || '{"wil":2}'::jsonb WHERE campaign_id=cid;
    before_turn := cairn.turn(cid);
    FOR bad IN SELECT * FROM (VALUES
      ('calm','{}'::jsonb),('panic','{}'),('panic','{"cause":null}'),
      ('panic','{"cause":"other"}'),('panic','{"cause":"fear","alone":"true"}'),
      ('panic','{"cause":"fear","alone":null}'),('panic','{"cause":"darkness","roll":1}')
    ) x(kind,payload) LOOP
      BEGIN
        PERFORM cairn.play(cid,2,bad.kind,'Blocked',bad.payload);
        RAISE SQLSTATE 'PP121' USING MESSAGE='accepted invalid panic action';
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    IF before_turn IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'changed turn on rejection'; END IF;
    reply := cairn.play(cid,2,'panic','Darkness',risk);
    passed := cairn.save_success((reply#>>'{result,panic,roll}')::int,2);
    expected := before_turn->'fighter';
    IF NOT passed THEN expected := expected || '{"panicked":true,"hp":0}'::jsonb; END IF;
    IF passed IS NULL OR (reply#>'{result,panic}' @> '{"cause":"darkness","alone":true,"target":2}') IS NOT TRUE
       OR (reply#>>'{result,panic,success}')::boolean IS DISTINCT FROM passed
       OR reply#>>'{result,outcome}' IS DISTINCT FROM (CASE WHEN passed THEN 'panic_resisted' ELSE 'panicked' END)
       OR reply#>'{turn,fighter}' IS DISTINCT FROM expected OR reply->'result' ? 'counter'
       OR reply#>'{turn,health}' IS DISTINCT FROM before_turn->'health'
       OR reply IS DISTINCT FROM cairn.play(cid,2,'panic','Darkness',risk) THEN
      RAISE EXCEPTION 'panic effect, save or replay'; END IF;
    -- Exercise the remaining branches regardless of the natural save.
    UPDATE cairn.fighters SET unit=unit || '{"panicked":true,"hp":0}'::jsonb WHERE campaign_id=cid;
    before_turn := cairn.turn(cid);
    expected := cairn.panic_check(cid,before_turn->'fighter','darkness',true);
    IF expected->>'already_panicked' IS DISTINCT FROM 'true' OR expected ? 'roll'
       OR expected->'unit' IS DISTINCT FROM before_turn->'fighter' THEN
      RAISE EXCEPTION 'repeated risk changed panic'; END IF;
    FOR bad IN SELECT * FROM (VALUES
      ('panic',risk),('breathe','{"safe_water":true}'),('calm','{"success":true}')
    ) x(kind,payload) LOOP
      BEGIN
        PERFORM cairn.play(cid,3,bad.kind,'Blocked',bad.payload);
        RAISE SQLSTATE 'PP121' USING MESSAGE='bypassed panic';
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    IF before_turn IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'panic bypass changed turn'; END IF;
    reply := cairn.play(cid,3,'calm','Regain control');
    passed := cairn.save_success((reply#>>'{result,calm,roll}')::int,2);
    IF passed IS NULL OR reply#>>'{result,calm,target}' IS DISTINCT FROM '2'
       OR (reply#>>'{result,calm,success}')::boolean IS DISTINCT FROM passed
       OR (reply#>>'{turn,fighter,panicked}')::boolean IS DISTINCT FROM (NOT passed)
       OR reply#>>'{turn,fighter,hp}' IS DISTINCT FROM '0' OR reply->'result' ? 'counter'
       OR reply#>>'{result,outcome}' IS DISTINCT FROM (CASE WHEN passed THEN 'calmed' ELSE 'panicked' END)
       OR reply IS DISTINCT FROM cairn.play(cid,3,'calm','Regain control') THEN
      RAISE EXCEPTION 'incorrect calm effect or replay'; END IF;
    UPDATE cairn.fighters SET unit=cairn.take_scar(unit || '{"panicked":true}'::jsonb,11)->'unit'
      WHERE campaign_id=cid;
    reply := cairn.play(cid,4,'heal_scar','Lifesaving care','{"index":1}');
    IF (reply#>'{turn,fighter}' @> '{"status":"ready","panicked":true,"hp":0}') IS NOT TRUE THEN
      RAISE EXCEPTION 'scar treatment bypassed panic'; END IF;
    RAISE SQLSTATE 'PP122' USING MESSAGE='roll back panic';
  EXCEPTION WHEN SQLSTATE 'PP122' THEN NULL;
  END;
END $$;

-- Only the current, confirmed bond protects a hero acting alone.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  risk jsonb := '{"cause":"fear"}';
  reply jsonb;
  u jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Dream","hero":"Lio"}');
    u := cairn.play(cid,1,'ready','Begin')#>'{turn,fighter}';
    INSERT INTO cairn.character_origins(campaign_id,generation,data)
      VALUES(cid,1,'{"bonds":[{"face":6},{"face":13}]}');
    reply := cairn.panic_check(cid,u,'fear',true);
    IF NOT reply ? 'roll' OR reply ? 'immune' THEN RAISE EXCEPTION 'unconfirmed immunity'; END IF;
    UPDATE cairn.character_origins SET confirmed=true WHERE campaign_id=cid;
    reply := cairn.play(cid,2,'panic','Alone',risk);
    IF (reply->'result' @> '{"outcome":"panic_immune","panic":{"immune":true,"bond":13,"alone":true}}') IS NOT TRUE
       OR reply#>'{result,panic}' ? 'roll' OR reply#>'{turn,fighter}' IS DISTINCT FROM u THEN
      RAISE EXCEPTION 'missing immunity'; END IF;
    reply := cairn.play(cid,3,'panic','With others','{"cause":"fear","alone":false}');
    IF (reply#>'{result,panic}' ? 'roll') IS NOT TRUE OR reply#>'{result,panic}' ? 'immune' THEN
      RAISE EXCEPTION 'solo immunity with others'; END IF;
    PERFORM cairn.play(cid,4,'retire','Pass on','{"name":"Orin","vigor":1,"finesse":1,"insight":0}');
    PERFORM cairn.play(cid,5,'roll','Successor');
    PERFORM cairn.play(cid,6,'ready','Begin');
    reply := cairn.play(cid,7,'panic','Alone',risk);
    IF (reply#>'{result,panic}' ? 'roll') IS NOT TRUE OR reply#>'{result,panic}' ? 'immune' THEN
      RAISE EXCEPTION 'successor inherited immunity'; END IF;
    RAISE SQLSTATE 'PP123' USING MESSAGE='roll back bond';
  EXCEPTION WHEN SQLSTATE 'PP123' THEN NULL;
  END;
END $$;

-- Skipping the first round can be fatal. For subsequent tests, open
-- a separate fight with enough HP to survive either initiative result.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  enemy jsonb := '{"name":"Scout","hp":30,"str":14,"wil":9,"armor":1,"die":4}';
  reply jsonb;
  foe_before jsonb;
  attack_data jsonb;
  risk jsonb := '{"cause":"surrounded"}';
  passed boolean;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Ambush","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    BEGIN
      UPDATE cairn.fighters SET unit=unit || '{"panicked":true,"hp":0,"str":1}'::jsonb WHERE campaign_id=cid;
      reply := cairn.play(cid,2,'fight','Ambush',enemy);
      IF (reply->'result' @> '{"first_round_skipped":true,"counter":{"str_loss":1}}') IS NOT TRUE
         OR reply->'result' ? 'initiative' OR reply#>>'{turn,status}' IS DISTINCT FROM 'dead'
         OR cairn.active_encounter(cid) IS NOT NULL OR reply IS DISTINCT FROM cairn.play(cid,2,'fight','Ambush',enemy)
         THEN RAISE EXCEPTION 'skipped opening, counter or lock'; END IF;
      RAISE SQLSTATE 'PP124' USING MESSAGE='roll back opening';
    EXCEPTION WHEN SQLSTATE 'PP124' THEN NULL;
    END;
    PERFORM cairn.play(cid,2,'take','Swords','{"item":"sword","quantity":2}');
    UPDATE cairn.fighters SET unit=unit || '{"hp":10,"max_hp":10,"wil":2}'::jsonb WHERE campaign_id=cid;
    foe_before := cairn.play(cid,3,'fight','Ambush',enemy)#>'{turn,foe}';
    -- A failed first-round panic can end combat outright. Isolate that
    -- outcome from the tests of later rounds.
    BEGIN
      UPDATE cairn.fighters SET foe=jsonb_set(foe,'{round}','1') WHERE campaign_id=cid RETURNING foe INTO foe_before;
      reply := cairn.play(cid,4,'panic','No way out',risk);
      IF (reply#>'{result,panic}' @> '{"cause":"surrounded","target":2}') IS NOT TRUE
         OR (reply->'result' ? 'counter') IS DISTINCT FROM
            (foe_before->>'round'='1' AND reply#>>'{result,panic,success}'='false')
         OR (NOT reply->'result' ? 'counter' AND reply#>'{turn,foe}' IS DISTINCT FROM foe_before)
         OR reply IS DISTINCT FROM cairn.play(cid,4,'panic','No way out',risk) THEN
        RAISE EXCEPTION 'extra counter or lost foe'; END IF;
      RAISE SQLSTATE 'PP128';
    EXCEPTION WHEN SQLSTATE 'PP128' THEN NULL;
    END;
    UPDATE cairn.fighters SET foe=jsonb_set(foe,'{round}','2') WHERE campaign_id=cid RETURNING foe INTO foe_before;
    reply := cairn.play(cid,4,'panic','No way out',risk);
    IF reply->'result' ? 'counter' OR reply#>'{turn,foe}' IS DISTINCT FROM foe_before THEN
      RAISE EXCEPTION 'later panic charged an extra enemy turn'; END IF;
    UPDATE cairn.fighters SET unit=unit || '{"panicked":true,"hp":0}'::jsonb WHERE campaign_id=cid;
    BEGIN
      PERFORM cairn.play(cid,5,'attack','Invalid mode','{"mode":"invalid"}');
      RAISE SQLSTATE 'PP125' USING MESSAGE='accepted invalid attack mode';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    -- Roll each possible response back before trying the next action,
    -- because even a single counter can incapacitate this fighter.
    FOR attack_data IN SELECT payload || '{"draw":{"weapon":"sword","offhand":"sword"}}'::jsonb
      FROM (VALUES ('{}'::jsonb),('{"mode":"enhanced"}')) x(payload) LOOP
      BEGIN
        reply := cairn.play(cid,5,'attack','Both swords',attack_data);
        IF reply#>>'{result,attack,mode}' IS DISTINCT FROM 'impaired'
           OR jsonb_array_length(reply#>'{result,attack,dice}') IS DISTINCT FROM 2
           OR EXISTS(SELECT FROM jsonb_array_elements_text(reply#>'{result,attack,dice}') d
                     WHERE d.value::int NOT BETWEEN 1 AND 4)
           OR reply#>>'{result,counter,mode}' IS DISTINCT FROM 'normal'
           OR reply#>>'{turn,fighter,hp}' IS DISTINCT FROM '0' THEN
          RAISE EXCEPTION 'impaired dual attack or counter'; END IF;
        RAISE SQLSTATE 'PP126' USING MESSAGE='roll back attack';
      EXCEPTION WHEN SQLSTATE 'PP126' THEN NULL;
      END;
    END LOOP;
    reply := cairn.play(cid,5,'calm','Regain control');
    passed := cairn.save_success((reply#>>'{result,calm,roll}')::int,2);
    IF passed IS NULL OR (reply#>>'{result,calm,success}')::boolean IS DISTINCT FROM passed
       OR (reply#>>'{turn,fighter,panicked}')::boolean IS DISTINCT FROM (NOT passed)
       OR reply#>>'{turn,fighter,hp}' IS DISTINCT FROM '0'
       OR reply#>>'{result,counter,mode}' IS DISTINCT FROM 'normal'
       OR (reply#>>'{turn,status}'='active' AND
           (reply#>>'{turn,foe,round}')::int IS DISTINCT FROM (foe_before->>'round')::int+1)
       OR reply IS DISTINCT FROM cairn.play(cid,5,'calm','Regain control') THEN
      RAISE EXCEPTION 'calm must cost exactly one action'; END IF;
    RAISE SQLSTATE 'PP127' USING MESSAGE='roll back duel';
  EXCEPTION WHEN SQLSTATE 'PP127' THEN NULL;
  END;
END $$;

-- Force rare choices only inside rollback fixtures. Pending data is
-- never supplied by a caller in the actual game.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  first jsonb; reply jsonb; state jsonb; payload jsonb;
  n int;
BEGIN
  BEGIN
    IF (SELECT api_version FROM cairn.instant_start)<>12 OR (SELECT api_version FROM cairn.start_context)<>12
       OR (SELECT count(*) FROM cairn.dungeon_events)<>6
       OR position('delve' IN cairn.play_help('dungeon'))=0
       OR position('choice' IN cairn.play_help('ereignis'))=0 THEN RAISE EXCEPTION 'missing startup or help'; END IF;
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Bell","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'enter','Threshold','{"room":"Gate"}');
    PERFORM cairn.play(cid,3,'light','Window','{"source":"ambient"}');
    PERFORM cairn.play(cid,4,'delve','Work','{"action":"search","target":"Bell","steps":2}');
    BEGIN
      PERFORM cairn.play(cid,5,'delve','Cheat','{"action":"search","target":"Bell","steps":1}');
      RAISE SQLSTATE 'PC120' USING MESSAGE='changed search duration';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    first := cairn.play(cid,5,'delve','Listen','{"action":"search","target":"Bell"}');
    IF (first#>'{turn,dungeon,search}' @> '{"done":2,"steps":2,"complete":true}') IS NOT TRUE THEN
      RAISE EXCEPTION 'incomplete search'; END IF;
    UPDATE cairn.dungeons SET pending='{"face":1}',last_event='{"face":1}' WHERE campaign_id=cid;
    payload := '{"reaction":true,"encounters":["A","B","C","D","E","F"]}';
    reply := cairn.play(cid,6,'resolve','Guests',payload);
    n := (reply#>>'{result,detail,encounter_roll}')::int;
    IF n NOT BETWEEN 1 AND 6 OR reply#>'{result,detail,encounter}' IS DISTINCT FROM payload->'encounters'->(n-1)
       OR (reply#>>'{result,detail,reaction,total}')::int IS DISTINCT FROM
          (reply#>>'{result,detail,reaction,dice,0}')::int+(reply#>>'{result,detail,reaction,dice,1}')::int
       OR reply IS DISTINCT FROM cairn.play(cid,6,'resolve','Guests',payload) THEN
      RAISE EXCEPTION 'encounter and reaction must be replayable'; END IF;
    UPDATE cairn.dungeons SET pending='{"face":5}',last_event='{"face":5}' WHERE campaign_id=cid;
    UPDATE cairn.fighters SET unit=unit||'{"hp":0}'::jsonb,pack_fatigue=1 WHERE campaign_id=cid;
    reply := cairn.play(cid,7,'resolve','Rest','{"choice":"rest","safe":true}');
    IF reply#>'{turn,fighter,hp}' IS DISTINCT FROM reply#>'{turn,fighter,max_hp}'
       OR reply#>>'{turn,pack,fatigue}' IS DISTINCT FROM '1'
       OR reply#>>'{turn,dungeon,turns}' IS DISTINCT FROM '3'
       OR (reply#>'{result,detail,event,reasons}' @> '["reroll"]') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,7,'resolve','Rest','{"choice":"rest","safe":true}') THEN
      RAISE EXCEPTION 'event rest needs one more cycle and one event'; END IF;
    UPDATE cairn.dungeons SET pending='{"face":5}',last_event='{"face":5}' WHERE campaign_id=cid;
    UPDATE cairn.fighters SET pack_fatigue=9 WHERE campaign_id=cid;
    INSERT INTO cairn.inventory VALUES(cid,'dagger',1);
    state := cairn.play(cid,8,'resolve','Exhaustion','{"choice":"fatigue"}')->'turn';
    IF (state @> '{"pack":{"pending":true},"dungeon":{"pending":null}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'missing pack decision'; END IF;
    PERFORM cairn.play(cid,9,'release','Lose dagger','{"item":"dagger"}');
    UPDATE cairn.dungeons SET pending='{"face":4}',last_event='{"face":4}' WHERE campaign_id=cid;
    reply := cairn.play(cid,10,'resolve','Darkness','{"choice":"dark","panic":true}');
    IF reply#>>'{turn,dungeon,light,source}' IS DISTINCT FROM 'dark'
       OR (reply#>>'{result,detail,panic,roll}')::int NOT BETWEEN 1 AND 20
       OR reply#>>'{result,detail,panic,cause}' IS DISTINCT FROM 'darkness'
       OR reply IS DISTINCT FROM cairn.play(cid,10,'resolve','Darkness','{"choice":"dark","panic":true}') THEN
      RAISE EXCEPTION 'darkness risk mismatch'; END IF;
    RAISE SQLSTATE 'PC121' USING MESSAGE='roll back forced events';
  EXCEPTION WHEN SQLSTATE 'PC121' THEN NULL;
  END;
END $$;

-- Trap damage reaches the named score directly. Rescue takes the victim
-- outside but restores no scores. A dead character cannot be rescued.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); s jsonb; reply jsonb; damage int; attr text;
  trap jsonb := '{"trigger":"certain","attribute":"dex","die":4}';
  bad jsonb; cmd uuid := gen_random_uuid();
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Pit","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Shield','{"item":"shield","quantity":1}');
    PERFORM cairn.play(cid,3,'equip','Shield','{"shield":"shield"}');
    s := cairn.play(cid,4,'enter','Pit','{"room":"Pit"}')->'turn';
    FOREACH bad IN ARRAY ARRAY['{"die":3}'::jsonb,'{"armor":2}','{"attribute":"hp"}',
                               '{"trigger":"always"}','{"damage":99}','{"die":null}'] LOOP
      BEGIN
        PERFORM cairn.play(cid,5,'trap','Invalid',trap||bad);
        RAISE SQLSTATE 'PC122' USING MESSAGE='invalid trap';
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    BEGIN
      UPDATE cairn.fighters SET unit=unit||'{"dex":12}'::jsonb WHERE campaign_id=cid;
      reply := cairn.play(cid,5,'trap','Darts',trap||'{"armor":1}'::jsonb);
      damage := (reply#>>'{result,detail,damage}')::int;
      IF damage NOT BETWEEN 1 AND 4 OR (reply#>>'{turn,fighter,dex}')::int IS DISTINCT FROM 13-damage
         OR reply#>'{turn,fighter,hp}' IS DISTINCT FROM s#>'{fighter,hp}' OR reply#>>'{turn,dungeon,turns}'<>'0' THEN
        RAISE EXCEPTION 'trap damaged HP or ignored armor'; END IF;
      reply := cairn.play(cid,6,'trap','Wire',trap||'{"trigger":"chance"}'::jsonb);
      IF (reply#>>'{result,detail,triggered}')::boolean IS DISTINCT FROM ((reply#>>'{result,detail,trigger_roll}')::int<=2)
         OR reply IS DISTINCT FROM cairn.play(cid,6,'trap','Wire',trap||'{"trigger":"chance"}'::jsonb) THEN
        RAISE EXCEPTION 'wrong trap trigger or reroll'; END IF;
      RAISE SQLSTATE 'PC123';
    EXCEPTION WHEN SQLSTATE 'PC123' THEN NULL;
    END;
    FOREACH attr IN ARRAY ARRAY['dex','wil','str'] LOOP
      BEGIN
        UPDATE cairn.fighters SET unit=unit||jsonb_build_object(attr,1) WHERE campaign_id=cid;
        reply := cairn.play(cid,5,'trap','Pit',trap||jsonb_build_object('attribute',attr));
        IF reply#>'{turn,fighter,hp}' IS DISTINCT FROM s#>'{fighter,hp}' OR reply->'turn'->'fighter'->>attr<>'0'
           OR reply#>'{turn,fighter,scars}' IS DISTINCT FROM '[]'::jsonb THEN
          RAISE EXCEPTION 'zero score or trap scar'; END IF;
        IF attr='str' THEN
          IF reply#>>'{turn,status}' IS DISTINCT FROM 'dead' OR reply#>>'{turn,health}'<>'0' THEN
            RAISE EXCEPTION 'zero STR survived'; END IF;
        ELSE
          BEGIN
            PERFORM cairn.d20_action(cid,6,cmd,'save','Act','{"attribute":"str"}');
            RAISE SQLSTATE 'PC122' USING MESSAGE='helpless hero acted';
          EXCEPTION WHEN raise_exception THEN NULL;
          END;
          reply := cairn.play(cid,6,'rescue','Carried out','{"assisted":true}');
          IF reply#>'{turn,dungeon}' IS DISTINCT FROM 'null'::jsonb OR reply->'turn'->'fighter'->>attr<>'0' THEN
            RAISE EXCEPTION 'rescue healed the hero'; END IF;
          reply := cairn.play(cid,7,'care','Healer','{"supplied_healer":true}');
          IF (reply->'turn'->'fighter'->>attr)::int<1 THEN RAISE EXCEPTION 'care left hero helpless'; END IF;
        END IF;
        RAISE SQLSTATE 'PC124';
      EXCEPTION WHEN SQLSTATE 'PC124' THEN NULL;
      END;
    END LOOP;
    RAISE SQLSTATE 'PC125' USING MESSAGE='roll back traps';
  EXCEPTION WHEN SQLSTATE 'PC125' THEN NULL;
  END;
END $$;

-- Resolve immediate movement hazards before any end-of-turn roll. A
-- completely helpless, hungry hero can still be helped by others.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  reply jsonb; payload jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Crossing","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'skip_camp','No sleep');
    UPDATE cairn.campaigns SET supplies=0 WHERE id=cid;
    PERFORM cairn.play(cid,3,'enter','Threshold','{"room":"Gate"}');
    payload := '{"action":"rush","feet":100,"room":"Hall","trap":{"trigger":"certain","attribute":"str","die":4}}';
    BEGIN
      UPDATE cairn.fighters SET unit=unit||'{"str":1}'::jsonb WHERE campaign_id=cid;
      reply := cairn.play(cid,4,'delve','Lethal fall',payload);
      IF reply#>>'{turn,status}' IS DISTINCT FROM 'dead' OR reply#>>'{result,detail,event}' IS NOT NULL
         OR reply IS DISTINCT FROM cairn.play(cid,4,'delve','Lethal fall',payload) THEN
        RAISE EXCEPTION 'lethal hazard rolled another event or failed to persist'; END IF;
      reply := cairn.play(cid,5,'replace','Successor','{"name":"B","vigor":1,"finesse":1,"insight":0}');
      IF reply#>>'{turn,dungeon}' IS NOT NULL OR reply#>>'{turn,status}'<>'active' THEN
        RAISE EXCEPTION 'successor inherited dungeon'; END IF;
      RAISE SQLSTATE 'PC126';
    EXCEPTION WHEN SQLSTATE 'PC126' THEN NULL;
    END;
    UPDATE cairn.fighters SET unit=unit||'{"dex":1}'::jsonb WHERE campaign_id=cid;
    payload := jsonb_set(payload,'{trap,attribute}','"dex"');
    reply := cairn.play(cid,4,'delve','Fall',payload);
    IF reply#>>'{turn,status}' IS DISTINCT FROM 'paralyzed' OR reply#>>'{result,detail,event}' IS NOT NULL
       OR (reply#>'{turn,dungeon}' @> '{"room":"Hall","turns":1,"pending":null}') IS NOT TRUE THEN
      RAISE EXCEPTION 'movement hazard event order'; END IF;
    PERFORM cairn.play(cid,5,'rescue','Outside assistance','{"assisted":true}');
    BEGIN
      PERFORM cairn.play(cid,6,'camp','Unassisted','{"safe_rest":true}');
      RAISE SQLSTATE 'PC120' USING MESSAGE='unassisted incapacitated camp';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    reply := cairn.play(cid,6,'camp','Shelter','{"safe_rest":true,"assisted":true}');
    IF reply#>>'{result,detail,provided_rations}' IS DISTINCT FROM '1'
       OR reply#>>'{turn,supplies}' IS DISTINCT FROM '0' OR reply#>>'{turn,status}'<>'paralyzed' THEN
      RAISE EXCEPTION 'assisted camp without supplies failed'; END IF;
    reply := cairn.play(cid,7,'care','Healer','{"supplied_healer":true}');
    IF reply#>>'{turn,status}'<>'active' THEN RAISE EXCEPTION 'healer failed'; END IF;
    RAISE SQLSTATE 'PC127';
  EXCEPTION WHEN SQLSTATE 'PC127' THEN NULL;
  END;
END $$;

-- Pending events wait until combat ends. Outside combat, casting and
-- regaining control each count once, including on identical retries.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); s jsonb; reply jsonb; cmd uuid := gen_random_uuid();
  enemy jsonb := '{"name":"Scout","hp":30,"str":14,"wil":9,"armor":1,"die":4,"noisy":true}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Duel","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'magic_find','Scroll','{"key":"eye","code":"arcane_eye"}');
    PERFORM cairn.play(cid,3,'enter','Door','{"room":"Door"}');
    UPDATE cairn.fighters SET unit=unit||'{"hp":20,"max_hp":20}'::jsonb WHERE campaign_id=cid;
    BEGIN
      reply := cairn.play(cid,4,'fight','Clash',enemy);
      IF (reply#>'{result,dungeon_event,reasons}' @> '["noisy"]') IS NOT TRUE
         OR reply IS DISTINCT FROM cairn.play(cid,4,'fight','Clash',enemy) THEN
        RAISE EXCEPTION 'noisy fight roll or replay'; END IF;
      UPDATE cairn.dungeons SET pending='{"face":2,"name":"Spur"}' WHERE campaign_id=cid;
      s := cairn.play(cid,5,'cast','Look','{"key":"eye","aloud":true,"risk":"none"}')->'turn';
      IF s#>>'{dungeon,turns}' IS DISTINCT FROM '1' OR s#>>'{dungeon,pending,face}' IS DISTINCT FROM '2'
         OR s#>>'{foe,round}' IS NULL THEN RAISE EXCEPTION 'duel blocked or double charged'; END IF;
      RAISE SQLSTATE 'PC128';
    EXCEPTION WHEN SQLSTATE 'PC128' THEN NULL;
    END;
    reply := cairn.combat_action(cid,4,cmd,'cast','Look','{"key":"eye","aloud":true}');
    IF reply->>'dungeon_turn' IS DISTINCT FROM '1' OR reply->>'dungeon_event' IS NOT NULL
       OR reply IS DISTINCT FROM cairn.combat_action(cid,4,cmd,'cast','Look','{"key":"eye","aloud":true}') THEN
      RAISE EXCEPTION 'direct casting replay'; END IF;
    UPDATE cairn.fighters SET unit=unit||'{"panicked":true,"hp":0}'::jsonb WHERE campaign_id=cid;
    reply := cairn.play(cid,5,'calm','Breathe slowly');
    IF reply#>>'{turn,dungeon,turns}' IS DISTINCT FROM '2'
       OR reply#>'{result,dungeon_event}' IS DISTINCT FROM reply#>'{turn,dungeon,last_event}'
       OR reply IS DISTINCT FROM cairn.play(cid,5,'calm','Breathe slowly') THEN
      RAISE EXCEPTION 'calm did not spend exactly one turn'; END IF;
    RAISE SQLSTATE 'PC129';
  EXCEPTION WHEN SQLSTATE 'PC129' THEN NULL;
  END;
END $$;

-- Bound items cannot be released. One or two points at saturation must
-- not strand the player with an impossible obligation.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); f cairn.fighters; s jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Bound","background":11}');
    PERFORM cairn.play(cid,2,'finish','Confirm','{"hero":"Sabine"}');
    UPDATE cairn.character_origins SET data=jsonb_set(data,'{kit}',cairn.starter_kit('["kit_schelmgeist"]'))
      WHERE campaign_id=cid;
    DELETE FROM cairn.inventory WHERE campaign_id=cid;
    DELETE FROM cairn.magic_items WHERE campaign_id=cid;
    INSERT INTO cairn.inventory VALUES(cid,'kit_schelmgeist',1);
    UPDATE cairn.campaigns SET supplies=0 WHERE id=cid;
    UPDATE cairn.fighters SET pack_fatigue=9 WHERE campaign_id=cid RETURNING * INTO f;
    IF (cairn.spell_cost(f,10,2,4)).pending_at IS NOT NULL THEN RAISE EXCEPTION 'impossible double loss'; END IF;
    PERFORM cairn.play(cid,3,'enter','Door','{"room":"Door"}');
    UPDATE cairn.dungeons SET pending='{"face":5,"name":"Erschöpfung"}' WHERE campaign_id=cid;
    s := cairn.play(cid,4,'resolve','No free slots','{"choice":"fatigue"}');
    IF s#>>'{turn,pack,pending}'<>'false' OR s#>>'{result,detail,fatigue_at_limit}' IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION 'bound slot incorrectly offered'; END IF;
    PERFORM cairn.play(cid,5,'leave','Outside');
    RAISE SQLSTATE 'PC130';
  EXCEPTION WHEN SQLSTATE 'PC130' THEN NULL;
  END;
END $$;
