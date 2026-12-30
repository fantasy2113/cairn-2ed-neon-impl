-- API 24. Existing saves, opt-in restricted player and trusted world author.
-- Adapted from Yochai Gal, Cairn 2e, CC BY-SA 4.0. See docs/engine-v24.md.
BEGIN;
DO $$
BEGIN
  IF (SELECT api_version FROM cairn.instant_start) IS DISTINCT FROM 23 OR
     (SELECT api_version FROM cairn.start_context) IS DISTINCT FROM 23 OR
     (SELECT array_agg(version ORDER BY version) FROM cairn.schema_migrations)
       IS DISTINCT FROM ARRAY(SELECT generate_series(1,23)) THEN
    RAISE EXCEPTION 'expected API 23 and migrations 001 through 023';
  END IF;
END $$;

-- Cluster-wide roles. Fail on any name collision. Do not adopt an existing
-- identity, change a login or grant membership to a deployment account.
CREATE ROLE cairn_player NOLOGIN NOINHERIT;
CREATE ROLE cairn_engine NOLOGIN NOINHERIT;

-- Explicit admission policy, independent of the legacy play dispatcher.
-- A future command is inaccessible until classified. There is deliberately
-- no "take": free items must first become local, single-use rewards.
CREATE TABLE cairn.action_access (
  kind text PRIMARY KEY, actor text NOT NULL CHECK (actor IN ('player','warden','creation'))
);
INSERT INTO cairn.action_access
SELECT unnest(ARRAY[
  'buy','sell','relieve','camp','equip','backpack','power','use','drop','magic_drop','release',
  'strike','withdraw','panic','calm','magic_pickup','cast','recharge','settle_debt','break_vow',
  'influence','pain_band','shift','maneuver','attack','reload','escape','breathe','care','aid','heal_scar','expire',
  'travel','short_walk','wait','explore','wilderness','end_wild','route','watch','wild_event','wild_light',
  'team_split','team_join','team_watch','team_event','team_route','enter','leave','delve','light','resolve','rescue',
  'hire','renew','mount','ally_save','ally_rest','ally_care','saddle','feed_ally','stow','retrieve','dismiss',
  'downtime','seek','plan','work','discount','bargain','consequence','cancel_project','rest','skip_camp',
  'pull_cart','load_vehicle','unload_vehicle','service','vehicle',
  'roll','swap','save','ready','origin','choose','market','finish','choose_difficulty',
  'scene','oracle','check','recover','replace','retire','close','quest_abandon','loot_claim','quest_claim'
]),'player'
UNION ALL SELECT unnest(ARRAY[
  'location_add','link_add','npc_add','npc_move','npc_attitude','quest_add','quest_step',
  'shop_offer','loot_register','quest_offer','lodging_offer','magic_find','ally_stats','herbology',
  'harm','trap','exhaust','deprive','fight','open_encounter'
]),'warden'
UNION ALL SELECT unnest(ARRAY['abenteuer','begin','start']),'creation';

-- Some player commands also accept an authored effect. Apply the same
-- boundary at preview, cancellation and settlement, including older IDs.
CREATE FUNCTION cairn.action_actor(k text,d jsonb) RETURNS text
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT CASE WHEN (k='delve' AND d?'trap') OR (k='work' AND d?'attitude')
    THEN 'warden' ELSE a.actor END FROM cairn.action_access a WHERE a.kind=k
$$;

ALTER FUNCTION cairn.decision_categories(text) RENAME TO decision_categories_v23;
CREATE FUNCTION cairn.decision_categories(required text) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
  SELECT cairn.decision_categories_v23(required)||CASE
    WHEN required IS NULL THEN '["character","story","quests"]'::jsonb
    WHEN required IN ('origin','dead','incapacitated') THEN '["character"]'::jsonb
    ELSE '[]'::jsonb END
$$;

