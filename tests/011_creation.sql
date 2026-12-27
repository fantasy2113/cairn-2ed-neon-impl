-- A chosen Half Witch keeps the original scores, kit and rolls through
-- review. Invalid actions cannot escape creation or grant the kit twice.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  setup jsonb := '{"name":"Test","background":11}';
  confirm jsonb := '{"hero":"Sabine"}';
  first_reply jsonb;
  draft jsonb;
  sheet jsonb;
  reply jsonb;
  snapshot jsonb;
  bad record;
BEGIN
  BEGIN
    first_reply := cairn.play(cid,-1,'begin','Road',setup);
    draft := first_reply->'turn';
    sheet := draft->'origin';
    IF (draft @> '{"version":2,"d20":{"can_swap":true},"origin":{"id":11,"pending":true}}') IS NOT TRUE
       OR jsonb_array_length(sheet->'names') IS DISTINCT FROM 10
       OR (sheet->'names' ? 'Sabine') IS NOT TRUE
       OR (sheet->'traits' ?& ARRAY['Körperbau','Haut','Haar','Gesicht','Sprache','Kleidung','Tugend','Laster']) IS NOT TRUE
       OR (SELECT count(*) FROM jsonb_object_keys(sheet->'traits'))<>8
       OR ((sheet->>'age')::int BETWEEN 12 AND 50) IS NOT TRUE
       OR ((sheet->>'hp')::int BETWEEN 1 AND 6) IS NOT TRUE
       OR ((sheet->>'coins')::int BETWEEN 3 AND 18 OR (sheet->>'coins')::int BETWEEN 23 AND 38) IS NOT TRUE
       OR jsonb_array_length(sheet->'bonds') IS DISTINCT FROM 1
       OR jsonb_typeof(sheet->'omen') IS DISTINCT FROM 'object'
       OR sheet->'questions' IS DISTINCT FROM '[]'::jsonb
       OR draft IS DISTINCT FROM cairn.turn(cid)
       OR first_reply IS DISTINCT FROM cairn.play(cid,-1,'begin','Road',setup) THEN
      RAISE EXCEPTION 'incomplete draft or unstable creation retry %',draft;
    END IF;
    FOR bad IN SELECT * FROM (VALUES
      ('ready','{}'::jsonb),('save','{"attribute":"dex"}'),
      ('take','{"item":"sword","quantity":1}'),('wait','{"hours":1}'),
      ('origin','{"background":6}')
    ) AS attempts(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,2,bad.kind,'Blocked',bad.data);
        RAISE SQLSTATE 'PO111' USING MESSAGE='draft bypass via '||bad.kind;
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    IF draft IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'blocked action mutated draft'; END IF;
    reply := cairn.play(cid,2,'swap','Swap','{"first":"str","second":"dex"}');
    IF reply#>'{turn,d20,str}' IS DISTINCT FROM draft#>'{d20,dex}'
       OR reply#>'{turn,d20,dex}' IS DISTINCT FROM draft#>'{d20,str}'
       OR reply#>'{turn,d20,can_swap}' IS DISTINCT FROM 'false'::jsonb
       OR reply#>'{turn,origin}' IS DISTINCT FROM sheet THEN RAISE EXCEPTION 'swap altered origin'; END IF;
    reply := cairn.play(cid,3,'finish','Confirm',confirm);
    snapshot := reply->'turn';
    IF (snapshot @> '{"version":4,"hero":"Sabine","origin":{"pending":false},
        "supplies":3,"pack":{"ration_slots":1},"magic":[{"code":"thicket"}]}') IS NOT TRUE
       OR snapshot#>'{fighter,max_hp}' IS DISTINCT FROM sheet->'hp'
       OR snapshot#>'{fighter,str}' IS DISTINCT FROM draft#>'{d20,dex}'
       OR snapshot->'coins' IS DISTINCT FROM sheet->'coins'
       OR reply IS DISTINCT FROM cairn.play(cid,3,'finish','Confirm',confirm)
       OR cairn.play(cid,-1,'begin','Road',setup) IS DISTINCT FROM
          jsonb_build_object('result',first_reply->'result','turn',snapshot) THEN
      RAISE EXCEPTION 'finalization or historical replay changed rolls or possessions %',snapshot;
    END IF;
    BEGIN
      PERFORM cairn.play(cid,4,'finish','Again',confirm);
      RAISE SQLSTATE 'PO111' USING MESSAGE='granted starting kit twice';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    IF snapshot IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'second finish changed hero'; END IF;
    reply := cairn.play(cid,4,'retire','Successor','{"name":"B","vigor":1,"finesse":1,"insight":0}');
    IF reply#>'{turn,origin}' IS DISTINCT FROM 'null'::jsonb
       OR reply#>'{turn,magic}' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'prior hero origin or magic transferred to successor'; END IF;
    RAISE SQLSTATE 'PO112' USING MESSAGE='roll back Half Witch';
  EXCEPTION WHEN SQLSTATE 'PO112' THEN NULL;
  END;
