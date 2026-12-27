DO $$
BEGIN
  IF (SELECT api_version FROM cairn.instant_start)<>14 OR (SELECT api_version FROM cairn.start_context)<>14 THEN
    RAISE EXCEPTION 'expected API 14'; END IF;
END $$;

-- Exact prices, catalog membership and discounts. Invalid inputs must
-- raise P0001, including SQL NULL, JSON null and oversized numbers.
DO $$
DECLARE
  price jsonb;
  pair record;
  k text;
BEGIN
  BEGIN
    FOREACH price IN ARRAY ARRAY[
      '{}'::jsonb,'{"gold":1}','{"gold":999}','{"rations":1}','{"rations":30}',
      '{"item":"torch","quantity":1}','{"item":"coil_rope","quantity":10}',
      '{"magic":"a"}',jsonb_build_object('magic','a_'||repeat('4',38)),
      '{"reputation":"Promise to the guild"}','{"loss":"A secret"}','{"resource":"Three rare leaves"}',
      jsonb_build_object('loss',repeat('ä',160))
    ] LOOP
      IF cairn.project_cost(price) IS DISTINCT FROM price THEN RAISE EXCEPTION 'changed price %',price; END IF;
      IF price<>'{}'::jsonb AND cairn.project_discount(price,'{}') IS DISTINCT FROM '{}'::jsonb THEN
        RAISE EXCEPTION 'waiver failed for %',price;
      END IF;
    END LOOP;
    FOREACH price IN ARRAY ARRAY[
      NULL::jsonb,'null','[]','false','2','"gold"','{"unknown":1}','{"gold":1,"rations":1}',
      '{"gold":null}','{"gold":0}','{"gold":1000}','{"gold":-1}','{"gold":999999999999999999999999}',
      '{"gold":"1"}','{"gold":1.5}','{"gold":false}','{"gold":{}}','{"gold":[]}',
      '{"rations":"2"}','{"rations":0}','{"rations":31}','{"rations":2.5}','{"rations":null}',
      '{"quantity":1}','{"item":"torch"}','{"item":null,"quantity":1}','{"item":"torch","quantity":null}',
      '{"item":"no_such_test_item","quantity":1}','{"item":"Torch","quantity":1}',
      '{"item":"torch","quantity":0}','{"item":"torch","quantity":11}','{"item":"torch","quantity":"1"}',
      '{"item":"torch","quantity":1.5}','{"item":"torch","quantity":1,"magic":"x"}',
      '{"magic":"_1"}','{"magic":"A"}','{"magic":"ü"}','{"magic":"a-b"}','{"magic":""}',
      '{"magic":null}','{"magic":1}',jsonb_build_object('magic',repeat('a',41))
    ] LOOP
      BEGIN
        PERFORM cairn.project_cost(price);
        RAISE SQLSTATE 'PC140' USING MESSAGE='accepted invalid price '||coalesce(price::text,'SQL NULL');
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    FOREACH k IN ARRAY ARRAY['reputation','loss','resource'] LOOP
      FOREACH price IN ARRAY ARRAY['null'::jsonb,'true','3','[]','{}','""','"  "',
          to_jsonb(U&'\200B\00A0'::text),to_jsonb(repeat('ä',161))] LOOP
        BEGIN
          PERFORM cairn.project_cost(jsonb_build_object(k,price));
          RAISE SQLSTATE 'PC140' USING MESSAGE='accepted invalid text price '||k;
        EXCEPTION WHEN raise_exception THEN NULL; END;
      END LOOP;
    END LOOP;
    FOR pair IN SELECT * FROM (VALUES
      ('{"gold":999}'::jsonb,'{"gold":10}'::jsonb),
      ('{"rations":10}','{"rations":9}'),
      ('{"item":"torch","quantity":10}','{"item":"torch","quantity":1}')
    ) AS prices(a,b) LOOP
      IF cairn.project_discount(pair.a,pair.b) IS DISTINCT FROM pair.b THEN
        RAISE EXCEPTION 'wrong discount %',pair;
      END IF;
    END LOOP;
    FOR pair IN SELECT * FROM (VALUES
      (NULL::jsonb,'{}'::jsonb),('{"gold":3}',NULL),('{}','{}'),('{"gold":0}','{}'),
      ('{"gold":10}','{"gold":0}'),('{"gold":3}','{"gold":3}'),('{"gold":9}','{"gold":10}'),
      ('{"rations":2}','{"gold":1}'),('{"gold":9}','{"rations":1}'),
      ('{"item":"torch","quantity":3}','{"item":"coil_rope","quantity":1}'),
      ('{"item":"torch","quantity":1}','{"item":"torch","quantity":2}'),
      ('{"magic":"aa"}','{"magic":"a"}'),('{"reputation":"fame"}','{"loss":"fame"}'),
      ('{"loss":"soul"}','{"loss":"name"}'),('{"resource":"leaf"}','{"resource":"leaf"}')
    ) AS prices(a,b) LOOP
      BEGIN
        PERFORM cairn.project_discount(pair.a,pair.b);
        RAISE SQLSTATE 'PC140' USING MESSAGE='accepted invalid discount '||pair::text;
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    RAISE SQLSTATE 'PC141' USING MESSAGE='roll back price checks';
  EXCEPTION WHEN SQLSTATE 'PC141' THEN NULL;
  END;
END $$;

