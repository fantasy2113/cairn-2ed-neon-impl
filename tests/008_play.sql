-- Each fixture fits the existing eight-unit capacity.
DO $$
DECLARE
  a uuid := gen_random_uuid();
  b uuid := gen_random_uuid();
  c uuid := gen_random_uuid();
  attempt record;
  gear jsonb;
  actual jsonb;
BEGIN
  BEGIN
    PERFORM cairn.create_campaign(a,'Gear','A',1,1,0,'Road');
    PERFORM cairn.create_campaign(b,'Gear','B',1,1,0,'Road');
    PERFORM cairn.create_campaign(c,'Gear','C',1,1,0,'Road');
    INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES
      (a,'sword',1),(a,'dagger',2),(a,'shield',1),(a,'helmet',1),(a,'brigandine',1),(a,'gambeson',1),
      (b,'walking_staff',1),(b,'wood_axe',1),(b,'halberd',1),(b,'bow',1),
      (c,'shield',1),(c,'helmet',1),(c,'plate',1),(c,'chainmail',1),(c,'bow',1);

    FOR attempt IN SELECT * FROM (VALUES
      (a,'{}'::jsonb,4,0,0),
      (a,'{"weapon":"sword","offhand":"dagger","body":"gambeson"}',8,6,1),
      (a,'{"weapon":"dagger","offhand":"dagger"}',6,6,0),
      (a,'{"weapon":"sword","shield":"shield","body":"brigandine","helmet":"helmet"}',8,0,3),
      (b,'{"weapon":"halberd"}',10,0,0),
      (b,'{"weapon":"walking_staff","offhand":"wood_axe"}',6,8,0),
      (c,'{"body":"plate","helmet":"helmet","shield":"shield"}',4,0,3),
      (c,'{"weapon":"bow","body":"chainmail"}',6,0,2)
    ) test(cid,payload,primary_die,other_die,armor) LOOP
      gear := attempt.payload;
      actual := cairn.loadout(attempt.cid,gear);
      IF actual IS DISTINCT FROM jsonb_build_object('gear',gear,'die',attempt.primary_die,
             'second_die',attempt.other_die,'armor',attempt.armor) THEN
        RAISE EXCEPTION 'incorrect gear result: %',actual;
      END IF;
    END LOOP;

    FOR attempt IN SELECT * FROM (VALUES
      (a,NULL::jsonb),(a,'null'),(a,'[]'),(a,'{"weapon":null}'),(a,'{"weapon":1}'),
      (a,'{"body":"helmet"}'),(a,'{"helmet":"shield"}'),(a,'{"other":"sword"}'),
      (a,'{"weapon":"bow"}'),(a,'{"offhand":"dagger"}'),(a,'{"weapon":"sword","offhand":"sword"}'),
      (a,'{"weapon":"sword","offhand":"dagger","shield":"shield"}'),
      (b,'{"weapon":"halberd","offhand":"wood_axe"}'),
      (b,'{"weapon":"wood_axe","offhand":"bow"}'),(c,'{"weapon":"bow","shield":"shield"}')
    ) test(cid,payload) LOOP
      BEGIN
        PERFORM cairn.loadout(attempt.cid,attempt.payload);
        RAISE SQLSTATE 'PZ809' USING MESSAGE='accepted invalid gear: '||coalesce(attempt.payload::text,'NULL');
      EXCEPTION WHEN raise_exception THEN NULL;
      END;
    END LOOP;
    IF (SELECT count(*) FROM cairn.trade_catalog WHERE code IN
       ('sword','dagger','bow','halberd','helmet','shield','gambeson','brigandine')) <> 8
       OR EXISTS (SELECT FROM cairn.trade_catalog WHERE code IN ('chainmail','plate')) THEN
      RAISE EXCEPTION 'unexpected gear availability in trade catalog';
    END IF;
    RAISE SQLSTATE 'PZ808' USING MESSAGE='roll back gear fixtures';
  EXCEPTION WHEN SQLSTATE 'PZ808' THEN NULL;
  END;
END $$;

-- Check deterministic boundaries and derive random expectations from recorded faces.
DO $$
DECLARE
  hero jsonb := '{"hp":4,"max_hp":4,"str":10,"max_str":10,"dex":8,"max_dex":8,
                  "wil":12,"max_wil":12,"armor":2,"status":"ready","scars":[]}';
  hit jsonb;
  u jsonb;
  scar jsonb;
  healed jsonb;
  dice jsonb;
  passed boolean;
  n integer;
  score integer;
  attr text;
