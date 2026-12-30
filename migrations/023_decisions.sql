-- API 23. Extend the quote protocol across the existing mechanical engines.
-- Adapted from Yochai Gal, Cairn 2e, CC BY-SA 4.0. See docs/engine-v23.md.
BEGIN;
DO $$
BEGIN
  IF (SELECT api_version FROM cairn.instant_start) IS DISTINCT FROM 22 OR
     (SELECT api_version FROM cairn.start_context) IS DISTINCT FROM 22 OR
     (SELECT array_agg(version ORDER BY version) FROM cairn.schema_migrations)
       IS DISTINCT FROM ARRAY(SELECT generate_series(1,22)) THEN
    RAISE EXCEPTION 'expected API 22 and migrations 001 through 022';
  END IF;
END $$;

-- Eligibility probes use the real guards inside a subtransaction that
-- always aborts. Never use a caller-settable GUC, seed, or temporary table
-- to switch dice off. Only a private row in that subtransaction can do it.
CREATE TABLE cairn.action_probes (
  backend int PRIMARY KEY,
  rolled boolean NOT NULL DEFAULT false
);
REVOKE ALL ON cairn.action_probes FROM PUBLIC;

CREATE FUNCTION cairn.action_random() RETURNS double precision
LANGUAGE plpgsql VOLATILE SET search_path=pg_catalog AS $$
BEGIN
  IF EXISTS(SELECT FROM cairn.action_probes WHERE backend=pg_backend_pid()) THEN
    UPDATE cairn.action_probes SET rolled=true WHERE backend=pg_backend_pid() AND NOT rolled;
    RETURN 0.5;
  END IF;
  RETURN random();
END $$;

-- Route the four historical random sources through one switch without
-- forking the surrounding rules. Stop if an engine has drifted.
DO $$
DECLARE f record; patched int:=0;
BEGIN
  FOR f IN SELECT oid,proname FROM pg_proc WHERE pronamespace='cairn'::regnamespace
      AND proname<>'action_random' AND prosrc LIKE '%random()%' LOOP
    IF f.proname NOT IN ('die','act','manage','d20_action') THEN
      RAISE EXCEPTION 'unexpected source of randomness %',f.proname; END IF;
    EXECUTE replace(pg_get_functiondef(f.oid),'random()','cairn.action_random()');
    patched:=patched+1;
  END LOOP;
  IF patched<>4 THEN RAISE EXCEPTION 'expected four random sources'; END IF;
END $$;

CREATE FUNCTION cairn.decision_categories(required text) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
  SELECT CASE
    WHEN required IS NULL THEN '["combat","magic","powers","travel","wilderness","dungeon","rest","party","downtime"]'::jsonb
    WHEN required='combat' THEN '["combat","magic","powers"]'
    WHEN required IN ('critical','mortal') THEN '["combat"]'
    WHEN required IN ('resolve','rescue') THEN '["dungeon"]'
    WHEN required IN ('wild_event','team_event','team_watch','delay') THEN '["wilderness"]'
    WHEN required='assistance' THEN '["combat","rest"]'
    WHEN required='consequence' THEN '["downtime"]'
    ELSE '[]' END
$$;

