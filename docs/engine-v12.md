# API 12 · Dungeon exploration

[Migration 012](../migrations/012_dungeon.sql) adds a turn-based exploration procedure for a single hero with an active combat profile. It also integrates panic with [duels](engine-v08.md), [load](engine-v09.md), [spells](engine-v10.md) and [origins](engine-v11.md). The [development log](../DEVELOPMENT.md#current-continuation-checkpoint) records which branch is running each API.

> Beschreibe mir die Umgebung und erkennbare Gefahren kostenlos. Lass mich selbst entscheiden, wie ich vorgehe. Verwende für Dungeonzüge die Hilfe dungeon. Nenne mir Risiken vor der Probe. Zeige mir meine Lichtquelle, verbleibende Zündungen und offene Entscheidungen. Beende meine Suche ohne zusätzliche Probe, sobald alle Suchzüge erledigt sind.

## A short visit

Start with `SELECT * FROM cairn.instant_start;` and read `SELECT cairn.play_help('dungeon');`. Related topics are `licht`, `ereignis`, `panik` and `falle`. Continue with the player's chosen game via `SELECT cairn.turn('ID');`. Choose the actual UUID and current version before each call. Wait for the player at each decision. In this example a ready hero owns a torch and is at version 4.

```sql
SELECT cairn.play('ID',4,'enter','Der Abstieg endet in einem Gewölbe.',
                  '{"room":"Gewölbe"}');
SELECT cairn.play('ID',5,'light','Fackel entzündet.','{"source":"torch"}');
SELECT cairn.play('ID',6,'delve','Ich untersuche den Altar.',
                  '{"action":"search","feet":20,"target":"Altar","steps":2}');
SELECT cairn.play('ID',7,'delve','Ich untersuche die Fugen.',
                  '{"action":"search","target":"Altar"}');
```

The second search completes the task and rolls one dungeon event. Read `turn.dungeon` on resume. It includes the room, visit and room counters, last action and event, search progress, remaining lights and any outstanding decision. Only `pending` requires resolution. Never replay a previous event from `last_event`. The usual timeout rule applies. Send exactly the same request, including version and text. A stale version with a new request requires a fresh read. The direct UUID interface is `cairn.dungeon_action`. Panic and calming use `cairn.combat_action`.

## Turn sequence

1. Give obvious information and warning signs freely. At the threshold use `enter` with a room name. No time passes. Initial light is dark. Declare any actual illumination and address any immediate danger.
2. Agree on a movement and action. Use one `delve` for up to 40 feet and one action. `move` and `rush` require positive `feet`. A rush spends the action to cover up to 120 feet total. Include `room` with movement to change rooms. A new area, level or zone uses `zone:true` as well. A simple room change resets the local count.
3. For an exhaustive `search`, pick a target. Specify one to nine steps for a complex search when starting it. Repeat the same target once per further turn. A new target or room abandons incomplete progress. Reveal hidden features of the searched object or area when complete. The narrator establishes the contents. A generic action uses `{"action":"act"}`, optionally with `"save":"dex"` or another current attribute for one declared risk. An attached trap is avoided on a successful save.
4. After the action, roll one d6 if this is a second or later turn in the room, a rush, a change of zone, a loud action (`noisy:true`) or careless movement (`reckless:true`). A single action may have multiple reasons. Check `result.detail.event` and the current turn. Resolve injuries and outstanding pack losses first. An active duel takes priority over its waiting event.
5. The entire duel counts once at `fight`. Outside a duel `cast` or `calm` spends one turn. These three actions support `noisy:true` at the exploration level and return `result.dungeon_turn` and `result.dungeon_event`. Do not charge a second turn. A panic onset, light management, inventory bookkeeping and event resolution are free except for a rest. Store established facts with `scene`.
6. Use `leave {}` only at an actual exit. This puts out the light. The next visit resets the counters and retains the hero's unused fuel. A dungeon cycle has no fixed duration in hours. Ordinary wait, explore, travel, camp, rest, breathe, care and skipped camp commands are blocked inside.

## Dungeon events

| d6 | Event | Resolution |
|---|---|---|
| 1 | Encounter | Supply the encounter in the text with `resolve {}` or pass six local options in `encounters` for a d6. Add `reaction:true` for an uncertain 2d6 reaction. Scores 2, 3–5, 6–8, 9–11 and 12 mean hostile, wary, curious, kind and helpful. Start a duel separately only if appropriate. |
| 2 | Sign | Describe the clue in the text of `resolve {}`. |
| 3 | Environment | Use `resolve {}` to record the change and immediate danger. |
| 4 | Loss | `resolve {"choice":"dark"}` extinguishes a light. Add `panic:true` for a previously announced darkness save. Use `{"choice":"other"}` to describe a different effect ending. |
| 5 | Exhaustion | Ask the player. Use `resolve` with `{"choice":"ration"}`, `{"choice":"fatigue"}` or `{"choice":"rest","safe":true}`. The rest triggers exactly one more event, which may be another 5. |
| 6 | Quiet | No further resolution. |

A regular dungeon rest is `delve {"action":"rest","safe":true}`. Rest requires actual safety, light, fewer than ten occupied slots, no deprivation and no panic. It refills HP and retains Fatigue. When additional Fatigue requires a loss, ask before using `release`. A bound possession cannot be offered. When only bound possessions and Fatigue remain, the existing saturation rule applies.

## Light and panic

- `light {"source":"torch"}` costs one ignition. A torch can be lit three times and burns until put out. The last flame stays active and takes its slot until extinguished. A lantern uses `lamp` with a `storm_lamp` and an oil can (`kit_olkanne`). One of six oil uses is spent per ignition. The sixth consumes the can. The lantern stays. `ambient` means light already established by the narrator, including special sources. Use `dark` before switching.
- `torch_uses` and `oil_uses` count future ignitions across each stack. Spares leave first. Dropping or selling the last burning source requires extinguishing it. A player-chosen Fatigue release can extinguish it directly. The narrator judges whether a new darkness risk applies. A loss command with `panic:true` already includes the roll.
- Use `panic {"cause":"darkness"}`, `surrounded` or `fear` for a newly declared WIL risk. Solo is the default. Set `alone:false` when accompanied. Bond 13 prevents panic only when alone. A panicked hero has zero HP, misses the first combat round and attacks impaired. The first enemy attack happens automatically when the opening action is forfeited. Later panic checks do not add a counter.
- `calm {}` is an action with a WIL save. In a duel, it includes the enemy response. Success clears panic and leaves HP at zero until recovered.

## Traps and limits

Attach a declared trap to a risky move, for example `{"action":"rush","feet":80,"trap":{"trigger":"chance","attribute":"dex","die":6,"armor":0}}`. `chance` triggers on 1–2 on a d6, `certain` always triggers. Use a separate `trap` with just the inner object for a consequence outside an action. Never apply the same hazard twice. Choose a d4, d6, d8, d10 or d12 and only the applicable points of worn armor, default zero. Damage goes directly to STR, DEX or WIL without HP loss or scars.

At zero STR the hero dies. Zero DEX means paralysis, zero WIL delirium. Neither permits ordinary actions. If rescue is actually available and the player agrees, `rescue {"assisted":true}` brings a helpless hero outside without healing. Helpers can supply a meal and safe watch via `camp {"safe_rest":true,"assisted":true}`. Address other needs before `care {"supplied_healer":true}` for a week of treatment. Do not invent helpers or make lifecycle choices for the player.

There is one active room and light source per hero. Room names, thresholds, useful terrain information, doors, available exits, encounter options, spell effects, exposure, safe conditions and the timing of optional panic tests are the narrator's responsibility. The database handles declared mechanics. No autonomous map, party simulation or full wilderness procedure is included.

## Evidence and credits

Run `bash tests/parallel.sh` with PostgreSQL 18 tools. [Fifteen rollback blocks](../tests/012_dungeon.sql) cover the cycle, light stacks, market, panic, pending choices, attrition, traps, rescue, combat, replay and succession.

Adapted from Yochai Gal, *Cairn 2e Player’s Guide*, v1.0.0 (April 2026), pp. 9, 13, 17, 62–65 and 70–73, supplied by the owner. [Cairn 2e](https://cairnrpg.com/second-edition/) · [Second-edition sources](https://github.com/yochaigal/cairn/tree/main/second-edition) · [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). Translated descriptions and adapted game rules are shared under the same license. Adaptations include the room counter, single-source lighting, oil per ignition, explicit search length, encounter input, forfeited combat action, saturation and assisted evacuation. The book and illustrations are excluded.
