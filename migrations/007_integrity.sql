-- Chat RPG API 7. Integrity fixes and optional attribute saves.
-- Apply once to API 6. Historical commands, results and timestamps stay intact.
BEGIN;

DO $$
BEGIN
  IF (SELECT api_version FROM cairn.start_context) IS DISTINCT FROM 6
     OR (SELECT array_agg(version ORDER BY version) FROM cairn.schema_migrations)
        IS DISTINCT FROM ARRAY[1,2,3,4,5,6] THEN
    RAISE EXCEPTION 'migration 007 requires API 6 and migrations 001 through 006';
  END IF;
END $$;

-- Existing actions take a campaign lock before advancing its version.
-- now() can predate that lock. Stamp once per version and use this timestamp
-- for both the returned state and the ledger, including a new campaign.
CREATE FUNCTION cairn.stamp_version() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.created_at := clock_timestamp();
    NEW.updated_at := NEW.created_at;
  ELSE
    NEW.updated_at := greatest(clock_timestamp(), OLD.updated_at + interval '1 microsecond',
                               OLD.created_at + interval '1 microsecond');
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER campaign_version_stamp
BEFORE INSERT OR UPDATE OF version ON cairn.campaigns
FOR EACH ROW EXECUTE FUNCTION cairn.stamp_version();

-- Do not depend on database locale for whitespace, controls and common
-- zero-width separators. Permit multiline text and preserve it verbatim.
CREATE FUNCTION cairn.has_content(value text) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog AS $$
  SELECT value COLLATE "C" ~ U&'[^\0001-\0020\007F-\00A0\00AD\034F\061C\115F\1160\1680\17B4\17B5\180B-\180F\2000-\200F\2028-\202F\205F-\206F\2800\3000\3164\FE00-\FE0F\FEFF\FFA0]'
$$;

-- Every public write inserts one event in the same statement. Validate new
-- command fields here, including nested data, so a failed insert rolls back
-- all its effects. Historical UUID replays do not insert an event.
CREATE FUNCTION cairn.prepare_event() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
  field_name text;
