-- Isolated tests; successful subtransactions intentionally roll back fixtures.
DO $$
DECLARE cid uuid:=gen_random_uuid(); cid2 uuid:=gen_random_uuid(); cmd uuid:=gen_random_uuid(); a jsonb; b jsonb; rejected boolean; n integer; oldhp int; rem int; expected_rem int; expected_hp int; i int; prior int;
BEGIN
 BEGIN
  PERFORM cairn.create_campaign(cid,'Test','Traveler',2,1,-1,'Old mill');
  PERFORM cairn.create_campaign(cid2,'Other','Traveler',1,1,0,'Road');
  a:=cairn.manage(cid,0,cmd,'take','Found a staff','walking_staff',1);
  b:=cairn.manage(cid,0,cmd,'take','Found a staff','walking_staff',1);
  IF a IS DISTINCT FROM b OR (a->'inventory'->>'used')::int<>2 OR (a->'state'->>'version')::int<>1 THEN RAISE EXCEPTION 'take/replay failed'; END IF;
  IF (cairn.inventory_snapshot(cid2)->>'used')::int<>0 THEN RAISE EXCEPTION 'cross campaign inventory leak'; END IF;
  rejected:=false; BEGIN PERFORM cairn.manage(cid,1,gen_random_uuid(),'take','Too heavy','trail_kit',4); EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='inventory capacity exceeded'; END;
  IF NOT rejected THEN RAISE EXCEPTION 'capacity not enforced'; END IF;
  rejected:=false; BEGIN PERFORM cairn.manage(cid,1,gen_random_uuid(),'drop','Missing','coil_rope',1); EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='insufficient quantity'; END;
  IF NOT rejected THEN RAISE EXCEPTION 'missing drop not rejected'; END IF;
  a:=cairn.manage(cid,1,gen_random_uuid(),'take','Rope','coil_rope',2);
  a:=cairn.manage(cid,2,gen_random_uuid(),'drop','Leave rope','coil_rope',2);
  IF (a->'inventory'->>'used')::int<>2 OR jsonb_array_length(a->'inventory'->'items')<>1 THEN RAISE EXCEPTION 'drop failed'; END IF;
  a:=cairn.manage(cid,3,gen_random_uuid(),'open_encounter','A barrier','null',NULL,'Guard',3);
  RAISE EXCEPTION 'invalid open accepted';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM<>'invalid encounter or already active' THEN RAISE; END IF;
 END;
 -- Prior subtransaction rolled back; start independent assertions.
 BEGIN
  PERFORM cairn.create_campaign(cid,'Test','Traveler',2,1,-1,'Old mill');
  a:=cairn.manage(cid,0,gen_random_uuid(),'take','Found a staff','walking_staff',1);
  a:=cairn.manage(cid,1,gen_random_uuid(),'open_encounter','A guard blocks the road',NULL,NULL,'Guard',3);
  IF a->'encounter'->>'status'<>'active' OR (a->'encounter'->>'remaining')::int<>3 THEN RAISE EXCEPTION 'encounter start failed'; END IF;
  rejected:=false; BEGIN PERFORM cairn.act(cid,2,gen_random_uuid(),'rest','Rest'); EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='resolve or withdraw from active encounter first'; END;
  IF NOT rejected THEN RAISE EXCEPTION 'rest bypassed combat'; END IF;
  rejected:=false; BEGIN PERFORM cairn.manage(cid,2,gen_random_uuid(),'strike','Strike','wood_axe'); EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='weapon not available'; END;
  IF NOT rejected THEN RAISE EXCEPTION 'unowned weapon accepted'; END IF;
  rejected:=false; BEGIN PERFORM cairn.manage(cid,1,gen_random_uuid(),'withdraw','Stale'); EXCEPTION WHEN serialization_failure THEN rejected:=true; END;
  IF NOT rejected THEN RAISE EXCEPTION 'stale command accepted'; END IF;
  oldhp:=6; rem:=3; n:=2;
  FOR i IN 1..8 LOOP
   cmd:=gen_random_uuid();
   a:=cairn.manage(cid,n,cmd,'strike','Strike','walking_staff');
   b:=cairn.manage(cid,n,cmd,'strike','Strike','walking_staff');
   IF a IS DISTINCT FROM b OR (a->>'score')::int<>(a->'dice'->>0)::int+(a->'dice'->>1)::int+3 THEN RAISE EXCEPTION 'strike/replay failed'; END IF;
   expected_rem:=greatest(0,rem-(CASE a->>'outcome' WHEN 'success' THEN 2 WHEN 'partial' THEN 1 ELSE 0 END));
   expected_hp:=greatest(0,oldhp-(CASE a->>'outcome' WHEN 'success' THEN 0 WHEN 'partial' THEN 1 ELSE 2 END));
   IF (a->'encounter'->>'remaining')::int<>expected_rem OR (a->'state'->>'health')::int<>expected_hp THEN RAISE EXCEPTION 'combat resolution failed'; END IF;
   n:=n+1; rem:=expected_rem; oldhp:=expected_hp;
   IF a->'encounter'->>'status'<>'active' THEN EXIT; END IF;
  END LOOP;
  IF a->'encounter'->>'status'='active' OR cairn.active_encounter(cid) IS NOT NULL THEN RAISE EXCEPTION 'encounter did not terminate'; END IF;
  IF (SELECT version FROM cairn.campaign_context WHERE id=cid)<>n THEN RAISE EXCEPTION 'resume version failed'; END IF;
  PERFORM cairn.create_campaign(cid2,'Retreat','Traveler',0,2,0,'Road');
  a:=cairn.manage(cid2,0,gen_random_uuid(),'open_encounter','A beast',NULL,NULL,'Beast',6);
  a:=cairn.manage(cid2,1,gen_random_uuid(),'withdraw','Retreat');
  IF (a->>'score')::int<>(a->'dice'->>0)::int+(a->'dice'->>1)::int+2 OR a->'encounter'->>'status'<>(CASE WHEN a->>'outcome'='setback' THEN 'active' ELSE 'escaped' END) THEN RAISE EXCEPTION 'withdraw failed'; END IF;
  IF (SELECT api_version FROM cairn.start_context)<>2 THEN RAISE EXCEPTION 'startup version failed'; END IF;
  RAISE SQLSTATE 'PZ001' USING MESSAGE='tests passed; rollback fixtures';
 EXCEPTION WHEN SQLSTATE 'PZ001' THEN NULL;
 END;
END $$;
