-- Original chat RPG: inventory and encounters, schema v2
BEGIN;

CREATE TABLE cairn.item_catalog (
 code text PRIMARY KEY CHECK(code ~ '^[a-z][a-z_]{0,39}$'),
 name text NOT NULL,
 weight integer NOT NULL CHECK(weight BETWEEN 1 AND 8),
 strike_bonus integer NOT NULL DEFAULT 0 CHECK(strike_bonus BETWEEN 0 AND 1)
);

INSERT INTO cairn.item_catalog(code,name,weight,strike_bonus) VALUES
 ('walking_staff','Wanderstab',2,1),('wood_axe','Holzaxt',2,1),('coil_rope','Seilbund',1,0),('storm_lamp','Sturmlampe',1,0),('trail_kit','Wegwerkzeug',2,0),('sealed_parcel','Versiegeltes Paket',1,0);

CREATE TABLE cairn.inventory (
 campaign_id uuid NOT NULL REFERENCES cairn.campaigns(id),
 item_code text NOT NULL REFERENCES cairn.item_catalog(code),
 quantity integer NOT NULL CHECK(quantity BETWEEN 1 AND 8),
 PRIMARY KEY(campaign_id,item_code)
);

CREATE TABLE cairn.encounters (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 campaign_id uuid NOT NULL REFERENCES cairn.campaigns(id),
 name text NOT NULL CHECK(length(btrim(name)) BETWEEN 1 AND 100),
 threat integer NOT NULL CHECK(threat BETWEEN 1 AND 6),
 remaining integer NOT NULL CHECK(remaining BETWEEN 0 AND threat),
 status text NOT NULL DEFAULT 'active' CHECK(status IN ('active','resolved','escaped','incapacitated')),
 opened_at_version integer NOT NULL CHECK(opened_at_version>=1),
 closed_at_version integer,
 CHECK((status='active')=(closed_at_version IS NULL)),
 CHECK(closed_at_version IS NULL OR closed_at_version>opened_at_version),
 CHECK((status='resolved')=(remaining=0))
);

CREATE UNIQUE INDEX one_active_encounter ON cairn.encounters(campaign_id) WHERE status='active';

CREATE FUNCTION cairn.inventory_snapshot(p_campaign uuid) RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT jsonb_build_object('capacity',8,'used',coalesce(sum(i.quantity*d.weight),0),'items',coalesce(jsonb_agg(jsonb_build_object('code',d.code,'name',d.name,'quantity',i.quantity,'weight',d.weight,'strike_bonus',d.strike_bonus) ORDER BY d.code) FILTER(WHERE d.code IS NOT NULL),'[]'::jsonb))
 FROM cairn.inventory i JOIN cairn.item_catalog d ON d.code=i.item_code WHERE i.campaign_id=p_campaign
$$;

CREATE FUNCTION cairn.active_encounter(p_campaign uuid) RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT to_jsonb(e) FROM cairn.encounters e WHERE campaign_id=p_campaign AND status='active'
$$;

