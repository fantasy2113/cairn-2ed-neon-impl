-- Isolated v6 test; success rolls back fixtures using a dedicated SQLSTATE.
DO $$
DECLARE cid uuid:=gen_random_uuid(); cid2 uuid:=gen_random_uuid(); cmd uuid:=gen_random_uuid(); oldcmd uuid:=gen_random_uuid(); closecmd uuid:=gen_random_uuid(); a jsonb; b jsonb; oldresult jsonb; n int:=0; rejected boolean; k text; v int;
BEGIN
 BEGIN
  a:=cairn.create_campaign(cid,'Test','First hero',1,1,0,'Road');
  IF (a->>'hero_generation')::int IS DISTINCT FROM 1 OR a->>'lifecycle_status' IS DISTINCT FROM 'open' THEN RAISE EXCEPTION 'initial lifecycle failed'; END IF;
  PERFORM cairn.world_action(cid,n,gen_random_uuid(),'location_add','Camp','{"key":"camp","name":"Camp","description":"A camp."}'); n:=n+1;
  PERFORM cairn.world_action(cid,n,gen_random_uuid(),'travel','Reach camp','{"to":"camp"}'); n:=n+1;
  PERFORM cairn.world_action(cid,n,gen_random_uuid(),'npc_add','Meet healer','{"key":"healer","name":"Healer","description":"A healer.","location":"camp"}'); n:=n+1;
  PERFORM cairn.world_action(cid,n,gen_random_uuid(),'quest_add','Accept quest','{"key":"quest","title":"Task","objective":"Find road","target":2,"giver":"healer"}'); n:=n+1;
  PERFORM cairn.manage(cid,n,gen_random_uuid(),'take','Find rope','coil_rope',1); n:=n+1;
  rejected:=false; BEGIN PERFORM cairn.lifecycle_action(cid,n,gen_random_uuid(),'recover','Too early','{"helper":"healer"}'); EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='recovery not available'; END;
  IF NOT rejected THEN RAISE EXCEPTION 'live hero recovery accepted'; END IF;
  rejected:=false; BEGIN PERFORM cairn.lifecycle_action(cid,n,gen_random_uuid(),'replace','Too early','{"name":"Next","vigor":1,"finesse":1,"insight":0}'); EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='character transition not available'; END;
  IF NOT rejected THEN RAISE EXCEPTION 'live hero replace accepted'; END IF;
  PERFORM cairn.world_action(cid,n,gen_random_uuid(),'npc_attitude','Help healer','{"key":"healer","delta":1}'); n:=n+1;
  -- Fixture: a defeated hero with enough resources to recover.
  UPDATE cairn.campaigns SET health=0 WHERE id=cid;
  IF (cairn.lifecycle_snapshot(cid)->>'recovery_eligible')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'recovery eligibility missing'; END IF;
  rejected:=false; BEGIN PERFORM cairn.lifecycle_action(cid,n,gen_random_uuid(),'recover','Wrong helper','{"helper":"nobody"}'); EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='friendly local helper required'; END;
  IF NOT rejected THEN RAISE EXCEPTION 'wrong helper accepted'; END IF;
  cmd:=gen_random_uuid();
  a:=cairn.lifecycle_action(cid,n,cmd,'recover','Healer rescue','{"helper":"healer"}');
  b:=cairn.lifecycle_action(cid,n,cmd,'recover','Healer rescue','{"helper":"healer"}'); n:=n+1;
  IF a IS DISTINCT FROM b OR (a->'state'->>'health')::int IS DISTINCT FROM 2 OR (a->'state'->>'coins')::int IS DISTINCT FROM 3 OR (a->'state'->>'supplies')::int IS DISTINCT FROM 3 OR (a->'state'->>'elapsed_hours')::int IS DISTINCT FROM 6 OR (a->'state'->>'fatigue')::int IS DISTINCT FROM 3 OR (a->'lifecycle'->>'recovery_used')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'recovery/replay failed'; END IF;
  UPDATE cairn.campaigns SET health=0 WHERE id=cid;
  rejected:=false; BEGIN PERFORM cairn.lifecycle_action(cid,n,gen_random_uuid(),'recover','Again','{"helper":"healer"}'); EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='recovery not available'; END;
  IF NOT rejected THEN RAISE EXCEPTION 'second recovery accepted'; END IF;
  rejected:=false; BEGIN PERFORM cairn.lifecycle_action(cid,n,gen_random_uuid(),'replace','Bad attributes','{"name":"Next","vigor":2,"finesse":2,"insight":0}'); EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='attributes must sum to two'; END;
  IF NOT rejected THEN RAISE EXCEPTION 'invalid successor accepted'; END IF;
  cmd:=gen_random_uuid();
  a:=cairn.lifecycle_action(cid,n,cmd,'replace','Next traveler arrives','{"name":"Successor","vigor":2,"finesse":0,"insight":0}');
  b:=cairn.lifecycle_action(cid,n,cmd,'replace','Next traveler arrives','{"name":"Successor","vigor":2,"finesse":0,"insight":0}'); n:=n+1;
  IF a IS DISTINCT FROM b OR a->'state'->>'character_name' IS DISTINCT FROM 'Successor' OR (a->'state'->>'hero_generation')::int IS DISTINCT FROM 2 OR (a->'state'->>'health')::int IS DISTINCT FROM 6 OR (a->'state'->>'coins')::int IS DISTINCT FROM 5 OR (a->'state'->>'supplies')::int IS DISTINCT FROM 4 OR (a->'state'->>'elapsed_hours')::int IS DISTINCT FROM 6 OR (a->'state'->>'recovery_used')::boolean IS DISTINCT FROM false OR (a->'inventory'->>'used')::int IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'successor reset failed'; END IF;
  IF a->'archived_character'->>'disposition' IS DISTINCT FROM 'fallen' OR a->'archived_character'->'character_state'->>'character_name' IS DISTINCT FROM 'First hero' OR (a->'archived_character'->'inventory'->>'used')::int IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'fallen archive failed'; END IF;
  IF (SELECT world->'position'->>'key' FROM cairn.campaign_context WHERE id=cid) IS DISTINCT FROM 'camp' OR (SELECT world->>'active_quest_count' FROM cairn.campaign_context WHERE id=cid) IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'world not retained'; END IF;
  a:=cairn.lifecycle_action(cid,n,gen_random_uuid(),'retire','Retire traveler','{"name":"Third","vigor":0,"finesse":1,"insight":1}'); n:=n+1;
  IF a->'archived_character'->>'disposition' IS DISTINCT FROM 'retired' OR (a->'state'->>'hero_generation')::int IS DISTINCT FROM 3 THEN RAISE EXCEPTION 'retirement failed'; END IF;
  oldresult:=cairn.act(cid,n,oldcmd,'scene','Final scene'); n:=n+1;
  PERFORM cairn.manage(cid,n,gen_random_uuid(),'open_encounter','Guard',NULL,NULL,'Guard',2); n:=n+1;
  rejected:=false; BEGIN PERFORM cairn.lifecycle_action(cid,n,gen_random_uuid(),'retire','Escape via retirement','{"name":"Fourth","vigor":0,"finesse":1,"insight":1}'); EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='character transition not available'; END;
  IF NOT rejected THEN RAISE EXCEPTION 'encounter bypass accepted'; END IF;
  a:=cairn.lifecycle_action(cid,n,closecmd,'close','End the chronicle','{}');
  b:=cairn.lifecycle_action(cid,n,closecmd,'close','End the chronicle','{}'); n:=n+1;
  IF a IS DISTINCT FROM b OR a->'lifecycle'->>'status' IS DISTINCT FROM 'closed' OR (a->'lifecycle'->>'history_count')::int IS DISTINCT FROM 3 OR a->'archived_character'->>'disposition' IS DISTINCT FROM 'campaign_closed' OR (a->'state'->>'closed_version')::int IS DISTINCT FROM n THEN RAISE EXCEPTION 'close/replay failed'; END IF;
  b:=cairn.act(cid,n-3,oldcmd,'scene','Final scene');
  IF b IS DISTINCT FROM oldresult THEN RAISE EXCEPTION 'historical action replay lost'; END IF;
  FOR k IN SELECT unnest(ARRAY['act','manage','world','economy','clock','lifecycle']) LOOP
   rejected:=false;
   BEGIN
    CASE k
    WHEN 'act' THEN PERFORM cairn.act(cid,n,gen_random_uuid(),'scene','Closed');
    WHEN 'manage' THEN PERFORM cairn.manage(cid,n,gen_random_uuid(),'strike','Closed');
    WHEN 'world' THEN PERFORM cairn.world_action(cid,n,gen_random_uuid(),'travel','Closed','{"to":"camp"}');
    WHEN 'economy' THEN PERFORM cairn.economy_action(cid,n,gen_random_uuid(),'loot_claim','Closed','{"key":"none"}');
    WHEN 'clock' THEN PERFORM cairn.clock_action(cid,n,gen_random_uuid(),'wait','Closed',1);
    WHEN 'lifecycle' THEN PERFORM cairn.lifecycle_action(cid,n,gen_random_uuid(),'close','Again','{}');
    END CASE;
   EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='campaign closed'; END;
   IF NOT rejected THEN RAISE EXCEPTION 'closed mutation accepted: %',k; END IF;
  END LOOP;
  PERFORM cairn.create_campaign(cid2,'Other','Other hero',1,1,0,'Road');
  IF (cairn.lifecycle_snapshot(cid2)->>'history_count')::int IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'history leaks across campaigns'; END IF;
  PERFORM cairn.world_action(cid2,0,gen_random_uuid(),'location_add','Camp','{"key":"camp","name":"Camp","description":"A camp."}');
  PERFORM cairn.world_action(cid2,1,gen_random_uuid(),'travel','Reach camp','{"to":"camp"}');
  PERFORM cairn.world_action(cid2,2,gen_random_uuid(),'npc_add','Meet healer','{"key":"healer","name":"Healer","description":"A healer.","location":"camp"}');
  PERFORM cairn.world_action(cid2,3,gen_random_uuid(),'npc_attitude','Friend','{"key":"healer","delta":1}');
  UPDATE cairn.campaigns SET health=0,coins=1,elapsed_hours=10,supplies=1 WHERE id=cid2;
  rejected:=false; BEGIN PERFORM cairn.lifecycle_action(cid2,4,gen_random_uuid(),'recover','No money','{"helper":"healer"}'); EXCEPTION WHEN raise_exception THEN rejected:=SQLERRM='recovery not available'; END;
  IF NOT rejected OR (SELECT version FROM cairn.campaigns WHERE id=cid2) IS DISTINCT FROM 4 THEN RAISE EXCEPTION 'unaffordable recovery not rejected atomically'; END IF;
  UPDATE cairn.campaigns SET coins=5 WHERE id=cid2;
  a:=cairn.lifecycle_action(cid2,4,gen_random_uuid(),'recover','Ration boundary rescue','{"helper":"healer"}');
  IF (a->'state'->>'health')::int IS DISTINCT FROM 1 OR (a->'state'->>'supplies')::int IS DISTINCT FROM 0 OR (a->'time'->>'missed_rations')::int IS DISTINCT FROM 1 OR (a->'state'->>'elapsed_hours')::int IS DISTINCT FROM 16 THEN RAISE EXCEPTION 'recovery ration boundary failed'; END IF;
  IF (SELECT status FROM cairn.campaign_context WHERE id=cid) IS DISTINCT FROM 'closed' OR (SELECT version FROM cairn.campaign_context WHERE id=cid) IS DISTINCT FROM n OR (SELECT api_version FROM cairn.start_context)<>6 OR (SELECT count(*) FROM cairn.events WHERE campaign_id=cid)<>n+1 THEN RAISE EXCEPTION 'resume/event count failed'; END IF;
  RAISE SQLSTATE 'PZ001' USING MESSAGE='tests passed; rollback fixtures';
 EXCEPTION WHEN SQLSTATE 'PZ001' THEN NULL;
 END;
END $$;
