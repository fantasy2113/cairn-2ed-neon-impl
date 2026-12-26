-- Original chat RPG prototype, schema v1
BEGIN;

CREATE SCHEMA cairn;

CREATE TABLE cairn.schema_migrations(version integer PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE cairn.campaigns (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 name text NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 100),
 character_name text NOT NULL CHECK (length(btrim(character_name)) BETWEEN 1 AND 100),
 version integer NOT NULL DEFAULT 0 CHECK(version >= 0),
 vigor integer NOT NULL CHECK(vigor BETWEEN -1 AND 2),
 finesse integer NOT NULL CHECK(finesse BETWEEN -1 AND 2),
 insight integer NOT NULL CHECK(insight BETWEEN -1 AND 2),
 health integer NOT NULL DEFAULT 6 CHECK(health BETWEEN 0 AND 6),
 supplies integer NOT NULL DEFAULT 4 CHECK(supplies BETWEEN 0 AND 6),
 scene text NOT NULL CHECK(length(btrim(scene)) BETWEEN 1 AND 4000),
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now(),
 CHECK(vigor+finesse+insight=2)
);

CREATE TABLE cairn.events (
 campaign_id uuid NOT NULL REFERENCES cairn.campaigns(id),
 version integer NOT NULL CHECK(version >= 0),
 command_id uuid NOT NULL,
 request jsonb NOT NULL,
 result jsonb NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY(campaign_id,version),
 UNIQUE(campaign_id,command_id)
);

CREATE FUNCTION cairn.outcome(score integer) RETURNS text LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog AS $$
 SELECT CASE WHEN score >= 10 THEN 'success' WHEN score >= 7 THEN 'partial' ELSE 'setback' END
$$;

CREATE FUNCTION cairn.create_campaign(p_id uuid,p_name text,p_character text,p_vigor integer,p_finesse integer,p_insight integer,p_scene text) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE c cairn.campaigns; req jsonb; previous cairn.events;
BEGIN
 IF p_id IS NULL THEN RAISE EXCEPTION 'campaign id required'; END IF;
 req := jsonb_build_object('name',p_name,'character',p_character,'vigor',p_vigor,'finesse',p_finesse,'insight',p_insight,'scene',p_scene);
 INSERT INTO cairn.campaigns(id,name,character_name,vigor,finesse,insight,scene) VALUES(p_id,p_name,p_character,p_vigor,p_finesse,p_insight,p_scene) ON CONFLICT(id) DO NOTHING RETURNING * INTO c;
 IF NOT FOUND THEN
  SELECT * INTO previous FROM cairn.events WHERE campaign_id=p_id AND version=0;
  IF NOT FOUND OR previous.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'campaign ID already used'; END IF;
  RETURN previous.result;
 END IF;
 INSERT INTO cairn.events(campaign_id,version,command_id,request,result) VALUES(c.id,0,p_id,req,to_jsonb(c));
 RETURN to_jsonb(c);
END $$;

CREATE FUNCTION cairn.act(p_campaign uuid,p_expected integer,p_command uuid,p_kind text,p_text text,p_attribute text DEFAULT NULL,p_cost text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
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

CREATE VIEW cairn.campaign_context AS SELECT c.id,c.name,c.character_name,c.version,c.vigor,c.finesse,c.insight,c.health,c.supplies,c.scene,c.updated_at, CASE WHEN c.health=0 THEN 'incapacitated' ELSE 'active' END AS status, (SELECT coalesce(jsonb_agg(x ORDER BY x.version),'[]'::jsonb) FROM (SELECT e.version,e.result->>'kind' AS kind,e.result->>'text' AS text,e.result->>'outcome' AS outcome FROM cairn.events e WHERE e.campaign_id=c.id AND e.version>0 ORDER BY e.version DESC LIMIT 8) x) AS recent_events FROM cairn.campaigns c;

CREATE VIEW cairn.start_context AS SELECT 1 AS api_version, 'Original chat RPG prototype; not an implementation of the Cairn rules. Narrate in German. Select an existing campaign or ask the player to create a new one. Use the database for every mechanical outcome. State changes only through cairn.create_campaign and cairn.act. Read the current version before acting. Determine attribute and risk before rolling and tell the player. A check uses 2d6 + attribute; 10+ success, 7-9 partial, <=6 setback. Partial costs 1, setback costs 2 health or supplies as declared. Rest uses 1 supply to heal up to 2 health, only when safe in the fiction. Scene records established facts; never use it to bypass a check or change resources. Oracle uses 1d6 for no_and/no/no_but/yes_but/yes/yes_and. Health 0 ends active play. Every action needs a fresh UUID; retry only with an identical payload and UUID. Never invent database results.'::text AS rules, (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.updated_at DESC),'[]'::jsonb) FROM cairn.campaign_context c) AS campaigns;

INSERT INTO cairn.schema_migrations(version) VALUES(1);

COMMIT;