CREATE FUNCTION cairn.manage(p_campaign uuid,p_expected integer,p_command uuid,p_kind text,p_text text,p_item text DEFAULT NULL,p_quantity integer DEFAULT NULL,p_foe text DEFAULT NULL,p_threat integer DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE c cairn.campaigns; previous cairn.events; e cairn.encounters; d cairn.item_catalog;
 req jsonb; res jsonb; hp integer; qty integer; used integer; d1 integer; d2 integer; score integer; result text; bonus integer:=0; active boolean; leftover integer; es text; encounter_result jsonb;
BEGIN
 IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS NULL OR p_text IS NULL OR length(btrim(p_text)) NOT BETWEEN 1 AND 4000 THEN RAISE EXCEPTION 'invalid command'; END IF;
 req:=jsonb_build_object('api','manage','expected',p_expected,'kind',p_kind,'text',p_text,'item',p_item,'quantity',p_quantity,'foe',p_foe,'threat',p_threat);
 SELECT * INTO c FROM cairn.campaigns WHERE id=p_campaign FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
 SELECT * INTO previous FROM cairn.events WHERE campaign_id=p_campaign AND command_id=p_command;
 IF FOUND THEN
  IF previous.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'command ID reused with different payload'; END IF;
  RETURN previous.result;
 END IF;
 IF c.version<>p_expected THEN RAISE EXCEPTION 'version conflict: current %',c.version USING ERRCODE='40001'; END IF;
 IF c.health=0 THEN RAISE EXCEPTION 'character incapacitated'; END IF;
 SELECT * INTO e FROM cairn.encounters WHERE campaign_id=p_campaign AND status='active';
 active:=FOUND; hp:=c.health;
 CASE p_kind
 WHEN 'take','drop' THEN
  IF active OR p_item IS NULL OR p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 8 OR p_foe IS NOT NULL OR p_threat IS NOT NULL THEN RAISE EXCEPTION 'invalid inventory action or active encounter'; END IF;
  SELECT * INTO d FROM cairn.item_catalog WHERE code=p_item;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown item'; END IF;
  SELECT quantity INTO qty FROM cairn.inventory WHERE campaign_id=p_campaign AND item_code=p_item;
  qty:=coalesce(qty,0);
  IF p_kind='take' THEN
   SELECT coalesce(sum(i.quantity*k.weight),0) INTO used FROM cairn.inventory i JOIN cairn.item_catalog k ON k.code=i.item_code WHERE i.campaign_id=p_campaign;
   IF used+p_quantity*d.weight>8 THEN RAISE EXCEPTION 'inventory capacity exceeded'; END IF;
   INSERT INTO cairn.inventory(campaign_id,item_code,quantity) VALUES(p_campaign,p_item,qty+p_quantity)
   ON CONFLICT(campaign_id,item_code) DO UPDATE SET quantity=excluded.quantity;
   result:='taken';
  ELSE
   IF qty<p_quantity THEN RAISE EXCEPTION 'insufficient quantity'; END IF;
   IF qty=p_quantity THEN DELETE FROM cairn.inventory WHERE campaign_id=p_campaign AND item_code=p_item;
   ELSE UPDATE cairn.inventory SET quantity=qty-p_quantity WHERE campaign_id=p_campaign AND item_code=p_item; END IF;
   result:='dropped';
  END IF;
 WHEN 'open_encounter' THEN
  IF active OR p_item IS NOT NULL OR p_quantity IS NOT NULL OR p_foe IS NULL OR length(btrim(p_foe)) NOT BETWEEN 1 AND 100 OR p_threat IS NULL OR p_threat NOT BETWEEN 1 AND 6 THEN RAISE EXCEPTION 'invalid encounter or already active'; END IF;
  INSERT INTO cairn.encounters(campaign_id,name,threat,remaining,opened_at_version) VALUES(p_campaign,p_foe,p_threat,p_threat,c.version+1) RETURNING * INTO e;
  encounter_result:=to_jsonb(e); result:='opened';
 WHEN 'strike','withdraw' THEN
  IF NOT active OR p_quantity IS NOT NULL OR p_foe IS NOT NULL OR p_threat IS NOT NULL OR (p_kind='withdraw' AND p_item IS NOT NULL) THEN RAISE EXCEPTION 'invalid conflict action or no active encounter'; END IF;
  IF p_item IS NOT NULL THEN
   SELECT k.strike_bonus INTO bonus FROM cairn.inventory i JOIN cairn.item_catalog k ON k.code=i.item_code WHERE i.campaign_id=p_campaign AND i.item_code=p_item;
   IF NOT FOUND OR bonus<>1 THEN RAISE EXCEPTION 'weapon not available'; END IF;
  END IF;
  d1:=floor(random()*6)::integer+1; d2:=floor(random()*6)::integer+1;
  score:=d1+d2+CASE WHEN p_kind='strike' THEN c.vigor+bonus ELSE c.finesse END; result:=cairn.outcome(score);
  leftover:=e.remaining; es:='active';
  IF result<>'success' THEN hp:=greatest(0,hp-CASE WHEN result='partial' THEN 1 ELSE 2 END); END IF;
  IF p_kind='strike' THEN
   leftover:=greatest(0,leftover-CASE result WHEN 'success' THEN 2 WHEN 'partial' THEN 1 ELSE 0 END);
   IF leftover=0 THEN es:='resolved'; ELSIF hp=0 THEN es:='incapacitated'; END IF;
  ELSE
   IF hp=0 THEN es:='incapacitated'; ELSIF result<>'setback' THEN es:='escaped'; END IF;
  END IF;
  UPDATE cairn.encounters SET remaining=leftover,status=es,closed_at_version=CASE WHEN es='active' THEN NULL ELSE c.version+1 END WHERE id=e.id RETURNING * INTO e;
  encounter_result:=to_jsonb(e);
 ELSE RAISE EXCEPTION 'unknown manage action';
 END CASE;
 UPDATE cairn.campaigns SET version=version+1,health=hp,updated_at=now() WHERE id=p_campaign RETURNING * INTO c;
 res:=jsonb_build_object('kind',p_kind,'text',p_text,'dice',CASE WHEN d1 IS NULL THEN '[]'::jsonb ELSE jsonb_build_array(d1,d2) END,'score',score,'outcome',result,'state',to_jsonb(c),'inventory',cairn.inventory_snapshot(p_campaign),'encounter',encounter_result);
 INSERT INTO cairn.events(campaign_id,version,command_id,request,result) VALUES(c.id,c.version,p_command,req,res);
 RETURN res;
END $$;

CREATE OR REPLACE FUNCTION cairn.act(p_campaign uuid,p_expected integer,p_command uuid,p_kind text,p_text text,p_attribute text DEFAULT NULL,p_cost text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE c cairn.campaigns; previous cairn.events; req jsonb; res jsonb; a integer; d1 integer; d2 integer; score integer; outcome text; hp integer; supply integer;
BEGIN
 IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS NULL OR p_text IS NULL OR length(btrim(p_text)) NOT BETWEEN 1 AND 4000 THEN RAISE EXCEPTION 'invalid command'; END IF;
 req := jsonb_build_object('expected',p_expected,'kind',p_kind,'text',p_text,'attribute',p_attribute,'cost',p_cost);
 SELECT * INTO c FROM cairn.campaigns WHERE id=p_campaign FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
 SELECT * INTO previous FROM cairn.events WHERE campaign_id=p_campaign AND command_id=p_command;
 IF FOUND THEN
  IF previous.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'command ID reused with different payload'; END IF;
  RETURN previous.result;
 END IF;
 IF c.version <> p_expected THEN RAISE EXCEPTION 'version conflict: current %',c.version USING ERRCODE='40001'; END IF;
 IF c.health=0 THEN RAISE EXCEPTION 'character incapacitated'; END IF;
 IF p_kind IN ('check','rest') AND EXISTS(SELECT 1 FROM cairn.encounters WHERE campaign_id=p_campaign AND status='active') THEN RAISE EXCEPTION 'resolve or withdraw from active encounter first'; END IF;
 hp := c.health; supply := c.supplies;
 CASE p_kind
 WHEN 'check' THEN
   IF p_attribute IS NULL OR p_attribute NOT IN ('vigor','finesse','insight') OR p_cost IS NULL OR p_cost NOT IN ('health','supplies') THEN RAISE EXCEPTION 'check needs valid attribute and risk'; END IF;
   IF p_cost='supplies' AND supply=0 THEN RAISE EXCEPTION 'no supplies to risk'; END IF;
   a := CASE p_attribute WHEN 'vigor' THEN c.vigor WHEN 'finesse' THEN c.finesse ELSE c.insight END;
   d1 := floor(random()*6)::integer+1; d2 := floor(random()*6)::integer+1;
   score := d1+d2+a; outcome := cairn.outcome(score);
   IF outcome <> 'success' THEN
    IF p_cost='health' THEN hp := greatest(0,hp-CASE WHEN outcome='partial' THEN 1 ELSE 2 END);
    ELSE supply := greatest(0,supply-CASE WHEN outcome='partial' THEN 1 ELSE 2 END); END IF;
   END IF;
 WHEN 'rest' THEN
   IF p_attribute IS NOT NULL OR p_cost IS NOT NULL THEN RAISE EXCEPTION 'unexpected parameters'; END IF;
   IF supply=0 OR hp=6 THEN RAISE EXCEPTION 'rest needs supplies and missing health'; END IF;
   supply := supply-1; hp := least(6,hp+2); outcome := 'rested';
 WHEN 'scene' THEN
   IF p_attribute IS NOT NULL OR p_cost IS NOT NULL THEN RAISE EXCEPTION 'unexpected parameters'; END IF;
   outcome := 'recorded';
 WHEN 'oracle' THEN
   IF p_attribute IS NOT NULL OR p_cost IS NOT NULL THEN RAISE EXCEPTION 'unexpected parameters'; END IF;
   d1 := floor(random()*6)::integer+1;
   outcome := (ARRAY['no_and','no','no_but','yes_but','yes','yes_and'])[d1];
 ELSE RAISE EXCEPTION 'unknown action kind';
 END CASE;
 UPDATE cairn.campaigns SET version=version+1,health=hp,supplies=supply,scene=CASE WHEN p_kind='scene' THEN p_text ELSE scene END,updated_at=now() WHERE id=p_campaign RETURNING * INTO c;
 res := jsonb_build_object('kind',p_kind,'text',p_text,'dice',CASE WHEN d2 IS NOT NULL THEN jsonb_build_array(d1,d2) WHEN d1 IS NOT NULL THEN jsonb_build_array(d1) ELSE '[]'::jsonb END,'score',score,'outcome',outcome,'state',to_jsonb(c));
 INSERT INTO cairn.events(campaign_id,version,command_id,request,result) VALUES(c.id,c.version,p_command,req,res);
 RETURN res;
END $$;

CREATE OR REPLACE VIEW cairn.campaign_context AS SELECT c.id,c.name,c.character_name,c.version,c.vigor,c.finesse,c.insight,c.health,c.supplies,c.scene,c.updated_at, CASE WHEN c.health=0 THEN 'incapacitated' ELSE 'active' END AS status, (SELECT coalesce(jsonb_agg(x ORDER BY x.version),'[]'::jsonb) FROM (SELECT e.version,e.result->>'kind' AS kind,e.result->>'text' AS text,e.result->>'outcome' AS outcome FROM cairn.events e WHERE e.campaign_id=c.id AND e.version>0 ORDER BY e.version DESC LIMIT 8) x) AS recent_events, cairn.inventory_snapshot(c.id) AS inventory, cairn.active_encounter(c.id) AS encounter FROM cairn.campaigns c;

CREATE OR REPLACE VIEW cairn.start_context AS SELECT 2 AS api_version, 'Original chat RPG prototype; not an implementation of the Cairn rules. Narrate in German. Select an existing campaign or ask the player to create a new one. Use the database for every mechanical outcome. State changes only through cairn.create_campaign, cairn.act and cairn.manage. Read the current version before acting. Determine attribute and risk before rolling and tell the player. A check uses 2d6 + attribute; 10+ success, 7-9 partial, <=6 setback. Partial costs 1, setback costs 2 health or supplies as declared. Rest uses 1 supply to heal up to 2 health, only when safe in the fiction. Scene records established facts; never use it to bypass a check or change resources. Oracle uses 1d6 for no_and/no/no_but/yes_but/yes/yes_and. Health 0 ends active play. Every action needs a fresh UUID; retry only with an identical payload and UUID. Never invent database results. Inventory capacity is 8 weight units. List cairn.item_catalog; narrator confirms fictional acquisition or loss before manage take/drop (item code and quantity). Manage open_encounter requires foe name and threat 1..6. During an encounter do not use ordinary check or rest. Strike rolls 2d6+vigor+1 if an owned weapon is selected; success reduces threat by 2, partial by 1, setback by 0. Withdraw rolls 2d6+finesse; success or partial escapes unless incapacitated. Partial costs 1 health, setback 2. At zero remaining threat the encounter is resolved; at zero health the character stops, even if the encounter is resolved. No take/drop during active encounter. Use fresh command UUID and latest version for manage. Read cairn.campaign_context to resume inventory and encounter.'::text AS rules, (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.updated_at DESC),'[]'::jsonb) FROM cairn.campaign_context c) AS campaigns;

INSERT INTO cairn.schema_migrations(version) VALUES(2);

COMMIT;
