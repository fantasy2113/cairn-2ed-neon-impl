# API 13 · Wilderness travel

[Migration 013](../migrations/013_wilderness.sql) adds a wilderness mode for the current hero after `finish` or `ready`. The chat is the Warden. PostgreSQL owns the dice, clock, equipment, choices already made and unresolved events. See the [deployment checkpoint](../DEVELOPMENT.md#current-continuation-checkpoint) before choosing a branch.

## First watch

Start from `SELECT * FROM cairn.instant_start;` and read `SELECT cairn.turn('ID');` for the chosen game. The German help topics are `wildnis`, `reise`, `wetter`, `wildereignis` and `welt`. Always use the current version from `turn`. Pass the action name, a description and the JSON object to `cairn.play`. The lower level function is `cairn.wild_action(campaign,expected,command,kind,text,data)`.

1. Establish the map with the player. Add each confirmed point using `location_add {"key":"furt","name":"Furt","description":"Knietiefes Wasser"}`. Add a second point such as `muehle` and use `link_add {"from":"furt","to":"muehle"}`. Only the first placement with `travel {"to":"furt"}` is free. Skip placement when resuming an existing location.
2. Use `wilderness {"season":"spring"}` to open a visit. Choose spring, summer, fall or winter. A dungeon visit must be finished first. Weather belongs to the campaign and travel day, so a change of hero or re-entry cannot reroll it.
3. Use `route {"to":"muehle","path":"road","terrain":"easy","distance":"short"}`. It plans a connected leg and spends no time. A new plan is possible before departure. Describe the likely dangers in advance. The existing map's travel hours have no role in this mode.
4. Ask about weather costs if `turn.wild.weather_choice` is true. Use `watch {"action":"travel"}`, adding `"weather":"delay"` or `"weather":"fatigue"` **only** for that choice. A pending loss requires `release` after the player selects the item. Handle each event with `wild_event` before continuing.
5. On a chat change read `turn.wild` and `turn.next`. Look at `course.to`, `remaining`, `lost`, `debt`, `pending`, `last_action`, `last_resolution` and the pack. In transit, `turn.place` is the last point reached. Arrival moves the hero automatically and clears the course. Use `end_wild {}` at a point after settling all events and delays. This extinguishes the light. Ordinary clock and dungeon actions are available again.

An identical retry after a timeout returns the stored result with the latest turn. A changed payload with the same direct command UUID fails. A new command with a stale version requires a fresh read and a decision. Never apply the cost or arrival twice.

## Travel and orientation

| Route field | Values in order | Watch cost | Chance of getting lost |
| --- | --- | --- | --- |
| `distance` | short, medium, long | 1, 2, 3 | |
| `path` | road, trail, wild | 0, 1, 2 | 0, 2 or 3 in 6 |
| `terrain` | easy, tough, perilous | 0, 1, 2 | |
| `extra` | 0 to 2 for vast land | add this many | |
| `speed` | −3 to 3 | subtract from total, minimum one | |
| `risk_delta` | −3 to 3 | | add to risk, capped at 0–6 |

Set the optional adjustments before departure according to maps, guides, mounts and other circumstances. Use surrounding terrain on waterways. Each travel watch rolls one d6. A result at or below risk advances the leg but leaves the hero lost. Spend a separate `watch {"action":"orient"}` to find the way. With zero distance remaining, orientation identifies the point already reached, even if travel has since become impossible. Otherwise resume travel. Exploring or camping while lost does not provide orientation.

A travel day begins at game hour 08. Morning, afternoon and night occupy three eight-hour windows. A watch started partway through a window still advances exactly eight hours. `clock.day` changes at civil midnight and `wild.day` on finishing the night. Only travel at night rolls two events. The Warden sets meaningful extra difficulty for darkness where appropriate. There is no universal night speed factor in the guide.

A single d6 sets daily weather from the 24 entries of `cairn.weather_table`. Nice and fair have no added cost. Unpleasant and inclement require a choice of one extra travel watch or one Fatigue. Extreme costs both. Charge this once per leg per travel day. Inclement or extreme weather and sleep deprivation each raise terrain one step up to perilous. Only the increase above the leg's prior maximum is added. Two consecutive raw extreme rolls cause catastrophic weather. This implementation stops all travel in that state. Explore, gather, camp or orient instead.

## Other watches and resources

- `watch {"action":"explore"}` reveals a feature the Warden describes. Exploring leaves the hero in place.
- `watch {"action":"supply","boost":0}` rolls 1d4 bundles, each worth three meals. Use zero to four additional steps for actual help or tools, to a maximum of 1d12. The hunting story for background 7 and survival story for 15 each apply their step automatically. The result gives `bundles`, `gained` meals and `left_behind` meals. At most one meal from surplus can be used on site in the immediately following camp watch with `"foraged":true`. This lets a hero with only Fatigue in the pack recover. Excess is never silently added later.
- `watch {"action":"camp","sleep":true}` uses one meal. Use `false` for interrupted sleep. When no meal is available, confirm `"hungry":true`. A successful sleep clears sleep deprivation and resolves pending scar 3. It clears slot Fatigue if no deprivation remains. Use the existing safe recovery rules for HP. A successful daytime camp counts for that night, including a regular camp before wilderness entry. At day end without sleep, add sleep deprivation and one Fatigue. Extended deprivation still has its shared clock. A missed camp already charged by the old API within 24 hours is counted once.
- For heroes with confirmed backgrounds, each started group of three meals takes one slot. The upper bound is 30 meals with an otherwise empty backpack. The API limit for older characters remains six. Reward size limits are unchanged. Slots and purse are projected together on a trade. Up to three Fatigue costs can coincide. A player chooses each necessary loss individually, with bound possessions protected.
- `wild_light {"source":"torch"}` uses the dungeon fuel ledger. Use `lamp` with oil, `ambient` for available light and `dark` to extinguish. A torch illuminates about 40 feet and has three ignitions. A can of oil has six uses. The Warden establishes wind, darkness and any actual panic risk. Declare it before `panic {"cause":"darkness"}`.
- Ordinary travel, rest, care, camp, skipped camp, clock advances, dungeon entry and legacy health-risk checks are blocked during a visit. Use W20 saves or a 2d6 supply risk. No automatic 12-hour meals accompany watches. The old clock remains available outside this mode. Shops, reward registration for local loot, claims and retrieval of dropped magic at the last point are unavailable between points.

## Wilderness events

One event follows each watch, two after night travel. Resolve the first entry in `turn.wild.pending` and check again. Deal with urgent injury, combat and forced pack losses first. A Warden can use `scene` to preserve details. Use concrete encounter names in the optional table. Start a duel after settling the queue.

| d6 | Event | Input to `wild_event` |
| --- | --- | --- |
| 1 | Encounter | `{}` for a known encounter. Optional `{"encounters":["A","B","C","D","E","F"],"reaction":true}` for a local d6 and a 2d6 reaction. |
| 2 | Sign | `{}` with the clue in the action text |
| 3 | Environment | `{}` with the local change. The daily weather roll is preserved. |
| 4 | Loss | Ask for `{"choice":"ration"}` for one meal, `{"choice":"delay"}` or `{"choice":"fatigue"}` |
| 5 | Exhaustion | Ask for delay or Fatigue |
| 6 | Discovery | `{}` and describe the find. Record actual free items using the existing inventory API. |

Each event delay requires one `watch {"action":"delay"}` with its own event. Resolve any other pending event first. Delays accumulate. Weather delays extend the travel leg instead.

## Scope, evidence and credit

This is a single-hero procedure. Group splitting, NPC actions, mounts, custom powers, encounter content, exact terrain changes, hazards, free finds, safety and sleep interruptions depend on the narrator. A planned leg has fixed map parameters once underway. Market restocking uses the established trade rules at a point. Store consequential fictional changes with `scene`. No real time elapses between chats.

[Wilderness tests](../tests/013_wilderness.sql) include weather, route combinations, origin bonuses, full packs, compatibility, fuel, choices, event queues, navigation and replay. [The isolated harness](../tests/parallel.sh) also runs the earlier suites.

Adapted from Yochai Gal, *Cairn 2e Player’s Guide*, v1.0.0 (April 2026), pp. 33, 49, 62 and 74–79, supplied by the owner. [Cairn 2e](https://cairnrpg.com/second-edition/) · [Second-edition sources](https://github.com/yochaigal/cairn/tree/main/second-edition) · [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). Translated descriptions and adapted game rules share that license. The timing conventions, terrain cap, mandatory orientation, modifiers, event costs and field meal are implementation choices. The book and illustrations are excluded.
