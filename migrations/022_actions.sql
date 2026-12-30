-- API 22. Version-bound choices for food, trade and carried inventory.
-- Adapted from Yochai Gal, Cairn 2e, CC BY-SA 4.0. See docs/engine-v22.md.
BEGIN;
DO $$
BEGIN
  IF (SELECT api_version FROM cairn.start_context) IS DISTINCT FROM 21
     OR (SELECT api_version FROM cairn.instant_start) IS DISTINCT FROM 21
     OR (SELECT array_agg(version ORDER BY version) FROM cairn.schema_migrations)
        IS DISTINCT FROM ARRAY(SELECT generate_series(1,21)) THEN
    RAISE EXCEPTION 'expected API 21 and migrations 001 through 021';
  END IF;
END $$;

-- Pending quotes are metadata, never campaign events. A committed result
-- survives further play, hero succession, expiry and retries after a timeout.
CREATE TABLE cairn.action_quotes (
  action_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campaign_id uuid NOT NULL REFERENCES cairn.campaigns(id) ON DELETE CASCADE,
  generation int NOT NULL,
  version int NOT NULL,
  plan jsonb NOT NULL CHECK (plan @> '{"allowed":true}'),
  expires_at timestamptz NOT NULL DEFAULT (clock_timestamp()+interval '30 minutes'),
  cancelled boolean NOT NULL DEFAULT false,
  result jsonb,
  CHECK (NOT cancelled OR result IS NULL)
);
CREATE INDEX open_action_quotes ON cairn.action_quotes(campaign_id,expires_at) WHERE result IS NULL;

CREATE FUNCTION cairn.action_denied(code text, reason text)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
  SELECT jsonb_build_object('ok',false,'allowed',false,'code',code,'reason',reason)
$$;

