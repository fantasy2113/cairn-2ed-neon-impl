-- API 20. Adapted from Yochai Gal, Cairn 2e, CC BY-SA 4.0.
-- See docs/engine-v20.md for changes, attribution and scope.
BEGIN;

DO $$
BEGIN
  IF (SELECT api_version FROM cairn.start_context) IS DISTINCT FROM 19
     OR (SELECT array_agg(version ORDER BY version) FROM cairn.schema_migrations)
        IS DISTINCT FROM ARRAY[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19] THEN
    RAISE EXCEPTION 'expected API 19 and migrations 001 through 019';
  END IF;
END $$;

CREATE TABLE cairn.vehicles(
   campaign_id uuid NOT NULL,generation int NOT NULL,key text NOT NULL CHECK(key COLLATE "C" ~ '^[a-z][a-z0-9_]{0,39}$'),
   kind text NOT NULL CHECK(kind IN ('cart','wagon','burial')),
   capacity int GENERATED ALWAYS AS (CASE kind WHEN 'cart' THEN 4 WHEN 'wagon' THEN 8 ELSE 6 END) STORED,
   cargo jsonb NOT NULL DEFAULT '{}' CHECK(jsonb_typeof(cargo)='object'),
   pulling boolean NOT NULL DEFAULT false CHECK(NOT pulling OR kind='cart'),
   parked text,
   PRIMARY KEY(campaign_id,generation,key),
   FOREIGN KEY(campaign_id,generation) REFERENCES cairn.fighters(campaign_id,generation)
 );

CREATE UNIQUE INDEX one_pulled_cart ON cairn.vehicles(campaign_id,generation) WHERE pulling;

CREATE FUNCTION cairn.cart_slots(p_campaign uuid) RETURNS int LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT CASE WHEN EXISTS(SELECT FROM cairn.vehicles v JOIN cairn.campaigns c
   ON c.id=v.campaign_id AND c.hero_generation=v.generation WHERE c.id=p_campaign AND v.pulling) THEN 2 ELSE 0 END
$$;

CREATE OR REPLACE VIEW cairn.carry_state AS
SELECT c.id, f.generation IS NOT NULL AS uses_slots,
       CASE WHEN f.generation IS NULL THEN 8 WHEN f.backpack THEN 10 ELSE 4 END AS capacity,
       f.backpack, f.pack_fatigue AS fatigue, f.pending_at IS NOT NULL AS pending,
       f.needs, coalesce((f.unit->>'deprived')::boolean,false) AS deprived,
       f.next_fatigue_at-c.elapsed_hours AS due_in,
       (f.generation IS NOT NULL AND c.coins>=100)::int AS coin_slots,
       i.item_slots+m.magic_slots+r.ration_slots+coalesce((f.unit->>'extra_load')::int,0)+cairn.cart_slots(c.id) AS item_slots, i.items, m.magic, m.magic_slots,
       CASE WHEN f.third_pending THEN 3 WHEN f.second_pending THEN 2 WHEN f.pending_at IS NOT NULL THEN 1 ELSE 0 END AS pending_count,
       r.tracks_rations, r.ration_slots
FROM cairn.campaigns c
LEFT JOIN cairn.fighters f ON f.campaign_id=c.id AND f.generation=c.hero_generation
CROSS JOIN LATERAL (
  SELECT coalesce(sum(x.quantity * CASE WHEN f.generation IS NULL THEN d.weight ELSE d.slots END),0)::int AS item_slots,
         coalesce(jsonb_agg(jsonb_build_object('code',d.code,'name',d.name,'quantity',x.quantity) ||
            CASE WHEN f.generation IS NULL THEN jsonb_build_object('weight',d.weight,'strike_bonus',d.strike_bonus)
                 ELSE jsonb_build_object('slots',d.slots) END ORDER BY d.code),'[]'::jsonb) AS items
  FROM cairn.inventory x JOIN cairn.slot_catalog d ON d.code=x.item_code
  WHERE x.campaign_id=c.id
) i
CROSS JOIN LATERAL (
  SELECT coalesce(sum(a.slots),0)::int AS magic_slots,
         coalesce(jsonb_agg(jsonb_strip_nulls(to_jsonb(a)-
            ARRAY['campaign_id','generation','status','dropped_at']) ORDER BY a.key),'[]'::jsonb) AS magic
  FROM cairn.magic_items a WHERE a.campaign_id=c.id AND a.generation=f.generation AND a.status='held'
) m
CROSS JOIN LATERAL (
  SELECT coalesce(f.unit ? 'background',false) AS tracks_rations,
         cairn.ration_cost(f.unit ? 'background',c.supplies) AS ration_slots
) r;

CREATE FUNCTION cairn.stone_rescue(p_id uuid,u jsonb) RETURNS jsonb
LANGUAGE sql STABLE STRICT SET search_path=pg_catalog AS $$
  SELECT CASE WHEN u->>'status'='dead' AND u->>'stone_since' IS NOT NULL AND u->>'debt_paid' IS NULL
    AND EXISTS(SELECT FROM cairn.character_origins o JOIN cairn.campaigns c
      ON c.id=o.campaign_id AND c.hero_generation=o.generation
      WHERE c.id=p_id AND o.confirmed AND o.data->'bonds' @> '[{"face":15}]')
    THEN u||jsonb_build_object('stone_saved',true,'hp',0,'str',greatest(1,(u->>'str')::int),
      'status',CASE WHEN u->'scars' @> '[{"number":11,"pending":true}]' THEN 'mortal' ELSE 'critical' END)
    ELSE u END
$$;

CREATE FUNCTION cairn.spirit_cost(f cairn.fighters,v int) RETURNS cairn.fighters
LANGUAGE plpgsql STABLE STRICT SET search_path=pg_catalog AS $$
DECLARE day_no int;
BEGIN
  IF f.pending_at IS NOT NULL OR NOT f.unit ? 'background' THEN RETURN f; END IF;
  SELECT ((c.elapsed_hours::bigint+8)/24+1)::int INTO day_no
    FROM cairn.campaigns c JOIN cairn.character_origins o ON c.id=o.campaign_id AND o.generation=f.generation
    JOIN cairn.inventory i ON c.id=i.campaign_id AND i.item_code='kit_schelmgeist'
    WHERE c.id=f.campaign_id AND o.confirmed AND o.data->'bonds' @> '[{"face":10}]';
  IF FOUND AND day_no IS DISTINCT FROM (f.unit->>'spirit_day')::int THEN
    f.unit:=f.unit||jsonb_build_object('spirit_day',day_no,'spirit_at',v);
  END IF;
  RETURN f;
END $$;

ALTER TABLE cairn.expeditions ADD COLUMN teams jsonb NOT NULL DEFAULT '{}'
  CHECK(jsonb_typeof(teams)='object' AND (active OR teams='{}'::jsonb));

-- One world clock. Once the main party has spent a watch, each
-- detached party must catch up independently before time advances again.
CREATE FUNCTION cairn.team_waiting(teams jsonb,h int) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog AS $$
  SELECT EXISTS(SELECT FROM jsonb_each(teams) t
    WHERE (t.value->>'hour')::int<h OR t.value->'pending'<>'[]'::jsonb)
$$;

-- Turn consumers need the other party's own watch, weather and roster.
CREATE FUNCTION cairn.team_overview(cid uuid,gen int,h int,teams jsonb) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT coalesce(jsonb_object_agg(t.key, t.value||jsonb_build_object(
    'due',(t.value->>'hour')::int<h,'watch',(ARRAY['morning','afternoon','night'])[1+(t.value->>'hour')::int/8%3],
    'day',d.day,'weather',d.data,'weather_choice',coalesce(
       (t.value#>>'{course,paid_day}')::int<>d.day AND (d.data->>'choice')::boolean,false),
    'roster',(SELECT jsonb_object_agg(a.key,jsonb_build_object('name',a.name,'kind',a.kind,'unit',a.unit,
      'cargo',a.cargo,'paid_until',a.paid_until,'capacity',a.capacity,'used',cairn.ally_load(a)))
      FROM cairn.allies a WHERE a.campaign_id=cid AND a.generation=gen AND t.value->'members' ? a.key)
  )),'{}'::jsonb) FROM jsonb_each(teams) t JOIN cairn.weather_days d
    ON d.campaign_id=cid AND d.day=1+(t.value->>'hour')::int/24
$$;

INSERT INTO cairn.origin_items(code,name,slots,part,die,armor,hands,uses) VALUES
 ('cudgel','Knüppel',1,'weapon',6,0,1,NULL),
 ('sickle','Sichel',1,'weapon',6,0,1,NULL),
 ('spear','Speer',1,'weapon',8,0,1,NULL),
 ('mace','Streitkolben',1,'weapon',8,0,1,NULL),
 ('flail','Flegel',1,'weapon',8,0,1,NULL),
 ('war_hammer','Kriegshammer',2,'weapon',10,0,2,NULL),
 ('animal_feed','Tierfutter',2,NULL,0,0,0,3),
 ('book','Buch',1,NULL,0,0,0,NULL),
 ('chest','Truhe',1,NULL,0,0,0,NULL),
 ('complex_instrument','Komplexes Instrument',1,NULL,0,0,0,NULL),
 ('grappling_hook','Wurfhaken',1,NULL,0,0,0,NULL),
 ('sedative','Beruhigungsmittel',1,NULL,0,0,0,NULL),
 ('trap','Falle (W6 STR-Schaden)',1,NULL,0,0,0,NULL);

INSERT INTO cairn.item_catalog(code,name,weight,strike_bonus)
 SELECT code,name,greatest(1,slots),(part IS NOT DISTINCT FROM 'weapon')::int
 FROM cairn.origin_items WHERE code IN ('cudgel','sickle','spear','mace','flail','war_hammer',
   'animal_feed','book','chest','complex_instrument','grappling_hook','sedative','trap');

-- Keep the API 18 price view and the original merchants intact. New
-- products have no legacy tariff and include prices beyond its range.
CREATE VIEW cairn.handbook_market AS
 WITH goods(code,category,gp) AS (
   SELECT code,'gear',gp FROM cairn.creation_market
   UNION ALL VALUES
   ('bandages','gear',30),('book','gear',50),('chest','gear',25),('kit_kompass','gear',75),
   ('complex_instrument','gear',50),('grappling_hook','gear',25),('sedative','gear',30),
   ('kit_fernrohr','gear',40),('kit_dietriche','gear',25),('trap','gear',35),
   ('shield','armor',10),('helmet','armor',10),('gambeson','armor',15),
   ('brigandine','armor',20),('chainmail','armor',40),('plate','armor',60),
   ('dagger','weapon',5),('cudgel','weapon',5),('sickle','weapon',5),('walking_staff','weapon',5),
   ('spear','weapon',10),('sword','weapon',10),('mace','weapon',10),('wood_axe','weapon',10),('flail','weapon',10),
   ('halberd','weapon',20),('war_hammer','weapon',20),('kit_langschwert','weapon',20),
   ('kit_schleuder','weapon',5),('bow','weapon',20),('kit_armbrust','weapon',30),
   ('animal_feed','provisions',5)
 )
 SELECT i.code,i.name,g.category,g.gp AS buy_price,g.gp/2 AS sell_price,
        'shop_offer'::text AS action,i.slots,coalesce(o.uses,CASE WHEN i.code IN ('torch','bandages') THEN 3 END) AS uses,
        NULL::int AS capacity
 FROM goods g JOIN cairn.slot_catalog i USING(code)
 LEFT JOIN cairn.origin_items o ON o.code=g.code
 UNION ALL SELECT role,de,'hireling',rate,NULL,'hire',NULL,NULL,10 FROM cairn.hire_roles
 UNION ALL VALUES
   ('supplies','Reisevorrat','provisions',10,5,'shop_offer',1,3,NULL),
   ('horse','Pferd','transport',75,NULL,'mount',NULL,NULL,4),
   ('mule','Maultier (langsam)','transport',30,NULL,'mount',NULL,NULL,6),
   ('cart','Handkarren','transport',30,NULL,'vehicle',2,NULL,4),
   ('wagon','Wagen (langsam)','transport',200,NULL,'vehicle',NULL,NULL,8),
   ('carriage','Platz in der Kutsche','transport',5,NULL,'service',NULL,NULL,1),
   ('passage','Schiffspassage','transport',10,NULL,'service',NULL,NULL,1),
   ('room','Kost und Logis','service',10,NULL,'camp',NULL,NULL,1),
   ('private','Privatzimmer mit Verpflegung','service',35,NULL,'camp',NULL,NULL,4),
   ('stable','Stall und Futter','service',5,NULL,'camp',NULL,NULL,1),
   ('medical','Ärztliche Behandlung','service',50,NULL,'care',NULL,NULL,1);

CREATE VIEW cairn.market_goods AS
 SELECT t.code,t.name,t.item_code,t.buy_price,false AS guide_only FROM cairn.trade_catalog t
 UNION ALL SELECT h.code,h.name,h.code,h.buy_price,true
   FROM cairn.handbook_market h WHERE h.action='shop_offer'
   AND NOT EXISTS(SELECT FROM cairn.trade_catalog t WHERE t.code=h.code);

CREATE TABLE cairn.market_stock (
   campaign_id uuid NOT NULL,npc_key text NOT NULL,product_code text NOT NULL REFERENCES cairn.item_catalog(code),
   quantity int NOT NULL CHECK(quantity BETWEEN 0 AND 99),
   PRIMARY KEY(campaign_id,npc_key,product_code),
   FOREIGN KEY(campaign_id,npc_key) REFERENCES cairn.npcs(campaign_id,key)
 );

CREATE VIEW cairn.market_offers AS
 SELECT campaign_id,npc_key,product_code,quantity,pricing FROM cairn.shop_stock
 UNION ALL SELECT campaign_id,npc_key,product_code,quantity,'guide' FROM cairn.market_stock;

CREATE VIEW cairn.origin_vehicles AS
 SELECT campaign_id,generation,CASE data->>'id' WHEN '16' THEN 'cart' ELSE 'burial' END AS key
 FROM cairn.character_origins WHERE confirmed AND
   (data->>'id'='16' OR (data->>'id'='4' AND data#>>'{stories,0,face}'='4'));

INSERT INTO cairn.vehicles(campaign_id,generation,key,kind)
 SELECT o.campaign_id,o.generation,o.key,o.key FROM cairn.origin_vehicles o JOIN cairn.campaigns c
   ON o.campaign_id=c.id AND o.generation=c.hero_generation WHERE c.lifecycle_status='open';

CREATE FUNCTION cairn.vehicle_snapshot(p_id uuid) RETURNS jsonb
 LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT coalesce(jsonb_object_agg(v.key,jsonb_build_object(
   'kind',v.kind,'capacity',v.capacity,'cargo',v.cargo,'pulling',v.pulling,'parked',v.parked,
   'used',(SELECT coalesce(sum(s.slots*x.value::int),0) FROM jsonb_each_text(v.cargo) x
           JOIN cairn.slot_catalog s ON s.code=x.key))),'{}'::jsonb)
 FROM cairn.campaigns c JOIN cairn.vehicles v ON v.campaign_id=c.id AND v.generation=c.hero_generation
 WHERE c.id=p_id
$$;

CREATE OR REPLACE FUNCTION cairn.market_action(
  p_campaign uuid,p_expected int,p_command uuid,p_kind text,p_text text,p_data jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; f cairn.fighters; prior cairn.events; a cairn.allies;
  req jsonb; res jsonb; detail jsonb := '{}'; outcome text := p_kind;
  who text := p_data->>'key'; code text;
  fee int:=0; qty int; held int; stored int; used int; v cairn.vehicles; offer cairn.handbook_market;
BEGIN
  IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS NULL
     OR p_text IS NULL OR NOT cairn.has_content(p_text) OR length(p_text)>4000
     OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'invalid market command'; END IF;
  req := jsonb_build_object('api','market_action','expected',p_expected,'kind',p_kind,'text',p_text,'data',p_data);
  SELECT * INTO c FROM cairn.campaigns WHERE id=p_campaign FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
  SELECT * INTO prior FROM cairn.events WHERE campaign_id=c.id AND command_id=p_command;
  IF FOUND THEN
    IF prior.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'command ID reused with different payload'; END IF;
    RETURN prior.result;
  END IF;
  IF c.version<>p_expected THEN RAISE EXCEPTION 'version conflict: current %',c.version USING ERRCODE='40001'; END IF;
  SELECT * INTO f FROM cairn.fighters WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF NOT FOUND OR c.lifecycle_status<>'open' OR c.health=0 OR f.unit->>'status'<>'ready'
     OR f.pending_at IS NOT NULL OR f.foe IS NOT NULL
     OR EXISTS(SELECT 1 FROM cairn.encounters WHERE campaign_id=c.id AND status='active') THEN
    RAISE EXCEPTION 'need a ready hero outside combat with no outstanding pack loss';
  END IF;
  IF p_kind NOT IN ('service','vehicle','pull_cart','load_vehicle','unload_vehicle') THEN
    RAISE EXCEPTION 'unknown marketplace action'; END IF;
  IF p_kind<>'service' AND (jsonb_typeof(p_data->'key') IS DISTINCT FROM 'string' OR who COLLATE "C" !~ '^[a-z][a-z0-9_]{0,39}$') THEN
    RAISE EXCEPTION 'vehicle key required'; END IF;
  IF p_kind IN ('service','vehicle') THEN
    IF p_data-ARRAY['key','product','confirm']<>'{}'::jsonb OR p_data->'confirm' IS DISTINCT FROM 'true'::jsonb
       OR (p_kind='service' AND p_data ? 'key') OR
        EXISTS(SELECT FROM cairn.dungeons WHERE campaign_id=c.id AND generation=c.hero_generation AND active) OR
        EXISTS(SELECT FROM cairn.expeditions WHERE campaign_id=c.id AND generation=c.hero_generation AND active) THEN
      RAISE EXCEPTION 'confirm an available service or vehicle purchase at a safe stop'; END IF;
    SELECT m.* INTO offer FROM cairn.handbook_market m WHERE m.code=p_data->>'product' AND m.action=p_kind;
    IF NOT FOUND OR c.coins<offer.buy_price THEN RAISE EXCEPTION 'unknown vehicle or service, or not enough gold'; END IF;
    fee:=offer.buy_price;
    IF p_kind='vehicle' THEN
      INSERT INTO cairn.vehicles(campaign_id,generation,key,kind,parked)
        VALUES(c.id,c.hero_generation,who,offer.code,CASE WHEN offer.code='cart' THEN cairn.drop_site(c.id) END);
    END IF;
    detail:=jsonb_build_object('product',offer.code,'paid',fee,'capacity',offer.capacity);
  ELSE
    SELECT * INTO v FROM cairn.vehicles WHERE campaign_id=c.id AND generation=c.hero_generation AND key=who;
    IF NOT FOUND OR (v.parked IS NOT NULL AND v.parked IS DISTINCT FROM cairn.drop_site(c.id)) THEN
      RAISE EXCEPTION 'vehicle unavailable at this site'; END IF;
    IF p_kind='pull_cart' THEN
      IF v.kind<>'cart' OR p_data-'key'-'pull'<>'{}'::jsonb OR jsonb_typeof(p_data->'pull') IS DISTINCT FROM 'boolean'
        OR (p_data->>'pull')::boolean=v.pulling THEN RAISE EXCEPTION 'expected a changed cart setting'; END IF;
      UPDATE cairn.vehicles SET pulling=NOT v.pulling,parked=CASE WHEN v.pulling THEN cairn.drop_site(c.id) END
        WHERE campaign_id=c.id AND generation=c.hero_generation AND key=who;
      PERFORM cairn.loadout(c.id,f.unit->'gear');
      detail:=jsonb_build_object('pulling',NOT v.pulling);
    ELSE
      a.cargo:=v.cargo;
      a.capacity:=v.capacity;
      a.unit:='{"gear":{}}';
      code := p_data->>'item';
      IF p_data-ARRAY['key','item','quantity']<>'{}'::jsonb OR jsonb_typeof(p_data->'item') IS DISTINCT FROM 'string'
         OR jsonb_typeof(p_data->'quantity') IS DISTINCT FROM 'number' OR p_data->>'quantity' !~ '^([1-9]|10)$'
         OR a.capacity=0 OR code='kit_leuchtschnecke' OR NOT EXISTS(SELECT FROM cairn.slot_catalog catalog WHERE catalog.code=p_data->>'item')
        THEN RAISE EXCEPTION 'expected a carrier and 1 to 10 ordinary items'; END IF;
      qty := (p_data->>'quantity')::int;
      SELECT coalesce((SELECT i.quantity FROM cairn.inventory i WHERE i.campaign_id=c.id AND i.item_code=code),0) INTO held;
      stored := coalesce((a.cargo->>code)::int,0);
      IF p_kind='load_vehicle' THEN
        IF qty>held OR stored+qty+(SELECT count(*) FROM jsonb_each_text(a.unit->'gear') WHERE value=code)>10 THEN
          RAISE EXCEPTION 'insufficient items or stack too large'; END IF;
        IF EXISTS(SELECT FROM cairn.character_origins o CROSS JOIN LATERAL jsonb_array_elements(o.data->'kit') k
            WHERE o.campaign_id=c.id AND o.generation=c.hero_generation AND o.confirmed
              AND k ? 'bound' AND k->>'code'=code) THEN RAISE EXCEPTION 'a bound item stays with this hero'; END IF;
        IF qty=held AND EXISTS(SELECT FROM cairn.dungeons d WHERE d.campaign_id=c.id AND d.generation=c.hero_generation
          AND ((code='torch' AND (d.torch_spent>0 OR d.light='torch')) OR (code='kit_olkanne' AND d.oil_spent>0)
             OR (code='storm_lamp' AND d.light='lamp'))) THEN
          RAISE EXCEPTION 'burning lights and partly used fuel stay with the hero'; END IF;
        a.cargo := a.cargo||jsonb_build_object(code,stored+qty);
        IF held=qty THEN DELETE FROM cairn.inventory WHERE campaign_id=c.id AND item_code=code;
        ELSE UPDATE cairn.inventory SET quantity=quantity-qty WHERE campaign_id=c.id AND item_code=code; END IF;
        PERFORM cairn.loadout(c.id,f.unit->'gear');
      ELSE
        IF qty>stored OR held+qty>10 OR NOT cairn.fits(c.id,code,qty,c.coins) THEN
          RAISE EXCEPTION 'check cargo and room in the hero pack'; END IF;
        IF stored=qty THEN a.cargo := a.cargo-code;
        ELSE a.cargo := a.cargo||jsonb_build_object(code,stored-qty); END IF;
        INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES(c.id,code,qty)
          ON CONFLICT(campaign_id,item_code) DO UPDATE SET quantity=cairn.inventory.quantity+excluded.quantity;
      END IF;
      used := cairn.ally_load(a);
      IF p_kind='load_vehicle' AND used>a.capacity THEN RAISE EXCEPTION 'carrier capacity exceeded'; END IF;
      detail := jsonb_build_object('item',code,'quantity',qty,'used',used);
      UPDATE cairn.vehicles SET cargo=a.cargo WHERE campaign_id=c.id AND generation=c.hero_generation AND key=who;
    END IF;
  END IF;
  UPDATE cairn.campaigns SET coins=coins-fee,version=version+1 WHERE id=c.id RETURNING * INTO c;
  detail:=detail||jsonb_strip_nulls(jsonb_build_object('key',who));
  res:=jsonb_build_object('kind',p_kind,'text',p_text,'state',to_jsonb(c),'detail',detail,'outcome',outcome);
  INSERT INTO cairn.events(campaign_id,version,command_id,request,result) VALUES(c.id,c.version,p_command,req,res);
  RETURN res;
END $$;

-- A blast rolls again for each target. Simultaneous hits on one defender
-- still use only the highest die, even when several areas overlap.
CREATE FUNCTION cairn.area_members(c cairn.campaigns, destinations jsonb) RETURNS void
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE k text;
BEGIN
  IF jsonb_typeof(destinations) IS DISTINCT FROM 'array' OR jsonb_array_length(destinations)=0
     OR EXISTS(SELECT FROM jsonb_array_elements(destinations) v WHERE jsonb_typeof(v)<>'string')
     OR (SELECT count(DISTINCT value) FROM jsonb_array_elements_text(destinations))<>jsonb_array_length(destinations) THEN
    RAISE EXCEPTION 'expected distinct targets in the area';
  END IF;
  FOR k IN SELECT value FROM jsonb_array_elements_text(destinations) LOOP
    IF k<>'@' THEN PERFORM cairn.battle_ally(c,k,false,false); END IF;
  END LOOP;
END $$;

CREATE FUNCTION cairn.area_volley(c cairn.campaigns, hero jsonb, actors jsonb, targets jsonb, mode text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  hits jsonb:='{}'; d jsonb; k text; v jsonb; m text; dest text;
  faces int[]; best int; attack_mode text; defense int; hit jsonb; dmg jsonb;
BEGIN
  FOR k,v IN SELECT * FROM jsonb_each(actors) ORDER BY key COLLATE "C" LOOP
    IF v->>'status' IS DISTINCT FROM 'ready' THEN CONTINUE; END IF;
    d:=coalesce(targets->k,'["@"]'::jsonb);
    IF jsonb_typeof(d)='string' THEN d:=jsonb_build_array(d); END IF;
    IF jsonb_array_length(d)>1 AND NOT (v @> '{"blast":true}' OR v @> '{"detachment":true}') THEN
      RAISE EXCEPTION 'counter has no blast'; END IF;
    m:=CASE WHEN mode='impaired' THEN mode WHEN v @> '{"detachment":true}' THEN 'enhanced' ELSE mode END;
    IF v @> '{"detachment":true}' AND m='enhanced' THEN v:=v||'{"die":12,"second_die":0}'; END IF;
    FOR dest IN SELECT value FROM jsonb_array_elements_text(d) LOOP
      -- A target declared before a friendly blast might already be down.
      IF dest<>'@' AND EXISTS(SELECT FROM cairn.allies a WHERE a.campaign_id=c.id AND a.generation=c.hero_generation
               AND a.key=dest AND a.unit->>'status'='dead') THEN CONTINUE; END IF;
      attack_mode:=CASE WHEN dest='@' AND (lower(btrim(v->>'weapon_type'))=hero->>'_honesty'
        OR (v?'melee' AND hero?'bow_guard')) THEN 'impaired' ELSE m END;
      faces:=cairn.weapon_dice(v,attack_mode);
      -- The ash bow can block only a melee hit, never a simultaneous missile.
      defense:=CASE WHEN dest='@' AND v?'melee' AND hero#>>'{gear,weapon}'='kit_weieschenbogen'
        AND (hero->>'armor')::int<3 THEN 1 ELSE 0 END;
      best:=greatest(faces[1],faces[2]);
      IF best-defense < (hits#>>ARRAY[dest,'highest'])::int-(hits#>>ARRAY[dest,'guard'])::int THEN
        best:=(hits#>>ARRAY[dest,'highest'])::int;
        defense:=(hits#>>ARRAY[dest,'guard'])::int;
      END IF;
      hits:=hits||jsonb_build_object(dest,jsonb_build_object('highest',best,'guard',defense,
        'dice',coalesce(hits#>ARRAY[dest,'dice'],'{}'::jsonb)||jsonb_build_object(k,faces),
        'modes',coalesce(hits#>ARRAY[dest,'modes'],'{}'::jsonb)||jsonb_build_object(k,attack_mode)));
    END LOOP;
  END LOOP;
  FOR dest,hit IN SELECT * FROM jsonb_each(hits) LOOP
    IF dest='@' THEN
      dmg:=cairn.combat_damage(hero||jsonb_build_object('armor',(hero->>'armor')::int+(hit->>'guard')::int),
        (hit->>'highest')::int,'hero');
      hero:=(dmg->'unit')||jsonb_build_object('armor',hero->'armor');
    ELSE
      dmg:=cairn.combat_damage(cairn.battle_ally(c,dest,false,false),(hit->>'highest')::int,'ally');
      UPDATE cairn.allies SET unit=dmg->'unit' WHERE campaign_id=c.id AND generation=c.hero_generation AND key=dest;
    END IF;
    hits:=jsonb_set(hits,ARRAY[dest],hit||(dmg-'unit')||jsonb_build_object('status',dmg#>>'{unit,status}'));
  END LOOP;
  RETURN jsonb_build_object('unit',hero,'counters',hits);
END $$;

CREATE FUNCTION cairn.has_blast(c cairn.campaigns, hero jsonb, g jsonb) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT coalesce(NOT (hero->'gear' ? 'offhand') AND (
    hero#>>'{gear,weapon}' IN ('kit_feuereier','kit_sprengkugel','kit_donnerbuchse','kit_beutel_feuersamen','kit_samenbomben')
    OR (hero#>>'{gear,weapon}'='kit_blutrebenpeitsche' AND hero @> '{"vine_ready":true}')
    OR (g->>'round'='1' AND EXISTS(
         SELECT FROM cairn.character_origins o WHERE o.campaign_id=c.id AND o.generation=c.hero_generation
           AND o.confirmed AND o.data->>'id'='7' AND o.data#>>'{stories,0,face}'='1'
           AND EXISTS(SELECT FROM jsonb_array_elements(o.data->'kit') kit WHERE kit->>'code'=hero#>>'{gear,weapon}'
              AND kit->>'code' LIKE '%bogen' AND NOT coalesce(o.data->'leave','[]'::jsonb) @> jsonb_build_array(kit->'index'))))),false)
$$;

-- An explicitly established area effect, e.g. a spell. The Warden names the
-- die and all creatures in range before resolution. No implied area or radius.
CREATE FUNCTION cairn.resolve_area(c cairn.campaigns, hero jsonb, enemy jsonb, area jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  hit jsonb; k text; hits jsonb:='{}'; side jsonb:='{}'; morale jsonb:='{}';
  g boolean:=coalesce(enemy ? 'members',false); v jsonb; amount int;
BEGIN
  IF jsonb_typeof(area) IS DISTINCT FROM 'object' OR area-ARRAY['die','foes','party']<>'{}' OR
     jsonb_typeof(area->'die') IS DISTINCT FROM 'number' OR area->>'die' NOT IN ('4','6','8','10','12') OR
     NOT (area ?| ARRAY['foes','party']) THEN RAISE EXCEPTION 'declare area die and targets'; END IF;
  IF area ? 'party' THEN PERFORM cairn.area_members(c,area->'party'); END IF;
  IF area ? 'foes' AND (enemy IS NULL OR jsonb_typeof(area->'foes')<>'array' OR area->'foes'='[]' OR
     EXISTS(SELECT FROM jsonb_array_elements(area->'foes') x WHERE jsonb_typeof(x)<>'string') OR
     (SELECT count(DISTINCT value) FROM jsonb_array_elements_text(area->'foes'))<>jsonb_array_length(area->'foes')) THEN
    RAISE EXCEPTION 'declare distinct enemies'; END IF;
  FOR k IN SELECT value FROM jsonb_array_elements_text(area->'foes') LOOP
    v:=CASE WHEN g THEN enemy#>ARRAY['members',k] WHEN k='@' THEN enemy END;
    IF v->>'status' IS DISTINCT FROM 'ready' THEN RAISE EXCEPTION 'inactive target'; END IF;
    amount:=cairn.die((area->>'die')::int);
    hit:=cairn.combat_damage(v,amount,CASE WHEN g THEN 'ally' ELSE 'foe' END);
    IF g THEN enemy:=jsonb_set(enemy,ARRAY['members',k],hit->'unit'); ELSE enemy:=hit->'unit'; END IF;
    hits:=hits||jsonb_build_object(k,hit-'unit'||jsonb_build_object('status',hit#>>'{unit,status}'));
  END LOOP;
  IF g AND area ? 'foes' THEN
    morale:=cairn.group_morale(enemy);
    enemy:=morale->'group';
    IF NOT EXISTS(SELECT FROM jsonb_each(enemy->'members') x WHERE x.value->>'status'='ready') THEN
      enemy:=enemy||'{"status":"defeated"}'; END IF;
  END IF;
  IF area ? 'party' THEN
    side:=cairn.area_volley(c,hero,jsonb_build_object('area',jsonb_build_object('die',area->'die','blast',true,'status','ready')),
      jsonb_build_object('area',area->'party'),'normal');
    hero:=side->'unit';
  END IF;
  RETURN jsonb_build_object('unit',hero,'foe',enemy,'hits',hits,'party',side->'counters','morale',morale-'group');
END $$;

CREATE FUNCTION cairn.oath_weapon(choice text, code text, tag text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
 SELECT coalesce(lower(btrim(tag))=choice OR code=choice OR CASE
   WHEN choice IN ('klinge','klingen','klingenwaffen','blade','blades','scharfe waffen') THEN
     code~'(sword|dagger|schwert|messer|dolch|rapier|degen|axt|axe|sickle|halberd)'
   WHEN choice IN ('stumpf','stumpfe waffen','stumpfen waffen','blunt','schlagwaffen') THEN
     code~'(hammer|staff|cudgel|mace|flail|stab|kolben|brecheisen)'
   WHEN choice IN ('bogen','bögen','bows','bow') THEN code~'(bow|bogen)$'
   ELSE false END,false)
$$;

-- Table-side notes adapted from the supplied Cairn 2e Player's Guide.
-- The setting is optional. These views do not advance play or reveal the
-- hero's private omen. Read alongside warden_guide and the current turn.
CREATE VIEW cairn.vald_guide(item,topic,pages,instruction) AS VALUES
  (1,'Vald','86','Vald umfasst das besiedelte Land und seine Wälder. Auf dem Land nennt man die fernen Machtzentren oft abschätzig die Städte. Beginne mit einem örtlichen Anliegen. Wovon lebt das Dorf und wer hat etwas zu verlieren?'),
  (2,'Dörfer und Wege','86','Siedlungen liegen meist nahe an Wasser und Holz, oft nur einen Tagesmarsch auseinander. Bauern und Jäger versorgen sie. Brauer, Fischer, Holzfäller oder Bergleute prägen das Dorf. Feldhüter und Tierbändiger wachen über seine Schätze. Zwischen Orten verlaufen Pfade. Ausgebaute Straßen führen vor allem zu den Städten.'),
  (3,'Reisende','86','Händler und Kesselflicker tragen Nachrichten von Dorf zu Dorf. Karawanen brauchen Geleit, Reisende im Flussland einen Fährmann. Gelehrte aus den Städten suchen Grabhügel und Tore. Wer kennt den Weg, wer kann Inschriften deuten und wem käme ein Fund ungelegen?'),
  (4,'Der Wald','87','Alle Wälder zusammen bilden den Wald, der Vald umschließt und teilt. Seine Bewohner folgen eigenen Gesetzen. Zeige Spuren dieser Gesetze, bevor die Gruppe sie verletzen kann. Geister, Trolle, Hexen, sprechende Tiere und Pflanzen misstrauen Fremden. Wer den Wald achtet, kann mit manchen verhandeln. Selbst seine gefährlichsten Bewohner achten die Feen, das Bleiche Volk oder die Nachbarn.'),
  (5,'Herzbaum','87','Jeder Wald hat einen eigenen Herzbaum. In seiner Nähe ist der Wald am mächtigsten und gefährlichsten. Jeder Herzbaum wächst aus einem einzigen Herzsamen. Nur ein sterbender oder toter Herzbaum gibt ihn her.'),
  (6,'Wurzeln und Tore','87','Die Wurzeln sind gewaltige Höhlen tief unter der Erde. Kein Sonnenlicht dringt hinein. Manche Bewohner sehen bei schwächstem Licht, andere kommen ohne Augen aus. Verborgene oder bewachte Tore führen hinab zu vergessenen Relikten, Reichtümern und Wissen. Wer ein Tor öffnet, schafft auch einen Weg nach draußen. Zeige, wen das gefährdet. Was die Schätze bewacht, wissen nur wenige Heimkehrer.'),
  (7,'Spielleiter','4','Leite unparteiisch. Spiele die Bewohner mit eigenen Zielen und beschreibe die Lage verlässlich. Zeige Warnzeichen und mögliche Folgen, solange noch Zeit zum Handeln bleibt. Kläre zuerst den Plan. Bei sicherem Gelingen beschreibe die Wirkung direkt. Erkläre bei Gefahr die Folgen und frage den Spieler nach seiner Entscheidung. Lass erst dann eine passende Probe würfeln.'),
  (8,'Spieler','4–5','Seite 5 richtet sich an die Spieler. Lass sie Ziele und Grenzen vereinbaren, Fragen stellen, auskundschaften, Ausrüstung und Kontakte einsetzen, verhandeln oder fliehen. Entscheide nie für sie. Ausrüstung und Erfahrung prägen das Können. Ansehen wächst aus tatsächlich Erlebtem.'),
  (9,'Türen und Marschordnung','70–73','Zeige Lichtspalten, Luftzug, Gerüche und Geräusche, soweit sie offen wahrnehmbar sind. Vor dem Öffnen klären, wer führt, wer Licht trägt und wo die anderen stehen. Schloss, klemmendes Holz und eine Barrikade verlangen verschiedene Pläne. Lauschen, Aufstemmen oder Verkeilen mit Spießen oder Kleber kosten eine Handlung. Wer ist durch die Öffnung wirklich gefährdet? Halte Reihenfolge und Zustand der Tür in der Szene fest.'),
  (10,'Zeit','64–65, 70–74, 80','Eine Kampfrunde dauert ungefähr zehn Sekunden. Erst Ansagen einholen, dann die Handlungen jeder Seite gemeinsam auswerten. Im Verlies je Zug Bewegung bis 40 Fuß und eine Handlung oder Eile bis 120 Fuß. Laufende Handlungen gleichzeitig fortsetzen. Ein Zug hat keine feste Stundenzahl. In der Wildnis drei Wachen zu acht Stunden, pro Figur eine Handlung je Wache. Zwischenzeit nur in Sicherheit außerhalb der Genesung.'),
  (11,'Fristen','62, 65, 67, 72','Behalte die Spielzeit im Blick. Vor einer längeren Handlung laufende Wirkungen und Fristen nennen. Kritisch Verletzte brauchen innerhalb einer Spielstunde Hilfe. Bei Zeit und Sicherheit kann sich Magie verstärken. Echte Wartezeit im Chat verändert die Welt nicht. Verbrauch, Heilung und Zeit nur einmal buchen.');

-- Only the current confirmed origin. Item counts are live, not a second
-- entitlement to the starting kit. Include both ordinary and magical gear.
CREATE VIEW cairn.origin_guide AS
SELECT c.id AS campaign_id, c.hero_generation AS generation, c.version,
  c.character_name AS hero, b.de AS background, b.page AS first_page,
  t.story, t.face, t.effect, gear.held, options.power_keys
FROM cairn.campaigns c
JOIN cairn.character_origins o ON o.campaign_id=c.id AND o.generation=c.hero_generation AND o.confirmed
JOIN cairn.backgrounds b ON b.id=(o.data->>'id')::int
CROSS JOIN LATERAL (
  SELECT 0 AS story, NULL::int AS face, b.intro AS effect, b.kit AS kit
  UNION ALL
  SELECT r.table_no, r.face, r.result->>'text', coalesce(r.result->'kit','[]'::jsonb)
  FROM cairn.background_rolls r WHERE r.background=b.id
    AND r.face=(o.data->'stories'->(r.table_no-1)->>'face')::int
) t
CROSS JOIN LATERAL (
  SELECT coalesce(jsonb_object_agg(k.code,
    CASE WHEN left(k.code,1)='@' THEN (SELECT count(*) FROM cairn.magic_items m
      WHERE m.campaign_id=c.id AND m.generation=c.hero_generation
        AND m.code=substr(k.code,2) AND m.status='held')
      ELSE coalesce(i.quantity,0) END),'{}'::jsonb) AS held
  FROM jsonb_array_elements_text(t.kit) k(code)
  LEFT JOIN cairn.inventory i ON i.campaign_id=c.id AND i.item_code=k.code
) gear
CROSS JOIN LATERAL (
  SELECT coalesce(jsonb_agg(p.key ORDER BY p.key),'[]'::jsonb) AS power_keys
  FROM cairn.power_choices(c.id) p
  WHERE t.kit ? p.item
    OR (t.story=1 AND p.key IN ('ghost_sense','true_name'))
    OR (t.story=2 AND p.key IN ('animal_trait','charity'))
) options;

CREATE OR REPLACE FUNCTION cairn.bound_slots(f cairn.fighters) RETURNS int
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT coalesce((f.unit->>'extra_load')::int,0) + cairn.cart_slots(f.campaign_id) + coalesce(sum(i.quantity*s.slots),0)::int
    FROM cairn.inventory i JOIN cairn.slot_catalog s ON s.code=i.item_code
    JOIN cairn.character_origins o ON o.campaign_id=i.campaign_id AND o.generation=f.generation
    WHERE i.campaign_id=f.campaign_id AND o.confirmed
      AND i.item_code IN ('kit_verfluchter_saphir','kit_schelmgeist')
      AND EXISTS(SELECT FROM jsonb_array_elements(o.data->'kit') k
                 WHERE k ? 'bound' AND k->>'code'=i.item_code)
$$;

CREATE OR REPLACE FUNCTION cairn.origin_action(
  p_campaign uuid,p_expected int,p_command uuid,p_kind text,p_text text,p_data jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; a cairn.save_attributes; prior cairn.events; m cairn.magic_items;
  req jsonb; res jsonb; d jsonb; complete boolean; bg int; pick boolean; i int;
  hp int; u jsonb; price int; codes jsonb; omitted jsonb; piece jsonb; qty int; detail jsonb;
BEGIN
  IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS NULL
     OR p_text IS NULL OR NOT cairn.has_content(p_text) OR length(p_text)>4000
     OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'invalid creation command'; END IF;
  req := jsonb_build_object('api','origin_action','expected',p_expected,'kind',p_kind,'text',p_text,'data',p_data);
  SELECT * INTO c FROM cairn.campaigns WHERE id=p_campaign FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
  SELECT * INTO prior FROM cairn.events WHERE campaign_id=c.id AND command_id=p_command;
  IF FOUND THEN
    IF prior.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'command ID reused with different payload'; END IF;
    RETURN prior.result;
  END IF;
  IF c.version<>p_expected THEN RAISE EXCEPTION 'version conflict: current %',c.version USING ERRCODE='40001'; END IF;
  IF c.lifecycle_status<>'open' OR c.health=0 OR EXISTS(SELECT 1 FROM cairn.fighters
       WHERE campaign_id=c.id AND generation=c.hero_generation) THEN
    RAISE EXCEPTION 'creation unavailable';
  END IF;
  SELECT data,confirmed INTO d,complete FROM cairn.character_origins
    WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF complete OR (p_kind='origin') IS DISTINCT FROM (d IS NULL) THEN
    RAISE EXCEPTION 'expected a single origin followed by its decisions';
  END IF;
  CASE p_kind
    WHEN 'origin' THEN
      IF NOT p_data ? 'background' OR p_data-ARRAY['background','youngest']<>'{}'::jsonb
         OR (p_data ? 'youngest' AND jsonb_typeof(p_data->'youngest')<>'boolean') THEN
        RAISE EXCEPTION 'expected background and optional youngest';
      END IF;
      pick := p_data->>'background'='random';
      IF pick THEN bg := cairn.die(20);
      ELSIF jsonb_typeof(p_data->'background')='number' AND p_data->>'background' ~ '^([1-9]|1[0-9]|20)$' THEN
        bg := (p_data->>'background')::int;
      ELSE RAISE EXCEPTION 'expected background number 1..20 or random'; END IF;
      IF NOT EXISTS(SELECT 1 FROM cairn.save_attributes WHERE campaign_id=c.id AND generation=c.hero_generation)
        OR EXISTS(SELECT 1 FROM cairn.inventory WHERE campaign_id=c.id)
        OR EXISTS(SELECT 1 FROM cairn.events WHERE campaign_id=c.id AND version>c.hero_started_version
              AND coalesce(request->>'kind','') NOT IN ('roll','swap','scene')) THEN
        RAISE EXCEPTION 'only a freshly rolled character can receive a background';
      END IF;
      d := cairn.roll_origin(bg,coalesce((p_data->>'youngest')::boolean,true),pick);
      SELECT result->'dice' INTO STRICT detail FROM cairn.events WHERE campaign_id=c.id
         AND version>c.hero_started_version AND request->>'kind'='roll';
      d := jsonb_set(d,'{dice,attributes}',detail);
      INSERT INTO cairn.character_origins(campaign_id,generation,data) VALUES(c.id,c.hero_generation,d);
      detail := jsonb_build_object('background',bg,'rolled',pick);
    WHEN 'choose' THEN
      i := jsonb_array_length(d->'answers')+1;
      IF p_data-ARRAY['index','answer']<>'{}'::jsonb OR i>jsonb_array_length(d->'questions')
         OR p_data->'index' IS DISTINCT FROM to_jsonb(i)
         OR jsonb_typeof(p_data->'answer') IS DISTINCT FROM 'string'
         OR length(p_data->>'answer')>300 OR NOT cairn.has_content(p_data->>'answer') THEN
        RAISE EXCEPTION 'answer the next question with its one-based index and a short answer';
      END IF;
      d := jsonb_set(d,'{answers}',(d->'answers')||jsonb_build_array(p_data->'answer'));
      detail := p_data;
    WHEN 'market' THEN
      IF d->>'market' IS NULL OR p_data-'items'<>'{}'::jsonb
         OR jsonb_typeof(p_data->'items') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'no valid grant'; END IF;
      qty := jsonb_array_length(p_data->'items');
      IF qty NOT BETWEEN 1 AND 20 OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_data->'items') k
        WHERE jsonb_typeof(k)<>'string' OR NOT EXISTS(
          SELECT 1 FROM cairn.creation_market r WHERE r.code=k#>>'{}')) THEN
        RAISE EXCEPTION 'choose items from creation_market';
      END IF;
      SELECT sum(r.gp) INTO price FROM jsonb_array_elements_text(p_data->'items') k
        JOIN cairn.creation_market r ON r.code=k.value;
      IF (d->>'market'='one20' AND (qty<>1 OR price>20)) OR (d->>'market'='exact20' AND price<>20) THEN
        RAISE EXCEPTION 'wrong number or total value of gifts';
      END IF;
      SELECT jsonb_agg(k->'code' ORDER BY (k->>'index')::int) INTO codes FROM jsonb_array_elements(d->'kit') k;
      IF EXISTS(SELECT 1 FROM jsonb_array_elements_text(codes||(p_data->'items')) k
                GROUP BY k.value HAVING count(*)>10) THEN RAISE EXCEPTION 'up to ten copies per item'; END IF;
      detail := p_data||jsonb_build_object('value',price,'grant',d->'market');
      d := cairn.prepare_kit((d-'market')||jsonb_build_object('gift',detail),codes||(p_data->'items'));
    WHEN 'finish' THEN
      IF jsonb_array_length(d->'answers')<>jsonb_array_length(d->'questions') OR d->>'market' IS NOT NULL THEN
        RAISE EXCEPTION 'answer all questions and select any granted gear first';
      END IF;
      IF p_data-ARRAY['hero','leave']<>'{}'::jsonb OR
         (p_data ? 'hero' AND jsonb_typeof(p_data->'hero')<>'string') THEN RAISE EXCEPTION 'invalid final fields'; END IF;
      c.character_name := btrim(coalesce(p_data->>'hero',c.character_name));
      IF c.character_name='Unbenannt' OR NOT cairn.has_content(c.character_name) OR length(c.character_name)>100 THEN
        RAISE EXCEPTION 'confirm a character name';
      END IF;
      omitted := coalesce(p_data->'leave','[]'::jsonb);
      IF jsonb_typeof(omitted)<>'array' THEN RAISE EXCEPTION 'expected a list of positions'; END IF;
      IF jsonb_array_length(omitted)<>(SELECT count(*) FROM jsonb_array_elements(d->'kit') k
                                       WHERE omitted @> jsonb_build_array(k->'index')) THEN
        RAISE EXCEPTION 'use distinct one-based kit positions';
      END IF;
      IF EXISTS(SELECT 1 FROM jsonb_array_elements(d->'kit') k
          WHERE k ? 'bound' AND omitted @> jsonb_build_array(k->'index')) THEN
        RAISE EXCEPTION 'a bound item stays with this hero';
      END IF;
      SELECT (d->>'slots')::int-coalesce(sum((k->>'slots')::int),0) INTO qty
        FROM jsonb_array_elements(d->'kit') k WHERE omitted @> jsonb_build_array(k->'index');
      IF qty>10 THEN RAISE EXCEPTION 'choose what to leave behind to fit ten slots'; END IF;
      UPDATE cairn.save_attributes SET can_swap=false
        WHERE campaign_id=c.id AND generation=c.hero_generation RETURNING * INTO STRICT a;
      hp := (d->>'hp')::int;
      u := jsonb_build_object('background',d->'id','str',a.str,'dex',a.dex,'wil',a.wil,
             'hp',CASE WHEN qty=10 THEN 0 ELSE hp END,'max_str',a.str,'max_dex',a.dex,
             'max_wil',a.wil,'max_hp',hp,'status','ready','scars','[]'::jsonb)||cairn.loadout(c.id,'{}');
      IF d->'bonds' @> '[{"face":15}]' THEN
        u:=u||jsonb_build_object('stone_since',c.elapsed_hours);
      END IF;
      INSERT INTO cairn.fighters(campaign_id,generation,unit) VALUES(c.id,c.hero_generation,u);
      FOR piece IN SELECT k FROM jsonb_array_elements(d->'kit') k
          WHERE NOT omitted @> jsonb_build_array(k->'index') LOOP
        IF left(piece->>'code',1)='@' THEN
          m := cairn.magic_definition(jsonb_build_object('key','start_'||(piece->>'index'),
                  'code',substr(piece->>'code',2)));
          m.campaign_id := c.id;
          m.generation := c.hero_generation;
          INSERT INTO cairn.magic_items SELECT m.*;
        ELSE
          INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES(c.id,piece->>'code',1)
            ON CONFLICT(campaign_id,item_code) DO UPDATE SET quantity=cairn.inventory.quantity+1;
        END IF;
      END LOOP;
      c.supplies := (d->>'supplies')::int;
      c.coins := (d->>'coins')::int;
      detail := jsonb_build_object('hero',c.character_name,'leave',omitted,'carried_slots',qty);
      d := d||detail;
    ELSE RAISE EXCEPTION 'unknown creation command';
  END CASE;
  IF p_kind<>'origin' THEN
    UPDATE cairn.character_origins SET data=d,confirmed=p_kind='finish'
      WHERE campaign_id=c.id AND generation=c.hero_generation;
  END IF;
  UPDATE cairn.campaigns SET version=version+1,character_name=c.character_name,
        coins=c.coins,supplies=c.supplies WHERE id=c.id RETURNING * INTO c;
  res := jsonb_build_object('kind',p_kind,'text',p_text,'outcome',
         CASE WHEN p_kind='finish' THEN 'created' ELSE 'draft' END,'detail',detail,'state',to_jsonb(c));
  INSERT INTO cairn.events(campaign_id,version,command_id,request,result)
    VALUES(c.id,c.version,p_command,req,res);
  RETURN res;
END $$;

CREATE OR REPLACE FUNCTION cairn.loadout(p_campaign uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
DECLARE
  piece record;
  main_die integer := 4;
  second_die integer := 0;
  protection integer := 0;
  hands_used integer := 0;
BEGIN
  IF jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'expected a gear object';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM cairn.campaigns WHERE id=p_campaign) THEN
    RAISE EXCEPTION 'campaign not found';
  END IF;
  IF p_data ? 'offhand' AND NOT p_data ? 'weapon' THEN
    RAISE EXCEPTION 'second weapon requires a primary weapon';
  END IF;
  FOR piece IN
    SELECT j.key AS position_key, g.slot, g.die, g.armor, g.hands,
           coalesce(i.quantity,0) AS owned, count(*) OVER (PARTITION BY j.value) AS needed
    FROM jsonb_each_text(p_data) j
    LEFT JOIN cairn.gear_catalog g ON g.item_code=j.value
    LEFT JOIN cairn.inventory i ON i.campaign_id=p_campaign AND i.item_code=j.value
  LOOP
    IF piece.slot IS DISTINCT FROM
       (CASE WHEN piece.position_key='offhand' THEN 'weapon' ELSE piece.position_key END) THEN
      RAISE EXCEPTION 'invalid item or gear slot: %', piece.position_key;
    END IF;
    IF piece.owned < piece.needed THEN RAISE EXCEPTION 'insufficient gear quantity'; END IF;
    hands_used := hands_used + piece.hands;
    protection := protection + piece.armor;
    IF piece.position_key='weapon' THEN main_die := piece.die;
    ELSIF piece.position_key='offhand' THEN second_die := piece.die;
    END IF;
  END LOOP;
  IF hands_used+cairn.cart_slots(p_campaign) > 2 THEN RAISE EXCEPTION 'not enough free hands'; END IF;
  IF NOT EXISTS(SELECT FROM jsonb_each_text(p_data) x
       WHERE x.value IN ('helmet','brigandine','chainmail','plate','kit_abgetragenes_buhnenkettenhemd',
         'kit_eisenarmschienen','kit_kerzenhelm_mit_schwachem_licht','kit_zinnhelm'))
     AND EXISTS(SELECT FROM cairn.character_origins o JOIN cairn.campaigns c
       ON c.id=o.campaign_id AND c.hero_generation=o.generation
       WHERE c.id=p_campaign AND o.data->>'id'='2' AND o.data#>>'{stories,0,face}'='5') THEN
    protection := protection+1;
  END IF;
  RETURN jsonb_build_object('armor',least(3,protection),'die',main_die,
                            'second_die',second_die,'gear',p_data);
END $$;

CREATE OR REPLACE FUNCTION cairn.add_fatigue(f cairn.fighters, occupied int, v int)
RETURNS cairn.fighters LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE cap int := CASE WHEN f.backpack THEN 10 ELSE 4 END;
BEGIN
  IF f.pending_at IS NOT NULL THEN RAISE EXCEPTION 'choose an item to release first'; END IF;
  f:=cairn.spirit_cost(f,v);
  IF (f.unit->>'spirit_at')::int=v THEN RETURN f; END IF;
  IF occupied < cap THEN
    f.pack_fatigue := f.pack_fatigue+1;
  ELSIF f.pack_fatigue+cairn.bound_slots(f) < cap THEN
    f.pending_at := v;
  END IF;
  -- When only Fatigue and bound items remain, nothing can be discarded.
  RETURN f;
END $$;

CREATE OR REPLACE FUNCTION cairn.spell_cost(f cairn.fighters, occupied int, cost int, v int)
RETURNS cairn.fighters LANGUAGE plpgsql STABLE STRICT SET search_path=pg_catalog AS $$
DECLARE
  free int := (CASE WHEN f.backpack THEN 10 ELSE 4 END)-occupied;
  paid int := least(cost,free);
  owed int := least(cost-paid,greatest(0,occupied-f.pack_fatigue-cairn.bound_slots(f)));
BEGIN
  IF cost NOT BETWEEN 0 AND 3 OR free<0 OR occupied<f.pack_fatigue THEN RAISE EXCEPTION 'invalid load'; END IF;
  IF cost>0 AND (f.unit->>'spirit_at')::int IS DISTINCT FROM v THEN
    f:=cairn.spirit_cost(f,v);
    IF (f.unit->>'spirit_at')::int=v THEN
      cost:=cost-1;
      paid:=least(cost,free);
      owed:=least(cost-paid,greatest(0,occupied-f.pack_fatigue-cairn.bound_slots(f)));
    END IF;
  END IF;
  f.pack_fatigue := f.pack_fatigue+paid;
  f.pending_at := CASE WHEN owed>0 THEN v END;
  f.second_pending := owed>1;
  f.third_pending := owed>2;
  IF occupied+paid=10 THEN f.unit := jsonb_set(f.unit,'{hp}','0'::jsonb); END IF;
  RETURN f;
END $$;

CREATE OR REPLACE FUNCTION cairn.pack_action(
  p_campaign uuid,p_expected int,p_command uuid,p_kind text,p_text text,p_data jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns;
  f cairn.fighters;
  prior cairn.events;
  req jsonb;
  detail jsonb := '{}'::jsonb;
  res jsonb;
  outcome text;
  used int;
  need text;
  item text;
  qty int;
  gear jsonb;
  worn_count int;
  scar_deprived boolean;
  assisted boolean := false;
  eats boolean;
  meals int := 0;
  bill int := 0; guests int; stall_count int; room text;
  recovery jsonb;
  healed jsonb := '[]'::jsonb;
  scar_index int;
BEGIN
  IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS NULL
     OR p_text IS NULL OR NOT cairn.has_content(p_text) OR length(p_text)>4000
     OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'invalid pack command'; END IF;
  req := jsonb_build_object('api','pack_action','expected',p_expected,'kind',p_kind,'text',p_text,'data',p_data);
  SELECT * INTO c FROM cairn.campaigns WHERE id=p_campaign FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
  SELECT * INTO prior FROM cairn.events WHERE campaign_id=c.id AND command_id=p_command;
  IF FOUND THEN
    IF prior.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'command ID reused with different payload'; END IF;
    RETURN prior.result;
  END IF;
  IF c.version<>p_expected THEN RAISE EXCEPTION 'version conflict: current %',c.version USING ERRCODE='40001'; END IF;
  SELECT * INTO f FROM cairn.fighters WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF NOT FOUND OR c.lifecycle_status<>'open' OR f.unit->>'status'<>'ready'
     OR (c.health=0 AND p_kind<>'release')
     OR (p_kind<>'release' AND (f.foe IS NOT NULL OR EXISTS(
         SELECT 1 FROM cairn.encounters WHERE campaign_id=c.id AND status='active'))) THEN
    RAISE EXCEPTION 'need a ready hero outside combat';
  END IF;
  IF f.pending_at IS NOT NULL AND p_kind<>'release' THEN RAISE EXCEPTION 'choose an item with release'; END IF;
  SELECT item_slots+coin_slots+fatigue INTO STRICT used FROM cairn.carry_state WHERE id=c.id;
  SELECT EXISTS(SELECT 1 FROM jsonb_array_elements(f.unit->'scars') s
    WHERE s->>'number' IN ('3','11') AND s->>'pending'='true') INTO scar_deprived;

  CASE p_kind
    WHEN 'backpack' THEN
      IF p_data-'worn'<>'{}'::jsonb OR jsonb_typeof(p_data->'worn') IS DISTINCT FROM 'boolean'
         OR f.backpack=(p_data->>'worn')::boolean THEN RAISE EXCEPTION 'expected changed backpack status'; END IF;
      f.backpack := (p_data->>'worn')::boolean;
      IF NOT f.backpack AND used>4 THEN RAISE EXCEPTION 'reduce load to four first'; END IF;
      outcome := CASE WHEN f.backpack THEN 'backpack_on' ELSE 'backpack_off' END;
    WHEN 'exhaust','skip_camp' THEN
      IF p_data<>'{}'::jsonb THEN RAISE EXCEPTION 'unexpected fields'; END IF;
      IF p_kind='skip_camp' THEN
        IF f.last_skip IS NOT NULL AND c.elapsed_hours-f.last_skip<24 THEN
          RAISE EXCEPTION 'missed camp already recorded in the past day';
        END IF;
        PERFORM cairn.party_missed(c);
        f.last_skip := c.elapsed_hours;
        IF NOT 'sleep'=ANY(f.needs) THEN f.needs := array_append(f.needs,'sleep'); END IF;
      END IF;
      f := cairn.add_fatigue(f,used,c.version+1);
      outcome := CASE WHEN (f.unit->>'spirit_at')::int=c.version+1 THEN 'spirit_absorbed'
                 WHEN f.pending_at IS NOT NULL THEN 'choose_drop'
                 WHEN f.pack_fatigue+cairn.bound_slots(f)=used AND used=(CASE WHEN f.backpack THEN 10 ELSE 4 END)
                   THEN 'fatigue_at_limit' ELSE 'fatigue_added' END;
    WHEN 'release' THEN
      IF f.pending_at IS NULL OR NOT (
           (p_data-'item'='{}'::jsonb AND jsonb_typeof(p_data->'item') IS NOT DISTINCT FROM 'string') OR
           (p_data-'magic'='{}'::jsonb AND jsonb_typeof(p_data->'magic') IS NOT DISTINCT FROM 'string')) THEN
        RAISE EXCEPTION 'release requires pending fatigue and one chosen item';
      END IF;
      item := p_data->>'item';
      IF p_data ? 'magic' THEN
        UPDATE cairn.magic_items SET status='dropped',
          dropped_at=cairn.drop_site(c.id)
          WHERE campaign_id=c.id AND generation=c.hero_generation AND key=p_data->>'magic'
            AND status='held' AND slots>0;
        IF NOT FOUND THEN RAISE EXCEPTION 'choose an owned magic item that frees space'; END IF;
        detail := jsonb_build_object('magic_dropped',p_data->>'magic','site',cairn.drop_site(c.id));
      ELSIF item='rations' AND c.supplies>0 AND f.unit ? 'background' THEN
        -- Release the smallest bundle that frees one whole slot.
        qty := 1+(c.supplies-1)%3;
        c.supplies := c.supplies-qty;
        detail := jsonb_build_object('rations_dropped',qty);
      ELSIF item='coins' AND c.coins>=100 THEN
        detail := jsonb_build_object('coins_dropped',c.coins-99);
        c.coins := 99;
      ELSE
        SELECT i.quantity INTO qty FROM cairn.inventory i JOIN cairn.slot_catalog d ON i.item_code=d.code
          WHERE i.campaign_id=c.id AND i.item_code=item AND d.slots>0;
        IF NOT FOUND THEN RAISE EXCEPTION 'choose an owned item that frees space'; END IF;
        gear := f.unit->'gear';
        SELECT count(*) INTO worn_count FROM jsonb_each_text(gear) WHERE value=item;
        IF qty=worn_count THEN
          IF gear->>'offhand'=item THEN gear := gear-'offhand';
          ELSIF gear->>'weapon'=item AND gear ? 'offhand' THEN
            gear := (gear-'offhand') || jsonb_build_object('weapon',gear->'offhand');
          ELSE
            gear := gear-(SELECT key FROM jsonb_each_text(gear) WHERE value=item);
          END IF;
        END IF;
        IF qty=1 THEN DELETE FROM cairn.inventory WHERE campaign_id=c.id AND item_code=item;
        ELSE UPDATE cairn.inventory SET quantity=qty-1 WHERE campaign_id=c.id AND item_code=item; END IF;
        f.unit := f.unit || cairn.loadout(c.id,gear);
        detail := jsonb_build_object('dropped',item);
      END IF;
      -- Project both local balances before charging any remaining Fatigue.
      SELECT item_slots-ration_slots+cairn.ration_cost(tracks_rations,c.supplies)
             +(c.coins>=100)::int+fatigue INTO STRICT used FROM cairn.carry_state WHERE id=c.id;
      IF f.unit->>'release_bound'='true' THEN
        f.unit:=f.unit-'release_bound';
        f.pending_at:=NULL;
        outcome:='bound_space';
      ELSE
        f := cairn.spell_cost(f,used,CASE WHEN f.third_pending THEN 3 WHEN f.second_pending THEN 2 ELSE 1 END,c.version+1);
        outcome := CASE WHEN f.pending_at IS NOT NULL THEN 'choose_drop' ELSE 'fatigue_added' END;
      END IF;
    WHEN 'deprive','relieve' THEN
      need := p_data->>'need';
      IF p_data-'need'<>'{}'::jsonb OR need IS NULL OR need NOT IN ('food','water','other') THEN
        RAISE EXCEPTION 'expected food, water or other';
      END IF;
      IF p_kind='deprive' THEN
        IF need=ANY(f.needs) THEN RAISE EXCEPTION 'already deprived'; END IF;
        f.needs := array_append(f.needs,need);
        outcome := 'deprived';
      ELSE
        IF NOT need=ANY(f.needs) THEN RAISE EXCEPTION 'no such deprivation'; END IF;
        IF need='food' THEN
          IF c.supplies=0 THEN RAISE EXCEPTION 'need a ration'; END IF;
          c.supplies := c.supplies-1;
        END IF;
        f.needs := array_remove(f.needs,need);
        outcome := 'need_met';
      END IF;
    WHEN 'camp' THEN
      -- Rescuers can supply food and shelter for a helpless hero.
      SELECT count(*) FILTER(WHERE person LIKE 'board:%'),count(*) FILTER(WHERE person LIKE 'stable:%')
        INTO guests,stall_count FROM jsonb_array_elements_text(p_data->'feed') person;
      IF p_data ? 'room' THEN
        room:=p_data->>'room';
        IF room IS NULL OR room NOT IN ('room','private') OR p_data ? 'assisted' THEN
          RAISE EXCEPTION 'choose room or private at a safe stop'; END IF;
        bill:=CASE room WHEN 'room' THEN 10 ELSE 35 END;
        p_data:=p_data-'room';
      END IF;
      IF guests>(CASE WHEN room='private' THEN 3 ELSE 0 END) THEN
        RAISE EXCEPTION 'private room includes at most three hirelings'; END IF;
      bill:=bill+5*stall_count;
      IF bill>c.coins THEN RAISE EXCEPTION 'insufficient funds for room and board'; END IF;
      c.coins:=c.coins-bill;
      eats := cairn.needs_meal(c.id) AND room IS NULL;
      meals := cairn.party_camp(c,p_data->'feed',true);
      c.supplies := c.supplies-meals;
      assisted := p_data-'feed'='{"safe_rest":true,"assisted":true}'::jsonb
                  AND (f.unit->>'dex'='0' OR f.unit->>'wil'='0');
      IF NOT assisted THEN
        IF f.unit->>'dex'='0' OR f.unit->>'wil'='0' THEN RAISE EXCEPTION 'need assisted camp'; END IF;
        IF p_data-'feed'<>'{"safe_rest":true}'::jsonb OR (eats AND c.supplies<1) THEN
          RAISE EXCEPTION 'need a safe uninterrupted rest and one ration';
        END IF;
        IF eats THEN c.supplies := c.supplies-1; END IF;
      END IF;
      c.elapsed_hours := c.elapsed_hours+8;
      c.fatigue := 0;
      c.effort_remainder := 0;
      f.needs := array_remove(array_remove(f.needs,'sleep'),'food');
      -- A safe watch also satisfies the few hours of rest for scar 3.
      -- Apply each pending roll exactly once, including when another
      -- deprivation still prevents Fatigue recovery.
      FOR scar_index IN
        SELECT ord::int FROM jsonb_array_elements(f.unit->'scars') WITH ORDINALITY AS x(s,ord)
        WHERE s->>'number'='3' AND s->>'pending'='true' ORDER BY ord
      LOOP
        recovery := cairn.heal_scar(f.unit,scar_index);
        f.unit := recovery->'unit';
        healed := healed || jsonb_build_array(recovery-'unit');
        scar_deprived := (f.unit->>'deprived')::boolean;
      END LOOP;
      IF cardinality(f.needs)=0 AND NOT scar_deprived THEN
        f.pack_fatigue := 0;
        outcome := 'rested';
      ELSE outcome := 'still_deprived'; END IF;
      detail := jsonb_build_object('time_advanced',8,'supplies_used',meals+CASE WHEN assisted OR NOT eats THEN 0 ELSE 1 END,
         'from_hour',c.elapsed_hours%24,'to_hour',(c.elapsed_hours::bigint+8)%24,
         'crossed_midnight',c.elapsed_hours%24>=16,'healed',healed);
      IF p_data ? 'feed' THEN
        detail := detail||jsonb_build_object('fed',p_data->'feed','party_meals',meals);
      END IF;
      IF bill>0 THEN detail:=detail||jsonb_build_object('paid',bill,'room',room,'stalls',stall_count); END IF;
      IF assisted AND eats THEN detail := detail||'{"provided_rations":1}'::jsonb; END IF;
    ELSE RAISE EXCEPTION 'unknown pack action';
  END CASE;
  f.unit := f.unit || jsonb_build_object('deprived',scar_deprived OR cardinality(f.needs)>0);
  UPDATE cairn.fighters SET unit=f.unit,backpack=f.backpack,pack_fatigue=f.pack_fatigue,
         needs=f.needs,pending_at=f.pending_at,second_pending=f.second_pending,third_pending=f.third_pending,last_skip=f.last_skip
    WHERE campaign_id=c.id AND generation=c.hero_generation;
  UPDATE cairn.campaigns SET version=version+1,coins=c.coins,supplies=c.supplies,
         elapsed_hours=c.elapsed_hours,fatigue=c.fatigue,effort_remainder=c.effort_remainder
    WHERE id=c.id RETURNING * INTO c;
  res := jsonb_build_object('kind',p_kind,'text',p_text,'outcome',outcome,'detail',detail,'state',to_jsonb(c));
  INSERT INTO cairn.events(campaign_id,version,command_id,request,result)
    VALUES(c.id,c.version,p_command,req,res);
  RETURN res;
END $$;

CREATE OR REPLACE FUNCTION cairn.sync_pack() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  f cairn.fighters;
  original cairn.fighters;
  h int;
  kind text := NEW.request->>'kind';
  used int;
  since_hour int;
  cap int;
  already int;
  wanted int;
  charge int;
BEGIN
  IF NEW.version=0 OR kind IN ('close','replace','retire') THEN RETURN NEW; END IF;
  SELECT x.* INTO f FROM cairn.fighters x JOIN cairn.campaigns c
    ON c.id=x.campaign_id AND c.hero_generation=x.generation WHERE c.id=NEW.campaign_id;
  IF NOT FOUND THEN RETURN NEW; END IF;
  original := f;
  IF f.pending_at<NEW.version AND kind NOT IN ('scene','aid','expire','heal_scar') THEN
    RAISE EXCEPTION 'choose a slot-bearing item with release before continuing';
  END IF;
  SELECT elapsed_hours INTO STRICT h FROM cairn.campaigns WHERE id=NEW.campaign_id;
  SELECT item_slots+coin_slots+fatigue INTO STRICT used FROM cairn.carry_state WHERE id=NEW.campaign_id;
  IF used > (CASE WHEN f.backpack THEN 10 ELSE 4 END) THEN
    RAISE EXCEPTION 'inventory capacity exceeded';
  END IF;
  IF kind='breathe' AND used=10 THEN RAISE EXCEPTION 'unload before restoring HP'; END IF;
  since_hour := h;
  IF (NEW.result#>>'{time,missed_rations}')::int>0 AND NOT 'food'=ANY(f.needs) THEN
    f.needs := array_append(f.needs,'food');
    since_hour := h-h%12;
    f.unit := f.unit || '{"deprived":true}'::jsonb;
  END IF;
  IF coalesce((f.unit->>'deprived')::boolean,false) THEN
    -- First addition strictly after a day, then every 24 game hours.
    -- Multiple overlapping causes share a single clock.
    f.next_fatigue_at := coalesce(f.next_fatigue_at,since_hour::bigint+25);
    IF h>=f.next_fatigue_at AND f.unit->>'status'<>'dead' THEN
      f := cairn.spell_cost(f,used,CASE WHEN f.second_pending THEN 3
        WHEN f.pending_at IS NOT NULL THEN 2 ELSE 1 END,NEW.version);
      f.next_fatigue_at := f.next_fatigue_at+24;
      used := used + f.pack_fatigue - original.pack_fatigue;
    END IF;
  ELSE
    f.next_fatigue_at := NULL;
  END IF;
  IF kind='care' THEN used:=used-f.pack_fatigue; f.pack_fatigue := 0; END IF;
  IF f.unit ?| ARRAY['stone_since','forfeit_slot','extra_load'] THEN
    cap:=CASE WHEN f.backpack THEN 10 ELSE 4 END;
    already:=coalesce((f.unit->>'extra_load')::int,0);
    wanted:=coalesce((f.unit->>'forfeit_slot')::boolean,false)::int +
      CASE WHEN f.unit ? 'stone_since' AND NOT f.unit ? 'debt_paid'
         THEN greatest(0,h-(f.unit->>'stone_since')::int)/720 ELSE 0 END;
    charge:=least(wanted-already,cap-used);
    f.unit:=(f.unit-'load_due')||jsonb_build_object('extra_load',already+charge);
    used:=used+charge;
    IF wanted>already+charge THEN
      f.unit:=f.unit||jsonb_build_object('load_due',wanted-already-charge);
      IF f.pending_at IS NULL AND used>f.pack_fatigue+cairn.bound_slots(f) THEN
        f.unit:=f.unit||'{"release_bound":true}'::jsonb;
        f.pending_at:=NEW.version;
      END IF;
    END IF;
  END IF;
  IF used=10 THEN f.unit := jsonb_set(f.unit,'{hp}','0'::jsonb); END IF;
  IF f IS DISTINCT FROM original THEN
    UPDATE cairn.fighters SET unit=f.unit,pack_fatigue=f.pack_fatigue,
           needs=f.needs,next_fatigue_at=f.next_fatigue_at,pending_at=f.pending_at,
           second_pending=f.second_pending,third_pending=f.third_pending
      WHERE campaign_id=f.campaign_id AND generation=f.generation;
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION cairn.power_action(
  p_campaign uuid,p_expected int,p_command uuid,p_kind text,p_text text,p_data jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; f cairn.fighters; prior cairn.events; ally cairn.allies;
  req jsonb; res jsonb; detail jsonb; choice record; hist cairn.power_uses;
  k text := p_data->>'key'; note text := p_data->>'target'; who text := p_data->>'ally';
  u jsonb; attr text; old_value int; maximum int; amount int; used int; remains int;
  until_hour bigint; ready_hour bigint;
BEGIN
  IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS DISTINCT FROM 'power'
     OR p_text IS NULL OR NOT cairn.has_content(p_text) OR length(p_text)>4000
     OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'invalid power command'; END IF;
  req := jsonb_build_object('api','power_action','expected',p_expected,'kind',p_kind,'text',p_text,'data',p_data);
  SELECT * INTO c FROM cairn.campaigns WHERE id=p_campaign FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
  SELECT * INTO prior FROM cairn.events WHERE campaign_id=c.id AND command_id=p_command;
  IF FOUND THEN
    IF prior.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'command ID reused with different payload'; END IF;
    RETURN prior.result;
  END IF;
  IF c.version<>p_expected THEN RAISE EXCEPTION 'version conflict: current %',c.version USING ERRCODE='40001'; END IF;
  SELECT * INTO f FROM cairn.fighters WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF NOT FOUND OR c.lifecycle_status<>'open' OR c.health=0 OR f.unit->>'status'<>'ready'
     OR f.pending_at IS NOT NULL OR f.foe IS NOT NULL OR f.unit->>'dex'='0' OR f.unit->>'wil'='0'
     OR EXISTS(SELECT 1 FROM cairn.encounters WHERE campaign_id=c.id AND status='active') THEN
    RAISE EXCEPTION 'need a ready hero outside combat with no outstanding pack loss'; END IF;

  IF p_data-ARRAY['key','target','ally']<>'{}'::jsonb OR jsonb_typeof(p_data->'key') IS DISTINCT FROM 'string' THEN
    RAISE EXCEPTION 'expected a power key'; END IF;
  SELECT * INTO choice FROM cairn.power_choices(c.id) x WHERE x.key=k;
  IF NOT FOUND OR NOT choice.ready THEN RAISE EXCEPTION 'power not available'; END IF;
  SELECT * INTO hist FROM cairn.power_uses x WHERE x.campaign_id=c.id AND x.generation=c.hero_generation AND x.key=k;
  IF (p_data ? 'target' AND (choice.argument IS NULL OR jsonb_typeof(p_data->'target')<>'string'
        OR NOT cairn.has_content(note) OR length(note)>240))
     OR (choice.argument IS NOT NULL AND note IS NULL AND k NOT IN ('echo','whisper','kit_aqua_vita'))
     OR (k='kit_aqua_vita' AND note IS NOT NULL AND note<>'water')
     OR (k='kit_wundwachs' AND note NOT IN ('fire','chemical')) THEN
    RAISE EXCEPTION 'check target and required circumstances'; END IF;
  IF p_data ? 'ally' AND (jsonb_typeof(p_data->'ally')<>'string' OR choice.healing=0
       OR (k='kit_aqua_vita' AND note='water')) THEN RAISE EXCEPTION 'ally only for healing'; END IF;

  detail := jsonb_build_object('key',k,'name',choice.de);
  IF k IN ('echo','whisper') THEN
    IF note IS NOT NULL THEN
      IF k='whisper' AND hist.detail ? 'recorded' THEN RAISE EXCEPTION 'open the filled vial first'; END IF;
      detail := detail||jsonb_build_object('recorded',note);
    ELSE
      IF (hist.detail ? 'recorded') IS NOT TRUE THEN RAISE EXCEPTION 'no recorded message'; END IF;
      detail := detail||jsonb_build_object('heard',hist.detail->'recorded');
      IF k='echo' THEN detail := detail||jsonb_build_object('recorded',hist.detail->'recorded'); END IF;
    END IF;
  ELSIF note IS NOT NULL THEN detail := detail||jsonb_build_object('target',note);
  END IF;

  IF choice.healing<>0 AND NOT (k='kit_aqua_vita' AND note IS NOT DISTINCT FROM 'water') THEN
    IF who IS NOT NULL THEN
      SELECT * INTO ally FROM cairn.allies a WHERE a.campaign_id=c.id AND a.generation=c.hero_generation
        AND a.key=who AND a.unit->>'status'='ready' AND (a.paid_until IS NULL OR a.paid_until>c.elapsed_hours);
      IF NOT FOUND THEN RAISE EXCEPTION 'healing needs a living member of the party'; END IF;
      u := ally.unit;
      detail := detail||jsonb_build_object('ally',who);
    ELSE u := f.unit;
    END IF;
    IF u->>'deprived'='true' OR u->>'hungry'='true' THEN
      RAISE EXCEPTION 'resolve deprivation before restoring attributes'; END IF;
    attr := CASE WHEN k='kit_wurzelblute' THEN 'wil' ELSE 'str' END;
    maximum := (u->>('max_'||attr))::int;
    old_value := (u->>attr)::int;
    IF old_value IS NULL OR maximum IS NULL OR old_value>=maximum THEN
      RAISE EXCEPTION 'healing needs a known wounded attribute'; END IF;
    amount := CASE choice.healing WHEN -1 THEN maximum-old_value WHEN 1 THEN 1 ELSE cairn.die(choice.healing) END;
    u := jsonb_set(u,ARRAY[attr],to_jsonb(least(maximum,old_value+amount)));
    IF who IS NULL THEN f.unit := u;
    ELSE
      UPDATE cairn.allies SET unit=u WHERE campaign_id=c.id AND generation=c.hero_generation AND key=who;
    END IF;
    detail := detail||jsonb_build_object('attribute',attr,'before',old_value,'after',u->attr,
      'healed',least(maximum-old_value,amount));
    IF choice.healing>1 THEN detail := detail||jsonb_build_object('die',choice.healing,'roll',amount); END IF;
  END IF;

  IF choice.remaining IS NOT NULL THEN
    IF k='oil' THEN
      INSERT INTO cairn.dungeons(campaign_id,generation,active,room,oil_spent)
        VALUES(c.id,c.hero_generation,false,'Lager',1)
        ON CONFLICT(campaign_id,generation) DO UPDATE SET oil_spent=(cairn.dungeons.oil_spent+1)%6;
      remains := choice.remaining-1;
      IF remains%6=0 THEN
        IF remains=0 THEN DELETE FROM cairn.inventory WHERE campaign_id=c.id AND item_code='kit_olkanne';
        ELSE UPDATE cairn.inventory SET quantity=quantity-1 WHERE campaign_id=c.id AND item_code='kit_olkanne';
        END IF;
      END IF;
    ELSE
      remains := cairn.spend_power_item(c.id,c.hero_generation,k);
      PERFORM cairn.loadout(c.id,f.unit->'gear');
    END IF;
    detail := detail||jsonb_build_object('remaining',remains);
  END IF;
  IF choice.fatigue<>0 THEN
    SELECT item_slots+coin_slots+fatigue INTO STRICT used FROM cairn.carry_state WHERE id=c.id;
    IF choice.fatigue>0 THEN
      f := cairn.spell_cost(f,used,choice.fatigue,c.version+1);
    ELSE
      f.pack_fatigue := f.pack_fatigue-1;
    END IF;
    detail := detail||jsonb_build_object('fatigue',choice.fatigue,'pending',f.pending_at IS NOT NULL);
  END IF;
  IF choice.duration>0 THEN
    until_hour := c.elapsed_hours::bigint+choice.duration;
    detail := detail||jsonb_build_object('hours',choice.duration);
  END IF;
  ready_hour := CASE choice.period WHEN 'day' THEN c.elapsed_hours::bigint+24-(c.elapsed_hours::bigint+8)%24
    WHEN '24h' THEN c.elapsed_hours::bigint+24 END;
  INSERT INTO cairn.power_uses(campaign_id,generation,key,version,used_at,active_until,ready_at,detail)
    VALUES(c.id,c.hero_generation,k,c.version+1,c.elapsed_hours,until_hour,ready_hour,detail)
    ON CONFLICT(campaign_id,generation,key) DO UPDATE SET version=excluded.version,used_at=excluded.used_at,
      active_until=excluded.active_until,ready_at=excluded.ready_at,detail=excluded.detail;
  UPDATE cairn.fighters SET unit=f.unit,pack_fatigue=f.pack_fatigue,pending_at=f.pending_at,
      second_pending=f.second_pending,third_pending=f.third_pending
    WHERE campaign_id=c.id AND generation=c.hero_generation;
  UPDATE cairn.campaigns SET version=version+1 WHERE id=c.id RETURNING * INTO c;
  res := jsonb_build_object('kind',p_kind,'text',p_text,'outcome','used','detail',detail,'state',to_jsonb(c));
  INSERT INTO cairn.events(campaign_id,version,command_id,request,result)
    VALUES(c.id,c.version,p_command,req,res);
  RETURN res;
END $$;

CREATE OR REPLACE FUNCTION cairn.combat_action(
  p_campaign uuid,p_expected integer,p_command uuid,p_kind text,p_text text,p_data jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
  c cairn.campaigns;
  a cairn.save_attributes;
  prior cairn.events;
  req jsonb;
  res jsonb := '{}'::jsonb;
  u jsonb;
  enemy jsonb;
  details jsonb;
  target int;
  rolled int;
  key_name text;
  verdict text;
  respond boolean := false;
  active_id uuid;
  fled boolean := false;
  tick jsonb;
  m cairn.magic_items;
  owner_row cairn.fighters;
  place text;
  risk text;
  danger boolean;
  response text := 'normal';
  cost int := 0;
  occupied int;
  capacity_now int;
  counter_key text;
  counter_unit jsonb;
  group_fight boolean; targets jsonb := '{}'; hearings jsonb := '{}';
  temp jsonb; origin_bg int; origin_a int; origin_b int; vow int; oath_type text;
  bite boolean:=false; tagged text; immobile boolean:=false; crit_hit boolean;
  infected jsonb:='{}'; gift int; combat_bonus int; flags_melee boolean;
  counter_dice int[];
  spread jsonb; exposed jsonb; arc jsonb; flags jsonb:='{}';
  power_weapon text; hero_crit boolean; hits jsonb; move_attr text;
BEGIN
  IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS NULL
     OR p_text IS NULL OR NOT cairn.has_content(p_text) OR length(p_text)>4000
     OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'invalid combat command';
  END IF;
  req := jsonb_build_object('api','combat_action','expected',p_expected,'kind',p_kind,
                            'text',p_text,'data',p_data);
  SELECT * INTO c FROM cairn.campaigns WHERE id=p_campaign FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
  SELECT * INTO prior FROM cairn.events WHERE campaign_id=c.id AND command_id=p_command;
  IF FOUND THEN
    IF prior.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'command ID reused with different payload'; END IF;
    RETURN prior.result;
  END IF;
  IF c.version<>p_expected THEN
    RAISE EXCEPTION 'version conflict: current %',c.version USING ERRCODE='40001';
  END IF;
  IF c.lifecycle_status='closed' OR c.health=0 THEN RAISE EXCEPTION 'campaign or character unavailable'; END IF;
  -- A hero automatically lets go of the handles to fight or use magic.
  IF p_kind IN ('fight','cast') AND cairn.cart_slots(c.id)>0 THEN
    UPDATE cairn.vehicles SET pulling=false,parked=cairn.drop_site(c.id)
      WHERE campaign_id=c.id AND generation=c.hero_generation AND pulling;
  END IF;
  SELECT unit,foe INTO u,enemy FROM cairn.fighters WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF u IS NOT NULL THEN
    IF cairn.power_active(c.id,'kit_quecksilber') THEN u:=u||'{"_quick":true}'::jsonb; END IF;
    IF EXISTS(SELECT FROM cairn.inventory WHERE campaign_id=c.id AND item_code='kit_immerbluhender_stirnreif' AND quantity>0) THEN
      u:=u||'{"_band":true}'::jsonb;
    END IF;
  END IF;
  SELECT (o.data->>'id')::int,(o.data#>>'{stories,0,face}')::int,(o.data#>>'{stories,1,face}')::int,
         lower(btrim(o.data#>>'{answers,-1}'))
    INTO origin_bg,origin_a,origin_b,oath_type
    FROM cairn.character_origins o WHERE o.campaign_id=c.id AND o.generation=c.hero_generation AND o.confirmed;
  IF origin_bg=12 THEN vow:=origin_b; END IF;
  IF p_kind IN ('harm','break_vow','shift') AND (u->>'dex'='0' OR u->>'wil'='0') THEN
    RAISE EXCEPTION 'attribute at zero, outside assistance required'; END IF;
  IF u?'form' AND (p_kind IN ('equip','cast','reload','herbology') OR p_data?'draw') THEN
    RAISE EXCEPTION 'revert before using equipment'; END IF;
  IF vow=1 AND NOT u?'broken_vow' AND oath_type IS NOT NULL THEN
    u:=u||jsonb_build_object('_honesty',oath_type);
  END IF;
  IF p_data ? 'noisy' THEN
    IF p_kind NOT IN ('fight','cast','calm') OR enemy IS NOT NULL OR jsonb_typeof(p_data->'noisy')<>'boolean'
       OR NOT EXISTS(SELECT FROM cairn.dungeons WHERE campaign_id=c.id AND generation=c.hero_generation AND active) THEN
      RAISE EXCEPTION 'noise flag only on an exploration action';
    END IF;
    p_data := p_data-'noisy';
  END IF;
  SELECT id INTO active_id FROM cairn.encounters WHERE campaign_id=c.id AND status='active';
  IF active_id IS NOT NULL AND enemy IS NULL THEN RAISE EXCEPTION 'finish the legacy encounter first'; END IF;
  IF enemy IS NOT NULL AND p_kind NOT IN ('attack','escape','cast','panic','calm','reload','maneuver','shift','influence') THEN RAISE EXCEPTION 'combat in progress'; END IF;
  IF enemy IS NULL AND p_kind IN ('attack','escape','reload','maneuver') THEN RAISE EXCEPTION 'no active fight'; END IF;
  IF u IS NULL AND p_kind<>'ready' THEN RAISE EXCEPTION 'activate combat first'; END IF;
  IF u->>'status'='dead'
     OR (u->>'status'='critical' AND p_kind NOT IN ('aid','expire'))
     OR (u->>'status'='mortal' AND p_kind NOT IN ('heal_scar','expire')) THEN
    RAISE EXCEPTION 'urgent care required';
  END IF;
  group_fight := coalesce(enemy ? 'members',false) OR (p_kind='fight' AND p_data ? 'members');
  IF p_kind='fight' AND NOT group_fight THEN
    flags:=p_data-'name'-'str'-'wil'-'hp'-'die'-'armor'-'area'-'counter_mode';
    IF flags-ARRAY['detachment','blast','weapon_type','melee']<>'{}'
      OR EXISTS(SELECT FROM jsonb_each(flags-'weapon_type') x WHERE x.value<>'true')
      OR (flags?'weapon_type' AND (jsonb_typeof(flags->'weapon_type')<>'string' OR
        NOT cairn.has_content(flags->>'weapon_type') OR length(flags->>'weapon_type')>300)) THEN
      RAISE EXCEPTION 'invalid enemy flags'; END IF;
    p_data:=p_data-'detachment'-'blast'-'weapon_type'-'melee';
  END IF;
  IF p_data ? 'counter_mode' THEN
    IF (enemy IS NULL AND p_kind<>'fight') OR p_kind='cast' OR
       p_data->'counter_mode' NOT IN ('"normal"','"enhanced"','"impaired"') THEN
      RAISE EXCEPTION 'invalid counter mode'; END IF;
    response:=p_data->>'counter_mode';
    p_data:=p_data-'counter_mode';
  END IF;
  IF p_data ? 'area' THEN
    IF group_fight OR p_data ? 'counter_target' OR
       NOT (coalesce(enemy,flags) @> '{"blast":true}' OR coalesce(enemy,flags) @> '{"detachment":true}') THEN
      RAISE EXCEPTION 'single enemy with a blast required'; END IF;
    spread:=p_data->'area'; p_data:=p_data-'area';
    PERFORM cairn.area_members(c,spread);
  END IF;
  IF group_fight THEN
    targets := coalesce(p_data->'targets','{}'::jsonb);
    p_data := p_data-'targets';
    IF p_kind='fight' THEN enemy := cairn.new_group(p_data); END IF;
    PERFORM cairn.group_targets(c,enemy,targets);
  END IF;
  CASE p_kind
    WHEN 'ready' THEN
      IF u IS NOT NULL OR p_data<>'{}'::jsonb THEN RAISE EXCEPTION 'already active or unexpected fields'; END IF;
      UPDATE cairn.save_attributes SET can_swap=false
        WHERE campaign_id=c.id AND generation=c.hero_generation RETURNING * INTO a;
      IF NOT FOUND THEN RAISE EXCEPTION 'roll attributes before activating combat'; END IF;
      rolled := cairn.die(6);
      u := jsonb_build_object('str',a.str,'dex',a.dex,'wil',a.wil,'hp',rolled,
              'max_str',a.str,'max_dex',a.dex,'max_wil',a.wil,'max_hp',rolled,
              'status','ready','scars','[]'::jsonb) || cairn.loadout(c.id,'{}');
      res := jsonb_build_object('dice',jsonb_build_array(rolled));
      verdict := 'ready';
    WHEN 'settle_debt' THEN
      IF p_data<>'{"fulfilled":true}'::jsonb OR NOT u ? 'stone_since' OR u ? 'debt_paid' THEN
        RAISE EXCEPTION 'confirm an outstanding Stone Heart debt was fulfilled'; END IF;
      u:=u||jsonb_build_object('debt_paid',c.version+1);
      verdict:='debt_settled';
    WHEN 'harm' THEN
      -- Non-combat harm goes straight to the specified attribute.
      move_attr:=p_data->>'attribute';
      IF move_attr IS NULL OR move_attr NOT IN ('str','dex','wil') OR p_data-'attribute'-'amount'-'die'<>'{}'
         OR (p_data?'amount')=(p_data?'die') THEN RAISE EXCEPTION 'expected attribute and either amount or die'; END IF;
      IF p_data?'die' THEN
        IF jsonb_typeof(p_data->'die')<>'number' OR p_data->>'die' NOT IN ('4','6','8','10','12') THEN
          RAISE EXCEPTION 'invalid damage die'; END IF;
        rolled:=cairn.die((p_data->>'die')::int);
      ELSE
        IF jsonb_typeof(p_data->'amount')<>'number' OR p_data->>'amount' !~ '^[1-9][0-9]?$' THEN RAISE EXCEPTION 'invalid harm'; END IF;
        rolled:=(p_data->>'amount')::int;
      END IF;
      target:=greatest(0,(u->>move_attr)::int-rolled);
      u:=jsonb_set(u,ARRAY[move_attr],to_jsonb(target));
      IF move_attr='str' AND target=0 THEN u:=u||'{"status":"dead"}'; END IF;
      res:=jsonb_build_object('attribute',move_attr,'damage',rolled,'remaining',target);
      verdict:=CASE WHEN u->>'status'='dead' THEN 'dead' ELSE 'wounded' END;
    WHEN 'break_vow' THEN
      IF vow IS NULL OR u?'broken_vow' OR p_data<>'{"confirm":true}' OR u?'form' THEN
        RAISE EXCEPTION 'confirm an unbroken vow in human form'; END IF;
      u:=u||jsonb_build_object('broken_vow',vow);
      IF vow IN (1,3) THEN
        rolled:=cairn.die(CASE vow WHEN 1 THEN 4 ELSE 6 END);
        u:=jsonb_set(u,'{wil}',to_jsonb(greatest(0,(u->>'wil')::int-rolled)));
      ELSIF vow=2 THEN
        UPDATE cairn.magic_items SET status='destroyed',dropped_at=NULL
          WHERE campaign_id=c.id AND generation=c.hero_generation AND code='disassemble' AND key ~ '^start_[0-9]+$' AND status IN ('held','dropped');
        rolled:=cairn.die(12);
        u:=jsonb_set(u,'{str}',to_jsonb(greatest(0,(u->>'str')::int-rolled)));
        IF u->>'str'='0' THEN u:=u||'{"status":"dead"}'; END IF;
      ELSIF vow=5 THEN u:=u||'{"forfeit_slot":true}';
      ELSIF vow=6 THEN u:=u||'{"status":"dead","hp":0,"str":0}';
      END IF;
      res:=jsonb_strip_nulls(jsonb_build_object('vow',vow,'damage',rolled,'forbidden',CASE WHEN vow=4 THEN oath_type END));
      verdict:=CASE WHEN u->>'status'='dead' THEN 'dead' ELSE 'vow_broken' END;
    WHEN 'shift' THEN
      IF NOT coalesce((origin_bg=6 OR origin_bg=12) AND origin_a=5,false) OR
          p_data->'confirm' IS DISTINCT FROM 'true'::jsonb OR p_data-ARRAY['confirm','wolf']<>'{}' THEN
        RAISE EXCEPTION 'need confirmed shapeshifter origin and decision'; END IF;
      IF u ? 'form' THEN
        IF p_data?'wolf' THEN RAISE EXCEPTION 'no new profile when reverting'; END IF;
        IF origin_bg=12 AND NOT EXISTS(SELECT FROM cairn.inventory WHERE campaign_id=c.id AND item_code='kit_quecksilberkette')
           THEN RAISE EXCEPTION 'quicksilver chain needed to return'; END IF;
        details:=CASE WHEN origin_bg=6 THEN cairn.hero_wil(c.id,(u->>'wil')::int) ELSE '{"success":true}'::jsonb END;
        res:=jsonb_build_object('return_save',details);
        verdict:='remains_wolf';
        IF details->>'success'='true' THEN
          -- Preserve injury, depleted protection and all WIL changes.
          temp:=u->'human';
          FOREACH key_name IN ARRAY ARRAY['str','dex','hp'] LOOP
            target:=greatest(0,(temp->>('max_'||key_name))::int-(u->>('max_'||key_name))::int+(u->>key_name)::int);
            temp:=jsonb_set(temp,ARRAY[key_name],to_jsonb(least(target,(temp->>key_name)::int)));
          END LOOP;
          u:=(u-ARRAY['form','human'])||temp||cairn.loadout(c.id,'{}');
          IF u->>'str'='0' THEN u:=u||'{"status":"dead"}'; END IF;
          verdict:=CASE WHEN u->>'status'='dead' THEN 'dead' ELSE 'human' END;
        END IF;
      ELSE
        IF u?'parry_hp' THEN
          target:=greatest(0,(u->>'max_hp')::int-(u->>'parry_hp')::int);
          u:=(u-'parry_hp')||jsonb_build_object('max_hp',target,'hp',least(target,(u->>'hp')::int));
        END IF;
        IF (u->>'shift_day')::int=(c.elapsed_hours+8)/24 OR u->'gear'<>'{}' OR cairn.cart_slots(c.id)>0 THEN
          RAISE EXCEPTION 'shift once a day after putting all gear down'; END IF;
        IF origin_bg=6 THEN
          IF p_data?'wolf' THEN RAISE EXCEPTION 'fixed werewolf scores'; END IF;
          temp:='{"hp":8,"str":15,"dex":14,"die":6,"second_die":6}';
        ELSIF u?'wolf_profile' THEN
          IF p_data?'wolf' THEN RAISE EXCEPTION 'wolf profile already fixed'; END IF;
          temp:=u->'wolf_profile';
        ELSE
          temp:=p_data->'wolf';
          IF jsonb_typeof(temp) IS DISTINCT FROM 'object' OR NOT temp ?& ARRAY['str','dex','hp','die']
            OR temp-ARRAY['str','dex','hp','die']<>'{}' OR temp->>'die' NOT IN ('4','6','8','10','12')
            OR EXISTS(SELECT FROM jsonb_each(temp) j WHERE jsonb_typeof(j.value)<>'number' OR j.value::text !~ '^([1-9]|1[0-9]|20)$')
            THEN RAISE EXCEPTION 'Canaas wolf needs agreed str, dex, hp and die'; END IF;
          temp:=temp||'{"second_die":0}'; u:=u||jsonb_build_object('wolf_profile',temp);
        END IF;
        u:=u||jsonb_build_object('form',CASE origin_bg WHEN 6 THEN 'werewolf' ELSE 'wolf' END,
          'human',jsonb_build_object('str',u->'str','dex',u->'dex','hp',u->'hp',
           'max_str',u->'max_str','max_dex',u->'max_dex','max_hp',u->'max_hp'),'shift_day',(c.elapsed_hours+8)/24);
        FOREACH key_name IN ARRAY ARRAY['str','dex','hp'] LOOP
          target:=greatest(0,(temp->>key_name)::int-(u->>('max_'||key_name))::int+(u->>key_name)::int);
          IF target=0 AND key_name<>'hp' THEN RAISE EXCEPTION 'too injured for that form'; END IF;
          temp:=temp||jsonb_build_object('max_'||key_name,temp->key_name,key_name,target);
        END LOOP;
        u:=u||temp; verdict:=u->>'form';
      END IF;
      respond:=enemy IS NOT NULL AND u->>'status'='ready';
    WHEN 'pain_band' THEN
      IF NOT EXISTS(SELECT FROM cairn.inventory WHERE campaign_id=c.id AND item_code='kit_schmerzring')
         OR p_data->'confirm' IS DISTINCT FROM 'true'::jsonb OR u?'form' THEN RAISE EXCEPTION 'pain band and confirmation required'; END IF;
      IF p_data='{"recharge":true,"confirm":true}' THEN
        IF NOT u?'ring_spent' OR u->'str'<>u->'max_str' OR u->'hp'<>u->'max_hp' OR
          u->'wil'<>u->'max_wil' OR u->'dex'<>u->'max_dex' OR u->>'deprived'='true' OR (u->>'str')::int<=1 THEN
          RAISE EXCEPTION 'perfect health with spare strength required'; END IF;
        u:=(u-'ring_spent')||jsonb_build_object('str',(u->>'str')::int-1,'max_str',(u->>'max_str')::int-1);
        verdict:='ring_charged';
      ELSE
        IF u?'ring_spent' OR p_data-'ally'<>'{"confirm":true}' OR jsonb_typeof(p_data->'ally') IS DISTINCT FROM 'string' THEN
          RAISE EXCEPTION 'select a wounded ally with charged ring'; END IF;
        temp:=cairn.battle_ally(c,p_data->>'ally',false,false);
        rolled:=(temp->>'max_str')::int-(temp->>'str')::int;
        target:=(u->>'max_str')::int-(u->>'str')::int;
        IF rolled IS NULL OR rolled<=0 OR rolled=target THEN RAISE EXCEPTION 'wounds must differ'; END IF;
        IF (target>rolled AND (u->>'deprived'='true' OR u->>'hungry'='true')) OR
           (target<rolled AND (temp->>'deprived'='true' OR temp->>'hungry'='true')) THEN
          RAISE EXCEPTION 'resolve deprivation first'; END IF;
        temp:=jsonb_set(temp,'{str}',to_jsonb(greatest(0,(temp->>'max_str')::int-target)));
        IF temp->>'str'='0' THEN temp:=temp||'{"status":"dead"}'; END IF;
        UPDATE cairn.allies SET unit=temp WHERE campaign_id=c.id AND generation=c.hero_generation AND key=p_data->>'ally';
        u:=u||jsonb_build_object('str',greatest(0,(u->>'max_str')::int-rolled),'ring_spent',true);
        IF u->>'str'='0' THEN u:=u||'{"status":"dead"}'; END IF;
        res:=jsonb_build_object('hero_wounds',rolled,'ally_wounds',target);
        verdict:=CASE WHEN u->>'status'='dead' THEN 'dead' ELSE 'exchanged' END;
      END IF;
    WHEN 'herbology' THEN
      IF NOT EXISTS(SELECT FROM cairn.learned WHERE campaign_id=c.id AND generation=c.hero_generation AND key='herbology')
        OR jsonb_typeof(p_data->'ingredients') IS DISTINCT FROM 'string' OR NOT cairn.has_content(p_data->>'ingredients')
        OR p_data-'ingredients'<>'{"safe":true,"spent":true}' OR cairn.project_recovery(u)
        OR EXISTS(SELECT FROM cairn.projects WHERE campaign_id=c.id AND generation=c.hero_generation AND ended IS NULL)
        OR EXISTS(SELECT FROM cairn.expeditions WHERE campaign_id=c.id AND generation=c.hero_generation AND active)
        OR EXISTS(SELECT FROM cairn.dungeons WHERE campaign_id=c.id AND generation=c.hero_generation AND active) THEN
          RAISE EXCEPTION 'requires herbology training, actual ingredients and a free safe downtime action'; END IF;
      INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES(c.id,'kit_heilsalbe',1)
        ON CONFLICT(campaign_id,item_code) DO UPDATE SET quantity=cairn.inventory.quantity+1;
      verdict:='salve_prepared';

    WHEN 'influence' THEN
      IF p_data<>'{}' THEN RAISE EXCEPTION 'describe a mental magical influence in the text'; END IF;
      details:=CASE WHEN vow=3 AND NOT u?'broken_vow' THEN '{"success":true,"automatic":"selflessness"}'::jsonb
                    ELSE cairn.hero_wil(c.id,(u->>'wil')::int) END;
      res:=jsonb_build_object('influence',details);
      verdict:=CASE WHEN details->>'success'='true' THEN 'resisted' ELSE 'affected' END;
    WHEN 'equip' THEN
      u := u || cairn.loadout(c.id,p_data);
      verdict := 'equipped';
    WHEN 'panic' THEN
      IF p_data-ARRAY['cause','alone']<>'{}'::jsonb
         OR jsonb_typeof(p_data->'cause') IS DISTINCT FROM 'string'
         OR (p_data ? 'alone' AND jsonb_typeof(p_data->'alone')<>'boolean') THEN
        RAISE EXCEPTION 'expected a panic cause and optional boolean alone';
      END IF;
      -- A reaction only forfeits a still unspent first round.
      details := cairn.panic_check(c.id,u,p_data->>'cause',coalesce((p_data->>'alone')::boolean,true));
      IF details ? 'already_panicked' THEN RAISE EXCEPTION 'already panicked'; END IF;
      u := details->'unit';
      res := jsonb_build_object('panic',details-'unit');
      IF enemy->>'round'='1' AND u->>'panicked'='true' THEN
        respond := true;
        res := res||'{"first_round_skipped":true}'::jsonb;
      END IF;
      verdict := CASE WHEN details ? 'immune' THEN 'panic_immune'
                      WHEN (details->>'success')::boolean THEN 'panic_resisted' ELSE 'panicked' END;
    WHEN 'calm' THEN
      IF p_data<>'{}'::jsonb OR u->'panicked' IS DISTINCT FROM 'true'::jsonb THEN
        RAISE EXCEPTION 'calm needs a panicked fighter and no fields';
      END IF;
      details := cairn.hero_wil(c.id,(u->>'wil')::int);
      res := jsonb_build_object('calm',details);
      IF (details->>'success')::boolean THEN
        u := u || '{"panicked":false}'::jsonb;
        verdict := 'calmed';
      ELSE
        verdict := 'panicked';
      END IF;
      respond := enemy IS NOT NULL;
    WHEN 'fight' THEN
      IF NOT group_fight THEN
        IF NOT p_data ?& ARRAY['name','str','wil','hp','die','armor']
           OR p_data - ARRAY['name','str','wil','hp','die','armor'] <> '{}'::jsonb
           OR jsonb_typeof(p_data->'name') <> 'string' OR length(p_data->>'name') NOT BETWEEN 1 AND 100 THEN
          RAISE EXCEPTION 'enemy requires name, str, wil, hp, die and armor';
        END IF;
        FOREACH key_name IN ARRAY ARRAY['str','wil','hp','die','armor'] LOOP
          IF jsonb_typeof(p_data->key_name)<>'number' OR p_data->>key_name !~ '^[0-9]{1,2}$' THEN
            RAISE EXCEPTION 'invalid enemy field %',key_name;
          END IF;
        END LOOP;
        IF (p_data->>'str')::int NOT BETWEEN 1 AND 20 OR (p_data->>'wil')::int NOT BETWEEN 1 AND 20
           OR (p_data->>'hp')::int NOT BETWEEN 0 AND 99 OR (p_data->>'armor')::int NOT BETWEEN 0 AND 3
           OR (p_data->>'die')::int NOT IN (4,6,8,10,12) THEN RAISE EXCEPTION 'invalid enemy stats'; END IF;
        enemy := p_data || flags || '{"status":"ready","round":1}'::jsonb;
      END IF;
      IF u->'panicked'='true'::jsonb THEN
        respond := true;
        res := '{"first_round_skipped":true}'::jsonb;
      ELSIF cairn.power_active(c.id,'kit_quecksilber') THEN
        res := '{"initiative":{"success":true,"automatic":"kit_quecksilber"}}'::jsonb;
      ELSE
        rolled := cairn.die(20);
        target := (u->>'dex')::int;
        respond := NOT cairn.save_success(rolled,least(20,target));
        res := jsonb_build_object('initiative',jsonb_build_object('roll',rolled,'target',target,'success',NOT respond));
      END IF;
      verdict := 'your_turn';
      IF NOT respond AND origin_bg=7 AND origin_a=5 THEN u:=u||'{"bow_guard":true}'; END IF;
      IF NOT u?'form' AND coalesce(u->>'panicked','false')<>'true'
        AND EXISTS(SELECT FROM cairn.learned WHERE campaign_id=c.id AND generation=c.hero_generation AND key='parry')
        AND (SELECT coalesce(sum(g.hands),0) FROM jsonb_each_text(u->'gear') h JOIN cairn.gear_catalog g ON g.item_code=h.value)<2 THEN
        gift:=cairn.die(4);
        u:=u||jsonb_build_object('parry_hp',gift,'hp',(u->>'hp')::int+gift,'max_hp',(u->>'max_hp')::int+gift);
        res:=res||jsonb_build_object('parry',gift);
      END IF;
    WHEN 'reload' THEN
      IF p_data='{"draw":true}'::jsonb AND NOT u->'gear' ?| ARRAY['weapon','offhand','shield'] THEN
        u := u||cairn.loadout(c.id,(u->'gear')||'{"weapon":"kit_donnerbuchse"}');
        p_data := '{}';
      END IF;
      IF p_data<>'{}'::jsonb OR u->'reload' IS DISTINCT FROM 'true'::jsonb
         OR u#>>'{gear,weapon}' IS DISTINCT FROM 'kit_donnerbuchse' THEN
        RAISE EXCEPTION 'no equipped blunderbuss awaiting reload'; END IF;
      u := u-'reload';
      verdict := 'reloaded';
      respond := true;
    WHEN 'maneuver' THEN
      IF p_data-'attribute'<>'{}' OR (p_data ? 'attribute' AND p_data->'attribute' NOT IN ('"str"','"dex"','"wil"')) THEN
        RAISE EXCEPTION 'declare a maneuver and optional risk attribute'; END IF;
      move_attr:=p_data->>'attribute';
      verdict:='maneuver'; respond:=true;
      IF move_attr IS NOT NULL THEN
        IF move_attr='wil' THEN details:=cairn.hero_wil(c.id,(u->>'wil')::int);
        ELSE
          rolled:=cairn.die(20); target:=(u->>move_attr)::int;
          details:=jsonb_build_object('target',target,'roll',rolled,'success',cairn.save_success(rolled,least(20,target)));
        END IF;
        res:=jsonb_build_object('maneuver',details||jsonb_build_object('attribute',move_attr));
      END IF;
    WHEN 'attack' THEN
      IF p_data?'weapon_type' THEN
        IF jsonb_typeof(p_data->'weapon_type')<>'string' OR NOT cairn.has_content(p_data->>'weapon_type')
          OR length(p_data->>'weapon_type')>300 THEN RAISE EXCEPTION 'invalid weapon type'; END IF;
        tagged:=p_data->>'weapon_type'; p_data:=p_data-'weapon_type';
      END IF;
      IF p_data?'immobile' THEN
        IF p_data->'immobile'<>'true' OR p_data?'blast' THEN RAISE EXCEPTION 'name a single immobile target'; END IF;
        immobile:=true; p_data:=p_data-'immobile';
      END IF;
      IF p_data?'bite' THEN
        IF u->>'form' IS DISTINCT FROM 'werewolf' OR p_data->'bite'<>'true' THEN
          RAISE EXCEPTION 'only werewolves can switch to a bite'; END IF;
        bite:=true; p_data:=p_data-'bite'; u:=u||'{"die":8,"second_die":0}';
      END IF;
      exposed:=p_data->'exposed'; p_data:=p_data-'exposed';
      IF NOT group_fight THEN
        IF p_data-ARRAY['mode','draw','allies','counter_target','falcon_bite']<>'{}'::jsonb
           OR (p_data ? 'mode' AND jsonb_typeof(p_data->'mode')<>'string')
           OR (p_data ? 'falcon_bite' AND p_data->'falcon_bite' IS DISTINCT FROM 'true'::jsonb) THEN
          RAISE EXCEPTION 'unexpected attack fields';
        END IF;
        IF p_data ? 'counter_target' THEN
          IF jsonb_typeof(p_data->'counter_target')<>'string' THEN RAISE EXCEPTION 'expected an ally key'; END IF;
          counter_key := p_data->>'counter_target';
          SELECT x.unit INTO counter_unit FROM cairn.allies x
            WHERE x.campaign_id=c.id AND x.generation=c.hero_generation AND x.key=counter_key
              AND cairn.ally_available(x,c.elapsed_hours);
          IF NOT FOUND OR ((counter_unit->>'hp')::int>=0 AND (counter_unit->>'str')::int>0
             AND (counter_unit->>'armor')::int BETWEEN 0 AND 3) IS NOT TRUE THEN
            RAISE EXCEPTION 'counter target needs known HP, STR and armor and must be available'; END IF;
        END IF;
      END IF;
      -- After putting away hand gear to cast, draw owned items as part
      -- of the next attack. Worn body armor and helmet stay unchanged.
      IF p_data ? 'draw' THEN
        IF jsonb_typeof(p_data->'draw')<>'object' OR p_data->'draw'='{}'::jsonb
           OR u->'gear' ?| ARRAY['weapon','offhand','shield']
           OR (p_data->'draw')-ARRAY['weapon','offhand','shield']<>'{}'::jsonb THEN
          RAISE EXCEPTION 'draw hand gear only with empty hands';
        END IF;
        u := u || cairn.loadout(c.id,(u->'gear') || (p_data->'draw'));
      END IF;
      power_weapon:=u#>>'{gear,weapon}';
      IF p_data ? 'mode' AND p_data->'mode' NOT IN ('"normal"','"impaired"','"enhanced"') THEN
        RAISE EXCEPTION 'invalid attack mode'; END IF;
      IF exposed IS NOT NULL THEN
        IF NOT cairn.has_blast(c,u,enemy) THEN RAISE EXCEPTION 'no area weapon'; END IF;
        PERFORM cairn.area_members(c,exposed);
      END IF;
      IF immobile AND NOT coalesce(origin_bg=7 AND origin_a=4 AND power_weapon LIKE '%bogen',false)
        THEN RAISE EXCEPTION 'tournament bow required'; END IF;
      IF vow=4 AND (cairn.oath_weapon(oath_type,power_weapon,tagged) OR
                    cairn.oath_weapon(oath_type,u#>>'{gear,offhand}',NULL)) THEN
        IF u?'broken_vow' THEN RAISE EXCEPTION 'weapon forbidden after mercy vow was broken'; END IF;
        crit_hit:=true;
      END IF;
      IF coalesce(p_data->>'mode','normal')<>'impaired' AND
         (immobile OR crit_hit OR EXISTS(SELECT FROM cairn.learned WHERE campaign_id=c.id AND generation=c.hero_generation
              AND key='weapon_'||power_weapon)) THEN
        p_data:=p_data||'{"mode":"enhanced"}';
      END IF;
      IF 'kit_blutiges_knochenmesser' IN (power_weapon,u#>>'{gear,offhand}') AND u @> '{"knife_ready":true}' THEN
        p_data:=p_data||'{"mode":"enhanced"}'; u:=u-'knife_ready';
      END IF;
      IF enemy @> '{"detachment":true}' AND NOT cairn.has_blast(c,u,enemy) THEN
        p_data:=p_data||'{"mode":"impaired"}';
      END IF;
      IF u#>>'{gear,weapon}'='kit_donnerbuchse' THEN
        IF u->>'reload'='true' THEN RAISE EXCEPTION 'reload the blunderbuss first'; END IF;
        u := u||'{"reload":true}'::jsonb;
      END IF;
      IF group_fight THEN
        details := cairn.group_attack(c,u,enemy,p_data);
        enemy := details->'group';
        res := details-'group';
        respond := enemy->>'status'='ready';
        verdict := CASE WHEN respond THEN 'your_turn' ELSE 'group_defeated' END;
      ELSE
        IF u->'panicked'='true'::jsonb THEN
          IF p_data->>'mode' NOT IN ('normal','impaired','enhanced') THEN
            RAISE EXCEPTION 'expected normal, impaired or enhanced';
          END IF;
          details := cairn.party_blow(c,p_data->'allies',u,enemy,'impaired',p_data ? 'falcon_bite');
        ELSE
          details := cairn.party_blow(c,p_data->'allies',u,enemy,coalesce(p_data->>'mode','normal'),p_data ? 'falcon_bite');
        END IF;
        enemy := details->'unit';
        res := jsonb_build_object('attack',details-'unit');
        respond := enemy->>'status'='ready';
        verdict := CASE WHEN respond THEN 'your_turn' WHEN enemy->>'status'='fled' THEN 'enemy_fled' ELSE 'enemy_defeated' END;
      END IF;
      hits:=CASE WHEN group_fight THEN res->'attacks' ELSE jsonb_build_object('@',res->'attack') END;
      SELECT EXISTS(SELECT FROM jsonb_each(hits) h WHERE
        (NOT group_fight OR h.value->'dice' ? '@') AND
        (h.value#>>'{critical_save,success}'='false' OR (h.value->>'str_loss')::int>0 AND
          coalesce(enemy#>>ARRAY['members',h.key,'str'],enemy->>'str')='0')) INTO hero_crit;
      IF hero_crit AND vow=6 AND NOT u ?| ARRAY['broken_vow','valor_hp'] THEN
        gift:=cairn.die(4);
        u:=u||jsonb_build_object('valor_hp',gift,'hp',(u->>'hp')::int+gift,'max_hp',(u->>'max_hp')::int+gift);
        res:=res||jsonb_build_object('valor',gift);
      END IF;
      IF u->>'form'='werewolf' THEN
        FOR key_name IN SELECT key FROM jsonb_each(hits) WHERE NOT group_fight OR value->'dice' ? '@' LOOP
          temp:=CASE WHEN group_fight THEN enemy#>ARRAY['members',key_name] ELSE enemy END;
          IF temp->>'status'<>'dead' AND NOT temp ? 'infection' THEN
            details:=cairn.wil_roll((temp->>'wil')::int);
            infected:=infected||jsonb_build_object(key_name,details);
            temp:=temp||jsonb_build_object('infection',NOT (details->>'success')::boolean);
            IF group_fight THEN enemy:=jsonb_set(enemy,ARRAY['members',key_name],temp); ELSE enemy:=temp; END IF;
          END IF;
        END LOOP;
        res:=res||jsonb_build_object('infection_saves',infected,'bite',bite);
      END IF;
      IF 'kit_blutrebenpeitsche' IN (power_weapon,u#>>'{gear,offhand}') THEN
        u:=u-'vine_ready';
        IF hero_crit THEN u:=u||'{"vine_ready":true}'; END IF;
      END IF;
      IF 'kit_blutiges_knochenmesser' IN (power_weapon,u#>>'{gear,offhand}') AND hero_crit THEN u:=u||'{"knife_ready":true}'; END IF;
      IF exposed IS NOT NULL THEN
        details:=cairn.area_volley(c,u,jsonb_build_object('blast',u||'{"blast":true}'),
          jsonb_build_object('blast',exposed),CASE WHEN u->>'panicked'='true' THEN 'impaired' ELSE coalesce(p_data->>'mode','normal') END);
        u:=details->'unit'; res:=res||jsonb_build_object('exposed',details->'counters');
        IF u->>'status'<>'ready' THEN respond:=false; verdict:=u->>'status'; END IF;
      END IF;
      IF counter_key IS NOT NULL AND exposed ? counter_key THEN
        SELECT unit INTO STRICT counter_unit FROM cairn.allies WHERE campaign_id=c.id
          AND generation=c.hero_generation AND key=counter_key;
        IF counter_unit->>'status'='dead' THEN respond:=false; END IF;
      END IF;
      details := cairn.attack_stock(c,u);
      u := details->'unit';
      IF bite THEN u:=u||'{"die":6,"second_die":6}'; END IF;
      IF details->'spent'<>'{}' THEN res := res||jsonb_build_object('spent',details->'spent'); END IF;
    WHEN 'escape' THEN
      IF jsonb_typeof(p_data->'to') IS DISTINCT FROM 'string' OR p_data-ARRAY['to','ride']<>'{}'::jsonb
         OR NOT cairn.has_content(p_data->>'to') OR length(p_data->>'to')>500 THEN
        RAISE EXCEPTION 'state a safe retreat destination';
      END IF;
      IF p_data ? 'ride' THEN
        IF p_data->'ride' IS DISTINCT FROM '"horse"'::jsonb OR NOT cairn.can_ride(c,5) THEN
          RAISE EXCEPTION 'a mounted retreat without a save requires a ready Linden White'; END IF;
        fled := true;
        res := jsonb_build_object('retreat',jsonb_build_object('automatic','horse','success',true,'to',p_data->>'to'));
      ELSE
        target := (u->>'dex')::int;
        rolled := cairn.die(20);
        fled := cairn.save_success(rolled,least(20,target));
        res := jsonb_build_object('retreat',jsonb_build_object('roll',rolled,'target',target,
                                                              'success',fled,'to',p_data->>'to'));
      END IF;
      respond := NOT fled;
      verdict := CASE WHEN fled THEN 'escaped' ELSE 'your_turn' END;
    WHEN 'magic_find','magic_drop','magic_pickup','recharge','cast' THEN
      SELECT * INTO STRICT owner_row FROM cairn.fighters
        WHERE campaign_id=c.id AND generation=c.hero_generation;
      IF owner_row.pending_at IS NOT NULL THEN RAISE EXCEPTION 'resolve the pending loss first'; END IF;
      IF jsonb_typeof(p_data->'key') IS DISTINCT FROM 'string'
         OR p_data->>'key' !~ '^[a-z][a-z0-9_]{0,39}$' THEN RAISE EXCEPTION 'invalid magic key'; END IF;
      place := cairn.drop_site(c.id);
      IF p_kind='magic_find' THEN
        m := cairn.magic_definition(p_data);
        m.campaign_id := c.id;
        m.generation := c.hero_generation;
        INSERT INTO cairn.magic_items SELECT m.*;
        verdict := 'magic_found';
      ELSE
        SELECT * INTO m FROM cairn.magic_items WHERE campaign_id=c.id
          AND generation=c.hero_generation AND key=p_data->>'key';
        IF NOT FOUND OR m.status<>(CASE WHEN p_kind='magic_pickup' THEN 'dropped' ELSE 'held' END) THEN
          RAISE EXCEPTION 'magic item unavailable';
        END IF;
        CASE p_kind
          WHEN 'magic_drop','magic_pickup' THEN
            IF p_kind='magic_pickup' AND left(m.dropped_at,1)='@' THEN
              IF p_data-'key'<>'{"found":true}'::jsonb OR cairn.same_leg(m.dropped_at,place) IS NOT TRUE THEN
                RAISE EXCEPTION 'confirm rediscovery on the same road'; END IF;
            ELSIF p_data-'key'<>'{}'::jsonb THEN RAISE EXCEPTION 'expected key only'; END IF;
            IF p_kind='magic_drop' THEN
              m.status := 'dropped';
              m.dropped_at := place;
              res := jsonb_build_object('site',place);
              verdict := 'magic_dropped';
            ELSE
              IF m.dropped_at IS DISTINCT FROM place AND left(m.dropped_at,1) IS DISTINCT FROM '@' THEN RAISE EXCEPTION 'different location'; END IF;
              m.status := 'held';
              m.dropped_at := NULL;
              verdict := 'magic_retrieved';
            END IF;
          WHEN 'recharge' THEN
            IF m.form<>'relic' OR m.recharge IS NULL OR m.charges=m.max_charges
               OR p_data-'key'<>'{"fulfilled":true}'::jsonb THEN
              RAISE EXCEPTION 'relic must need charges and meet its recharge condition';
            END IF;
            m.charges := m.max_charges;
            verdict := 'recharged';
          WHEN 'cast' THEN
            IF m.code='disassemble' AND (vow IS DISTINCT FROM 2 OR u?'broken_vow' OR m.key !~ '^start_[0-9]+$') THEN
              RAISE EXCEPTION 'only the bearer of the intact poverty vow can use this book'; END IF;
            IF p_data ? 'blast_area' THEN
              IF enemy IS NULL OR m.code IS NOT NULL THEN RAISE EXCEPTION 'use a custom area spell in battle'; END IF;
              arc:=p_data->'blast_area'; p_data:=p_data-'blast_area';
            END IF;
            IF p_data-ARRAY['key','aloud','stow','enhance','danger','risk','hurt_die','response',
                            'ears_covered','foe_deaf']<>'{}'::jsonb OR EXISTS(
               SELECT FROM jsonb_each(p_data) j WHERE jsonb_typeof(j.value)<>
               CASE WHEN j.key IN ('key','risk','response') THEN 'string'
                    WHEN j.key='hurt_die' THEN 'number' ELSE 'boolean' END) THEN
              RAISE EXCEPTION 'invalid cast fields';
            END IF;
            response := coalesce(p_data->>'response','normal');
            IF (enemy IS NULL AND p_data ? 'response') OR response NOT IN ('normal','impaired','blocked') THEN
              RAISE EXCEPTION 'invalid enemy response';
            END IF;
            IF (m.code IS DISTINCT FROM 'death_whistle' AND p_data ?| ARRAY['ears_covered','foe_deaf'])
               OR (enemy IS NULL AND p_data ? 'foe_deaf') THEN RAISE EXCEPTION 'unexpected hearing fields'; END IF;
            verdict := 'cast';
            IF m.form='relic' THEN
              IF p_data ?| ARRAY['aloud','stow','enhance','danger','risk','hurt_die'] THEN
                RAISE EXCEPTION 'use the relic as described';
              END IF;
              IF m.charges=0 THEN RAISE EXCEPTION 'relic depleted'; END IF;
              m.charges := m.charges-1;
              IF m.code='death_whistle' THEN
                -- Only the tracked duelists roll here. Resolve any other
                -- listeners in the fiction. A failed save forces flight.
                IF NOT coalesce((u->>'deaf')::boolean,false)
                   AND NOT coalesce((p_data->>'ears_covered')::boolean,false) THEN
                  details := cairn.hero_wil(c.id,(u->>'wil')::int);
                  res := res || jsonb_build_object('caster_hearing',details);
                  IF NOT (details->>'success')::boolean THEN
                    fled := true;
                    verdict := 'forced_flight';
                  END IF;
                END IF;
                IF enemy IS NOT NULL AND NOT coalesce((p_data->>'foe_deaf')::boolean,false) THEN
                  IF group_fight THEN
                    FOR key_name IN SELECT key FROM jsonb_each(enemy->'members') x WHERE x.value->>'status'='ready' LOOP
                      details := cairn.wil_roll((enemy#>>ARRAY['members',key_name,'wil'])::int);
                      hearings := hearings||jsonb_build_object(key_name,details);
                      IF NOT (details->>'success')::boolean THEN
                        enemy := jsonb_set(enemy,ARRAY['members',key_name,'status'],'"fled"'::jsonb);
                      END IF;
                    END LOOP;
                    res := res||jsonb_build_object('enemy_hearing',hearings);
                    IF NOT EXISTS(SELECT FROM jsonb_each(enemy->'members') x WHERE x.value->>'status'='ready') THEN
                      enemy := enemy||'{"status":"fled"}'::jsonb;
                      verdict := CASE WHEN fled THEN 'both_fled' ELSE 'enemy_fled' END;
                    END IF;
                  ELSE
                    details := cairn.wil_roll((enemy->>'wil')::int);
                    res := res || jsonb_build_object('enemy_hearing',details);
                    IF NOT (details->>'success')::boolean THEN
                      enemy := enemy || '{"status":"fled"}'::jsonb;
                      verdict := CASE WHEN fled THEN 'both_fled' ELSE 'enemy_fled' END;
                    END IF;
                  END IF;
                END IF;
              END IF;
            ELSE
              IF p_data->'aloud' IS DISTINCT FROM 'true'::jsonb THEN
                RAISE EXCEPTION 'read aloud with both hands';
              END IF;
              IF u->'gear' ?| ARRAY['weapon','offhand','shield'] THEN
                IF p_data->'stow' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'need two free hands'; END IF;
                u := u || cairn.loadout(c.id,(u->'gear')-ARRAY['weapon','offhand','shield']);
                res := res || '{"stowed":true}'::jsonb;
              END IF;
              danger := enemy IS NOT NULL OR coalesce((p_data->>'danger')::boolean,false);
              IF p_data->'enhance'='true'::jsonb AND danger THEN RAISE EXCEPTION 'enhancement needs time and safety'; END IF;
              risk := p_data->>'risk';
              IF danger OR coalesce((u->>'deprived')::boolean,false) THEN
                IF risk IS NULL OR risk NOT IN ('none','fatigue','destroy','injury','story')
                   OR (risk='destroy' AND m.form<>'book') THEN
                  RAISE EXCEPTION 'declare the WIL consequence, or none if no save is called';
                END IF;
              ELSIF risk IS NOT NULL AND risk<>'none' THEN
                RAISE EXCEPTION 'a casting save requires danger or deprivation';
              END IF;
              IF (p_data ? 'hurt_die') IS DISTINCT FROM coalesce(risk='injury',false)
                 OR p_data->>'hurt_die' !~ '^(4|6|8|10|12)$' THEN RAISE EXCEPTION 'declare an injury die only for injury'; END IF;
              cost := CASE WHEN m.form='book' THEN 1 ELSE 0 END;
              IF m.form='scroll' THEN m.status := 'spent'; END IF;
              IF risk IS NOT NULL AND risk<>'none' THEN
                details := cairn.hero_wil(c.id,(u->>'wil')::int);
                res := res || jsonb_build_object('wil_save',details,'risk',risk);
                IF NOT (details->>'success')::boolean THEN
                  res := res || jsonb_build_object('backlash',risk);
                  verdict := 'cast_with_backlash';
                  IF risk='fatigue' THEN cost := cost+1;
                  ELSIF risk='destroy' THEN m.status := 'destroyed';
                  ELSIF risk='story' THEN res := res || jsonb_build_object('consequence',p_text);
                  END IF;
                END IF;
              END IF;
            END IF;
        END CASE;
        UPDATE cairn.magic_items SET charges=m.charges,status=m.status,dropped_at=m.dropped_at
          WHERE campaign_id=c.id AND generation=c.hero_generation AND key=m.key;
      END IF;

      SELECT item_slots+coin_slots+fatigue,capacity INTO STRICT occupied,capacity_now
        FROM cairn.carry_state WHERE id=c.id;
      IF occupied>capacity_now THEN RAISE EXCEPTION 'inventory capacity exceeded'; END IF;
      IF occupied=10 THEN u := jsonb_set(u,'{hp}','0'::jsonb); END IF;
      IF p_kind='cast' THEN
        -- The cast consumes its action and applies load before retaliation.
        owner_row.unit := u;
        owner_row := cairn.spell_cost(owner_row,occupied,cost,c.version+1);
        u := owner_row.unit;
        UPDATE cairn.fighters SET pack_fatigue=owner_row.pack_fatigue,pending_at=owner_row.pending_at,
          second_pending=owner_row.second_pending WHERE campaign_id=c.id AND generation=c.hero_generation;
        IF res->>'backlash'='injury' THEN
          IF enemy IS NULL THEN
            details := cairn.trap_hit(u,jsonb_build_object('attribute','str','trigger','certain','die',p_data->'hurt_die'));
          ELSE
            details := cairn.resolve_damage(u,cairn.die((p_data->>'hurt_die')::int),true);
          END IF;
          u := details->'unit';
          res := res || jsonb_build_object('injury',details-'unit');
          IF u->>'status'<>'ready' THEN verdict := u->>'status'; END IF;
        END IF;
        IF arc IS NOT NULL AND u->>'status'='ready' THEN
          details:=cairn.resolve_area(c,u,enemy,arc);
          enemy:=details->'foe'; u:=details->'unit'; res:=res||jsonb_build_object('area',details-'foe'-'unit');
          IF u->>'status'<>'ready' THEN verdict:=u->>'status'; END IF;
        END IF;
        respond := enemy IS NOT NULL AND enemy->>'status'='ready' AND u->>'status'='ready' AND NOT fled;
        IF respond AND response='blocked' THEN
          enemy := jsonb_set(enemy,'{round}',to_jsonb((enemy->>'round')::int+1));
          respond := false;
          res := res || '{"counter_prevented":true}'::jsonb;
        END IF;
        res := res || jsonb_build_object('effect',m.effect,'enhanced',coalesce((p_data->>'enhance')::boolean,false),
                    'fatigue_cost',cost,'choose_drop',owner_row.pending_at IS NOT NULL);
      END IF;
      res := res || jsonb_strip_nulls(jsonb_build_object('key',m.key,'form',m.form,'name',m.name,
                         'item_status',m.status,'charges',m.charges));
    WHEN 'breathe' THEN
      IF u->'panicked'='true'::jsonb THEN RAISE EXCEPTION 'overcome panic before restoring HP'; END IF;
      IF p_data <> '{"safe_water":true}'::jsonb OR coalesce((u->>'deprived')::boolean,false)
         OR u->'hp'=u->'max_hp' THEN RAISE EXCEPTION 'need missing HP, safety, water and no deprivation'; END IF;
      u := jsonb_set(u,'{hp}',u->'max_hp');
      verdict := 'hp_restored';
    WHEN 'care' THEN
      -- A full week of qualified care with meals provided in the fiction.
      IF p_data='{"supplied_healer":true,"medical":true}'::jsonb THEN
        IF c.coins<50 THEN RAISE EXCEPTION 'insufficient funds for paid medical care'; END IF;
        c.coins:=c.coins-50;
        p_data:=p_data-'medical';
      END IF;
      IF p_data <> '{"supplied_healer":true}'::jsonb OR coalesce((u->>'deprived')::boolean,false)
         OR (u->'str'=u->'max_str' AND u->'dex'=u->'max_dex' AND u->'wil'=u->'max_wil') THEN
        RAISE EXCEPTION 'need attribute loss, a supplied healer and no deprivation';
      END IF;
      u := u || jsonb_build_object('str',u->'max_str','dex',u->'max_dex','wil',u->'max_wil');
      tick := jsonb_build_object('elapsed_hours',c.elapsed_hours+168,'time_advanced',168,
                                 'provided_rations',14,'fatigue',0,'effort_remainder',0);
      res := jsonb_build_object('time',tick);
      IF req#>'{data,medical}'='true'::jsonb THEN
        UPDATE cairn.campaigns SET coins=c.coins WHERE id=c.id;
        res:=res||'{"paid":50}'::jsonb;
      END IF;
      verdict := 'attributes_restored';
    WHEN 'aid' THEN
      IF u->>'status'<>'critical' OR p_data <> '{"treated":true}'::jsonb THEN
        RAISE EXCEPTION 'requires actual aid for critical damage';
      END IF;
      u := (u-'stone_saved') || '{"status":"ready"}'::jsonb;
      verdict := 'stabilized';
    WHEN 'heal_scar' THEN
      IF p_data-'index'<>'{}'::jsonb OR jsonb_typeof(p_data->'index') IS DISTINCT FROM 'number'
         OR p_data->>'index' !~ '^[1-9][0-9]{0,7}$' THEN RAISE EXCEPTION 'expected scar index'; END IF;
      details := cairn.heal_scar(u,(p_data->>'index')::int);
      u := details->'unit';
      -- Scar treatment must not clear a simultaneous unmet need, and
      -- saving a mortally wounded hero cannot override the zero-HP rule.
      IF EXISTS(SELECT 1 FROM cairn.carry_state WHERE id=c.id AND cardinality(needs)>0) THEN
        u := u || '{"deprived":true}'::jsonb;
      END IF;
      IF details#>>'{scar,number}'='11' AND ((u->>'deprived')::boolean
          OR cairn.inventory_snapshot(c.id)->>'full'='true') THEN
        u := jsonb_set(u,'{hp}','0'::jsonb);
      END IF;
      res := details-'unit';
      IF u->>'status'='ready' THEN u:=u-'stone_saved'; END IF;
      verdict := 'scar_healed';
    WHEN 'expire' THEN
      IF u->>'status' NOT IN ('critical','mortal') OR p_data <> '{"untreated_hour":true}'::jsonb THEN
        RAISE EXCEPTION 'requires a full untreated hour';
      END IF;
      tick := cairn.time_effects(c.elapsed_hours,c.health,c.supplies,c.fatigue,c.effort_remainder,1,false);
      u := u || '{"status":"dead"}'::jsonb;
      res := jsonb_build_object('time',tick);
      verdict := 'dead';
    ELSE RAISE EXCEPTION 'unsupported combat action';
  END CASE;

  IF u?'parry_hp' AND (u?'form' OR
       (SELECT coalesce(sum(g.hands),0) FROM jsonb_each_text(u->'gear') h JOIN cairn.gear_catalog g ON g.item_code=h.value)>=2) THEN
    target:=greatest(0,(u->>'max_hp')::int-(u->>'parry_hp')::int);
    u:=(u-'parry_hp')||jsonb_build_object('max_hp',target,'hp',least(target,(u->>'hp')::int));
  END IF;
  IF respond THEN
    IF group_fight THEN
      details := cairn.group_counter(c,u,enemy,targets,response);
      u := details->'unit';
      res := res||(details-'unit');
    ELSIF spread IS NOT NULL OR enemy @> '{"detachment":true}' THEN
      details:=cairn.area_volley(c,u,jsonb_build_object('foe',enemy),
        jsonb_build_object('foe',coalesce(spread,jsonb_build_array(coalesce(counter_key,'@')))),response);
      u:=details->'unit';
      res:=res||jsonb_build_object('counters',details->'counters');
    ELSIF counter_key IS NULL THEN
      IF lower(btrim(enemy->>'weapon_type'))=u->>'_honesty' OR (enemy?'melee' AND u?'bow_guard') THEN
        response:='impaired'; END IF;
      flags_melee:=enemy?'melee' AND u#>>'{gear,weapon}'='kit_weieschenbogen' AND (u->>'armor')::int<3;
      IF flags_melee THEN u:=u||jsonb_build_object('armor',(u->>'armor')::int+1); END IF;
      details := cairn.blow(enemy,u,true,response);
      u := details->'unit';
      IF flags_melee THEN u:=u||jsonb_build_object('armor',(u->>'armor')::int-1); END IF;
    ELSE
      counter_dice := cairn.weapon_dice(enemy,response);
      details := cairn.combat_damage(counter_unit,greatest(counter_dice[1],counter_dice[2]),'ally');
      UPDATE cairn.allies SET unit=details->'unit'
        WHERE campaign_id=c.id AND generation=c.hero_generation AND key=counter_key;
      details := details||jsonb_build_object('target',counter_key,'dice',counter_dice,'mode',response,
        'status',details#>>'{unit,status}');
    END IF;
    IF NOT group_fight AND NOT details ? 'counters' THEN res := res || jsonb_build_object('counter',details-'unit'); END IF;
    IF u->>'status'<>'ready' THEN verdict := u->>'status';
    ELSE enemy := jsonb_set(enemy,'{round}',to_jsonb((enemy->>'round')::int+1)); END IF;
  END IF;
  IF u?'bow_guard' AND (u->>'str')::int<(SELECT (unit->>'str')::int FROM cairn.fighters
       WHERE campaign_id=c.id AND generation=c.hero_generation) THEN u:=u-'bow_guard'; END IF;
  IF u->>'_spent_band'='true' THEN
    UPDATE cairn.inventory SET quantity=quantity-1 WHERE campaign_id=c.id AND item_code='kit_immerbluhender_stirnreif' AND quantity>1;
    IF NOT FOUND THEN
      DELETE FROM cairn.inventory WHERE campaign_id=c.id AND item_code='kit_immerbluhender_stirnreif';
      IF NOT FOUND THEN RAISE EXCEPTION 'missing protective circlet'; END IF;
    END IF;
    res:=res||'{"band_consumed":true}'::jsonb;
  END IF;
  u:=u-ARRAY['_quick','_band','_spent_band','_honesty'];
  IF u->>'status'='dead' THEN
    u:=cairn.stone_rescue(c.id,u);
    IF u->>'stone_saved'='true' THEN
      verdict:='stone_saved';
      res:=res||'{"stone_saved":true}'::jsonb;
    END IF;
  END IF;
  -- Only ongoing fights need the shared lock. If the opening hit ends the
  -- fight, its full resolution belongs to this one event. The legacy ledger
  -- requires distinct opening and closing versions for its lock rows.
  IF p_kind='fight' AND u->>'status'='ready' THEN
    INSERT INTO cairn.encounters(campaign_id,name,threat,remaining,opened_at_version)
      VALUES(c.id,p_data->>'name',1,1,c.version+1) RETURNING id INTO active_id;
  END IF;
  IF enemy IS NOT NULL AND (fled OR enemy->>'status'<>'ready' OR u->>'status'<>'ready') THEN
    UPDATE cairn.encounters
      SET status=CASE WHEN enemy->>'status'='fled' THEN 'resolved' WHEN fled THEN 'escaped' WHEN u->>'status'<>'ready' THEN 'incapacitated' ELSE 'resolved' END,
          remaining=CASE WHEN enemy->>'status'='ready' THEN 1 ELSE 0 END, closed_at_version=c.version+1
      WHERE id=active_id;
    res := res || jsonb_build_object('final_foe',enemy);
    enemy := NULL;
    combat_bonus:=coalesce((u->>'valor_hp')::int,0)+coalesce((u->>'parry_hp')::int,0);
    IF combat_bonus>0 THEN
      target:=greatest(0,(u->>'max_hp')::int-combat_bonus);
      u:=(u-ARRAY['valor_hp','parry_hp'])||jsonb_build_object('max_hp',target,'hp',least((u->>'hp')::int,target));
    END IF;
    u:=u-'bow_guard';
    -- Between fights the Warden allows routine preparation.
    u := u-'reload';
  END IF;
  -- Mortal scar treatment can save the hero but cannot lift panic.
  IF u->'panicked'='true'::jsonb THEN u := jsonb_set(u,'{hp}','0'::jsonb); END IF;
  INSERT INTO cairn.fighters(campaign_id,generation,unit,foe) VALUES (c.id,c.hero_generation,u,enemy)
    ON CONFLICT(campaign_id,generation) DO UPDATE SET unit=excluded.unit,foe=excluded.foe;
  UPDATE cairn.campaigns SET version=version+1,
    health=CASE WHEN u->>'status'='dead' THEN 0 ELSE health END,
    elapsed_hours=coalesce((tick->>'elapsed_hours')::int,elapsed_hours),
    supplies=coalesce((tick->>'supplies')::int,supplies),fatigue=coalesce((tick->>'fatigue')::int,fatigue),
    effort_remainder=coalesce((tick->>'effort_remainder')::int,effort_remainder)
    WHERE id=c.id RETURNING * INTO c;
  res := res || jsonb_build_object('kind',p_kind,'text',p_text,'outcome',verdict,'fighter',u,
                                   'foe',enemy,'state',to_jsonb(c));
  INSERT INTO cairn.events(campaign_id,version,command_id,request,result)
    VALUES(c.id,c.version,p_command,req,res) RETURNING result INTO res;
  RETURN res;
END $$;

CREATE OR REPLACE FUNCTION cairn.take_scar(p_unit jsonb, p_number integer) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
  u jsonb := p_unit;
  scar jsonb;
  location_roll integer;
  faces integer[];
  score integer;
  attr text;
  face integer;
  passed boolean;
  names constant text[] := ARRAY[
    'Bleibende Narbe','Erschütterung','Niedergeschlagen','Knochenbruch',
    'Infektion','Kopfwunde','Sehnenverletzung','Taubheit',
    'Veränderter Geist','Verstümmelung','Tödliche Wunde','Dem Tod geweiht'];
  notes constant text[] := ARRAY[
    'Beschreibe die bleibende Narbe an der ermittelten Stelle.',
    'Du bist benommen. Beschreibe, wie du dich wieder sammelst.',
    'Du liegst am Boden und leidest unter Entbehrung, bis du einige Stunden geruht hast.',
    'Der Bruch muss verheilen, bevor die Folge ausgewürfelt wird.',
    'Nach überstandener Infektion wird die Folge ausgewürfelt.',
    'Die Kopfwunde kann einen deiner Attributwerte erhöhen.',
    'Du kannst dich bis zur Genesung kaum bewegen. Du brauchst fachkundige Hilfe und Ruhe.',
    'Du hörst nichts, bis dir außergewöhnliche Hilfe zuteilwird.',
    'Die Verletzung kann deine maximale Willenskraft erhöhen.',
    'Der Spielleiter legt fest, welches Körperteil verloren oder unbrauchbar ist.',
    'Du bist handlungsunfähig und leidest unter Entbehrung. Ohne Heilung stirbst du in einer Stunde.',
    'Die nächste misslungene Probe gegen kritischen Schaden bedeutet den Tod. Bei Erfolg endet der Fluch.'];
BEGIN
  IF p_number IS NULL OR p_number NOT BETWEEN 1 AND 12 THEN
    RAISE EXCEPTION 'invalid scar number';
  END IF;
  scar := jsonb_build_object('number',p_number,'name',names[p_number],
           'pending',p_number IN (3,4,5,7,8,11,12),'guidance',notes[p_number]);
  IF p_number IN (1,4,6) THEN
    location_roll := cairn.die(6);
    scar := scar || jsonb_build_object('location_roll',location_roll);
  END IF;
  CASE p_number
    WHEN 1,2 THEN
      IF p_number = 1 THEN
        scar := scar || jsonb_build_object('location',
          (ARRAY['Hals','Hände','Auge','Brust','Beine','Ohr'])[location_roll]);
      END IF;
      face := cairn.die(6);
      scar := scar || jsonb_build_object('dice',jsonb_build_array(face));
      u := u || jsonb_build_object('max_hp',greatest((u->>'max_hp')::int,face));
    WHEN 3 THEN
      u := u || '{"deprived":true}'::jsonb;
    WHEN 4 THEN
      scar := scar || jsonb_build_object('location',
        (ARRAY['Bein','Bein','Arm','Arm','Rippe','Schädel'])[location_roll]);
    WHEN 5 THEN
      NULL; -- Roll only after recovery.
    WHEN 6,9 THEN
      faces := ARRAY[cairn.die(6),cairn.die(6),cairn.die(6)];
      score := faces[1]+faces[2]+faces[3];
      attr := CASE WHEN p_number=9 THEN 'wil'
                   ELSE (ARRAY['str','str','dex','dex','wil','wil'])[location_roll] END;
      scar := scar || jsonb_build_object('attribute',attr,'dice',faces);
      IF p_number=6 THEN
        u := u || jsonb_build_object(attr,greatest((u->>attr)::int,score));
      END IF;
      u := u || jsonb_build_object('max_'||attr,greatest((u->>('max_'||attr))::int,score));
    WHEN 7 THEN
      u := u || '{"hamstrung":true}'::jsonb;
    WHEN 8,10 THEN
      IF p_number=8 THEN u := u || '{"deaf":true}'::jsonb; END IF;
      IF u->>'_quick'='true' THEN
        passed:=true;
        scar:=scar||jsonb_build_object('wil_save',jsonb_build_object(
          'automatic','kit_quecksilber','target',(u->>'wil')::int,'success',true));
      ELSE
        face := cairn.die(20);
        passed := cairn.save_success(face,least(20,(u->>'wil')::int));
        scar := scar || jsonb_build_object('wil_save',jsonb_build_object(
          'roll',face,'target',(u->>'wil')::int,'success',passed));
      END IF;
      IF passed THEN
        score := cairn.die(CASE WHEN p_number=8 THEN 4 ELSE 6 END);
        scar := scar || jsonb_build_object('dice',jsonb_build_array(score));
        u := u || jsonb_build_object('max_wil',(u->>'max_wil')::int+score);
      END IF;
    WHEN 11 THEN
      u := u || '{"status":"mortal","deprived":true}'::jsonb;
    WHEN 12 THEN
      u := u || '{"doomed":true}'::jsonb;
  END CASE;
  u := u || jsonb_build_object('scars',(u->'scars') || jsonb_build_array(scar));
  RETURN jsonb_build_object('unit',u,'scar',scar);
END $$;

CREATE OR REPLACE FUNCTION cairn.combat_damage(p_unit jsonb, p_damage integer, p_side text) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
  p_pc boolean := p_side='hero';
  u jsonb := p_unit;
  hp integer := (p_unit->>'hp')::int;
  strength integer := (p_unit->>'str')::int;
  armor integer := (p_unit->>'armor')::int;
  willpower integer := (p_unit->>'wil')::int;
  net integer;
  result jsonb;
  face integer;
  passed boolean;
  growth integer[];
  doom jsonb;
BEGIN
  IF p_damage IS NULL OR p_damage NOT BETWEEN 1 AND 12 OR p_side IS NULL OR p_side NOT IN ('hero','foe','ally')
     OR u->>'status' IS DISTINCT FROM 'ready'
     OR hp IS NULL OR hp<0 OR strength IS NULL OR strength<1
     OR armor IS NULL OR armor NOT BETWEEN 0 AND 3 OR (p_side<>'ally' AND (willpower IS NULL OR willpower<0))
     OR (p_pc AND jsonb_typeof(u->'scars') IS DISTINCT FROM 'array') THEN
    RAISE EXCEPTION 'invalid damage or unavailable combatant';
  END IF;

  net := greatest(0,p_damage-armor);
  result := jsonb_build_object('damage',p_damage,'armor',armor,'net',net,
    'hp_loss',least(net,hp),'str_loss',least(strength,greatest(0,net-hp)));
  u := u || jsonb_build_object('hp',greatest(0,hp-net));
  IF net = 0 OR net < hp THEN RETURN result || jsonb_build_object('unit',u); END IF;
  IF net = hp AND p_pc THEN RETURN result || cairn.take_scar(u,hp); END IF;

  IF net > hp THEN
    strength := greatest(0,strength-(net-hp));
    u := u || jsonb_build_object('str',strength);
    IF strength = 0 THEN
      u := u || '{"status":"dead"}'::jsonb;
    ELSE
      face := cairn.die(20);
      passed := cairn.save_success(face,least(20,strength));
      result := result || jsonb_build_object('critical_save',jsonb_build_object(
        'roll',face,'target',strength,'success',passed));
      IF NOT passed AND p_pc AND u->>'_band'='true' THEN
        -- Preserve the failed die as evidence. The flowers avert Critical Damage only.
        passed:=true;
        u:=(u-'_band')||'{"_spent_band":true}'::jsonb;
        result:=jsonb_set(result,'{critical_save}',(result->'critical_save')||
          '{"success":true,"automatic":"kit_immerbluhender_stirnreif","rolled_success":false}'::jsonb);
      END IF;
      IF NOT passed THEN
        u := u || jsonb_build_object('status',CASE WHEN p_pc THEN 'critical' ELSE 'dead' END);
      END IF;
      IF p_pc AND u->'doomed'='true'::jsonb THEN
        doom := jsonb_build_object('success',passed);
        IF passed THEN
          growth := ARRAY[cairn.die(6),cairn.die(6),cairn.die(6)];
          doom := doom || jsonb_build_object('dice',growth);
          u := u || jsonb_build_object('max_hp',greatest((u->>'max_hp')::int,
                                                         growth[1]+growth[2]+growth[3]));
        ELSE
          u := u || '{"status":"dead"}'::jsonb;
        END IF;
        -- All open #12 scars point to this same next save.
        u := u || jsonb_build_object('doomed',false,'scars',(
          SELECT coalesce(jsonb_agg(CASE WHEN s->>'number'='12' AND s->'pending'='true'::jsonb
            THEN s || jsonb_build_object('pending',false,'doom',doom,
              'guidance',CASE WHEN passed THEN 'Dem Tod entkommen.' ELSE 'Der Fluch hat sich erfüllt.' END)
            ELSE s END ORDER BY pos),'[]'::jsonb)
          FROM jsonb_array_elements(u->'scars') WITH ORDINALITY AS entries(s,pos)));
        result := result || jsonb_build_object('doom',doom);
      END IF;
    END IF;
  END IF;

  -- A lone foe tests morale only on the transition from positive HP to zero.
  IF u @> '{"detachment":true}' THEN
    IF u->>'status'='dead' AND strength>0 THEN u:=u||'{"status":"fled","routed":true}'; END IF;
    RETURN result||jsonb_build_object('unit',u,'detachment',u->'status');
  END IF;
  IF p_side='foe' AND hp>0 AND u->>'status'='ready' THEN
    face := cairn.die(20);
    passed := cairn.save_success(face,least(20,willpower));
    result := result || jsonb_build_object('morale_save',jsonb_build_object(
      'roll',face,'target',willpower,'success',passed));
    IF NOT passed THEN u := u || '{"status":"fled"}'::jsonb; END IF;
  END IF;
  RETURN result || jsonb_build_object('unit',u);
END $$;

CREATE OR REPLACE FUNCTION cairn.play(p_id uuid,p_version int,p_kind text,p_text text,p_data jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
  cmd uuid;
  answer jsonb;
  message jsonb;
  state_version int;
BEGIN
  IF p_id IS NULL OR p_version IS NULL OR p_kind IS NULL OR p_text IS NULL
     OR NOT cairn.has_content(p_text) OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'expected id, version, action, nonblank text and a JSON object';
  END IF;
  -- Ask before creating a draft. Old clients can still use begin and start without a level.
  IF p_kind='abenteuer' AND p_version=-1 AND NOT p_data ? 'difficulty' THEN
    RETURN jsonb_build_object('created',false,'question',cairn.difficulty_question());
  END IF;
  IF p_kind IN ('abenteuer','begin','start') AND p_data ? 'difficulty'
     AND (jsonb_typeof(p_data->'difficulty') IS DISTINCT FROM 'string' OR NOT EXISTS(
       SELECT FROM cairn.warden_modes WHERE difficulty=lower(btrim(p_data->>'difficulty')))) THEN
    RAISE EXCEPTION 'expected leicht, mittel or hart' USING ERRCODE='22023';
  END IF;
  cmd := md5(jsonb_build_array('play8',p_id,p_version,p_kind,p_text,p_data)::text)::uuid;
  CASE p_kind
    WHEN 'abenteuer','begin' THEN
      IF p_version<>-1 OR jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string'
         OR (p_data ? 'hero' AND jsonb_typeof(p_data->'hero')<>'string') THEN
        RAISE EXCEPTION 'begin requires version -1, a name and a background';
      END IF;
      PERFORM cairn.create_campaign(p_id,p_data->>'name',coalesce(p_data->>'hero','Unbenannt'),1,1,0,p_text);
      PERFORM cairn.d20_action(p_id,0,md5('roll-'||cmd::text)::uuid,'roll','Attribute auswürfeln','{}');
      answer := cairn.origin_action(p_id,1,cmd,'origin','Hintergrund bestimmen',p_data-ARRAY['name','hero','difficulty']);
    WHEN 'origin','choose','market','finish' THEN
      answer := cairn.origin_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'start' THEN
      IF p_version<>-1 OR jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string'
         OR jsonb_typeof(p_data->'hero') IS DISTINCT FROM 'string'
         OR p_data - 'name' - 'hero' - 'difficulty' <> '{}'::jsonb THEN
        RAISE EXCEPTION 'start requires version -1, name and hero';
      END IF;
      PERFORM cairn.create_campaign(p_id,p_data->>'name',p_data->>'hero',1,1,0,p_text);
      answer := cairn.d20_action(p_id,0,cmd,'roll','Attribute auswürfeln','{}');
    WHEN 'roll','swap','save' THEN
      answer := cairn.d20_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'power' THEN
      answer := cairn.power_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'hire','renew','mount','ally_stats','ally_save','ally_rest','ally_care','saddle','feed_ally','stow','retrieve','dismiss' THEN
      answer := cairn.party_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'downtime','seek','plan','work','discount','bargain','consequence','cancel_project' THEN
      answer := cairn.downtime_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'wilderness','end_wild','route','watch','wild_event','wild_light',
         'team_split','team_join','team_watch','team_event','team_route' THEN
      answer := cairn.wild_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'enter','leave','delve','light','resolve','trap','rescue' THEN
      answer := cairn.dungeon_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'panic','calm','magic_find','magic_drop','magic_pickup','cast','recharge',
         'ready','settle_debt','equip','harm','break_vow','influence','pain_band','shift','herbology','fight','maneuver','attack','reload','escape','breathe','care','aid','heal_scar','expire' THEN
      answer := cairn.combat_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'backpack','exhaust','release','deprive','relieve','camp','skip_camp' THEN
      answer := cairn.pack_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'scene','oracle','rest','check' THEN
      IF (p_kind<>'check' AND p_data<>'{}'::jsonb) OR p_data - 'attribute' - 'cost'<>'{}'::jsonb THEN
        RAISE EXCEPTION 'invalid action data';
      END IF;
      answer := cairn.act(p_id,p_version,cmd,p_kind,p_text,p_data->>'attribute',p_data->>'cost');
    WHEN 'wait','explore' THEN
      IF p_data-'hours'<>'{}'::jsonb OR jsonb_typeof(p_data->'hours') IS DISTINCT FROM 'number' THEN
        RAISE EXCEPTION 'expected hours';
      END IF;
      answer := cairn.clock_action(p_id,p_version,cmd,p_kind,p_text,(p_data->>'hours')::int);
    WHEN 'take','drop','strike','withdraw','open_encounter' THEN
      IF p_data-ARRAY['item','quantity','foe','threat']<>'{}'::jsonb
         OR EXISTS(SELECT 1 FROM jsonb_each(p_data) j
                   WHERE jsonb_typeof(j.value)<>CASE WHEN j.key IN ('item','foe') THEN 'string' ELSE 'number' END) THEN
        RAISE EXCEPTION 'invalid inventory or encounter data';
      END IF;
      answer := cairn.manage(p_id,p_version,cmd,p_kind,p_text,p_data->>'item',
        (p_data->>'quantity')::int,p_data->>'foe',(p_data->>'threat')::int);
    WHEN 'location_add','link_add','travel','npc_add','npc_move','npc_attitude',
         'quest_add','quest_step','quest_abandon' THEN
      answer := cairn.world_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'vehicle','pull_cart','load_vehicle','unload_vehicle','service' THEN
      answer := cairn.market_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'shop_offer','buy','sell','loot_register','quest_offer','loot_claim','quest_claim' THEN
      answer := cairn.economy_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    WHEN 'recover','replace','retire','close' THEN
      answer := cairn.lifecycle_action(p_id,p_version,cmd,p_kind,p_text,p_data);
    ELSE RAISE EXCEPTION 'unknown action, see cairn.play_help';
  END CASE;
  state_version := (answer#>>'{state,version}')::int;
  IF p_kind IN ('abenteuer','begin','start') AND p_data ? 'difficulty' THEN
    PERFORM cairn.choose_difficulty(p_id,state_version,p_data->>'difficulty');
  END IF;
  message := answer - ARRAY['state','text','world','economy','inventory','fighter','foe',
                             'clock','archived_character','d20','lifecycle'];
  RETURN jsonb_build_object('result',message || jsonb_build_object('version',state_version),
                            'turn',cairn.turn(p_id));
END $$;

CREATE OR REPLACE FUNCTION cairn.guard_fighter() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
  u jsonb;
  api text := coalesce(NEW.request->>'api','act');
  kind text := NEW.request->>'kind';
  transitioning boolean := api='lifecycle_action' AND kind IN ('replace','retire');
BEGIN
  IF NEW.version=0 OR api='combat_action' THEN RETURN NEW; END IF;
  SELECT f.unit INTO u FROM cairn.fighters f JOIN cairn.campaigns c ON c.id=f.campaign_id
    WHERE c.id=NEW.campaign_id AND f.generation=c.hero_generation - CASE WHEN transitioning THEN 1 ELSE 0 END;
  IF NOT FOUND THEN RETURN NEW; END IF;
  -- A lethal trap sets dead before its own event is appended.
  IF api='dungeon_action' AND kind IN ('trap','delve') AND (u->>'status'='dead' OR u->>'stone_saved'='true') THEN RETURN NEW; END IF;
  IF api='lifecycle_action' AND kind='close' THEN RETURN NEW; END IF;
  IF u->>'status'='dead' AND api='lifecycle_action' AND kind='replace' THEN RETURN NEW; END IF;
  IF api='act' AND kind='scene' AND u->>'status' IN ('critical','mortal') THEN RETURN NEW; END IF;
  IF u->>'status'<>'ready' THEN RAISE EXCEPTION 'resolve the injury or succession first'; END IF;
  IF api='manage' AND kind IN ('open_encounter','strike','withdraw') THEN
    RAISE EXCEPTION 'use combat_action for this hero';
  END IF;
  IF (api='manage' AND kind='drop') OR (api='economy_action' AND kind='sell') THEN
    PERFORM cairn.loadout(NEW.campaign_id, u->'gear');
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION cairn.dungeon_action(
  p_campaign uuid,p_expected int,p_command uuid,p_kind text,p_text text,p_data jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; f cairn.fighters; d cairn.dungeons; old_d cairn.dungeons; prior cairn.events;
  req jsonb; res jsonb; detail jsonb := '{}'; outcome text := p_kind;
  act text; feet int; steps int; progress int; target text; attr text; test jsonb;
  occupied int; face int; choice text; tick boolean := false; n int; consume text;
  helpless boolean; dark_risk boolean := false;
BEGIN
  IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS NULL
     OR p_text IS NULL OR NOT cairn.has_content(p_text) OR length(p_text)>4000
     OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'invalid dungeon command'; END IF;
  req := jsonb_build_object('api','dungeon_action','expected',p_expected,'kind',p_kind,'text',p_text,'data',p_data);
  SELECT * INTO c FROM cairn.campaigns WHERE id=p_campaign FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
  SELECT * INTO prior FROM cairn.events WHERE campaign_id=c.id AND command_id=p_command;
  IF FOUND THEN
    IF prior.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'command ID reused with different payload'; END IF;
    RETURN prior.result;
  END IF;
  IF c.version<>p_expected THEN RAISE EXCEPTION 'version conflict: current %',c.version USING ERRCODE='40001'; END IF;
  SELECT * INTO f FROM cairn.fighters WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF NOT FOUND OR c.lifecycle_status<>'open' OR c.health=0 OR f.unit->>'status'<>'ready'
     OR f.pending_at IS NOT NULL OR f.foe IS NOT NULL
     OR EXISTS(SELECT 1 FROM cairn.encounters WHERE campaign_id=c.id AND status='active') THEN
    RAISE EXCEPTION 'need a ready hero outside combat with no outstanding pack loss';
  END IF;
  helpless := (f.unit->>'dex')::int=0 OR (f.unit->>'wil')::int=0;
  IF helpless IS DISTINCT FROM (p_kind='rescue') THEN RAISE EXCEPTION 'check incapacity before rescue'; END IF;
  SELECT * INTO d FROM cairn.dungeons WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF p_kind='enter' THEN
    IF d.active OR p_data-'room'<>'{}'::jsonb OR jsonb_typeof(p_data->'room') IS DISTINCT FROM 'string'
       OR NOT cairn.has_content(p_data->>'room') OR length(p_data->>'room')>120 THEN
      RAISE EXCEPTION 'expected first room outside an active dungeon';
    END IF;
    INSERT INTO cairn.dungeons(campaign_id,generation,room) VALUES(c.id,c.hero_generation,btrim(p_data->>'room'))
      ON CONFLICT(campaign_id,generation) DO UPDATE SET active=true,room=excluded.room,turns=0,
        room_turns=0,last_event=NULL,last_action=NULL,search=NULL RETURNING * INTO d;
  ELSIF d.active IS DISTINCT FROM true THEN RAISE EXCEPTION 'enter a dungeon first';
  END IF;
  old_d := d;
  IF d.pending IS NOT NULL AND p_kind<>'resolve' THEN RAISE EXCEPTION 'resolve the previous event first'; END IF;
  SELECT item_slots+coin_slots+fatigue INTO STRICT occupied FROM cairn.carry_state WHERE id=c.id;
  CASE p_kind
    WHEN 'enter' THEN
      detail := jsonb_build_object('room',d.room);
    WHEN 'leave','rescue' THEN
      IF (p_kind='leave' AND p_data<>'{}'::jsonb) OR
         (p_kind='rescue' AND p_data<>'{"assisted":true}'::jsonb) THEN
        RAISE EXCEPTION 'leave normally or confirm outside assistance for rescue';
      END IF;
      IF d.light<>'dark' THEN d := cairn.dungeon_light(d,'dark'); END IF;
      d.active := false;
      detail := jsonb_build_object('room',d.room,'turns',d.turns);
    WHEN 'light' THEN
      IF p_data-ARRAY['source','panic','alone']<>'{}'::jsonb OR jsonb_typeof(p_data->'source') IS DISTINCT FROM 'string'
         OR (p_data ? 'panic' AND p_data->>'source'<>'dark') THEN RAISE EXCEPTION 'invalid light change'; END IF;
      d := cairn.dungeon_light(d,p_data->>'source');
      dark_risk := true;
    WHEN 'delve' THEN
      act := p_data->>'action';
      IF act IS NULL OR act NOT IN ('move','rush','search','rest','act')
         OR p_data-ARRAY['action','feet','room','zone','noisy','reckless','target','steps','safe','save','trap']<>'{}'::jsonb
         OR EXISTS(SELECT FROM jsonb_each(p_data) j WHERE jsonb_typeof(j.value)<>
           CASE WHEN j.key='trap' THEN 'object' WHEN j.key IN ('feet','steps') THEN 'number'
                WHEN j.key IN ('zone','noisy','reckless','safe') THEN 'boolean' ELSE 'string' END)
         OR (p_data ? 'feet' AND p_data->>'feet' !~ '^[0-9]{1,3}$')
         OR (p_data ? 'steps' AND p_data->>'steps' !~ '^[1-9]$') THEN
        RAISE EXCEPTION 'invalid dungeon action or data type';
      END IF;
      feet := coalesce((p_data->>'feet')::int,0);
      IF feet>(CASE WHEN act='rush' THEN 120 ELSE 40 END)
         OR (feet=0 AND (act IN ('move','rush') OR p_data ? 'room' OR p_data->>'zone'='true'))
         OR (p_data ? 'room' AND (NOT cairn.has_content(p_data->>'room') OR length(p_data->>'room')>120))
         OR (act<>'search' AND p_data ?| ARRAY['target','steps'])
         OR (act<>'rest' AND p_data ? 'safe')
         OR (p_data ? 'save' AND (act<>'act' OR p_data->>'save' NOT IN ('str','dex','wil'))) THEN
        RAISE EXCEPTION 'invalid movement or unexpected action fields';
      END IF;
      IF act='rest' THEN
        IF p_data ? 'trap' OR feet>0 OR p_data->>'noisy'='true' OR p_data->>'reckless'='true' THEN
          RAISE EXCEPTION 'rest in place in safety'; END IF;
        f.unit := cairn.dungeon_rest(f.unit,d,(p_data->>'safe')::boolean,occupied);
        detail := jsonb_build_object('hp',f.unit->'hp');
      END IF;
      IF p_data ? 'save' THEN
        attr := p_data->>'save';
        IF attr='wil' THEN
          detail := jsonb_build_object('save',cairn.hero_wil(c.id,(f.unit->>attr)::int)||jsonb_build_object('attribute',attr));
        ELSE
          n := cairn.die(20);
          detail := jsonb_build_object('save',jsonb_build_object('attribute',attr,'roll',n,
            'target',f.unit->attr,'success',cairn.save_success(n,least(20,(f.unit->>attr)::int))));
        END IF;
      END IF;
      -- Declared hazards precede the end-of-turn event. A successful
      -- action save avoids its attached hazard without a second check.
      IF p_data ? 'trap' THEN
        test := cairn.trap_hit(f.unit,p_data->'trap',coalesce((detail#>>'{save,success}')::boolean,false));
        f.unit := test->'unit';
        detail := detail||jsonb_build_object('trap',test-'unit');
        IF f.unit->>'status'='dead' THEN c.health := 0; END IF;
      END IF;
      helpless := c.health=0 OR f.unit->>'dex'='0' OR f.unit->>'wil'='0';
      d := cairn.dungeon_cycle(d,p_data,helpless);
      tick := true;
      IF act='search' AND NOT helpless THEN
        target := btrim(p_data->>'target');
        IF target IS NULL OR NOT cairn.has_content(target) OR length(target)>160 THEN
          RAISE EXCEPTION 'name the object or area being searched';
        END IF;
        IF d.search->>'target'=target AND d.search->>'complete'='false' THEN
          steps := (d.search->>'steps')::int;
          IF p_data ? 'steps' AND (p_data->>'steps')::int<>steps THEN
            RAISE EXCEPTION 'cannot change the cost of the same search'; END IF;
          progress := (d.search->>'done')::int+1;
        ELSE
          steps := coalesce((p_data->>'steps')::int,1);
          progress := 1;
        END IF;
        d.search := jsonb_build_object('target',target,'steps',steps,'done',progress,'complete',progress=steps);
        detail := detail||jsonb_build_object('search',d.search);
      END IF;
      detail := detail||jsonb_build_object('action',act,'feet',feet);
      outcome := CASE WHEN c.health=0 THEN 'dead' WHEN f.unit->>'dex'='0' THEN 'paralyzed'
                 WHEN f.unit->>'wil'='0' THEN 'delirious' ELSE act END;
    WHEN 'resolve' THEN
      IF d.pending IS NULL THEN RAISE EXCEPTION 'no pending event'; END IF;
      face := (d.pending->>'face')::int;
      choice := p_data->>'choice';
      detail := jsonb_build_object('resolved',d.pending);
      d.pending := NULL;
      CASE face
        WHEN 1 THEN
          IF p_data-ARRAY['reaction','encounters']<>'{}'::jsonb
             OR (p_data ? 'reaction' AND jsonb_typeof(p_data->'reaction')<>'boolean') THEN
            RAISE EXCEPTION 'invalid encounter options'; END IF;
          IF p_data ? 'encounters' THEN
            IF jsonb_typeof(p_data->'encounters')<>'array' THEN RAISE EXCEPTION 'expected six local encounters'; END IF;
            IF jsonb_array_length(p_data->'encounters')<>6 OR EXISTS(
               SELECT FROM jsonb_array_elements(p_data->'encounters') x WHERE jsonb_typeof(x)<>'string'
                 OR NOT cairn.has_content(x#>>'{}') OR length(x#>>'{}')>160) THEN
              RAISE EXCEPTION 'supply six short encounter entries'; END IF;
            n := cairn.die(6);
            detail := detail||jsonb_build_object('encounter_roll',n,'encounter',p_data->'encounters'->(n-1));
          END IF;
          IF p_data->>'reaction'='true' THEN
            detail := detail||jsonb_build_object('reaction',cairn.dungeon_reaction());
          END IF;
        WHEN 2,3 THEN
          IF p_data<>'{}'::jsonb THEN RAISE EXCEPTION 'record the discovery or change as text'; END IF;
        WHEN 4 THEN
          IF choice='dark' AND p_data-ARRAY['choice','panic','alone']='{}'::jsonb THEN
            d := cairn.dungeon_light(d,'dark');
            dark_risk := true;
          ELSIF p_data<>'{"choice":"other"}'::jsonb THEN
            RAISE EXCEPTION 'extinguish the light or describe a different loss';
          END IF;
          detail := detail||jsonb_build_object('loss',choice);
        WHEN 5 THEN
          IF p_data='{"choice":"ration"}'::jsonb AND c.supplies>0 THEN
            c.supplies := c.supplies-1;
          ELSIF p_data='{"choice":"fatigue"}'::jsonb THEN
            f := cairn.add_fatigue(f,occupied,c.version+1);
            detail := detail||jsonb_build_object('choose_drop',f.pending_at IS NOT NULL,
              'fatigue_at_limit',f.pack_fatigue+cairn.bound_slots(f)=occupied AND occupied=CASE WHEN f.backpack THEN 10 ELSE 4 END);
          ELSIF p_data='{"choice":"rest","safe":true}'::jsonb THEN
            -- Exhaustion allows a short pause and one new event. Distinguish
            -- safe rest from eligibility to recover HP. No Fatigue clears.
            IF d.light='dark' OR f.unit->>'panicked'='true' THEN
              RAISE EXCEPTION 'a short break requires light and control of panic'; END IF;
            n := (f.unit->>'hp')::int;
            IF occupied<10 AND NOT coalesce((f.unit->>'deprived')::boolean,false) THEN
              f.unit := cairn.dungeon_rest(f.unit,d,true,occupied);
            END IF;
            detail := detail||jsonb_build_object('hp_restored',(f.unit->>'hp')::int-n);
            d := cairn.dungeon_cycle(d,'{"action":"rest","reroll":true}');
            tick := true;
          ELSE RAISE EXCEPTION 'choose an available ration, fatigue or a safe lit rest'; END IF;
          detail := detail||jsonb_build_object('choice',choice);
        ELSE RAISE EXCEPTION 'invalid pending event';
      END CASE;
      IF NOT tick THEN
        d.last_event := d.last_event||jsonb_build_object('resolution',left(p_text,400))||
           (detail-ARRAY['resolved','choose_drop','fatigue_at_limit']);
      END IF;
    WHEN 'trap' THEN
      test := cairn.trap_hit(f.unit,p_data);
      f.unit := test->'unit';
      detail := test-'unit';
      IF f.unit->>'status'='dead' THEN c.health := 0; outcome := 'dead';
      ELSIF f.unit->>'dex'='0' THEN outcome := 'paralyzed';
      ELSIF f.unit->>'wil'='0' THEN outcome := 'delirious';
      ELSE outcome := CASE WHEN test->>'triggered'='true' THEN 'triggered' ELSE 'avoided' END; END IF;
    ELSE RAISE EXCEPTION 'unknown dungeon action';
  END CASE;
  IF f.unit->>'status'='dead' THEN
    f.unit:=cairn.stone_rescue(c.id,f.unit);
    IF f.unit->>'stone_saved'='true' THEN
      SELECT health INTO STRICT c.health FROM cairn.campaigns WHERE id=c.id;
      outcome:='stone_saved';
      detail:=detail||'{"stone_saved":true}'::jsonb;
    END IF;
  END IF;
  IF dark_risk THEN
    IF (p_data ? 'panic' AND jsonb_typeof(p_data->'panic')<>'boolean') OR
       (p_data ? 'alone' AND (jsonb_typeof(p_data->'alone')<>'boolean' OR p_data->'panic' IS DISTINCT FROM 'true'::jsonb)) THEN
      RAISE EXCEPTION 'panic and alone must be boolean and tied to darkness'; END IF;
    IF p_data->>'panic'='true' THEN
      test := cairn.panic_check(c.id,f.unit,'darkness',coalesce((p_data->>'alone')::boolean,true));
      f.unit := test->'unit';
      detail := detail||jsonb_build_object('panic',test-'unit');
    END IF;
  END IF;
  IF tick THEN
    d.last_action := d.last_action||jsonb_build_object('text',left(p_text,240));
    detail := detail||jsonb_build_object('turn',d.turns,'room',d.room,'room_turns',d.room_turns,
      'event',CASE WHEN (d.last_event->>'turn')::int=d.turns THEN d.last_event END);
  END IF;
  -- Still under the action lock, before persisting d or reading the new stock.
  IF old_d.light='torch' AND old_d.torch_spent=3 AND d.light='dark' THEN
    consume := 'torch';
  ELSIF old_d.light='dark' AND old_d.oil_spent=5 AND d.light='lamp' THEN
    consume := 'kit_olkanne';
  END IF;
  IF consume IS NOT NULL THEN
    UPDATE cairn.inventory SET quantity=quantity-1
      WHERE campaign_id=d.campaign_id AND item_code=consume AND quantity>1;
    IF NOT FOUND THEN
      DELETE FROM cairn.inventory WHERE campaign_id=d.campaign_id AND item_code=consume;
      IF NOT FOUND THEN RAISE EXCEPTION 'missing fuel'; END IF;
    END IF;
  END IF;

  UPDATE cairn.dungeons SET active=d.active,room=d.room,turns=d.turns,room_turns=d.room_turns,light=d.light,
     torch_spent=d.torch_spent,oil_spent=d.oil_spent,pending=d.pending,last_action=d.last_action,
     last_event=d.last_event,search=d.search WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF old_d.light<>d.light THEN detail := detail||jsonb_build_object('light',cairn.light_info(d)); END IF;
  UPDATE cairn.fighters SET unit=f.unit,pack_fatigue=f.pack_fatigue,pending_at=f.pending_at
    WHERE campaign_id=c.id AND generation=c.hero_generation;
  UPDATE cairn.campaigns SET version=version+1,supplies=c.supplies,health=c.health,
    scene=CASE WHEN p_kind IN ('enter','resolve','leave','rescue') THEN p_text ELSE scene END
    WHERE id=c.id RETURNING * INTO c;
  res := jsonb_build_object('kind',p_kind,'text',p_text,'outcome',outcome,'detail',detail,'state',to_jsonb(c));
  INSERT INTO cairn.events(campaign_id,version,command_id,request,result)
    VALUES(c.id,c.version,p_command,req,res);
  RETURN res;
END $$;

CREATE OR REPLACE FUNCTION cairn.turn(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
DECLARE
  c cairn.campaign_context;
  options text;
  powers jsonb := cairn.power_snapshot(p_id);
  party jsonb := cairn.party_snapshot(p_id);
  projects jsonb := cairn.project_snapshot(p_id);
  wild jsonb := cairn.wild_snapshot(p_id);
  dungeon jsonb := cairn.dungeon_snapshot(p_id);
  origin jsonb := cairn.origin_summary(p_id);
BEGIN
  SELECT * INTO c FROM cairn.campaign_context WHERE id=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
  options := CASE
    WHEN c.status='closed' THEN 'Abgeschlossen. Keine Aktionen.'
    WHEN c.fighter->>'stone_saved'='true' THEN
      CASE WHEN c.status='mortal' THEN 'Steinherz verhindert den endgültigen Tod. Tödliche Narbe behandeln, Hilfe figur und schutz.'
        ELSE 'Steinherz verhindert den endgültigen Tod. Jetzt Hilfe klären, nach tatsächlicher Behandlung aid. Hilfe schutz.' END
    WHEN origin->>'pending'='true' THEN cairn.creation_hint(origin,(c.d20->>'can_swap')::boolean)
    WHEN c.status='dead' AND EXISTS(SELECT FROM jsonb_each(party) a
       WHERE a.value @> '{"kind":"hireling","available":true}') THEN
       'Tot. Spieler entscheiden lassen. Verfügbaren Mietling übernehmen, neuen Helden wählen oder schließen. Hilfe gruppe und figur.'
    WHEN c.status='dead' THEN 'Tot. Entscheidung abwarten: replace oder close. Hilfe figur.'
    WHEN c.status='critical' THEN 'Kritisch: Hilfe möglich? aid bei Behandlung, expire nur nach bestätigter unbehandelter Stunde. Hilfe figur.'
    WHEN c.status='mortal' THEN 'Tödliche Narbe: heal_scar bei Heilung, expire nur nach bestätigter unbehandelter Stunde. Hilfe figur.'
    WHEN c.inventory->>'pending'='true' THEN
       CASE WHEN c.fighter->>'release_bound'='true' THEN 'Gebundene Last braucht Platz. ' ELSE 'Erschöpfung braucht Platz. ' END||
       'Spieler wählen lassen, dann release {"item":"CODE"} für ein Stück mit slots > 0. '
       || CASE WHEN (c.inventory->>'magic_slots')::int>0 THEN 'Oder release {"magic":"SCHLÜSSEL"} für einen magischen Gegenstand mit Platzbedarf. ' ELSE '' END
       || CASE WHEN (c.inventory->>'ration_slots')::int>0 THEN 'Oder release {"item":"rations"} für '
          ||(1+(c.supplies-1)%3)||' Ration(en). ' ELSE '' END
       || CASE WHEN c.coins>=100 THEN 'Oder coins für den Verlust von '||(c.coins-99)||' Münzen. ' ELSE '' END
       || 'Hilfe gepäck.'
    WHEN c.fighter->>'dex'='0' OR c.fighter->>'wil'='0' THEN
       CASE WHEN c.fighter->>'dex'='0' THEN 'Gelähmt. ' ELSE 'Im Delirium. ' END||
       CASE WHEN dungeon IS NOT NULL THEN 'Mit bestätigter Hilfe rescue {"assisted":true}, Hilfe falle.'
         ELSE 'Bei Schlafmangel oder Hunger versorgtes Lager mit Helfern, siehe Hilfe falle. Danach care laut Hilfe kampf.' END
    WHEN c.status='incapacitated' THEN 'Entscheidung abwarten: ' ||
       CASE WHEN (c.lifecycle->>'recovery_eligible')::boolean THEN 'recover, ' ELSE '' END || 'replace oder close. Hilfe figur.'
    WHEN c.foe ? 'members' THEN
      'Gruppenkampf. Prüfe foe.members und Panik. Ziel, Helfer und Gegnerziele vorab festlegen. Hilfe gegner. '
      'attack mit target, escape zu einem sicheren Ziel oder bei Panik calm. Die Gegenseite handelt automatisch.'
    WHEN c.foe IS NOT NULL AND c.fighter->>'panicked'='true' THEN
       'Panik im Kampf. calm {} kostet eine Aktion mit Gegenschlag, Angriffe sind beeinträchtigt. Flucht nur zu sicherem Ziel. Hilfe panik.'
    WHEN c.foe IS NOT NULL THEN 'Dein Zug: attack {} oder escape {"to":"sicheres Ziel"}. Kein weiterer Gegnerzug nötig. Hilfe kampf.'
    WHEN c.encounter IS NOT NULL THEN 'Bisheriger Kampf: strike oder withdraw. Hilfe kampf.'
    WHEN c.d20 IS NULL THEN 'Bisherige Regeln: check, Szene, Welt. Optional roll {} für W20. Hilfe spiel.'
    WHEN c.fighter IS NULL AND (c.d20->>'can_swap')::boolean THEN
       'Werte zeigen. Einmaliger freiwilliger swap {"first":"str","second":"dex"} vor ready oder save. ready {} aktiviert Einzelkampf und würfelt HP. Hilfe spiel.'
    WHEN c.fighter IS NULL THEN 'ready {} für Einzelkampf und HP, sonst save, check oder scene. Hilfe spiel.'
    WHEN dungeon IS NOT NULL THEN cairn.dungeon_hint(dungeon,c.fighter,c.supplies,(c.inventory->>'full')::boolean)
    WHEN wild IS NOT NULL THEN cairn.wild_hint(wild)
    WHEN c.fighter->>'panicked'='true' THEN 'Panik. WIL-Probe mit calm {} zum Beruhigen. HP bleiben bis zur Erholung auf 0. Hilfe panik.'
    WHEN projects#>>'{downtime,stage}' IS NOT NULL AND cairn.project_recovery(c.fighter) THEN
       'Vorhaben pausiert. Zuerst Mangel oder ausstehende Genesung klären. Hilfe figur und gepäck.'
    WHEN projects#>>'{downtime,stage}' IS NOT NULL THEN cairn.project_hint(projects->'downtime')
    WHEN c.inventory->>'fatigue'='10' THEN
       '10 Plätze voller Erschöpfung, daher 0 HP. Mangel beheben und sicher lagern. Hilfe gepäck.'
    WHEN c.inventory->>'full'='true' THEN
       'Alle 10 Plätze belegt, daher 0 HP. Vor einer Erholung Last verringern. Hilfe gepäck.'
    WHEN c.inventory->>'deprived'='true' THEN
       'Mangel verhindert Erholung. Siehe pack.needs und fighter.scars. Hilfe gepäck und figur.'
    ELSE 'save {"attribute":"dex"}, scene, equip, fight, breathe. Last und Lager siehe Hilfe gepäck.'
    END;
  IF c.status='active' AND (wild IS NULL OR wild->'pending'='[]'::jsonb) AND (dungeon->>'pending' IS NULL OR c.foe IS NOT NULL)
     AND (c.fighter->>'dex')::int>0 AND (c.fighter->>'wil')::int>0 AND jsonb_array_length(c.inventory->'magic')>0 AND c.inventory->>'pending'='false' THEN
    IF EXISTS(SELECT 1 FROM jsonb_array_elements(c.inventory->'magic') a
              WHERE NOT a ? 'charges' OR (a->>'charges')::int>0) THEN
      options := options || ' Magie mit cast, siehe Hilfe magie.';
    ELSIF c.foe IS NULL AND EXISTS(SELECT 1 FROM jsonb_array_elements(c.inventory->'magic') a
                                   WHERE a ? 'recharge') THEN
      options := options || ' Alle Ladungen verbraucht. Aufladebedingung prüfen, siehe Hilfe magie.';
    END IF;
  END IF;
  IF party<>'{}'::jsonb AND c.status='active' THEN
    IF c.foe IS NOT NULL AND NOT c.foe ? 'members' THEN
      options := options || ' Beteiligung und Ziel klären, siehe Hilfe gruppenkampf.';
    ELSIF wild IS NOT NULL AND wild->'pending'='[]'::jsonb THEN
      options := options || ' Vor Suche und Lager Helfer und Mahlzeiten klären, Hilfe gefaehrten.';
    END IF;
    IF EXISTS(SELECT FROM jsonb_each(party) a WHERE a.value#>>'{unit,status}'='ready'
        AND (a.value->>'available'='false' OR (a.value->>'hours_left')::int<=8)) THEN
      options := options || ' Restzeit, Hunger und Erschöpfung in party prüfen. Hilfe gruppe und gefaehrten.';
    END IF;
  END IF;
  IF c.status='active' AND c.foe IS NULL AND c.encounter IS NULL AND c.inventory->>'pending'='false'
      AND (wild IS NULL OR wild->'pending'='[]'::jsonb) AND dungeon->>'pending' IS NULL
      AND c.fighter->>'dex'<>'0' AND c.fighter->>'wil'<>'0'
      AND projects#>>'{downtime,stage}' IS DISTINCT FROM 'fallout'
      AND EXISTS(SELECT FROM jsonb_each(powers->'options') x WHERE x.value->>'ready'='true') THEN
    options := options||' Verfügbare Kräfte und Anwendungen unter powers.options, Hilfe kräfte.';
  END IF;
  IF c.foe IS NOT NULL AND c.fighter->>'reload'='true' THEN
    options := 'Donnerbüchse vor erneutem Schuss mit reload nachladen. Hilfe fläche. '||options;
  END IF;
  RETURN projects||jsonb_build_object('powers',powers,
    'passive',cairn.passive_snapshot(c.id),'needs_meal',cairn.needs_meal(c.id),'party',party,'id',c.id,'version',c.version,'hero',c.character_name,'status',c.status,
    'wild',wild,'dungeon',dungeon,'origin',origin,'scene',c.scene,'d20',c.d20,'fighter',c.fighter,'foe',c.foe,'legacy_enemy',
    CASE WHEN c.foe IS NULL THEN c.encounter END,
    'magic',coalesce(c.inventory->'magic','[]'::jsonb),
    'health',c.health,'supplies',CASE WHEN origin->>'pending'='true' THEN (origin->>'supplies')::int ELSE c.supplies END,
    'coins',CASE WHEN origin->>'pending'='true' THEN (origin->>'coins')::int ELSE c.coins END,'inventory',
    c.inventory->'items','pack',CASE WHEN c.fighter IS NOT NULL THEN c.inventory-'items'-'magic' END,
    'place',c.world#>>'{position,name}','clock',jsonb_build_object('day',c.clock->'day','hour',c.clock->'hour',
    'fatigue',c.clock->'fatigue'),'recent',(
       SELECT coalesce(jsonb_agg(x ORDER BY x.version),'[]'::jsonb)
       FROM (SELECT e.version,e.result->>'kind' AS kind,left(e.result->>'text',180) AS text,
                    e.result->>'outcome' AS outcome FROM cairn.events e
             WHERE e.campaign_id=c.id AND e.version>0 ORDER BY e.version DESC LIMIT 3) x),
    'vehicles',cairn.vehicle_snapshot(p_id),'warden',cairn.warden_state(p_id),'next',options);
END $$;

CREATE OR REPLACE FUNCTION cairn.wild_snapshot(p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT (to_jsonb(w)-ARRAY['campaign_id','generation','active'])||jsonb_build_object(
    'day',t.day,'watch',(ARRAY['morning','afternoon','night'])[1+c.elapsed_hours/8%3],
    'weather',t.data,'light',cairn.light_info(d),'supply_room',cairn.supply_room(c.id),
    'position',p.location_key,
    'teams',cairn.team_overview(c.id,c.hero_generation,c.elapsed_hours,w.teams),
    'weather_choice',coalesce((w.course->>'paid_day')::int<>t.day AND (t.data->>'choice')::boolean,false))
  FROM cairn.campaigns c JOIN cairn.expeditions w ON w.campaign_id=c.id AND w.generation=c.hero_generation
  JOIN cairn.dungeons d ON d.campaign_id=c.id AND d.generation=c.hero_generation
  JOIN cairn.weather_days t ON t.campaign_id=c.id AND t.day=1+c.elapsed_hours/24
  JOIN cairn.world_position p ON p.campaign_id=c.id
  WHERE c.id=p_id AND w.active
$$;

CREATE OR REPLACE FUNCTION cairn.wild_hint(w jsonb) RETURNS text
LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog AS $$
 SELECT CASE
   WHEN jsonb_array_length(w->'pending')>0 THEN
    'Ereignis '||(w#>>'{pending,0,face}')||'. '||coalesce(w#>>'{pending,0,guidance}','')||
    CASE w#>>'{pending,0,face}'
      WHEN '4' THEN ' Frage nach einem Verlust. wild_event mit choice ration, delay oder fatigue. Ration nur bei Vorrat. Oder {"choice":"item","item":"CODE"} für ein freies Stück.'
      WHEN '5' THEN ' Erst Spieler fragen, dann wild_event {"choice":"delay"} oder {"choice":"fatigue"}.'
      WHEN '1' THEN ' wild_event {}, optional Begegnungstabelle und Reaktion. Hilfe wildereignis.'
      ELSE ' Bestätigte Folge mit wild_event {} speichern. Hilfe wildereignis.' END
   WHEN EXISTS(SELECT FROM jsonb_each(w->'teams') t WHERE t.value->'pending'<>'[]'::jsonb)
     THEN 'Teilgruppe mit offenem Ereignis. team_event mit team, siehe turn.wild.teams und Hilfe teilgruppen.'
   WHEN EXISTS(SELECT FROM jsonb_each(w->'teams') t WHERE t.value->>'due'='true')
     THEN 'Weitere Teilgruppe in derselben Wache. team_watch mit team und action, siehe turn.wild.teams und Hilfe teilgruppen.'
   WHEN (w->>'debt')::int>0 THEN 'Noch '||(w->>'debt')||' zusätzliche Wache(n). watch {"action":"delay"}.'
   WHEN w->>'lost'='true' THEN 'Verirrt. Vor der Weiterreise eine Wache zur Orientierung mit watch {"action":"orient"}.'
   WHEN w#>>'{weather,blocked}'='true' THEN 'Katastrophe. Heute keine Reise. Lager, Vorräte oder Erkundung. Hilfe wildnis.'
   WHEN w->'course'='null'::jsonb THEN 'Am Ort. Route planen, erkunden, Vorräte sammeln, lagern oder nach Wiedervereinigung end_wild {}. Hilfe wildnis und reise.'
   WHEN w->>'weather_choice'='true' THEN 'Spieler vor der nächsten Reisewache fragen. '||
    'watch {"action":"travel","weather":"delay"} für eine Wache mehr oder "weather":"fatigue" für Erschöpfung. Hilfe wetter.'
   ELSE 'Weiter mit watch {"action":"travel"}, lagern, erkunden oder Vorräte suchen. Hilfe wildnis.' END
   ||CASE WHEN w->>'camp_meal'='true' AND w->'pending'='[]'::jsonb AND w->>'debt'='0'
       THEN ' Frischer Fund für das nächste Lager verfügbar. Bei camp zusätzlich "foraged":true möglich.' ELSE '' END
   ||CASE WHEN w->>'watch'='night' AND w->'pending'='[]'::jsonb
       THEN ' Nacht. Licht und Schlaf prüfen. Bei Nachtfahrt zwei Ereignisse und gewöhnlich halbes Tempo. Siehe Hilfe reise.' ELSE '' END
$$;

CREATE OR REPLACE FUNCTION cairn.guard_wild() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  kind text := NEW.request->>'kind';
  w cairn.expeditions;
BEGIN
  IF NEW.version=0 OR kind IN ('replace','retire','close') OR NEW.request->>'api'='wild_action' THEN
    RETURN NEW; END IF;
  SELECT x.* INTO w FROM cairn.expeditions x JOIN cairn.campaigns c
    ON c.id=x.campaign_id AND c.hero_generation=x.generation WHERE c.id=NEW.campaign_id AND x.active;
  IF NOT FOUND THEN RETURN NEW; END IF;
  IF kind='check' AND NEW.request->>'cost'='health' THEN
    RAISE EXCEPTION 'use a save or a supply risk during wilderness play'; END IF;
  IF kind IN ('camp','rest','wait','travel','explore','skip_camp','enter','care') THEN
    RAISE EXCEPTION 'use watch or finish the expedition first'; END IF;
  IF (w.course->>'done')::int>0 AND kind IN ('buy','sell','shop_offer','quest_claim','loot_claim','loot_register') THEN
    RAISE EXCEPTION 'between points, no trade at the starting point'; END IF;
  -- A successful village purchase has just queued its own mandatory
  -- event. economy_action checked the prior queue before booking it.
  IF kind='buy' AND NEW.request->>'api'='economy_action'
     AND NEW.result#>>'{detail,resupply,action}'='resupply' THEN RETURN NEW; END IF;
  IF w.pending<>'[]'::jsonb AND kind NOT IN ('scene','release','aid','expire','heal_scar','panic','recover') THEN
    RAISE EXCEPTION 'resolve the pending wilderness event first'; END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION cairn.economy_action(p_campaign uuid,p_expected integer,p_command uuid,p_kind text,p_text text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
 village cairn.expeditions; traveler cairn.fighters; provision jsonb; sky jsonb;
 wd int; phase int; used_slots int; advance int := 0;
 c cairn.campaigns; previous cairn.events; t cairn.market_goods; r cairn.rewards; q cairn.quests; req jsonb; res jsonb; detail jsonb; allowed text[]; required text[]; k text; pos text; merchant text; product text; v_source_kind text; v_source_key text; item text; qty int:=0; stock int; in_stock int; add_coins int:=0; add_supplies int:=0; item_change int:=0; old_qty int; item_weight int; result text;
 tariff text := 'legacy'; pack_size int := 1;
BEGIN
 IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS NULL OR p_text IS NULL OR length(btrim(p_text)) NOT BETWEEN 1 AND 4000 OR p_data IS NULL OR jsonb_typeof(p_data)<>'object' THEN RAISE EXCEPTION 'invalid economy command'; END IF;
 req:=jsonb_build_object('api','economy_action','expected',p_expected,'kind',p_kind,'text',p_text,'data',p_data);
 SELECT * INTO c FROM cairn.campaigns WHERE id=p_campaign FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
 SELECT * INTO previous FROM cairn.events WHERE campaign_id=p_campaign AND command_id=p_command;
 IF FOUND THEN
  IF previous.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'command ID reused with different payload'; END IF;
  RETURN previous.result;
 END IF;
 IF c.version<>p_expected THEN RAISE EXCEPTION 'version conflict: current %',c.version USING ERRCODE='40001'; END IF;
 IF c.lifecycle_status='closed' THEN RAISE EXCEPTION 'campaign closed'; END IF;
 IF c.health=0 THEN RAISE EXCEPTION 'character incapacitated'; END IF;
 IF EXISTS(SELECT 1 FROM cairn.encounters WHERE campaign_id=p_campaign AND status='active') THEN RAISE EXCEPTION 'resolve or withdraw from active encounter first'; END IF;
 CASE p_kind
 WHEN 'shop_offer','buy','sell' THEN
  required:=ARRAY['npc','product','quantity']; allowed:=required;
  IF p_kind='shop_offer' AND p_data ? 'pricing' THEN
   IF p_data->'pricing' IS DISTINCT FROM '"guide"'::jsonb THEN
    RAISE EXCEPTION 'omit pricing for legacy offers or use guide'; END IF;
   tariff:='guide';
   allowed:=array_append(allowed,'pricing');
  END IF;
 WHEN 'loot_register','quest_offer' THEN required:=ARRAY['key','coins','supplies','quantity']; allowed:=required||ARRAY['item'];
 WHEN 'loot_claim','quest_claim' THEN required:=ARRAY['key']; allowed:=required;
 ELSE RAISE EXCEPTION 'unknown economy action';
 END CASE;
 IF NOT p_data ?& required OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) x WHERE NOT x=ANY(allowed)) THEN RAISE EXCEPTION 'invalid economy action fields'; END IF;
 FOR k IN SELECT jsonb_object_keys(p_data) LOOP
  IF k IN ('coins','supplies','quantity') THEN
   IF jsonb_typeof(p_data->k)<>'number' OR p_data->>k !~ '^[0-9]{1,2}$' THEN RAISE EXCEPTION 'invalid integer field'; END IF;
  ELSE
   IF jsonb_typeof(p_data->k)<>'string' OR p_data->>k !~ '^[a-z][a-z0-9_]{0,39}$' THEN RAISE EXCEPTION 'invalid key field'; END IF;
  END IF;
 END LOOP;
 SELECT location_key INTO pos FROM cairn.world_position WHERE campaign_id=p_campaign;
 merchant:=p_data->>'npc'; product:=p_data->>'product'; v_source_key:=p_data->>'key'; item:=p_data->>'item'; qty:=coalesce((p_data->>'quantity')::int,0);
 CASE p_kind
 WHEN 'shop_offer','buy','sell' THEN
  IF pos IS NULL OR NOT EXISTS(SELECT 1 FROM cairn.npcs WHERE campaign_id=p_campaign AND key=merchant AND location_key=pos) THEN RAISE EXCEPTION 'merchant not at current location'; END IF;
  SELECT * INTO t FROM cairn.market_goods WHERE code=product;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown product'; END IF;
  IF p_kind<>'shop_offer' THEN
   IF qty NOT BETWEEN 1 AND 8 THEN RAISE EXCEPTION 'invalid trade quantity'; END IF;
   SELECT quantity,pricing INTO in_stock,tariff FROM cairn.market_offers
     WHERE campaign_id=p_campaign AND npc_key=merchant AND product_code=product;
   IF NOT FOUND THEN RAISE EXCEPTION 'product not offered by merchant'; END IF;
  END IF;
  IF t.guide_only THEN
   tariff:='guide';
  ELSIF tariff='guide' THEN
   SELECT buy_price,units_per_pack INTO t.buy_price,pack_size FROM cairn.guide_prices WHERE code=product;
   IF NOT FOUND THEN RAISE EXCEPTION 'no handbook price for this product'; END IF;
  END IF;
  IF p_kind='shop_offer' THEN
   IF qty NOT BETWEEN 0 AND 99 THEN RAISE EXCEPTION 'invalid stock'; END IF;
   IF t.guide_only THEN
     INSERT INTO cairn.market_stock(campaign_id,npc_key,product_code,quantity)
       VALUES(p_campaign,merchant,product,qty) RETURNING to_jsonb(market_stock)-'campaign_id' INTO detail;
   ELSE
   INSERT INTO cairn.shop_stock(campaign_id,npc_key,product_code,quantity,pricing)
     VALUES(p_campaign,merchant,product,qty,tariff)
     RETURNING to_jsonb(shop_stock)-ARRAY['campaign_id','pricing'] INTO detail;
   END IF;
   result:='stock_registered';
  ELSE
   item:=t.item_code;
   IF p_kind='buy' THEN
    IF in_stock<qty THEN RAISE EXCEPTION 'insufficient shop stock'; END IF;
    stock:=in_stock-qty; add_coins:=-qty*t.buy_price;
    IF item IS NULL THEN add_supplies:=qty*pack_size; ELSE item_change:=qty; END IF;
    result:='bought';
   ELSE
    IF in_stock+qty>99 THEN RAISE EXCEPTION 'shop capacity exceeded'; END IF;
    stock:=in_stock+qty; add_coins:=qty*(t.buy_price/2);
    IF item IS NULL THEN add_supplies:=-qty*pack_size; ELSE item_change:=-qty; END IF;
    result:='sold';
   END IF;
   IF t.guide_only THEN
   UPDATE cairn.market_stock SET quantity=stock WHERE campaign_id=p_campaign AND npc_key=merchant AND product_code=product;
   ELSE
   UPDATE cairn.shop_stock SET quantity=stock WHERE campaign_id=p_campaign AND npc_key=merchant AND product_code=product;
   END IF;
   detail:=jsonb_build_object('npc',merchant,'product',product,'quantity',qty,'unit_price',CASE WHEN p_kind='buy' THEN t.buy_price ELSE t.buy_price/2 END,'stock',stock);
  END IF;
  IF tariff='guide' THEN
   detail:=detail||jsonb_build_object('pricing',tariff,'units_per_pack',pack_size,
             'buy_price',t.buy_price,'sell_price',t.buy_price/2);
  END IF;
 WHEN 'loot_register','quest_offer' THEN
  v_source_kind:=CASE WHEN p_kind='loot_register' THEN 'loot' ELSE 'quest' END;
  IF v_source_kind='loot' THEN
   IF pos IS NULL THEN RAISE EXCEPTION 'loot requires a current location'; END IF;
  ELSE
   SELECT * INTO q FROM cairn.quests WHERE campaign_id=p_campaign AND key=v_source_key AND status='active';
   IF NOT FOUND THEN RAISE EXCEPTION 'quest reward requires active quest'; END IF;
   IF q.giver_key IS NOT NULL AND (pos IS NULL OR NOT EXISTS(SELECT 1 FROM cairn.npcs WHERE campaign_id=p_campaign AND key=q.giver_key AND location_key=pos)) THEN RAISE EXCEPTION 'quest giver not at current location'; END IF;
  END IF;
  IF item IS NOT NULL THEN
   SELECT CASE WHEN s.uses_slots THEN d.slots ELSE d.weight END INTO item_weight
     FROM cairn.slot_catalog d JOIN cairn.carry_state s ON s.id=c.id WHERE d.code=item;
   IF NOT FOUND OR qty*item_weight>(SELECT CASE WHEN uses_slots THEN 10 ELSE 8 END FROM cairn.carry_state WHERE id=c.id) THEN RAISE EXCEPTION 'unknown or oversized reward item'; END IF;
  END IF;
  INSERT INTO cairn.rewards(campaign_id,source_kind,source_key,quest_key,location_key,coins,supplies,item_code,quantity,created_version,description)
  VALUES(p_campaign,v_source_kind,v_source_key,CASE WHEN v_source_kind='quest' THEN v_source_key ELSE NULL END,CASE WHEN v_source_kind='loot' THEN pos ELSE NULL END,(p_data->>'coins')::int,(p_data->>'supplies')::int,item,qty,c.version+1,p_text)
  RETURNING to_jsonb(rewards)-'campaign_id' INTO detail;
  result:='reward_registered';
 WHEN 'loot_claim','quest_claim' THEN
  v_source_kind:=CASE WHEN p_kind='loot_claim' THEN 'loot' ELSE 'quest' END;
  SELECT * INTO r FROM cairn.rewards z WHERE z.campaign_id=p_campaign AND z.source_kind=v_source_kind AND z.source_key=v_source_key;
  IF NOT FOUND THEN RAISE EXCEPTION 'reward not found'; END IF;
  IF r.claimed_version IS NOT NULL THEN RAISE EXCEPTION 'reward already claimed'; END IF;
  IF v_source_kind='loot' THEN
   IF pos IS DISTINCT FROM r.location_key THEN RAISE EXCEPTION 'loot not at current location'; END IF;
  ELSE
   SELECT * INTO q FROM cairn.quests WHERE campaign_id=p_campaign AND key=r.quest_key;
   IF q.status IS DISTINCT FROM 'completed' THEN RAISE EXCEPTION 'quest not completed'; END IF;
   IF q.giver_key IS NOT NULL AND (pos IS NULL OR NOT EXISTS(SELECT 1 FROM cairn.npcs WHERE campaign_id=p_campaign AND key=q.giver_key AND location_key=pos)) THEN RAISE EXCEPTION 'quest giver not at current location'; END IF;
  END IF;
  add_coins:=r.coins; add_supplies:=r.supplies; item:=r.item_code; item_change:=r.quantity;
  UPDATE cairn.rewards z SET claimed_version=c.version+1 WHERE z.campaign_id=p_campaign AND z.source_kind=v_source_kind AND z.source_key=v_source_key RETURNING to_jsonb(z)-'campaign_id' INTO detail;
  result:='reward_claimed';
 END CASE;
 IF c.coins+add_coins NOT BETWEEN 0 AND 999 THEN RAISE EXCEPTION 'coin balance out of bounds'; END IF;
 IF c.supplies+add_supplies NOT BETWEEN 0 AND cairn.supply_limit(c.id) THEN RAISE EXCEPTION 'supply balance out of bounds'; END IF;
 IF item_change<>0 THEN
  SELECT quantity INTO old_qty FROM cairn.inventory WHERE campaign_id=p_campaign AND item_code=item;
  old_qty:=coalesce(old_qty,0);
  IF p_kind='sell' AND tariff='guide' AND old_qty+item_change=0 AND
    (EXISTS(SELECT FROM cairn.power_charges z WHERE z.campaign_id=c.id AND z.generation=c.hero_generation AND z.item=t.item_code)
     OR EXISTS(SELECT FROM cairn.dungeons d WHERE d.campaign_id=c.id AND d.generation=c.hero_generation
       AND ((t.item_code='torch' AND d.torch_spent>0) OR (t.item_code='kit_olkanne' AND d.oil_spent>0)))) THEN
    RAISE EXCEPTION 'only full packages may be sold'; END IF;
  IF old_qty+item_change<0 THEN RAISE EXCEPTION 'insufficient inventory quantity'; END IF;
 END IF;
 IF (item_change<>0 OR add_coins<>0 OR add_supplies<>0)
    AND NOT cairn.trade_fits(c.id,item,item_change,c.coins+add_coins,c.supplies+add_supplies) THEN
  RAISE EXCEPTION 'inventory capacity exceeded';
 END IF;
 IF item_change<>0 THEN
  IF old_qty+item_change=0 THEN DELETE FROM cairn.inventory WHERE campaign_id=p_campaign AND item_code=item;
  ELSE INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES(p_campaign,item,old_qty+item_change) ON CONFLICT(campaign_id,item_code) DO UPDATE SET quantity=excluded.quantity; END IF;
 END IF;
 -- Buying provisions on a wilderness stop is one full Supply watch.
 -- One transaction and command ID covers the trade, time and event.
 IF p_kind='buy' AND product='supplies' THEN
   SELECT * INTO village FROM cairn.expeditions
     WHERE campaign_id=c.id AND generation=c.hero_generation AND active;
   IF FOUND THEN
     SELECT * INTO STRICT traveler FROM cairn.fighters WHERE campaign_id=c.id AND generation=c.hero_generation;
     IF village.pending<>'[]'::jsonb OR village.debt>0 OR coalesce((village.course->>'done')::int,0)>0
        OR cairn.team_waiting(village.teams,c.elapsed_hours) OR traveler.pending_at IS NOT NULL
        OR traveler.foe IS NOT NULL OR traveler.unit->>'status'<>'ready'
        OR traveler.unit->>'dex'='0' OR traveler.unit->>'wil'='0' THEN
       RAISE EXCEPTION 'resolve events, finish travel and synchronize teams before village resupply'; END IF;
     wd := 1+c.elapsed_hours/24;
     phase := c.elapsed_hours/8%3;
     advance := 8;
     provision := jsonb_build_object('action','resupply','time_advanced',8,'day',wd,
       'watch',(ARRAY['morning','afternoon','night'])[phase+1],'text',left(p_text,240));
     IF phase=2 THEN
       IF village.slept_day IS DISTINCT FROM wd AND
         (traveler.last_skip IS NULL OR c.elapsed_hours+8-traveler.last_skip>=24) THEN
         SELECT item_slots-ration_slots+cairn.ration_cost(tracks_rations,c.supplies+add_supplies)
                +((c.coins+add_coins)>=100)::int+fatigue INTO STRICT used_slots FROM cairn.carry_state WHERE id=c.id;
         traveler := cairn.spell_cost(traveler,used_slots,1,c.version+1);
         PERFORM cairn.party_missed(c);
         UPDATE cairn.fighters SET unit=traveler.unit||'{"deprived":true}'::jsonb,
           needs=array_append(array_remove(needs,'sleep'),'sleep'),last_skip=c.elapsed_hours+8,
           pack_fatigue=traveler.pack_fatigue,pending_at=traveler.pending_at,
           second_pending=traveler.second_pending,third_pending=traveler.third_pending
           WHERE campaign_id=c.id AND generation=c.hero_generation;
         provision := provision||'{"missed_camp":true}'::jsonb;
       END IF;
       SELECT data INTO STRICT sky FROM cairn.weather_days WHERE campaign_id=c.id AND day=wd;
       sky := cairn.weather_result(village.season,cairn.die(6),sky->>'raw'='extreme');
       INSERT INTO cairn.weather_days(campaign_id,day,data) VALUES(c.id,wd+1,sky);
       provision := provision||jsonb_build_object('new_weather',sky);
     END IF;
     SELECT jsonb_build_array(to_jsonb(e)) INTO STRICT village.pending
       FROM cairn.wild_events e WHERE e.face=(SELECT cairn.die(6));
     UPDATE cairn.expeditions SET camp_meal=false,last_action=provision,pending=village.pending
       WHERE campaign_id=c.id AND generation=c.hero_generation;
     detail := detail||jsonb_build_object('resupply',provision||jsonb_build_object('events',village.pending));
   END IF;
 END IF;
 UPDATE cairn.campaigns SET coins=coins+add_coins,supplies=supplies+add_supplies,elapsed_hours=elapsed_hours+advance,version=version+1,updated_at=now() WHERE id=p_campaign RETURNING * INTO c;
 res:=jsonb_build_object('kind',p_kind,'text',p_text,'outcome',result,'state',to_jsonb(c),'detail',detail,'inventory',cairn.inventory_snapshot(p_campaign),'economy',cairn.economy_snapshot(p_campaign));
 INSERT INTO cairn.events(campaign_id,version,command_id,request,result) VALUES(c.id,c.version,p_command,req,res);
 RETURN res;
END $$;

CREATE OR REPLACE FUNCTION cairn.guard_light() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  kind text := NEW.request->>'kind';
  item text;
  d cairn.dungeons;
  burning boolean;
BEGIN
  IF kind='sell' THEN
    SELECT item_code INTO item FROM cairn.market_goods WHERE code=NEW.request#>>'{data,product}';
  ELSIF kind='release' OR (kind='wild_event' AND NEW.request#>>'{data,choice}'='item') THEN item := NEW.request#>>'{data,item}';
  ELSE item := NEW.request->>'item';
  END IF;
  IF item IS NULL OR item NOT IN ('torch','storm_lamp','kit_olkanne')
     OR EXISTS(SELECT 1 FROM cairn.inventory WHERE campaign_id=NEW.campaign_id AND item_code=item)
    THEN RETURN NEW; END IF;
  SELECT x.* INTO d FROM cairn.dungeons x JOIN cairn.campaigns c
    ON c.id=x.campaign_id AND c.hero_generation=x.generation WHERE c.id=NEW.campaign_id;
  IF NOT FOUND THEN RETURN NEW; END IF;
  burning := (item='torch' AND d.light='torch') OR (item='storm_lamp' AND d.light='lamp');
  IF burning AND kind<>'release' THEN
    RAISE EXCEPTION 'extinguish the current light first'; END IF;
  IF burning OR (item='torch' AND d.torch_spent>0) OR (item='kit_olkanne' AND d.oil_spent>0) THEN
    UPDATE cairn.dungeons SET
      light=CASE WHEN burning THEN 'dark' ELSE light END,
      torch_spent=CASE WHEN item='torch' THEN 0 ELSE torch_spent END,
      oil_spent=CASE WHEN item='kit_olkanne' THEN 0 ELSE oil_spent END
    WHERE campaign_id=d.campaign_id AND generation=d.generation;
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION cairn.wild_action(
  p_campaign uuid,p_expected int,p_command uuid,p_kind text,p_text text,p_data jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; f cairn.fighters; d cairn.dungeons; old_d cairn.dungeons; prior cairn.events;
  w cairn.expeditions; req jsonb; res jsonb; detail jsonb := '{}'; outcome text := p_kind;
  main_w cairn.expeditions; team jsonb; team_key text; team_mode boolean := false;
  team_hours int; main_hours int; main_supplies int; old_kind text := p_kind; available int;
  food int; roster jsonb; depart text; gear_code text; owner_key text; carrier cairn.allies;
  night_cost int := 0;
  scout boolean := false; knows_beasts boolean := false; has_foot boolean := false;
  path_aid text; easier boolean := false; path_bonus int := 0; fogger boolean := false;
  trained int := 0; sentries jsonb; valid int;
  act text; choice text; pos text; dest text; consume text; season_arg text;
  day_no int; phase int; climate jsonb; yesterday jsonb; nav int; face int; n int;
  profile jsonb; remaining int; risk int; terrain int; penalty int; delay int := 0;
  strain int := 0; occupied int; steps int; amount int; gained int; bonus int; trout_bonus int;
  eats boolean; meals int := 0; helpers int := 0;
  slept boolean; hungry boolean; foraged boolean; scar_index int; recovery jsonb; healed jsonb := '[]';
BEGIN
  IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS NULL
     OR p_text IS NULL OR NOT cairn.has_content(p_text) OR length(p_text)>4000
     OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'invalid wild command'; END IF;
  req := jsonb_build_object('api','wild_action','expected',p_expected,'kind',p_kind,'text',p_text,'data',p_data);
  SELECT * INTO c FROM cairn.campaigns WHERE id=p_campaign FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
  SELECT * INTO prior FROM cairn.events WHERE campaign_id=c.id AND command_id=p_command;
  IF FOUND THEN
    IF prior.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'command ID reused with different payload'; END IF;
    RETURN prior.result;
  END IF;
  IF c.version<>p_expected THEN RAISE EXCEPTION 'version conflict: current %',c.version USING ERRCODE='40001'; END IF;
  SELECT * INTO f FROM cairn.fighters WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF NOT FOUND OR c.lifecycle_status<>'open' OR c.health=0 OR f.unit->>'status'<>'ready'
     OR f.pending_at IS NOT NULL OR f.foe IS NOT NULL
     OR EXISTS(SELECT 1 FROM cairn.encounters WHERE campaign_id=c.id AND status='active') THEN
    RAISE EXCEPTION 'need a ready hero outside combat with no outstanding pack loss';
  END IF;

  IF f.unit->>'dex'='0' OR f.unit->>'wil'='0' THEN RAISE EXCEPTION 'need outside assistance'; END IF;
  SELECT location_key INTO pos FROM cairn.world_position WHERE campaign_id=c.id;
  IF pos IS NULL THEN RAISE EXCEPTION 'set a starting position first'; END IF;
  SELECT * INTO d FROM cairn.dungeons WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF d.active THEN RAISE EXCEPTION 'leave the dungeon first'; END IF;
  SELECT * INTO w FROM cairn.expeditions WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF p_kind IN ('team_split','team_join','team_watch','team_route','team_event') THEN
    team_key := p_data->>'team';
    IF w.active IS DISTINCT FROM true OR jsonb_typeof(p_data->'team') IS DISTINCT FROM 'string'
       OR team_key COLLATE "C" !~ '^[a-z][a-z0-9_]{0,39}$' THEN RAISE EXCEPTION 'choose an expedition team key'; END IF;
    team := w.teams->team_key;
    p_data := p_data-'team';
    IF p_kind<>'team_split' AND team IS NULL THEN RAISE EXCEPTION 'unknown expedition team'; END IF;
    IF p_kind IN ('team_watch','team_route','team_event') THEN
      -- Project the chosen team's state into the standard travel procedure.
      -- Restore the main party without charging the shared clock twice.
      team_mode := true;
      main_w := w;
      main_hours := c.elapsed_hours;
      main_supplies := c.supplies;
      c.elapsed_hours := (team->>'hour')::int;
      IF p_kind='team_watch' AND c.elapsed_hours+8<>main_hours THEN
        RAISE EXCEPTION 'the main party must complete this watch first'; END IF;
      p_kind := CASE p_kind WHEN 'team_watch' THEN 'watch' WHEN 'team_route' THEN 'route' ELSE 'wild_event' END;
      IF p_data ? 'ride' THEN RAISE EXCEPTION 'no hero-only mount bonus on detached route'; END IF;
      c.supplies := (team->>'supplies')::int;
      pos := team->>'position';
      roster := team->'members';
      w.course := nullif(team->'course','null'::jsonb);
      w.pending := team->'pending';
      w.lost := (team->>'lost')::boolean;
      w.debt := (team->>'debt')::int;
      w.slept_day := (team->>'slept_day')::int;
      w.camp_meal := false;
      w.last_action := team->'last_action';
      w.last_resolution := team->'last_resolution';
    END IF;
  END IF;
  IF NOT team_mode AND p_kind IN ('watch','team_split') AND cairn.team_waiting(w.teams,c.elapsed_hours) THEN
    RAISE EXCEPTION 'resolve team watches and events first'; END IF;
  day_no := 1+c.elapsed_hours/24;
  phase := c.elapsed_hours/8%3;
  IF p_kind='wilderness' THEN
    season_arg := p_data->>'season';
    IF w.active OR p_data-'season'<>'{}'::jsonb OR season_arg IS NULL
       OR season_arg NOT IN ('spring','summer','fall','winter') THEN
      RAISE EXCEPTION 'expected a season outside an active expedition';
    END IF;
    INSERT INTO cairn.expeditions(campaign_id,generation,season) VALUES(c.id,c.hero_generation,season_arg)
      ON CONFLICT(campaign_id,generation) DO UPDATE SET active=true,season=excluded.season,
        last_action=NULL,last_resolution=NULL RETURNING * INTO w;
    -- A regular camp before entry may already have covered daytime sleep.
    IF phase>0 AND EXISTS(SELECT FROM cairn.events e WHERE e.campaign_id=c.id AND e.request->>'kind'='camp'
       AND e.request->>'api'='pack_action' AND (e.result#>>'{state,hero_generation}')::int=c.hero_generation
       AND (e.result#>>'{state,elapsed_hours}')::int BETWEEN 8+24*(day_no-1) AND c.elapsed_hours) THEN
      w.slept_day := day_no;
    END IF;
    IF d.campaign_id IS NULL THEN
      INSERT INTO cairn.dungeons(campaign_id,generation,room,active)
        VALUES(c.id,c.hero_generation,'Wildnis',false) RETURNING * INTO d;
    END IF;
  ELSIF w.active IS DISTINCT FROM true THEN RAISE EXCEPTION 'start wilderness first';
  END IF;
  old_d := d;
  IF w.pending<>'[]'::jsonb AND p_kind<>'wild_event' THEN RAISE EXCEPTION 'resolve wilderness events first'; END IF;
  IF w.debt>0 AND p_kind NOT IN ('wild_event','wild_light','watch') THEN
    RAISE EXCEPTION 'an extra watch is due'; END IF;
  SELECT data INTO climate FROM cairn.weather_days WHERE campaign_id=c.id AND day=day_no;
  IF climate IS NULL AND p_kind<>'wilderness' THEN RAISE EXCEPTION 'missing day weather'; END IF;
  IF climate IS NOT NULL AND climate->>'season'<>w.season THEN RAISE EXCEPTION 'weather already set for this day'; END IF;
  CASE p_kind
    WHEN 'wilderness' THEN
      detail := jsonb_build_object('place',pos);
    WHEN 'team_split' THEN
      roster := p_data->'members';
      IF team IS NOT NULL OR coalesce((w.course->>'done')::int,0)>0 OR
         p_data-ARRAY['members','supplies']<>'{}'::jsonb OR jsonb_typeof(roster) IS DISTINCT FROM 'array'
         OR jsonb_typeof(p_data->'supplies') IS DISTINCT FROM 'number' OR p_data->>'supplies' !~ '^[0-9]{1,2}$' THEN
        RAISE EXCEPTION 'split only at a point with new key, members and supplies'; END IF;
      IF roster='[]'::jsonb OR EXISTS(SELECT FROM jsonb_array_elements(roster) x WHERE jsonb_typeof(x)<>'string')
        THEN RAISE EXCEPTION 'name at least one member'; END IF;
      food := (p_data->>'supplies')::int;
      SELECT count(*),coalesce(sum(greatest(0,a.capacity-cairn.ally_load(a))),0)
         INTO helpers,available FROM cairn.allies a
        WHERE a.campaign_id=c.id AND a.generation=c.hero_generation AND roster ? a.key
          AND cairn.ally_available(a,c.elapsed_hours) AND a.role NOT IN ('ghost_pet','glowsnail')
          AND NOT (a.role='donkey' AND coalesce(a.profile->>'origin','')='4' AND a.capacity=2);
      IF helpers<>jsonb_array_length(roster) OR food>least(c.supplies,3*available) THEN
        RAISE EXCEPTION 'duplicate, unavailable or overloaded team member'; END IF;
      UPDATE cairn.allies a SET unit=a.unit||'{"status":"away"}'::jsonb
        WHERE a.campaign_id=c.id AND a.generation=c.hero_generation AND roster ? a.key;
      c.supplies := c.supplies-food;
      team := jsonb_build_object('members',roster,'position',pos,'hour',c.elapsed_hours,'supplies',food,
        'debt',0,'lost',false,'pending','[]'::jsonb,'slept_day',w.slept_day,'course',NULL);
      w.teams := w.teams||jsonb_build_object(team_key,team);
      detail := team||jsonb_build_object('team',team_key);
    WHEN 'team_join' THEN
      IF p_data-'leave'<>'{}'::jsonb OR (p_data ? 'leave' AND
        (jsonb_typeof(p_data->'leave')<>'number' OR p_data->>'leave' !~ '^[0-9]{1,3}$'))
        OR team->>'position'<>pos OR (team->>'hour')::int<>c.elapsed_hours
        OR team->'pending'<>'[]'::jsonb OR team->>'debt'<>'0'
        OR coalesce((team#>>'{course,done}')::int,0)>0 OR coalesce((w.course->>'done')::int,0)>0 THEN
        RAISE EXCEPTION 'reunite only at the same point and hour after resolving events'; END IF;
      food := (team->>'supplies')::int;
      amount := coalesce((p_data->>'leave')::int,0);
      IF amount>food OR food-amount>cairn.supply_room(c.id) THEN RAISE EXCEPTION 'decide how many meals to leave'; END IF;
      c.supplies := c.supplies+food-amount;
      UPDATE cairn.allies a SET unit=a.unit||'{"status":"ready"}'::jsonb
        WHERE a.campaign_id=c.id AND a.generation=c.hero_generation AND team->'members' ? a.key
          AND a.unit->>'status'='away';
      detail := jsonb_build_object('team',team_key,'members',team->'members','returned',food-amount,'left',amount);
      w.teams := w.teams-team_key;
    WHEN 'end_wild' THEN
      IF w.teams<>'{}'::jsonb THEN RAISE EXCEPTION 'reunite separated teams first'; END IF;
      IF p_data<>'{}'::jsonb OR coalesce((w.course->>'done')::int,0)>0 THEN
        RAISE EXCEPTION 'finish the journey before leaving the wilderness';
      END IF;
      IF d.light<>'dark' THEN d := cairn.dungeon_light(d,'dark'); END IF;
      w.course := NULL;
      w.active := false;
      w.camp_meal := false;
    WHEN 'wild_light' THEN
      IF p_data-'source'<>'{}'::jsonb THEN RAISE EXCEPTION 'expected a light source'; END IF;
      d := cairn.dungeon_light(d,p_data->>'source');
    WHEN 'route' THEN
      dest := p_data->>'to';
      IF coalesce((w.course->>'done')::int,0)>0 OR jsonb_typeof(p_data->'to') IS DISTINCT FROM 'string'
         OR dest=pos OR NOT EXISTS(SELECT FROM cairn.location_links WHERE campaign_id=c.id
            AND pos IN (a,b) AND dest IN (a,b))
         OR (p_data ? 'risk_delta' AND (jsonb_typeof(p_data->'risk_delta')<>'number' OR p_data->>'risk_delta' !~ '^-?[0-3]$'))
         OR (p_data ? 'speed' AND (jsonb_typeof(p_data->'speed')<>'number' OR p_data->>'speed' !~ '^-?[0-3]$')) THEN
        RAISE EXCEPTION 'expected a connected destination, valid modifiers and no ongoing journey';
      END IF;
      profile := cairn.route_stats(p_data-ARRAY['to','risk_delta','speed','ride','beast_land','metal_foot','aid']);
      IF NOT team_mode THEN
        SELECT coalesce(bool_or(o.data->>'id'='7' AND o.data#>>'{stories,0,face}'='6'),false),
          coalesce(bool_or(o.data->>'id'='3' AND o.data#>>'{stories,1,face}'='4'),false),
          coalesce(bool_or(o.data->>'id'='2' AND o.data#>>'{stories,0,face}'='2'),false)
          INTO scout,knows_beasts,has_foot FROM cairn.character_origins o
          WHERE o.campaign_id=c.id AND o.generation=c.hero_generation AND o.confirmed;
      END IF;
      -- A scout is always present. The two situational gifts need the
      -- Warden's confirmation of the terrain, as well as a matching roll.
      IF scout THEN
        path_bonus := 1;
        profile := profile||'{"scouting":true}'::jsonb;
      END IF;
      IF p_data ? 'beast_land' THEN
        IF NOT knows_beasts OR p_data->'beast_land'<>'true'::jsonb THEN
          RAISE EXCEPTION 'this gift requires land dominated by the beasts of your specialty'; END IF;
        path_bonus := path_bonus+1;
      END IF;
      IF p_data ? 'metal_foot' THEN
        IF NOT has_foot OR p_data->'metal_foot'<>'true'::jsonb OR profile->>'terrain'<>'tough' THEN
          RAISE EXCEPTION 'confirm suitable tough terrain for the metal foot'; END IF;
        easier := true;
      END IF;
      IF p_data ? 'aid' THEN
        path_aid := p_data->>'aid';
        IF jsonb_typeof(p_data->'aid')<>'string' OR path_aid NOT IN
              ('kit_kompass','kit_reisekarte','kit_dorn_und_schnur','kit_stachelstiefel')
           OR (NOT team_mode AND NOT EXISTS(SELECT FROM cairn.inventory
              WHERE campaign_id=c.id AND item_code=path_aid))
           OR (team_mode AND NOT EXISTS(SELECT FROM cairn.allies a WHERE a.campaign_id=c.id
              AND a.generation=c.hero_generation AND roster ? a.key AND a.cargo ? path_aid)) THEN
          RAISE EXCEPTION 'confirm one applicable route aid held by this group'; END IF;
        IF path_aid='kit_dorn_und_schnur' THEN
          IF easier OR profile->>'terrain'='easy' OR p_data ? 'ride' THEN
            RAISE EXCEPTION 'use a single means of easing difficult terrain'; END IF;
          easier := true;
        ELSE
          path_bonus := path_bonus+1;
          IF path_aid='kit_stachelstiefel' THEN
            IF p_data ? 'ride' THEN RAISE EXCEPTION 'spiked boots are for travel on foot'; END IF;
            profile := profile||jsonb_build_object('base',(profile->>'base')::int+1);
          END IF;
        END IF;
      END IF;
      IF easier THEN
        profile := profile||jsonb_build_object('base',(profile->>'base')::int-1,
            'terrain_rank',(profile->>'terrain_rank')::int-1);
      END IF;
      IF p_data ? 'ride' THEN
        fogger := cairn.can_ride(c,6);
        IF p_data->'ride' IS DISTINCT FROM '"horse"'::jsonb OR NOT (fogger OR cairn.can_ride(c,2)) THEN
          RAISE EXCEPTION 'ride an available Blacklegged Dandy or Stray Fogger'; END IF;
        IF fogger THEN
          profile := profile||jsonb_build_object('base',greatest(1,(profile->>'base')::int-1),'fogger',true);
        ELSIF (profile->>'terrain_rank')::int>0 THEN
          profile := profile||jsonb_build_object('base',(profile->>'base')::int-1,
            'terrain_rank',(profile->>'terrain_rank')::int-1,'riding_bonus',1);
        END IF;
      END IF;
      risk := greatest(0,least(6,(profile->>'risk')::int+coalesce((p_data->>'risk_delta')::int,0)-path_bonus));
      remaining := greatest(1,(profile->>'base')::int-coalesce((p_data->>'speed')::int,0));
      w.course := p_data||profile||jsonb_build_object('from',pos,'remaining',remaining,'risk',risk,'navigation_bonus',path_bonus,
        'done',0,'paid_day',0,'paid_terrain',0);
      detail := w.course;
    WHEN 'watch' THEN
      act := p_data->>'action';
      IF act IS NULL OR act NOT IN ('travel','orient','explore','supply','camp','delay')
         OR (w.debt>0)<>(act='delay') THEN RAISE EXCEPTION 'check the watch action and outstanding delay'; END IF;
      detail := jsonb_build_object('action',act,'watch',(ARRAY['morning','afternoon','night'])[phase+1],
         'day',day_no,'weather',climate->>'weather','time_advanced',8);
      -- Extra food is still on the ground until the next watch starts.
      foraged := w.camp_meal AND p_data->'foraged' IS NOT DISTINCT FROM 'true'::jsonb;
      w.camp_meal := false;
      CASE act
        WHEN 'travel' THEN
          IF w.course IS NULL OR w.lost OR (climate->>'blocked')::boolean OR p_data-ARRAY['action','weather','night_delay']<>'{}'::jsonb
             OR (p_data ? 'night_delay' AND (phase<>2 OR jsonb_typeof(p_data->'night_delay')<>'number'
                OR p_data->>'night_delay' !~ '^[0-2]$')) THEN
            RAISE EXCEPTION 'check route, weather and orientation'; END IF;
          IF (w.course->>'paid_day')::int<>day_no AND (climate->>'choice')::boolean THEN
            choice := p_data->>'weather';
            IF choice IS NULL OR choice NOT IN ('delay','fatigue') THEN
              RAISE EXCEPTION 'ask the player to choose weather delay or fatigue'; END IF;
          ELSIF p_data ? 'weather' THEN RAISE EXCEPTION 'no weather choice due'; END IF;
          IF (w.course->>'paid_day')::int<>day_no THEN
            delay := (climate->>'delay')::int+coalesce((choice='delay')::int,0);
            strain := (climate->>'fatigue')::int+coalesce((choice='fatigue')::int,0);
          END IF;
          terrain := least(2-(w.course->>'terrain_rank')::int,
            (climate->>'terrain_step')::int+CASE WHEN team_mode THEN coalesce((team->>'tired')::boolean,false)::int
              ELSE ('sleep'=ANY(f.needs))::int END);
          IF phase=2 THEN
            -- Half speed even on a journey made exclusively at night.
            -- One watch buys half a step, the next completes the step.
            night_cost := coalesce((p_data->>'night_delay')::int,
                CASE WHEN w.course->>'half_step'='true' THEN 0 ELSE 1 END);
            w.course := w.course||jsonb_build_object('half_step',night_cost=1);
          END IF;
          penalty := greatest(0,terrain-(w.course->>'paid_terrain')::int);
          remaining := (w.course->>'remaining')::int+delay+penalty+night_cost-1;
          -- Weather can change after the route has been planned.
          IF NOT team_mode AND climate->>'weather' IN ('inclement','extreme') AND EXISTS(
              SELECT FROM cairn.learned l WHERE l.campaign_id=c.id AND l.generation=c.hero_generation
                AND l.key='storm_navigation') THEN
            trained := 1;
          END IF;
          risk := greatest(0,(w.course->>'risk')::int-trained);
          detail := detail||jsonb_build_object('storm_navigation',trained);
          nav := cairn.die(6);
          w.lost := nav<=risk;
          w.course := w.course||jsonb_build_object('done',(w.course->>'done')::int+1,
            'remaining',remaining,'paid_day',day_no,'paid_terrain',(w.course->>'paid_terrain')::int+penalty);
          detail := detail||jsonb_build_object('roll',nav,'risk',risk,'lost',w.lost,'weather_delay',delay,
            'weather_fatigue',strain,'terrain_delay',penalty,'night_delay',night_cost,'remaining',remaining);
          IF w.lost THEN outcome := 'lost'; ELSE outcome := 'travel'; END IF;
        WHEN 'delay','orient','explore' THEN
          IF p_data-'action'<>'{}'::jsonb OR (act='orient' AND NOT w.lost) THEN
            RAISE EXCEPTION 'unexpected fields or already oriented'; END IF;
          IF act='delay' THEN w.debt := w.debt-1;
          ELSIF act='orient' THEN w.lost := false; END IF;
          outcome := act;
        WHEN 'supply' THEN
          IF p_data-ARRAY['action','boost','cold_water','helpers']<>'{}'::jsonb
             OR (p_data ? 'cold_water' AND jsonb_typeof(p_data->'cold_water')<>'boolean')
             OR (p_data ? 'boost' AND (jsonb_typeof(p_data->'boost')<>'number' OR p_data->>'boost' !~ '^[0-4]$')) THEN
            RAISE EXCEPTION 'expected up to four additional supply steps and optional cold_water boolean'; END IF;
          IF team_mode THEN
            IF p_data-ARRAY['action','boost']<>'{}'::jsonb THEN RAISE EXCEPTION 'forage with the detached party only'; END IF;
            SELECT count(*) INTO helpers FROM cairn.allies a
              WHERE a.campaign_id=c.id AND a.generation=c.hero_generation AND roster ? a.key
                AND a.kind='hireling' AND a.paid_until>c.elapsed_hours AND NOT a.unit ? 'fatigue'
                AND a.unit->>'hungry' IS DISTINCT FROM 'true';
            IF helpers=0 THEN RAISE EXCEPTION 'need at least one active hireling to forage'; END IF;
            helpers := helpers-1;
            bonus := 0;
            trout_bonus := 0;
          ELSE
          SELECT EXISTS(SELECT FROM cairn.character_origins o
            WHERE o.campaign_id=c.id AND o.generation=c.hero_generation AND o.confirmed
              AND (o.data->>'id',o.data#>>'{stories,0,face}') IN (('7','3'),('15','1')))::int INTO bonus;
          -- Troutmaster applies only beside cold fresh water and belongs to this hero.
          SELECT EXISTS(SELECT FROM cairn.learned l WHERE p_data->'cold_water'='true'::jsonb
            AND l.campaign_id=c.id AND l.generation=c.hero_generation AND l.key='troutmaster')::int
            INTO trout_bonus;
          IF p_data ? 'helpers' THEN helpers := cairn.party_list(c.id,p_data->'helpers','supply'); END IF;
          END IF;
          steps := least(4,bonus+trout_bonus+helpers+coalesce((p_data->>'boost')::int,0));
          amount := cairn.die(4+steps*2);
          IF team_mode THEN
            SELECT 3*coalesce(sum(greatest(0,a.capacity-cairn.ally_load(a))),0)
              INTO available FROM cairn.allies a
              WHERE a.campaign_id=c.id AND a.generation=c.hero_generation AND roster ? a.key;
            gained := least(3*amount,greatest(0,available-c.supplies));
          ELSE
            gained := least(3*amount,cairn.supply_room(c.id));
          END IF;
          w.camp_meal := gained<3*amount;
          c.supplies := c.supplies+gained;
          detail := detail||jsonb_build_object('die',4+steps*2,'background_bonus',bonus,
            'trout_bonus',trout_bonus,'helpers',helpers,'bundles',amount,
            'gained',gained,'left_behind',3*amount-gained);
          outcome := 'supplied';
        WHEN 'camp' THEN
          IF p_data ? 'lookouts' THEN
            sentries := p_data->'lookouts';
            IF jsonb_typeof(sentries)<>'array' OR EXISTS(
                SELECT FROM jsonb_array_elements(sentries) x WHERE jsonb_typeof(x)<>'string')
              THEN RAISE EXCEPTION 'give lookout keys in order, or [] if unguarded'; END IF;
            SELECT count(*) INTO valid FROM cairn.allies a
              WHERE a.campaign_id=c.id AND a.generation=c.hero_generation
                AND sentries ? a.key AND a.kind IN ('hireling','companion')
                AND (a.paid_until IS NULL OR a.paid_until>c.elapsed_hours)
                AND a.unit->>'hungry' IS DISTINCT FROM 'true' AND NOT a.unit ? 'fatigue'
                AND CASE WHEN team_mode THEN roster ? a.key ELSE a.unit->>'status'='ready' END;
            IF valid+(NOT team_mode AND sentries ? '@')::int<>jsonb_array_length(sentries)
               THEN RAISE EXCEPTION 'choose separate, available lookouts in this group'; END IF;
            detail := detail||jsonb_build_object('lookouts',sentries,'unguarded',sentries='[]'::jsonb);
            p_data := p_data-'lookouts';
          END IF;
          IF p_data-ARRAY['action','sleep','hungry','foraged','feed']<>'{}'::jsonb
             OR jsonb_typeof(p_data->'sleep') IS DISTINCT FROM 'boolean'
             OR (p_data ? 'foraged' AND NOT foraged)
             OR (p_data ? 'hungry' AND jsonb_typeof(p_data->'hungry')<>'boolean') THEN
            RAISE EXCEPTION 'confirm actual sleep and any lack of food'; END IF;
          IF team_mode THEN
            IF p_data-ARRAY['action','feed','sleep']<>'{}'::jsonb OR jsonb_typeof(p_data->'feed') IS DISTINCT FROM 'array'
               OR EXISTS(SELECT FROM jsonb_array_elements(p_data->'feed') x WHERE jsonb_typeof(x)<>'string') THEN
              RAISE EXCEPTION 'choose a detached camp feed list and actual sleep'; END IF;
            slept := (p_data->>'sleep')::boolean;
            SELECT count(*) INTO meals FROM cairn.allies a
              WHERE a.campaign_id=c.id AND a.generation=c.hero_generation AND roster ? a.key
                AND a.kind IN ('hireling','mount') AND p_data->'feed' ? a.key;
            IF meals<>jsonb_array_length(p_data->'feed') OR meals>c.supplies THEN
              RAISE EXCEPTION 'check recipients and remaining team supplies'; END IF;
            UPDATE cairn.allies a SET unit=CASE WHEN NOT (p_data->'feed' ? a.key) THEN a.unit||'{"hungry":true}'::jsonb
              WHEN slept THEN a.unit-ARRAY['hungry','fatigue'] ELSE a.unit-'hungry' END
              WHERE a.campaign_id=c.id AND a.generation=c.hero_generation AND roster ? a.key
                AND a.kind IN ('hireling','mount');
            IF slept THEN
              w.slept_day := day_no;
              team := team||'{"tired":false}'::jsonb;
            END IF;
            c.supplies := c.supplies-meals;
            detail := detail||jsonb_build_object('fed',p_data->'feed','supplies_used',meals,'slept',slept);
          ELSE
          eats := cairn.needs_meal(c.id);
          IF NOT eats AND (foraged OR p_data->>'hungry'='true') THEN RAISE EXCEPTION 'this hero needs no meal'; END IF;
          meals := cairn.party_camp(c,p_data->'feed',(p_data->>'sleep')::boolean);
          IF p_data ? 'feed' THEN
            c.supplies := c.supplies-meals;
            detail := detail||jsonb_build_object('fed',p_data->'feed','party_meals',meals);
          END IF;
          slept := (p_data->>'sleep')::boolean;
          hungry := coalesce((p_data->>'hungry')::boolean,false);
          IF hungry<>(eats AND c.supplies=0 AND NOT foraged) THEN RAISE EXCEPTION 'use a ration or confirm an empty pack'; END IF;
          IF hungry THEN
            IF NOT 'food'=ANY(f.needs) THEN f.needs := array_append(f.needs,'food'); END IF;
          ELSE
            IF eats AND NOT foraged THEN c.supplies := c.supplies-1; END IF;
            f.needs := array_remove(f.needs,'food');
          END IF;
          IF slept THEN
            w.slept_day := day_no;
            c.fatigue := 0;
            c.effort_remainder := 0;
            f.needs := array_remove(f.needs,'sleep');
            FOR scar_index IN SELECT ord::int FROM jsonb_array_elements(f.unit->'scars') WITH ORDINALITY AS x(s,ord)
              WHERE s->>'number'='3' AND s->>'pending'='true' ORDER BY ord
            LOOP
              recovery := cairn.heal_scar(f.unit,scar_index);
              f.unit := recovery->'unit';
              healed := healed||jsonb_build_array(recovery-'unit');
            END LOOP;
            IF cardinality(f.needs)=0 AND NOT EXISTS(SELECT FROM jsonb_array_elements(f.unit->'scars') s
               WHERE s->>'number' IN ('3','11') AND s->>'pending'='true') THEN f.pack_fatigue := 0; END IF;
          END IF;
          detail := detail||jsonb_build_object('supplies_used',(eats AND NOT hungry AND NOT foraged)::int+meals,'foraged',foraged,'slept',slept,'healed',healed);
          END IF;
          outcome := CASE WHEN slept THEN 'slept' ELSE 'interrupted' END;
      END CASE;
      IF act IN ('travel','orient') AND NOT w.lost AND (w.course->>'remaining')::int=0 THEN
        IF NOT team_mode THEN
          UPDATE cairn.world_position SET location_key=w.course->>'to' WHERE campaign_id=c.id;
        END IF;
        detail := detail||jsonb_build_object('arrived',w.course->>'to','from',pos);
        IF team_mode THEN pos := w.course->>'to'; END IF;
        w.course := NULL;
        outcome := 'arrived';
      END IF;
      IF phase=2 THEN
        IF team_mode THEN
          IF w.slept_day IS DISTINCT FROM day_no THEN
            team := team||'{"tired":true}'::jsonb;
            strain := strain+1;
            detail := detail||'{"missed_camp":true}'::jsonb;
          END IF;
        ELSIF w.slept_day IS DISTINCT FROM day_no AND (f.last_skip IS NULL OR c.elapsed_hours+8-f.last_skip>=24) THEN
          IF NOT 'sleep'=ANY(f.needs) THEN f.needs := array_append(f.needs,'sleep'); END IF;
          PERFORM cairn.party_missed(c);
          strain := strain+1;
          f.last_skip := c.elapsed_hours+8;
          detail := detail||'{"missed_camp":true}'::jsonb;
        END IF;
        day_no := day_no+1;
        IF NOT team_mode THEN climate := NULL; END IF;
      END IF;
      c.elapsed_hours := c.elapsed_hours+8;
      FOR i IN 1..(CASE WHEN phase=2 AND act='travel' THEN 2 ELSE 1 END) LOOP
        n := cairn.die(6);
        SELECT w.pending||jsonb_build_array(to_jsonb(e)) INTO w.pending FROM cairn.wild_events e WHERE e.face=n;
      END LOOP;
      detail := detail||jsonb_build_object('events',w.pending,'fatigue_cost',strain);
      w.last_action := (detail-'events')||jsonb_build_object('text',left(p_text,240));
    WHEN 'wild_event' THEN
      IF w.pending='[]'::jsonb THEN RAISE EXCEPTION 'no wilderness event'; END IF;
      face := (w.pending#>>'{0,face}')::int;
      w.pending := w.pending-0;
      detail := jsonb_build_object('face',face);
      CASE face
        WHEN 1 THEN
          IF p_data-ARRAY['reaction','encounters']<>'{}'::jsonb
             OR (p_data ? 'reaction' AND jsonb_typeof(p_data->'reaction')<>'boolean') THEN
            RAISE EXCEPTION 'invalid encounter options'; END IF;
          IF p_data ? 'encounters' THEN
            IF jsonb_typeof(p_data->'encounters')<>'array' THEN RAISE EXCEPTION 'expected six local encounters'; END IF;
            IF jsonb_array_length(p_data->'encounters')<>6 OR EXISTS(
               SELECT FROM jsonb_array_elements(p_data->'encounters') x WHERE jsonb_typeof(x)<>'string'
                 OR NOT cairn.has_content(x#>>'{}') OR length(x#>>'{}')>160) THEN
              RAISE EXCEPTION 'supply six short encounter entries'; END IF;
            n := cairn.die(6);
            detail := detail||jsonb_build_object('encounter_roll',n,'encounter',p_data->'encounters'->(n-1));
          END IF;
          IF p_data->>'reaction'='true' THEN
            detail := detail||jsonb_build_object('reaction',cairn.dungeon_reaction());
          END IF;

        WHEN 2,3,6 THEN
          IF p_data<>'{}'::jsonb THEN RAISE EXCEPTION 'record the change, clue or discovery as text'; END IF;
        WHEN 4,5 THEN
          choice := p_data->>'choice';
          IF face=4 AND choice='item' THEN
            gear_code := p_data->>'item';
            IF jsonb_typeof(p_data->'item') IS DISTINCT FROM 'string' OR p_data-ARRAY['choice','item','owner']<>'{}'::jsonb
              THEN RAISE EXCEPTION 'choose one held, unequipped item'; END IF;
            IF team_mode THEN
              owner_key := p_data->>'owner';
              SELECT * INTO carrier FROM cairn.allies a WHERE a.campaign_id=c.id AND a.generation=c.hero_generation
                AND roster ? a.key AND a.key=owner_key AND a.cargo ? gear_code;
              IF NOT FOUND THEN RAISE EXCEPTION 'choose one item of detached cargo and its owner'; END IF;
              amount := (carrier.cargo->>gear_code)::int;
              UPDATE cairn.allies SET cargo=CASE WHEN amount=1 THEN cargo-gear_code
                ELSE jsonb_set(cargo,ARRAY[gear_code],to_jsonb(amount-1)) END
                WHERE campaign_id=c.id AND generation=c.hero_generation AND key=owner_key;
            ELSE
              IF p_data ? 'owner' OR EXISTS(SELECT FROM cairn.character_origins o CROSS JOIN LATERAL
                  jsonb_array_elements(o.data->'kit') k WHERE o.campaign_id=c.id AND o.generation=c.hero_generation
                  AND o.confirmed AND k ? 'bound' AND k->>'code'=gear_code) THEN
                RAISE EXCEPTION 'choose an unbound held item'; END IF;
              DELETE FROM cairn.inventory WHERE campaign_id=c.id AND item_code=gear_code AND quantity=1;
              IF NOT FOUND THEN
                UPDATE cairn.inventory SET quantity=quantity-1 WHERE campaign_id=c.id AND item_code=gear_code AND quantity>1;
                IF NOT FOUND THEN RAISE EXCEPTION 'no such item'; END IF;
              END IF;
              PERFORM cairn.loadout(c.id,f.unit->'gear');
            END IF;
            detail := detail||p_data;
          ELSE
          IF p_data-'choice'<>'{}'::jsonb OR choice IS NULL OR choice NOT IN ('delay','fatigue','ration')
             OR (choice='ration' AND (face<>4 OR c.supplies<1)) THEN
            RAISE EXCEPTION 'ask the player to choose a valid cost'; END IF;
          IF choice='delay' THEN w.debt := w.debt+1;
          ELSIF choice='fatigue' THEN strain := 1;
          ELSE c.supplies := c.supplies-1; END IF;
          detail := detail||jsonb_build_object('choice',choice);
          END IF;
      END CASE;
      w.last_resolution := detail||jsonb_build_object('text',left(p_text,400));
    ELSE RAISE EXCEPTION 'unknown wilderness action';
  END CASE;
  IF team_mode THEN
    IF strain>0 THEN
      UPDATE cairn.allies a SET unit=a.unit||
        jsonb_build_object('fatigue',least(10,coalesce((a.unit->>'fatigue')::int,0)+strain))||
        CASE WHEN cairn.ally_load(a)+strain>=10 THEN '{"hp":0}'::jsonb ELSE '{}'::jsonb END
        WHERE a.campaign_id=c.id AND a.generation=c.hero_generation AND roster ? a.key AND a.kind='hireling';
    END IF;
    team := team||jsonb_build_object('hour',c.elapsed_hours,'position',pos,'supplies',c.supplies,
      'course',w.course,'pending',w.pending,'lost',w.lost,'debt',w.debt,'slept_day',w.slept_day,
      'last_action',w.last_action,'last_resolution',w.last_resolution);
    detail := detail||jsonb_build_object('team',team_key,'shared_time_advanced',0);
    w := main_w;
    w.teams := w.teams||jsonb_build_object(team_key,team);
    p_kind := old_kind;
    c.elapsed_hours := main_hours;
    c.supplies := main_supplies;
    strain := 0;
  END IF;
  IF climate IS NULL THEN
    SELECT data INTO yesterday FROM cairn.weather_days WHERE campaign_id=c.id AND day=day_no-1;
    climate := cairn.weather_result(w.season,cairn.die(6),coalesce(yesterday->>'raw'='extreme',false));
    INSERT INTO cairn.weather_days(campaign_id,day,data) VALUES(c.id,day_no,climate);
    detail := detail||jsonb_build_object('new_weather',climate);
  END IF;
  -- Still under the action lock, before persisting d or reading the new stock.
  IF old_d.light='torch' AND old_d.torch_spent=3 AND d.light='dark' THEN
    consume := 'torch';
  ELSIF old_d.light='dark' AND old_d.oil_spent=5 AND d.light='lamp' THEN
    consume := 'kit_olkanne';
  END IF;
  IF consume IS NOT NULL THEN
    UPDATE cairn.inventory SET quantity=quantity-1
      WHERE campaign_id=d.campaign_id AND item_code=consume AND quantity>1;
    IF NOT FOUND THEN
      DELETE FROM cairn.inventory WHERE campaign_id=d.campaign_id AND item_code=consume;
      IF NOT FOUND THEN RAISE EXCEPTION 'missing fuel'; END IF;
    END IF;
  END IF;

  IF old_d.light<>d.light THEN
    UPDATE cairn.dungeons SET light=d.light,torch_spent=d.torch_spent,oil_spent=d.oil_spent
      WHERE campaign_id=c.id AND generation=c.hero_generation;
    detail := detail||jsonb_build_object('light',cairn.light_info(d));
  END IF;
  IF strain>0 THEN
    SELECT item_slots-ration_slots+cairn.ration_cost(tracks_rations,c.supplies)+coin_slots+f.pack_fatigue
      INTO STRICT occupied FROM cairn.carry_state WHERE id=c.id;
    f := cairn.spell_cost(f,occupied,strain,c.version+1);
  END IF;
  f.unit := f.unit||jsonb_build_object('deprived',cardinality(f.needs)>0 OR EXISTS(
     SELECT FROM jsonb_array_elements(f.unit->'scars') s WHERE s->>'number' IN ('3','11') AND s->>'pending'='true'));
  UPDATE cairn.fighters SET unit=f.unit,pack_fatigue=f.pack_fatigue,needs=f.needs,last_skip=f.last_skip,
    pending_at=f.pending_at,second_pending=f.second_pending,third_pending=f.third_pending
    WHERE campaign_id=c.id AND generation=c.hero_generation;
  UPDATE cairn.expeditions SET teams=w.teams,active=w.active,course=w.course,camp_meal=w.camp_meal,lost=w.lost,debt=w.debt,slept_day=w.slept_day,
    last_action=w.last_action,last_resolution=w.last_resolution,pending=w.pending
    WHERE campaign_id=c.id AND generation=c.hero_generation;
  UPDATE cairn.campaigns SET version=version+1,supplies=c.supplies,elapsed_hours=c.elapsed_hours,
    fatigue=c.fatigue,effort_remainder=c.effort_remainder,
    scene=CASE WHEN p_kind IN ('wilderness','end_wild','wild_event') THEN p_text ELSE scene END
    WHERE id=c.id RETURNING * INTO c;
  res := jsonb_build_object('kind',p_kind,'text',p_text,'outcome',outcome,'detail',detail,'state',to_jsonb(c));
  INSERT INTO cairn.events(campaign_id,version,command_id,request,result)
    VALUES(c.id,c.version,p_command,req,res);
  RETURN res;
END $$;

CREATE OR REPLACE FUNCTION cairn.play_help(topic text) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
  SELECT CASE topic
  WHEN 'herkunft' THEN
   'Erst die Stufe klären (Hilfe schwierigkeit), dann Titel, Szene und Hintergrund absprechen. SELECT id,de,name,intro FROM cairn.backgrounds ORDER BY id; '
   'abenteuer bei Version -1 mit {"name":"Titel","background":6,"difficulty":"STUFE"} (leicht, mittel oder hart) oder background "random" für W20, optional hero. '
   'Im Solospiel gilt die Figur als jüngste, sonst bei Bedarf youngest false. Bei frisch gewürfeltem Nachfolger origin {"background":6}. '
   'Bei origin.pending immer turn.next folgen. Vor finish nur die gespeicherte Szene wiedergeben. Keine neuen Details oder Folgen ergänzen. Zeige 3W6-Werte, HP, Geschichten, Bindungen, Omen und Gepäck. omen ist öffentlich. Nur ein vorhandenes secret_omen bleibt privat. '
   'Nur der Spieler entscheidet. choose {"index":1,"answer":"Ratten"} für die nächste offene Frage. '
   'Bei market SELECT * FROM cairn.creation_market; exact20 genau 20 Gold, one20 ein Stück bis 20 Gold. '
   'Maximal 10 gleiche Stücke. market {"items":["tent"]} nur bei entsprechender Wahl. Kein Gold abziehen. '
   'Vor finish einmaligen swap anbieten. Namen aus names vorschlagen. Freie Namen sind erlaubt. '
   'finish {"hero":"Seed"} aktiviert Kampf und Gepäck. Bei Bedarf zusätzlich "leave":[1,3] für gewählte kit-Nummern ohne bound. '
   'Über 10 Plätze verboten, bei 10 sinkt HP auf 0. Bis drei Rationen belegen einen Platz. Ausrüstung danach mit equip anlegen. '
   'SELECT cairn.character_sheet(''ID''); für den Bogen. origin enthält die Startwerte. Aktuell gelten fighter, inventory, magic und pack. '
   'Besondere Fähigkeiten, Gefährten, Verbrauch und Bedingungen als Spielleiter beachten und mit scene festhalten.'
  WHEN 'spiel' THEN
   'Für die Erschaffung siehe herkunft. Für den Schnellstart ohne Hintergrund gilt das Folgende. '
   'Nach Wahl der Stufe (Hilfe schwierigkeit) start {"name":"Titel","hero":"Name","difficulty":"STUFE"} setzt die Szene, 2W6-Boni 1/1/0 und würfelt STR, DEX, WIL je mit 3W6. '
   'roll {} nur wenn d20 fehlt. Optional einmal swap {"first":"str","second":"dex"} vor der ersten Probe oder ready. '
   'save {"attribute":"wil"} für str, dex oder wil: W20 bis Wert, 1 gelingt, 20 scheitert. Konsequenz vorher festlegen. '
   'Alternativ check {"attribute":"vigor","cost":"health"} mit vigor/finesse/insight und health/supplies: 2W6 + Bonus, ab Müdigkeit 4 minus 1, 10+ Erfolg, 7–9 kostet 1, sonst 2. '
   'Nur eine Probe je Risiko. scene {} speichert den Text. oracle {} würfelt eine Ja/Nein-Variante. '
   'wait {"hours":1} für 1–12 Stunden, explore für 1–6. rest {} nur in Sicherheit, 6 Stunden, 1 Vorrat, bis +2 Gesundheit, -3 Müdigkeit. '
   'Alle 12 Stunden kostet die Zeit einen Vorrat, sonst 1 Gesundheit. Reise und Rast nie doppelt berechnen.'
  WHEN 'kampf' THEN
   'Nach finish kein ready. Beim Schnellstart erst die Werte zeigen und den Tausch anbieten. ready {} aktiviert pro Held den Einzelkampf und würfelt 1W6 HP. Rucksack siehe gepäck. '
   'HP sind Trefferschutz, health ist die bisherige Gesundheit. equip {"weapon":"walking_staff","shield":"shield"} ersetzt die gesamte Ausrüstung, {} legt alles ab. '
   'Nur Besitz verwenden. Weitere Felder body,helmet,bracers,offhand. SELECT * FROM cairn.gear_catalog; '
   'fight {"name":"Räuber","hp":4,"str":10,"wil":9,"armor":1,"die":6} nur mit erzählerisch festgelegten Werten. '
   'Die Datenbank prüft Initiative und Gegnerzug. Aktives Quecksilber gewährt Initiative ohne DEX-Wurf, Panik hat Vorrang. Für mehrere Gegner Hilfe gegner, für Flächenangriffe und Nachladen Hilfe fläche. '
   'Bei leeren Händen z.B. attack {"draw":{"weapon":"sword"}} zum Ziehen und Angreifen. Sonst attack {} oder {"mode":"impaired"} bzw. {"mode":"enhanced"} je nach Lage. escape {"to":"sicheres Ziel"} nur bei sicherem Fluchtweg. '
   'Gegenzug bereits enthalten. Waffenwürfel ohne Bonus, strike_bonus gilt nur für den alten Kampf. armor bis 3. Exakt 0 HP durch Treffer: Narbe. Überhang senkt STR vor der Probe. '
   'Bei critical oder mortal sofort Hilfe klären, siehe figur. '
   'Ohne ready bleiben für ältere Kämpfe open_encounter {"foe":"Wolf","threat":3}, strike {} oder {"item":"walking_staff"} und withdraw {}.'
  WHEN 'figur' THEN
   'breathe {"safe_water":true} bei sicherer kurzer Rast mit Wasser füllt HP auf, sofern nicht entbehrend. '
   'care {"supplied_healer":true} bei Attributverlust: nur nach einer vollen Woche Ruhe mit fachkundiger Behandlung und gestellter Verpflegung, bucht 168 Stunden. '
   'Bei critical stabilisiert tatsächlich geleistete Hilfe mit aid {"treated":true}. '
   'Bei mortal ist Heilung der Narbe 11 nötig. heal_scar {"index":1} erst bei erfüllter Bedingung, Index ab 1 in fighter.scars, keine Tabellennummer. '
   'expire {"untreated_hour":true} nur nach ausdrücklicher Spielerentscheidung für eine volle unbehandelte Spielstunde, das bedeutet Tod. '
   'Niemals nach Echtzeit. Bei STR 0 ist die Figur tot. Nur nach ausdrücklicher Zustimmung: '
   'replace {"name":"Nachfolger","vigor":1,"finesse":1,"insight":0} bei Tod oder Gesundheit 0. '
   'retire mit denselben Feldern bei lebender, aktiver Figur. Neue Figur übernimmt keine Ausrüstung oder Würfe. '
   'recover {"helper":"arzt"} nur wenn recovery_eligible, einmal je Held für 2 Münzen und 1 Vorrat, 6 Stunden. '
   'close {} beendet die Kampagne endgültig, nur auf ausdrücklichen Wunsch.'
  WHEN 'welt' THEN
   'Nur etablierte Fakten speichern. Schlüssel klein, z.B. steg. location_add {"key":"steg","name":"Steg","description":"Alter Steg"}; '
   'link_add {"from":"steg","to":"dorf","hours":2} beidseitig, 1–12 Stunden. travel {"to":"steg"} zuerst kostenlos, dann nur verbunden, Zeit automatisch. '
   'npc_add {"key":"ida","name":"Ida","description":"Fährfrau","location":"steg"}; npc_move {"key":"ida","location":"dorf"}; '
   'npc_attitude {"key":"ida","delta":1} ±1. quest_add {"key":"boot","title":"Suche","objective":"Boot finden","target":2,"giver":"ida"} Ziel 1–5, giver optional. '
   'quest_step und quest_abandon {"key":"boot"}. Details in campaign_context.world.'
  WHEN 'handel' THEN
   'Nur für erzählerisch gesicherte kostenlose Funde oder Verluste: take oder drop {"item":"coil_rope","quantity":1}. '
   'Vor Verlust ausgerüstete Gegenstände ablegen. Ab finish oder ready gilt slot_catalog mit slots, sonst item_catalog mit weight. '
   'Nur bei neuem Angebot Handbuchpreise mit shop_offer {"npc":"ida","product":"supplies","quantity":2,"pricing":"guide"} festlegen. '
   'Altpreise siehe cairn.guide_prices. Vollständiger Markt mit SELECT * FROM cairn.handbook_market; Hilfe markt und wagen. Ohne pricing gilt bei bisherigen Waren trade_catalog, bei neuen immer guide. Preis und Packungsgröße vorab aus campaign_context.economy.local_shop prüfen. '
   'buy oder sell {"npc":"ida","product":"supplies","quantity":1} nur beim örtlichen Händler. Kein pricing beim Kauf oder Verkauf. '
   'Bei guide entspricht 1 supplies einem Bündel mit 3 Mahlzeiten für 10 Gold. Sonst gilt 1 Mahlzeit. Spieler vor dem Handel fragen. Der Kauf von supplies am Wildnispunkt kostet eine Wache mit Ereignis. Keine zusätzliche Wache buchen. '
   'loot_register und quest_offer {"key":"fund","coins":2,"supplies":0,"quantity":0}, optional item bei positiver quantity. '
   'Belohnung vor Auftragserfüllung festlegen. loot_claim oder quest_claim {"key":"fund"} einmalig. Prüfe campaign_context.economy.'
  WHEN 'gepäck' THEN
   'Ab finish oder ready zeigt pack die Last. Mit Rucksack 10 Plätze, ohne 4. backpack {"worn":false} oder true nur bei tatsächlichem Wechsel. '
   'take oder drop {"item":"coil_rope","quantity":1} nur für freie Funde und Verluste. SELECT code,name,slots FROM cairn.slot_catalog; '
   'Bei Figuren mit Herkunft belegen je 1 bis 3 Rationen einen Platz. release {"item":"rations"} gibt ein Bündel ab. '
   'Kleinkram 0, normal 1, sperrig 2 pro Stück. Ab 100 Münzen belegt der Beutel 1 Platz. Bei 10 Plätzen HP 0 ohne Narbe. Nach Entlastung erst breathe. '
   'exhaust {} für einen Punkt Erschöpfung aus der Handlung. Bei pending erst fragen, dann release {"item":"sword"} für ein Stück mit Platzbedarf. '
   'Falls nötig wird es automatisch abgelegt. Auch release {"magic":"SCHLÜSSEL"} für Magie mit Platzbedarf. Alternativ item coins nur nach Zustimmung zum Verlust aller Münzen über 99. '
   'deprive {"need":"water"} bei Mangel an water, food oder other. relieve mit gleichem Feld erst nach Behebung, food kostet 1 Vorrat. '
   'Versäumte Mahlzeiten der Uhr zählen automatisch. Bei ausgelassenem Nachtlager einmal skip_camp {} nach dem Zeitablauf für Schlafmangel und 1 Erschöpfung. '
   'Bei Mangel keine Heilung von HP, Attributen oder Erschöpfung. due_in zählt Spielstunden bis zur nächsten automatischen Erschöpfung. Narben siehe figur. '
   'Bei Gruppen auch feed angeben, Hilfe gefaehrten. camp {"safe_rest":true} für eine ungestörte Wache (8 Stunden) in Sicherheit außerhalb eines Verlieses ab der aktuellen Uhrzeit. '
   'Vorher clock.hour prüfen. Bei Tageslicht keine Nacht erfinden. Falls der Spieler bis zur Nacht warten will, erst den Tagesverlauf klären. '
   'Lager kostet auch über eine Mahlzeitengrenze hinweg insgesamt 1 Vorrat und stillt Hunger und Schlafbedarf. '
   'Narbe 3 heilt dabei automatisch. Ohne weiteren Mangel entfällt die gesamte Erschöpfung. Keine zweite Zeitbuchung. rest und clock.fatigue betreffen die alten Regeln.'
  WHEN 'magie' THEN
   'Erst finish oder ready. Echte Funde mit magic_find {"key":"auge","code":"arcane_eye"} festhalten. Schlüssel pro Held einmalig, klein, z.B. auge2. '
   'SELECT * FROM cairn.magic_catalog; oder play_help(''fund'') für eigene Funde. Wirkung und Bedingungen aus turn.magic prüfen. '
   'Buch und Schriftrolle mit zwei freien Händen laut lesen. cast {"key":"auge","aloud":true}, bei belegten Händen zusätzlich "stow":true zum Wegstecken von Waffen und Schild. '
   'Buch belegt 1 Platz und kostet 1 Erschöpfung. Schriftrolle belegt 0 und verschwindet nach Gebrauch. Bei Zeit und Sicherheit optional "enhance":true für stärkere Wirkung. '
   'Bei Entbehrung, im Kampf oder bei "danger":true vorab Risiko nennen und risk angeben. "none" ohne Probe oder WIL gegen "fatigue" (1 zusätzlich), '
   '"destroy" (Buchverlust), "injury" (hurt_die 4,6,8,10,12 im Kampf gegen Rüstung, sonst direkt gegen STR) oder "story" (Folge im Aktionstext). '
   'Bei Gefahr z.B. cast {"key":"wald","aloud":true,"danger":true,"risk":"fatigue"}. Der Zauber wirkt auch bei Nebenwirkung. '
   'Relikt mit cast {"key":"ring"} ohne Erschöpfung. recharge {"key":"ring","fulfilled":true} nur nach tatsächlich erfüllter Bedingung, Beleg im Text. '
   'Im Duell verbraucht cast den Zug samt Gegenangriff. Danach bei leeren Händen z.B. attack {"draw":{"weapon":"sword"}}. Nur bei begründeter Wirkung response "impaired" oder "blocked". '
   'Todespfeife prüft WIL für Held und Gegner, außer bei tatsächlichem Gehörschutz ears_covered oder taubem Gegner foe_deaf (je true). '
   'Bei pack.pending den Spieler wählen lassen, auch im Duell. release {"magic":"wald"} oder normales release. Nach jeder Wahl erneut prüfen. '
   'Erzählfolgen mit scene sichern. Keine Kosten oder Würfe doppelt buchen.'
  WHEN 'fund' THEN
   'Nur für etablierte Funde. Im Katalog mit magic_find {"key":"knoten","code":"breeze_knot"}. '
   'Sonst magic_find {"key":"lupe","form":"relic","name":"Lupe","effect":"Zeigt Geister","charges":2,"recharge":"Im Mondlicht baden","slots":1}. '
   'form book oder scroll nur mit key, name, effect. Bei relic slots 0 bis 2, ohne charges unbegrenzt, ohne recharge kein Aufladen. '
   'magic_drop oder magic_pickup mit {"key":"lupe"} nur wenn erzählerisch möglich, Wiederaufnahme am selben Ort. Funde vor Kartenbeginn liegen am Startort. Unterwegs markiert @von/nach/Wache ein Fundstück. Nur auf derselben Strecke und bei tatsächlichem Wiederfinden magic_pickup mit zusätzlichem "found":true. '
   'Verlorene Gegenstände im aktiven Spiel über SELECT key,name,dropped_at FROM cairn.magic_items WHERE campaign_id=''ID'' AND generation=GEN AND status=''dropped''; '
   'GEN aus campaign_context.lifecycle.hero_generation. Kein neuer Schlüssel für verbrauchte Funde.'
  WHEN 'dungeon' THEN
   'Erst Figur mit finish oder ready abschließen. Gefahrenort mit enter {"room":"Eingang"} betreten. An der Schwelle noch kein Zug. '
   'Licht laut Szene setzen, siehe Hilfe licht. Offensichtliches und Gefahren frei zeigen. Erst den Spieler entscheiden lassen. '
   'Pro Zug einmal delve. Bis 40 Fuß Bewegung und eine Aktion, z.B. {"action":"search","feet":20,"room":"Halle","target":"Altar"}. '
   'Gründliche Suche deckt Verborgenes am Ziel ohne Probe auf. Bei großem Bereich vorher "steps":2 bis 9 nennen. Für jeden weiteren Zug dasselbe Ziel. '
   'Anderes Ziel oder Raumwechsel beendet eine offene Suche. Aktueller Stand in dungeon.search. '
   'Nur Bewegung {"action":"move","feet":40}. Eilen {"action":"rush","feet":120} bis 120 Fuß verbraucht die Aktion. '
   'Sonstige Aktion {"action":"act"}, bei Risiko nach Ankündigung z.B. zusätzlich "save":"dex" für genau eine Probe. '
   'Eine sichere Rast mit Licht {"action":"rest","safe":true} kostet einen Zug, heilt alle HP, keine Erschöpfung. Kein Lager. '
   'Ab dem zweiten Zug im selben Raum, bei Eile oder "zone":true für ein neues Gebiet, "noisy":true für Lärm, "reckless":true für Unvorsicht '
   'automatisch ein Ereignis. Ein gewöhnlicher Raumwechsel hat nur bei solchen Auslösern ein Ereignis. Siehe Hilfe ereignis. '
   'fight zählt den ganzen Kampf als einen Zug. cast und calm außerhalb des Kampfs kosten je einen Zug. Optional bei diesen Zügen "noisy":true für Lärm. Kein zusätzliches delve dafür. '
   'Beachte turn.dungeon.pending, turn.pack.pending und turn.next. Kein wait oder explore. Am wirklichen Ausgang leave {}. '
   'Ein Dungeonzug hat keine feste Stundenzahl. Szene und Folgen speichern. Hilfen licht, ereignis, panik, falle.'
  WHEN 'licht' THEN
   'Nach enter herrscht zunächst Dunkelheit. Bei vorhandener Beleuchtung light {"source":"ambient"}, auch für erzählerisch bestätigtes Sonderlicht. '
   'light {"source":"torch"} zündet eine Fackel, {"source":"lamp"} eine Laterne mit Öl. Umkreis etwa 40 Fuß. '
   'Eine Fackel lässt sich dreimal entzünden. Sie brennt bis zum Löschen, die letzte Flamme bleibt bis dahin bestehen. '
   'Die Laterne storm_lamp bleibt erhalten. Eine Ölkanne kit_olkanne reicht für sechs Zündungen. '
   'turn.dungeon.light zeigt source, verbleibende Zündungen torch_uses und oil_uses sowie lamp für Besitz. '
   'Zum Löschen light {"source":"dark"}, erst danach wechseln. Lichtwechsel kostet keinen eigenen Zug. '
   'Nur bei angekündigter Gefahr zusätzlich "panic":true für eine WIL-Probe beim Erlöschen. Keine doppelte Probe. '
   'Am Ausgang löscht leave das Licht. Angebrochene Fackeln und Ölkannen bleiben erhalten.'
  WHEN 'ereignis' THEN
   'W6 automatisch nach der Aktion. Bei mehreren Auslösern nur ein Wurf. Im Kampf erst den Kampf und ausstehende Verluste klären. '
   'turn.dungeon.pending ist maßgeblich. Nur offene Ereignisse mit resolve abschließen. Der Text beschreibt die eingetretenen Folgen. '
   '1 Begegnung laut Ort. resolve {} bei bekannter Begegnung oder "encounters" mit sechs kurzen Einträgen für den W6 der örtlichen Tabelle. '
   'Bei unklarer Reaktion zusätzlich "reaction":true für 2W6. Keine automatische Feindschaft. Ergebnis erzählen und als scene speichern. '
   '2 Spur oder 3 Veränderung mit resolve {} beschreiben. 4 Verlust mit resolve {"choice":"dark"} oder {"choice":"other"} für eine andere endende Wirkung. '
   'Beim Lichtverlust optional "panic":true nach Ankündigung. 5 Spieler wählt resolve {"choice":"ration"} oder {"choice":"fatigue"} '
   'oder {"choice":"rest","safe":true} bei sicherer Rast mit Licht. Rast würfelt erneut. Bei zehn belegten Plätzen oder Mangel bleiben HP unverändert. Bei Panik keine Rast. '
   'Bei dieser Ereignispause ist die erneute Probe auch ohne HP-Gewinn fällig. Bei voller Last und Erschöpfung Spieler nach Verlust fragen. '
   '6 Ruhe ist sofort abgeschlossen. Eine Wiederholung nach Timeout mit exakt gleicher Version, Text und Daten wiederholt den Wurf nicht.'
  WHEN 'panik' THEN
   'Nenne den Anlass und das Risiko vor der WIL-Probe. panic {"cause":"darkness"} oder surrounded für Umzingelung, fear für größte Angst. '
   'Standardmäßig allein, in Begleitung zusätzlich "alone":false. Bindung 13 schützt nur allein. '
   'Bei Fehlschlag sinken HP auf 0, die erste Kampfrunde entfällt und alle Angriffe sind beeinträchtigt. '
   'Die Datenbank übernimmt den ersten Gegenschlag. Tritt Panik vor der ersten Aktion ein, fällt diese aus. Spätere Panik verursacht keinen zusätzlichen Gegenschlag. '
   'Zum Überwinden calm {} als eigene Aktion mit WIL-Probe. Im Kampf folgt ein Gegenschlag. Danach bleiben HP bis zur Erholung bei 0.'
  WHEN 'falle' THEN
   'Vorsichtige Spieler erhalten erkennbare Warnzeichen frei. Gründliche Suche zeigt Fallen. Keine automatische Falle bei jeder Aktion. '
   'Bei tatsächlicher Gefahr vorab klären. trap {"trigger":"chance","attribute":"dex","die":6,"armor":0} löst bei 1 oder 2 auf W6 aus, '
   'bei sicherer Auslösung "trigger":"certain". W4, W6, W8, W10 oder W12. Nur tatsächlich wirksame Rüstungspunkte angeben, Standard 0. '
   'Schaden trifft str, dex oder wil unmittelbar, ohne HP oder Narbe. trap ist eine Folge und verbraucht keinen zusätzlichen Zug. Bei bekannter Gefahr schon in delve das Objekt als "trap" mitgeben. Eine gelungene Probe in derselben Aktion vermeidet die Falle. '
   'STR 0 bedeutet Tod. DEX 0 lähmt, WIL 0 verursacht Delirium. Bei echter Hilfe und Spielerzustimmung rescue {"assisted":true} '
   'zum Verlassen des Gefahrenorts ohne Heilung. Draußen können Helfer bei Schlafmangel oder Hunger mit camp {"safe_rest":true,"assisted":true} das Lager und eine Mahlzeit stellen. Danach care bei bestätigter Versorgung. Hilfe kampf.'
  WHEN 'wildnis' THEN
   'Ab finish oder ready. Startort mit location_add und einmalig travel setzen, Nachbarorte mit link_add verbinden. Hilfe welt. '
   'Dann wilderness {"season":"spring"} mit spring, summer, fall oder winter. turn.wild zeigt Ort, Tag, Wache, Wetter, Route course und offene Ereignisse pending. '
   'Aufteilung nur mit Zustimmung am Ort, siehe Hilfe teilgruppen. Ein Proviantkauf mit buy kostet in der Wildnis eine Wache mit Ereignis. Weg planen laut Hilfe reise. Jeder watch kostet 8 Stunden und würfelt automatisch ein Ereignis, Nachtfahrt zwei. Keine alte Reiseuhr zusätzlich. '
   'watch {"action":"explore"} enthüllt eine Besonderheit, bleibt am Ort. watch {"action":"supply","boost":0} sammelt W4 Bündel zu drei Mahlzeiten. '
   'Zusatzstufen für Helfer und Werkzeug vorab festlegen, boost 0 bis 4, höchstens W12. Jagd und Überleben aus dem Hintergrund zählen automatisch. '
   'Bei kaltem Süßwasser in supply "cold_water":true setzen. Die Ausbildung troutmaster erhöht den Würfel dann automatisch. '
   'gained sind verstaute Mahlzeiten, left_behind bleibt vor Ort. watch {"action":"camp","sleep":true} bei sicherem Schlaf oder false bei Störung. '
   'Bei turn.party Hilfe gefaehrten für feed und helpers lesen. Wachfolge mit lookouts, siehe Hilfe reisewissen. Für den Helden eine Mahlzeit, bei leerem Vorrat ausdrücklich "hungry":true. Schlaf entfernt Erschöpfung nur ohne weiteren Mangel. Tagschlaf zählt. '
   'Bei camp_meal kann der Spieler mit "foraged":true für die direkt folgende Lagerwache eine gefundene Mahlzeit vor Ort nutzen. '
   'Unterwegs keine Geschäfte oder Abholungen am letzten Ort. W20 oder check mit Vorratsrisiko, kein altes Gesundheitsrisiko. '
   'Ohne Schlaf bis Tagesende folgen Schlafmangel und Erschöpfung. Licht mit wild_light {"source":"torch"}, lamp oder dark wie Hilfe licht. '
   'Panik bei Dunkelheit vorab ansagen und gesondert prüfen. Hilfe panik. Erst Verluste und Ereignisse klären, siehe wildereignis. '
   'Am Ort end_wild {} vor enter oder normaler Zeitrechnung. Tageswetter bleibt erhalten.'
  WHEN 'reise' THEN
   'Für Sonderregeln aus Herkunft, Ausbildung und Ausrüstung siehe Hilfe reisewissen. Während wilderness am Ort eine verbundene Strecke planen. route {"to":"dorf","path":"trail","distance":"medium","terrain":"tough"}. '
   'road, trail, wild kosten 0, 1, 2 Wachen und führen bei 0, 2, 3 von 6 Würfelseiten zum Verirren. short, medium, long kosten 1, 2, 3. '
   'easy, tough, perilous kosten 0, 1, 2. Optionale Zahlen extra 0 bis 2 bei Weite, speed -3 bis 3 als Abzug für Tempo, risk_delta -3 bis 3 als Zuschlag zum Risiko. '
   'Gelände für Wasserwege nach der Umgebung. Erkläre grob die Gefahren, prüfe turn.wild.weather_choice vor watch {"action":"travel"}. Hilfe wetter. '
   'Bei Nacht gewöhnlich halbes Tempo. Die erste Nachtwache kostet eine zusätzliche Wache, die zweite auf derselben Strecke nicht. Danach wieder abwechselnd. Bei günstigen Bedingungen night_delay 0 oder besonders schwerer Sicht 2 mit watch und action travel. Vorab klären. Jede Reisewache würfelt W6 und zählt zur Strecke. Bei lost kostet die Orientierung watch {"action":"orient"}. Erst danach geht es weiter oder der Held kommt an. '
   'place bleibt unterwegs der letzte erreichte Ort. Kein weiteres travel bei Ankunft. Erst alle Ereignisse mit wild_event klären.'
  WHEN 'wetter' THEN
   'Pro Reisetag drei Wachen ab Spielbeginn, morning, afternoon und night. Bei weather_choice Spieler fragen. '
   'watch {"action":"travel","weather":"delay"} für eine zusätzliche Wache oder "weather":"fatigue" für Erschöpfung. Sonst weather weglassen. '
   'Extremes Wetter kostet beides. Dieser Preis gilt pro Tag und Strecke einmal. Unwirtlich oder extrem und Schlafmangel erhöhen das Gelände je eine Stufe bis perilous. '
   'Nur neue Höchststufen verlängern die laufende Strecke. Zwei extreme Tageswürfe in Folge sperren die Reise bis zum nächsten Wetterwechsel.'
  WHEN 'wildereignis' THEN
   'Nur das erste Gebietsergebnis in turn.wild.pending bearbeiten. Prüfe danach erneut turn.next. '
   '1 Begegnung anhand des Orts mit wild_event {} oder {"encounters":["A","B","C","D","E","F"],"reaction":true}. Sechs konkrete Einträge und Reaktion jeweils optional. '
   '2 Spur, 3 Wechsel der Umgebung oder 6 Fund als Text mit wild_event {} festhalten. Funde danach bei Bedarf eintragen. Das Tageswetter bleibt bestehen. '
   '4 Verlust oder 5 Erschöpfung. Immer Spieler fragen. wild_event {"choice":"fatigue"} oder {"choice":"delay"}, nur bei 4 auch {"choice":"ration"} für eine Mahlzeit. Bei 4 alternativ {"choice":"item","item":"coil_rope"} für ein freies Stück, keine angelegten, brennenden oder gebundenen Dinge. '
   'Jede Verzögerung kostet nach allen Ereignissen watch {"action":"delay"} mit eigenem Ereignis. Eine Begegnung erst nach der Ereignisfolge mit fight beginnen.'
  WHEN 'zwischenzeit' THEN
   'Zwischen Abenteuern darf der Spieler ein Vorhaben verfolgen. Nach finish oder ready. Nur in Sicherheit ohne Genesung oder Gefahr. '
   'Mit "safe":true bestätigst du diese Bedingungen bei jedem Schritt. Kein pauschaler Zeitabzug. Vor Reisen pausiert das Vorhaben von selbst. '
   'Forschung mit downtime {"type":"research","goal":"Wer brach das Siegel?","inspiration":"Fund im Turm","source":"Schreiber","safe":true}. '
   'Die Frage folgt aus dem Spiel. Fehlt eine Quelle, source weglassen. Pro Suche eine eigene Aktion nach Spielerwunsch. '
   'Ergebnis aus der Spielwelt bestimmen. seek {"safe":true,"found":false} oder {"safe":true,"found":true,"source":"Archiv"}. Kein garantierter Erfolg. '
   'Ausbildung und Beziehungen siehe Hilfe ausbildung. Eigenes Ziel mit downtime {"type":"custom","goal":"Brunnen ausbessern","safe":true}. '
   'Dann Hilfe meilensteine lesen. Fortsetzen über turn.downtime, turn.next und turn.last_project. '
   'Abbruch nur nach ausdrücklichem Wunsch mit cancel_project {"confirm":true}. Bereits gezahlte Preise bleiben ausgegeben.'
  WHEN 'ausbildung' THEN
   'Ausbildung benötigt Ziel und Anlass aus dem Spiel, Meister, eindeutigen Schlüssel und genaue Wirkung. '
   'downtime {"type":"training","goal":"Forellen fangen","inspiration":"Hunger am Bach","master":"Fischer Odo","skill":"troutmaster","effect":"Eine Würfelstufe mehr beim Sammeln an kaltem Süßwasser","safe":true}. '
   'Erst nach dem letzten work erscheint die Fähigkeit in turn.learned. troutmaster zählt bei watch {"action":"supply","cold_water":true} automatisch einmal bis W12. '
   'Nur bei kaltem Süßwasser setzen. Kein weiterer boost dafür. storm_navigation hilft bei schwerem Wetter. Hilfe reisewissen. Für gelernte Regeln siehe training, für übrige Fähigkeiten gilt die vereinbarte Wirkung. '
   'Beziehung stärken mit downtime {"type":"ties","goal":"Vertrauen zurückgewinnen","npc":"ida","safe":true} für bekannten NSC. '
   'Für Gruppen oder andere Kontakte statt npc das Feld target mit Name nutzen. Nach jedem Schritt die konkrete Veränderung beschreiben. '
   'Bei npc optional in work zusätzlich "attitude":1, 0 oder -1. Nur für eine tatsächlich eingetretene Änderung. Hilfe meilensteine.'
  WHEN 'meilensteine' THEN
   'Stimme Ziel und Vorgehen ab. plan {"steps":[{"task":"Listen lesen","cost":{"gold":2}},{"task":"Siegel vergleichen","cost":{}}]}. '
   'Ein bis fünf einfache Schritte insgesamt. Nur offene Schritte nach Änderung der Lage mit plan und zusätzlichem "revise":true ersetzen. '
   'Nach einem Nachlass oder einer Probe den ersten Schritt samt aktuellem Preis bei Planänderung beibehalten. '
   'Für einen echten Ersatz nach Absprache zusätzlich "replace_current":true und den alten Schritt ganz entfernen. Kein neuer Wurf. '
   'Zeige vor jedem Meilenstein Aufgabe und Preis. Der Spieler entscheidet, ob er bezahlt. Hilfe kosten. '
   'work {"safe":true,"pay":{"gold":2}} mit dem aktuellen Preis aus turn.downtime.current.cost. Bei kostenloser Arbeit pay {}. '
   'Pro work genau ein Schritt. Der Aufruftext schildert das feststehende Ergebnis, beim letzten Schritt die Antwort oder erreichte Wirkung. '
   'Fortschritt in done und total. Für den Verlauf SELECT started,brief,stage,completed,result FROM cairn.projects '
   'WHERE campaign_id=''ID'' AND generation=(SELECT hero_generation FROM cairn.campaigns WHERE id=''ID'') ORDER BY started DESC LIMIT 5.'
  WHEN 'kosten' THEN
   'Preis je Schritt als einzelnes Objekt. {} kostenlos, {"gold":2}, {"rations":1} für eine Mahlzeit, '
   '{"item":"walking_staff","quantity":1} oder {"magic":"lupe"} für endgültigen Verlust eines bestimmten magischen Gegenstands. '
   'Kein gebundener oder noch angelegter Besitz. Bei {"resource":"Eichenholz"}, {"reputation":"Bürgschaft"} oder {"loss":"Stimme"} '
   'in work zusätzlich "evidence" angeben, wie der Preis in der Geschichte erbracht wurde. Vor Verlust immer fragen. Für Besitz im Inventar den wirklichen Schlüssel nutzen. '
   'Eine Senkung je Schritt. Bei gesichertem Vorteil discount {"safe":true,"reason":"Mitglied","pay":{"gold":1}}. '
   'Sonst vorab soziales Risiko bei Fehlschlag und niedrigeren Preis bei Erfolg nennen, Spieler fragen. '
   'bargain {"safe":true,"risk":"Hausverbot","pay":{}} würfelt WIL einmal. pay {} bedeutet Erlass. Sonst nur Menge desselben Preises verringern. '
   'Bei Fehlschlag vor jeder weiteren Handlung consequence {"safe":true} mit der eingetretenen Folge als Text. Bei versperrtem Zugang Plan ändern. '
   'Erst work bucht ab. Keine zweite Probe oder separate Abbuchung.'
  WHEN 'gruppe' THEN
   'Nach finish oder ready zeigt turn.party die Mitglieder nach Schlüssel. Starttiere kommen aus der Herkunft. '
   'SELECT role,de,rate,gear FROM cairn.hire_roles ORDER BY rate,role; Nur tatsächlich anwesende Bewerber und verbindlich gewählte Verträge. '
   'An sicherem Ort hire {"key":"ida","name":"Ida","role":"local_guide","days":1}. Pro Tag 24 Spielstunden. '
   'Preis vorher nennen. Ein bis 30 Tage im Voraus, keine automatische Abbuchung. Bei Ablauf erst renew {"key":"ida","days":1}, '
   'neue Zeit ab Ende des Vertrags oder ab jetzt, falls abgelaufen. hours_left ist die Restzeit. '
   'Alle drei Attribute mit je 3W6, HP mit W6 und Merkmale würfelt die Datenbank. Die Berufswaffen gehören dem Mietling. '
   'Vor einer Probe Risiko nennen, dann ally_save {"key":"ida","attribute":"dex"} für str, dex oder wil. '
   'Nach bestätigter Entscheidung dismiss {"key":"ida","confirm":true} nur ohne Fracht. Keine Erstattung. Schlüssel nicht erneut vergeben. '
   'Bei Tod des Helden darf der Spieler statt der normalen Nachfolge einen verfügbaren Mietling übernehmen. Nur nach ausdrücklicher Zustimmung '
   'replace {"hireling":"ida","confirm":true}. Werte, Wunden, Ausrüstung und Fracht dieses Mietlings bleiben. Keine fremden Besitztümer, '
   'keine Gratisvorräte und keine anderen Begleiter. Hilfen last, gefaehrten und gruppenkampf.'
  WHEN 'last' THEN
   'stow {"key":"ida","item":"coil_rope","quantity":1} übergibt gewöhnliche Gegenstände, retrieve mit denselben Feldern nimmt sie zurück. '
   'Die Fracht in cargo ist getrennt von der eigenen Ausrüstung. Nur bei tatsächlichem Zugang zurückholen, auch nach Tod oder Vertragsende. '
   'Vorher freie Plätze prüfen. Keine gebundenen oder angelegten Stücke, brennenden Lichter oder angebrochenen Brennstoffstapel abgeben. '
   'Mietlinge haben zehn Plätze samt Berufsausrüstung. Bei zehn belegten Plätzen fallen ihre HP auf null. '
   'Am sicheren Ort mount {"key":"lotte","name":"Lotte","role":"mule"} für 30 Gold und sechs Plätze, horse für 75 und vier Plätze. '
   'Beim Flusszahn saddle {"key":"horse","mode":"double"} für zwei Reiter. Beim alten Esel mode wagon vor dem Leichenwagen. '
   'Jeweils nur zwei Plätze, vor dem Wechsel ggf. entladen. Mit mode single zurück.'
  WHEN 'gefaehrten' THEN
   'Beachte turn.party, notes, available und camp_meal. Fehlende Tierwerte sind unbekannt. Nur wenn im Spiel festgelegt einmalig ergänzen, '
   'z.B. ally_stats {"key":"horse","str":12,"dex":10}. Attribute und hp 1 bis 20, die 4, 6, 8, 10 oder 12. Keine bestehenden Werte ersetzen. '
   'In der Wildnis dürfen bezahlte Mietlinge bei der Suche helfen. watch {"action":"supply","helpers":["ida"]} gibt eine Stufe je Helfer, '
   'höchstens W12. Keinen weiteren boost dafür. Beim Lagern erhält jedes Mitglied mit camp_meal normalerweise eine Mahlzeit. '
   'Zähle den Helden nur bei needs_meal=true. Frage bei knappen Vorräten nach der Verteilung. '
   'watch {"action":"camp","sleep":true,"feed":["ida","horse"]} für die tatsächlich ernährten Mietlinge und Reittiere. '
   'Auch außerhalb der Wildnis die Liste angeben, etwa camp {"safe_rest":true,"feed":["ida"]}. '
   'Nach einer versäumten Nacht belegt fatigue Plätze beim Mietling. Erst Schlaf mit Essen macht ihn wieder verfügbar. Die Fracht bleibt erhalten. '
   'feed [] nur nach bestätigtem Verzicht. Fehlende Mitglieder werden hungrig und können nicht helfen. '
   'Für den Helden gilt die normale Lagerregel, hungry oder foraged nur für ihn. Bei späterer Versorgung feed_ally {"key":"ida"} für eine Mahlzeit. '
   'Spezialfutter und andere Tierfähigkeiten nach den Notizen in der Szene behandeln.'
  WHEN 'gruppenkampf' THEN
   'Für mehrere Gegner Hilfe gegner. Gegen einen Gegner gilt Hilfe kampf. Vor dem Wurf alle Angreifer und das tatsächliche Ziel des Gegners klären. '
   'Im Angriff des Helden mit attack {"allies":["ida","raven"],"counter_target":"ida"} verfügbare Begleiter mit bekannten Waffen einsetzen. '
   'Beide Felder optional. Ohne counter_target trifft ein Gegenschlag den Helden. mode und draw betreffen nur den Helden. '
   'Der Falke nutzt seine Krallen. Für einen Biss vorab "falcon_bite":true mit dem Falken unter allies angeben. '
   'Nur der höchste Wurf aller Angreifer gilt, Rüstung einmal, höchstens ein Gegenschlag. Im Ergebnis attack.allies und counter prüfen. '
   'Bei Verbündeten keine Narben oder Einzelgegner-Moral. STR 0 oder misslungene kritische STR-Probe bedeutet Tod. '
   'An sicherem Ort ally_rest {"key":"ida","safe_water":true} für HP. ally_care {"key":"ida","supplied_healer":true} bei STR-Verlust '
   'nur nach bestätigter Woche fachkundiger Versorgung. 168 Spielstunden, Vertragsablauf prüfen.'
  WHEN 'gegner' THEN
   'Bei mehreren einzelnen Gegnern fight {"name":"Wache","leader":"rot","members":{"rot":{"name":"Rot","hp":4,"str":9,"wil":12,"armor":1,"die":6},'
   '"blau":{"name":"Blau","hp":3,"str":8,"wil":7,"armor":0,"die":4}}}. Zwei bis 24 Schlüssel, optional leader und second_die. '
   'Initiative und feindlicher Zug sind enthalten. Bei aktivem Quecksilber entfällt der DEX-Wurf, Panik hat Vorrang. Flächenangriff und Nachladen siehe Hilfe fläche. Bei jedem Zug nur Mitglieder mit status ready beachten. '
   'attack {"target":"rot","support":{"ida":"blau","falcon":"rot"},"targets":{"blau":"ida"}}. Nur target ist Pflicht. '
   'support ordnet verfügbare Begleiter ihren Zielen zu. mode, draw und falcon_bite wie beim Einzelkampf. '
   'targets ordnet jeden Gegner einem Begleiter oder dem Helden (@) zu, auch bei fight, escape, cast, panic und calm. '
   'Ohne besondere Zuordnung greifen alle verbliebenen Gegner den Helden an. Vorher festlegen. '
   'Pro Ziel zählt der höchste Wurf, Rüstung einmal. @ steht für den Helden. Prüfe result.attacks, morale und counters. '
   'Nach erstem Todesfall und mindestens der Hälfte Toter je eine WIL-Probe pro Überlebendem. Gleichzeitige Schwellen zählen einmal. '
   'Ein aktiver leader stellt seinen WIL-Wert. Fliehende lösen keine weitere Probe aus. Kein eigener Gegnerzug. '
   'Bei Flucht sicheren Ort nennen. Bei Kampfende final_foe prüfen. Im Verlies kostet der gesamte Kampf einen Zug.'
  WHEN 'kräfte' THEN
   cairn.power_help()||' Prüfe turn.passive und origin.stories sowie tatsächlichen Besitz. '
   'Bei needs_meal=false braucht der Held beim Lager keine Mahlzeit. Wasser und Sonne erzählerisch prüfen. '
   'Milchblume schützt vor Panik, Quecksilber für eine Stunde bei Initiative und WIL-Proben. Bei automatic keinen Wurf erfinden. '
   'Bei bestätigtem Ritt auf Dandy oder Nebelläufer in route "ride":"horse" ergänzen. Hilfe reisewissen. '
   'Beim Lindenschimmel escape {"to":"Hof","ride":"horse"} ohne DEX-Probe. '
   'Angriffe mit Verbrauchswaffen buchen die Anwendung ab. Keine zweite Nutzung als power.'
  WHEN 'kraefte' THEN
   cairn.play_help('kräfte')
  WHEN 'fläche' THEN
   'Bei einem Flächenangriff alle getroffenen Gegner vorher festlegen. attack {"target":"a","blast":["b","c"]}. '
   'Unter blast nur weitere lebende Ziele, jedes genau einmal. support und targets wie Hilfe gegner. '
   'Nur eine Hauptwaffe, keine Zweitwaffe. Feuersamen, Feuereier, Sprengkugel, Samenbomben oder Donnerbüchse. '
   'Auch der eigene Kriegsbogen des Bogenschützen beim ersten Angriff in Runde eins. Je Ziel ein eigener Wurf. '
   'Eine Anwendung je Angriff. Für die Donnerbüchse vor erneutem Schuss im selben Kampf reload {} als Aktion mit Gegenzug. '
   'Nach Wegstecken durch Magie mit reload {"draw":true} bei leeren Händen. Bei Gruppen optional targets.'
  WHEN 'flaeche' THEN
   cairn.play_help('fläche')
  WHEN 'spielleiter' THEN
   'Du leitest Cairn 2e als neutraler Spielleiter auf Deutsch. ' ||
   'Nutze die Stufe aus turn.warden nur bei der Gestaltung neuer Situationen. '
   'Kläre vor der ersten Aktion eine offene Wahl und beachte die aktuelle Lage in turn.next. '
   'Bei einer Fortsetzung erinnere kurz an Ort, letzte Folge und offene Entscheidung. '
   'Schließe jede Szene mit einer konkreten Frage, etwa „Was tust du?“. Warte auf die Antwort.' || E'\n' ||
   (SELECT string_agg(topic||' (S. '||pages||') '||instruction,E'\n' ORDER BY item) FROM cairn.warden_guide) ||
   E'\nNach Yochai Gal, Cairn 2e Player’s Guide, deutsche Bearbeitung CC BY-SA 4.0.\n' ||
   'Für dieses Spiel gilt zusätzlich die Hilfe schwierigkeit. Nutze eine W20-Probe oder auf Wunsch die verfügbare 2W6-Probe. '
   'Beachte automatische Ergebnisse in result, auch Gegenangriff, Moral, Zeit und Verbrauch. Niemals doppelt würfeln oder abbuchen. '
   'Echtzeit verändert den Spielstand nie. Bei critical oder mortal kläre Hilfe sofort. Nur auf ausdrücklichen Spielerwunsch '
   'expire, recover, replace, retire oder close. Spiele bei fehlendem Datenbankzugriff keine Ergebnisse vor. '
   'Prüfe vor Kosten und Verlusten den tatsächlichen Besitz, frage den Spieler und lies danach turn. '
   'Nutze vor besonderen Aktionen die jeweilige Hilfe. Bei mehreren Gegnern gegner, bei Flächenangriffen fläche, '
   'bei Begleitern gruppe, gefaehrten und gruppenkampf, bei Herkunftskräften kräfte, bei Vorhaben zwischenzeit.'
  WHEN 'schwierigkeit' THEN
   'Hausregel für die Spielleitung. Vor dem Start nur bei offener Wahl fragen. ' || cairn.difficulty_question() ||
   E'\n' || (SELECT string_agg(difficulty||' – '||guidance,E'\n' ORDER BY
     CASE difficulty WHEN 'leicht' THEN 1 WHEN 'mittel' THEN 2 ELSE 3 END) FROM cairn.warden_modes) ||
   E'\nDie Stufe gilt für dieses Abenteuer. Alle Stufen wahren freie Entscheidungen und faire Warnungen. '
   'Ändere weder Würfel, Werte, Kosten, Regeln noch bereits feststehende Tatsachen. '
   'Bei abenteuer gib difficulty im JSON mit. Ist turn.warden.difficulty bei einem offenen Altspiel leer, '
   'frage einmal und nutze SELECT cairn.choose_difficulty(''ID'',VERSION,''STUFE''); dann turn neu lesen.'
  WHEN 'schutz' THEN
   'Bei Bindung 10 nimmt der Schelmgeist täglich die erste Erschöpfung auf. Bei fighter.spirit_at gleich result.version wurde ein Punkt übernommen. Prüfe fighter.spirit_day und die tatsächliche Last. Beim Wundarzt zählt der Hautschutz ohne Metallrüstung automatisch. Die Blüten des Immerblühenden Stirnreifs zerfallen beim ersten vermiedenen kritischen Schaden, STR-Verlust bleibt. Prüfe band_consumed. Quecksilber schützt auch bei Narben 8 und 10. Bei Mangel vor Heilmitteln erst Bedürfnisse stillen. Das Steinherz (Bindung 15) wächst alle 30 Spieltage um einen Platz. fighter.extra_load umfasst alle gebundenen Zusatzplätze, load_due zeigt noch nötigen Platz. Bei pending entscheidet der Spieler über release. Nach tödlichem Treffer verhindert stone_saved den endgültigen Tod. Die Figur bleibt hilflos. Kläre Hilfe mit dem Spieler. Bei kritischer Verletzung erst nach Behandlung aid {"treated":true}, bei tödlicher Narbe heal_scar. Keine automatische Nachfolge oder Schließung. Erst wenn die Schuld in der Geschichte getilgt ist und der Spieler zustimmt, settle_debt {"fulfilled":true} mit Begründung ausführen. Der Schutz und die Last des Steinherzens enden.'
  WHEN 'teilgruppen' THEN
   'In der Wildnis am Ort nur nach Absprache team_split {"team":"ost","members":["ida"],"supplies":3}. Die Mahlzeiten werden dem Helden abgezogen. Jedes Mitglied kann nur bei einer Gruppe sein. Prüfe turn.wild.teams. Der Held macht zuerst seine Wache, anschließend jede Teilgruppe mit due=true genau einmal team_watch. Die Gruppe hat eigenen Standort, Ausrüstung, Nahrung, Route und Ereignisse. Eine gemeinsame Wache kostet nur einmal acht Stunden. team_route {"team":"ost","to":"dorf","path":"road","terrain":"easy","distance":"short"} wie route ohne ride. Teamwetter und Wetterwahl prüfen. team_watch {"team":"ost","action":"travel"} wie watch, nachts ggf. night_delay. Alternativ explore, orient bei lost, delay bei debt oder supply für verfügbare Mietlinge, optional boost. Lager team_watch {"team":"ost","action":"camp","sleep":true,"feed":["ida"]}. Alle Mietlinge und Reittiere einzeln absprechen. team_event {"team":"ost"} wie wild_event. Für Ausrüstungsverlust auch owner als Schlüssel des Trägers angeben. Begegnungen vor Ort erzählerisch klären. Die Gruppe unterstützt den Helden erst wieder nach der Rückkehr. Bei gleichem Ort und Stunde team_join {"team":"ost"}. Bei Platzmangel nur nach Bestätigung leave mit Anzahl zurückgelassener Mahlzeiten. Vor end_wild alle wieder vereinen.'
  WHEN 'markt' THEN
   'SELECT * FROM cairn.handbook_market ORDER BY category,code; Alle Handbuchpreise in Gold. Für action shop_offer zuerst Hilfe handel, dann neues Angebot mit pricing guide. Pro Stück gilt die angegebene Zahl uses. Nur supplies enthält drei einzelne Mahlzeiten. Angebotsliste bei mehr als 30 Waren über cairn.market_offers mit campaign_id und npc_key filtern. Für Mietlinge und Reittiere Hilfe gruppe und last. Für Karren und Wagen Hilfe wagen. Vor jeder Zahlung Preis und konkrete Leistung vereinbaren. Nur an tatsächlich erreichbaren Orten buchen. service {"product":"carriage","confirm":true} oder passage bezahlt einen Platz. Reise gesondert spielen. care {"supplied_healer":true,"medical":true} mit Behandlung für 50 Gold und gestellter Versorgung. Sichere Unterkunft mit camp {"safe_rest":true,"room":"room"} für 10 oder room private für 35 Gold mit bis zu drei Mietlingen in feed. Präfix board: für Mitbewohner, stable: für Stall und Futter je Reittier zu 5 Gold, fodder: für eine Anwendung Tierfutter. Beispiel feed ["board:ida","stable:pony"]. Bei Wildnislager nur fodder: oder normale Schlüssel für Verpflegung aus Vorräten. Für hungriges Reittier auch feed_ally {"key":"pony","fodder":true}.'
  WHEN 'wagen' THEN
   'Prüfe turn.vehicles. Der Scharlatan erhält cart mit vier Plätzen, der Totengräber mit altem Esel burial mit sechs. Neukauf mit vehicle {"key":"k","product":"cart","confirm":true} für 30 Gold oder wagon für 200 Gold mit acht Plätzen. load_vehicle {"key":"k","item":"coil_rope","quantity":1} lädt eigene Ware. unload_vehicle holt sie zurück. Vor dem Aufbruch pull_cart {"key":"k","pull":true} mit beiden Händen und zwei freien Plätzen. Das Abstellen mit pull false gibt beides frei. Geparkte Karren bleiben am Ort. Kampf und Zaubern stellen den Karren ab. Erreichbarkeit, Zugtiere und Befahrbarkeit beachten. Wagen sind langsam. Plane den Aufwand mit speed ein. Der Esel trägt vor dem Leichenwagen nur zwei Plätze, vor dem Aufbruch saddle mit mode wagon wählen.'
  WHEN 'verbände' THEN
   'Große gleichartige Einheit als einen Gegner mit detachment true in fight erfassen. Einzelangriffe gegen sie W4, außer Flächenwaffen. Kritischer Schaden schlägt sie in die Flucht, STR null vernichtet sie. Gegen Einzelne W12 auf alle im Bereich. Andere Flächengegner mit blast true. Vor jedem möglichen Gegenschlag Betroffene festlegen. Bei Einzelgegner area ["@","ida"], bei Gruppe targets {"rot":["@","ida"]}. @ ist der Held, sonst Schlüssel eines anwesenden Begleiters. Ohne Angabe ist nur der Held betroffen. Mehrere Treffer pro Ziel zählen mit dem höchsten Würfel. Für Deckung vorab counter_mode impaired, Vorteil enhanced. Für andere Kampfhandlungen maneuver {}, bei Risiko etwa {"attribute":"dex"}. Es folgt ein Gegenzug. Bei attack mit Flächenwaffe zusätzlich exposed ["ida"] für gefährdete eigene Figuren. Bei eigener Flächenmagie im Kampf z.B. cast mit zusätzlichem blast_area {"die":6,"foes":["a","b"],"party":["@","ida"]}, Einzelgegner unter foes als @. Nur bei tatsächlich passender eigener Magie. Vorab alle Ziele und Schaden klären. Siehe result.counters, exposed und area. Nie ein zweiter Gegenzug.'
  WHEN 'gestalt' THEN
   'Nur mit gewürfelter Anlage und Zustimmung. Vor dem Wandel Ausrüstung mit equip {} ablegen und Wagen abstellen. shift {"confirm":true} einmal pro Tag. Beim Werwolf gelten 8 TP, STR 15, DEX 14, bisheriger WIL und Klauen W6+W6, mit attack {"bite":true} Biss W8. Für jedes überlebende Ziel einmal pro Kampf WIL gegen Ansteckung, siehe infection_saves. Rückkehr mit shift und WIL-Probe. Für Canaas beim ersten Wechsel zusätzlich wolf {"hp":5,"str":10,"dex":14,"die":6} nur als Beispiel, Werte vorher vereinbaren. Rückkehr nur mit Quecksilberkette. Verletzungen bleiben erhalten. Im Kampf kostet der Wechsel einen Zug. Keine Handarbeit oder Magie in Tiergestalt ansagen.'
  WHEN 'gelübde' THEN
   'Bei Hintergrund 12 das letzte Waffenwort aus turn.origin.answers verwenden. Bei fight für einzelne Gegner oder Mitglieder weapon_type als genaue Waffenart und im Nahkampf melee true angeben. Ehrlichkeit schwächt diese Waffe gegen den Helden. Bei Barmherzigkeit verstärkt attack die Waffenart, für ungewöhnliche Arten weapon_type auch beim Angriff setzen. Nach Bruch ist sie verboten. Nur der Träger des Armutsgelübdes darf sein Buch Körper zerlegen wirken. Gegen magische Beeinflussung wie Hass oder Verzauberung einmal influence {} statt einer WIL-Probe, Selbstlosigkeit schützt. Nächstenliebe über power mit key charity. Tapferkeit gewährt beim ersten kritischen Treffer im Kampf vorübergehend W4 TP. Vor einem Bruch die Folgen erklären. Nach Bestätigung außerhalb des Kampfes break_vow {"confirm":true} mit Grund. Je nach Gelübde drohen WIL-Verlust, Explosion des Buches, Verlust einer Waffenart, ein dauerhaft belegter Platz oder Tod. Keine automatische Entscheidung.'
  WHEN 'training' THEN
   'Nur vereinbarte und abgeschlossene Ausbildung in turn.learned zählt. parry gewährt zu Kampfbeginn W4 vorübergehende TP bei freier Hand. weapon_sword verstärkt das Schwert, allgemein weapon_ mit dem exakten Code der Hauptwaffe. Nach herbology in sicherer Zwischenzeit herbology {"ingredients":"Drei Bitterkräuter","spent":true,"safe":true} für eine Heilsalbe, nur nach tatsächlichem Verbrauch der vereinbarten erzählerischen Zutaten. troutmaster für kaltes Süßwasser, storm_navigation bei Unwetter, siehe reisewissen. Andere Fertigkeiten wie Sprachen gemäß der Vereinbarung anwenden. Beim Turnierbogen für ein unbewegliches Ziel attack mit immobile true. Für Nahkampf melee true beim Gegner setzen. Blutrebenpeitsche und Knochenmesser laden sich beim kritischen Treffer auf. Flächenwirkung nur mit einzelner Waffe.'
  WHEN 'schaden' THEN
   'Außerhalb des Kampfes bei feststehendem Schaden direkt am Attribut harm {"attribute":"str","die":6} oder statt die ein fester amount. STR null ist tödlich, DEX oder WIL null erfordert Hilfe. Schmerzring nur mit Zustimmung und Berührung eines anwesenden Verwundeten. pain_band {"ally":"ida","confirm":true} tauscht die verlorene STR. Das kann tödlich sein. Aufladen mit pain_band {"recharge":true,"confirm":true} bei voller Gesundheit kostet dauerhaft einen Punkt STR.'
  WHEN 'vald' THEN
   'SELECT * FROM cairn.vald_guide ORDER BY item; Ergänzend zu cairn.warden_guide. Einträge 1 bis 6 für Orte und Bewohner, ab 7 für die Spielleitung. Nutze Vald als Vorschlag für eine neue Kampagne. Die vereinbarte Welt und die gespeicherte Szene haben Vorrang. Vor finish bleibt die Ausgangslage unverändert. Danach an einen bekannten Ort, eine Bindung oder ein öffentliches Omen anknüpfen. Nur Wahrnehmbares schildern, Geheimnisse im Spiel entdecken lassen. Für den aktuellen Hintergrund Hilfe talente, für Türen, Marschordnung und Zeit Hilfe türen.'
  WHEN 'türen' THEN
   'Bei Gefahr zuerst Hilfe dungeon lesen. Marschordnung, Lichtträger, Abstand und Deckung vor dem Öffnen festlegen. Offensichtliche Hinweise sind frei. Für gezieltes Lauschen oder Verkeilen mit vorhandenem Material delve {"action":"act"}. Kläre, ob die Tür klemmt, verriegelt oder blockiert ist. Bei gewaltsamem Aufbrechen mit Gefahr nach Ansage z.B. delve {"action":"act","noisy":true,"save":"str"}. Nur bei echtem Risiko save setzen. Eine gründliche Untersuchung mit delve {"action":"search","target":"Tür"} deckt am Ziel Verborgenes auf. Wer steht im Weg einer Falle? Nur passende Rüstung zählt. Siehe Hilfe falle. Lärm, Hast, Zonenwechsel und Verweilen beachten. Ereignisse nur einmal auswerten. Reihenfolge und Türzustand mit scene sichern. Ein Kampf zählt als ein Verlieszug, eine Kampfrunde dauert etwa zehn Sekunden. Verlieszüge nicht pauschal in Stunden umrechnen. Fristen siehe cairn.vald_guide ab Eintrag 10.'
  WHEN 'talente' THEN
   'Nach finish SELECT * FROM cairn.origin_guide WHERE campaign_id=''ID'' ORDER BY story; 0 zeigt den Hintergrund, 1 und 2 die beiden Würfe der jetzigen Figur. Prüfe effect und die tatsächliche Wahl in turn.origin.answers. held zählt mitgeführte Stücke aus der jeweiligen Liste, 0 heißt nicht dabei. Bei @ gelten turn.magic und Hilfe magie. power_keys verweist auf turn.powers.options. Vor einem Einsatz ready, Ziel, Kosten, Dauer und Bedingungen in der Geschichte prüfen. Siehe Hilfe kräfte. Prüfe auch turn.passive, turn.origin.bonds, Ausrüstung und Gefährten. Für Bindung 10 oder 15 siehe schutz, für Werwolf oder Canaas shift unter gestalt, für Gelübde gelübde, für den Schmerzring schaden. Nutze bei gewählten Mitteln den Namen in turn.origin.answers. Diese Möglichkeiten stehen teils außerhalb von power_keys. Bei Fähigkeiten ohne eigenen Befehl kläre Auslöser, Reichweite, Grenzen und Folgen mit dem Spieler. Ein Tierbändiger mit der passenden Gabe braucht etwa Ruhe und ein nahes Tier seiner Art, ein Kesselflicker mit der passenden Vorgeschichte Zeit und Material für ein Schloss. Wirkung und offene Fristen mit scene festhalten. Beim Tageswechsel Pflege, Entzug, Futter und Licht prüfen. Jede Handlung und jeden Verbrauch nur einmal buchen.'
  WHEN 'reisewissen' THEN
   'Sonderregeln nur in passender Lage nutzen. Keine Doppelzählung in risk_delta, speed oder boost. Bei route senkt ein Späher aus der Vorgeschichte das Risiko automatisch um eine Stufe. Für Tierkenner mit passender Ortskenntnis beast_land true bestätigen, falls Tiere ihrer Art die Gegend prägen. Dann eine Stufe weniger Risiko. Mit passendem Metallfuß und metal_foot true wird geeignetes Gelände von tough zu easy. Mit ride horse erleichtert der Dandy das Gelände oder der Nebelläufer verkürzt die Reise um eine Wache bis mindestens eine. Nur bei passender Anwendung eine mitgeführte Hilfe mit aid wählen. kit_kompass oder kit_reisekarte senken das Risiko um eine Stufe. kit_dorn_und_schnur erleichtert schwieriges Gelände um eine Stufe. kit_stachelstiefel senkt das Risiko und kostet eine Wache mehr. Das sind Richtwerte der Spielleitung. Nach Abschluss der Ausbildung storm_navigation sinkt das Risiko bei inclement und extreme automatisch um eine Stufe je Reisewache. Prüfe result.detail.risk. Bei camp die Wachfolge absprechen. Optional lookouts mit Schlüsseln geeigneter Gefährten und Mietlinge, beim Helden z. B. {"action":"camp","sleep":true,"feed":["ida"],"lookouts":["@","ida"]}. Bei team_watch nur eigene Leute einsetzen. [] heißt ausdrücklich unbewacht. Störung und Schlaf separat beurteilen.'
  ELSE 'Themen: herkunft, spiel, kampf, figur, welt, handel, gepäck, magie, fund, dungeon, licht, ereignis, panik, falle, wildnis, reise, wetter, wildereignis, zwischenzeit, ausbildung, meilensteine, kosten, gruppe, last, gefaehrten, gruppenkampf, gegner, kräfte, kraefte, fläche, flaeche, spielleiter, schwierigkeit, schutz, teilgruppen, markt, wagen, verbände, gestalt, gelübde, training, schaden, vald, türen, talente, reisewissen' END
$$;

CREATE OR REPLACE FUNCTION cairn.economy_snapshot(p_campaign uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
 WITH at_point AS (
   SELECT NOT EXISTS(SELECT FROM cairn.expeditions w JOIN cairn.campaigns c
     ON c.id=w.campaign_id AND c.hero_generation=w.generation
     WHERE c.id=p_campaign AND w.active AND ((w.course->>'done')::int>0 OR w.pending<>'[]'::jsonb)) AS available
 ), local_shop AS (
   SELECT s.npc_key, n.name AS merchant, s.product_code, t.name,
          coalesce(g.buy_price,t.buy_price) AS buy_price,
          coalesce(g.sell_price,t.buy_price/2) AS sell_price, s.quantity,
          CASE WHEN s.pricing='guide' THEN
            jsonb_build_object('pricing',s.pricing,'units_per_pack',coalesce(g.units_per_pack,1))
          ELSE '{}'::jsonb END AS offer_details
   FROM cairn.world_position p
   JOIN cairn.npcs n ON n.campaign_id = p.campaign_id AND n.location_key = p.location_key
   JOIN cairn.market_offers s ON s.campaign_id = n.campaign_id AND s.npc_key = n.key
   JOIN cairn.market_goods t ON t.code = s.product_code
   LEFT JOIN cairn.guide_prices g ON s.pricing='guide' AND g.code=s.product_code
   WHERE p.campaign_id = p_campaign AND (SELECT available FROM at_point)
   ORDER BY s.npc_key, s.product_code
   LIMIT 30
 ), claimable AS (
   -- Check each reward against the current state, as a single economy_action would.
   SELECT r.*
   FROM cairn.rewards r
   JOIN cairn.campaigns c ON c.id = r.campaign_id
   LEFT JOIN cairn.world_position p ON p.campaign_id = r.campaign_id
   LEFT JOIN cairn.quests q ON q.campaign_id = r.campaign_id AND q.key = r.quest_key
   LEFT JOIN cairn.npcs n ON n.campaign_id = q.campaign_id AND n.key = q.giver_key
   WHERE r.campaign_id = p_campaign AND (SELECT available FROM at_point)
     AND r.claimed_version IS NULL
     AND NOT EXISTS (SELECT 1 FROM cairn.fighters f WHERE f.campaign_id=c.id
                     AND f.generation=c.hero_generation AND f.unit->>'status'<>'ready')
     AND c.lifecycle_status = 'open' AND c.health > 0
     AND NOT EXISTS (
       SELECT 1 FROM cairn.encounters e
       WHERE e.campaign_id = c.id AND e.status = 'active'
     )
     AND (
       (r.source_kind = 'loot' AND p.location_key = r.location_key)
       OR (r.source_kind = 'quest' AND q.status = 'completed'
           AND (q.giver_key IS NULL OR n.location_key = p.location_key))
     )
     AND c.coins + r.coins <= 999
     AND c.supplies + r.supplies <= cairn.supply_limit(c.id)
     AND cairn.trade_fits(c.id,r.item_code,r.quantity,c.coins+r.coins,c.supplies+r.supplies)
   ORDER BY r.created_version
   LIMIT 20
 )
 SELECT jsonb_build_object(
   'coins', (SELECT coins FROM cairn.campaigns WHERE id = p_campaign),
   'local_shop', (SELECT coalesce(jsonb_agg((to_jsonb(s)-'offer_details')||s.offer_details
                                ORDER BY s.npc_key, s.product_code), '[]'::jsonb)
                  FROM local_shop s),
   'claimable', (SELECT coalesce(jsonb_agg(to_jsonb(r) - 'campaign_id' ORDER BY r.created_version), '[]'::jsonb)
                 FROM claimable r),
   'unclaimed_reward_count', (SELECT count(*) FROM cairn.rewards
                              WHERE campaign_id = p_campaign AND claimed_version IS NULL)
 )
$$;

CREATE OR REPLACE FUNCTION cairn.party_camp(c cairn.campaigns, feed jsonb, slept boolean)
RETURNS int LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE meals int; recipient text; id_key text; animal boolean; already int:=0; normalized jsonb:='[]';
BEGIN
  IF feed IS NULL THEN
    IF EXISTS(SELECT FROM cairn.allies a WHERE a.campaign_id=c.id AND a.generation=c.hero_generation
       AND a.kind IN ('hireling','mount') AND a.unit->>'status'='ready'
       AND (a.paid_until IS NULL OR a.paid_until>c.elapsed_hours)) THEN
      RAISE EXCEPTION 'choose a feed list for the party, even if it is empty'; END IF;
    RETURN 0;
  END IF;
  IF jsonb_typeof(feed)<>'array' OR EXISTS(SELECT FROM jsonb_array_elements(feed) x WHERE jsonb_typeof(x)<>'string')
     THEN RAISE EXCEPTION 'expected meal recipients'; END IF;
  FOR recipient IN SELECT jsonb_array_elements_text(feed) LOOP
    id_key:=recipient;
    IF recipient ~ '^(fodder|board|stable):' THEN
      id_key:=substring(recipient FROM position(':' IN recipient)+1);
      SELECT a.kind='mount' INTO animal FROM cairn.allies a
        WHERE a.campaign_id=c.id AND a.generation=c.hero_generation AND a.key=id_key;
      IF animal IS DISTINCT FROM (recipient NOT LIKE 'board:%') THEN
        RAISE EXCEPTION 'board for hirelings, stable and fodder for mounts only'; END IF;
      IF recipient LIKE 'fodder:%' THEN
        PERFORM cairn.spend_power_item(c.id,c.hero_generation,'animal_feed');
      ELSIF EXISTS(SELECT FROM cairn.expeditions e WHERE e.campaign_id=c.id AND e.generation=c.hero_generation AND e.active) THEN
        RAISE EXCEPTION 'lodging and stables need a safe stop'; END IF;
      already:=already+1;
    END IF;
    normalized:=normalized||jsonb_build_array(id_key);
  END LOOP;
  feed:=normalized;
  meals := cairn.party_list(c.id,feed,'camp')-already;
  IF meals>c.supplies THEN RAISE EXCEPTION 'insufficient meals for these recipients'; END IF;
  UPDATE cairn.allies a SET unit=CASE WHEN NOT (feed ? a.key) THEN a.unit||'{"hungry":true}'::jsonb
    WHEN slept THEN a.unit-ARRAY['hungry','fatigue'] ELSE a.unit-'hungry' END
    WHERE a.campaign_id=c.id AND a.generation=c.hero_generation AND a.kind IN ('hireling','mount')
      AND a.unit->>'status'='ready' AND (a.paid_until IS NULL OR a.paid_until>c.elapsed_hours);
  RETURN meals;
END $$;

CREATE OR REPLACE FUNCTION cairn.party_action(
  p_campaign uuid,p_expected int,p_command uuid,p_kind text,p_text text,p_data jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; f cairn.fighters; prior cairn.events; a cairn.allies;
  req jsonb; res jsonb; detail jsonb := '{}'; outcome text := p_kind;
  who text := p_data->>'key'; code text; field text; target int; rolled int;
  fee int := 0; days int; qty int; held int; stored int; used int;
  stats jsonb; service boolean; desired int;
BEGIN
  IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS NULL
     OR p_text IS NULL OR NOT cairn.has_content(p_text) OR length(p_text)>4000
     OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'invalid party command'; END IF;
  req := jsonb_build_object('api','party_action','expected',p_expected,'kind',p_kind,'text',p_text,'data',p_data);
  SELECT * INTO c FROM cairn.campaigns WHERE id=p_campaign FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
  SELECT * INTO prior FROM cairn.events WHERE campaign_id=c.id AND command_id=p_command;
  IF FOUND THEN
    IF prior.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'command ID reused with different payload'; END IF;
    RETURN prior.result;
  END IF;
  IF c.version<>p_expected THEN RAISE EXCEPTION 'version conflict: current %',c.version USING ERRCODE='40001'; END IF;
  SELECT * INTO f FROM cairn.fighters WHERE campaign_id=c.id AND generation=c.hero_generation;
  IF NOT FOUND OR c.lifecycle_status<>'open' OR c.health=0 OR f.unit->>'status'<>'ready'
     OR f.pending_at IS NOT NULL OR f.foe IS NOT NULL
     OR EXISTS(SELECT 1 FROM cairn.encounters WHERE campaign_id=c.id AND status='active') THEN
    RAISE EXCEPTION 'need a ready hero outside combat with no outstanding pack loss';
  END IF;
  IF jsonb_typeof(p_data->'key') IS DISTINCT FROM 'string' OR who COLLATE "C" !~ '^[a-z][a-z0-9_]{0,39}$' THEN
    RAISE EXCEPTION 'expected a party member key'; END IF;
  IF p_kind IN ('hire','mount','ally_rest','ally_care') AND
      (EXISTS(SELECT FROM cairn.dungeons WHERE campaign_id=c.id AND generation=c.hero_generation AND active)
       OR EXISTS(SELECT FROM cairn.expeditions WHERE campaign_id=c.id AND generation=c.hero_generation AND active)) THEN
    RAISE EXCEPTION 'need a safe stop outside an active expedition or dungeon'; END IF;
  SELECT * INTO a FROM cairn.allies WHERE campaign_id=c.id AND generation=c.hero_generation AND key=who;
  IF p_kind IN ('hire','mount') THEN
    IF FOUND OR jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string' OR NOT cairn.has_content(p_data->>'name')
       OR length(p_data->>'name')>100 OR jsonb_typeof(p_data->'role') IS DISTINCT FROM 'string' THEN
      RAISE EXCEPTION 'use a new key, name and known role'; END IF;
    a.campaign_id := c.id;
    a.generation := c.hero_generation;
    a.key := who;
    a.name := btrim(p_data->>'name');
    a.role := p_data->>'role';
    a.cargo := '{}';
  ELSIF NOT FOUND OR a.unit->>'status' NOT IN ('ready','dead') THEN RAISE EXCEPTION 'unknown party member';
  END IF;
  IF p_kind NOT IN ('hire','mount','retrieve','dismiss') AND a.unit->>'status'<>'ready' THEN
    RAISE EXCEPTION 'this ally is no longer alive'; END IF;
  service := cairn.ally_available(a,c.elapsed_hours);
  IF p_kind IN ('ally_save','ally_rest','ally_care','stow','saddle') AND NOT service THEN
    RAISE EXCEPTION 'renew, feed or rest this ally first'; END IF;
  IF p_kind IN ('hire','renew') THEN
    IF jsonb_typeof(p_data->'days') IS DISTINCT FROM 'number' OR p_data->>'days' !~ '^([1-9]|[12][0-9]|30)$' THEN
      RAISE EXCEPTION 'choose one to thirty days'; END IF;
    days := (p_data->>'days')::int;
  END IF;
  CASE p_kind
    WHEN 'hire','renew' THEN
      IF p_kind='hire' THEN
        IF p_data-ARRAY['key','role','name','days']<>'{}'::jsonb THEN RAISE EXCEPTION 'unexpected hire fields'; END IF;
        SELECT rate INTO a.rate FROM cairn.hire_roles WHERE role=a.role;
        IF NOT FOUND THEN RAISE EXCEPTION 'unknown hireling role'; END IF;
        a.kind := 'hireling';
        a.capacity := 10;
      ELSIF p_data-ARRAY['key','days']<>'{}'::jsonb OR a.kind<>'hireling' THEN
        RAISE EXCEPTION 'renew only a hireling by key and days'; END IF;
      fee := days*a.rate;
      IF c.coins<fee THEN RAISE EXCEPTION 'insufficient funds for wages'; END IF;
      a.paid_until := greatest(c.elapsed_hours::bigint,a.paid_until)+days*24;
      IF p_kind='hire' THEN
        stats := cairn.roll_hireling(a.role);
        a.unit := stats->'unit';
        a.profile := stats-'unit';
      END IF;
      detail := jsonb_build_object('rate',a.rate,'paid_until',a.paid_until,'days',days,'paid',fee);
    WHEN 'mount' THEN
      IF p_data-ARRAY['key','role','name']<>'{}'::jsonb OR a.role NOT IN ('horse','mule') THEN
        RAISE EXCEPTION 'expected a horse or mule'; END IF;
      fee := CASE a.role WHEN 'horse' THEN 75 ELSE 30 END;
      IF c.coins<fee THEN RAISE EXCEPTION 'insufficient funds for this mount'; END IF;
      a.kind := 'mount';
      a.rate := 0;
      a.capacity := CASE a.role WHEN 'horse' THEN 4 ELSE 6 END;
      a.unit := '{"str":null,"dex":null,"wil":null,"hp":null,"max_hp":null,"armor":0,
                  "die":null,"second_die":null,"gear":{},"scars":[],"status":"ready"}';
      a.profile := jsonb_build_object('notes',CASE a.role WHEN 'mule' THEN 'Langsames Maultier.' ELSE 'Reitpferd.' END);
      detail := jsonb_build_object('paid',fee);
    WHEN 'ally_stats' THEN
      stats := p_data-'key';
      IF a.kind='hireling' OR a.role IN ('ghost_pet','glowsnail') OR stats='{}'::jsonb
         OR stats-ARRAY['str','dex','wil','hp','die']<>'{}'::jsonb THEN
        RAISE EXCEPTION 'only missing animal stats can be set'; END IF;
      FOR field IN SELECT jsonb_object_keys(stats) LOOP
        IF a.unit->>field IS NOT NULL OR jsonb_typeof(stats->field)<>'number' OR stats->>field !~ '^([1-9]|1[0-9]|20)$'
           OR (field='die' AND stats->>field NOT IN ('4','6','8','10','12')) THEN
          RAISE EXCEPTION 'expected a previously unspecified animal attribute, HP or damage die'; END IF;
        a.unit := a.unit||jsonb_build_object(field,stats->field);
        IF field<>'die' THEN a.unit := a.unit||jsonb_build_object('max_'||field,stats->field); END IF;
      END LOOP;
      a.profile := a.profile||jsonb_build_object('assigned',coalesce(a.profile->'assigned','{}')||stats);
      detail := stats;
    WHEN 'ally_save' THEN
      field := p_data->>'attribute';
      IF field IS NULL OR field NOT IN ('str','dex','wil') OR p_data-ARRAY['key','attribute']<>'{}'::jsonb
         OR a.unit->>field IS NULL THEN RAISE EXCEPTION 'expected a known ally attribute'; END IF;
      target := (a.unit->>field)::int;
      rolled := cairn.die(20);
      detail := jsonb_build_object('attribute',field,'roll',rolled,'target',target,
        'success',cairn.save_success(rolled,least(20,target)));
      outcome := CASE WHEN detail->>'success'='true' THEN 'success' ELSE 'failure' END;
    WHEN 'ally_rest' THEN
      IF p_data-'key'<>'{"safe_water":true}'::jsonb OR a.unit->>'hp' IS NULL
         OR a.unit->'hp'=a.unit->'max_hp' OR (a.kind='hireling' AND cairn.ally_load(a)=10) THEN
        RAISE EXCEPTION 'need safe water, missing HP and room to recover'; END IF;
      a.unit := jsonb_set(a.unit,'{hp}',a.unit->'max_hp');
      detail := jsonb_build_object('hp',a.unit->'hp');
    WHEN 'ally_care' THEN
      IF p_data-'key'<>'{"supplied_healer":true}'::jsonb OR a.unit->>'str' IS NULL
         OR a.unit->'str'=a.unit->'max_str' OR f.unit->>'deprived'='true' THEN
        RAISE EXCEPTION 'require STR loss, adequate supplies and a full week with a healer'; END IF;
      a.unit := jsonb_set(a.unit,'{str}',a.unit->'max_str');
      c.elapsed_hours := c.elapsed_hours+168;
      detail := jsonb_build_object('str',a.unit->'str','time_advanced',168);
    WHEN 'saddle' THEN
      IF p_data-ARRAY['key','mode']<>'{}'::jsonb THEN RAISE EXCEPTION 'unexpected fields'; END IF;
      IF a.role='horse' AND a.profile @> '{"origin":17,"variant":3}'::jsonb THEN
        desired := CASE p_data->>'mode' WHEN 'single' THEN 6 WHEN 'double' THEN 2 END;
      ELSIF a.role='donkey' AND a.profile->>'origin'='4' THEN
        desired := CASE p_data->>'mode' WHEN 'single' THEN 4 WHEN 'wagon' THEN 2 END;
      END IF;
      IF desired IS NULL OR desired=a.capacity OR desired<cairn.ally_load(a) THEN RAISE EXCEPTION 'check the mount, load and new mode'; END IF;
      a.capacity := desired;
      detail := jsonb_build_object('capacity',desired);
    WHEN 'feed_ally' THEN
      IF p_data-'key'='{"fodder":true}'::jsonb AND a.kind='mount' AND a.unit->'hungry'='true'::jsonb THEN
        detail:=jsonb_build_object('feed_left',cairn.spend_power_item(c.id,c.hero_generation,'animal_feed'));
        a.unit:=a.unit-'hungry';
      ELSE
      IF p_data-'key'<>'{}'::jsonb OR a.unit->'hungry' IS DISTINCT FROM 'true'::jsonb OR c.supplies=0 THEN
        RAISE EXCEPTION 'need a hungry party member and one meal'; END IF;
      a.unit := a.unit-'hungry';
      c.supplies := c.supplies-1;
      detail := '{"supplies_used":1}';
      END IF;
    WHEN 'stow','retrieve' THEN
      code := p_data->>'item';
      IF p_data-ARRAY['key','item','quantity']<>'{}'::jsonb OR jsonb_typeof(p_data->'item') IS DISTINCT FROM 'string'
         OR jsonb_typeof(p_data->'quantity') IS DISTINCT FROM 'number' OR p_data->>'quantity' !~ '^([1-9]|10)$'
         OR a.capacity=0 OR code='kit_leuchtschnecke' OR NOT EXISTS(SELECT FROM cairn.slot_catalog catalog WHERE catalog.code=p_data->>'item')
        THEN RAISE EXCEPTION 'expected a carrier and 1 to 10 ordinary items'; END IF;
      qty := (p_data->>'quantity')::int;
      SELECT coalesce((SELECT i.quantity FROM cairn.inventory i WHERE i.campaign_id=c.id AND i.item_code=code),0) INTO held;
      stored := coalesce((a.cargo->>code)::int,0);
      IF p_kind='stow' THEN
        IF qty>held OR stored+qty+(SELECT count(*) FROM jsonb_each_text(a.unit->'gear') WHERE value=code)>10 THEN
          RAISE EXCEPTION 'insufficient items or stack too large'; END IF;
        IF EXISTS(SELECT FROM cairn.character_origins o CROSS JOIN LATERAL jsonb_array_elements(o.data->'kit') k
            WHERE o.campaign_id=c.id AND o.generation=c.hero_generation AND o.confirmed
              AND k ? 'bound' AND k->>'code'=code) THEN RAISE EXCEPTION 'a bound item stays with this hero'; END IF;
        IF qty=held AND EXISTS(SELECT FROM cairn.dungeons d WHERE d.campaign_id=c.id AND d.generation=c.hero_generation
          AND ((code='torch' AND (d.torch_spent>0 OR d.light='torch')) OR (code='kit_olkanne' AND d.oil_spent>0)
             OR (code='storm_lamp' AND d.light='lamp'))) THEN
          RAISE EXCEPTION 'burning lights and partly used fuel stay with the hero'; END IF;
        a.cargo := a.cargo||jsonb_build_object(code,stored+qty);
        IF held=qty THEN DELETE FROM cairn.inventory WHERE campaign_id=c.id AND item_code=code;
        ELSE UPDATE cairn.inventory SET quantity=quantity-qty WHERE campaign_id=c.id AND item_code=code; END IF;
        PERFORM cairn.loadout(c.id,f.unit->'gear');
      ELSE
        -- Recovery of the hero's own baggage is possible on expiry or
        -- death. The Warden establishes physical access before retrieval.
        IF qty>stored OR held+qty>10 OR NOT cairn.fits(c.id,code,qty,c.coins) THEN
          RAISE EXCEPTION 'check cargo and room in the hero pack'; END IF;
        IF stored=qty THEN a.cargo := a.cargo-code;
        ELSE a.cargo := a.cargo||jsonb_build_object(code,stored-qty); END IF;
        INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES(c.id,code,qty)
          ON CONFLICT(campaign_id,item_code) DO UPDATE SET quantity=cairn.inventory.quantity+excluded.quantity;
      END IF;
      used := cairn.ally_load(a);
      IF p_kind='stow' AND used>a.capacity THEN RAISE EXCEPTION 'carrier capacity exceeded'; END IF;
      IF used=10 AND a.kind='hireling' THEN a.unit := jsonb_set(a.unit,'{hp}','0'::jsonb); END IF;
      detail := jsonb_build_object('item',code,'quantity',qty,'used',used);
    WHEN 'dismiss' THEN
      IF p_data-'key'<>'{"confirm":true}'::jsonb OR a.cargo<>'{}'::jsonb OR a.role='glowsnail' THEN
        RAISE EXCEPTION 'return all cargo and confirm dismissal, carried pets follow their item'; END IF;
      a.unit := a.unit||'{"status":"dismissed"}'::jsonb;
      outcome := 'dismissed';
    ELSE RAISE EXCEPTION 'unknown party command';
  END CASE;
  c.coins := c.coins-fee;
  INSERT INTO cairn.allies SELECT a.*
    ON CONFLICT(campaign_id,generation,key) DO UPDATE SET paid_until=excluded.paid_until,capacity=excluded.capacity,
      unit=excluded.unit,cargo=excluded.cargo,profile=excluded.profile;
  UPDATE cairn.campaigns SET version=version+1,coins=c.coins,supplies=c.supplies,elapsed_hours=c.elapsed_hours
    WHERE id=c.id RETURNING * INTO c;
  detail := detail||jsonb_build_object('key',who);
  res := jsonb_build_object('kind',p_kind,'text',p_text,'outcome',outcome,'detail',detail,'state',to_jsonb(c));
  INSERT INTO cairn.events(campaign_id,version,command_id,request,result)
    VALUES(c.id,c.version,p_command,req,res);
  RETURN res;
END $$;

CREATE OR REPLACE FUNCTION cairn.sync_party() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE kind text := NEW.request->>'kind'; gen int;
BEGIN
  IF NEW.version=0 OR kind IN ('replace','retire','close') THEN RETURN NEW; END IF;
  SELECT hero_generation INTO STRICT gen FROM cairn.campaigns WHERE id=NEW.campaign_id;
  IF kind='finish' THEN
    INSERT INTO cairn.vehicles(campaign_id,generation,key,kind)
      SELECT campaign_id,generation,key,key FROM cairn.origin_vehicles
        WHERE campaign_id=NEW.campaign_id AND generation=gen;
    INSERT INTO cairn.allies(campaign_id,generation,key,kind,name,role,capacity,unit,profile)
      SELECT o.campaign_id,o.generation,x.key,x.kind,x.name,x.key,x.capacity,x.unit,
        jsonb_build_object('origin',o.data->'id','notes',x.notes,'variant',o.data#>'{stories,1,face}')
      FROM cairn.character_origins o CROSS JOIN LATERAL cairn.origin_allies(o.data) x
      WHERE o.campaign_id=NEW.campaign_id AND o.generation=gen AND o.confirmed;
  END IF;
  IF kind IN ('finish','travel','wilderness') THEN
    UPDATE cairn.vehicles v SET parked=cairn.drop_site(NEW.campaign_id)
      WHERE campaign_id=NEW.campaign_id AND generation=gen AND v.kind='cart' AND NOT pulling AND parked IS NULL;
  END IF;
  -- The glowsnail is also a carried item. It can leave the inventory
  -- through a loss, payment or sale, never creating a second slot.
  IF EXISTS(SELECT FROM cairn.allies a WHERE a.campaign_id=NEW.campaign_id AND a.generation=gen
    AND a.role='glowsnail' AND a.unit->>'status' IN ('ready','away')) THEN
    UPDATE cairn.allies a SET unit=jsonb_set(a.unit,'{status}',CASE WHEN EXISTS(
      SELECT FROM cairn.inventory WHERE campaign_id=NEW.campaign_id AND item_code='kit_leuchtschnecke')
      THEN '"ready"'::jsonb ELSE '"away"'::jsonb END)
    WHERE a.campaign_id=NEW.campaign_id AND a.generation=gen AND a.role='glowsnail'
      AND a.unit->>'status' IN ('ready','away');
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION cairn.guard_power_stock() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE gen int; cmd text := NEW.request->>'kind';
BEGIN
  IF NEW.version=0 OR cmd IN ('replace','retire','close') THEN RETURN NEW; END IF;
  SELECT hero_generation INTO STRICT gen FROM cairn.campaigns WHERE id=NEW.campaign_id;
  IF cmd IN ('stow','load_vehicle') AND EXISTS(
    SELECT FROM cairn.power_charges u LEFT JOIN cairn.power_stock s
      ON s.campaign_id=u.campaign_id AND s.generation=u.generation AND s.item=u.item
      WHERE u.campaign_id=NEW.campaign_id AND u.generation=gen AND u.item=NEW.request#>>'{data,item}'
        AND (s.item IS NULL OR s.remaining<0)) THEN
    RAISE EXCEPTION 'keep the opened package with its owner'; END IF;
  DELETE FROM cairn.power_charges u WHERE u.campaign_id=NEW.campaign_id AND u.generation=gen
    AND NOT EXISTS(SELECT FROM cairn.inventory i WHERE i.campaign_id=u.campaign_id AND i.item_code=u.item);
  -- An extinguished helmet can be discarded. Clamp spent candles to
  -- the number of helmets actually left after a voluntary loss.
  UPDATE cairn.power_charges u SET spent=6*i.quantity FROM cairn.inventory i
    WHERE u.campaign_id=NEW.campaign_id AND u.generation=gen AND u.item='kit_kerzenhelm_mit_schwachem_licht'
      AND i.campaign_id=u.campaign_id AND i.item_code=u.item AND u.spent>6*i.quantity;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION cairn.new_group(d jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog AS $$
DECLARE roster jsonb := '{}'; k text; u jsonb; field text;
BEGIN
  IF jsonb_typeof(d->'members') IS DISTINCT FROM 'object'
    OR d-ARRAY['name','members','leader']<>'{}'
    OR jsonb_typeof(d->'name') IS DISTINCT FROM 'string' OR NOT cairn.has_content(d->>'name')
    OR length(d->>'name')>100 THEN RAISE EXCEPTION 'expected a group name and members'; END IF;
  IF (SELECT count(*) FROM jsonb_object_keys(d->'members')) NOT BETWEEN 2 AND 24
     OR (d ? 'leader' AND (jsonb_typeof(d->'leader')<>'string' OR NOT ((d->'members') ? (d->>'leader')))) THEN
     RAISE EXCEPTION 'need 2 to 24 foes and an optional leader from this group'; END IF;
  FOR k,u IN SELECT * FROM jsonb_each(d->'members') LOOP
    IF k COLLATE "C" !~ '^[a-z][a-z0-9_]{0,39}$' OR jsonb_typeof(u)<>'object'
       OR jsonb_typeof(u->'name') IS DISTINCT FROM 'string' OR NOT cairn.has_content(u->>'name')
       OR length(u->>'name')>100 OR u-ARRAY['name','hp','str','wil','armor','die','second_die','detachment','blast','weapon_type','melee']<>'{}'
       OR (u?'melee' AND u->'melee'<>'true')
       OR (u?'weapon_type' AND (jsonb_typeof(u->'weapon_type')<>'string' OR NOT cairn.has_content(u->>'weapon_type') OR length(u->>'weapon_type')>300)) OR (u ? 'detachment' AND u->'detachment'<>'true') OR (u ? 'blast' AND u->'blast'<>'true') THEN
      RAISE EXCEPTION 'invalid member key, name or fields'; END IF;
    FOREACH field IN ARRAY ARRAY['str','wil','hp','die','armor','second_die'] LOOP
      IF field='second_die' AND NOT u ? field THEN CONTINUE; END IF;
      IF jsonb_typeof(u->field) IS DISTINCT FROM 'number' OR u->>field !~ '^[0-9]{1,2}$' THEN
        RAISE EXCEPTION 'invalid member % field %',k,field; END IF;
    END LOOP;
    IF (u->>'str')::int NOT BETWEEN 1 AND 20 OR (u->>'wil')::int NOT BETWEEN 1 AND 20
       OR (u->>'armor')::int>3 OR (u->>'die')::int NOT IN (4,6,8,10,12)
       OR (u->>'second_die')::int NOT IN (4,6,8,10,12) THEN RAISE EXCEPTION 'invalid enemy scores'; END IF;
    roster := roster||jsonb_build_object(k,u||'{"status":"ready"}'::jsonb);
  END LOOP;
  RETURN d||jsonb_build_object('members',roster,'round',1,'status','ready','first',false,'half',false);
END $$;

CREATE OR REPLACE FUNCTION cairn.group_targets(c cairn.campaigns,g jsonb,targets jsonb)
RETURNS void LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE k text; dest text;
BEGIN
  IF jsonb_typeof(targets) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'expected a targets object'; END IF;
  FOR k,dest IN SELECT * FROM jsonb_each_text(targets) LOOP
    IF g#>>ARRAY['members',k,'status'] IS DISTINCT FROM 'ready' OR jsonb_typeof(targets->k) NOT IN ('array','string') THEN
      RAISE EXCEPTION 'invalid counter declaration'; END IF;
    IF jsonb_typeof(targets->k)='array' THEN
      IF NOT (g#>ARRAY['members',k] @> '{"blast":true}' OR g#>ARRAY['members',k] @> '{"detachment":true}') THEN
        RAISE EXCEPTION 'counter has no blast'; END IF;
      PERFORM cairn.area_members(c,targets->k);
      CONTINUE;
    END IF;
    IF dest<>'@' THEN PERFORM cairn.battle_ally(c,dest,false,false); END IF;
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION cairn.group_counter(c cairn.campaigns,hero jsonb,g jsonb,targets jsonb,response text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
  RETURN cairn.area_volley(c,hero,g->'members',targets,response);
END $$;

CREATE OR REPLACE FUNCTION cairn.party_blow(c cairn.campaigns, p_keys jsonb, hero jsonb, enemy jsonb, mode text,
  falcon_bite boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SET search_path=pg_catalog AS $$
DECLARE
  units jsonb := '{}'; rolls jsonb := '[]'; k text; u jsonb;
  hero_dice int[]; other_dice int[]; highest int;
BEGIN
  IF falcon_bite AND (p_keys ? 'falcon') IS NOT TRUE THEN
    RAISE EXCEPTION 'a bite requires the falcon among the attackers'; END IF;
  IF p_keys IS NULL THEN RETURN cairn.blow(hero,enemy,false,mode); END IF;
  IF jsonb_typeof(p_keys)<>'array' OR p_keys='[]'::jsonb THEN
    RAISE EXCEPTION 'declare a nonempty list of allies'; END IF;
  IF EXISTS(SELECT FROM jsonb_array_elements(p_keys) e WHERE jsonb_typeof(e)<>'string') THEN
    RAISE EXCEPTION 'expected ally keys'; END IF;
  FOR k IN SELECT value FROM jsonb_array_elements_text(p_keys) LOOP
    IF units ? k THEN RAISE EXCEPTION 'duplicate ally'; END IF;
    SELECT x.unit INTO u FROM cairn.allies x
      WHERE x.campaign_id=c.id AND x.generation=c.hero_generation AND x.key=k
        AND (NOT falcon_bite OR k<>'falcon'
          OR (x.kind='companion' AND x.role='falcon' AND x.profile->>'origin'='7'))
        AND cairn.ally_available(x,c.elapsed_hours);
    IF NOT FOUND OR (u->>'die') IS NULL OR u->>'die' NOT IN ('4','6','8','10','12')
       OR coalesce(u->>'second_die','0') NOT IN ('0','4','6','8','10','12') THEN
      RAISE EXCEPTION 'each ally must be available with a known attack'; END IF;
    -- The Fletchwind falcon can bite instead of using both claws.
    -- This changes only the declared attack, never the stored animal.
    IF falcon_bite AND k='falcon' THEN u := u||'{"die":8,"second_die":0}'::jsonb; END IF;
    units := units||jsonb_build_object(k,u);
  END LOOP;
  hero_dice := cairn.weapon_dice(hero,mode);
  highest := greatest(hero_dice[1],hero_dice[2]);
  FOR k IN SELECT value FROM jsonb_array_elements_text(p_keys) LOOP
    other_dice := cairn.weapon_dice(units->k,CASE WHEN enemy @> '{"detachment":true}' THEN 'impaired' ELSE 'normal' END);
    highest := greatest(highest,other_dice[1],other_dice[2]);
    rolls := rolls||jsonb_build_array(jsonb_build_object('key',k,'dice',other_dice));
  END LOOP;
  RETURN cairn.resolve_damage(enemy,highest,false)
         || jsonb_build_object('dice',hero_dice,'mode',mode,'allies',rolls)
         || CASE WHEN falcon_bite THEN '{"falcon_bite":true}' ELSE '{}' END::jsonb;
END $$;

CREATE OR REPLACE FUNCTION cairn.group_attack(c cairn.campaigns,hero jsonb,g jsonb,d jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  actors jsonb := jsonb_build_object('@',hero);
  aims jsonb := coalesce(d->'support','{}'::jsonb);
  faces int[]; weapon text; hits jsonb; k text; dest text; hit jsonb; dmg jsonb; morale jsonb;
  mode text := coalesce(d->>'mode','normal');
BEGIN
  IF d-ARRAY['target','support','mode','draw','falcon_bite','blast']<>'{}'
    OR jsonb_typeof(d->'target') IS DISTINCT FROM 'string' OR jsonb_typeof(aims)<>'object'
    OR aims ? '@' OR (d ? 'mode' AND jsonb_typeof(d->'mode')<>'string')
    OR mode NOT IN ('normal','impaired','enhanced')
    OR (d ? 'falcon_bite' AND (d->'falcon_bite'<>'true'::jsonb OR NOT aims ? 'falcon')) THEN
    RAISE EXCEPTION 'choose one target and optional support by ally key'; END IF;
  aims := aims||jsonb_build_object('@',d->>'target');
  FOR k,dest IN SELECT * FROM jsonb_each_text(aims) LOOP
    IF jsonb_typeof(aims->k)<>'string' OR g#>>ARRAY['members',dest,'status'] IS DISTINCT FROM 'ready' THEN
      RAISE EXCEPTION 'invalid attack target'; END IF;
    IF k<>'@' THEN
      actors := actors||jsonb_build_object(k,cairn.battle_ally(c,k,true,k='falcon' AND d ? 'falcon_bite'));
    END IF;
  END LOOP;
  IF d ? 'blast' THEN
    IF jsonb_typeof(d->'blast')<>'array' THEN RAISE EXCEPTION 'expected additional blast targets'; END IF;
    IF jsonb_array_length(d->'blast') NOT BETWEEN 1 AND 23 OR d->'blast' ? (d->>'target')
       OR EXISTS(SELECT FROM jsonb_array_elements(d->'blast') x WHERE jsonb_typeof(x)<>'string')
       OR (SELECT count(DISTINCT b) FROM jsonb_array_elements_text(d->'blast') x(b))<>jsonb_array_length(d->'blast')
       OR EXISTS(SELECT FROM jsonb_array_elements_text(d->'blast') x(b)
           WHERE g#>>ARRAY['members',b,'status'] IS DISTINCT FROM 'ready') THEN
      RAISE EXCEPTION 'expected distinct additional active targets'; END IF;
    IF NOT cairn.has_blast(c,hero,g) THEN
      RAISE EXCEPTION 'need one equipped blast weapon or the opening war bow shot'; END IF;
  END IF;
  IF hero->>'panicked'='true' THEN mode := 'impaired'; END IF;
  hits := cairn.volley(actors,aims,(SELECT jsonb_object_agg(a.key,CASE
    WHEN g#>ARRAY['members',a.value] @> '{"detachment":true}' AND (a.key<>'@' OR NOT cairn.has_blast(c,hero,g))
    THEN 'impaired' WHEN a.key='@' THEN mode ELSE 'normal' END) FROM jsonb_each_text(aims) a));
  FOR dest IN SELECT value FROM jsonb_array_elements_text(d->'blast') LOOP
    faces := cairn.weapon_dice(hero,mode);
    hit := hits->dest;
    hits := hits||jsonb_build_object(dest,jsonb_build_object(
      'highest',greatest((hit->>'highest')::int,faces[1],faces[2]),
      'dice',coalesce(hit->'dice','{}'::jsonb)||jsonb_build_object('@',faces)));
  END LOOP;
  FOR dest,hit IN SELECT * FROM jsonb_each(hits) LOOP
    -- Group NPCs follow the NPC critical rule, without lone-foe morale.
    dmg := cairn.combat_damage(g#>ARRAY['members',dest],(hit->>'highest')::int,'ally');
    g := jsonb_set(g,ARRAY['members',dest],dmg->'unit');
    hits := jsonb_set(hits,ARRAY[dest],hit||(dmg-'unit'));
  END LOOP;
  morale := cairn.group_morale(g);
  g := morale->'group';
  IF NOT EXISTS(SELECT FROM jsonb_each(g->'members') x WHERE x.value->>'status'='ready') THEN
    g := g||'{"status":"defeated"}'::jsonb;
  END IF;
  RETURN jsonb_build_object('group',g,'attacks',hits,'morale',morale-'group');
END $$;

CREATE OR REPLACE FUNCTION cairn.guard_dungeon() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  kind text := NEW.request->>'kind';
  d cairn.dungeons; f cairn.fighters;
  in_duel boolean;
BEGIN
  IF NEW.version=0 OR kind IN ('replace','retire','close') THEN RETURN NEW; END IF;
  SELECT x.* INTO f FROM cairn.fighters x JOIN cairn.campaigns c
    ON c.id=x.campaign_id AND c.hero_generation=x.generation WHERE c.id=NEW.campaign_id;
  IF NOT FOUND THEN RETURN NEW; END IF;
  IF f.unit->>'panicked'='true' AND (f.unit->>'hp')::int>0 THEN
    UPDATE cairn.fighters SET unit=jsonb_set(unit,'{hp}','0'::jsonb)
      WHERE campaign_id=f.campaign_id AND generation=f.generation;
  END IF;
  IF (f.unit->>'dex'='0' OR f.unit->>'wil'='0') AND kind NOT IN
      ('harm','shift','break_vow','trap','delve','rescue','scene','care','camp','relieve','release','expire','aid','heal_scar') THEN
    RAISE EXCEPTION 'attribute at zero, outside assistance required';
  END IF;
  SELECT * INTO d FROM cairn.dungeons
    WHERE campaign_id=f.campaign_id AND generation=f.generation AND active;
  IF NOT FOUND OR NEW.request->>'api'='dungeon_action' THEN RETURN NEW; END IF;
  IF kind IN ('camp','rest','breathe','care','wait','travel','explore','skip_camp') THEN
    RAISE EXCEPTION 'use dungeon turns and lit rest until outside';
  END IF;
  in_duel := kind IN ('shift','influence','maneuver','attack','escape','cast','calm','reload') AND
             (f.foe IS NOT NULL OR NEW.result ? 'final_foe');
  IF d.pending IS NOT NULL AND NOT in_duel AND kind NOT IN
      ('scene','release','aid','expire','heal_scar','panic','recover') THEN
    RAISE EXCEPTION 'resolve the pending dungeon event before continuing';
  END IF;
  IF kind='fight' OR (kind IN ('cast','calm') AND NOT in_duel) THEN
    d := cairn.dungeon_cycle(d,jsonb_build_object('action',kind,'text',left(NEW.request->>'text',240),
       'noisy',coalesce((NEW.request#>>'{data,noisy}')::boolean,false)),f.unit->>'status'='dead');
    UPDATE cairn.dungeons SET turns=d.turns,room_turns=d.room_turns,
        pending=d.pending,last_event=d.last_event,last_action=d.last_action
      WHERE campaign_id=f.campaign_id AND generation=f.generation;
    NEW.result := NEW.result||jsonb_build_object('dungeon_turn',d.turns,
      'dungeon_event',CASE WHEN (d.last_event->>'turn')::int=d.turns THEN d.last_event END);
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION cairn.power_choices(p_id uuid)
RETURNS TABLE(key text,de text,item text,remaining int,fatigue int,period text,
              duration int,argument text,healing int,ready_in bigint,ready boolean)
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  WITH hero AS (
    SELECT c.id,c.hero_generation AS gen,c.elapsed_hours AS h,f.pack_fatigue AS tired,f.unit AS unit,
      (o.data->>'id')::int AS bg,(o.data#>>'{stories,0,face}')::int AS a,(o.data#>>'{stories,1,face}')::int AS b
    FROM cairn.campaigns c JOIN cairn.fighters f ON f.campaign_id=c.id AND f.generation=c.hero_generation
    LEFT JOIN cairn.character_origins o ON o.campaign_id=c.id AND o.generation=c.hero_generation AND o.confirmed
    WHERE c.id=p_id
  ), choices AS (
    SELECT k.*,NULL::int AS stock FROM hero h CROSS JOIN LATERAL (VALUES
      ('ghost_sense','Sinne des Geistertieres',NULL::text,1,NULL::text,0,NULL::text,0,
        h.bg=1 AND h.a=2 AND EXISTS(SELECT FROM cairn.allies x WHERE x.campaign_id=h.id AND x.generation=h.gen
          AND x.role='ghost_pet' AND cairn.ally_available(x,h.h))),
      ('animal_trait','Tiermerkmal annehmen',NULL,1,'day',0,'Merkmal',0,h.bg=3 AND h.b=6),
      ('ask_dead','Die Toten befragen','kit_krahenamulett',1,NULL,0,'Frage',0,h.bg=4 AND h.a=1),
      ('sap','Explosives Harz gewinnen','kit_zirbenbogen',0,'day',0,NULL,0,h.bg=7 AND h.b=3),
      ('ward','Schutzkreis von 50 Fuß Durchmesser','kit_garnamulett',0,'day',0,'Art',0,h.bg=10),
      ('true_name','Feenwesen zum Dienst rufen',NULL,0,'once',0,'Dienst',0,h.bg=11 AND h.a=6),
      ('charity','Nächstenliebe',NULL,-1,'day',0,NULL,0,h.bg=12 AND h.b=5 AND NOT h.unit?'broken_vow'),
      ('mask_off','Mythenmaske abnehmen','kit_mythenmaske',1,NULL,0,NULL,0,h.bg=13 AND h.b=5),
      ('break_glass','Wunderglas zerbrechen','kit_wunderglas',0,'24h',0,NULL,0,h.bg=13 AND h.b=6),
      ('echo','Echostein','kit_echostein',0,NULL,0,'Botschaft oder leer zum Abspielen',0,h.bg=1 AND h.b=4),
      ('whisper','Flüsterfläschchen','kit_flusterflaschchen',0,NULL,0,'Botschaft oder leer zum Öffnen',0,h.bg=20 AND h.b=4)
    ) AS k(code,label,required,cost,period,duration,arg,healing,applies)
    WHERE k.applies AND (k.required IS NULL OR EXISTS(
      SELECT FROM cairn.inventory i WHERE i.campaign_id=h.id AND i.item_code=k.required))
    UNION ALL
    SELECT s.item,s.name,s.item,CASE WHEN s.item='kit_sturmsamenextrakt' THEN 2 ELSE 0 END,
      NULL::text,CASE s.item WHEN 'kit_feuergel' THEN 8 WHEN 'kit_schonheitscreme' THEN 12
        WHEN 'kit_milchblume' THEN 1 WHEN 'kit_quecksilber' THEN 1
        WHEN 'kit_rittersporn' THEN 1 WHEN 'kit_sprossbecher' THEN 1 ELSE 0 END,
      CASE s.item WHEN 'kit_wundwachs' THEN 'fire oder chemical' WHEN 'kit_aqua_vita' THEN 'water nur zum Reinigen' END,
      CASE s.item WHEN 'kit_blutegel' THEN 1 WHEN 'kit_krauterbeutel_fur_str' THEN 1
        WHEN 'kit_heilsalbe' THEN 4 WHEN 'kit_heilsalbe_fur_w_str' THEN 4 WHEN 'kit_herzwurzsalbe' THEN 4
        WHEN 'kit_wurzelblute' THEN 6 WHEN 'kit_aqua_vita' THEN 6
        WHEN 'kit_wundwachs' THEN -1 WHEN 'kit_heiltrank' THEN -1 ELSE 0 END,
      true,s.remaining FROM cairn.power_stock s WHERE s.campaign_id=p_id
    UNION ALL
    SELECT 'oil','Gliedmaße ölen','kit_olkanne',0,NULL,0,NULL,0,true,6*i.quantity-coalesce(d.oil_spent,0)
      FROM hero h JOIN cairn.inventory i ON i.campaign_id=h.id AND i.item_code='kit_olkanne'
      LEFT JOIN cairn.dungeons d ON d.campaign_id=h.id AND d.generation=h.gen
      WHERE (h.bg=2 AND h.a=2) OR (h.bg=18 AND h.a=1)
  )
  SELECT k.code,k.label,k.required,k.stock,k.cost,k.period,k.duration,k.arg,k.healing,
    greatest(0,u.ready_at-h.h),
    (coalesce(k.stock,1)>0 AND (k.period IS DISTINCT FROM 'once' OR u.key IS NULL)
      AND (k.cost>=0 OR h.tired>0) AND coalesce(u.ready_at,0)<=h.h)
    FROM hero h CROSS JOIN choices k LEFT JOIN cairn.power_uses u ON u.campaign_id=h.id AND u.generation=h.gen AND u.key=k.code
$$;

UPDATE cairn.fighters f
SET unit=f.unit || CASE WHEN o.data->'bonds' @> '[{"face":15}]' THEN jsonb_build_object(
      'stone_since',coalesce((SELECT (e.result#>>'{state,elapsed_hours}')::int FROM cairn.events e
        WHERE e.campaign_id=c.id AND e.request->>'kind'='finish'
        AND e.version>=c.hero_started_version ORDER BY e.version DESC LIMIT 1),c.elapsed_hours))
      ELSE '{}'::jsonb END ||
    CASE WHEN o.data->>'id'='2' AND o.data#>>'{stories,0,face}'='5'
      THEN jsonb_build_object('armor',cairn.loadout(c.id,f.unit->'gear')->'armor') ELSE '{}'::jsonb END
FROM cairn.campaigns c JOIN cairn.character_origins o ON o.campaign_id=c.id AND o.generation=c.hero_generation
WHERE c.id=f.campaign_id AND f.generation=c.hero_generation AND o.confirmed AND c.lifecycle_status='open'
  AND f.unit->>'status'<>'dead' AND (o.data->'bonds' @> '[{"face":15}]'
    OR (o.data->>'id'='2' AND o.data#>>'{stories,0,face}'='5'));

CREATE TRIGGER wild_loss_light BEFORE INSERT ON cairn.events FOR EACH ROW
  WHEN (NEW.request->>'kind'='wild_event' AND NEW.request#>>'{data,choice}'='item')
  EXECUTE FUNCTION cairn.guard_light();

CREATE TRIGGER wild_loss_stock BEFORE INSERT ON cairn.events FOR EACH ROW
  WHEN (NEW.request->>'kind'='wild_event' AND NEW.request#>>'{data,choice}'='item')
  EXECUTE FUNCTION cairn.guard_power_stock();

CREATE TRIGGER vehicle_power_stock BEFORE INSERT ON cairn.events FOR EACH ROW
 WHEN (NEW.request->>'kind'='load_vehicle') EXECUTE FUNCTION cairn.guard_power_stock();

CREATE OR REPLACE VIEW cairn.instant_start AS
SELECT 20 AS api_version, gen_random_uuid() AS new_id,
  cairn.warden_intro() ||
  'Bei Bedarf lies SELECT cairn.play_help(''vald''); für die Welt von Vald und nach der Erschaffung SELECT * FROM cairn.origin_guide WHERE campaign_id=''ID'' ORDER BY story; für die konkreten Fähigkeiten. Lies dazu die Hilfe talente und prüfe turn.origin.bonds. '
  'Weitere Hilfen in play_help sind türen, talente, schutz, gelübde, gestalt, training, schaden, verbände, teilgruppen, reisewissen, markt und wagen. '
  'Bei unklarer Absicht frage nur dann nach neuem Spiel oder Fortsetzung, wenn es passende Spielstände gibt. '
  'Lass Teststände unangetastet. Ohne passenden Stand biete ein neues Spiel an. Bei mehreren Treffern lass den Spieler wählen. open_games zeigt bis zu 12 offene Spiele. '
  'Für eine Fortsetzung lies SELECT cairn.turn(''ID''); verwende turn.warden.guidance und turn.next. '
  'Nur bei fehlender Stufe frage einmal nach turn.warden.question und speichere die Antwort mit '
  'SELECT cairn.choose_difficulty(''ID'',VERSION,''STUFE''); lies turn danach neu. Laufende Notfälle zuerst klären. '
  'Für ein neues Spiel schlage Titel und Einstieg vor. Kläre diese und den Hintergrund mit dem Spieler. '
  'Lies SELECT cairn.play_help(''herkunft''); SELECT id,de,name FROM cairn.backgrounds ORDER BY id; '
  'Wahl 1 bis 20 oder "random" für W20. Ersetze STUFE durch leicht, mittel oder hart. Verwende new_id erst dann für '
  'SELECT cairn.play(''NEW_ID'',-1,''abenteuer'',''Anfangsszene'',''{"name":"Titel","background":"random","difficulty":"STUFE"}''); '
  'Bei origin.pending folge turn.next. Bleibe bis finish exakt bei der vereinbarten Ausgangslage ohne neue Spuren oder Ereignisse. '
  'Vor finish Werte, Geschichten, Bindungen, Omen, Gepäck und freiwilligen Tausch klären und Zustimmung abwarten. '
  'Pro Zug SELECT cairn.play(''ID'',VERSION,''AKTION'',''Beschreibung'',''{}''); mit turn.id, turn.version und passenden JSON-Daten. '
  'Verdopple Apostrophe in SQL-Texten. Bei Timeout exakt denselben Aufruf wiederholen, bei Versionskonflikt neu lesen und klären. '
  'Offensichtliches ist frei. Warne rechtzeitig vor Gefahr. Nenne vor einer Probe Risiko und Attribut. Nur Neon würfelt. '
  'Werte result einmal aus, prüfe turn und speichere neue Tatsachen mit scene. Keine Aktion ohne Spielerentscheidung. '
  'Lies passende Hilfe mit SELECT cairn.play_help(''spiel''); weitere Themen mit SELECT cairn.play_help(''?''); '
  'Vor Kampf, Reise, Verlies oder Magie jeweils kampf, wildnis, dungeon oder magie lesen. Prüfe turn.pack und turn.next. '
  'Frage vor Zahlungen und Verlusten nach. Handbuchpreise bei neuen Angeboten mit pricing guide nach Absprache. '
  'Details mit SELECT * FROM cairn.campaign_context WHERE id=''ID'';' AS instructions,
  (SELECT coalesce(jsonb_agg(x ORDER BY x.updated_at DESC, x.id),'[]'::jsonb) FROM
     (SELECT c.id,c.name,c.character_name,c.version,c.status,c.updated_at,
         coalesce((cairn.origin_summary(c.id)->>'pending')::boolean,false) AS creating, s.difficulty
      FROM cairn.campaign_context c LEFT JOIN cairn.warden_settings s ON s.campaign_id=c.id
      WHERE c.status <> 'closed' ORDER BY c.updated_at DESC,c.id LIMIT 12) x) AS open_games,
  (SELECT count(*) FROM cairn.campaigns WHERE lifecycle_status='open') AS open_count;

DO $$
DECLARE old_rules text;
BEGIN
  SELECT rules INTO STRICT old_rules FROM cairn.start_context;
  old_rules := cairn.warden_intro() ||
  'Bei Bedarf lies SELECT cairn.play_help(''vald''); für die Welt von Vald und nach der Erschaffung SELECT * FROM cairn.origin_guide WHERE campaign_id=''ID'' ORDER BY story; für die konkreten Fähigkeiten. Lies dazu die Hilfe talente und prüfe turn.origin.bonds. '
  'Weitere Hilfen in play_help sind türen, talente, schutz, gelübde, gestalt, training, schaden, verbände, teilgruppen, reisewissen, markt und wagen. ' ||
    substr(old_rules,length(cairn.warden_intro())+1);
  EXECUTE format($view$
    CREATE OR REPLACE VIEW cairn.start_context AS
    SELECT 20 AS api_version, %L::text AS rules,
           (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.updated_at DESC,c.id),'[]'::jsonb)
            FROM cairn.campaign_context c) AS campaigns
  $view$,old_rules);
END $$;

INSERT INTO cairn.schema_migrations(version) VALUES(20);
COMMIT;