ALTER FUNCTION cairn.turn(uuid) RENAME TO turn_v22;
CREATE FUNCTION cairn.turn(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE t jsonb:=cairn.turn_v22(p_id); req text:=t->>'mandatory_action';
  categories jsonb:=t->'action_categories';
BEGIN
  IF t->>'status' IN ('paralyzed','delirious')
       AND req IS DISTINCT FROM 'release' THEN
    req:=CASE WHEN t->>'dungeon' IS NULL THEN 'assistance' ELSE 'rescue' END;
    categories:='[]';
  END IF;
  RETURN t||jsonb_build_object('mandatory_action',req,
    'action_categories',categories||cairn.decision_categories(req));
END $$;

CREATE FUNCTION cairn.decision_allowed(req text,k text,d jsonb) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
  SELECT CASE
    WHEN req IS NULL THEN true
    WHEN req='combat' THEN k IN ('attack','strike','withdraw','escape','reload','maneuver',
        'cast','panic','calm','shift','influence')
    WHEN req='critical' THEN k IN ('aid','expire')
    WHEN req='mortal' THEN k IN ('heal_scar','expire')
    WHEN req='assistance' THEN k IN ('care','camp','relieve')
    WHEN req='delay' THEN k='watch' AND d->>'action'='delay'
    WHEN req='origin' THEN k IN ('choose','swap','market','finish','close')
    WHEN req='dead' THEN k IN ('replace','close')
    WHEN req='incapacitated' THEN k IN ('recover','replace','close')
    ELSE req=k AND k IN ('release','rescue','resolve','wild_event','team_event','team_watch','consequence')
  END
$$;


-- Declarations include the complete input vocabulary even when no concrete
-- sample is possible (for example a safe escape destination known only in play).
-- All samples take the same rule checks as a custom preview.
CREATE FUNCTION cairn.combat_options(t jsonb)
RETURNS TABLE(category text,kind text,fields jsonb,sample jsonb,label text,risk text)
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE
  cid uuid:=(t->>'id')::uuid;
  u jsonb:=t->'fighter';
  enemy jsonb:=t->'foe';
  in_battle boolean:=t->>'foe' IS NOT NULL;
  legacy boolean:=t->>'legacy_enemy' IS NOT NULL;
  response jsonb:='{"counter_mode":"string","targets":"object","area":"array"}';
  blows jsonb; m cairn.magic_items; p record; a text; i int; g int; vow int;
  k text; curr jsonb; arg text; issued boolean;
BEGIN
  SELECT c.hero_generation, CASE WHEN o.data->>'id'='12' THEN (o.data#>>'{stories,1,face}')::int END
    INTO g,vow FROM cairn.campaigns c LEFT JOIN cairn.character_origins o
    ON o.campaign_id=c.id AND o.generation=c.hero_generation AND o.confirmed WHERE c.id=cid;

  category:='combat';
  kind:='strike'; fields:='{"item":"string"}'; label:='Im bisherigen Kampf zuschlagen';
  risk:='2W6 mit Kraft und Waffenbonus. Bei Teilerfolg oder Fehlschlag droht Gesundheitsverlust.';
  sample:=CASE WHEN legacy THEN '{}'::jsonb END; RETURN NEXT;
  IF legacy THEN
    FOR sample IN SELECT jsonb_build_object('item',x.item_code) FROM cairn.inventory x
      JOIN cairn.item_catalog y ON y.code=x.item_code
      WHERE x.campaign_id=cid AND y.strike_bonus=1 ORDER BY x.item_code
    LOOP RETURN NEXT; END LOOP;
  END IF;
  kind:='withdraw'; fields:='{}'; label:='Aus dem bisherigen Kampf zurückziehen';
  risk:='2W6 mit Geschick. Bei Teilerfolg oder Fehlschlag droht Gesundheitsverlust.';
  sample:=CASE WHEN legacy THEN '{}'::jsonb END; RETURN NEXT;

  kind:='attack'; label:='Angreifen';
  fields:=response||'{"mode":"string","draw":"object","allies":"array","counter_target":"string",
    "falcon_bite":"boolean","weapon_type":"string","immobile":"boolean","bite":"boolean",
    "exposed":"array","target":"string","support":"object","blast":"array"}'::jsonb;
  risk:='Ziel, Helfer, Gefährdete und Gegnerziele vorher festlegen. Waffenwürfe, Verbrauch, Moral und Gegenschläge sind enthalten.';
  IF in_battle THEN
    -- Materialize each active target, without enumerating the exponential
    -- number of combined attack, support and counter declarations.
    FOR k IN SELECT x.key FROM jsonb_each(enemy->'members') x WHERE x.value->>'status'='ready'
             UNION ALL SELECT NULL::text WHERE NOT enemy?'members' ORDER BY 1
    LOOP
      blows:=CASE WHEN k IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('target',k) END;
      sample:=blows; RETURN NEXT;
      IF u->>'form'='werewolf' THEN sample:=blows||'{"bite":true}'; RETURN NEXT; END IF;
    END LOOP;
  ELSE sample:=NULL; RETURN NEXT;
  END IF;
  kind:='maneuver'; fields:=response||'{"attribute":"string"}'; label:='Kampfmanöver ausführen';
  risk:='Manöver und mögliche Probe auf STR, DEX oder WIL vorher klären. Der Gegner reagiert im selben Zug.';
  sample:=CASE WHEN in_battle THEN '{}'::jsonb END; RETURN NEXT;
  kind:='escape'; fields:=response||'{"to":"string","ride":"string"}'; label:='Zu einem sicheren Ziel fliehen';
  risk:='Sicheres Ziel angeben. Misslungene DEX-Probe kann einen Gegenschlag auslösen. Auf dem Lindenweißen entfällt die Probe.';
  sample:=NULL; RETURN NEXT;
  kind:='reload'; fields:=response||'{"draw":"boolean"}'; label:='Donnerbüchse nachladen';
  risk:='Eine Kampfaktion mit möglichem Gegenschlag.';
  sample:=CASE WHEN in_battle THEN '{}'::jsonb END; RETURN NEXT;
  IF in_battle AND u->>'reload'='true' THEN sample:='{"draw":true}'; RETURN NEXT; END IF;
  kind:='panic'; fields:=response||'{"cause":"string","alone":"boolean"}'; label:='Panikgefahr prüfen';
  risk:='Nur bei tatsächlicher Gefahr. Klären, ob der Held allein ist. Misslungene WIL-Probe kostet alle HP und ggf. die erste Runde.';
  FOREACH k IN ARRAY ARRAY['darkness','surrounded','fear'] LOOP
    sample:=jsonb_build_object('cause',k,'alone',NOT EXISTS(
      SELECT FROM jsonb_each(t->'party') x WHERE x.value->>'available'='true'));
    RETURN NEXT;
  END LOOP;
  kind:='calm'; fields:=response||'{"noisy":"boolean"}'; label:='Panik überwinden';
  risk:='WIL-Probe. Kostet im Kampf eine Aktion mit Gegenschlag, sonst im Verlies einen Zug.';
  sample:='{}'; RETURN NEXT;
  kind:='influence'; fields:=response; label:='Geistigem Einfluss widerstehen';
  risk:='Nur als Reaktion auf magische Beeinflussung. WIL-Probe, außer bei wirksamem Schutz.';
  sample:='{}'; RETURN NEXT;

  kind:='breathe'; fields:='{"safe_water":"boolean"}'; label:='Verschnaufen und Wasser trinken';
  risk:='Sicherheit und Wasser bestätigen. Volles Gepäck verhindert die HP-Erholung.';
  sample:='{"safe_water":true}'; RETURN NEXT;
  kind:='care'; fields:='{"supplied_healer":"boolean","medical":"boolean"}'; label:='Eine Woche versorgen lassen';
  risk:='Nur mit Heiler und Verpflegung. Eine Woche vergeht. Bezahlte ärztliche Behandlung kostet 50 Gold.';
  sample:='{"supplied_healer":true}'; RETURN NEXT;
  sample:='{"supplied_healer":true,"medical":true}'; RETURN NEXT;
  kind:='aid'; fields:='{"treated":"boolean"}'; label:='Kritische Verletzung stabilisieren';
  risk:='Nur bei tatsächlich geleisteter Hilfe.'; sample:='{"treated":true}'; RETURN NEXT;
  kind:='heal_scar'; fields:='{"index":"number"}'; label:='Narbe behandeln';
  risk:='Erfüllte Heilbedingung für genau diese Narbe bestätigen. Index ab 1.';
  IF coalesce(jsonb_array_length(u->'scars'),0)=0 THEN sample:=NULL; RETURN NEXT; END IF;
  FOR i IN 1..coalesce(jsonb_array_length(u->'scars'),0) LOOP
    sample:=jsonb_build_object('index',i); RETURN NEXT;
  END LOOP;
  kind:='expire'; fields:='{"untreated_hour":"boolean"}'; label:='Eine Stunde ohne Behandlung verstreichen lassen';
  risk:='Lebensgefahr bis zum Tod des Helden. Nur nach einer vollen unbehandelten Spielstunde und ausdrücklicher Entscheidung.';
  sample:='{"untreated_hour":true}'; RETURN NEXT;

  category:='magic';
  kind:='magic_pickup'; fields:='{"key":"string","found":"boolean"}'; label:='Abgelegte Magie wieder aufnehmen';
  risk:='Nur am Ablageort. Unterwegs den Wiederfund auf demselben Weg bestätigen.';
  FOR sample IN SELECT jsonb_build_object('key',x.key)||
    CASE WHEN left(x.dropped_at,1)='@' THEN '{"found":true}' ELSE '{}' END::jsonb
    FROM cairn.magic_items x WHERE x.campaign_id=cid AND x.generation=g AND x.status='dropped' ORDER BY x.key
  LOOP RETURN NEXT; END LOOP;
  IF NOT FOUND THEN sample:=NULL; RETURN NEXT; END IF;

  kind:='recharge'; fields:='{"key":"string","fulfilled":"boolean"}'; label:='Relikt vollständig aufladen';
  risk:='Erst nach Erfüllung der beim Relikt angegebenen Bedingung.';
  FOR sample IN SELECT jsonb_build_object('key',x.key,'fulfilled',true)
    FROM cairn.magic_items x WHERE x.campaign_id=cid AND x.generation=g AND x.status='held'
      AND x.recharge IS NOT NULL AND x.charges<x.max_charges ORDER BY x.key
  LOOP RETURN NEXT; END LOOP;
  IF NOT FOUND THEN sample:=NULL; RETURN NEXT; END IF;

  kind:='cast'; fields:='{"key":"string","aloud":"boolean","stow":"boolean","enhance":"boolean",
    "danger":"boolean","risk":"string","hurt_die":"number","response":"string","ears_covered":"boolean",
    "foe_deaf":"boolean","blast_area":"object","targets":"object","area":"array","noisy":"boolean"}';
  label:='Magie anwenden';
  risk:='Buch kostet 1 Erschöpfung, Schriftrolle wird verbraucht, Relikt kostet ggf. 1 Ladung. Hände, Einschränkungen, WIL-Risiko, Flächenziele und Gegenschlag klären. Todespfeife kann zur Flucht zwingen.';
  FOR m IN SELECT x.* FROM cairn.magic_items x
    WHERE x.campaign_id=cid AND x.generation=g AND x.status='held' ORDER BY x.key
  LOOP
    sample:=jsonb_build_object('key',m.key);
    IF m.form<>'relic' THEN
      sample:=sample||'{"aloud":true}';
      IF u->'gear' ?| ARRAY['weapon','offhand','shield'] THEN sample:=sample||'{"stow":true}'; END IF;
      -- WIL backlash is a declared choice. Never silently waive the risk.
      IF in_battle OR u->>'deprived'='true' THEN
        sample:=sample||'{"risk":"fatigue"}';
      END IF;
    END IF;
    RETURN NEXT;
  END LOOP;
  IF NOT FOUND THEN sample:=NULL; RETURN NEXT; END IF;

  category:='powers';
  kind:='settle_debt'; fields:='{"fulfilled":"boolean"}'; label:='Steinherzschuld begleichen';
  risk:='Nur bei tatsächlich erfüllter Schuld. Schutz vor dem Tod und zusätzliche Last enden.';
  sample:='{"fulfilled":true}'; RETURN NEXT;
  kind:='break_vow'; fields:='{"confirm":"boolean"}'; label:='Gelübde dauerhaft brechen';
  risk:='Der Vorteil endet endgültig. '||CASE vow WHEN 1 THEN 'W4 WIL verlieren.'
    WHEN 2 THEN 'Buch zerstören und W12 STR verlieren, Tod möglich.'
    WHEN 3 THEN 'W6 WIL verlieren.' WHEN 4 THEN 'Waffenverbot beachten.'
    WHEN 5 THEN 'Ein Platz bleibt dauerhaft belegt.' WHEN 6 THEN 'Der Held stirbt.'
    ELSE 'Folgen des Gelübdes prüfen.' END;
  sample:='{"confirm":true}'; RETURN NEXT;
  kind:='shift'; fields:=response||'{"confirm":"boolean","wolf":"object"}'; label:='Gestalt wechseln';
  risk:='Einmal pro Tag verwandeln. Verletzungen bleiben. Rückkehr kann WIL-Probe oder Kette erfordern. Im Kampf droht ein Gegenschlag.';
  sample:='{"confirm":true}'; RETURN NEXT;
  kind:='pain_band'; fields:='{"ally":"string","confirm":"boolean","recharge":"boolean"}'; label:='Schmerzband einsetzen';
  risk:='Verwundung mit einem Gefährten tauschen oder bei voller Gesundheit für 1 dauerhafte STR aufladen.';
  sample:='{"confirm":true,"recharge":true}'; RETURN NEXT;
  FOR a IN SELECT x.key FROM jsonb_each(t->'party') x WHERE x.value->>'available'='true' ORDER BY x.key LOOP
    sample:=jsonb_build_object('ally',a,'confirm',true); RETURN NEXT;
  END LOOP;
  kind:='herbology'; fields:='{"ingredients":"string","safe":"boolean","spent":"boolean"}'; label:='Heilsalbe herstellen';
  risk:='Sichere Zwischenzeit und zuvor beschaffte und verbrauchte Zutaten nötig. Zutaten als Text angeben.';
  sample:=NULL; RETURN NEXT;

  kind:='power'; fields:='{"key":"string","target":"string","ally":"string","near_water":"boolean"}';
  label:='Kraft einsetzen';
  risk:='Ziel, Kosten und Umstände in powers prüfen. Silbermoos nur am Wasser, einmal pro Held. Eine Verlieshandlung ggf. getrennt buchen.';
  issued:=false;
  FOR p IN SELECT x.* FROM cairn.power_choices(cid) x WHERE x.key<>'animal_feed' ORDER BY x.key LOOP
    curr:=jsonb_build_object('key',p.key);
    IF p.key='kit_silbermoos' THEN curr:=curr||'{"near_water":true}'; END IF;
    FOREACH arg IN ARRAY CASE p.key WHEN 'kit_wundwachs' THEN ARRAY['fire','chemical']
        WHEN 'kit_aqua_vita' THEN ARRAY[NULL,'water'] ELSE ARRAY[NULL]::text[] END LOOP
      sample:=curr||jsonb_strip_nulls(jsonb_build_object('target',arg));
      issued:=true; RETURN NEXT;
      IF p.healing<>0 AND arg IS DISTINCT FROM 'water' THEN
        FOR a IN SELECT x.key FROM jsonb_each(t->'party') x WHERE x.value->>'available'='true' ORDER BY x.key LOOP
          sample:=curr||jsonb_strip_nulls(jsonb_build_object('target',arg,'ally',a)); RETURN NEXT;
        END LOOP;
      END IF;
    END LOOP;
  END LOOP;
  IF NOT issued THEN sample:=NULL; RETURN NEXT; END IF;