-- Pending steps and completed steps share the five-milestone limit.
DO $$
DECLARE
  steps jsonb;
  finished int;
  n int;
BEGIN
  BEGIN
    FOREACH finished IN ARRAY ARRAY[NULL::int,-2147483648,-1,0,1,2,3,4,5,6] LOOP
      FOR n IN 0..6 LOOP
        SELECT coalesce(jsonb_agg(jsonb_build_object('task',repeat('ö',240),'cost',jsonb_build_object('gold',i))
          ORDER BY i),'[]'::jsonb) INTO steps FROM generate_series(1,n) i;
        IF finished BETWEEN 0 AND 4 AND n>0 AND finished+n<=5 THEN
          IF cairn.project_steps(steps,finished) IS DISTINCT FROM steps THEN RAISE EXCEPTION 'changed plan'; END IF;
        ELSE
          BEGIN
            PERFORM cairn.project_steps(steps,finished);
            RAISE SQLSTATE 'PC142' USING MESSAGE='accepted invalid plan size';
          EXCEPTION WHEN raise_exception THEN NULL; END;
        END IF;
      END LOOP;
    END LOOP;
    FOREACH steps IN ARRAY ARRAY[
      NULL::jsonb,'null','false','1','"task"','{}','[null]','[false]','[[]]','[{}]',
      '[{"task":null,"cost":{}}]','[{"task":1,"cost":{}}]','[{"task":"","cost":{}}]',
      '[{"task":"X"}]','[{"cost":{}}]','[{"task":"X","cost":null}]','[{"task":"X","cost":{},"done":true}]',
      '[{"task":"X","cost":{}},{"task":"Y","cost":{"gold":-1}}]',
      jsonb_build_array(jsonb_build_object('task',U&'\200B\00A0','cost','{}'::jsonb)),
      jsonb_build_array(jsonb_build_object('task',repeat('ö',241),'cost','{}'::jsonb))
    ] LOOP
      BEGIN
        PERFORM cairn.project_steps(steps,0);
        RAISE SQLSTATE 'PC142' USING MESSAGE='accepted invalid steps '||coalesce(steps::text,'SQL NULL');
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    RAISE SQLSTATE 'PC143' USING MESSAGE='roll back plan checks';
  EXCEPTION WHEN SQLSTATE 'PC143' THEN NULL;
  END;
END $$;