END $$;

-- The Fieldwarden has two bonds and must specify the repellent.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  answer jsonb := '{"index":1,"answer":"Ratten"}';
  draft jsonb;
  reply jsonb;
  resumed jsonb;
BEGIN
  BEGIN
    draft := cairn.play(cid,-1,'begin','Road','{"name":"Fields","background":6}')->'turn';
    IF jsonb_array_length(draft#>'{origin,bonds}') IS DISTINCT FROM 2
       OR jsonb_array_length(draft#>'{origin,questions}') IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'missing Fieldwarden bonds or choice'; END IF;
    BEGIN
      PERFORM cairn.play(cid,2,'finish','Too soon','{"hero":"Seed"}');
      RAISE SQLSTATE 'PO113' USING MESSAGE='unanswered question accepted';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    reply := cairn.play(cid,2,'choose','Repellent',answer);
    resumed := cairn.turn(cid);
    IF resumed IS DISTINCT FROM reply->'turn'
       OR resumed#>>'{origin,answers,0}' IS DISTINCT FROM 'Ratten'
       OR resumed#>'{origin,bonds}' IS DISTINCT FROM draft#>'{origin,bonds}'
       OR resumed#>'{origin,pending}' IS DISTINCT FROM 'true'::jsonb
       OR resumed->>'version' IS DISTINCT FROM '3'
       OR reply IS DISTINCT FROM cairn.play(cid,2,'choose','Repellent',answer) THEN
      RAISE EXCEPTION 'resume or retry lost a Fieldwarden decision'; END IF;
    RAISE SQLSTATE 'PO114' USING MESSAGE='roll back Fieldwarden';
  EXCEPTION WHEN SQLSTATE 'PO114' THEN NULL;
  END;
END $$;

-- Exercise every numbered background and one random draw through the public API.
DO $$
DECLARE
  cid uuid;
  setup jsonb;
  sheet jsonb;
  reply jsonb;
  payload jsonb;
  saved jsonb;
  omitted jsonb;
  item jsonb;
  v int;
  used_slots int;
  bundles int;
BEGIN
  BEGIN
    FOR bg IN 1..21 LOOP
      cid := gen_random_uuid();
      setup := jsonb_build_object('name','Road','background',
        CASE WHEN bg=21 THEN '"random"'::jsonb ELSE to_jsonb(bg) END);
      reply := cairn.play(cid,-1,'begin','Road',setup);
      sheet := reply#>'{turn,origin}';
      v := 2;
      IF ((sheet->>'id')::int BETWEEN 1 AND 20) IS NOT TRUE
         OR (bg<=20 AND sheet->'id' IS DISTINCT FROM to_jsonb(bg))
         OR (bg=21 AND sheet#>'{dice,background}' IS DISTINCT FROM sheet->'id')
         OR (reply->'turn' @> '{"version":2,"origin":{"pending":true}}') IS NOT TRUE
         OR reply IS DISTINCT FROM cairn.play(cid,-1,'begin','Road',setup) THEN
        RAISE EXCEPTION 'wrong background or unstable draw for %',setup; END IF;
      FOR n IN 1..jsonb_array_length(sheet->'questions') LOOP
        payload := jsonb_build_object('index',n,'answer','Freie Wahl '||n);
        reply := cairn.play(cid,v,'choose','Answer',payload);
        sheet := reply#>'{turn,origin}';
        IF sheet->'answers'->(n-1) IS DISTINCT FROM payload->'answer'
           OR reply IS DISTINCT FROM cairn.play(cid,v,'choose','Answer',payload) THEN
          RAISE EXCEPTION 'choice % lost for %',n,bg; END IF;
        v := v+1;
      END LOOP;
      IF sheet->>'market' IS NOT NULL THEN
        IF sheet->>'market' NOT IN ('exact20','one20') THEN RAISE EXCEPTION 'unknown grant %',sheet; END IF;
        BEGIN
          payload := CASE WHEN sheet->>'market'='exact20' THEN '{"items":["chalk"]}'::jsonb
                          ELSE '{"items":["chalk","torch"]}'::jsonb END;
          PERFORM cairn.play(cid,v,'market','Invalid',payload);
          RAISE SQLSTATE 'PO115' USING MESSAGE='accepted wrong total or item count';
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
        payload := '{"items":["tent"]}';
        reply := cairn.play(cid,v,'market','Tent',payload);
        IF reply#>>'{turn,origin,market}' IS NOT NULL
           OR (reply#>'{turn,origin,kit}' @> '[{"code":"tent"}]') IS NOT TRUE
           OR jsonb_array_length(reply#>'{turn,origin,kit}') IS DISTINCT FROM jsonb_array_length(sheet->'kit')+1
           OR reply IS DISTINCT FROM cairn.play(cid,v,'market','Tent',payload) THEN
          RAISE EXCEPTION 'incorrect market grant for %',bg; END IF;
        sheet := reply#>'{turn,origin}';
        v := v+1;
      END IF;
      bundles := CASE WHEN sheet->>'id'='15' AND sheet#>>'{stories,0,face}'='4' THEN 2 ELSE 1 END;
      used_slots := (sheet->>'slots')::int;
      IF used_slots IS NULL OR used_slots IS DISTINCT FROM
         (SELECT bundles+((sheet->>'coins')::int>=100)::int+sum((x->>'slots')::int) FROM jsonb_array_elements(sheet->'kit') x)
         OR EXISTS (SELECT FROM jsonb_array_elements(sheet->'kit') WITH ORDINALITY AS k(obj,pos)
                    WHERE obj->'index' IS DISTINCT FROM to_jsonb(pos)) THEN
        RAISE EXCEPTION 'invalid kit slots or indexes for %',bg; END IF;
      payload := '{"hero":"Test"}';
      omitted := '[]';
      IF used_slots>10 THEN
        BEGIN
          PERFORM cairn.play(cid,v,'finish','Overload',payload);
          RAISE SQLSTATE 'PO115' USING MESSAGE='accepted an overloaded kit';
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
        FOR item IN SELECT value FROM jsonb_array_elements(sheet->'kit') WHERE (value->>'slots')::int>0 LOOP
          omitted := omitted || (item->'index');
          used_slots := used_slots-(item->>'slots')::int;
          EXIT WHEN used_slots<=10;
        END LOOP;
        payload := payload || jsonb_build_object('leave',omitted);
      END IF;
      reply := cairn.play(cid,v,'finish','Confirm',payload);
      saved := reply->'turn';
      IF (saved @> '{"hero":"Test","origin":{"pending":false}}') IS NOT TRUE
         OR saved->'supplies' IS DISTINCT FROM to_jsonb(3*bundles)
         OR saved#>'{pack,ration_slots}' IS DISTINCT FROM to_jsonb(bundles)
         OR saved->'version' IS DISTINCT FROM to_jsonb(v+1)
         OR saved#>'{origin,id}' IS DISTINCT FROM sheet->'id'
         OR saved#>'{pack,used}' IS DISTINCT FROM to_jsonb(used_slots)
         OR saved#>'{fighter,max_hp}' IS DISTINCT FROM sheet->'hp'
         OR saved->'coins' IS DISTINCT FROM sheet->'coins'
         OR reply IS DISTINCT FROM cairn.play(cid,v,'finish','Confirm',payload)
         OR saved IS DISTINCT FROM cairn.turn(cid)
         OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>v+2 THEN
        RAISE EXCEPTION 'finish or retry failed for %',bg; END IF;
      -- Reconcile quantities, including duplicate weapons and zero-slot items.
      IF EXISTS (SELECT FROM (
          SELECT ltrim(x->>'code','@') AS code,1 AS qty FROM jsonb_array_elements(sheet->'kit') x
            WHERE NOT (omitted @> (x->'index'))
          UNION ALL SELECT x->>'code',-(x->>'quantity')::int FROM jsonb_array_elements(saved->'inventory') x
          UNION ALL SELECT x->>'code',-1 FROM jsonb_array_elements(saved->'magic') x
        ) counts GROUP BY code HAVING sum(qty)<>0) THEN
        RAISE EXCEPTION 'kit mismatch for %, left %',bg,omitted; END IF;
    END LOOP;
    RAISE SQLSTATE 'PO116' USING MESSAGE='roll back background draws';
  EXCEPTION WHEN SQLSTATE 'PO116' THEN NULL;
  END;
END $$;

-- Invalid requests, direct command guards and replay after a scene update.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  cmd uuid := gen_random_uuid();
  answer jsonb := '{"index":1,"answer":"Drehleier"}';
  draft jsonb;
  accepted jsonb;
  saved jsonb;
  bad record;
  kind text;
BEGIN
  BEGIN
    FOR bad IN SELECT * FROM (VALUES
      ('{"name":"Road","background":0}'::jsonb),('{"name":"Road","background":21}'),
      ('{"name":"Road","background":"other"}'),('{"name":"Road","background":6,"hp":99}')
    ) AS invalid(data) LOOP
      BEGIN
        PERFORM cairn.play(cid,-1,'begin','Road',bad.data);
        RAISE SQLSTATE 'PO117' USING MESSAGE='accepted invalid begin '||bad.data;
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    IF EXISTS (SELECT FROM cairn.campaigns WHERE id=cid) THEN RAISE EXCEPTION 'partial creation'; END IF;
    draft := cairn.play(cid,-1,'begin','Road','{"name":"Road","background":13}')->'turn';
    FOREACH kind IN ARRAY ARRAY['oracle','wait','take','location_add','save','ready'] LOOP
      BEGIN
        CASE kind
          WHEN 'oracle' THEN PERFORM cairn.act(cid,2,cmd,kind,'Ask');
          WHEN 'wait' THEN PERFORM cairn.clock_action(cid,2,cmd,kind,'Wait',1);
          WHEN 'take' THEN PERFORM cairn.manage(cid,2,cmd,kind,'Gear','dagger',1);
          WHEN 'location_add' THEN PERFORM cairn.world_action(cid,2,cmd,kind,'Town','{"key":"town","name":"Town","description":"Town"}');
          WHEN 'save' THEN PERFORM cairn.d20_action(cid,2,cmd,kind,'Risk','{"attribute":"wil"}');
          WHEN 'ready' THEN PERFORM cairn.combat_action(cid,2,cmd,kind,'Ready','{}');
        END CASE;
        RAISE SQLSTATE 'PO117' USING MESSAGE='direct command bypassed creation '||kind;
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    FOR bad IN SELECT * FROM (VALUES
      ('choose','{"index":0,"answer":"X"}'::jsonb),('choose','{"index":2,"answer":"X"}'),
      ('choose','{"index":1,"answer":"   "}'),('choose','{"index":1,"answer":1}'),
      ('market','{"items":["tent"]}')
    ) AS invalid(action,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,2,bad.action,'Invalid',bad.data);
        RAISE SQLSTATE 'PO117' USING MESSAGE='invalid choice accepted '||bad.data;
      EXCEPTION WHEN raise_exception OR invalid_parameter_value THEN NULL;
      END;
    END LOOP;
    IF draft IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid command changed draft'; END IF;
    accepted := cairn.origin_action(cid,2,cmd,'choose','Instrument',answer);
    saved := cairn.play(cid,3,'scene','At the inn')->'turn';
    IF saved#>>'{origin,answers,0}' IS DISTINCT FROM 'Drehleier'
       OR accepted IS DISTINCT FROM cairn.origin_action(cid,2,cmd,'choose','Instrument',answer) THEN
      RAISE EXCEPTION 'lost direct choice or changed historical result'; END IF;
    BEGIN
      PERFORM cairn.origin_action(cid,2,cmd,'choose','Instrument','{"index":1,"answer":"Flöte"}');
      RAISE SQLSTATE 'PO117' USING MESSAGE='changed replay accepted';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    BEGIN
      PERFORM cairn.origin_action(cid,3,gen_random_uuid(),'finish','Stale','{"hero":"Test"}');
      RAISE SQLSTATE 'PO117' USING MESSAGE='accepted stale finish';
    EXCEPTION WHEN serialization_failure THEN NULL;
    END;
    FOR bad IN SELECT * FROM (VALUES
      ('{"hero":" "}'::jsonb),('{"hero":"Test","hp":99}'),('{"hero":"Test","leave":[0]}'),
      ('{"hero":"Test","leave":[99]}'),('{"hero":"Test","leave":[1,1]}')
    ) AS invalid(data) LOOP
      BEGIN
        PERFORM cairn.origin_action(cid,4,gen_random_uuid(),'finish','Invalid',bad.data);
        RAISE SQLSTATE 'PO117' USING MESSAGE='invalid finish accepted '||bad.data;
      EXCEPTION WHEN raise_exception OR invalid_parameter_value THEN NULL;
      END;
    END LOOP;
    IF saved IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'rejection mutated draft'; END IF;
    RAISE SQLSTATE 'PO118' USING MESSAGE='roll back rejected commands';
  EXCEPTION WHEN SQLSTATE 'PO118' THEN NULL;
  END;
END $$;

-- A fourth ration needs a second slot. Fill the pack independently of
-- the rolled kit, including a Half Witch who starts with all ten slots used.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  meal jsonb := '{"key":"meal"}';
  loss jsonb := '{"item":"rations"}';
  state jsonb;
  reply jsonb;
  offers jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Rations","background":11}');
    state := cairn.play(cid,2,'finish','Confirm','{"hero":"Sabine"}')->'turn';
    IF (state @> '{"supplies":3,"pack":{"ration_slots":1}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'starting rations must occupy one slot'; END IF;
    state := cairn.play(cid,3,'drop','Set down torch','{"item":"torch","quantity":1}')->'turn';
    PERFORM cairn.play(cid,4,'take','Fill pack',jsonb_build_object(
      'item','coil_rope','quantity',(state#>>'{pack,free}')::int));
    PERFORM cairn.play(cid,5,'location_add','Port','{"key":"port","name":"Port","description":"Docks"}');
    PERFORM cairn.play(cid,6,'travel','Docks','{"to":"port"}');
    PERFORM cairn.play(cid,7,'loot_register','Bread','{"key":"meal","coins":0,"supplies":1,"quantity":0}');
    PERFORM cairn.play(cid,8,'loot_register','More','{"key":"both","coins":0,"supplies":1,"item":"walking_staff","quantity":1}');
    state := cairn.turn(cid);
    IF (state @> '{"supplies":3,"pack":{"used":10,"ration_slots":1}}') IS NOT TRUE
       OR cairn.economy_snapshot(cid)->'claimable' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'fourth ration offered at full load'; END IF;
    BEGIN
      PERFORM cairn.play(cid,9,'loot_claim','Bread',meal);
      RAISE SQLSTATE 'PO115' USING MESSAGE='ration overflow accepted';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM <> 'inventory capacity exceeded' THEN RAISE; END IF;
    END;
    IF state IS DISTINCT FROM cairn.turn(cid)
       OR EXISTS (SELECT FROM cairn.rewards WHERE campaign_id=cid AND claimed_version IS NOT NULL) THEN
      RAISE EXCEPTION 'failed claim changed state'; END IF;
    PERFORM cairn.play(cid,9,'drop','Make room','{"item":"coil_rope","quantity":1}');
    offers := cairn.economy_snapshot(cid)->'claimable';
    IF jsonb_array_length(offers) IS DISTINCT FROM 1 OR offers#>>'{0,source_key}' IS DISTINCT FROM 'meal' THEN
      RAISE EXCEPTION 'one free slot should fit only the ration'; END IF;
    reply := cairn.play(cid,10,'loot_claim','Bread',meal);
    IF (reply->'turn' @> '{"supplies":4,"pack":{"used":10,"ration_slots":2}}') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,10,'loot_claim','Bread',meal) THEN
      RAISE EXCEPTION 'fourth ration or claim retry changed load'; END IF;
    PERFORM cairn.play(cid,11,'exhaust','Climb');
    reply := cairn.play(cid,12,'release','Leave surplus',loss);
    IF reply#>>'{result,detail,rations_dropped}' IS DISTINCT FROM '1'
       OR (reply->'turn' @> '{"supplies":3,"pack":{"used":10,"ration_slots":1,"fatigue":1,"pending":false}}') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,12,'release','Leave surplus',loss) THEN
      RAISE EXCEPTION 'release must exchange only the surplus ration for Fatigue'; END IF;
    PERFORM cairn.play(cid,13,'exhaust','Climb again');
    reply := cairn.play(cid,14,'release','Leave bundle',loss);
    IF reply#>>'{result,detail,rations_dropped}' IS DISTINCT FROM '3'
       OR (reply->'turn' @> '{"supplies":0,"pack":{"used":10,"ration_slots":0,"fatigue":2,"pending":false}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'release must exchange the whole remaining bundle for Fatigue'; END IF;
    RAISE SQLSTATE 'PO116' USING MESSAGE='roll back ration fixture';
  EXCEPTION WHEN SQLSTATE 'PO116' THEN NULL;
  END;
END $$;

-- Exhaust all pairs of background faces and verify every reference,
-- including the grants that may not come up during random play.
DO $$
DECLARE
  invalid int;
  cid uuid := gen_random_uuid();
  proposal jsonb;
  draft jsonb;
  answer jsonb;
BEGIN
  IF (SELECT api_version FROM cairn.instant_start)<>11 OR (SELECT api_version FROM cairn.start_context)<>11
     OR position('finish' IN cairn.play_help('herkunft'))=0
     OR (SELECT count(*) FROM cairn.backgrounds)<>20 OR (SELECT count(*) FROM cairn.background_rolls)<>240
     OR (SELECT count(*) FROM cairn.creation_market)<>37 OR (SELECT count(*) FROM cairn.trait_catalog)<>8
     OR (SELECT count(*) FROM cairn.omen_catalog)<>20 OR (SELECT count(*) FROM cairn.bond_catalog)<>20
     OR EXISTS(SELECT FROM cairn.trait_catalog WHERE jsonb_array_length(options)<>10) THEN
    RAISE EXCEPTION 'incomplete creation catalog';
  END IF;
  WITH plans AS MATERIALIZED (
    SELECT bg,a,b,cairn.origin_plan(bg,a,b,true) AS d FROM generate_series(1,20) bg
      CROSS JOIN generate_series(1,6) a CROSS JOIN generate_series(1,6) b
  )
  SELECT count(*) INTO invalid FROM plans
    WHERE d IS NULL OR jsonb_array_length(d->'stories')<>2 OR jsonb_array_length(d->'names')<>10
      OR (d->>'extra_gold')::boolean<>(bg=19 AND b=1)
      OR (d->>'extra_hp')::boolean<>((bg=6 AND a=6) OR (bg=14 AND a=5))
      OR (d->>'bond_count')::int<>1+(bg=6 OR (bg=17 AND a=6))::int
      OR (d->>'supplies')::int<>3+3*(bg=15 AND a=4)::int
      OR (d->>'public')::boolean<>(bg<>8) OR (d->>'secret')::boolean<>(bg=8 OR (bg=16 AND a=3))
      OR (d->>'market') IS DISTINCT FROM
        (CASE WHEN bg=14 AND a=2 THEN 'exact20' WHEN bg=19 AND b=3 THEN 'one20' END);
  IF invalid<>0 OR EXISTS(
    WITH codes AS (
      SELECT jsonb_array_elements_text(kit) code FROM cairn.backgrounds
      UNION SELECT jsonb_array_elements_text(result->'kit') FROM cairn.background_rolls
      UNION SELECT jsonb_array_elements_text(entry->'kit') FROM cairn.bond_catalog
      UNION SELECT code FROM cairn.creation_market
    )
    SELECT FROM jsonb_array_elements(cairn.starter_kit((SELECT jsonb_agg(code) FROM codes))) k
    WHERE NOT k ?& ARRAY['name','slots','code']) THEN RAISE EXCEPTION 'invalid plan or item reference'; END IF;
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Secret","background":8,"youngest":false}');
    draft := cairn.character_sheet(cid)->'origin';
    IF draft->>'omen' IS NOT NULL OR jsonb_typeof(draft->'secret_omen') IS DISTINCT FROM 'object'
       OR jsonb_array_length(draft#>'{dice,attributes,str}') IS DISTINCT FROM 3 THEN
      RAISE EXCEPTION 'lost secret omen or original dice'; END IF;
    -- Inject each rare grant only in this rolled-back fixture, independently of RNG.
    FOREACH proposal IN ARRAY ARRAY['"exact20"'::jsonb,'"one20"'::jsonb] LOOP
      UPDATE cairn.character_origins SET data=jsonb_set(draft-'pending','{market}',proposal)
        WHERE campaign_id=cid;
      IF proposal='"exact20"'::jsonb THEN
        BEGIN
          PERFORM cairn.play(cid,2,'market','Oversized stack',jsonb_build_object('items',array_fill('chalk'::text,ARRAY[20])));
          RAISE SQLSTATE 'PO119' USING MESSAGE='accepted grant would prevent finish';
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
        answer := cairn.play(cid,2,'market','Equipment','{"items":["torch","torch","storm_lamp"]}');
      ELSE
        answer := cairn.play(cid,3,'market','Equipment','{"items":["chalk"]}');
      END IF;
      IF answer#>>'{turn,origin,market}' IS NOT NULL OR answer#>'{turn,origin,coins}' IS DISTINCT FROM draft->'coins'
        OR answer#>'{turn,origin,gift,grant}' IS DISTINCT FROM proposal THEN RAISE EXCEPTION 'wrong gift'; END IF;
    END LOOP;
    PERFORM cairn.play(cid,4,'finish','Confirm','{"hero":"Faunus","leave":[1,2]}');
    IF cairn.character_sheet(cid)#>'{origin,dice}' IS DISTINCT FROM draft->'dice' THEN
      RAISE EXCEPTION 'original dice lost on confirmation'; END IF;
    PERFORM cairn.play(cid,5,'retire','Pass on','{"name":"Orin","vigor":1,"finesse":1,"insight":0}');
    PERFORM cairn.play(cid,6,'roll','New scores');
    answer := cairn.play(cid,7,'origin','New origin','{"background":11,"youngest":false}');
    IF answer#>>'{turn,origin,id}' IS DISTINCT FROM '11' OR answer#>>'{turn,origin,omen}' IS NOT NULL
       OR (SELECT count(*) FROM cairn.character_origins WHERE campaign_id=cid)<>2 THEN
      RAISE EXCEPTION 'successor origin isolation failed'; END IF;
    RAISE SQLSTATE 'PO120' USING MESSAGE='roll back catalog checks';
  EXCEPTION WHEN SQLSTATE 'PO120' THEN NULL;
  END;
END $$;

-- Force a boundary load independently of all rolls, including a bound
-- possession that cannot be chosen as the loss for a point of Fatigue.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  d jsonb;
  s jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Boundary","background":11}');
    SELECT cairn.prepare_kit(data||'{"bonds":[]}'::jsonb,'["kit_schelmgeist","tent","tent","tent","tent","torch"]')
      INTO STRICT d FROM cairn.character_origins WHERE campaign_id=cid;
    UPDATE cairn.character_origins SET data=d WHERE campaign_id=cid;
    BEGIN
      PERFORM cairn.play(cid,2,'finish','Invalid','{"hero":"Sabine","leave":[1]}');
      RAISE SQLSTATE 'PO121' USING MESSAGE='discarded bound possession';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    s := cairn.play(cid,2,'finish','Confirm','{"hero":"Sabine","leave":[6]}')->'turn';
    IF (s @> '{"pack":{"used":10},"fighter":{"hp":0,"scars":[]}}') IS NOT TRUE
       OR s#>'{fighter,max_hp}' IS DISTINCT FROM d->'hp' THEN RAISE EXCEPTION 'full-load HP'; END IF;
    BEGIN
      PERFORM cairn.play(cid,3,'drop','Invalid','{"item":"kit_schelmgeist","quantity":1}');
      RAISE SQLSTATE 'PO121' USING MESSAGE='dropped bound possession';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.play(cid,3,'exhaust','Climb');
    BEGIN
      PERFORM cairn.play(cid,4,'release','Invalid','{"item":"kit_schelmgeist"}');
      RAISE SQLSTATE 'PO121' USING MESSAGE='released bound possession';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    s := cairn.play(cid,4,'release','Tent','{"item":"tent"}')->'turn';
    IF (s @> '{"pack":{"used":9,"fatigue":1,"pending":false}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'failed to release ordinary item after rejection'; END IF;
    RAISE SQLSTATE 'PO122' USING MESSAGE='roll back boundary fixture';
  EXCEPTION WHEN SQLSTATE 'PO122' THEN NULL;
  END;
END $$;