END $$;

-- Candidate data comes from the current map, turn, cargo and pending events.
-- A NULL sample describes a form only. Never invent a room, search target,
-- detached party or weather decision just to make discovery executable.
CREATE FUNCTION cairn.travel_options(t jsonb)
RETURNS TABLE(category text,kind text,fields jsonb,sample jsonb,label text,risk text)
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE
  cid uuid:=(t->>'id')::uuid;
  pos text:=t->>'place_key';
  d jsonb:=nullif(t->'dungeon','null'::jsonb);
  w jsonb:=nullif(t->'wild','null'::jsonb);
  face int:=(d#>>'{pending,face}')::int;
  party record; group_state jsonb; member_data jsonb; prefix jsonb; meal_list jsonb;
  feed_choices jsonb; recipients jsonb; camp_data jsonb; meal_cost int; left_over int;
  event_fields jsonb:='{"choice":"string","encounters":"array","reaction":"boolean","item":"string"}';
  watch_fields jsonb:='{"action":"string","weather":"string","night_delay":"number",
    "boost":"number","sleep":"boolean","feed":"array","lookouts":"array"}';
BEGIN
  category:='travel';
  kind:='travel'; fields:='{"to":"string"}'; label:='Kartenort erreichen';
  risk:='Erste Platzierung kostenlos. Auf einer Strecke können Rationen fällig werden und Hunger die Reise unterbrechen.';
  FOR sample IN
    SELECT jsonb_build_object('to',l.key) FROM cairn.locations l
    WHERE l.campaign_id=cid AND (pos IS NULL OR EXISTS(
      SELECT FROM cairn.location_links k WHERE k.campaign_id=cid AND
        ((k.a=pos AND k.b=l.key) OR (k.b=pos AND k.a=l.key))))
    ORDER BY l.key
  LOOP RETURN NEXT; END LOOP;
  IF NOT FOUND THEN sample:=NULL; RETURN NEXT; END IF;
  kind:='short_walk'; fields:='{"minutes":"number"}'; sample:='{"minutes":5}';
  label:='Kurzen Weg gehen'; risk:='1 bis 59 Minuten. Bewegung und Rationen zählen, der Kartenort bleibt gleich.';
  RETURN NEXT;
  kind:='wait'; fields:='{"hours":"number"}'; sample:='{"hours":1}';
  label:='Warten'; risk:='1 bis 12 Stunden. Auch beim Warten können Rationen fällig werden.';
  RETURN NEXT;
  kind:='explore'; label:='Umgebung erkunden';
  risk:='1 bis 6 Stunden. Anstrengung und mögliche Mahlzeiten berücksichtigen.';
  RETURN NEXT;

  category:='dungeon';
  kind:='enter'; fields:='{"room":"string"}'; sample:=NULL;
  label:='Verlies betreten'; risk:='Ersten Raum benennen. Zu Beginn ist es dunkel.'; RETURN NEXT;
  kind:='leave'; fields:='{}'; sample:='{}';
  label:='Verlies verlassen'; risk:='Nur an einem Ausgang. Licht erlischt, der Kartenort bleibt gleich.'; RETURN NEXT;
  kind:='rescue'; fields:='{"assisted":"boolean"}'; sample:='{"assisted":true}';
  label:='Retten lassen'; risk:='Nur bei tatsächlicher Hilfe. Licht erlischt, keine Heilung.'; RETURN NEXT;
  kind:='light'; fields:='{"source":"string","panic":"boolean","alone":"boolean"}';
  label:='Licht ändern'; risk:='Fackel oder Lampe kostet eine Zündung. Umgebungslicht und mögliche Panik vorab klären.';
  FOR sample IN SELECT jsonb_build_object('source',src)
    FROM unnest(ARRAY['dark','ambient','torch','lamp']) src
  LOOP RETURN NEXT; END LOOP;
  kind:='delve';
  fields:='{"action":"string","feet":"number","room":"string","zone":"boolean","noisy":"boolean",
    "reckless":"boolean","target":"string","steps":"number","safe":"boolean","save":"string","trap":"object"}';
  label:='Einen Verlieszug spielen';
  risk:='Bewegung, Suchziel, Sicherheit, Probe und Falle vorher klären. Eine Falle kann Attribute direkt treffen. Danach ggf. ein Ereignis.';
  FOR sample IN SELECT value FROM jsonb_array_elements('[
    {"action":"act"},{"action":"move","feet":40},{"action":"rush","feet":120},{"action":"rest","safe":true}]')
  LOOP RETURN NEXT; END LOOP;
  IF d#>>'{search,complete}'='false' THEN
    sample:=jsonb_build_object('action','search','target',d#>>'{search,target}'); RETURN NEXT;
  END IF;
  kind:='resolve';
  fields:='{"choice":"string","encounters":"array","reaction":"boolean","safe":"boolean","panic":"boolean","alone":"boolean"}';
  label:='Verliesereignis klären';
  risk:='Verlust oder Kosten selbst wählen. Rast bei Erschöpfung braucht sicheres Licht und löst ein weiteres Ereignis aus.';
  IF face=4 THEN
    sample:='{"choice":"dark"}'; RETURN NEXT;
    sample:='{"choice":"other"}'; RETURN NEXT;
  ELSIF face=5 THEN
    sample:='{"choice":"ration"}'; RETURN NEXT;
    sample:='{"choice":"fatigue"}'; RETURN NEXT;
    sample:='{"choice":"rest","safe":true}'; RETURN NEXT;
  ELSE
    sample:='{}'; RETURN NEXT;
    IF face=1 THEN sample:='{"reaction":true}'; RETURN NEXT; END IF;
  END IF;

  category:='wilderness';
  kind:='end_wild'; fields:='{}'; sample:='{}'; label:='Expedition beenden';
  risk:='Nur vereint am Kartenort. Licht und frische Feldmahlzeit gehen verloren.'; RETURN NEXT;
  kind:='wild_light'; fields:='{"source":"string"}'; label:='Licht im Freien ändern';
  risk:='Fackel oder Lampe kostet eine Zündung. Umgebungslicht nur, wenn wirklich vorhanden.';
  FOR sample IN SELECT jsonb_build_object('source',src)
    FROM unnest(ARRAY['dark','ambient','torch','lamp']) src
  LOOP RETURN NEXT; END LOOP;
  kind:='team_split'; fields:='{"team":"string","members":"array","supplies":"number"}'; sample:=NULL;
  label:='Gruppe teilen'; risk:='Teilnehmer und Mahlzeiten festlegen. Jede Teilgruppe muss dieselbe Wache abschließen.'; RETURN NEXT;
  kind:='team_join'; fields:='{"team":"string","leave":"number"}'; label:='Gruppe wieder vereinen';
  risk:='Gleicher Ort und Zeitpunkt nötig. Überzählige Mahlzeiten nur nach Absprache zurücklassen.';
  FOR party IN SELECT key,value FROM jsonb_each(w->'teams') LOOP
    left_over:=greatest(0,(party.value->>'supplies')::int-(w->>'supply_room')::int);
    sample:=jsonb_build_object('team',party.key);
    IF left_over>0 THEN sample:=sample||jsonb_build_object('leave',left_over); END IF;
    RETURN NEXT;
  END LOOP;
  IF NOT FOUND THEN sample:=NULL; RETURN NEXT; END IF;

  -- Each detached group has its own pending events, local weather and
  -- orientation. Team time catches up to the main clock, never adds to it.
  FOR party IN
    SELECT NULL::text AS team_key,w AS state
    UNION ALL SELECT key,value FROM jsonb_each(w->'teams')
  LOOP
    group_state:=party.state;
    face:=(group_state#>>'{pending,0,face}')::int;
    IF party.team_key IS NULL THEN
      prefix:='{}'; member_data:=t->'party';
      kind:='wild_event'; fields:=event_fields; label:='Wildnisereignis klären';
    ELSE
      prefix:=jsonb_build_object('team',party.team_key); member_data:=group_state->'roster';
      kind:='team_event'; fields:=event_fields||'{"team":"string","owner":"string"}'::jsonb;
      label:='Ereignis der Teilgruppe klären';
    END IF;
    risk:='Nur das erste offene Ereignis klären. Verlust oder Kosten wählen. Verzögerung kostet eine zusätzliche Wache mit Ereignis.';
    IF face IN (4,5) THEN
      sample:=prefix||'{"choice":"delay"}'::jsonb; RETURN NEXT;
      sample:=prefix||'{"choice":"fatigue"}'::jsonb; RETURN NEXT;
      IF face=4 THEN
        sample:=prefix||'{"choice":"ration"}'::jsonb; RETURN NEXT;
        FOR sample IN
          SELECT jsonb_build_object('choice','item','item',i.item_code)
            FROM cairn.inventory i WHERE i.campaign_id=cid AND party.team_key IS NULL
          UNION ALL
          SELECT prefix||jsonb_build_object('choice','item','item',gear,'owner',a.key)
            FROM jsonb_each(member_data) a CROSS JOIN LATERAL jsonb_object_keys(a.value->'cargo') gear
            WHERE party.team_key IS NOT NULL
        LOOP RETURN NEXT; END LOOP;
      END IF;
    ELSE
      sample:=prefix; RETURN NEXT;
      IF face=1 THEN sample:=prefix||'{"reaction":true}'::jsonb; RETURN NEXT; END IF;
    END IF;

    IF party.team_key IS NULL THEN
      kind:='watch'; fields:=watch_fields||'{"helpers":"array","cold_water":"boolean","hungry":"boolean","foraged":"boolean"}'::jsonb;
      label:='Wache verbringen';
      risk:='8 Stunden und ein Ereignis, bei Nachtreise zwei. Orientierung, Wetterkosten, Schlaf und Verpflegung klären. Nahrungssuche wird gewürfelt.';
    ELSE
      kind:='team_watch'; fields:=watch_fields||'{"team":"string"}'::jsonb;
      label:='Wache der Teilgruppe abschließen';
      risk:='Keine weitere gemeinsame Zeit. Ein Ereignis, bei Nachtreise zwei. Orientierung, Wetter, Schlaf und Mahlzeiten der Teilgruppe prüfen.';
    END IF;
    IF group_state IS NULL OR (party.team_key IS NOT NULL AND group_state->>'due'<>'true') THEN
      sample:=NULL; RETURN NEXT; CONTINUE;
    END IF;
    IF group_state->>'debt'<>'0' THEN
      sample:=prefix||'{"action":"delay"}'::jsonb; RETURN NEXT; CONTINUE;
    END IF;
    IF group_state->>'lost'='true' THEN
      sample:=prefix||'{"action":"orient"}'::jsonb; RETURN NEXT;
    ELSIF group_state->>'course' IS NOT NULL AND group_state#>>'{weather,blocked}'='false' THEN
      IF group_state->>'weather_choice'='true' THEN
        sample:=prefix||'{"action":"travel","weather":"delay"}'::jsonb; RETURN NEXT;
        sample:=prefix||'{"action":"travel","weather":"fatigue"}'::jsonb; RETURN NEXT;
      ELSE
        sample:=prefix||'{"action":"travel"}'::jsonb; RETURN NEXT;
      END IF;
    END IF;
    sample:=prefix||'{"action":"explore"}'::jsonb; RETURN NEXT;
    sample:=prefix||'{"action":"supply"}'::jsonb; RETURN NEXT;
    SELECT coalesce(jsonb_agg(a.key ORDER BY a.key),'[]'::jsonb) INTO meal_list
      FROM jsonb_each(member_data) a WHERE CASE WHEN party.team_key IS NULL THEN a.value->>'camp_meal'='true'
        ELSE a.value->>'kind' IN ('hireling','mount') END;
    -- Expose both full provisioning and an explicit refusal. The player
    -- can also request a subset, fodder, sentries or interrupted sleep.
    feed_choices:=CASE WHEN meal_list='[]' THEN '[[]]'::jsonb ELSE jsonb_build_array(meal_list,'[]'::jsonb) END;
    FOR recipients IN SELECT value FROM jsonb_array_elements(feed_choices) LOOP
      camp_data:=prefix||'{"action":"camp","sleep":true}'::jsonb;
      IF meal_list<>'[]' OR party.team_key IS NOT NULL THEN
        camp_data:=camp_data||jsonb_build_object('feed',recipients);
      END IF;
      IF party.team_key IS NULL AND t->>'needs_meal'='true' THEN
        IF w->>'camp_meal'='true' THEN sample:=camp_data||'{"foraged":true}'::jsonb; RETURN NEXT; END IF;
        meal_cost:=jsonb_array_length(recipients);
        IF (t->>'supplies')::int=meal_cost THEN camp_data:=camp_data||'{"hungry":true}'::jsonb; END IF;
      END IF;
      sample:=camp_data; RETURN NEXT;
    END LOOP;
  END LOOP;
  IF coalesce(w->'teams','{}')='{}' THEN
    kind:='team_watch'; fields:=watch_fields||'{"team":"string"}'::jsonb; sample:=NULL;
    label:='Wache der Teilgruppe abschließen'; risk:='Zuerst eine Teilgruppe bilden.'; RETURN NEXT;
    kind:='team_event'; fields:=event_fields||'{"team":"string","owner":"string"}'::jsonb;
    label:='Ereignis der Teilgruppe klären'; RETURN NEXT;
  END IF;
END $$;

-- Catalogue entries with no grounded sample describe missing input only.
-- Never turn a list of handbook wages into a list of available NPCs.
CREATE FUNCTION cairn.party_options(t jsonb)
RETURNS TABLE(category text,kind text,fields jsonb,sample jsonb,label text,risk text)
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
BEGIN
  RETURN QUERY
  WITH specs(cat,cmd,shape,title,note) AS (VALUES
    ('party','hire','{"key":"string","role":"string","name":"string","days":"number"}',
      'Mietling anwerben','Nur bei bestätigter Anwesenheit. Lohn für 1–30 Tage im Voraus. Werte und Merkmale werden einmal gewürfelt.'),
    ('party','renew','{"key":"string","days":"number"}',
      'Vertrag verlängern','Lohn im Voraus. Die Laufzeit beginnt frühestens jetzt und schließt an bezahlte Tage an.'),
    ('party','mount','{"key":"string","role":"string","name":"string"}',
      'Reittier kaufen','Nur bei bestätigtem Angebot am sicheren Halt. Pferd 75 Gold, Maultier 30 Gold.'),
    ('party','ally_stats','{"key":"string","str":"number","dex":"number","wil":"number","hp":"number","die":"number"}',
      'Unbekannte Tierwerte festlegen','Nur bisher unbekannte Werte nach Festlegung durch den Spielleiter ergänzen.'),
    ('party','ally_save','{"key":"string","attribute":"string"}',
      'Rettungswurf des Gefährten','Vor dem W20 gegen den aktuellen Wert die Gefahr und die Folgen klären.'),
    ('party','ally_rest','{"key":"string","safe_water":"boolean"}',
      'Gefährten erholen lassen','Voraussetzung ist sicheres Wasser am Rastplatz.'),
    ('party','ally_care','{"key":"string","supplied_healer":"boolean"}',
      'Gefährten behandeln lassen','Eine Woche mit versorgtem Heiler. Laufende Verträge können enden.'),
    ('party','saddle','{"key":"string","mode":"string"}',
      'Tragweise ändern','Neue Kapazität und vorhandene Last beachten.'),
    ('party','feed_ally','{"key":"string","fodder":"boolean"}',
      'Hungrigen Gefährten versorgen','Eine Mahlzeit oder für ein Reittier eine Anwendung Tierfutter.'),
    ('party','stow','{"key":"string","item":"string","quantity":"number"}',
      'Gepäck übergeben','Bei zehn belegten Plätzen fallen die HP des Mietlings auf null.'),
    ('party','retrieve','{"key":"string","item":"string","quantity":"number"}',
      'Gepäck zurücknehmen','Zugriff klären. Bei zehn belegten Plätzen fallen die eigenen HP auf null.'),
    ('party','dismiss','{"key":"string","confirm":"boolean"}',
      'Gefährten entlassen','Nur nach ausdrücklicher Entscheidung. Keine Lohnerstattung.'),
    ('party','pull_cart','{"key":"string","pull":"boolean"}',
      'Handkarren mitnehmen oder abstellen','Das Ziehen belegt zwei Plätze. Ein abgestellter Karren bleibt vor Ort.'),
    ('party','load_vehicle','{"key":"string","item":"string","quantity":"number"}',
      'Fahrzeug beladen','Am Fahrzeug nur übertragbares Gepäck verladen.'),
    ('party','unload_vehicle','{"key":"string","item":"string","quantity":"number"}',
      'Fahrzeug entladen','Bei zehn belegten Plätzen fallen die eigenen HP auf null.'),
    ('party','service','{"product":"string","confirm":"boolean"}',
      'Beförderung bezahlen','Nur bei bestätigter Verbindung. Kutsche 5 Gold, Schiff 10 Gold. Die Zahlung bewegt die Gruppe nicht.'),
    ('rest','rest','{}',
      'Sechs Stunden rasten','Eine Mahlzeit und gegebenenfalls Tagesbedarf. Erholt die Gesundheit des ursprünglichen Regelsystems.'),
    ('rest','camp','{"safe_rest":"boolean","assisted":"boolean","feed":"array"}',
      'Acht Stunden sicher lagern','Verpflegung einzeln absprechen. Ausgelassene Gefährten hungern. Verträge können enden und Narben heilen.'),
    ('rest','skip_camp','{}',
      'Ausgefallenes Lager vermerken','Schlafmangel und Erschöpfung können zur Gepäckabgabe zwingen. Anwesende Mietlinge sind mitbetroffen.'),
    ('rest','relieve','{"need":"string"}',
      'Mangel beheben','Erst die tatsächliche Versorgung mit Wasser oder sonstige Abhilfe klären.'),
    ('downtime','downtime','{"type":"string","goal":"string","safe":"boolean","inspiration":"string","source":"string","master":"string","skill":"string","effect":"string","target":"string","npc":"string"}',
      'Vorhaben beginnen','Ziel, Voraussetzungen und sicheren Zeitraum klären.'),
    ('downtime','seek','{"safe":"boolean","found":"boolean","source":"string"}',
      'Quellensuche festhalten','Die Suche kostet eine Aktion in der Zwischenzeit. Nur tatsächlich gefundene Quellen angeben.'),
    ('downtime','plan','{"steps":"array","safe":"boolean","revise":"boolean","replace_current":"boolean"}',
      'Meilensteine festlegen','Aufgaben, Preise und gegebenenfalls Ersatz eines verhandelten Schritts vorher absprechen.'),
    ('downtime','work','{"safe":"boolean","pay":"object","evidence":"string","attitude":"number"}',
      'Meilenstein abschließen','Eine Aktion und der vereinbarte Preis. Hingegebene Gegenstände gehen endgültig verloren.'),
    ('downtime','discount','{"safe":"boolean","pay":"object","reason":"string"}',
      'Nachlass vereinbaren','Einmalige Preisentscheidung. Der eigentliche Arbeitsschritt bleibt offen.'),
    ('downtime','bargain','{"safe":"boolean","pay":"object","risk":"string"}',
      'Um den Preis verhandeln','Ein WIL-Wurf. Bei Fehlschlag bleibt der Preis und die angekündigte Folge tritt ein.'),
    ('downtime','consequence','{"safe":"boolean"}',
      'Angekündigte Folge festhalten','Erst nach Eintritt der vereinbarten Folge weiterarbeiten.'),
    ('downtime','cancel_project','{"safe":"boolean","confirm":"boolean"}',
      'Vorhaben abbrechen','Bisherige Kosten und Folgen bleiben bestehen.')
  ), members AS (
    SELECT m.key,m.value FROM jsonb_each(t->'party') m
  ), carriers AS (
    SELECT m.key,m.value->'cargo' AS cargo,false AS vehicle FROM members m WHERE (m.value->>'capacity')::int>0
    UNION ALL SELECT v.key,v.value->'cargo',true FROM jsonb_each(t->'vehicles') v
  ), meals AS (
    SELECT coalesce(jsonb_agg(m.key ORDER BY m.key),'[]') AS rations,
           coalesce(jsonb_agg(CASE WHEN m.value->>'kind'='mount' THEN 'fodder:'||m.key ELSE m.key END
             ORDER BY m.key),'[]') AS fodder
      FROM members m WHERE m.value->>'camp_meal'='true'
  ), choices(cmd,payload) AS (
    SELECT x.cmd,jsonb_build_object('key',m.key)||x.extra
      FROM members m CROSS JOIN LATERAL (VALUES
        ('renew','{"days":1}'::jsonb,m.value->>'kind'='hireling'),
        ('ally_rest','{"safe_water":true}',m.value#>'{unit,hp}'<>m.value#>'{unit,max_hp}'),
        ('ally_care','{"supplied_healer":true}',m.value#>'{unit,str}'<>m.value#>'{unit,max_str}'),
        ('feed_ally','{}',m.value#>>'{unit,hungry}'='true'),
        ('feed_ally','{"fodder":true}',m.value#>>'{unit,hungry}'='true' AND m.value->>'kind'='mount'),
        ('dismiss','{"confirm":true}',true)
      ) x(cmd,extra,relevant) WHERE x.relevant
    UNION ALL SELECT 'ally_save',jsonb_build_object('key',m.key,'attribute',attr)
      FROM members m CROSS JOIN unnest(ARRAY['str','dex','wil']) attr
      WHERE m.value->'unit'->>attr IS NOT NULL AND m.value->>'available'='true'
    UNION ALL SELECT 'saddle',jsonb_build_object('key',m.key,'mode',mode)
      FROM members m CROSS JOIN unnest(ARRAY['single','double','wagon']) mode
      WHERE m.value->>'role' IN ('horse','donkey')
    UNION ALL SELECT 'pull_cart',jsonb_build_object('key',v.key,'pull',NOT (v.value->>'pulling')::boolean)
      FROM jsonb_each(t->'vehicles') v WHERE v.value->>'kind'='cart'
    UNION ALL SELECT CASE WHEN a.vehicle THEN 'load_vehicle' ELSE 'stow' END,
      jsonb_build_object('key',a.key,'item',i->'code','quantity',1)
      FROM carriers a CROSS JOIN jsonb_array_elements(t->'inventory') i
    UNION ALL SELECT CASE WHEN a.vehicle THEN 'unload_vehicle' ELSE 'retrieve' END,
      jsonb_build_object('key',a.key,'item',item,'quantity',1)
      FROM carriers a CROSS JOIN LATERAL jsonb_object_keys(a.cargo) item
    UNION ALL SELECT 'rest','{}'
    UNION ALL SELECT 'skip_camp','{}'
    UNION ALL SELECT 'relieve',jsonb_build_object('need',n) FROM unnest(ARRAY['water','other']) n
      WHERE t#>'{pack,needs}' ? n
    UNION ALL SELECT 'relieve','{"need":"food"}' WHERE t->>'mandatory_action'='assistance' AND t#>'{pack,needs}' ? 'food'
    UNION ALL SELECT 'camp',jsonb_build_object('safe_rest',true)
      || CASE WHEN t#>>'{fighter,dex}'='0' OR t#>>'{fighter,wil}'='0' THEN '{"assisted":true}'::jsonb ELSE '{}' END
      || CASE WHEN m.rations='[]' THEN '{}'::jsonb ELSE jsonb_build_object('feed',f.people) END
      FROM meals m CROSS JOIN LATERAL (SELECT m.rations UNION SELECT m.fodder UNION SELECT '[]'::jsonb) f(people)
    UNION ALL SELECT 'work',jsonb_build_object('safe',true,'pay',t#>'{downtime,current,cost}')
      WHERE t#>>'{downtime,stage}'='work' AND NOT t#>'{downtime,current,cost}' ?| ARRAY['resource','reputation','loss']
    UNION ALL SELECT 'consequence','{"safe":true}' WHERE t#>>'{downtime,stage}'='fallout'
    UNION ALL SELECT 'cancel_project','{"confirm":true}' WHERE t#>>'{downtime,stage}' IN ('plan','work','source')
  )
  SELECT s.cat,s.cmd,s.shape::jsonb,x.payload,s.title,s.note
    FROM specs s LEFT JOIN choices x ON x.cmd=s.cmd ORDER BY s.cat,s.cmd,x.payload;
END $$;

-- Standalone camps cannot supply paid boarding. That goes through the
-- registered local inn and its API 22 price checks. The camping engine
-- remains authoritative for eligibility, feed quantities and fatigue.
CREATE FUNCTION cairn.party_guard(t jsonb,k text,d jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE roster text[];
BEGIN
  IF k='camp' THEN
    IF d ?| ARRAY['npc','room'] OR (jsonb_typeof(d->'feed')='array'
       AND EXISTS(SELECT FROM jsonb_array_elements_text(d->'feed') r WHERE r ~ '^(stable|board):')) THEN
      RETURN cairn.action_denied('NO_LOCAL_OFFER','Für Kost und Logis eine registrierte Unterkunft über food auswählen.');
    END IF;
    IF NOT d ? 'feed' THEN
      SELECT array_agg(m.key ORDER BY m.key) INTO roster FROM jsonb_each(t->'party') m
        WHERE m.value->>'camp_meal'='true';
      IF roster IS NOT NULL THEN
        RETURN cairn.action_denied('CHOOSE_FEED','Verpflegung festlegen. Nur nach Rückfrage Gefährten auslassen.')
          ||jsonb_build_object('party',roster);
      END IF;
    END IF;
  END IF;
  RETURN NULL;
END $$;


-- Free-form fictional choices remain input forms, never available offers.
CREATE FUNCTION cairn.more_options(t jsonb)
RETURNS TABLE(category text,kind text,fields jsonb,sample jsonb,label text,risk text)
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT 'wilderness',op,
    CASE WHEN op='wilderness' THEN '{"season":"string"}'::jsonb
      ELSE '{"to":"string","path":"string","distance":"string","terrain":"string","extra":"number",
        "risk_delta":"number","speed":"number","aid":"string"}'::jsonb ||
        CASE WHEN op='team_route' THEN '{"team":"string"}'::jsonb
         ELSE '{"ride":"string","beast_land":"boolean","metal_foot":"boolean"}'::jsonb END END,
    NULL::jsonb,CASE WHEN op='wilderness' THEN 'Expedition beginnen' ELSE 'Reiseweg festlegen' END,
    'Jahreszeit, Gelände, Entfernung und Weg im Spiel klären. Wachen und Wetter vor dem Aufbruch prüfen.'
  FROM unnest(ARRAY['wilderness','route','team_route']) op
$$;

CREATE FUNCTION cairn.decision_options(t jsonb)
RETURNS TABLE(category text,kind text,fields jsonb,sample jsonb,label text,risk text)
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT * FROM cairn.travel_options(t)
  UNION ALL SELECT * FROM cairn.party_options(t)
  UNION ALL SELECT * FROM cairn.combat_options(t)
  UNION ALL SELECT * FROM cairn.more_options(t)
$$;

-- The same dispatch and the same exact text are used for probing and booking.
CREATE FUNCTION cairn.apply_decision(cid uuid,v int,k text,story text,d jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
  RETURN cairn.play(cid,v,k,story,d);
END $$;

-- Distinguish certain payments and elapsed time from roll-dependent effects.
-- No die result, outcome or generated character is returned by a probe.
CREATE FUNCTION cairn.decision_cost(t jsonb,k text,d jsonb,after_turn jsonb,
    minutes bigint,rolled boolean,detail jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog AS $$
DECLARE
  costs jsonb:=jsonb_build_object('minutes',minutes,'rolls_on_execution',rolled);
  a jsonb; b jsonb; field text; key_name text:=d->>'key';
BEGIN
  FOREACH field IN ARRAY ARRAY['coins','supplies','place_key','inventory','health'] LOOP
    IF rolled AND (field NOT IN ('coins','supplies') OR k IN ('check','origin','finish','roll')
        OR (field='supplies' AND k IN ('watch','team_watch') AND d->>'action'='supply')) THEN CONTINUE; END IF;
    IF field IN ('coins','supplies') OR t->field IS DISTINCT FROM after_turn->field THEN
      costs:=costs||jsonb_build_object(field,jsonb_build_object('before',t->field,'after',after_turn->field));
    END IF;
  END LOOP;
  IF NOT rolled THEN
    FOREACH field IN ARRAY ARRAY['used','fatigue','needs','pending'] LOOP
      a:=t#>ARRAY['pack',field]; b:=after_turn#>ARRAY['pack',field];
      IF a IS DISTINCT FROM b THEN
        costs:=costs||jsonb_build_object(CASE WHEN field='used' THEN 'slots' ELSE field END,
          jsonb_build_object('before',a,'after',b));
      END IF;
    END LOOP;
  END IF;
  IF k IN ('cast','recharge','magic_pickup') THEN
    SELECT x INTO a FROM jsonb_array_elements(t->'magic') x WHERE x->>'key'=key_name;
    SELECT x INTO b FROM jsonb_array_elements(after_turn->'magic') x WHERE x->>'key'=key_name;
    IF d->>'risk'='destroy' THEN
      costs:=costs||jsonb_build_object('magic',jsonb_build_object('before',a,'risk','destroy'));
    ELSE
      costs:=costs||jsonb_build_object('magic',jsonb_build_object('before',a,'after',b));
    END IF;
  ELSIF k='power' THEN
    costs:=costs||jsonb_build_object('uses',jsonb_build_object('before',t#>ARRAY['powers','options',key_name,'uses'],
        'after',after_turn#>ARRAY['powers','options',key_name,'uses']));
  ELSIF k IN ('route','team_route') THEN
    costs:=costs||jsonb_build_object('course',CASE WHEN k='route' THEN after_turn#>'{wild,course}'
        ELSE after_turn#>ARRAY['wild','teams',d->>'team','course'] END);
  END IF;
  IF t#>>'{dungeon,turns}' IS NOT NULL AND after_turn#>>'{dungeon,turns}' IS NOT NULL THEN
    costs:=costs||jsonb_build_object('dungeon_turns',
      (after_turn#>>'{dungeon,turns}')::int-(t#>>'{dungeon,turns}')::int);
  END IF;
  IF k IN ('hire','renew','mount') THEN
    costs:=costs||jsonb_build_object('contract',jsonb_build_object(
      'rate',after_turn#>ARRAY['party',key_name,'rate'],'paid_until',after_turn#>ARRAY['party',key_name,'paid_until']));
  ELSIF k IN ('watch','team_watch') THEN
    SELECT jsonb_object_agg(x.key,x.value) INTO a FROM jsonb_each(detail) x
      WHERE x.key IN ('weather_fatigue','weather_delay','terrain_delay','night_delay','missed_camp',
        'fatigue_cost','risk','supplies_used','shared_time_advanced');
    costs:=costs||coalesce(a,'{}')||jsonb_build_object('event_count',jsonb_array_length(detail->'events'));
    IF k='team_watch' AND d->>'action'<>'supply' THEN
      costs:=costs||jsonb_build_object('team_supplies',jsonb_build_object(
        'before',t#>ARRAY['wild','teams',d->>'team','supplies'],
        'after',after_turn#>ARRAY['wild','teams',d->>'team','supplies']));
    END IF;
  ELSIF k IN ('light','wild_light') THEN
    field:=CASE WHEN k='light' THEN 'dungeon' ELSE 'wild' END;
    costs:=costs||jsonb_build_object('light',jsonb_build_object(
      'before',t#>ARRAY[field,'light'],'after',after_turn#>ARRAY[field,'light']));
  END IF;
  IF k='camp' OR (k='watch' AND d->>'action'='camp') THEN
    SELECT coalesce(jsonb_agg(x.key ORDER BY x.key),'[]') INTO a FROM jsonb_each(t->'party') x
      WHERE x.value->>'camp_meal'='true' AND NOT coalesce(d->'feed','[]') ?| ARRAY[x.key,'fodder:'||x.key];
    costs:=costs||jsonb_build_object('unfed',a);
  END IF;
  RETURN costs;
END $$;

CREATE FUNCTION cairn.probe_decision(t jsonb,k text,d jsonb,story text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  cid uuid:=(t->>'id')::uuid; v int:=(t->>'version')::int;
  answer jsonb; rolled boolean; start_minute bigint; minutes bigint; costs jsonb;
BEGIN
  SELECT 60*elapsed_hours::bigint+minute INTO STRICT start_minute FROM cairn.campaigns WHERE id=cid;
  BEGIN
    INSERT INTO cairn.action_probes(backend) VALUES(pg_backend_pid());
    answer:=cairn.apply_decision(cid,v,k,story,d);
    SELECT p.rolled INTO STRICT rolled FROM cairn.action_probes p WHERE p.backend=pg_backend_pid();
    SELECT 60*elapsed_hours::bigint+minute-start_minute INTO STRICT minutes FROM cairn.campaigns WHERE id=cid;
    costs:=cairn.decision_cost(t,k,d,answer->'turn',minutes,rolled,answer#>'{result,detail}');
    RAISE SQLSTATE 'PC023' USING MESSAGE='discard probe';
  EXCEPTION
    WHEN SQLSTATE 'PC023' THEN NULL;
    WHEN raise_exception OR data_exception OR integrity_constraint_violation THEN
      RETURN cairn.action_denied('ACTION_BLOCKED','Voraussetzungen und Angaben prüfen. Nichts gebucht.')
        ||jsonb_build_object('detail',CASE WHEN SQLSTATE='P0001' THEN SQLERRM ELSE 'Ungültige Eingabe oder Zustand.' END);
  END;
  RETURN jsonb_build_object('allowed',true,'changes',costs);
END $$;

-- The typed data remains authoritative. Highlight common costs in
-- German without relying on the narrator to do arithmetic.
CREATE FUNCTION cairn.decision_prompt(label text,d jsonb,costs jsonb) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
  SELECT concat_ws(' ',label,
    CASE WHEN d?'difficulty' THEN '„'||(d->>'difficulty')||'“' END,
    CASE WHEN d?'name' THEN '„'||(d->>'name')||'“' END,
    CASE WHEN d?'target' THEN 'Ziel '||(d->>'target') END,
    CASE WHEN d?'to' THEN 'nach '||(d->>'to') END,
    CASE WHEN d?'key' THEN '('||(d->>'key')||')' END,
    CASE WHEN d?'days' THEN 'für '||(d->>'days')||CASE WHEN d->>'days'='1' THEN ' Tag' ELSE ' Tage' END END,
    CASE WHEN costs#>'{coins,before}'<>costs#>'{coins,after}'
      THEN format('· Gold %s → %s',costs#>>'{coins,before}',costs#>>'{coins,after}') END,
    CASE WHEN costs#>'{supplies,before}'<>costs#>'{supplies,after}'
      THEN format('· Mahlzeiten %s → %s',costs#>>'{supplies,before}',costs#>>'{supplies,after}') END,
    CASE WHEN costs#>>'{magic,after,charges}' IS NOT NULL AND costs#>>'{magic,before,charges}' IS NOT NULL
      THEN format('· Ladungen %s → %s',costs#>>'{magic,before,charges}',costs#>>'{magic,after,charges}') END,
    CASE WHEN (costs->>'minutes')::bigint>0 THEN '· '||(costs->>'minutes')||' Minuten' END,
    CASE WHEN (costs->>'dungeon_turns')::int>0 THEN '· '||(costs->>'dungeon_turns')||' Verlieszug' END
  )||'?'
$$;

ALTER FUNCTION cairn.action_plan(jsonb,text,jsonb) RENAME TO action_plan_v22;
CREATE FUNCTION cairn.action_plan(t jsonb,p_kind text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  cid uuid:=(t->>'id')::uuid; req text:=t->>'mandatory_action'; opt record;
  d jsonb; story text; plan jsonb; warnings jsonb; guard jsonb;
BEGIN
  IF jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR p_kind IS NULL THEN
    RETURN cairn.action_denied('INVALID_DATA','Aktion und JSON-Objekt angeben.'); END IF;
  d:=p_data-'narration';
  IF cairn.decision_allowed(req,p_kind,d) IS NOT TRUE THEN
    RETURN cairn.action_denied('MANDATORY_ACTION',t->>'next')||jsonb_build_object('mandatory_action',req); END IF;
  IF req='assistance' AND p_kind='camp' AND p_data ?| ARRAY['npc','room'] THEN
    RETURN cairn.action_denied('MANDATORY_ACTION','Ein versorgtes Lager mit Helfern vereinbaren.'); END IF;
  IF p_kind IN ('buy','sell','drop','magic_drop','equip','backpack','release','use')
     OR (p_kind='camp' AND p_data ?| ARRAY['npc','room'])
     OR (p_kind='relieve' AND p_data->>'need'='food')
     OR (p_kind='power' AND NOT p_data ?| ARRAY['ally','near_water','narration']
         AND p_data->>'key'<>'kit_silbermoos' AND EXISTS(
          SELECT FROM cairn.power_choices(cid) x WHERE x.key=p_data->>'key' AND x.remaining IS NOT NULL)) THEN
    -- Assistance permits only the recovery choices above, never trade.
    RETURN cairn.action_plan_v22(CASE WHEN req='assistance' THEN t-'mandatory_action' ELSE t END,p_kind,p_data);
  END IF;
  SELECT * INTO opt FROM cairn.decision_options(t) o WHERE o.kind=p_kind
    ORDER BY (o.sample=d) DESC NULLS LAST,o.sample LIMIT 1;
  IF NOT FOUND THEN RETURN cairn.action_denied('UNKNOWN_ACTION','Keine solche Aktion. actions prüfen.'); END IF;
  IF length(p_data::text)>32000 OR EXISTS(
      SELECT FROM jsonb_each(d) j WHERE NOT opt.fields ? j.key
        OR NOT (jsonb_typeof(j.value)=ANY(string_to_array(opt.fields->>j.key,'|')))
        OR (jsonb_typeof(j.value)='number' AND j.value::text !~ '^-?[0-9]+$'))
     OR (p_data?'narration' AND (jsonb_typeof(p_data->'narration')<>'string'
          OR NOT cairn.has_content(p_data->>'narration') OR length(p_data->>'narration')>4000)) THEN
    RETURN cairn.action_denied('INVALID_DATA','Unerwartetes Feld, falscher Typ oder ungültiger Text.'); END IF;
  IF opt.category IN ('party','rest','downtime') THEN
    guard:=cairn.party_guard(t,p_kind,d);
    IF guard IS NOT NULL THEN RETURN guard; END IF;
  END IF;
  IF p_kind='cast' AND d->>'risk'='story' AND NOT p_data?'narration' THEN
    RETURN cairn.action_denied('INVALID_DATA','Vereinbarte Folge unter narration angeben.'); END IF;
  IF p_kind='power' AND d->>'key'='animal_feed' THEN
    RETURN cairn.action_denied('ITEM_UNAVAILABLE','Tierfutter nur für ein Tier verwenden.'); END IF;
  story:=coalesce(p_data->>'narration','Bestätigt: '||opt.label||'.');
  plan:=cairn.probe_decision(t,p_kind,d,story);
  IF plan->>'allowed'<>'true' THEN RETURN plan; END IF;
  warnings:=jsonb_build_array(opt.risk);
  IF plan#>>'{changes,rolls_on_execution}'='true' THEN
    warnings:=warnings||'["Würfe und ihre Folgen stehen erst nach der Ausführung fest."]';
  END IF;
  IF plan#>'{changes,unfed}'<>'[]'::jsonb THEN
    warnings:=warnings||jsonb_build_array('Ohne Verpflegung: '||(plan#>'{changes,unfed}')::text);
  END IF;
  IF plan#>>'{changes,slots,after}'='10' THEN
    warnings:=warnings||'["Alle zehn Plätze belegt. HP fallen auf null."]';
  END IF;
  RETURN plan||jsonb_build_object('option',p_kind,'data',p_data,'category',opt.category,
      'version',t->'version','place_key',t->'place_key','confirmation_required',true,
      'description',cairn.decision_prompt(opt.label,d,plan->'changes'),
      'story',story,'warnings',warnings,'state_key',md5((t-ARRAY['next','recent','action_categories'])::text));
END $$;


ALTER FUNCTION cairn.actions(uuid,text) RENAME TO actions_v22;
CREATE FUNCTION cairn.actions(p_id uuid,p_category text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  t jsonb; o record; plan jsonb; yes jsonb:='[]'; no jsonb:='[]'; forms jsonb:='[]'; info jsonb;
BEGIN
  IF NOT EXISTS(SELECT FROM cairn.campaigns WHERE id=p_id FOR UPDATE) THEN
    RETURN cairn.action_denied('UNKNOWN_CAMPAIGN','Abenteuer nicht gefunden.'); END IF;
  IF p_category IN ('trade','food','inventory') THEN RETURN cairn.actions_v22(p_id,p_category); END IF;
  t:=cairn.turn(p_id);
  info:=jsonb_build_object('ok',true,'category',p_category,'version',t->'version',
      'mandatory_action',t->'mandatory_action','next',t->'next','place_key',t->'place_key');
  IF (t->'action_categories' ? p_category) IS NOT TRUE AND t->>'mandatory_action' IS NOT NULL THEN
    RETURN info||jsonb_build_object('available',yes,'unavailable',jsonb_build_array(
      cairn.action_denied('MANDATORY_ACTION',t->>'next')),'forms',forms); END IF;
  FOR o IN SELECT DISTINCT * FROM cairn.decision_options(t) WHERE category=p_category ORDER BY kind,sample LOOP
    IF o.sample IS NULL THEN
      IF o.category<>'quests' AND cairn.decision_allowed(t->>'mandatory_action',o.kind,'{}') THEN
        forms:=forms||jsonb_build_array(jsonb_build_object('option',o.kind,'fields',o.fields,
          'description',o.label,'risk',o.risk));
      END IF;
      CONTINUE;
    END IF;
    plan:=cairn.action_plan(t,o.kind,o.sample);
    IF plan->>'allowed'='true' THEN
      yes:=yes||jsonb_build_array(plan-ARRAY['confirmation_required','version','place_key','allowed','state_key','story']);
    ELSE
      no:=no||jsonb_build_array((plan-ARRAY['ok','allowed'])||jsonb_build_object('option',o.kind,'data',o.sample));
    END IF;
  END LOOP;
  IF NOT FOUND AND (t->'action_categories' ? p_category) IS NOT TRUE THEN RETURN cairn.action_denied('UNKNOWN_CATEGORY','Kategorie aus turn.action_categories wählen.'); END IF;
  RETURN info||jsonb_build_object('available',yes,'unavailable',no,'forms',forms);
END $$;

ALTER FUNCTION cairn.execute(uuid,int,text) RENAME TO execute_v22;
CREATE FUNCTION cairn.execute(p_id uuid,p_version int,p_action_id text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
  c cairn.campaigns; q cairn.action_quotes; t jsonb; plan jsonb; answer jsonb; k text; d jsonb;
  actual jsonb; minutes bigint;
  stale jsonb:=cairn.action_denied('STALE_OFFER','Spielstand oder Konditionen geändert. Erneut bestätigen lassen.');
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
  IF NOT q.plan?'category' THEN RETURN cairn.execute_v22(p_id,p_version,p_action_id); END IF;
  IF q.cancelled THEN RETURN cairn.action_denied('CANCELLED_OFFER','Angebot abgelehnt oder ersetzt.'); END IF;
  IF q.expires_at<=clock_timestamp() THEN RETURN cairn.action_denied('EXPIRED_OFFER','Angebot abgelaufen.'); END IF;
  IF c.version<>q.version OR c.hero_generation<>q.generation THEN RETURN stale; END IF;
  k:=q.plan->>'option'; d:=q.plan->'data'; t:=cairn.turn(p_id);
  plan:=cairn.action_plan(t,k,d);
  IF plan IS DISTINCT FROM q.plan THEN
    UPDATE cairn.action_quotes SET cancelled=true WHERE action_id=q.action_id;
    RETURN stale;
  END IF;
  d:=d-'narration';
  BEGIN
    answer:=cairn.apply_decision(p_id,p_version,k,plan->>'story',d);
    SELECT 60*(elapsed_hours::bigint-c.elapsed_hours)+minute-c.minute INTO STRICT minutes
      FROM cairn.campaigns WHERE id=p_id;
    actual:=cairn.decision_cost(t,k,d,answer->'turn',minutes,(plan#>>'{changes,rolls_on_execution}')::boolean,answer#>'{result,detail}');
    IF (answer#>>'{turn,version}')::int IS DISTINCT FROM p_version+1 OR actual IS DISTINCT FROM plan->'changes'
       OR NOT EXISTS(SELECT FROM cairn.events WHERE campaign_id=p_id AND version=p_version+1) THEN
      RAISE SQLSTATE 'PC023' USING MESSAGE='settlement differs from preview';
    END IF;
  EXCEPTION
    WHEN SQLSTATE 'PC023' THEN RETURN cairn.action_denied('PLAN_MISMATCH','Kosten oder Ablauf weichen ab. Nichts gebucht.');
    WHEN raise_exception OR data_exception OR integrity_constraint_violation THEN
      RETURN cairn.action_denied('ACTION_BLOCKED','Spielregeln oder Zustand verhindern die Ausführung. Nichts gebucht.');
  END;
  UPDATE cairn.action_quotes SET result=answer->'result' WHERE action_id=q.action_id;
  RETURN answer||jsonb_build_object('ok',true,'receipt',cairn.quote_receipt(q));
END $$;

ALTER FUNCTION cairn.play_help(text) RENAME TO play_help_v22;
CREATE FUNCTION cairn.play_help(topic text) RETURNS text
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT CASE WHEN lower(btrim(topic)) IN ('aktionen','entscheidungen') THEN
    'Zuerst turn.mandatory_action klären. Kategorie aus turn.action_categories mit cairn.actions abfragen. '
    'Nur available enthält geprüfte Beispiele. forms nennt Eingabefelder für offene Fragen, keine Zusagen. '
    'Ziel, Gefahren, Umstände und alle Kosten mit dem Spieler klären. Für eigene Angaben erneut preview aufrufen. '
    'description, data, changes und warnings zeigen. Würfe erfolgen erst bei execute nach ausdrücklicher Zustimmung. '
    'Bei Ablehnung cancel_quote. Nach Timeout nur dieselbe ID mit ursprünglicher Version wiederholen. '
    'Hilfe zum jeweiligen Regelthema lesen. '||cairn.play_help_v22('aktionen')
    ELSE cairn.play_help_v22(topic) END
$$;

-- Keep the existing versioned instructions and all campaign listing fields.
CREATE FUNCTION cairn.update_entry_points(v int,guide text) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE intro text:=cairn.warden_intro(); boot text; rules_text text;
BEGIN
  SELECT instructions INTO STRICT boot FROM cairn.instant_start;
  SELECT rules INTO STRICT rules_text FROM cairn.start_context;
  IF NOT starts_with(boot,intro) OR NOT starts_with(rules_text,intro) THEN RAISE EXCEPTION 'unexpected startup text'; END IF;
  boot:=intro||guide||substr(boot,length(intro)+1);
  rules_text:=intro||guide||substr(rules_text,length(intro)+1);
  EXECUTE format($view$
    CREATE OR REPLACE VIEW cairn.instant_start AS
    SELECT %s AS api_version, gen_random_uuid() AS new_id, %L::text AS instructions,
      (SELECT coalesce(jsonb_agg(x ORDER BY x.updated_at DESC, x.id),'[]'::jsonb) FROM
       (SELECT c.id,c.name,c.character_name,c.version,c.status,c.updated_at,
           coalesce((cairn.origin_summary(c.id)->>'pending')::boolean,false) AS creating, s.difficulty
        FROM cairn.campaign_context c LEFT JOIN cairn.warden_settings s ON s.campaign_id=c.id
        WHERE c.status <> 'closed' ORDER BY c.updated_at DESC,c.id LIMIT 12) x) AS open_games,
      (SELECT count(*) FROM cairn.campaigns WHERE lifecycle_status='open') AS open_count
  $view$,v,boot);
  EXECUTE format($view$
    CREATE OR REPLACE VIEW cairn.start_context AS
    SELECT %s AS api_version,%L::text AS rules,
           (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.updated_at DESC,c.id),'[]'::jsonb)
            FROM cairn.campaign_context c) AS campaigns
  $view$,v,rules_text);
END $$;
REVOKE ALL ON FUNCTION cairn.update_entry_points(int,text) FROM PUBLIC;
SELECT cairn.update_entry_points(23,'API 23. Auch für Kampf, Magie, Kräfte, Bewegung, Wildnis, Verlies, Lager, Gruppe und Zwischenzeit '
   'nur actions, preview und nach Zustimmung execute. Hilfe entscheidungen. ');
INSERT INTO cairn.schema_migrations(version) VALUES(23);
COMMIT;