-- An unsuccessful search consumes a command without inventing a source.
-- Retries of milestones must never charge twice or rewind the project.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  proposal jsonb := '{"type":"research","goal":"Where is the tower?","inspiration":"A broken seal","safe":true}';
  steps jsonb := '{"steps":[{"task":"Read the rolls","cost":{"gold":2}},{"task":"Ask the keeper","cost":{}}]}';
  fee jsonb := '{"safe":true,"pay":{"gold":2}}';
  reply jsonb; paid jsonb; initial jsonb; final_state jsonb; step record; bad jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Tower","hero":"Mara"}');
    initial := cairn.play(cid,1,'ready','Begin')->'turn';
    FOR step IN SELECT * FROM (VALUES
      (2,'downtime','Look for the tower',proposal,'{"downtime":{"stage":"source"}}'::jsonb),
      (3,'seek','No lead','{"safe":true,"found":false}','{"downtime":{"stage":"source"}}'),
      (4,'seek','A library','{"safe":true,"found":true,"source":"Library"}','{"downtime":{"stage":"plan"}}'),
      (5,'plan','Use the records',steps,'{"downtime":{"stage":"work","done":0,"current":{"task":"Read the rolls","cost":{"gold":2}}}}'),
      (6,'work','Found a seal',fee,'{"downtime":{"done":1,"current":{"task":"Ask the keeper","cost":{}}}}'),
      (7,'work','Beyond the ford','{"safe":true,"pay":{}}','{"downtime":null,"last_project":{"goal":"Where is the tower?","result":"Beyond the ford"}}')
    ) AS t(v,kind,note,data,expected) ORDER BY v LOOP
      IF step.v=6 THEN
        -- This price is affordable, so safety must be checked independently.
        FOREACH bad IN ARRAY ARRAY[fee-'safe',fee||'{"safe":false}'::jsonb] LOOP
          BEGIN
            PERFORM cairn.play(cid,6,'work','Unsafe',bad);
            RAISE SQLSTATE 'PR142' USING MESSAGE='accepted unsafe work';
          EXCEPTION WHEN raise_exception THEN NULL; END;
          IF reply->'turn' IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'unsafe work changed state'; END IF;
        END LOOP;
      END IF;
      reply := cairn.play(cid,step.v,step.kind,step.note,step.data);
      IF step.v=6 THEN paid := reply->'result'; END IF;
      IF (reply->'turn' @> step.expected) IS NOT TRUE
         OR (reply#>>'{turn,version}')::int IS DISTINCT FROM step.v+1
         OR (reply#>>'{turn,coins}')::int IS DISTINCT FROM (CASE WHEN step.v<6 THEN 5 ELSE 3 END)
         OR reply#>'{turn,clock}' IS DISTINCT FROM initial->'clock'
         OR reply#>'{turn,supplies}' IS DISTINCT FROM initial->'supplies'
         OR reply->'turn' IS DISTINCT FROM cairn.turn(cid)
         OR reply IS DISTINCT FROM cairn.play(cid,step.v,step.kind,step.note,step.data) THEN
        RAISE EXCEPTION 'research action or retry failed at version %',step.v; END IF;
    END LOOP;
    final_state := cairn.turn(cid);
    IF cairn.play(cid,6,'work','Found a seal',fee) IS DISTINCT FROM jsonb_build_object('result',paid,'turn',final_state)
       OR final_state IS DISTINCT FROM cairn.turn(cid)
       OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>9 THEN
      RAISE EXCEPTION 'historical payment replay changed completed research'; END IF;
    RAISE SQLSTATE 'PR141' USING MESSAGE='roll back research';
  EXCEPTION WHEN SQLSTATE 'PR141' THEN NULL;
  END;
END $$;

-- Existing source, optimistic locking, required safety and atomic payment.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); cmd uuid := gen_random_uuid();
  proposal jsonb := '{"type":"research","goal":"Who forged the seal?","inspiration":"A seal","source":"Library","safe":true}';
  steps jsonb := '{"steps":[{"task":"Ask the keeper","cost":{"gold":6}}]}';
  fee jsonb := '{"safe":true,"pay":{"gold":6}}';
  original jsonb; state jsonb; bad record;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Archive","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    original := cairn.downtime_action(cid,2,cmd,'downtime','Read',proposal);
    IF cairn.turn(cid)#>>'{downtime,stage}' IS DISTINCT FROM 'plan' THEN
      RAISE EXCEPTION 'known source still requires a search'; END IF;
    BEGIN
      PERFORM cairn.downtime_action(cid,2,gen_random_uuid(),'plan','Consult the keeper',steps);
      RAISE SQLSTATE 'PR142' USING MESSAGE='accepted stale project command';
    EXCEPTION WHEN serialization_failure THEN NULL; END;
    FOR v IN 3..4 LOOP
      IF v=4 THEN PERFORM cairn.play(cid,3,'plan','Consult the keeper',steps); END IF;
      state := cairn.turn(cid);
      FOR bad IN SELECT * FROM (VALUES
        (3,'downtime',proposal), (3,'work','{"safe":true,"pay":{}}'),
        (4,'work','{"safe":true,"pay":{"gold":1}}'), (4,'work',fee)
      ) AS t(phase,kind,data) WHERE phase=v LOOP
        BEGIN
          PERFORM cairn.play(cid,v,bad.kind,'Blocked',bad.data);
          RAISE SQLSTATE 'PR142' USING MESSAGE='accepted '||bad.kind||' '||bad.data;
        EXCEPTION WHEN raise_exception THEN NULL; END;
        IF state IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'failed action changed research'; END IF;
      END LOOP;
    END LOOP;
    IF original IS DISTINCT FROM cairn.downtime_action(cid,2,cmd,'downtime','Read',proposal)
       OR state IS DISTINCT FROM cairn.turn(cid) OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>5 THEN
      RAISE EXCEPTION 'direct replay changed research'; END IF;
    RAISE SQLSTATE 'PR143' USING MESSAGE='roll back research guards';
  EXCEPTION WHEN SQLSTATE 'PR143' THEN NULL;
  END;
END $$;

-- Rations are individual uses. Only a spare copy of a wielded staff
-- may be handed over without first changing the loadout.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); s jsonb; reply jsonb;
  staff jsonb := '{"safe":true,"pay":{"item":"walking_staff","quantity":1}}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Craft","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'take','Wood','{"item":"walking_staff","quantity":2}');
    PERFORM cairn.play(cid,3,'equip','Wield','{"weapon":"walking_staff"}');
    PERFORM cairn.play(cid,4,'downtime','Build','{"type":"custom","goal":"Craft","safe":true}');
    PERFORM cairn.play(cid,5,'plan','Prepare','{"steps":[{"task":"Feed the workers","cost":{"rations":2}},
      {"task":"Provide one staff","cost":{"item":"walking_staff","quantity":1}},
      {"task":"Provide the other","cost":{"item":"walking_staff","quantity":1}}]}');
    s := cairn.play(cid,6,'work','Food','{"safe":true,"pay":{"rations":2}}')->'turn';
    IF (s @> '{"supplies":2,"pack":{"used":2},"downtime":{"done":1}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'wrong ration cost'; END IF;
    reply := cairn.play(cid,7,'work','First staff',staff);
    IF (reply->'turn' @> '{"pack":{"used":1},"downtime":{"done":2},"fighter":{"gear":{"weapon":"walking_staff"}}}') IS NOT TRUE
       OR reply IS DISTINCT FROM cairn.play(cid,7,'work','First staff',staff) THEN
      RAISE EXCEPTION 'spare staff or retry changed equipment'; END IF;
    BEGIN
      PERFORM cairn.play(cid,8,'work','Wielded staff',staff);
      RAISE SQLSTATE 'PY141' USING MESSAGE='took the last equipped staff';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF reply->'turn' IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'rejection changed loadout'; END IF;
    PERFORM cairn.play(cid,8,'equip','Put down');
    s := cairn.play(cid,9,'work','Last staff',staff)->'turn';
    IF (s @> '{"downtime":null,"supplies":2,"pack":{"used":0}}') IS NOT TRUE OR s->'inventory' IS DISTINCT FROM '[]'::jsonb THEN
      RAISE EXCEPTION 'staff retained after payment'; END IF;
    RAISE SQLSTATE 'PY142' USING MESSAGE='roll back supplies and gear';
  EXCEPTION WHEN SQLSTATE 'PY142' THEN NULL;
  END;
END $$;

-- A sacrifice permanently destroys the named magic item only.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); reply jsonb;
  payment jsonb := '{"safe":true,"pay":{"magic":"eye"}}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Seal","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'magic_find','Scroll','{"key":"eye","code":"arcane_eye"}');
    PERFORM cairn.play(cid,3,'magic_find','Other scroll','{"key":"spare","code":"arcane_eye"}');
    PERFORM cairn.play(cid,4,'downtime','Prepare','{"type":"custom","goal":"Seal the tomb","safe":true}');
    PERFORM cairn.play(cid,5,'plan','Pledge','{"steps":[{"task":"Burn the scroll","cost":{"magic":"eye"}}]}');
    reply := cairn.play(cid,6,'work','Seal restored',payment);
    IF reply IS DISTINCT FROM cairn.play(cid,6,'work','Seal restored',payment)
       OR (SELECT status FROM cairn.magic_items WHERE campaign_id=cid AND key='eye') IS DISTINCT FROM 'destroyed'
       OR jsonb_array_length(reply#>'{turn,magic}') IS DISTINCT FROM 1
       OR reply#>>'{turn,magic,0,key}' IS DISTINCT FROM 'spare' THEN
      RAISE EXCEPTION 'sacrifice consumed the wrong scroll'; END IF;
    BEGIN
      PERFORM cairn.play(cid,7,'magic_pickup','Retrieve','{"key":"eye"}');
      RAISE SQLSTATE 'PY143' USING MESSAGE='recovered a sacrificed scroll';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF reply->'turn' IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'pickup changed state'; END IF;
    RAISE SQLSTATE 'PY144' USING MESSAGE='roll back magic payment';
  EXCEPTION WHEN SQLSTATE 'PY144' THEN NULL;
  END;
END $$;

-- A bound starting possession cannot be spent as an ordinary item.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); s jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"Binding","background":11}');
    UPDATE cairn.character_origins SET data=cairn.prepare_kit(data,'["kit_schelmgeist"]') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'finish','Confirm','{"hero":"Mara"}');
    PERFORM cairn.play(cid,3,'downtime','Build','{"type":"custom","goal":"Make a charm","safe":true}');
    s := cairn.play(cid,4,'plan','Prepare','{"steps":[{"task":"Trade the spirit","cost":{"item":"kit_schelmgeist","quantity":1}}]}')->'turn';
    BEGIN
      PERFORM cairn.play(cid,5,'work','Trade','{"safe":true,"pay":{"item":"kit_schelmgeist","quantity":1}}');
      RAISE SQLSTATE 'PY145' USING MESSAGE='surrendered a bound item';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'failed bound payment changed state'; END IF;
    RAISE SQLSTATE 'PY146' USING MESSAGE='roll back bound payment';
  EXCEPTION WHEN SQLSTATE 'PY146' THEN NULL;
  END;