-- Retain the previous turn, including its German context-specific instructions.
ALTER FUNCTION cairn.turn(uuid) RENAME TO turn_v21;
CREATE FUNCTION cairn.turn(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE
  t jsonb:=cairn.turn_v21(p_id);
  required text;
  categories jsonb:='[]';
BEGIN
  required:=CASE
    WHEN t->>'status'='closed' THEN 'closed'
    WHEN t#>>'{origin,pending}'='true' THEN 'origin'
    WHEN t->>'status' IN ('dead','mortal','critical') THEN t->>'status'
    WHEN t#>>'{pack,pending}'='true' THEN 'release'
    WHEN t->>'status'<>'active' THEN t->>'status'
    WHEN t->>'foe' IS NOT NULL OR t->>'legacy_enemy' IS NOT NULL THEN 'combat'
    WHEN t#>>'{dungeon,pending}' IS NOT NULL THEN 'resolve'
    WHEN jsonb_array_length(t#>'{wild,pending}')>0 THEN 'wild_event'
    WHEN EXISTS(SELECT FROM jsonb_each(t#>'{wild,teams}') x WHERE x.value->'pending'<>'[]'::jsonb) THEN 'team_event'
    WHEN EXISTS(SELECT FROM jsonb_each(t#>'{wild,teams}') x WHERE x.value->>'due'='true') THEN 'team_watch'
    WHEN (t#>>'{wild,debt}')::int>0 THEN 'delay'
    WHEN t#>>'{downtime,stage}'='fallout' THEN 'consequence'
  END;
  IF required IS NULL THEN
    categories:='["food","inventory"]';
    IF t->>'place_key' IS NOT NULL AND t->>'dungeon' IS NULL
       AND coalesce((t#>>'{wild,course,done}')::int,0)=0 THEN
      categories:=categories||'["trade"]'::jsonb;
    END IF;
  ELSIF required='release' THEN categories:='["inventory"]';
  END IF;
  IF required IS NULL OR required='release' THEN
    t:=t||jsonb_build_object('next',(t->>'next')||CASE WHEN required='release'
      THEN ' Passende Abgaben mit actions(ID,''inventory'') abfragen. Hilfe aktionen.'
      ELSE ' Für Essen, Handel und Gepäck vor dem Angebot actions, dann preview. Hilfe aktionen.' END);
  END IF;
  RETURN t||jsonb_build_object('action_categories',categories,'mandatory_action',required);
END $$;

-- A room is a local service explicitly established in the world. The
-- price is fixed by the handbook. Moving the innkeeper never moves the inn.
CREATE TABLE cairn.lodgings (
  campaign_id uuid NOT NULL,
  location_key text NOT NULL,
  npc_key text NOT NULL,
  room text NOT NULL CHECK (room IN ('room','private')),
  PRIMARY KEY(campaign_id,location_key,npc_key,room),
  FOREIGN KEY(campaign_id,npc_key) REFERENCES cairn.npcs(campaign_id,key),
  FOREIGN KEY(campaign_id,location_key) REFERENCES cairn.locations(campaign_id,key)
);
CREATE VIEW cairn.local_lodgings AS
  SELECT l.*,n.name AS merchant,h.name,h.buy_price FROM cairn.lodgings l
  JOIN cairn.world_position p USING(campaign_id,location_key)
  JOIN cairn.npcs n ON n.campaign_id=l.campaign_id AND n.key=l.npc_key AND n.location_key=l.location_key
  JOIN cairn.handbook_market h ON h.code=l.room AND h.action='camp';

CREATE FUNCTION cairn.lodging_offer(p_id uuid,p_version int,p_npc text,p_room text,p_open boolean)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; t jsonb; req jsonb; res jsonb; prev cairn.events;
  cmd uuid:=md5(jsonb_build_array('lodging_offer',p_id,p_version,p_npc,p_room,p_open)::text)::uuid;
  pos text;
BEGIN
  SELECT * INTO STRICT c FROM cairn.campaigns WHERE id=p_id FOR UPDATE;
  req:=jsonb_build_object('api','lodging_offer','expected',p_version,'kind','lodging_offer',
    'text',CASE WHEN p_open THEN 'Unterkunft verfügbar' ELSE 'Unterkunft geschlossen' END,
    'data',jsonb_build_object('npc',p_npc,'room',p_room,'open',p_open));
  SELECT * INTO prev FROM cairn.events WHERE campaign_id=p_id AND command_id=cmd;
  IF FOUND THEN
    IF prev.request IS DISTINCT FROM req THEN RAISE EXCEPTION 'conflicting request'; END IF;
    RETURN jsonb_build_object('result',prev.result,'turn',cairn.turn(p_id));
  END IF;
  IF c.version IS DISTINCT FROM p_version THEN RAISE EXCEPTION 'version conflict' USING ERRCODE='40001'; END IF;
  t:=cairn.turn(p_id);
  pos:=t->>'place_key';
  IF t->>'mandatory_action' IS NOT NULL OR t->>'wild' IS NOT NULL OR t->>'dungeon' IS NOT NULL
     OR p_open IS NULL OR p_room IS NULL OR p_room NOT IN ('room','private')
     OR NOT EXISTS(SELECT FROM cairn.npcs WHERE campaign_id=p_id AND key=p_npc AND location_key=pos)
     THEN RAISE EXCEPTION 'establish a local host and an available room outside danger first'; END IF;
  IF p_open THEN
    INSERT INTO cairn.lodgings VALUES(p_id,pos,p_npc,p_room);
  ELSE
    DELETE FROM cairn.lodgings WHERE campaign_id=p_id AND location_key=pos AND npc_key=p_npc AND room=p_room;
    IF NOT FOUND THEN RAISE EXCEPTION 'no such room'; END IF;
  END IF;
  UPDATE cairn.campaigns SET version=version+1 WHERE id=p_id;
  res:=jsonb_build_object('kind','lodging_offer','version',p_version+1,'text',req->>'text',
    'outcome',CASE WHEN p_open THEN 'opened' ELSE 'closed' END,'detail',req->'data'||jsonb_build_object('place_key',pos));
  INSERT INTO cairn.events(campaign_id,version,command_id,request,result) VALUES(p_id,p_version+1,cmd,req,res);
  RETURN jsonb_build_object('result',res,'turn',cairn.turn(p_id));
END $$;

CREATE FUNCTION cairn.meal_plan(p_id uuid,p_kind text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; f cairn.fighters; inn cairn.local_lodgings;
  who text; member text; recipients text[]:='{}'; skipped text[]; roster text[];
  meals int:=0; stalls int:=0; guests int:=0; fodder int:=0; cost int; feed_pack cairn.power_stock;
  consumed int:=0; tired int; forecast jsonb; warnings jsonb:='[]'; remaining text[];
BEGIN
  SELECT * INTO STRICT c FROM cairn.campaigns WHERE id=p_id;
  SELECT * INTO f FROM cairn.fighters WHERE campaign_id=p_id AND generation=c.hero_generation;
  IF NOT FOUND THEN RETURN cairn.action_denied('NO_FIGHTER','Dafür fehlt das Kampfprofil.'); END IF;
  IF p_kind='relieve' THEN
    IF p_data IS DISTINCT FROM '{"need":"food"}'::jsonb THEN
      RETURN cairn.action_denied('INVALID_DATA','Nur den Bedarf food angeben.'); END IF;
    IF NOT 'food'=ANY(f.needs) THEN RETURN cairn.action_denied('NOT_HUNGRY','Kein Hunger vermerkt.'); END IF;
    IF c.supplies=0 THEN RETURN cairn.action_denied('NO_RATIONS','Keine eigene Ration vorhanden.'); END IF;
    RETURN jsonb_build_object('allowed',true,'description','Eine eigene Ration essen und Hunger stillen?',
      'supply_delta',-1,'changes',jsonb_build_object('minutes',0,'needs_after',array_remove(f.needs,'food')));
  END IF;
  IF p_kind IS DISTINCT FROM 'camp' OR p_data-ARRAY['npc','room','safe_rest','feed']<>'{}'::jsonb
      OR p_data->'safe_rest' IS DISTINCT FROM 'true'::jsonb
      OR jsonb_typeof(p_data->'npc') IS DISTINCT FROM 'string'
      OR jsonb_typeof(p_data->'room') IS DISTINCT FROM 'string'
      OR (p_data ? 'feed' AND jsonb_typeof(p_data->'feed')<>'array') THEN
    RETURN cairn.action_denied('INVALID_DATA','Gastgeber, Zimmer und bestätigten sicheren Halt angeben.'); END IF;
  SELECT * INTO inn FROM cairn.local_lodgings WHERE campaign_id=p_id AND npc_key=p_data->>'npc' AND room=p_data->>'room';
  IF NOT FOUND THEN RETURN cairn.action_denied('NO_LOCAL_OFFER','Kein solches Zimmer vor Ort.'); END IF;
  SELECT array_agg(a.key ORDER BY a.key) INTO roster FROM cairn.allies a
    WHERE a.campaign_id=p_id AND a.generation=c.hero_generation AND a.kind IN ('hireling','mount')
      AND a.unit->>'status'='ready' AND (a.paid_until IS NULL OR a.paid_until>c.elapsed_hours);
  IF roster IS NOT NULL AND NOT p_data ? 'feed' THEN
    RETURN cairn.action_denied('CHOOSE_FEED','Zuerst Verpflegung der Gruppe klären. feed angeben, auch bei leerer Liste.')
      ||jsonb_build_object('party',roster); END IF;
  FOR who IN SELECT jsonb_array_elements_text(p_data->'feed') LOOP
    member:=regexp_replace(who,'^(board|stable|fodder):','');
    IF member IS NULL OR NOT coalesce(member=ANY(roster),false) OR member=ANY(recipients)
       OR NOT EXISTS(SELECT FROM cairn.allies WHERE campaign_id=p_id AND generation=c.hero_generation
              AND key=member AND CASE WHEN who LIKE 'board:%' THEN kind='hireling'
                  WHEN who<>member THEN kind='mount' ELSE true END) THEN
      RETURN cairn.action_denied('INVALID_DATA','Ungültiger oder doppelter Empfänger.'); END IF;
    recipients:=array_append(recipients,member);
    IF who LIKE 'board:%' THEN guests:=guests+1;
    ELSIF who LIKE 'stable:%' THEN stalls:=stalls+1;
    ELSIF who LIKE 'fodder:%' THEN fodder:=fodder+1;
    ELSE meals:=meals+1; END IF;
  END LOOP;
  IF EXISTS(SELECT FROM jsonb_array_elements(p_data->'feed') x WHERE jsonb_typeof(x)<>'string')
     OR guests>(CASE WHEN inn.room='private' THEN 3 ELSE 0 END) THEN
    RETURN cairn.action_denied('INVALID_DATA','Nur im Privatzimmer sind bis zu drei Mietlinge inbegriffen.'); END IF;
  IF fodder>0 THEN
    SELECT * INTO feed_pack FROM cairn.power_stock WHERE campaign_id=p_id AND item='animal_feed';
    IF NOT FOUND OR feed_pack.remaining<fodder THEN RETURN cairn.action_denied('NO_FODDER','Zu wenig Tierfutter.'); END IF;
    consumed:=(feed_pack.spent+fodder)/feed_pack.portion;
  END IF;
  cost:=inn.buy_price+stalls*5;
  IF cost>c.coins THEN RETURN cairn.action_denied('INSUFFICIENT_FUNDS','Zu wenig Gold für die Unterkunft.'); END IF;
  IF meals>c.supplies THEN RETURN cairn.action_denied('NO_RATIONS','Nicht genug Rationen für die Gruppe.'); END IF;
  SELECT array_agg(k ORDER BY k) INTO skipped FROM unnest(roster) k WHERE NOT k=ANY(recipients);
  IF skipped IS NOT NULL THEN warnings:=warnings||jsonb_build_array('Ohne Verpflegung: '||array_to_string(skipped,', ')); END IF;
  IF EXISTS(SELECT FROM jsonb_array_elements(f.unit->'scars') s WHERE s->>'number'='3' AND s->>'pending'='true') THEN
    warnings:=warnings||'["Ausheilung der Narbe wird erst beim Lagern gewürfelt."]'::jsonb; END IF;
  remaining:=array_remove(array_remove(f.needs,'sleep'),'food');
  tired:=CASE WHEN cardinality(remaining)=0 THEN 0 ELSE f.pack_fatigue END;
  forecast:=jsonb_build_object('minutes',480,'needs_after',remaining,'fed',coalesce(p_data->'feed','[]'),
    'fodder_uses',fodder,'party_meals',meals,'clock_fatigue_after',0);
  RETURN jsonb_build_object('allowed',true,'offer',jsonb_build_object('npc',inn.npc_key,'merchant',inn.merchant,
      'room',inn.room,'name',inn.name,'currency','gold','total_gold',cost,'stalls',stalls),
    'description',format('Bei %s: %s für 8 Stunden, insgesamt %s Gold%s?',inn.merchant,inn.name,cost,
        CASE WHEN roster IS NULL THEN '' ELSE format(', Gruppe %s (%s Rationen, %s Tierfutter)',p_data->'feed',meals,fodder) END),
    'warnings',warnings,'coin_delta',-cost,'supply_delta',-meals,'fatigue_delta',tired-f.pack_fatigue,
    'item_code','animal_feed','item_delta',-consumed,'changes',forecast);
END $$;

-- Resolve existing merchant terms, including zero stock. The 30-row
-- economy snapshot is a display summary, not the offer directory.
CREATE VIEW cairn.local_trade_terms AS
SELECT s.campaign_id,n.location_key,s.npc_key,n.name AS merchant,s.product_code,
       g.name,g.item_code,s.pricing,s.quantity AS stock,
       CASE WHEN s.pricing='guide' AND NOT g.guide_only THEN h.buy_price
            ELSE g.buy_price END AS buy_price,
       CASE WHEN s.pricing='guide' AND NOT g.guide_only THEN h.units_per_pack
            ELSE 1 END AS units_per_pack
FROM cairn.world_position p
JOIN cairn.npcs n ON n.campaign_id=p.campaign_id AND n.location_key=p.location_key
JOIN cairn.market_offers s ON s.campaign_id=n.campaign_id AND s.npc_key=n.key
JOIN cairn.market_goods g ON g.code=s.product_code
LEFT JOIN cairn.guide_prices h ON h.code=s.product_code;

CREATE FUNCTION cairn.trade_plan(p_id uuid,p_kind text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; f cairn.fighters; w cairn.expeditions; t cairn.local_trade_terms;
  qty int; price int; flow int; dc int; ds int:=0; di int:=0; owned int;
  offer jsonb; blocked jsonb; what text; question text;
  warn jsonb:='[]'; changes jsonb; hours int:=0; night boolean; missed boolean;
  pack cairn.carry_state; occupied int; after_trade int; df int:=0;
  extra int:=0; wanted int; paid int:=0; helpers jsonb; full_helpers jsonb;
BEGIN
  IF p_kind IS NULL OR p_kind NOT IN ('buy','sell')
     OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RETURN cairn.action_denied('INVALID_DATA','Kauf oder Verkauf mit Angebotsdaten angeben.');
  END IF;
  IF p_data-ARRAY['npc','product','quantity']<>'{}'
     OR jsonb_typeof(p_data->'npc') IS DISTINCT FROM 'string'
     OR jsonb_typeof(p_data->'product') IS DISTINCT FROM 'string'
     OR jsonb_typeof(p_data->'quantity') IS DISTINCT FROM 'number'
     OR p_data->>'npc' !~ '^[a-z][a-z0-9_]{0,39}$'
     OR p_data->>'product' !~ '^[a-z][a-z0-9_]{0,39}$'
     OR p_data->>'quantity' !~ '^[1-8]$' THEN
    RETURN cairn.action_denied('INVALID_DATA','Nur npc, product und quantity (1–8 ganze Einheiten) angeben.');
  END IF;
  SELECT * INTO c FROM cairn.campaigns WHERE id=p_id;
  IF NOT FOUND THEN RETURN cairn.action_denied('UNKNOWN_CAMPAIGN','Abenteuer nicht gefunden.'); END IF;
  SELECT * INTO t FROM cairn.local_trade_terms
    WHERE campaign_id=p_id AND npc_key=p_data->>'npc' AND product_code=p_data->>'product';
  IF NOT FOUND THEN
    IF NOT EXISTS(SELECT FROM cairn.world_position WHERE campaign_id=p_id) THEN
      RETURN cairn.action_denied('NO_POSITION','Zuerst den tatsächlichen Kartenort festlegen.');
    END IF;
    RETURN cairn.action_denied('NO_LOCAL_OFFER','Für diese Ware gibt es hier kein passendes Händlerangebot.');
  END IF;
  IF t.buy_price IS NULL OR t.units_per_pack IS NULL THEN
    RETURN cairn.action_denied('INVALID_OFFER','Für dieses Angebot fehlen die Handbuchdaten.');
  END IF;
  qty:=(p_data->>'quantity')::int;
  price:=CASE p_kind WHEN 'buy' THEN t.buy_price ELSE t.buy_price/2 END;
  flow:=CASE p_kind WHEN 'buy' THEN qty ELSE -qty END;
  dc:=-flow*price;
  offer:=jsonb_build_object('npc',t.npc_key,'merchant',t.merchant,'place_key',t.location_key,
    'product',t.product_code,'name',t.name,'pricing',t.pricing,'quantity',qty,
    'units_per_pack',t.units_per_pack,'unit_price',price,'total_gold',price*qty,
    'stock',t.stock,'currency','gold');
  IF t.item_code IS NULL THEN
    ds:=flow*t.units_per_pack;
    what:=CASE t.units_per_pack WHEN 1 THEN
            format('%s %s Reisevorrat',qty,CASE qty WHEN 1 THEN 'Portion' ELSE 'Portionen' END)
          ELSE format('%s Bündel Reisevorrat (%s Mahlzeiten)',qty,abs(ds)) END;
  ELSE
    di:=flow;
    what:=format('%s × %s',qty,t.name);
  END IF;
  SELECT * INTO w FROM cairn.expeditions
    WHERE campaign_id=p_id AND generation=c.hero_generation AND active;
  SELECT * INTO f FROM cairn.fighters
    WHERE campaign_id=p_id AND generation=c.hero_generation;
  IF (w.course->>'done')::int>0 THEN
    blocked:=cairn.action_denied('IN_TRANSIT','Erst den nächsten Ort erreichen.');
  ELSIF w.active AND ds>0 AND
      (w.pending<>'[]' OR w.debt>0 OR cairn.team_waiting(w.teams,c.elapsed_hours)) THEN
    blocked:=cairn.action_denied('RESUPPLY_BLOCKED','Erst Ereignisse, Verzögerungen und Teilgruppen klären.');
  ELSIF t.stock<flow THEN
    blocked:=cairn.action_denied('OUT_OF_STOCK','Der Händler hat nicht genug Ware.');
  ELSIF t.stock-flow>99 THEN
    blocked:=cairn.action_denied('SHOP_FULL','Der Händler kann diese Menge nicht annehmen.');
  ELSIF c.coins+dc<0 THEN
    blocked:=cairn.action_denied('INSUFFICIENT_FUNDS',format('Dir fehlen %s Gold.',-(c.coins+dc)));
  ELSIF c.coins+dc>999 THEN
    blocked:=cairn.action_denied('PURSE_FULL','Der Erlös würde die Grenze von 999 Gold überschreiten.');
  ELSIF c.supplies+ds<0 THEN
    blocked:=cairn.action_denied('INSUFFICIENT_SUPPLIES',format('Du brauchst %s Mahlzeiten für diesen Verkauf.',-ds));
  ELSIF c.supplies+ds>cairn.supply_limit(p_id) THEN
    blocked:=cairn.action_denied('SUPPLY_LIMIT','Diese Menge überschreitet die Vorratsgrenze.');
  ELSIF di<0 THEN
    SELECT coalesce((SELECT i.quantity FROM cairn.inventory i
        WHERE i.campaign_id=p_id AND i.item_code=t.item_code),0) INTO owned;
    IF owned+di<0 THEN
      blocked:=cairn.action_denied('NOT_OWNED','Du besitzt zu wenige Exemplare.');
    ELSIF owned+di<(SELECT count(*) FROM jsonb_each_text(f.unit->'gear') WHERE value=t.item_code) THEN
      blocked:=cairn.action_denied('EQUIPPED','Lege die Ausrüstung zuerst ab.');
    ELSIF owned+di=0 AND EXISTS(SELECT FROM cairn.dungeons d
        WHERE d.campaign_id=p_id AND d.generation=c.hero_generation AND
          ((t.item_code='torch' AND d.light='torch') OR (t.item_code='storm_lamp' AND d.light='lamp'))) THEN
      blocked:=cairn.action_denied('ACTIVE_LIGHT','Lösche das Licht zuerst.');
    ELSIF owned+di=0 AND t.pricing='guide' AND (
        EXISTS(SELECT FROM cairn.power_charges z WHERE z.campaign_id=p_id
           AND z.generation=c.hero_generation AND z.item=t.item_code)
        OR EXISTS(SELECT FROM cairn.dungeons d WHERE d.campaign_id=p_id
           AND d.generation=c.hero_generation AND
           ((t.item_code='torch' AND d.torch_spent>0) OR (t.item_code='kit_olkanne' AND d.oil_spent>0)))) THEN
      blocked:=cairn.action_denied('OPEN_PACKAGE','Der Händler nimmt nur vollständige Packungen an.');
    END IF;
  END IF;
  IF blocked IS NULL AND NOT cairn.trade_fits(p_id,t.item_code,di,c.coins+dc,c.supplies+ds) THEN
    blocked:=cairn.action_denied('PACK_FULL','Das Gepäck bietet dafür nicht genug Platz.');
  END IF;
  IF blocked IS NOT NULL THEN RETURN blocked||jsonb_build_object('offer',offer); END IF;

  changes:=jsonb_build_object('stock',jsonb_build_object('before',t.stock,'after',t.stock-flow));
  IF w.active AND ds>0 THEN
    hours:=8;
    night:=c.elapsed_hours/8%3=2;
    missed:=night AND w.slept_day IS DISTINCT FROM (1+c.elapsed_hours/24)
       AND (f.last_skip IS NULL OR c.elapsed_hours+8-f.last_skip>=24);
    changes:=changes||jsonb_build_object('resupply',jsonb_build_object(
      'time_advanced',hours,'event_pending',true,'new_weather',night,'missed_camp',missed,
      'camp_meal_lost',w.camp_meal));
    warn:=warn||jsonb_build_array('Der Kauf kostet eine Wache (8 Stunden) und löst ein Wildnisereignis aus.');
    IF w.camp_meal THEN
      warn:=warn||jsonb_build_array('Die frisch gefundene Mahlzeit für die nächste Lagerwache verfällt.');
    END IF;
    IF night THEN warn:=warn||jsonb_build_array('Für den neuen Tag wird das Wetter bestimmt.'); END IF;
    IF missed THEN
      warn:=warn||jsonb_build_array('Du verpasst das Nachtlager. Schlafmangel und Erschöpfung werden fällig.');
      SELECT jsonb_agg(a.key ORDER BY a.key),
             jsonb_agg(a.key ORDER BY a.key) FILTER (WHERE cairn.ally_load(a)>=9)
        INTO helpers,full_helpers FROM cairn.allies a
        WHERE a.campaign_id=p_id AND a.generation=c.hero_generation AND a.kind='hireling'
          AND a.unit->>'status'='ready' AND a.paid_until>c.elapsed_hours;
      IF helpers IS NOT NULL THEN
        changes:=changes||jsonb_build_object('missed_camp_allies',helpers);
        warn:=warn||jsonb_build_array('Auch die aktiven Mietlinge verpassen das Lager.');
      END IF;
      IF full_helpers IS NOT NULL THEN
        changes:=changes||jsonb_build_object('allies_zero_hp',full_helpers);
        warn:=warn||jsonb_build_array('Überlastung senkt die HP dieser Mietlinge auf null: '||full_helpers::text);
      END IF;
    END IF;
  END IF;

  -- Mirror the deterministic part of economy_action and sync_pack. The
  -- stable spell_cost helper works on a row value, without rolling dice.
  IF f.generation IS NOT NULL AND (hours>0 OR f.next_fatigue_at<=c.elapsed_hours
      OR f.unit ?| ARRAY['stone_since','forfeit_slot','extra_load']) THEN
    SELECT * INTO STRICT pack FROM cairn.carry_state WHERE id=p_id;
    after_trade:=pack.item_slots-pack.ration_slots+cairn.ration_cost(pack.tracks_rations,c.supplies+ds)
      +((c.coins+dc)>=100)::int+pack.fatigue+
      di*coalesce((SELECT slots FROM cairn.slot_catalog WHERE code=t.item_code),0);
    occupied:=after_trade;
    IF missed THEN
      f:=cairn.spell_cost(f,occupied,1,c.version+1);
      occupied:=after_trade+f.pack_fatigue-pack.fatigue;
    END IF;
    IF (missed OR pack.deprived) AND c.elapsed_hours+hours>=f.next_fatigue_at THEN
      f:=cairn.spell_cost(f,occupied,CASE WHEN f.pending_at IS NOT NULL THEN 2 ELSE 1 END,c.version+1);
      warn:=warn||jsonb_build_array('Wegen anhaltenden Mangels wird weitere Erschöpfung fällig.');
    END IF;
    df:=f.pack_fatigue-pack.fatigue;
    occupied:=after_trade+df;
    IF f.unit ?| ARRAY['stone_since','forfeit_slot','extra_load'] THEN
      extra:=coalesce((f.unit->>'extra_load')::int,0);
      wanted:=coalesce((f.unit->>'forfeit_slot')::boolean,false)::int +
        CASE WHEN f.unit ? 'stone_since' AND NOT f.unit ? 'debt_paid'
          THEN greatest(0,c.elapsed_hours+hours-(f.unit->>'stone_since')::int)/720 ELSE 0 END;
      paid:=least(wanted-extra,pack.capacity-occupied);
      IF paid>0 THEN warn:=warn||jsonb_build_array('Gebundene Last belegt zusätzlichen Platz.'); END IF;
      IF wanted>extra+paid AND f.pending_at IS NULL
         AND occupied+paid>f.pack_fatigue+cairn.bound_slots(f) THEN f.pending_at:=c.version+1; END IF;
    END IF;
    IF f.pending_at IS NOT NULL THEN
      warn:=warn||jsonb_build_array('Danach musst du Gepäck aufgeben und den Verlust selbst wählen.');
      changes:=changes||jsonb_build_object('pending_loss',CASE WHEN f.second_pending THEN 2 ELSE 1 END);
    END IF;
  END IF;
  question:=format('Bei %s %s für %s Gold %s?',t.merchant,what,abs(dc),
    CASE p_kind WHEN 'buy' THEN 'kaufen' ELSE 'verkaufen' END);
  RETURN jsonb_strip_nulls(jsonb_build_object('allowed',true,'description',question,'offer',offer,
      'changes',changes||jsonb_build_object('minutes',60*hours),'warnings',warn,
      'coin_delta',dc,'supply_delta',ds,'item_delta',di,'item_code',t.item_code,
      'fatigue_delta',df,'slot_delta',paid));
END $$;

-- One pack is the default. Crossing below 100 gold can free a slot,
-- and selling the rest of a partial bundle can make room for a purse.
-- In those cases include the first feasible larger trade as well.
CREATE FUNCTION cairn.trade_candidates(p_id uuid,p_category text)
RETURNS TABLE(kind text,data jsonb)
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE
  t cairn.local_trade_terms; n int; base jsonb; money int; portions int;
BEGIN
  SELECT c.coins,c.supplies INTO money,portions FROM cairn.campaigns c WHERE c.id=p_id;
  FOR t IN SELECT * FROM cairn.local_trade_terms s WHERE s.campaign_id=p_id
    AND (p_category='trade' OR (p_category='food' AND s.product_code='supplies'))
    ORDER BY s.npc_key,s.product_code
  LOOP
    base:=jsonb_build_object('npc',t.npc_key,'product',t.product_code,'quantity',1);
    FOREACH kind IN ARRAY CASE WHEN p_category='food' THEN ARRAY['buy'] ELSE ARRAY['buy','sell'] END
    LOOP
      data:=base;
      RETURN NEXT;
      IF (kind='buy' AND money-t.buy_price>=100 AND money-8*t.buy_price<100 AND t.stock>=2)
        OR (kind='sell' AND t.product_code='supplies' AND t.units_per_pack=1
            AND money=99 AND portions>=2) THEN
        IF cairn.trade_plan(p_id,kind,base)->>'allowed'='false' THEN
          FOR n IN 2..8 LOOP
            data:=base||jsonb_build_object('quantity',n);
            IF cairn.trade_plan(p_id,kind,data)->>'allowed'='true' THEN
              RETURN NEXT;
              EXIT;
            END IF;
          END LOOP;
        END IF;
      END IF;
    END LOOP;
  END LOOP;
END $$;

-- Discovery offers small edits to the current loadout. Like API 21, the
-- submitted equip payload is always the *whole* resulting gear object.
CREATE FUNCTION cairn.inventory_candidates(p_id uuid)
RETURNS TABLE(kind text,data jsonb)
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  WITH hero AS (
    SELECT c.id,c.supplies,c.coins,c.hero_generation AS gen,f.pending_at IS NOT NULL AS forced,
           f.backpack, f.unit ? 'background' AS tracked, f.unit->'gear' AS gear
    FROM cairn.campaigns c LEFT JOIN cairn.fighters f
      ON f.campaign_id=c.id AND f.generation=c.hero_generation WHERE c.id=p_id
  ), held AS (
    SELECT i.item_code AS item,s.slots,g.slot,h.*
    FROM hero h JOIN cairn.inventory i ON i.campaign_id=h.id
    JOIN cairn.slot_catalog s ON s.code=i.item_code
    LEFT JOIN cairn.gear_catalog g ON g.item_code=i.item_code
  ), equipment AS (
    SELECT gear,gear||jsonb_build_object(slot,item) AS candidate FROM held WHERE slot IS NOT NULL
    UNION ALL SELECT gear,(gear-ARRAY['weapon','offhand','shield'])||jsonb_build_object(slot,item)
      FROM held WHERE slot IN ('weapon','shield')
    UNION ALL SELECT gear,gear||jsonb_build_object('offhand',item) FROM held
      WHERE slot='weapon' AND gear?'weapon'
    UNION ALL SELECT gear,gear-k FROM hero CROSS JOIN LATERAL jsonb_object_keys(gear) k
      WHERE k<>'weapon' OR NOT gear?'offhand'
    UNION ALL SELECT gear,'{}'::jsonb FROM hero
  ), choices AS (
    SELECT 'drop' AS kind,jsonb_build_object('item',item,'quantity',1) AS data FROM held
    UNION ALL SELECT 'drop','{"item":"rations","quantity":1}'::jsonb FROM hero
      WHERE supplies>0 AND backpack IS NOT NULL
    UNION ALL SELECT 'equip',candidate FROM equipment WHERE gear<>candidate
    UNION ALL SELECT 'backpack',jsonb_build_object('worn',NOT backpack) FROM hero WHERE backpack IS NOT NULL
    UNION ALL SELECT 'release',jsonb_build_object('item',item) FROM held WHERE slots>0
    UNION ALL SELECT 'release','{"item":"coins"}' FROM hero WHERE coins>=100
    UNION ALL SELECT 'release','{"item":"rations"}' FROM hero WHERE tracked AND supplies>0
    UNION ALL SELECT CASE WHEN h.forced THEN 'release' ELSE 'magic_drop' END,
      jsonb_build_object(CASE WHEN h.forced THEN 'magic' ELSE 'key' END,m.key)
      FROM hero h JOIN cairn.magic_items m ON m.campaign_id=h.id AND m.generation=h.gen
      WHERE m.status='held' AND (NOT h.forced OR m.slots>0)
    UNION ALL SELECT 'power',jsonb_strip_nulls(jsonb_build_object('key',p.key,'target',x.arg))
      FROM cairn.power_choices(p_id) p CROSS JOIN LATERAL unnest(
        CASE p.key WHEN 'kit_wundwachs' THEN ARRAY['fire','chemical']
                   WHEN 'kit_aqua_vita' THEN ARRAY[NULL,'water'] ELSE ARRAY[NULL]::text[] END) x(arg)
      WHERE p.remaining IS NOT NULL AND p.key NOT IN ('kit_silbermoos','animal_feed')
  )
  SELECT DISTINCT o.kind,o.data FROM choices o CROSS JOIN hero h WHERE (o.kind='release')=h.forced
$$;

-- Only actual consumables for the hero. Narrative powers, the water vow,
-- spells and feeding companions retain their dedicated procedures.
CREATE FUNCTION cairn.inventory_use_plan(p_id uuid,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE
  k text := p_data->>'key'; note text := p_data->>'target'; opt record;
  f cairn.fighters; v int; n int; cost int; occupied int; used_up int;
  description text; attr text; health_now int; missing int;
  changes jsonb:='{"minutes":0}'; warnings jsonb:='[]'; extra_fatigue int:=0;
BEGIN
  IF p_data-ARRAY['key','target']<>'{}' OR jsonb_typeof(p_data->'key') IS DISTINCT FROM 'string'
     OR (p_data?'target' AND (jsonb_typeof(p_data->'target')<>'string' OR length(note)>240
         OR NOT cairn.has_content(note) OR k NOT IN ('bandages','kit_aqua_vita','kit_wundwachs')))
     OR (k='kit_aqua_vita' AND note IS NOT NULL AND note<>'water')
     OR (k='kit_wundwachs' AND (note IS NULL OR note NOT IN ('fire','chemical'))) THEN
    RETURN cairn.action_denied('INVALID_DATA','Gegenstand und Ziel der Anwendung prüfen.');
  END IF;
  SELECT * INTO opt FROM cairn.power_choices(p_id) x WHERE x.key=k AND x.remaining IS NOT NULL;
  IF NOT FOUND OR NOT opt.ready OR k IN ('kit_silbermoos','animal_feed') THEN
    RETURN cairn.action_denied('ITEM_UNAVAILABLE','Keine verfügbare Einzelanwendung im Gepäck.');
  END IF;
  SELECT x.* INTO STRICT f FROM cairn.campaigns c JOIN cairn.fighters x
    ON x.campaign_id=c.id AND x.generation=c.hero_generation WHERE c.id=p_id;
  SELECT version INTO v FROM cairn.campaigns WHERE id=p_id;
  SELECT i.quantity,s.slots INTO STRICT n,cost FROM cairn.inventory i
    JOIN cairn.slot_catalog s ON s.code=i.item_code WHERE i.campaign_id=p_id AND i.item_code=opt.item;
  -- Follow spend_power_item and the separate lamp oil ledger. A candle
  -- helmet survives its final charge. An equipped last copy must stay.
  used_up:=CASE WHEN k='oil' THEN ((opt.remaining-1)%6=0)::int
    WHEN k='kit_kerzenhelm_mit_schwachem_licht' THEN 0
    ELSE (SELECT (s.spent+1>=s.portion)::int FROM cairn.power_stock s
          WHERE s.campaign_id=p_id AND s.item=k) END;
  IF n-used_up<(SELECT count(*) FROM jsonb_each_text(f.unit->'gear') WHERE value=opt.item) THEN
    RETURN cairn.action_denied('EQUIPPED','Zuerst den ausgerüsteten Gegenstand ablegen.');
  END IF;
  description:=format('%s einmal verwenden%s (%s → %s Anwendungen)',opt.de,
    CASE WHEN note IS NULL THEN '' ELSE format(' für „%s“',note) END,opt.remaining,opt.remaining-1);
  changes:=changes||jsonb_build_object('item',jsonb_build_object('code',opt.item,'before',n,'after',n-used_up),
    'uses',jsonb_build_object('before',opt.remaining,'after',opt.remaining-1));
  IF opt.healing<>0 AND NOT (k='kit_aqua_vita' AND note IS NOT DISTINCT FROM 'water') THEN
    attr:=CASE WHEN k='kit_wurzelblute' THEN 'wil' ELSE 'str' END;
    health_now:=(f.unit->>attr)::int;
    missing:=(f.unit->>('max_'||attr))::int-health_now;
    IF f.unit->>'deprived'='true' OR f.unit->>'hungry'='true' THEN
      RETURN cairn.action_denied('DEPRIVED','Vor der Heilung erst den Mangel beheben.');
    END IF;
    IF missing IS NULL OR missing<=0 THEN
      RETURN cairn.action_denied('NO_INJURY','Kein heilbarer Verlust von '||upper(attr)||'.');
    END IF;
    changes:=changes||jsonb_build_object('healing',jsonb_build_object('attribute',attr,'before',health_now,
      'minimum',CASE WHEN opt.healing=-1 THEN missing ELSE 1 END,
      'maximum',CASE WHEN opt.healing=-1 THEN missing ELSE least(missing,opt.healing) END,
      'die',CASE WHEN opt.healing>1 THEN opt.healing END));
    description:=description||format(', %s um %s heilen',upper(attr),
      CASE WHEN opt.healing=-1 THEN missing::text WHEN opt.healing=1 THEN '1'
           ELSE format('W%s (höchstens %s)',opt.healing,missing) END);
  END IF;
  IF opt.fatigue>0 THEN
    SELECT item_slots+coin_slots+fatigue-cost*used_up INTO occupied FROM cairn.carry_state WHERE id=p_id;
    f:=cairn.spell_cost(f,occupied,opt.fatigue,v+1);
    SELECT f.pack_fatigue-fatigue INTO extra_fatigue FROM cairn.carry_state WHERE id=p_id;
    changes:=changes||jsonb_build_object('fatigue_cost',opt.fatigue,'pending',f.pending_at IS NOT NULL);
    description:=description||format(', Kosten %s Erschöpfung',opt.fatigue);
    IF f.pending_at IS NOT NULL THEN warnings:=warnings||'["Danach ist ein Gegenstand abzugeben."]'; END IF;
  END IF;
  IF opt.duration>0 THEN
    changes:=changes||jsonb_build_object('duration_hours',opt.duration);
    description:=description||format(', Wirkdauer %s Std.',opt.duration);
  END IF;
  IF EXISTS(SELECT FROM cairn.dungeons WHERE campaign_id=p_id AND generation=f.generation AND active) THEN
    warnings:=warnings||'["Verlieshandlung anschließend einmal mit delve buchen."]';
  END IF;
  RETURN jsonb_build_object('allowed',true,'description',description||'?','changes',changes,
    'warnings',warnings,'item_code',opt.item,'item_delta',-used_up,'fatigue_delta',extra_fatigue);
END $$;

CREATE FUNCTION cairn.inventory_plan(p_id uuid,p_kind text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; f cairn.fighters; pack cairn.carry_state; m cairn.magic_items;
  gear jsonb; equipped jsonb; worn int; current_load int; after_load int;
  forced boolean:=p_kind='release'; item text:=p_data->>'item'; label text; n int; cost int; qty int:=1;
  description text; changes jsonb:='{"minutes":0}'; warnings jsonb:='[]'; delta jsonb:='{}';
  lost int:=0; fatigue_added int:=0; load_added int:=0; pending boolean:=false;
  invalid jsonb:=cairn.action_denied('INVALID_DATA','Aktion und Angaben im Gepäck prüfen.');
BEGIN
  IF jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN RETURN invalid; END IF;
  SELECT * INTO STRICT c FROM cairn.campaigns WHERE id=p_id;
  SELECT * INTO f FROM cairn.fighters WHERE campaign_id=p_id AND generation=c.hero_generation;
  IF NOT FOUND AND (p_kind<>'drop' OR item='rations') THEN
    RETURN cairn.action_denied('NO_FIGHTER','Ein aktives Heldenprofil ist erforderlich.');
  END IF;
  IF forced<>(f.pending_at IS NOT NULL) THEN
    RETURN cairn.action_denied('INVALID_RELEASE','release ist nur bei einer ausstehenden Pflichtabgabe möglich.');
  END IF;
  gear:=coalesce(f.unit->'gear','{}');
  SELECT * INTO STRICT pack FROM cairn.carry_state WHERE id=p_id;
  current_load:=pack.item_slots+pack.coin_slots+coalesce(pack.fatigue,0);

  IF p_kind='power' THEN
    RETURN cairn.inventory_use_plan(p_id,p_data);
  ELSIF p_kind='equip' THEN
    IF f.unit?'form' THEN RETURN cairn.action_denied('IN_FORM','Vor dem Ausrüsten zurückverwandeln.'); END IF;
    IF EXISTS(SELECT FROM jsonb_each(p_data) WHERE jsonb_typeof(value)<>'string')
      OR p_data-ARRAY['weapon','offhand','body','shield','helmet','bracers']<>'{}' THEN RETURN invalid; END IF;
    IF p_data=gear THEN RETURN cairn.action_denied('UNCHANGED','Diese Ausrüstung ist schon angelegt.'); END IF;
    BEGIN
      equipped:=cairn.loadout(p_id,p_data);
    EXCEPTION WHEN raise_exception THEN
      RETURN cairn.action_denied('INVALID_LOADOUT','Besitz, freie Hände und Ausrüstungsplätze prüfen.');
    END;
    SELECT string_agg(CASE x.key WHEN 'weapon' THEN 'Haupthand ' WHEN 'offhand' THEN 'Nebenhand '
                       ELSE '' END||s.name,', ' ORDER BY x.key) INTO label FROM jsonb_each_text(p_data) x
      JOIN cairn.slot_catalog s ON s.code=x.value;
    description:=CASE WHEN p_data='{}' THEN 'Gesamte Ausrüstung ablegen'
      ELSE format('Ausrüstung ersetzen und nur Folgendes anlegen – %s (Rüstung %s)',label,equipped->>'armor') END;
    changes:=changes||jsonb_build_object('equipment',jsonb_build_object('before',gear,'after',p_data),
      'loadout',equipped-'gear');
  ELSIF p_kind='backpack' THEN
    IF p_data-'worn'<>'{}' OR jsonb_typeof(p_data->'worn') IS DISTINCT FROM 'boolean' THEN RETURN invalid; END IF;
    IF pack.backpack=(p_data->>'worn')::boolean THEN
      RETURN cairn.action_denied('UNCHANGED','Der Rucksack hat bereits diesen Zustand.');
    END IF;
    IF pack.backpack AND current_load>4 THEN
      RETURN cairn.action_denied('PACK_FULL','Zum Abnehmen die Last zuerst auf vier Plätze reduzieren.');
    END IF;
    description:=CASE WHEN pack.backpack THEN 'Rucksack abnehmen und auf 4 Plätze begrenzen'
      ELSE 'Rucksack anlegen und auf 10 Plätze erweitern' END;
    changes:=changes||jsonb_build_object('capacity',jsonb_build_object('before',pack.capacity,
      'after',CASE WHEN pack.backpack THEN 4 ELSE 10 END));
  ELSIF p_kind='magic_drop' OR (forced AND p_data?'magic') THEN
    IF forced THEN
      IF p_data-'magic'<>'{}' OR jsonb_typeof(p_data->'magic')<>'string' THEN RETURN invalid; END IF;
    ELSIF p_data-'key'<>'{}' OR jsonb_typeof(p_data->'key') IS DISTINCT FROM 'string' THEN RETURN invalid;
    END IF;
    SELECT * INTO m FROM cairn.magic_items WHERE campaign_id=p_id AND generation=c.hero_generation
      AND key=coalesce(p_data->>'key',p_data->>'magic') AND status='held';
    IF NOT FOUND OR (forced AND m.slots=0) THEN
      RETURN cairn.action_denied('ITEM_UNAVAILABLE','Kein passender magischer Gegenstand verfügbar.');
    END IF;
    description:=format('%s (%s) hier zurücklassen',m.name,m.key);
    changes:=changes||jsonb_build_object('magic_dropped',m.key,'site',cairn.drop_site(p_id),'charges',m.charges);
    lost:=m.slots;
    delta:=jsonb_build_object('slot_delta',-lost);
  ELSIF p_kind='drop' OR forced THEN
    IF jsonb_typeof(p_data->'item') IS DISTINCT FROM 'string' THEN RETURN invalid; END IF;
    IF forced THEN
      IF p_data-'item'<>'{}' THEN RETURN invalid; END IF;
    ELSE
      IF p_data-ARRAY['item','quantity']<>'{}' OR jsonb_typeof(p_data->'quantity') IS DISTINCT FROM 'number'
        OR p_data->>'quantity' !~ '^[1-9][0-9]?$' THEN RETURN invalid; END IF;
      qty:=(p_data->>'quantity')::int;
      IF item<>'rations' AND qty>10 THEN RETURN invalid; END IF;
    END IF;
    IF item='rations' THEN
      IF c.supplies=0 OR (forced AND NOT pack.tracks_rations) OR qty>c.supplies THEN
        RETURN cairn.action_denied('NO_RATIONS','Nicht genug passende Rationen vorhanden.');
      END IF;
      IF forced THEN qty:=1+(c.supplies-1)%3; END IF;
      lost:=pack.ration_slots-cairn.ration_cost(pack.tracks_rations,c.supplies-qty);
      delta:=jsonb_build_object('supply_delta',-qty);
      description:=format('%s %s abgeben',qty,CASE WHEN qty=1 THEN 'Mahlzeit' ELSE 'Mahlzeiten' END);
    ELSIF forced AND item='coins' AND c.coins>=100 THEN
      lost:=1;
      delta:=jsonb_build_object('coin_delta',99-c.coins);
      description:=format('%s Gold abgeben',c.coins-99);
    ELSE
      SELECT i.quantity,s.name,CASE WHEN pack.uses_slots THEN s.slots ELSE s.weight END INTO n,label,cost
        FROM cairn.inventory i JOIN cairn.slot_catalog s ON s.code=i.item_code
        WHERE i.campaign_id=p_id AND i.item_code=item;
      IF NOT FOUND OR n<qty OR (forced AND cost=0) THEN
        RETURN cairn.action_denied('ITEM_UNAVAILABLE','Gegenstand oder passende Stückzahl fehlt.');
      END IF;
      IF EXISTS(SELECT FROM cairn.character_origins o CROSS JOIN LATERAL jsonb_array_elements(o.data->'kit') k
        WHERE o.campaign_id=p_id AND o.generation=c.hero_generation AND k?'bound' AND k->>'code'=item) THEN
        RETURN cairn.action_denied('BOUND_ITEM','Gebundene Ausrüstung bleibt beim Helden.');
      END IF;
      IF n=qty AND EXISTS(SELECT FROM cairn.dungeons d WHERE d.campaign_id=p_id AND d.generation=c.hero_generation
        AND ((item='torch' AND d.light='torch') OR (item='storm_lamp' AND d.light='lamp'))) THEN
        IF NOT forced THEN RETURN cairn.action_denied('LIGHT_IN_USE','Die Lichtquelle zuerst löschen.'); END IF;
        warnings:=warnings||'["Die aktive Lichtquelle erlischt."]';
      END IF;
      SELECT count(*) INTO worn FROM jsonb_each_text(gear) WHERE value=item;
      IF n-qty<worn THEN
        IF NOT forced THEN RETURN cairn.action_denied('EQUIPPED','Zuerst die Ausrüstung ablegen.'); END IF;
        -- pack_action removes the offhand first, promoting it when the
        -- main weapon is the piece selected for the mandatory loss.
        IF gear->>'offhand'=item THEN gear:=gear-'offhand';
        ELSIF gear->>'weapon'=item AND gear?'offhand' THEN
          gear:=(gear-'offhand')||jsonb_build_object('weapon',gear->'offhand');
        ELSE gear:=gear-(SELECT key FROM jsonb_each_text(gear) WHERE value=item);
        END IF;
        changes:=changes||jsonb_build_object('equipment',jsonb_build_object('before',f.unit->'gear','after',gear),
          'loadout',cairn.loadout(p_id,gear)-'gear');
        warnings:=warnings||'["Die Ausrüstung ändert sich durch den Verlust."]';
      END IF;
      lost:=qty*cost;
      delta:=jsonb_build_object('item_code',item,'item_delta',-qty);
      changes:=changes||jsonb_build_object('item',jsonb_build_object('code',item,'before',n,'after',n-qty));
      description:=format('%s × %s abgeben',qty,label);
    END IF;
  ELSE RETURN invalid;
  END IF;

  IF forced THEN
    -- release consumes newly freed space before returning control.
    after_load:=current_load-lost;
    IF f.unit->>'release_bound'<>'true' OR NOT f.unit?'release_bound' THEN
      f:=cairn.spell_cost(f,after_load,pack.pending_count,c.version+1);
      fatigue_added:=f.pack_fatigue-pack.fatigue;
      after_load:=after_load+fatigue_added;
      pending:=f.pending_at IS NOT NULL;
    END IF;
    load_added:=least(coalesce((f.unit->>'load_due')::int,0),pack.capacity-after_load);
    pending:=pending OR (coalesce((f.unit->>'load_due')::int,0)>load_added AND after_load>f.pack_fatigue+cairn.bound_slots(f));
    changes:=changes||jsonb_build_object('fatigue_added',fatigue_added,'bound_load_added',load_added,'pending',pending);
    delta:=delta||jsonb_build_object('fatigue_delta',fatigue_added,
      'slot_delta',coalesce((delta->>'slot_delta')::int,0)+load_added);
    IF pending THEN warnings:=warnings||'["Eine weitere Abgabe ist erforderlich."]'; END IF;
  END IF;
  RETURN delta||jsonb_build_object('allowed',true,'description',description||'?','changes',changes,'warnings',warnings);
END $$;

-- Single source for discovery, preview and the locked recheck. t is a
-- database-generated turn, never supplied by the caller of preview/execute.
CREATE FUNCTION cairn.action_plan(t jsonb,p_kind text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE
  cid uuid:=(t->>'id')::uuid; chosen text:=CASE WHEN p_kind='use' THEN 'power' ELSE p_kind END;
  required text:=t->>'mandatory_action'; plan jsonb; pack cairn.carry_state;
  coins int:=(t->>'coins')::int; supplies int:=(t->>'supplies')::int;
  dc int; ds int; df int; di int; n int; size int; used int; projected int; cap int;
  changes jsonb; warnings jsonb; f cairn.fighters; hour_end int; extra int; wanted int; charge int;
  expiring text[];
BEGIN
  IF jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR chosen IS NULL THEN
    RETURN cairn.action_denied('INVALID_DATA','Aktion und JSON-Objekt angeben.'); END IF;
  IF required IS NOT NULL AND NOT (required='release' AND chosen='release') THEN
    RETURN cairn.action_denied('MANDATORY_ACTION',t->>'next')||jsonb_build_object('mandatory_action',required); END IF;
  CASE
    WHEN chosen IN ('buy','sell') THEN
      IF t->>'dungeon' IS NOT NULL THEN
        RETURN cairn.action_denied('IN_DUNGEON','Vor dem Handel das Verlies verlassen.'); END IF;
      plan:=cairn.trade_plan(cid,chosen,p_data);
    WHEN chosen IN ('camp','relieve') THEN
      IF chosen='camp' AND (t->>'wild' IS NOT NULL OR t->>'dungeon' IS NOT NULL) THEN
        RETURN cairn.action_denied('UNSAFE_STOP','Unterkunft erst nach Rückkehr an einen sicheren Ort.'); END IF;
      plan:=cairn.meal_plan(cid,chosen,p_data);
    WHEN chosen IN ('equip','drop','release','magic_drop','backpack','power') THEN
      plan:=cairn.inventory_plan(cid,chosen,p_data);
    ELSE RETURN cairn.action_denied('UNKNOWN_ACTION','Keine solche Aktion. Mit actions die Möglichkeiten prüfen.');
  END CASE;
  IF plan->'allowed' IS DISTINCT FROM 'true'::jsonb THEN RETURN plan; END IF;
  SELECT * INTO STRICT pack FROM cairn.carry_state WHERE id=cid;
  dc:=coalesce((plan->>'coin_delta')::int,0);
  ds:=coalesce((plan->>'supply_delta')::int,0);
  df:=coalesce((plan->>'fatigue_delta')::int,0);
  di:=coalesce((plan->>'item_delta')::int,0);
  changes:=plan->'changes';
  warnings:=coalesce(plan->'warnings','[]');
  size:=0;
  IF di<>0 THEN
    SELECT CASE WHEN pack.uses_slots THEN s.slots ELSE s.weight END,coalesce(i.quantity,0)
      INTO STRICT size,n FROM cairn.slot_catalog s LEFT JOIN cairn.inventory i
      ON i.campaign_id=cid AND i.item_code=s.code WHERE s.code=plan->>'item_code';
    changes:=changes||jsonb_build_object('item',jsonb_build_object('code',plan->>'item_code',
      'before',n,'after',n+di));
  END IF;
  cap:=coalesce((changes#>>'{capacity,after}')::int,pack.capacity);
  used:=pack.item_slots+pack.coin_slots+coalesce(pack.fatigue,0);
  projected:=used+di*size+df+coalesce((plan->>'slot_delta')::int,0)
     +cairn.ration_cost(pack.tracks_rations,supplies+ds)-pack.ration_slots
     +(pack.uses_slots AND coins+dc>=100)::int-pack.coin_slots;
  IF projected>cap THEN RETURN cairn.action_denied('PACK_FULL','Zu wenig Platz im Gepäck.'); END IF;
  IF changes->>'minutes'='480' THEN
    SELECT array_agg(a.key ORDER BY a.key) INTO expiring FROM cairn.allies a JOIN cairn.campaigns c
      ON a.campaign_id=c.id AND a.generation=c.hero_generation
      WHERE c.id=cid AND a.kind='hireling' AND a.unit->>'status'='ready'
        AND a.paid_until>c.elapsed_hours AND a.paid_until<=c.elapsed_hours+8;
    IF expiring IS NOT NULL THEN
      changes:=changes||jsonb_build_object('contracts_ending',expiring);
      warnings:=warnings||jsonb_build_array('Der Vertrag endet in dieser Wache: '||array_to_string(expiring,', '));
    END IF;
  END IF;

  -- Lodging may cross a deprivation or Stone Heart deadline. Use row
  -- values only. Scar recovery, weather and encounters are rolled by play.
  IF chosen='camp' THEN
    SELECT x.* INTO STRICT f FROM cairn.fighters x JOIN cairn.campaigns c
      ON x.campaign_id=c.id AND x.generation=c.hero_generation WHERE c.id=cid;
    SELECT elapsed_hours+8 INTO hour_end FROM cairn.campaigns WHERE id=cid;
    f.pack_fatigue:=f.pack_fatigue+df;
    IF changes->'needs_after'<>'[]' AND f.next_fatigue_at<=hour_end THEN
      f:=cairn.spell_cost(f,projected,1,(t->>'version')::int+1);
      projected:=projected+f.pack_fatigue-pack.fatigue-df;
      df:=f.pack_fatigue-pack.fatigue;
      warnings:=warnings||'["Anhaltender Mangel kostet Erschöpfung."]';
    END IF;
    extra:=coalesce((f.unit->>'extra_load')::int,0);
    wanted:=coalesce((f.unit->>'forfeit_slot')::boolean,false)::int +
        CASE WHEN f.unit ? 'stone_since' AND NOT f.unit ? 'debt_paid'
          THEN greatest(0,hour_end-(f.unit->>'stone_since')::int)/720 ELSE 0 END;
    charge:=least(wanted-extra,cap-projected);
    projected:=projected+charge;
    IF charge>0 THEN warnings:=warnings||'["Gebundene Last belegt zusätzlichen Platz."]'; END IF;
    IF f.pending_at IS NOT NULL OR wanted>extra+charge THEN
      warnings:=warnings||'["Nach dem Lager die fällige Gepäckabgabe prüfen."]'; END IF;
  END IF;

  changes:=changes||jsonb_build_object(
    'coins',jsonb_build_object('before',coins,'after',coins+dc),
    'supplies',jsonb_build_object('before',supplies,'after',supplies+ds),
    'slots',jsonb_build_object('before',used,'after',projected),
    'free',jsonb_build_object('before',pack.capacity-used,'after',cap-projected),
    'load_unit',CASE WHEN pack.uses_slots THEN 'slots' ELSE 'weight' END);
  IF pack.uses_slots THEN
    changes:=changes||jsonb_build_object('fatigue',jsonb_build_object('before',pack.fatigue,'after',pack.fatigue+df));
    IF projected=10 THEN
      warnings:=warnings||'["Alle zehn Plätze belegt. Danach sind die HP null."]';
      changes:=changes||'{"hp_after":0}'::jsonb;
    END IF;
  END IF;
  RETURN (plan-ARRAY['coin_delta','supply_delta','item_delta','item_code','fatigue_delta','slot_delta'])
    ||jsonb_build_object('option',chosen,'data',p_data,'version',t->'version','place_key',t->'place_key',
          'confirmation_required',true,'changes',changes,'warnings',warnings);
END $$;

CREATE FUNCTION cairn.actions(p_id uuid,p_category text)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE
  t jsonb; info jsonb; opt record; plan jsonb; yes jsonb:='[]'; no jsonb:='[]';
  has_vendor boolean:=false; has_room boolean:=false; pack cairn.carry_state;
BEGIN
  IF p_category IS NULL OR p_category NOT IN ('trade','food','inventory') THEN
    RETURN cairn.action_denied('UNKNOWN_CATEGORY','food, trade oder inventory wählen.'); END IF;
  IF NOT EXISTS(SELECT FROM cairn.campaigns WHERE id=p_id) THEN
    RETURN cairn.action_denied('UNKNOWN_CAMPAIGN','Abenteuer nicht gefunden.'); END IF;
  t:=cairn.turn(p_id);
  SELECT * INTO STRICT pack FROM cairn.carry_state WHERE id=p_id;
  info:=jsonb_build_object('ok',true,'version',t->'version','category',p_category,
    'mandatory_action',t->'mandatory_action','place_key',t->'place_key','coins',t->'coins','supplies',t->'supplies',
    'capacity',pack.capacity,'free',pack.capacity-pack.item_slots-pack.coin_slots-coalesce(pack.fatigue,0));
  IF t->>'mandatory_action' IS NOT NULL AND NOT (t->>'mandatory_action'='release' AND p_category='inventory') THEN
    RETURN info||jsonb_build_object('available',yes,'unavailable',jsonb_build_array(
       cairn.action_denied('MANDATORY_ACTION',t->>'next')),'next',t->'next'); END IF;
  FOR opt IN
    SELECT kind,data FROM cairn.trade_candidates(p_id,p_category) WHERE p_category IN ('trade','food')
    UNION ALL SELECT kind,data FROM cairn.inventory_candidates(p_id) WHERE p_category='inventory'
    UNION ALL SELECT 'relieve','{"need":"food"}'::jsonb WHERE p_category='food'
    UNION ALL SELECT 'camp',jsonb_build_object('npc',l.npc_key,'room',l.room,'safe_rest',true)
      FROM cairn.local_lodgings l WHERE l.campaign_id=p_id AND p_category='food'
    ORDER BY 1,2
  LOOP
    plan:=cairn.action_plan(t,opt.kind,opt.data);
    has_vendor:=has_vendor OR opt.kind='buy';
    has_room:=has_room OR opt.kind='camp';
    IF plan->>'allowed'='true' THEN
      -- Only preview issues an executable identifier and full cost breakdown.
      yes:=yes||jsonb_build_array(plan-ARRAY['confirmation_required','version','place_key','allowed','changes']);
    ELSE
      no:=no||jsonb_build_array((plan-ARRAY['ok','allowed'])||jsonb_build_object('option',opt.kind,'data',opt.data));
    END IF;
  END LOOP;
  IF NOT has_vendor AND p_category<>'inventory' THEN
    no:=no||jsonb_build_array(jsonb_build_object('option','buy',
        'code',CASE WHEN t->>'place_key' IS NULL THEN 'NO_POSITION' ELSE 'NO_LOCAL_OFFER' END,
        'reason',CASE WHEN t->>'place_key' IS NULL THEN 'Zuerst den tatsächlichen Kartenort festlegen.'
          ELSE 'Kein passendes Händlerangebot vor Ort.' END));
  END IF;
  IF NOT has_room AND p_category='food' THEN
    no:=no||'[{"option":"camp","code":"NO_LOCAL_OFFER","reason":"Keine Unterkunft vor Ort bestätigt."}]';
  END IF;
  RETURN info||jsonb_build_object('available',yes,'unavailable',no);
END $$;

CREATE FUNCTION cairn.quote_receipt(q cairn.action_quotes)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT q.plan||jsonb_build_object('action_id',q.action_id,
     'expires_at',to_char(q.expires_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))
$$;

CREATE FUNCTION cairn.preview(p_id uuid,p_version int,p_option text,p_data jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; plan jsonb; q cairn.action_quotes;
BEGIN
  SELECT * INTO c FROM cairn.campaigns WHERE id=p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN cairn.action_denied('UNKNOWN_CAMPAIGN','Abenteuer nicht gefunden.'); END IF;
  IF c.version IS DISTINCT FROM p_version THEN
    RETURN cairn.action_denied('STALE_OFFER','Spielstand geändert. Angebote erneut abfragen.'); END IF;
  plan:=cairn.action_plan(cairn.turn(p_id),p_option,p_data);
  IF plan->'allowed' IS DISTINCT FROM 'true'::jsonb THEN RETURN plan; END IF;
  -- Retain receipts indefinitely. Prune abandoned quotes after a grace period.
  DELETE FROM cairn.action_quotes WHERE campaign_id=p_id AND result IS NULL
     AND expires_at<statement_timestamp()-interval '1 day';
  -- One live decision per campaign. Retrying an identical preview must
  -- not leave a second token that can outlive a refusal.
  SELECT * INTO q FROM cairn.action_quotes WHERE campaign_id=p_id AND result IS NULL
    AND NOT cancelled AND expires_at>clock_timestamp() FOR UPDATE;
  IF FOUND THEN
    IF q.generation=c.hero_generation AND q.version=c.version AND q.plan=plan THEN
      RETURN cairn.quote_receipt(q);
    END IF;
    UPDATE cairn.action_quotes SET cancelled=true WHERE action_id=q.action_id;
  END IF;
  INSERT INTO cairn.action_quotes(campaign_id,generation,version,plan)
    VALUES(p_id,c.hero_generation,p_version,plan) RETURNING * INTO q;
  RETURN cairn.quote_receipt(q);
END $$;

CREATE FUNCTION cairn.cancel_quote(p_id uuid,p_action_id text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE q cairn.action_quotes;
BEGIN
  IF pg_input_is_valid(p_action_id,'uuid') IS TRUE THEN
    SELECT * INTO q FROM cairn.action_quotes WHERE campaign_id=p_id AND action_id=p_action_id::uuid FOR UPDATE;
  END IF;
  IF q.action_id IS NULL THEN RETURN cairn.action_denied('UNKNOWN_OFFER','Angebot nicht gefunden.'); END IF;
  IF q.result IS NOT NULL THEN RETURN cairn.action_denied('ALREADY_EXECUTED','Bereits gebucht. Beleg prüfen.'); END IF;
  UPDATE cairn.action_quotes SET cancelled=true WHERE action_id=q.action_id;
  RETURN '{"ok":true,"cancelled":true}';
END $$;

-- Keep the existing event ledger and mechanical engines. Only the exact
-- stored action and a server-generated description can reach play here.
CREATE FUNCTION cairn.execute(p_id uuid,p_version int,p_action_id text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; q cairn.action_quotes; t jsonb; plan jsonb; kind text; data jsonb;
  answer jsonb; projected jsonb; actual int; minutes bigint; narration text;
  stale jsonb:=cairn.action_denied('STALE_OFFER','Spielstand oder Konditionen geändert. Neu abfragen und bestätigen lassen.');
BEGIN
  SELECT * INTO c FROM cairn.campaigns WHERE id=p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN cairn.action_denied('UNKNOWN_CAMPAIGN','Abenteuer nicht gefunden.'); END IF;
  IF pg_input_is_valid(p_action_id,'uuid') IS TRUE THEN
    SELECT * INTO q FROM cairn.action_quotes WHERE campaign_id=p_id AND action_id=p_action_id::uuid FOR UPDATE;
  END IF;
  IF q.action_id IS NULL THEN RETURN cairn.action_denied('UNKNOWN_OFFER','Angebot nicht gefunden.'); END IF;
  IF q.version IS DISTINCT FROM p_version THEN RETURN stale; END IF;
  IF q.result IS NOT NULL THEN
    RETURN jsonb_build_object('ok',true,'receipt',cairn.quote_receipt(q),'result',q.result,'turn',cairn.turn(p_id));
  END IF;
  IF q.cancelled THEN RETURN cairn.action_denied('CANCELLED_OFFER','Dieses Angebot wurde abgelehnt oder ersetzt.'); END IF;
  IF q.expires_at<=clock_timestamp() THEN RETURN cairn.action_denied('EXPIRED_OFFER','Angebot abgelaufen. Neu abfragen.'); END IF;
  IF c.version<>q.version OR c.hero_generation<>q.generation THEN RETURN stale; END IF;
  kind:=q.plan->>'option';
  data:=q.plan->'data';
  t:=cairn.turn(p_id);
  plan:=cairn.action_plan(t,kind,data);
  IF plan IS DISTINCT FROM q.plan THEN
    UPDATE cairn.action_quotes SET cancelled=true WHERE action_id=q.action_id;
    RETURN stale;
  END IF;
  IF kind='camp' THEN data:=data-'npc'; END IF;
  narration:='Bestätigt: '||rtrim(plan->>'description','?')||'.';
  projected:=plan->'changes';
  -- A mismatch or a legacy guard aborts the nested transaction, including
  -- the version increment, stock changes, event and any automatic effects.
  BEGIN
    answer:=cairn.play(p_id,p_version,kind,narration,data);
    t:=answer->'turn';
    SELECT item_slots+coin_slots+coalesce(fatigue,0) INTO STRICT actual FROM cairn.carry_state WHERE id=p_id;
    SELECT 60*(elapsed_hours::bigint-c.elapsed_hours)+minute-c.minute INTO STRICT minutes
      FROM cairn.campaigns WHERE id=p_id;
    IF (t->>'version')::int IS DISTINCT FROM p_version+1
       OR t->'coins' IS DISTINCT FROM projected#>'{coins,after}'
       OR t->'supplies' IS DISTINCT FROM projected#>'{supplies,after}'
       OR actual IS DISTINCT FROM (projected#>>'{slots,after}')::int
       OR minutes IS DISTINCT FROM (projected->>'minutes')::int
       OR (projected ? 'uses' AND answer#>'{result,detail,remaining}' IS DISTINCT FROM projected#>'{uses,after}')
       OR (projected ? 'capacity' AND t#>'{pack,capacity}' IS DISTINCT FROM projected#>'{capacity,after}')
       OR (projected ? 'fatigue' AND t#>'{pack,fatigue}' IS DISTINCT FROM projected#>'{fatigue,after}')
       OR (projected ? 'pending' AND t#>'{pack,pending}' IS DISTINCT FROM projected->'pending')
       OR (projected ? 'needs_after' AND t#>'{pack,needs}' IS DISTINCT FROM projected->'needs_after')
       OR (projected ? 'hp_after' AND t#>'{fighter,hp}' IS DISTINCT FROM projected->'hp_after')
       OR (projected ? 'stock' AND answer#>'{result,detail,stock}' IS DISTINCT FROM projected#>'{stock,after}')
       OR (kind IN ('buy','sell') AND answer#>'{result,detail,unit_price}' IS DISTINCT FROM plan#>'{offer,unit_price}')
       OR (kind='camp' AND answer#>'{result,detail,paid}' IS DISTINCT FROM plan#>'{offer,total_gold}')
       OR (projected ? 'resupply' AND (t#>'{wild,camp_meal}' IS DISTINCT FROM 'false'::jsonb
            OR jsonb_array_length(t#>'{wild,pending}') IS DISTINCT FROM 1))
       OR (projected ? 'equipment' AND t#>'{fighter,gear}' IS DISTINCT FROM projected#>'{equipment,after}')
       OR (projected ? 'item' AND coalesce((SELECT i.quantity FROM cairn.inventory i
            WHERE i.campaign_id=p_id AND i.item_code=projected#>>'{item,code}'),0)
            IS DISTINCT FROM (projected#>>'{item,after}')::int) THEN
      RAISE SQLSTATE 'PC022' USING MESSAGE='settlement differs from preview';
    END IF;
  EXCEPTION
    WHEN SQLSTATE 'PC022' THEN RETURN cairn.action_denied('PLAN_MISMATCH','Abweichung von der Vorschau. Nichts gebucht, Regeln prüfen.');
    WHEN raise_exception OR invalid_parameter_value THEN
      RETURN cairn.action_denied('ACTION_BLOCKED','Die Spielregeln verhindern diese Aktion. Nichts gebucht, Spielstand prüfen.');
  END;
  UPDATE cairn.action_quotes SET result=answer->'result' WHERE action_id=q.action_id;
  RETURN answer||jsonb_build_object('ok',true,'receipt',cairn.quote_receipt(q));
END $$;

CREATE FUNCTION cairn.scene(p_id uuid,p_version int,p_text text)
RETURNS jsonb LANGUAGE sql SET search_path=pg_catalog AS $$
  SELECT cairn.play(p_id,p_version,'scene',p_text,'{}')
$$;

ALTER FUNCTION cairn.play_help(text) RENAME TO play_help_v21;
CREATE FUNCTION cairn.play_help(topic text) RETURNS text
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT CASE WHEN topic IN ('aktionen','actions','essen','kaufen','inventar') THEN
    'Vor einem Angebot SELECT cairn.actions(''ID'',''food''); alternativ trade oder inventory. '
    'Bei mandatory_action zuerst turn.next, bei release nur die Abgabe aus inventory. '
    'food trennt Reisevorrat kaufen, bei Hunger selbst essen und gebuchte Kost und Logis. Bei Unklarheit nachfragen. '
    'Kein eigenständiger Kauf einer warmen Mahlzeit. Keine Preise ableiten. '
    'Nur available mit option und data nutzen. Bei unavailable den Grund nennen, bei CHOOSE_FEED die Empfänger mit feed klären. '
    'Die neue Vorschau eines Zimmers setzt voraus, dass der sichere Halt weiter feststeht. '
    'SELECT cairn.preview(''ID'',VERSION,''OPTION'',''DATEN''); Menge bei Bedarf vorab mit quantity ändern. '
    'Bei allowed=true description, changes und warnings vollständig vorlegen. Bei Widerspruch berichtigen und erneut fragen. '
    'Erst nach Zustimmung SELECT cairn.execute(''ID'',VERSION,''ACTION_ID''); nur mit der action_id dieser Vorschau. '
    'Bei Ablehnung oder Änderung SELECT cairn.cancel_quote(''ID'',''ACTION_ID''); kein Ersatzkauf. '
    'Eine andere gültige Vorschau ersetzt die vorige. Nach 30 Minuten Echtzeit neue Vorschau. Bei Timeout exakt denselben execute-Aufruf wiederholen. '
    'Bei ok=true nur result auswerten, bei späterer turn.version zwischenzeitliche Ereignisse prüfen. '
    'Bei Fehler nie über play, Beute oder Geschenke ausweichen. Szene ohne mechanischen Effekt mit cairn.scene(ID,VERSION,TEXT). '
    'Nur tatsächlich verfügbare sichere Zimmer vor Ort einmal mit cairn.lodging_offer(ID,VERSION,NPC,''room'',true) oder private erfassen. '
    'Schließen mit false. Händlerbestand siehe handel. Für Gäste und Tiere Hilfe markt.'
  ELSE
    CASE WHEN topic IN ('handel','markt','gepäck','gepaeck','rationen','verband','spiel','spielleiter') THEN
       'Für Handel, Essen und Gepäck vor jedem Angebot actions, preview und nach Zustimmung execute verwenden. Hilfe aktionen. '
       ELSE '' END ||
    replace(replace(cairn.play_help_v21(topic),'Altpreise siehe cairn.guide_prices.',
         'Altpreise siehe cairn.trade_catalog. Handbuchpreise siehe cairn.guide_prices.'),
         'Preis und Packungsgröße vorab aus campaign_context.economy.local_shop prüfen.',
         'Preis und Packungsgröße vorab mit actions und preview prüfen.') ||
    CASE WHEN topic='?' THEN ' Aktionen: aktionen, essen, kaufen, inventar.' ELSE '' END
  END
$$;

-- Preserve the previous startup text and directory. Replace the generic
-- play instruction for this subset without copying old startup templates.
DO $$
DECLARE intro text:=cairn.warden_intro(); boot text; rules21 text;
  guide text:='API 22. Vor jedem Angebot zu Essen, Handel oder Gepäck SELECT cairn.actions(''ID'',''food''); '
    'bzw. trade oder inventory abfragen. Bei unklarer Absicht nachfragen. Hilfe mit SELECT cairn.play_help(''aktionen''); '
    'Nur verfügbare Optionen anbieten. Keine Preise erfinden. SELECT cairn.preview(''ID'',VERSION,''OPTION'',''DATEN''); '
    'Frage, Kosten und Warnungen zeigen. Nur nach Zustimmung SELECT cairn.execute(''ID'',VERSION,''ACTION_ID''); '
    'Bei Ablehnung cancel_quote. Kein Ersatz über play. Beachte turn.mandatory_action und turn.action_categories. ';
BEGIN
  SELECT instructions INTO STRICT boot FROM cairn.instant_start;
  SELECT rules INTO STRICT rules21 FROM cairn.start_context;
  IF NOT starts_with(boot,intro) OR NOT starts_with(rules21,intro) THEN RAISE EXCEPTION 'unexpected startup text'; END IF;
  boot:=intro||guide||replace(substr(boot,length(intro)+1),'Pro Zug SELECT cairn.play','Für andere Aktionen SELECT cairn.play');
  EXECUTE format($view$
    CREATE OR REPLACE VIEW cairn.instant_start AS
    SELECT 22 AS api_version, gen_random_uuid() AS new_id, %L::text AS instructions,
      (SELECT coalesce(jsonb_agg(x ORDER BY x.updated_at DESC, x.id),'[]'::jsonb) FROM
       (SELECT c.id,c.name,c.character_name,c.version,c.status,c.updated_at,
           coalesce((cairn.origin_summary(c.id)->>'pending')::boolean,false) AS creating, s.difficulty
        FROM cairn.campaign_context c LEFT JOIN cairn.warden_settings s ON s.campaign_id=c.id
        WHERE c.status <> 'closed' ORDER BY c.updated_at DESC,c.id LIMIT 12) x) AS open_games,
      (SELECT count(*) FROM cairn.campaigns WHERE lifecycle_status='open') AS open_count
  $view$,boot);
  EXECUTE format($view$
    CREATE OR REPLACE VIEW cairn.start_context AS
    SELECT 22 AS api_version,%L::text AS rules,
           (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.updated_at DESC,c.id),'[]'::jsonb)
            FROM cairn.campaign_context c) AS campaigns
  $view$,intro||guide||substr(rules21,length(intro)+1));
END $$;
INSERT INTO cairn.schema_migrations(version) VALUES(22);
COMMIT;