BEGIN
  SELECT key INTO field_name
  FROM (
    SELECT * FROM jsonb_each(NEW.request)
    UNION ALL
    SELECT * FROM jsonb_each(NEW.request->'data')
  ) fields
  WHERE jsonb_typeof(value) = 'string' AND NOT cairn.has_content(value #>> '{}')
  LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'blank command field: %', field_name USING ERRCODE = '22023';
  END IF;
  SELECT updated_at INTO STRICT NEW.created_at
    FROM cairn.campaigns WHERE id = NEW.campaign_id AND version = NEW.version;
  RETURN NEW;
END $$;

CREATE TRIGGER event_integrity
BEFORE INSERT ON cairn.events FOR EACH ROW EXECUTE FUNCTION cairn.prepare_event();

CREATE OR REPLACE FUNCTION cairn.economy_snapshot(p_campaign uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
 WITH local_shop AS (
   SELECT s.npc_key, n.name AS merchant, s.product_code, t.name,
          t.buy_price, t.buy_price / 2 AS sell_price, s.quantity
   FROM cairn.world_position p
   JOIN cairn.npcs n ON n.campaign_id = p.campaign_id AND n.location_key = p.location_key
   JOIN cairn.shop_stock s ON s.campaign_id = n.campaign_id AND s.npc_key = n.key
   JOIN cairn.trade_catalog t ON t.code = s.product_code
   WHERE p.campaign_id = p_campaign
   ORDER BY s.npc_key, s.product_code
   LIMIT 30
 ), inventory_weight AS (
   SELECT coalesce(sum(i.quantity * d.weight), 0) AS used
   FROM cairn.inventory i
   JOIN cairn.item_catalog d ON d.code = i.item_code
   WHERE i.campaign_id = p_campaign
 ), claimable AS (
   -- Check each reward against the current state, as a single economy_action would.
   SELECT r.*
   FROM cairn.rewards r
   JOIN cairn.campaigns c ON c.id = r.campaign_id
   LEFT JOIN cairn.world_position p ON p.campaign_id = r.campaign_id
   LEFT JOIN cairn.quests q ON q.campaign_id = r.campaign_id AND q.key = r.quest_key
   LEFT JOIN cairn.npcs n ON n.campaign_id = q.campaign_id AND n.key = q.giver_key
   LEFT JOIN cairn.item_catalog d ON d.code = r.item_code
   WHERE r.campaign_id = p_campaign
     AND r.claimed_version IS NULL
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
     AND c.supplies + r.supplies <= 6
     AND (r.item_code IS NULL OR (SELECT used FROM inventory_weight) + r.quantity * d.weight <= 8)
   ORDER BY r.created_version
   LIMIT 20
 )
 SELECT jsonb_build_object(
   'coins', (SELECT coins FROM cairn.campaigns WHERE id = p_campaign),
   'local_shop', (SELECT coalesce(jsonb_agg(to_jsonb(s) ORDER BY s.npc_key, s.product_code), '[]'::jsonb)
                  FROM local_shop s),
   'claimable', (SELECT coalesce(jsonb_agg(to_jsonb(r) - 'campaign_id' ORDER BY r.created_version), '[]'::jsonb)
                 FROM claimable r),
   'unclaimed_reward_count', (SELECT count(*) FROM cairn.rewards
                              WHERE campaign_id = p_campaign AND claimed_version IS NULL)
 )
$$;

-- Optional save rules adapted from Yochai Gal, Cairn 2e Player's Guide,
-- v1.0.0, pp. 9 and 62 (CC BY-SA 4.0). See docs/engine-v07.md.
-- A generation key archives the prior profile without migrating v6 heroes.
CREATE TABLE cairn.save_attributes (
  campaign_id uuid NOT NULL REFERENCES cairn.campaigns(id),
  generation integer NOT NULL CHECK (generation > 0),
  str integer NOT NULL CHECK (str BETWEEN 3 AND 18),
  dex integer NOT NULL CHECK (dex BETWEEN 3 AND 18),
  wil integer NOT NULL CHECK (wil BETWEEN 3 AND 18),
  can_swap boolean NOT NULL DEFAULT true,
  PRIMARY KEY (campaign_id, generation)
);

CREATE FUNCTION cairn.save_success(p_roll integer, p_target integer) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE STRICT SET search_path = pg_catalog AS $$
BEGIN
  IF p_roll NOT BETWEEN 1 AND 20 OR p_target NOT BETWEEN 0 AND 20 THEN
    RAISE EXCEPTION 'invalid d20 roll or target' USING ERRCODE = '22023';
  END IF;
  RETURN p_roll = 1 OR (p_roll <> 20 AND p_roll <= p_target);
END $$;

CREATE FUNCTION cairn.d20_action(
  p_campaign uuid, p_expected integer, p_command uuid,
  p_kind text, p_text text, p_data jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
  c cairn.campaigns;
  attrs cairn.save_attributes;
  previous cairn.events;
  req jsonb;
  res jsonb;
  totals jsonb := '{}'::jsonb;
  dice jsonb;
  faces integer[];
  attr text;
  first_key text;
  second_key text;
  face integer;
  target integer;
  outcome text;
BEGIN
  IF p_campaign IS NULL OR p_expected IS NULL OR p_command IS NULL OR p_kind IS NULL
     OR p_text IS NULL OR NOT cairn.has_content(p_text) OR length(btrim(p_text)) > 4000
     OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'invalid d20 command';
  END IF;
  req := jsonb_build_object('api','d20_action','expected',p_expected,'kind',p_kind,
                            'text',p_text,'data',p_data);
  SELECT * INTO c FROM cairn.campaigns WHERE id = p_campaign FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'campaign not found'; END IF;
  SELECT * INTO previous FROM cairn.events WHERE campaign_id = p_campaign AND command_id = p_command;
  IF FOUND THEN
    IF previous.request IS DISTINCT FROM req THEN
      RAISE EXCEPTION 'command ID reused with different payload';
    END IF;
    RETURN previous.result;
  END IF;
  IF c.version <> p_expected THEN
    RAISE EXCEPTION 'version conflict: current %', c.version USING ERRCODE = '40001';
  END IF;
  IF c.lifecycle_status = 'closed' THEN RAISE EXCEPTION 'campaign closed'; END IF;
  IF c.health = 0 THEN RAISE EXCEPTION 'character incapacitated'; END IF;
  IF EXISTS (SELECT 1 FROM cairn.encounters WHERE campaign_id = c.id AND status = 'active') THEN
    RAISE EXCEPTION 'resolve or withdraw from active encounter first';
  END IF;

  SELECT * INTO attrs FROM cairn.save_attributes
    WHERE campaign_id = c.id AND generation = c.hero_generation;
  IF p_kind = 'roll' THEN
    IF attrs.campaign_id IS NOT NULL THEN RAISE EXCEPTION 'attributes already rolled for this hero'; END IF;
    IF p_data <> '{}'::jsonb THEN RAISE EXCEPTION 'roll takes no extra fields'; END IF;
    dice := '{}'::jsonb;
    FOREACH attr IN ARRAY ARRAY['str','dex','wil'] LOOP
      SELECT array_agg(1 + floor(random()*6)::integer) INTO faces FROM generate_series(1,3);
      dice := dice || jsonb_build_object(attr,faces);
      totals := totals || jsonb_build_object(attr,faces[1]+faces[2]+faces[3]);
    END LOOP;
    INSERT INTO cairn.save_attributes(campaign_id,generation,str,dex,wil)
      VALUES (c.id,c.hero_generation,(totals->>'str')::int,(totals->>'dex')::int,(totals->>'wil')::int)
      RETURNING * INTO attrs;
    outcome := 'rolled';
  ELSIF p_kind IN ('swap','save') THEN
    IF attrs.campaign_id IS NULL THEN RAISE EXCEPTION 'roll attributes for this hero first'; END IF;
    IF p_kind = 'swap' THEN
      IF NOT attrs.can_swap THEN RAISE EXCEPTION 'attribute swap no longer available'; END IF;
      first_key := p_data->>'first';
      second_key := p_data->>'second';
      IF first_key IS NULL OR second_key IS NULL OR first_key = second_key
         OR first_key NOT IN ('str','dex','wil') OR second_key NOT IN ('str','dex','wil')
         OR p_data - 'first' - 'second' <> '{}'::jsonb THEN
        RAISE EXCEPTION 'swap requires two different attributes';
      END IF;
      totals := to_jsonb(attrs) || jsonb_build_object(
        first_key, to_jsonb(attrs)->second_key, second_key, to_jsonb(attrs)->first_key);
      UPDATE cairn.save_attributes
        SET str = (totals->>'str')::int, dex = (totals->>'dex')::int,
            wil = (totals->>'wil')::int, can_swap = false
        WHERE campaign_id = c.id AND generation = c.hero_generation RETURNING * INTO attrs;
      dice := '[]'::jsonb;
      outcome := 'swapped';
    ELSE
      attr := p_data->>'attribute';
      IF attr IS NULL OR attr NOT IN ('str','dex','wil') OR p_data - 'attribute' <> '{}'::jsonb THEN
        RAISE EXCEPTION 'save requires one attribute';
      END IF;
      target := (to_jsonb(attrs)->>attr)::int;
      face := 1 + floor(random()*20)::integer;
      dice := jsonb_build_array(face);
      outcome := CASE WHEN cairn.save_success(face,target) THEN 'success' ELSE 'failure' END;
      IF attrs.can_swap THEN
        UPDATE cairn.save_attributes SET can_swap = false
          WHERE campaign_id = c.id AND generation = c.hero_generation RETURNING * INTO attrs;
      END IF;
    END IF;
  ELSE
    RAISE EXCEPTION 'unknown d20 action';
  END IF;

  UPDATE cairn.campaigns SET version = version + 1 WHERE id = c.id RETURNING * INTO c;
  res := jsonb_build_object('kind',p_kind,'text',p_text,'outcome',outcome,'dice',dice,
           'attribute',p_data->>'attribute','target',target,'state',to_jsonb(c),
           'd20',to_jsonb(attrs) - 'campaign_id' - 'generation');
  INSERT INTO cairn.events(campaign_id,version,command_id,request,result)
    VALUES (c.id,c.version,p_command,req,res);
  RETURN res;
END $$;

CREATE OR REPLACE VIEW cairn.campaign_context AS
SELECT c.id,c.name,c.character_name,c.version,c.vigor,c.finesse,c.insight,c.health,
       c.supplies,c.scene,c.updated_at,
       CASE WHEN c.lifecycle_status='closed' THEN 'closed'
            WHEN c.health=0 THEN 'incapacitated' ELSE 'active' END AS status,
       (SELECT coalesce(jsonb_agg(x ORDER BY x.version),'[]'::jsonb)
        FROM (SELECT e.version,e.result->>'kind' AS kind,e.result->>'text' AS text,
                     e.result->>'outcome' AS outcome
              FROM cairn.events e WHERE e.campaign_id=c.id AND e.version>0
              ORDER BY e.version DESC LIMIT 8) x) AS recent_events,
       cairn.inventory_snapshot(c.id) AS inventory, cairn.active_encounter(c.id) AS encounter,
       cairn.world_snapshot(c.id) AS world,c.coins,cairn.economy_snapshot(c.id) AS economy,
       cairn.clock_snapshot(c.id) AS clock,cairn.lifecycle_snapshot(c.id) AS lifecycle,
       CASE WHEN a.campaign_id IS NOT NULL THEN to_jsonb(a) - 'campaign_id' - 'generation' END AS d20
FROM cairn.campaigns c
LEFT JOIN cairn.save_attributes a ON a.campaign_id=c.id AND a.generation=c.hero_generation;

-- Keep the existing rules as a literal in the new view. No runtime dependency on Git.
DO $$
DECLARE
  rules_v7 text;
BEGIN
  SELECT rules INTO STRICT rules_v7 FROM cairn.start_context;
  rules_v7 := replace(rules_v7, 'Original chat RPG prototype; not an implementation of the Cairn rules.',
                      'Chat RPG with original mechanics and optional Cairn 2e attribute saves.');
  rules_v7 := replace(rules_v7, 'cairn.clock_action and cairn.lifecycle_action.',
                      'cairn.clock_action, cairn.lifecycle_action and cairn.d20_action.');
  rules_v7 := rules_v7 || ' API 7: Optional saves adapted from Cairn 2e (Yochai Gal, CC BY-SA 4.0). '
    'For an ordinary risky action agree on either the previous check or a d20 save before rolling, never both. '
    'Read campaign_context.d20. If the player opts in and d20 is null, use cairn.d20_action(campaign,expected,command,kind,text,data JSON object) with roll {} once per hero for 3d6 each in str,dex,wil order. '
    'Offer one optional swap {"first":"str","second":"dex"} of any two different values while can_swap is true. '
    'Before a save declare the risk and attribute. Use save {"attribute":"wil"} (str, dex or wil). '
    '1d20 <= target succeeds, natural 1 always succeeds and 20 fails. No 2d6 bonuses, fatigue modifier or automatic resource charge. '
    'Resolve the announced consequence in the fiction and record it via scene or other applicable actions. '
    'The first save ends the swap option. No d20 actions during encounters, incapacitation or after closure. '
    'Only currently collectible rewards appear in economy.claimable. Use fresh UUIDs and the current version for every new command.';
  EXECUTE format($view$
    CREATE OR REPLACE VIEW cairn.start_context AS
    SELECT 7 AS api_version, %L::text AS rules,
           (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.updated_at DESC,c.id),'[]'::jsonb)
            FROM cairn.campaign_context c) AS campaigns
  $view$, rules_v7);
END $$;

INSERT INTO cairn.schema_migrations(version) VALUES (7);
COMMIT;