END $$;

-- Troutmaster applies once to a Supply roll beside cold fresh water.
-- The professional bonus stacks with existing boosts and background steps.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); bad jsonb; sample record; answer jsonb; k jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'begin','Road','{"name":"River","background":11}');
    PERFORM cairn.play(cid,2,'finish','Set out','{"hero":"Eva"}');
    PERFORM cairn.play(cid,3,'location_add','Brook','{"key":"a","name":"Brook","description":"Cold water"}');
    PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,5,'wilderness','Fish','{"season":"fall"}');
    FOR bad IN SELECT value FROM jsonb_array_elements('[
      {"action":"supply","cold_water":null},{"action":"supply","cold_water":1},
      {"action":"supply","cold_water":"true"},{"action":"supply","trout_bonus":1},
      {"action":"explore","cold_water":true},{"action":"camp","sleep":true,"cold_water":false}]')
    LOOP
      BEGIN
        PERFORM cairn.play(cid,6,'watch','Bad supply request',bad);
        RAISE SQLSTATE 'PT140' USING MESSAGE='accepted a forged bonus, invalid condition or wrong action';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    FOR sample IN SELECT * FROM (VALUES
      (false,false,'{"action":"supply","cold_water":true}'::jsonb,0,4),
      (true, false,'{"action":"supply"}',0,4),
      (true, false,'{"action":"supply","cold_water":false}',0,4),
      (true, false,'{"action":"supply","cold_water":true}',1,6),
      (true, true, '{"action":"supply","cold_water":true,"boost":1}',1,10),
      (true, true, '{"action":"supply","cold_water":true,"boost":4}',1,12)
    ) AS t(trained,hunter,request,bonus,sides) LOOP
      BEGIN
        IF sample.trained THEN
          INSERT INTO cairn.learned(campaign_id,generation,key,description)
            SELECT id,hero_generation,'troutmaster','Fishing' FROM cairn.campaigns WHERE id=cid;
        END IF;
        IF sample.hunter THEN
          UPDATE cairn.character_origins SET data=jsonb_set(jsonb_set(data,'{id}','7'),'{stories,0,face}','3')
            WHERE campaign_id=cid;
        END IF;
        answer := cairn.play(cid,6,'watch','Fish',sample.request);
        k := answer#>'{result,detail}';
        IF answer IS DISTINCT FROM cairn.play(cid,6,'watch','Fish',sample.request)
           OR (k->>'die')::int IS DISTINCT FROM sample.sides
           OR (k->>'background_bonus')::int IS DISTINCT FROM sample.hunter::int
           OR (k->>'trout_bonus')::int IS DISTINCT FROM sample.bonus
           OR ((k->>'bundles')::int BETWEEN 1 AND sample.sides) IS NOT TRUE
           OR (answer#>>'{turn,wild,last_action,trout_bonus}')::int IS DISTINCT FROM sample.bonus
           OR jsonb_array_length(answer#>'{turn,wild,pending}') IS DISTINCT FROM 1 THEN
          RAISE EXCEPTION 'wrong Troutmaster roll for %',sample;
        END IF;
        RAISE SQLSTATE 'PT141' USING MESSAGE='reset supply scenario';
      EXCEPTION WHEN SQLSTATE 'PT141' THEN NULL; END;
    END LOOP;
    PERFORM cairn.play(cid,6,'end_wild','Leave');
    INSERT INTO cairn.learned(campaign_id,generation,key,description)
      SELECT id,hero_generation,'troutmaster','Fishing' FROM cairn.campaigns WHERE id=cid;
    PERFORM cairn.play(cid,7,'retire','Successor','{"name":"Jan","vigor":1,"finesse":1,"insight":0}');
    PERFORM cairn.play(cid,8,'roll','Roll');
    PERFORM cairn.play(cid,9,'ready','Begin');
    PERFORM cairn.play(cid,10,'wilderness','Fish','{"season":"fall"}');
    answer := cairn.play(cid,11,'watch','Fish','{"action":"supply","cold_water":true}');
    IF (answer#>'{result,detail}' @> '{"die":4,"trout_bonus":0}') IS NOT TRUE THEN
      RAISE EXCEPTION 'successor inherited prior fishing training'; END IF;
    RAISE SQLSTATE 'PT142' USING MESSAGE='roll back training tests';
  EXCEPTION WHEN SQLSTATE 'PT142' THEN NULL;
  END;
END $$;

-- Training is acquired only on the last completed milestone. A change
-- of plan cannot erase a paid step, create another discount or exceed five.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; bad record;
  learn jsonb := '{"type":"training","goal":"Fish","inspiration":"Hunger","master":"Eva","skill":"troutmaster","effect":"Fishing","safe":true}';
  cut jsonb := '{"reason":"Apprentice","safe":true,"pay":{"gold":1}}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"River","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'downtime','Learn',learn);
    PERFORM cairn.play(cid,3,'plan','Discuss','{"steps":[{"task":"Buy line","cost":{"gold":3}},{"task":"Cast","cost":{}}]}');
    z := cairn.play(cid,4,'discount','Apprentice',cut);
    IF z IS DISTINCT FROM cairn.play(cid,4,'discount','Apprentice',cut)
       OR (z->'turn' @> '{"coins":5,"downtime":{"current":{"cost":{"gold":1}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'a discount changed the purse or failed to persist'; END IF;
    BEGIN
      PERFORM cairn.play(cid,5,'discount','Another',cut||'{"pay":{}}'::jsonb);
      RAISE SQLSTATE 'PD140' USING MESSAGE='stacked reductions';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    s := cairn.play(cid,5,'work','Bought line','{"safe":true,"pay":{"gold":1}}')->'turn';
    IF s#>>'{downtime,done}' IS DISTINCT FROM '1' OR s->'learned' IS DISTINCT FROM '{}'::jsonb
       OR s->>'coins' IS DISTINCT FROM '4' THEN RAISE EXCEPTION 'premature lesson'; END IF;
    FOR bad IN SELECT * FROM (VALUES
      ('plan','{"steps":[{"task":"Too early","cost":{}}]}'::jsonb),
      ('plan','{"revise":true,"steps":[{"task":"1","cost":{}},{"task":"2","cost":{}},{"task":"3","cost":{}},
        {"task":"4","cost":{}},{"task":"5","cost":{}}]}'),
      ('cancel_project','{}'),('cancel_project','{"confirm":"true"}')
    ) t(kind,data) LOOP
      BEGIN
        PERFORM cairn.play(cid,6,bad.kind,'Blocked',bad.data);
        RAISE SQLSTATE 'PD140' USING MESSAGE='bad revision or cancellation';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF cairn.turn(cid) IS DISTINCT FROM s THEN RAISE EXCEPTION 'lost partial progress'; END IF;
    END LOOP;
    z := cairn.play(cid,6,'plan','Use local bait','{"revise":true,"steps":[{"task":"Cast","cost":{"resource":"Bait"}}]}');
    IF (z->'turn' @> '{"coins":4,"downtime":{"done":1,"total":2,"last_result":"Bought line"}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'revision undid a milestone'; END IF;
    z := cairn.play(cid,7,'work','Learned','{"safe":true,"pay":{"resource":"Bait"},"evidence":"Supplied worms"}');
    IF (z->'turn' @> '{"learned":{"troutmaster":"Fishing"},"downtime":null,"last_project":{"done":2,"stage":"complete"}}') IS NOT TRUE
       OR (SELECT completed#>>'{0,decision,original,gold}' FROM cairn.projects WHERE campaign_id=cid) IS DISTINCT FROM '3'
       THEN RAISE EXCEPTION 'lost result or decision'; END IF;
    BEGIN
      PERFORM cairn.play(cid,8,'downtime','Duplicate skill',learn);
      RAISE SQLSTATE 'PD140' USING MESSAGE='learned a skill twice';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    PERFORM cairn.play(cid,8,'location_add','Brook','{"key":"a","name":"Brook","description":"Cold water"}');
    PERFORM cairn.play(cid,9,'travel','First placement','{"to":"a"}');
    PERFORM cairn.play(cid,10,'wilderness','Fish','{"season":"fall"}');
    z := cairn.play(cid,11,'watch','Fish','{"action":"supply","cold_water":true}');
    IF (z#>'{result,detail}' @> '{"die":6,"trout_bonus":1}') IS NOT TRUE THEN RAISE EXCEPTION 'skill not applied'; END IF;
    RAISE SQLSTATE 'PD141' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PD141' THEN NULL;
  END;
END $$;

-- Trust has a narrative result per step. Numeric attitude is an explicit
-- choice. An invalid change after a debit rolls back the entire statement.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; s jsonb; bad jsonb;
  p jsonb := '{"type":"ties","npc":"ida","goal":"Mend friendship","safe":true}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Market","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
    BEGIN
      PERFORM cairn.play(cid,3,'downtime','Unknown NPC',p);
      RAISE SQLSTATE 'PD142' USING MESSAGE='unknown NPC';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    PERFORM cairn.play(cid,3,'npc_add','Friend','{"key":"ida","name":"Ida","description":"Merchant","location":"a"}');
    PERFORM cairn.play(cid,4,'downtime','Repair',p);
    s := cairn.play(cid,5,'plan','Help','{"steps":[{"task":"Pay","cost":{"gold":1}},{"task":"Guarantee","cost":{"reputation":"Sponsor"}}]}')->'turn';
    BEGIN
      PERFORM cairn.play(cid,6,'work','Impossible','{"safe":true,"pay":{"gold":1},"attitude":2}');
      RAISE SQLSTATE 'PD142' USING MESSAGE='bad attitude accepted';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'debit not rolled back'; END IF;
    z := cairn.play(cid,6,'work','Forgiven','{"safe":true,"pay":{"gold":1},"attitude":1}');
    IF z#>>'{result,detail,attitude}' IS DISTINCT FROM '1' OR z#>>'{turn,downtime,last_result}' IS DISTINCT FROM 'Forgiven'
      THEN RAISE EXCEPTION 'missing intermediate relationship'; END IF;
    FOR bad IN SELECT value FROM jsonb_array_elements('[{"safe":true,"pay":{"reputation":"Sponsor"}},
       {"safe":true,"pay":{"reputation":"Sponsor"},"evidence":"   "}]') LOOP
      BEGIN
        PERFORM cairn.play(cid,7,'work','Bad promise',bad);
        RAISE SQLSTATE 'PD142' USING MESSAGE='unevidenced narrative payment';
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    p := '{"safe":true,"pay":{"reputation":"Sponsor"},"evidence":"Signed ledger","attitude":1}';
    z := cairn.play(cid,7,'work','Friendship renewed',p);
    IF z IS DISTINCT FROM cairn.play(cid,7,'work','Friendship renewed',p)
       OR (SELECT attitude FROM cairn.npcs WHERE campaign_id=cid AND key='ida') IS DISTINCT FROM 2
       OR z#>>'{turn,last_project,result}' IS DISTINCT FROM 'Friendship renewed' THEN RAISE EXCEPTION 'duplicate attitude'; END IF;
    PERFORM cairn.play(cid,8,'downtime','Join','{"type":"ties","target":"Guild","goal":"Join","safe":true}');
    PERFORM cairn.play(cid,9,'plan','Price','{"steps":[{"task":"Pledge","cost":{"gold":1}},{"task":"Give","cost":{"loss":"Voice"}}]}');
    PERFORM cairn.play(cid,10,'work','Pledged','{"safe":true,"pay":{"gold":1}}');
    z := cairn.play(cid,11,'cancel_project','Keep voice','{"confirm":true}');
    IF (z->'turn' @> '{"coins":3,"downtime":null,"last_project":{"stage":"cancelled","done":1}}') IS NOT TRUE
       OR (SELECT count(*) FROM cairn.projects WHERE campaign_id=cid)<>2 THEN RAISE EXCEPTION 'cancelled work refunded'; END IF;
    RAISE SQLSTATE 'PD143' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PD143' THEN NULL;
  END;
END $$;

-- Current WIL only. The actual die controls the branch, with no silent
-- second attempt after a failed save, a reload or a change of approach.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); cmd uuid := gen_random_uuid(); z jsonb; s jsonb; a jsonb; bad record;
  p jsonb := '{"safe":true,"risk":"Lose access","pay":{}}';
  steps jsonb := '{"steps":[{"task":"Read","cost":{"gold":3}}]}';
  die int; won boolean; v int;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Tower","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    UPDATE cairn.fighters SET unit=jsonb_set(unit,'{wil}','10') WHERE campaign_id=cid;
    PERFORM cairn.play(cid,2,'downtime','Ask','{"type":"custom","goal":"Read","safe":true}');
    PERFORM cairn.play(cid,3,'plan','Fee',steps);
    BEGIN
      PERFORM cairn.play(cid,4,'bargain','No risk',p-'risk');
      RAISE SQLSTATE 'PD144' USING MESSAGE='WIL without a risk';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    a := cairn.downtime_action(cid,4,cmd,'bargain','Risk',p);
    s := cairn.turn(cid);
    die := (a#>>'{detail,save,roll}')::int;
    won := (a#>>'{detail,save,success}')::boolean;
    IF die IS NULL OR won IS DISTINCT FROM cairn.save_success(die,10) OR a#>>'{detail,save,target}' IS DISTINCT FROM '10'
       OR a IS DISTINCT FROM cairn.downtime_action(cid,4,cmd,'bargain','Risk',p) OR s->>'coins' IS DISTINCT FROM '5'
       OR s#>>'{downtime,stage}' IS DISTINCT FROM (CASE WHEN won THEN 'work' ELSE 'fallout' END)
       OR s#>'{downtime,current,cost}' IS DISTINCT FROM (CASE WHEN won THEN '{}'::jsonb ELSE '{"gold":3}'::jsonb END)
       THEN RAISE EXCEPTION 'incorrect save or changed retry'; END IF;
    BEGIN
      PERFORM cairn.downtime_action(cid,4,cmd,'bargain','Different',p);
      RAISE SQLSTATE 'PD144' USING MESSAGE='command collision accepted';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM<>'command ID reused with different payload' THEN RAISE; END IF;
    END;
    v := 5;
    IF NOT won THEN
      FOR bad IN SELECT * FROM (VALUES ('work','{"safe":true,"pay":{"gold":3}}'::jsonb),
        ('plan',steps||'{"revise":true}'::jsonb),('cancel_project','{"confirm":true}'),
        ('retire','{"name":"Jan","vigor":1,"finesse":1,"insight":0}'),('close','{}'),('enter','{"room":"Gate"}')) t(kind,data) LOOP
        BEGIN
          PERFORM cairn.play(cid,v,bad.kind,'Ignore failure',bad.data);
          RAISE SQLSTATE 'PD144' USING MESSAGE='bypassed announced consequence';
        EXCEPTION WHEN raise_exception THEN NULL; END;
      END LOOP;
      PERFORM cairn.play(cid,5,'consequence','Denied access','{"safe":true}');
      PERFORM cairn.play(cid,6,'plan','Copy elsewhere','{"revise":true,"replace_current":true,"steps":[{"task":"Buy copy","cost":{"gold":2}}]}');
      v := 7;
    END IF;
    BEGIN
      PERFORM cairn.play(cid,v,'bargain','Reroll',p);
      RAISE SQLSTATE 'PD144' USING MESSAGE='negotiated twice';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    z := cairn.play(cid,v,'work','Read',jsonb_build_object('safe',true,'pay',cairn.turn(cid)#>'{downtime,current,cost}'));
    IF (z#>>'{turn,coins}')::int IS DISTINCT FROM (CASE WHEN won THEN 5 ELSE 3 END)
       OR a IS DISTINCT FROM cairn.downtime_action(cid,4,cmd,'bargain','Risk',p)
       OR (SELECT completed#>>'{0,decision,save,roll}' FROM cairn.projects WHERE campaign_id=cid) IS DISTINCT FROM die::text
       THEN RAISE EXCEPTION 'lost price history'; END IF;
    RAISE SQLSTATE 'PD145' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PD145' THEN NULL;
  END;
END $$;

-- Incorrect briefs, invisible input, safety, interrupted activity and
-- old saves. A deaf hero can still conduct safe written research.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); z jsonb; prior jsonb; bad jsonb;
  p jsonb := '{"type":"research","inspiration":"A letter","goal":"Where is the healer?","source":"Records","safe":true}';
  steps jsonb := '{"safe":true,"steps":[{"task":"Read","cost":{"gold":2}},{"task":"Compare","cost":{}}]}';
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Healer","hero":"Mara"}');
    BEGIN
      PERFORM cairn.play(cid,1,'downtime','No fighter',p);
      RAISE SQLSTATE 'PG140' USING MESSAGE='project before ready';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'location_add','Mill','{"key":"a","name":"Mill","description":"Wheels"}');
    prior := cairn.play(cid,3,'travel','First placement','{"to":"a"}')->'turn';
    FOREACH bad IN ARRAY ARRAY[p-'safe', p-'inspiration',p-'goal',p||'{"safe":false}'::jsonb,
       p||'{"safe":"true"}'::jsonb,p||'{"type":"unknown"}'::jsonb,p||'{"source":null}'::jsonb,
       p||jsonb_build_object('goal',chr(8203)),p||'{"goal":5}'::jsonb,p||'{"master":"X"}'::jsonb,
       '{"type":"training","goal":"Fish","safe":true}'::jsonb,'{"type":"ties","goal":"Join","safe":true}'::jsonb,
       '{"type":"ties","goal":"Join","npc":"ida","target":"Guild","safe":true}'::jsonb]
    LOOP
      BEGIN
        PERFORM cairn.play(cid,4,'downtime','Invalid',bad);
        RAISE SQLSTATE 'PG140' USING MESSAGE='invalid brief accepted '||bad;
      EXCEPTION WHEN raise_exception THEN NULL; END;
    END LOOP;
    IF prior IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'invalid brief changed state'; END IF;
    UPDATE cairn.fighters SET unit=unit||'{"scars":[{"number":8,"pending":true}],"deaf":true}' WHERE campaign_id=cid;
    PERFORM cairn.play(cid,4,'downtime','Records',p);
    BEGIN
      PERFORM cairn.play(cid,5,'plan','Unsafe',steps||'{"safe":false}'::jsonb);
      RAISE SQLSTATE 'PG140' USING MESSAGE='ignored explicit danger';
    EXCEPTION WHEN raise_exception THEN NULL; END;
    PERFORM cairn.play(cid,5,'plan','Agree on two steps',steps);
    FOR bad IN SELECT value FROM jsonb_array_elements('[{"action":"wilderness"},{"action":"enter"},
      {"action":"deprive"},{"action":"injury"},{"action":"fight"},{"action":"panic"},{"action":"pending"}]') LOOP
      BEGIN
        CASE bad->>'action'
          WHEN 'wilderness' THEN PERFORM cairn.play(cid,6,'wilderness','Travel','{"season":"spring"}');
          WHEN 'enter' THEN PERFORM cairn.play(cid,6,'enter','Below','{"room":"Gate"}');
          WHEN 'deprive' THEN PERFORM cairn.play(cid,6,'deprive','Thirst','{"need":"water"}');
          WHEN 'injury' THEN UPDATE cairn.fighters SET unit=unit||'{"scars":[{"number":4,"pending":true}]}' WHERE campaign_id=cid;
          WHEN 'fight' THEN UPDATE cairn.fighters SET foe='{"name":"Wolf"}' WHERE campaign_id=cid;
          WHEN 'panic' THEN UPDATE cairn.fighters SET unit=unit||'{"panicked":true}' WHERE campaign_id=cid;
          WHEN 'pending' THEN UPDATE cairn.fighters SET pending_at=6 WHERE campaign_id=cid;
        END CASE;
        prior := cairn.turn(cid);
        BEGIN
          PERFORM cairn.play(cid,(prior->>'version')::int,'work','Blocked','{"safe":true,"pay":{"gold":2}}');
          RAISE SQLSTATE 'PG140' USING MESSAGE='unsafe work during '||bad;
        EXCEPTION WHEN raise_exception THEN NULL; END;
        IF prior IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'changed unsafe state'; END IF;
        RAISE SQLSTATE 'PG141' USING MESSAGE='reset';
      EXCEPTION WHEN SQLSTATE 'PG141' THEN NULL; END;
    END LOOP;
    PERFORM cairn.play(cid,6,'work','Match','{"safe":true,"pay":{"gold":2}}');
    PERFORM cairn.play(cid,7,'retire','Successor','{"name":"Jan","vigor":1,"finesse":1,"insight":0}');
    PERFORM cairn.play(cid,8,'roll','Roll');
    z := cairn.play(cid,9,'ready','Begin');
    IF (z->'turn' @> '{"downtime":null,"learned":{},"last_project":null}') IS NOT TRUE OR
      (SELECT completed#>>'{0,result}' FROM cairn.projects WHERE campaign_id=cid) IS DISTINCT FROM 'Match' THEN
      RAISE EXCEPTION 'successor inherited or erased research'; END IF;
    PERFORM cairn.play(cid,10,'downtime','New research',p);
    RAISE SQLSTATE 'PG142' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PG142' THEN NULL;
  END;
END $$;

-- Preserve a negotiated price if only the later tasks change. Carry over
-- the decision to a confirmed replacement without enabling another roll.
DO $$
DECLARE
  cid uuid := gen_random_uuid(); s jsonb; bad jsonb;
BEGIN
  BEGIN
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Vault","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    PERFORM cairn.play(cid,2,'downtime','Read','{"type":"custom","goal":"Read","safe":true}');
    PERFORM cairn.play(cid,3,'plan','Fee','{"steps":[{"task":"Access","cost":{"gold":3}}]}');
    s := cairn.play(cid,4,'discount','Known','{"reason":"Friend","pay":{"gold":1},"safe":true}')->'turn';
    FOR bad IN SELECT value FROM jsonb_array_elements('[
      {"revise":true,"steps":[{"task":"Access","cost":{"gold":3}}]},
      {"revise":true,"steps":[{"task":"Different","cost":{}}]},
      {"revise":true,"replace_current":true,"steps":[{"task":"Different","cost":{}},{"task":"Access","cost":{"gold":3}}]}]')
    LOOP
      BEGIN
        PERFORM cairn.play(cid,5,'plan','Erase the reduction',bad);
        RAISE SQLSTATE 'PG143' USING MESSAGE='moved or repriced a negotiated task';
      EXCEPTION WHEN raise_exception THEN NULL; END;
      IF s IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'discount lost'; END IF;
    END LOOP;
    s := cairn.play(cid,5,'plan','Add another step','{"revise":true,"steps":[{"task":"Access","cost":{"gold":1}},
      {"task":"Ask","cost":{"loss":"A secret"}}]}')->'turn';
    IF (s @> '{"downtime":{"total":2,"decision":{"original":{"gold":3}}}}') IS NOT TRUE THEN
      RAISE EXCEPTION 'negotiated history lost'; END IF;
    PERFORM cairn.play(cid,6,'work','Read','{"safe":true,"pay":{"gold":1}}');
    s := cairn.play(cid,7,'work','Revealed','{"safe":true,"pay":{"loss":"A secret"},"evidence":"Disclosed the entrance"}')->'turn';
    IF s->>'coins' IS DISTINCT FROM '4' OR s#>>'{last_project,stage}' IS DISTINCT FROM 'complete' THEN
      RAISE EXCEPTION 'incorrect revised price'; END IF;
    RAISE SQLSTATE 'PG144' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PG144' THEN NULL;
  END;
END $$;
