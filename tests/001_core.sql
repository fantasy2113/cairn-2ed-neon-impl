-- Run on a development branch only; test fixtures are rolled back.
BEGIN;
DO $$
DECLARE cid uuid := gen_random_uuid(); cmd uuid := gen_random_uuid(); a jsonb; b jsonb; s cairn.campaigns; rejected boolean;
BEGIN
 IF cairn.outcome(6)<>'setback' OR cairn.outcome(7)<>'partial' OR cairn.outcome(9)<>'partial' OR cairn.outcome(10)<>'success' THEN RAISE EXCEPTION 'thresholds failed'; END IF;
 a:=cairn.create_campaign(cid,'Test','Testhero',1,1,0,'Old bridge');
 b:=cairn.create_campaign(cid,'Test','Testhero',1,1,0,'Old bridge');
 IF a IS DISTINCT FROM b THEN RAISE EXCEPTION 'create replay failed'; END IF;
 a:=cairn.act(cid,0,cmd,'check','Cross bridge','finesse','health');
 b:=cairn.act(cid,0,cmd,'check','Cross bridge','finesse','health');
 IF a IS DISTINCT FROM b THEN RAISE EXCEPTION 'check replay failed'; END IF;
 IF jsonb_array_length(a->'dice')<>2 OR (a->>'score')::int <> (a->'dice'->>0)::int+(a->'dice'->>1)::int+1 THEN RAISE EXCEPTION 'dice failed'; END IF;
 IF (a->'state'->>'health')::int <> (CASE a->>'outcome' WHEN 'success' THEN 6 WHEN 'partial' THEN 5 ELSE 4 END) THEN RAISE EXCEPTION 'risk failed'; END IF;
 rejected:=false;
 BEGIN PERFORM cairn.act(cid,0,gen_random_uuid(),'scene','Stale'); EXCEPTION WHEN serialization_failure THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION 'stale version accepted'; END IF;
 rejected:=false;
 BEGIN PERFORM cairn.act(cid,0,cmd,'scene','Different payload'); EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION 'command conflict accepted'; END IF;
 b:=cairn.act(cid,1,gen_random_uuid(),'scene','New bridge');
 IF b->'state'->>'scene'<>'New bridge' THEN RAISE EXCEPTION 'scene failed'; END IF;
 b:=cairn.act(cid,2,gen_random_uuid(),'oracle','Is the gate open?');
 IF jsonb_array_length(b->'dice')<>1 OR b->>'outcome' NOT IN ('no_and','no','no_but','yes_but','yes','yes_and') THEN RAISE EXCEPTION 'oracle failed'; END IF;
 IF (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>4 THEN RAISE EXCEPTION 'event count failed'; END IF;
 SELECT * INTO s FROM cairn.campaigns WHERE id=cid;
 IF s.version<>3 THEN RAISE EXCEPTION 'version failed'; END IF;
 IF s.health<6 THEN
 b:=cairn.act(cid,3,gen_random_uuid(),'rest','Camp');
 IF (b->'state'->>'health')::int<>least(6,s.health+2) OR (b->'state'->>'supplies')::int<>s.supplies-1 THEN RAISE EXCEPTION 'rest failed'; END IF;
 END IF;
 IF NOT EXISTS(SELECT 1 FROM cairn.campaign_context WHERE id=cid) THEN RAISE EXCEPTION 'context failed'; END IF;
 cid:=gen_random_uuid();
 PERFORM cairn.create_campaign(cid,'Test rest','Testhero',2,0,0,'Camp');
 UPDATE cairn.campaigns SET health=3 WHERE id=cid;
 b:=cairn.act(cid,0,gen_random_uuid(),'rest','Camp');
 IF (b->'state'->>'health')::int<>5 OR (b->'state'->>'supplies')::int<>3 THEN RAISE EXCEPTION 'rest fixture failed'; END IF;
 UPDATE cairn.campaigns SET health=0 WHERE id=cid;
 rejected:=false;
 BEGIN PERFORM cairn.act(cid,1,gen_random_uuid(),'scene','Impossible'); EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION 'incapacitated action accepted'; END IF;
END $$;
ROLLBACK;
