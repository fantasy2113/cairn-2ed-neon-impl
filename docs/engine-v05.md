# Engine v0.5 — game clock and travel pressure

Status: tested on Neon development branch; Main remains v0.1. Requires migrations 001–004. Existing and new campaigns start at day 1, 08:00, elapsed hours 0 and fatigue 0. Existing routes receive duration 2 hours.

## Rules

- The fiction clock is not wall time. It only advances on explicit timed actions.
- First location placement takes zero time. Subsequent travel along a known bidirectional edge consumes its fixed duration, 1–12 hours (default 2). The narrator adjudicates hazards before travel.
- Explore takes 1–6 active hours; wait takes 1–12 inactive hours. Do not charge a separate clock action for travel or rest.
- Every 12 elapsed hours (relative to campaign start), consume one supply. If none remain, lose one health and increase fatigue by one. Stop advancing immediately at zero health.
- Each three accumulated active hours (travel/exploration) increases fatigue by one, capped at 6. The partial-hour counter persists across actions; splitting the same activity does not change the result. Fatigue 4–6 subtracts one from check, strike and withdrawal scores.
- Rest still requires one supply and a recovery need (missing health, fatigue or partial effort). It heals up to two health, removes up to three fatigue and clears partial effort, advances six hours, and is subject to normal ration boundaries in addition to the initial rest supply. Wait does not recover health/fatigue. Narrator decides whether the location is safe to rest.
- Incapacitation during travel leaves the recorded position at origin; travel outcome is travel_interrupted and elapsed time reflects only the hours actually spent. This is an abstraction, not a granular route simulator.
- Checks, combat, scene/oracle, trade, NPC and quest bookkeeping are instant at this hour resolution. For prolonged free-form activity, explicitly use explore/wait. Time progression, rest and travel cannot bypass an active encounter.

## API

```sql
SELECT cairn.world_action(:campaign, :version, :command,
 'link_add', 'Connect the trail',
 '{"from":"camp","to":"hill","hours":5}'::jsonb);
SELECT cairn.world_action(:campaign, :next_version, :new_command,
 'travel', 'Walk uphill', '{"to":"hill"}'::jsonb);
SELECT cairn.clock_action(:campaign, :version, :command,
 'explore', 'Search the ruins', 3);
SELECT cairn.clock_action(:campaign, :version, :command,
 'wait', 'Wait for dawn', 8);
SELECT cairn.act(:campaign, :version, :command, 'rest', 'Camp');
```

Variables are placeholders; bind actual UUIDs/versions in each call. Successful actions update the shared event log and version; retry only the same UUID and payload. Time effects are deterministic and stored with the action result. No direct time manipulation during play.

## Resume

`cairn.start_context` API 5 includes each campaign clock: elapsed hours, day, hour, fatigue, partial active effort, next ration interval, roll penalty. Neighbor snapshots include route duration. `cairn.time_effects` is a pure calculation, not a mutation API; `cairn.clock_snapshot` is read-only. No real-time automation, sleep-cycle simulation, weather or autonomous NPC schedule in this version.

## Verification

Migration and v5 tests passed on dev; includes initial clock, chunk-invariant fatigue, route duration validation, no time on placement, travel/explore replay, limits, stale version, ration boundaries, roll penalty, rest, day rollover, depletion, starvation, interrupted fatal travel, encounter block, combat penalties, double rest/ration accounting, resume and event count. V1–V4 regression assertions passed; expected startup API for v2–v4 adjusted in-memory to 5; canonical prior tests unchanged. No Main deployment, user acceptance or multi-client stress test yet.