ALTER FUNCTION cairn.more_options(jsonb) RENAME TO more_options_v23;
CREATE FUNCTION cairn.more_options(t jsonb)
RETURNS TABLE(category text,kind text,fields jsonb,sample jsonb,label text,risk text)
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  WITH specs(cat,cmd,shape,title,note) AS (VALUES
    ('character','roll','{}','Attribute auswürfeln','Einmalig je Held, 3W6 pro Attribut.'),
    ('character','swap','{"first":"string","second":"string"}','Zwei Werte tauschen','Einmal vor dem ersten Rettungswurf oder Kampfbeginn.'),
    ('character','ready','{}','Kampfprofil aktivieren','1W6 HP. Der freiwillige Tausch entfällt danach.'),
    ('character','choose_difficulty','{"difficulty":"string"}','Schwierigkeit wählen','Einmalige Wahl für die Erzählung.'),
    ('character','origin','{"background":"number|string","youngest":"boolean"}','Herkunft bestimmen','Einmalige Würfe für Geschichten und Ausstattung.'),
    ('character','choose','{"index":"number","answer":"string"}','Frage beantworten','Nur die nächste offene Frage.'),
    ('character','market','{"items":"array"}','Einmalige Ausstattung wählen','Nur im Rahmen der gewährten Mittel.'),
    ('character','finish','{"hero":"string","leave":"array"}','Erschaffung abschließen','Name, Bindungen und alle ausgelassenen Gegenstände prüfen.'),
    ('character','recover','{"helper":"string"}','Mit Hilfe erholen','Einmalige Erholung mit einem tatsächlich verfügbaren Helfer.'),
    ('character','replace','{"name":"string","vigor":"number","finesse":"number","insight":"number","hireling":"string","confirm":"boolean"}','Nachfolger wählen','Bisherigen Helden und Gepäck dauerhaft archivieren.'),
    ('character','retire','{"name":"string","vigor":"number","finesse":"number","insight":"number"}','Zur Ruhe setzen','Endgültig. Bisheriger Held und Gepäck werden archiviert.'),
    ('character','close','{}','Abenteuer endgültig beenden','Keine Wiedereröffnung möglich.'),
    ('story','scene','{}','Vereinbarte Szene festhalten','Text unter narration angeben. Keine Bewegung, kein Fund.'),
    ('story','oracle','{}','Orakel befragen','Frage im Voraus klären. Der Wurf entscheidet.'),
    ('story','check','{"attribute":"string","cost":"string"}','Probe mit 2W6','Bei Rückschlag bis zu zwei Punkte Gesundheit oder Vorräte verlieren.'),
    ('story','save','{"attribute":"string"}','Rettungswurf ablegen','Risiko und Konsequenz vorher festlegen. W20 gegen den aktuellen Wert.'),
    ('party','vehicle','{"key":"string","product":"string","confirm":"boolean"}','Fahrzeug kaufen','Nur bei bestätigtem Angebot zum Handbuchpreis.'),
    ('quests','quest_abandon','{"key":"string"}','Auftrag aufgeben','Anspruch auf die Belohnung erlischt.'),
    ('quests','loot_claim','{"key":"string"}','Fund oder Geschenk annehmen','Nur vor Ort. Einmalig, Platz und Geldgrenze beachten.'),
    ('quests','quest_claim','{"key":"string"}','Belohnung abholen','Erst nach Abschluss. Falls nötig beim Auftraggeber. Einmalig.')
  ), candidates(cmd,payload) AS (
    SELECT unnest(ARRAY['roll','ready','close','oracle','finish']),'{}'::jsonb
    UNION ALL SELECT 'swap',jsonb_build_object('first',a,'second',b)
      FROM (VALUES ('str','dex'),('str','wil'),('dex','wil')) x(a,b)
    UNION ALL SELECT 'save',jsonb_build_object('attribute',a) FROM unnest(ARRAY['str','dex','wil']) a
    UNION ALL SELECT 'check',jsonb_build_object('attribute',a,'cost',b)
      FROM unnest(ARRAY['vigor','finesse','insight']) a CROSS JOIN unnest(ARRAY['health','supplies']) b
    UNION ALL SELECT 'choose_difficulty',jsonb_build_object('difficulty',w.difficulty) FROM cairn.warden_modes w
      WHERE t#>>'{warden,difficulty}' IS NULL
    UNION ALL SELECT 'recover',jsonb_build_object('helper',n.key) FROM cairn.npcs n
      WHERE n.campaign_id=(t->>'id')::uuid AND n.location_key=t->>'place_key' AND n.attitude>=1
    UNION ALL SELECT 'replace',jsonb_build_object('hireling',m.key,'confirm',true)
      FROM jsonb_each(t->'party') m WHERE m.value @> '{"kind":"hireling","available":true}'
    UNION ALL SELECT 'quest_abandon',jsonb_build_object('key',q.key)
      FROM cairn.quests q WHERE q.campaign_id=(t->>'id')::uuid AND q.status='active'
    UNION ALL SELECT r.source_kind||'_claim',jsonb_build_object('key',r.source_key)
      FROM cairn.rewards r WHERE r.campaign_id=(t->>'id')::uuid AND r.claimed_version IS NULL
        AND (r.source_kind='quest' OR r.location_key=t->>'place_key')
  ), world(cmd,shape,title) AS (VALUES
    ('location_add','{"key":"string","name":"string","description":"string"}','Ort anlegen'),
    ('link_add','{"from":"string","to":"string","hours":"number","minutes":"number"}','Weg anlegen'),
    ('npc_add','{"key":"string","name":"string","description":"string","location":"string"}','Person einführen'),
    ('npc_move','{"key":"string","location":"string"}','Person versetzen'),
    ('npc_attitude','{"key":"string","delta":"number"}','Einstellung ändern'),
    ('quest_add','{"key":"string","title":"string","objective":"string","target":"number","giver":"string"}','Auftrag anlegen'),
    ('quest_step','{"key":"string"}','Erreichtes Ziel verbuchen'),
    ('shop_offer','{"npc":"string","product":"string","quantity":"number","pricing":"string"}','Handbuchware anbieten'),
    ('lodging_offer','{"npc":"string","room":"string","open":"boolean"}','Unterkunft ändern'),
    ('loot_register','{"key":"string","coins":"number","supplies":"number","quantity":"number","item":"string"}','Lokalen Fund oder Geschenk registrieren'),
    ('quest_offer','{"key":"string","coins":"number","supplies":"number","quantity":"number","item":"string"}','Belohnung vereinbaren'),
    ('magic_find','{"key":"string","code":"string","form":"string","name":"string","effect":"string","slots":"number","charges":"number","recharge":"string"}','Magischen Fund übergeben'),
    ('harm','{"attribute":"string","amount":"number","die":"number"}','Attributsschaden erleiden'),
    ('trap','{"attribute":"string","trigger":"string","die":"number","armor":"number"}','Falle auslösen'),
    ('exhaust','{}','Erschöpfung erleiden'),
    ('deprive','{"need":"string"}','Mangel vermerken'),
    ('open_encounter','{"foe":"string","threat":"number"}','Begegnung beginnen'),
    ('fight','{"name":"string","str":"number","wil":"number","hp":"number","die":"number","armor":"number",
      "area":"array","counter_mode":"string","noisy":"boolean","members":"object","targets":"object","leader":"string",
      "detachment":"boolean","blast":"boolean","weapon_type":"string","melee":"boolean"}','Kampf beginnen')
  )
  SELECT * FROM cairn.more_options_v23(t)
  UNION ALL SELECT s.cat,s.cmd,s.shape::jsonb,c.payload,s.title,s.note
    FROM specs s LEFT JOIN candidates c ON c.cmd=s.cmd
  UNION ALL SELECT 'world',w.cmd,w.shape::jsonb,NULL::jsonb,w.title,
    'Nur der Spielleiter darf feststehende Tatsachen und Folgen registrieren. Schadenswürfe und Initiative können den Helden gefährden.'
    FROM world w