BEGIN
  hit := cairn.resolve_damage(hero,1,true);
  IF hit->'unit' IS DISTINCT FROM hero OR hit->>'net' IS DISTINCT FROM '0' THEN
    RAISE EXCEPTION 'armor must absorb small hit'; END IF;
  hit := cairn.resolve_damage(hero,5,true);
  IF hit #>> '{unit,hp}' IS DISTINCT FROM '1' OR hit ?| ARRAY['scar','critical_save'] THEN
    RAISE EXCEPTION 'nonlethal HP hit'; END IF;
  hit := cairn.resolve_damage(hero,6,true);
  IF hit #>> '{scar,number}' IS DISTINCT FROM '4' OR hit ? 'critical_save' THEN
    RAISE EXCEPTION 'scar number should use net HP lost'; END IF;
  hit := cairn.resolve_damage(hero,9,true);
  passed := (hit #>> '{critical_save,roll}')::int <= 7;
  IF hit ? 'scar' OR hit #>> '{unit,hp}' IS DISTINCT FROM '0'
     OR hit #>> '{unit,str}' IS DISTINCT FROM '7' OR passed IS NULL
     OR hit #>> '{critical_save,target}' IS DISTINCT FROM '7'
     OR hit #>> '{unit,status}' IS DISTINCT FROM (CASE WHEN passed THEN 'ready' ELSE 'critical' END)
     OR hit ? 'morale_save' THEN RAISE EXCEPTION 'excess damage and reduced STR save'; END IF;

  hit := cairn.resolve_damage(hero || '{"hp":0,"str":1}',3,true);
  IF hit #>> '{unit,status}' IS DISTINCT FROM 'dead' OR hit #>> '{unit,str}' IS DISTINCT FROM '0'
     OR hit ?| ARRAY['critical_save','scar'] THEN RAISE EXCEPTION 'death at STR zero'; END IF;
  hit := cairn.resolve_damage(hero || '{"hp":0}',2,true);
  IF hit ?| ARRAY['critical_save','scar'] THEN RAISE EXCEPTION 'zero damage at zero HP'; END IF;
  hit := cairn.resolve_damage(hero,6,false);
  passed := (hit #>> '{morale_save,roll}')::int <= 12;
  IF passed IS NULL OR hit ?| ARRAY['scar','critical_save']
     OR hit #>> '{unit,status}' IS DISTINCT FROM (CASE WHEN passed THEN 'ready' ELSE 'fled' END)
     THEN RAISE EXCEPTION 'foe morale at exactly zero HP'; END IF;
  hit := cairn.resolve_damage(hero || '{"hp":0}',3,false);
  passed := (hit #>> '{critical_save,roll}')::int <= 9;
  IF passed IS NULL OR hit ? 'morale_save'
     OR hit #>> '{unit,status}' IS DISTINCT FROM (CASE WHEN passed THEN 'ready' ELSE 'dead' END)
     THEN RAISE EXCEPTION 'foe critical hit or repeated morale'; END IF;

  FOR n IN 1..12 LOOP
    hit := cairn.resolve_damage(hero || jsonb_build_object('hp',n,'max_hp',n,'armor',0),n,true);
    scar := hit->'scar';
    u := hit->'unit';
    IF u->>'hp' IS DISTINCT FROM '0' OR (n<>6 AND u->>'str' IS DISTINCT FROM '10')
       OR u #> '{scars,0}' IS DISTINCT FROM scar OR (scar->>'number')::int IS DISTINCT FROM n
       OR (scar->>'pending')::boolean IS DISTINCT FROM (n IN (3,4,5,7,8,11,12))
       OR NOT (scar ?& ARRAY['name','guidance']) THEN
      RAISE EXCEPTION 'missing scar state for %',n;
    END IF;
    IF n IN (1,4) AND NOT (scar ?& ARRAY['location_roll','location']) THEN
      RAISE EXCEPTION 'missing injury location for %',n;
    END IF;
    IF n IN (1,2,6,9) THEN
      dice := scar->'dice';
      SELECT sum(f::int) INTO score FROM jsonb_array_elements_text(dice) f;
      IF n=6 AND EXISTS (
        SELECT 1 FROM unnest(ARRAY['str','dex','wil']) k
        WHERE (u->>k)::int IS DISTINCT FROM
          CASE WHEN k=scar->>'attribute' THEN greatest((hero->>k)::int,score) ELSE (hero->>k)::int END
      ) THEN RAISE EXCEPTION 'head wound changed an unrelated attribute'; END IF;
      IF jsonb_array_length(dice) IS DISTINCT FROM (CASE WHEN n < 3 THEN 1 ELSE 3 END)
         OR EXISTS (SELECT FROM jsonb_array_elements_text(dice) f WHERE f::int NOT BETWEEN 1 AND 6) THEN
        RAISE EXCEPTION 'incorrect scar dice for %',n; END IF;
      IF n IN (1,2) AND (u->>'max_hp')::int IS DISTINCT FROM greatest(n,score) THEN
        RAISE EXCEPTION 'incorrect HP growth for %',n; END IF;
      IF n IN (6,9) THEN
        attr := scar->>'attribute';
        IF attr IS NULL OR attr NOT IN ('str','dex','wil') OR (n=9 AND attr<>'wil')
           OR (u->>('max_'||attr))::int IS DISTINCT FROM greatest((hero->>attr)::int,score)
           OR (n=6 AND (u->>attr)::int IS DISTINCT FROM greatest((hero->>attr)::int,score)) THEN
          RAISE EXCEPTION 'incorrect attribute change for %',n; END IF;
      END IF;
    ELSIF n IN (8,10) THEN
      passed := (scar #>> '{wil_save,roll}')::int <= 12;
      score := coalesce((scar #>> '{dice,0}')::int,0);
      IF passed IS NULL OR (passed AND score NOT BETWEEN 1 AND (CASE WHEN n=8 THEN 4 ELSE 6 END))
         OR (NOT passed AND score<>0) OR (u->>'max_wil')::int IS DISTINCT FROM 12+score THEN
        RAISE EXCEPTION 'incorrect WIL gain for %',n; END IF;
    END IF;
    IF n IN (3,4,5,7,8,11) THEN
      IF (n IN (3,11) AND u->>'deprived' IS DISTINCT FROM 'true')
         OR (n=7 AND u->>'hamstrung' IS DISTINCT FROM 'true')
         OR (n=8 AND u->>'deaf' IS DISTINCT FROM 'true')
         OR (n=11 AND u->>'status' IS DISTINCT FROM 'mortal') THEN
        RAISE EXCEPTION 'missing condition for %',n; END IF;
      healed := cairn.heal_scar(u,1);
      dice := healed #> '{scar,recovery_dice}';
      SELECT sum(f::int) INTO score FROM jsonb_array_elements_text(dice) f;
      IF healed #>> '{unit,scars,0,pending}' IS DISTINCT FROM 'false'
         OR healed #>> '{unit,status}' IS DISTINCT FROM 'ready'
         OR jsonb_array_length(dice) IS DISTINCT FROM (CASE n WHEN 8 THEN NULL::int
                                           WHEN 3 THEN 1 WHEN 7 THEN 3 ELSE 2 END)
         OR (n IN (3,11) AND healed #>> '{unit,deprived}' IS DISTINCT FROM 'false')
         OR (n=3 AND (healed #>> '{unit,max_hp}')::int IS DISTINCT FROM 3+score)
         OR (n IN (4,5) AND (healed #>> '{unit,max_hp}')::int IS DISTINCT FROM greatest(n,score))
         OR (n=7 AND (healed #>> '{unit,max_dex}')::int IS DISTINCT FROM greatest(8,score))
         OR (n=8 AND healed #>> '{unit,deaf}' IS DISTINCT FROM 'false')
         OR (n=11 AND (healed #>> '{unit,max_hp}')::int IS DISTINCT FROM score) THEN
        RAISE EXCEPTION 'incorrect scar recovery for %',n; END IF;
      u := healed->'unit';
    END IF;
    BEGIN
      PERFORM cairn.heal_scar(u,1);
      RAISE SQLSTATE 'PZ090' USING MESSAGE='accepted an invalid or repeated scar recovery';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    IF n=12 THEN
      IF u->>'doomed' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'missing doom'; END IF;
      hit := cairn.resolve_damage(u,1,true);
      passed := (hit #>> '{critical_save,roll}')::int <= 9;
      IF passed IS NULL OR hit #>> '{unit,doomed}' IS DISTINCT FROM 'false'
         OR hit #>> '{unit,scars,0,pending}' IS DISTINCT FROM 'false'
         OR hit #>> '{unit,status}' IS DISTINCT FROM (CASE WHEN passed THEN 'ready' ELSE 'dead' END)
         THEN RAISE EXCEPTION 'doomed critical save'; END IF;
      IF passed THEN
        SELECT sum(f::int) INTO score FROM jsonb_array_elements_text(hit #> '{doom,dice}') f;
        IF score IS NULL OR (hit #>> '{unit,max_hp}')::int IS DISTINCT FROM greatest(12,score) THEN
          RAISE EXCEPTION 'doomed growth'; END IF;
      END IF;
    END IF;
  END LOOP;
END $$;

-- Instant chat flow. Use only the two public entry points, including for retries.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  hero jsonb := '{"name":"Test","hero":"Mara"}';
  staff jsonb := '{"item":"walking_staff","quantity":1}';
  enemy jsonb := '{"name":"Brigand","hp":6,"str":10,"wil":10,"armor":1,"die":6}';
  initial jsonb;
  profile jsonb;
  reply jsonb;
  snapshot jsonb;
  hp integer;
BEGIN
  BEGIN
    initial := cairn.play(cid,-1,'start','Road',hero);
    profile := initial #> '{turn,d20}';
    IF initial #>> '{turn,id}' IS DISTINCT FROM cid::text
       OR initial #>> '{turn,version}' IS DISTINCT FROM '1'
       OR profile->>'can_swap' IS DISTINCT FROM 'true'
       OR initial #> '{result,dice}' IS NULL
       OR initial->'result' IS DISTINCT FROM (cairn.play(cid,-1,'start','Road',hero)->'result')
       OR initial->'turn' IS DISTINCT FROM cairn.turn(cid) THEN
      RAISE EXCEPTION 'start or replay lost the original rolls, version or campaign';
    END IF;
    reply := cairn.play(cid,1,'swap','Swap','{"first":"str","second":"dex"}');
    IF reply #>> '{turn,d20,str}' IS DISTINCT FROM profile->>'dex'
       OR reply #>> '{turn,d20,dex}' IS DISTINCT FROM profile->>'str'
       OR reply #>> '{turn,d20,wil}' IS DISTINCT FROM profile->>'wil'
       OR reply #>> '{turn,d20,can_swap}' IS DISTINCT FROM 'false' THEN
      RAISE EXCEPTION 'attribute swap mismatch';
    END IF;
    reply := cairn.play(cid,2,'ready','Prepare');
    hp := (reply #>> '{turn,fighter,hp}')::int;
    IF hp IS NULL OR hp NOT BETWEEN 1 AND 6
       OR (reply #>> '{turn,fighter,max_hp}')::int IS DISTINCT FROM hp
       OR reply #>> '{turn,fighter,str}' IS DISTINCT FROM profile->>'dex'
       OR reply #>> '{turn,fighter,status}' IS DISTINCT FROM 'ready'
       OR reply->'result' IS DISTINCT FROM (cairn.play(cid,2,'ready','Prepare')->'result')
       OR reply->'turn' IS DISTINCT FROM cairn.turn(cid) THEN
      RAISE EXCEPTION 'HP, profile or ready replay mismatch';
    END IF;
    BEGIN
      PERFORM cairn.play(cid,99,'scene','Wrong version');
      RAISE SQLSTATE 'PZ811' USING MESSAGE='accepted a version conflict';
    EXCEPTION WHEN serialization_failure THEN NULL;
    END;
    PERFORM cairn.play(cid,3,'take','Find staff',staff);
    PERFORM cairn.play(cid,4,'equip','Equip staff','{"weapon":"walking_staff"}');
    snapshot := cairn.turn(cid);
    BEGIN
      PERFORM cairn.play(cid,5,'drop','Drop equipped staff',staff);
      RAISE SQLSTATE 'PZ811' USING MESSAGE='dropped an equipped item';
    EXCEPTION WHEN raise_exception OR invalid_parameter_value OR check_violation THEN NULL;
    END;
    BEGIN
      PERFORM cairn.play(cid,5,'fight','Invalid armor',enemy || '{"armor":4}'::jsonb);
      RAISE SQLSTATE 'PZ811' USING MESSAGE='accepted armor above three';
    EXCEPTION WHEN raise_exception OR invalid_parameter_value OR check_violation THEN NULL;
    END;
    IF snapshot IS DISTINCT FROM cairn.turn(cid) OR snapshot #>> '{fighter,die}' IS DISTINCT FROM '6'
       OR snapshot #>> '{fighter,gear,weapon}' IS DISTINCT FROM 'walking_staff' THEN
      RAISE EXCEPTION 'invalid command changed inventory, gear or version';
    END IF;
    reply := cairn.play(cid,5,'scene','At the bridge');
    IF reply #>> '{turn,scene}' IS DISTINCT FROM 'At the bridge'
       OR reply->'turn' IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'resume lost the scene'; END IF;
    reply := cairn.play(cid,6,'fight','Ambush',enemy);
    snapshot := cairn.turn(cid);
    IF snapshot->>'version' IS DISTINCT FROM '7' OR reply->'turn' IS DISTINCT FROM snapshot
       OR reply->'result' IS DISTINCT FROM (cairn.play(cid,6,'fight','Ambush',enemy)->'result')
       OR snapshot IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'fight replay mismatch'; END IF;
    -- The opening DEX roll can let the enemy act first and incapacitate the hero.
    IF snapshot #>> '{fighter,status}' = 'ready' THEN
      IF snapshot #>> '{foe,hp}' IS DISTINCT FROM '6' THEN RAISE EXCEPTION 'missing foe'; END IF;
      reply := cairn.play(cid,7,'attack','Staff strike');
      snapshot := cairn.turn(cid);
      IF snapshot->>'version' IS DISTINCT FROM '8' OR reply->'turn' IS DISTINCT FROM snapshot
         OR reply->'result' IS DISTINCT FROM (cairn.play(cid,7,'attack','Staff strike')->'result')
         OR snapshot IS DISTINCT FROM cairn.turn(cid) THEN RAISE EXCEPTION 'attack replay mismatch'; END IF;
      -- A d6 staff against armor 1 cannot remove all six HP in a single blow.
      IF snapshot #>> '{fighter,status}' = 'ready' AND
         coalesce((snapshot #>> '{foe,hp}')::int,0) NOT BETWEEN 1 AND 6 THEN
        RAISE EXCEPTION 'staff strike exceeded its damage range';
      END IF;
    END IF;
    RAISE SQLSTATE 'PZ810' USING MESSAGE='roll back instant play fixtures';
  EXCEPTION WHEN SQLSTATE 'PZ810' THEN NULL;
  END;
END $$;

-- Force boundary conditions in isolated synthetic profiles without relying on luck.
DO $$
DECLARE
  cid uuid := gen_random_uuid();
  enemy jsonb := '{"name":"Scout","hp":8,"str":12,"wil":10,"armor":1,"die":4}';
  profile jsonb;
  reply jsonb;
  hit jsonb;
  n integer;
BEGIN
  BEGIN
    IF (SELECT api_version FROM cairn.instant_start)<>8 OR (SELECT api_version FROM cairn.start_context)<>8
       OR (SELECT position('cairn.play' IN instructions) FROM cairn.instant_start)=0 THEN
      RAISE EXCEPTION 'incomplete startup context';
    END IF;
    PERFORM cairn.play(cid,-1,'start','Road','{"name":"Boundary","hero":"Mara"}');
    PERFORM cairn.play(cid,1,'ready','Begin');
    BEGIN
      PERFORM cairn.play(cid,2,'open_encounter','Bypass','{"foe":"Bandit","threat":1}');
      RAISE SQLSTATE 'PZ821' USING MESSAGE='accepted legacy encounter for fighter';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    SELECT unit INTO STRICT profile FROM cairn.fighters WHERE campaign_id=cid;
    UPDATE cairn.fighters SET unit=unit || '{"hp":0,"str":2,"status":"critical"}' WHERE campaign_id=cid;
    BEGIN
      PERFORM cairn.play(cid,2,'wait','Skip aid','{"hours":2}');
      RAISE SQLSTATE 'PZ821' USING MESSAGE='time bypassed critical injury';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    BEGIN
      PERFORM cairn.play(cid,2,'retire','Skip aid','{"name":"Other","vigor":1,"insight":1,"finesse":0}');
      RAISE SQLSTATE 'PZ821' USING MESSAGE='retirement bypassed critical injury';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM cairn.play(cid,2,'aid','Bandaged','{"treated":true}');
    reply := cairn.play(cid,3,'save','Force door','{"attribute":"str"}');
    IF reply#>>'{result,target}' IS DISTINCT FROM '2' OR reply#>>'{turn,d20,str}' IS DISTINCT FROM '2' THEN
      RAISE EXCEPTION 'save ignored current STR';
    END IF;
    reply := cairn.play(cid,4,'breathe','Drink','{"safe_water":true}');
    IF reply#>'{turn,fighter,hp}' IS DISTINCT FROM profile->'max_hp' OR reply#>>'{turn,d20,str}'<>'2' THEN
      RAISE EXCEPTION 'incorrect short rest';
    END IF;
    reply := cairn.play(cid,5,'care','Infirmary','{"supplied_healer":true}');
    IF reply#>'{turn,d20,str}' IS DISTINCT FROM profile->'max_str' OR reply#>>'{turn,clock,day}'<>'8' THEN
      RAISE EXCEPTION 'incorrect recovery time or STR';
    END IF;
    UPDATE cairn.fighters SET unit=cairn.take_scar(unit || '{"hp":0}'::jsonb,11)->'unit' WHERE campaign_id=cid;
    reply := cairn.play(cid,6,'heal_scar','Urgent healing','{"index":1}');
    IF reply#>>'{turn,status}' IS DISTINCT FROM 'active' THEN RAISE EXCEPTION 'mortal scar not healed'; END IF;
    UPDATE cairn.fighters SET unit=unit || '{"hp":0,"status":"critical"}' WHERE campaign_id=cid;
    reply := cairn.play(cid,7,'expire','No treatment for an hour','{"untreated_hour":true}');
    IF reply#>>'{turn,status}' IS DISTINCT FROM 'dead' OR reply#>>'{turn,clock,hour}' IS DISTINCT FROM '9'
       OR (SELECT (lifecycle->>'recovery_eligible')::boolean FROM cairn.campaign_context WHERE id=cid) THEN
      RAISE EXCEPTION 'incorrect death or deadline';
    END IF;
    PERFORM cairn.play(cid,8,'replace','Next','{"name":"Other","vigor":1,"finesse":1,"insight":0}');
    IF cairn.turn(cid)->'fighter' IS DISTINCT FROM 'null'::jsonb OR
       (SELECT unit->>'status' FROM cairn.fighters WHERE campaign_id=cid AND generation=1)<>'dead' THEN
      RAISE EXCEPTION 'generation isolation failed';
    END IF;

    -- Test the two-weapon rule without assigning fake weapon data to the player.
    FOR n IN 1..16 LOOP
      hit := cairn.blow('{"die":6,"second_die":8}',enemy || '{"status":"ready"}',false,'normal');
      IF jsonb_array_length(hit->'dice')<>2 OR (hit->>'damage')::int IS DISTINCT FROM
         greatest((hit#>>'{dice,0}')::int,(hit#>>'{dice,1}')::int) THEN RAISE EXCEPTION 'dual attack'; END IF;
    END LOOP;
    RAISE SQLSTATE 'PZ820' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PZ820' THEN NULL;
  END;
END $$;

-- A failed initiative can end a fight in its opening event. No active lock
-- should survive that result. A natural 1 still wins initiative.
DO $$
DECLARE
  cid uuid;
  answer jsonb;
  foe jsonb := '{"name":"Scout","hp":6,"str":10,"wil":10,"armor":1,"die":6}';
BEGIN
  BEGIN
    FOR i IN 1..4 LOOP
      cid := gen_random_uuid();
      PERFORM cairn.play(cid,-1,'start','Road','{"name":"Opening","hero":"Mara"}');
      PERFORM cairn.play(cid,1,'ready','Begin');
      UPDATE cairn.fighters SET unit=unit || '{"hp":0,"str":1,"dex":1}' WHERE campaign_id=cid;
      answer := cairn.play(cid,2,'fight','Ambush',foe);
      IF NOT (answer#>>'{result,initiative,success}')::boolean THEN
        IF answer#>>'{turn,status}' IS DISTINCT FROM 'dead' OR answer#>>'{turn,version}' IS DISTINCT FROM '3'
           OR cairn.active_encounter(cid) IS NOT NULL OR answer#>'{turn,foe}' IS DISTINCT FROM 'null'::jsonb
           OR answer#>>'{result,counter,str_loss}' IS DISTINCT FROM '1'
           OR answer->'result' IS DISTINCT FROM cairn.play(cid,2,'fight','Ambush',foe)->'result' THEN
          RAISE EXCEPTION 'incorrect opening knockout or replay';
        END IF;
        EXIT;
      END IF;
    END LOOP;
    RAISE SQLSTATE 'PZ821' USING MESSAGE='rollback';
  EXCEPTION WHEN SQLSTATE 'PZ821' THEN NULL;
  END;
END $$;