$$;

CREATE OR REPLACE FUNCTION cairn.decision_options(t jsonb)
RETURNS TABLE(category text,kind text,fields jsonb,sample jsonb,label text,risk text)
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT CASE WHEN a.actor='warden' THEN 'world' ELSE o.category END,
    o.kind,o.fields,o.sample,o.label,o.risk
  FROM (
    SELECT * FROM cairn.travel_options(t)
    UNION ALL SELECT * FROM cairn.party_options(t)
    UNION ALL SELECT * FROM cairn.combat_options(t)
    UNION ALL SELECT * FROM cairn.more_options(t)
  ) o JOIN cairn.action_access a ON a.kind=o.kind
$$;

CREATE OR REPLACE FUNCTION cairn.apply_decision(cid uuid,v int,k text,story text,d jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
  CASE k
  WHEN 'lodging_offer' THEN
    RETURN cairn.lodging_offer(cid,v,d->>'npc',d->>'room',(d->>'open')::boolean);
  WHEN 'choose_difficulty' THEN
    PERFORM cairn.choose_difficulty(cid,v,d->>'difficulty');
    -- Reuse the versioned scene event without changing the saved location text.
    RETURN cairn.play(cid,v,'scene',(SELECT scene FROM cairn.campaigns WHERE id=cid),'{}');
  WHEN 'shop_offer' THEN
    IF d->>'pricing' IS DISTINCT FROM 'guide' THEN RAISE EXCEPTION 'Handbuchpreis erforderlich'; END IF;
  ELSE NULL;
  END CASE;
  RETURN cairn.play(cid,v,k,story,d);
END $$;

-- Bind an award to the registered terms including its item and provenance.
ALTER FUNCTION cairn.action_plan(jsonb,text,jsonb) RENAME TO action_plan_v23;
CREATE FUNCTION cairn.action_plan(t jsonb,p_kind text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE plan jsonb; award jsonb; quest jsonb;
BEGIN
  IF p_kind='choose_difficulty' AND t#>>'{warden,difficulty}' IS NOT NULL THEN
    RETURN cairn.action_denied('ALREADY_SELECTED','Die Schwierigkeit steht bereits fest.'); END IF;
  IF p_kind='scene' AND (jsonb_typeof(p_data->'narration') IS DISTINCT FROM 'string') THEN
    RETURN cairn.action_denied('INVALID_DATA','Szenentext unter narration angeben.'); END IF;
  plan:=cairn.action_plan_v23(t,p_kind,p_data);
  IF plan->>'allowed' IS DISTINCT FROM 'true' THEN RETURN plan; END IF;
  IF p_kind IN ('quest_claim','loot_claim') THEN
    SELECT to_jsonb(r)-'campaign_id' INTO STRICT award FROM cairn.rewards r
      WHERE r.campaign_id=(t->>'id')::uuid AND r.source_key=p_data->>'key' AND r.source_kind=split_part(p_kind,'_',1);
    plan:=plan||jsonb_build_object('reward',award,'description',format('%s %s Gold, %s Mahlzeiten, %s.',
      plan->>'description',award->>'coins',award->>'supplies',
      CASE WHEN award->>'item_code' IS NULL THEN 'kein Gegenstand' ELSE (award->>'quantity')||' × '||(award->>'item_code') END));
  END IF;
  IF p_kind IN ('quest_claim','quest_abandon','quest_step','quest_offer') THEN
    SELECT to_jsonb(q)-'campaign_id' INTO STRICT quest FROM cairn.quests q
      WHERE q.campaign_id=(t->>'id')::uuid AND q.key=p_data->>'key';
    plan:=plan||jsonb_build_object('quest',quest);
  END IF;
  RETURN plan;
END $$;


-- A new adventure has no campaign row to lock yet. Serialize proposals
-- and execution on its future UUID. Attach its receipt to the real FK
-- only when campaign creation and all initial rolls have succeeded.
ALTER TABLE cairn.action_quotes ALTER COLUMN campaign_id DROP NOT NULL,
  ADD COLUMN proposed_id uuid,
  ADD CONSTRAINT quote_scope CHECK (
    (campaign_id IS NOT NULL AND proposed_id IS NULL) OR
    (campaign_id IS NULL AND proposed_id IS NOT NULL AND version=-1 AND result IS NULL));
CREATE UNIQUE INDEX one_proposed_game ON cairn.action_quotes(proposed_id)
  WHERE proposed_id IS NOT NULL AND NOT cancelled;

CREATE FUNCTION cairn.new_game_plan(cid uuid,k text,d jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE story text:=d->>'narration';
BEGIN
  IF cid IS NULL OR jsonb_typeof(d) IS DISTINCT FROM 'object' OR length(d::text)>10000
    OR jsonb_typeof(d->'narration') IS DISTINCT FROM 'string' OR NOT cairn.has_content(story)
    OR length(story)>4000 OR jsonb_typeof(d->'difficulty') IS DISTINCT FROM 'string'
    OR NOT EXISTS(SELECT FROM cairn.action_access WHERE kind=k AND actor='creation') THEN
    RETURN cairn.action_denied('INVALID_DATA','Neue ID, Name, Anfangsszene und Schwierigkeitsgrad vereinbaren.');
  END IF;
  IF EXISTS(SELECT FROM cairn.campaigns WHERE id=cid) THEN
    RETURN cairn.action_denied('STALE_OFFER','Diese ID ist schon vergeben.'); END IF;
  BEGIN
    INSERT INTO cairn.action_probes(backend) VALUES(pg_backend_pid());
    PERFORM cairn.play(cid,-1,k,story,d-'narration');
    RAISE SQLSTATE 'PC024';
  EXCEPTION
    WHEN SQLSTATE 'PC024' THEN NULL;
    WHEN raise_exception OR data_exception OR integrity_constraint_violation THEN
      RETURN cairn.action_denied('INVALID_DATA','Name, Schwierigkeitsgrad, Hintergrund und Eingaben prüfen.');
  END;
  RETURN jsonb_build_object('allowed',true,'option',k,'data',d,'version',-1,'category','creation',
    'confirmation_required',true,'description',format('„%s“ auf Stufe %s beginnen?',d->>'name',d->>'difficulty'),
    'changes','{"minutes":0,"rolls_on_execution":true}'::jsonb,
    'warnings','["Ausgangslage und Hintergrund bestätigen. Die Werte werden einmalig ausgewürfelt."]'::jsonb);
END $$;

ALTER FUNCTION cairn.preview(uuid,int,text,jsonb) RENAME TO warden_preview;
ALTER FUNCTION cairn.execute(uuid,int,text) RENAME TO warden_execute;
ALTER FUNCTION cairn.cancel_quote(uuid,text) RENAME TO warden_cancel;
ALTER FUNCTION cairn.actions(uuid,text) RENAME TO warden_actions;

CREATE FUNCTION cairn.actions(p_id uuid,p_category text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
  IF p_category='world' THEN RETURN cairn.action_denied('WARDEN_ONLY','Weltänderungen separat vereinbaren.'); END IF;
  RETURN cairn.warden_actions(p_id,p_category);
END $$;

CREATE FUNCTION cairn.preview(p_id uuid,p_version int,p_option text,p_data jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE actor_name text; q cairn.action_quotes; plan jsonb;
BEGIN
  IF p_option IS NULL OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RETURN cairn.action_denied('INVALID_DATA','Aktion und JSON-Objekt angeben.'); END IF;
  actor_name:=cairn.action_actor(p_option,p_data);
  IF actor_name IS NULL THEN
    RETURN cairn.action_denied('UNKNOWN_ACTION','Nicht zugelassen. Funde nur registriert annehmen.'); END IF;
  IF actor_name='warden' THEN
    RETURN cairn.action_denied('WARDEN_ONLY','Nur der Spielleiter darf diese Tatsache festlegen.'); END IF;
  IF actor_name='player' THEN
    -- API 22 has a single pending slot per campaign. A player cannot
    -- silently replace the author's pending decision via a second preview.
    PERFORM FROM cairn.campaigns WHERE id=p_id FOR UPDATE;
    IF EXISTS(SELECT FROM cairn.action_quotes q1 JOIN cairn.campaigns c ON c.id=q1.campaign_id
        WHERE c.id=p_id AND q1.version=c.version AND q1.generation=c.hero_generation
          AND q1.result IS NULL AND NOT q1.cancelled AND q1.expires_at>clock_timestamp()
          AND cairn.action_actor(q1.plan->>'option',q1.plan->'data')='warden') THEN
      RETURN cairn.action_denied('WARDEN_PENDING','Zuerst die offene Weltänderung klären.'); END IF;
    RETURN cairn.warden_preview(p_id,p_version,p_option,p_data);
  END IF;
  IF p_version IS DISTINCT FROM -1 THEN RETURN cairn.action_denied('INVALID_DATA','Neue Spiele mit Version -1 beginnen.'); END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(p_id::text,24));
  plan:=cairn.new_game_plan(p_id,p_option,p_data);
  IF plan->>'allowed' IS DISTINCT FROM 'true' THEN RETURN plan; END IF;
  SELECT * INTO q FROM cairn.action_quotes WHERE proposed_id=p_id AND NOT cancelled FOR UPDATE;
  IF FOUND THEN
    IF q.expires_at>clock_timestamp() AND q.plan=plan THEN RETURN cairn.quote_receipt(q); END IF;
    UPDATE cairn.action_quotes SET cancelled=true WHERE action_id=q.action_id;
  END IF;
  DELETE FROM cairn.action_quotes WHERE proposed_id IS NOT NULL AND expires_at<statement_timestamp()-interval '1 day';
  INSERT INTO cairn.action_quotes(proposed_id,generation,version,plan) VALUES(p_id,1,-1,plan) RETURNING * INTO q;
  RETURN cairn.quote_receipt(q);
END $$;

CREATE FUNCTION cairn.cancel_quote(p_id uuid,p_action_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE q cairn.action_quotes;
BEGIN
  IF pg_input_is_valid(p_action_id,'uuid') IS TRUE THEN
    SELECT * INTO q FROM cairn.action_quotes WHERE action_id=p_action_id::uuid
      AND (campaign_id=p_id OR proposed_id=p_id) FOR UPDATE;
  END IF;
  IF q.action_id IS NULL OR cairn.action_actor(q.plan->>'option',q.plan->'data')='warden' THEN
    RETURN cairn.action_denied('UNKNOWN_OFFER','Angebot nicht gefunden.'); END IF;
  IF q.proposed_id IS NULL THEN RETURN cairn.warden_cancel(p_id,p_action_id); END IF;
  UPDATE cairn.action_quotes SET cancelled=true WHERE action_id=q.action_id;
  RETURN '{"ok":true,"cancelled":true}';
END $$;

CREATE FUNCTION cairn.execute(p_id uuid,p_version int,p_action_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
  q cairn.action_quotes; a jsonb; k text; d jsonb;
  stale jsonb:=cairn.action_denied('STALE_OFFER','Stand geändert. Bitte neu abfragen.');
BEGIN
  IF p_version=-1 THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(p_id::text,24));
  ELSE
    PERFORM FROM cairn.campaigns WHERE id=p_id FOR UPDATE;
    IF NOT FOUND THEN RETURN cairn.action_denied('UNKNOWN_CAMPAIGN','Abenteuer nicht gefunden.'); END IF;
  END IF;
  IF pg_input_is_valid(p_action_id,'uuid') IS TRUE THEN
    SELECT * INTO q FROM cairn.action_quotes WHERE action_id=p_action_id::uuid
      AND (campaign_id=p_id OR proposed_id=p_id) FOR UPDATE;
  END IF;
  k:=q.plan->>'option'; d:=q.plan->'data';
  IF q.action_id IS NULL OR cairn.action_actor(k,d) IS DISTINCT FROM
      (CASE WHEN q.version=-1 THEN 'creation' ELSE 'player' END) THEN
    RETURN cairn.action_denied('UNKNOWN_OFFER','Angebot nicht gefunden.'); END IF;
  IF q.version IS DISTINCT FROM p_version THEN RETURN stale; END IF;
  IF q.proposed_id IS NULL THEN
    a:=cairn.warden_execute(p_id,p_version,p_action_id);
  ELSE
    IF q.cancelled THEN RETURN cairn.action_denied('CANCELLED_OFFER','Abgelehnt oder ersetzt.'); END IF;
    IF q.expires_at<=clock_timestamp() THEN RETURN cairn.action_denied('EXPIRED_OFFER','Angebot abgelaufen.'); END IF;
    IF cairn.new_game_plan(p_id,k,d) IS DISTINCT FROM q.plan THEN RETURN stale; END IF;
    BEGIN
      a:=cairn.play(p_id,-1,k,d->>'narration',d-'narration');
      IF (a#>>'{turn,version}')::int IS DISTINCT FROM (CASE WHEN k='start' THEN 1 ELSE 2 END) THEN
        RAISE EXCEPTION 'incomplete new campaign'; END IF;
      UPDATE cairn.action_quotes SET proposed_id=NULL,campaign_id=p_id,result=a->'result' WHERE action_id=q.action_id;
    EXCEPTION WHEN raise_exception OR data_exception OR integrity_constraint_violation THEN RETURN stale;
    END;
    a:=a||jsonb_build_object('ok',true,'receipt',cairn.quote_receipt(q));
  END IF;
  IF a->>'ok'='true' THEN
    a:=a||jsonb_build_object('receipt_text',format('Gebucht (Stand %s): %s.',
        a#>>'{result,version}',rtrim(q.plan->>'description','?')));
  END IF;
  RETURN a;
END $$;


ALTER FUNCTION cairn.character_sheet(uuid) RENAME TO character_sheet_v23;
CREATE FUNCTION cairn.character_sheet(p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT cairn.character_sheet_v23(p_id)||jsonb_build_object('origin_guide',
    (SELECT coalesce(jsonb_agg(to_jsonb(g) ORDER BY g.story),'[]') FROM cairn.origin_guide g WHERE g.campaign_id=p_id))
$$;

ALTER FUNCTION cairn.play_help(text) RENAME TO play_help_v23;
CREATE FUNCTION cairn.play_help(topic text) RETURNS text
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT CASE WHEN lower(btrim(topic)) IN ('aktionen','entscheidungen','actions','zugriff') THEN
    'API 24. Für alle Spielaktionen gilt die Vorschau. Ältere Hilfen beschreiben Regeln und Daten, keine direkten Schreibrechte. '
    'character für Erschaffung, Tausch, Schwierigkeit und Nachfolge, story für Szene oder Probe, quests für Auftrag und registrierte Belohnung. '
    'Herkunftsregeln in character_sheet(ID) unter origin_guide. Szenentext in narration. Ein Fund, eine Queststufe, ein Gegner, ein Laden oder eine Unterkunft muss zuerst durch den Spielleiter feststehen. '
    'Niemals take oder eigene Belohnungen. Neue Spiele mit preview(ID,-1,''abenteuer'',DATEN) und danach execute(ID,-1,ACTION_ID). '
    'DATEN enthält name, background, difficulty und narration. Bei offenen Entscheidungen turn.next folgen. '
    ||cairn.play_help_v23('entscheidungen')
    ELSE cairn.play_help_v23(topic) END
$$;

SELECT cairn.update_entry_points(24,'API 24. Spiel nur mit Vorschau und Bestätigung. Siehe Hilfe zugriff. ');
ALTER VIEW cairn.instant_start RENAME TO engine_start;
CREATE FUNCTION cairn.start_menu() RETURNS SETOF cairn.engine_start
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
  SELECT api_version,new_id,cairn.warden_intro()||
    'API 24. Wähle den Spielstand mit dem Spieler. Lies SELECT cairn.play_help(''zugriff''); '
    'Bei Fortsetzung zuerst turn(ID) und turn.mandatory_action prüfen. SELECT cairn.actions(''ID'',''KATEGORIE''); '
    'Nur verfügbare Optionen anbieten. SELECT cairn.preview(''ID'',VERSION,''OPTION'',''DATEN''); '
    'Beschreibung, Daten, Kosten und Risiken zeigen. Nur nach Zustimmung SELECT cairn.execute(''ID'',VERSION,''ACTION_ID''); '
    'Bei Ablehnung cancel_quote, nach Timeout nur die ursprüngliche Anfrage wiederholen. Keine direkten Befehle aus älteren Hilfen. '
    'Fehlende Stufe mit choose_difficulty in character klären. Für ein neues Spiel new_id und Version -1 mit abenteuer nutzen. '
    'Bis finish ohne neue Spuren bei der Ausgangslage bleiben. Keine fremden Weltänderungen. '
    'Prüfe turn.place_key. Hilfen kurzweg, rationen, verband, silbermoos und zuwendung bei Bedarf lesen.',
    open_games,open_count FROM cairn.engine_start
$$;
CREATE VIEW cairn.instant_start AS SELECT * FROM cairn.start_menu();

-- No ambient write or EXECUTE rights. A fresh, non-login owner with no
-- memberships runs just the public facade. It owns no table or schema.
REVOKE ALL ON SCHEMA cairn FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA cairn FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA cairn FROM PUBLIC;
REVOKE ALL ON ALL ROUTINES IN SCHEMA cairn FROM PUBLIC;
GRANT USAGE ON SCHEMA cairn TO cairn_player,cairn_engine;
GRANT SELECT ON ALL TABLES IN SCHEMA cairn TO cairn_engine;
GRANT INSERT,UPDATE,DELETE ON
  cairn.action_probes,cairn.action_quotes,cairn.allies,cairn.campaigns,cairn.character_history,
  cairn.character_origins,cairn.dungeons,cairn.encounters,cairn.events,cairn.expeditions,
  cairn.fighters,cairn.inventory,cairn.learned,cairn.magic_items,cairn.market_stock,cairn.npcs,
  cairn.power_charges,cairn.power_uses,cairn.projects,cairn.quests,cairn.rewards,
  cairn.save_attributes,cairn.shop_stock,cairn.vehicles,cairn.warden_settings,cairn.weather_days,
  cairn.world_position TO cairn_engine;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA cairn TO cairn_engine;
REVOKE EXECUTE ON FUNCTION cairn.update_entry_points(int,text) FROM cairn_engine;

-- Keep temporary objects last even in nested calls. All application
-- references in the mechanical engines are schema-qualified.
DO $$
DECLARE f regprocedure;
BEGIN
  FOR f IN SELECT oid::regprocedure FROM pg_proc WHERE pronamespace='cairn'::regnamespace LOOP
    EXECUTE format('ALTER FUNCTION %s SET search_path=pg_catalog,pg_temp',f);
  END LOOP;
END $$;
ALTER FUNCTION cairn.turn(uuid) SECURITY DEFINER;
ALTER FUNCTION cairn.play_help(text) SECURITY DEFINER;
ALTER FUNCTION cairn.character_sheet(uuid) SECURITY DEFINER;
GRANT CREATE ON SCHEMA cairn TO cairn_engine;
ALTER FUNCTION cairn.turn(uuid) OWNER TO cairn_engine;
ALTER FUNCTION cairn.play_help(text) OWNER TO cairn_engine;
ALTER FUNCTION cairn.character_sheet(uuid) OWNER TO cairn_engine;
ALTER FUNCTION cairn.start_menu() OWNER TO cairn_engine;
ALTER FUNCTION cairn.actions(uuid,text) OWNER TO cairn_engine;
ALTER FUNCTION cairn.preview(uuid,int,text,jsonb) OWNER TO cairn_engine;
ALTER FUNCTION cairn.execute(uuid,int,text) OWNER TO cairn_engine;
ALTER FUNCTION cairn.cancel_quote(uuid,text) OWNER TO cairn_engine;
REVOKE CREATE ON SCHEMA cairn FROM cairn_engine;
GRANT EXECUTE ON FUNCTION cairn.turn(uuid),cairn.play_help(text),cairn.character_sheet(uuid),
  cairn.start_menu(),cairn.actions(uuid,text),cairn.preview(uuid,int,text,jsonb),
  cairn.execute(uuid,int,text),cairn.cancel_quote(uuid,text) TO cairn_player;
GRANT SELECT ON cairn.instant_start,cairn.backgrounds,cairn.creation_market TO cairn_player;
INSERT INTO cairn.schema_migrations(version) VALUES(24);
COMMIT;
