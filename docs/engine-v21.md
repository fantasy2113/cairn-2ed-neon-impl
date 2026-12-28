# API 21 — Short journeys, voluntary gifts and the Warden's prompts

[Migration 021](../migrations/021_play_reports.sql) extends [API 20](engine-v20.md) in place. Check the [live checkpoint](../DEVELOPMENT.md#current-continuation-checkpoint) and read `SELECT * FROM cairn.instant_start;` on the intended branch. Confirm API 21 before using these examples.

Use `cairn.play(id,version,kind,text,data)` for the actions below. Ask what the player wants to do before charging anything. Use the latest returned version for the next action. For an uncertain result repeat the whole command with the original version. If the story has moved on, read the current turn and the intervening events. A past failed attempt is not a new order. Never retroactively apply an abandoned action.

## Voluntary food transfers

Food is the campaign's meal balance. It has no row in the ordinary item catalog. Check `turn.supplies`, ask for the amount, then book **one** of the following options.

| Decision | Action | Result with two meals left |
| --- | --- | --- |
| Offer one meal | `drop {"item":"rations","quantity":1}` | One left |
| Offer two meals | `drop {"item":"rations","quantity":2}` | None left |
| Offer the remaining bundle | `release {"item":"rations"}` | None left |

A bundle means the smallest pack first. With five portions this gives two and leaves three. With six it gives three. For every remaining portion across multiple packs use `drop` and the agreed exact count. Inspect `result.detail.rations_dropped` and `turn.supplies`. Neither voluntary path advances time, feeds anyone, forces a new encounter or adds Fatigue.

When `turn.pack.pending` is true the existing `release` action still resolves the mandatory loss and its consequences. A voluntary drop cannot bypass that decision, combat, or a pending dungeon or wilderness event. Wait until play allows the gift and check the player's decision again. Read `cairn.play_help('rationen')`.

## Short journeys

Read `SELECT cairn.play_help('kurzweg');` for the German instructions. Agree on the destination and duration first. Choose one of these paths.

- Within a single mapped place or before a map exists, use `short_walk {"minutes":30}` with the new scene in the action text. It accepts 1–59 whole minutes, records the scene on arrival and leaves the mechanical location unchanged. Do not use this to travel between distinct mapped locations.
- For an actual change of location, register both points and initialize the starting position once. A bidirectional `link_add {"from":"quay","to":"tower","minutes":30}` accepts 1–720 **total** minutes instead of legacy `hours`. Whole-hour links still default to two hours. Use `travel {"to":"tower"}` to arrive, with no second time charge. The stored link determines the cost in either direction. `world.neighbors` reports `travel_hours` and the remainder `travel_minutes`.
- On an expedition use a watch. In a dungeon use a dungeon action. Ordinary `scene` is still free. Migration leaves existing campaigns and historic events at their previously recorded time. It does not infer a duration from past text.

Read `turn.clock.day`, `hour` and `minute` after the move. A half-hour walk from 08:00 ends at 08:30. The return ends at 09:00. `result.time.time_advanced_minutes` gives the exact duration. Check `result.outcome` for `travel_interrupted` before narrating arrival. A lethal missed meal stops the clock at the meal boundary. The last mapped location remains in place. `cairn.clock_snapshot(id)` includes total elapsed minutes and `next_ration_in_minutes`. Older whole-hour fields remain available. Meal boundaries and calendar days follow the established game clock. Legacy effort counts active minutes separately. Sleeping at 23:30 can reset effort while preserving the half-hour offset. Other existing hour-based timers and eight-hour wilderness watches retain their original resolution.

## Dressings and the Naiad

Read `cairn.play_help('kräfte')` and the item's `turn.powers.options` entry. Only send a `target` if that option has a target hint. The German topic `verband` covers medical dressings. The existing `verbände` topic still explains military formations.

- For a cooperative, wounded non-party creature, confirm the player's decision and use `power {"key":"bandages","target":"Guest"}`. The Warden establishes consent and injury. The optional target is a narrative name. Do not invent a hireling or NPC record. A dressing spends exactly one of three applications. A key-only dressing still works. No attribute restoration, automatic aid or reaction is implied.
- For bond 5, establish that the hero actually swallows carried silver moss near water. Use `power {"key":"kit_silbermoos","near_water":true,"target":"Find the boat"}`. The request text is optional. The water flag must be a JSON boolean and the confirmed bond must belong to this hero. One successful call spends one application and the favour for this generation, even if extra moss remains. A consumption recorded before API 21 also counts. The Warden narrates the help. Read `cairn.play_help('silbermoos')`.
- Check `result.detail.remaining`. In a dungeon each of these actions takes its own **separate** `delve {"action":"act"}` using the returned version. Inspect the event and pending choice in that result. The power itself neither advances a turn nor rolls a dungeon event. Failed calls incur no cost. For an uncertain response retry the identical call with the original version. If `turn.version` has advanced beyond `result.version`, reconcile the intervening actions before charging any time. Never replay a past decision as a new action to compensate for an old error.

## Map placement and gifts

`turn.place_key` is the current map key. `turn.place` is its name. A scene, creation or dungeon exit does not set either value. After `finish` or `ready`, when the actual starting place has been agreed, check `turn.place_key`. Check again after leaving a dungeon and before local trade or a reward. No existing campaign is relocated.

- If the position is unset, find the agreed location with `SELECT key,name FROM cairn.locations WHERE campaign_id='ID';`. If missing, use `location_add {"key":"haven","name":"Haven","description":"The harbor is safe."}`. Preserve the agreed scene in the description because arrival uses it as the new scene.
- Only if unplaced, use `travel {"to":"haven"}` for free first placement. Subsequent travel has its normal cost. Skip this action if already there. Use the returned version for every new action.
- Use `quest_offer` only for rewards promised before completion. When a genuine additional gift is offered later, check `cairn.rewards` for that campaign and source. If no such reward exists, register the agreed amount at the actual location with `loot_register {"key":"dank","coins":7,"supplies":0,"quantity":0}`. Registration creates no credit. After explicit player acceptance, use `loot_claim {"key":"dank"}` once. A missing entry in `claimable` alone does not establish payment. Check `claimed_version` before resuming, reuse the same key, and never replace a paid reward with a fresh one.

German help covers `welt`, `handel` and `zuwendung`. The Warden confirms acceptance in the conversation. The ledger validates location and prevents duplicate payout for the same source.

## Verification and scope

[Tests 021](../tests/021_play_reports.sql) use synthetic games and roll back their fixtures. The [full suite](../tests/parallel.sh) applies 001–021 in order on an empty local cluster, tests each API, runs older suites against API 21 and checks two-session event ordering. The migration initializes minute remainders at zero, keeps whole-hour links, existing campaigns, charges and reward records, and makes no retroactive resource or story changes.

Adapted from Yochai Gal, [Cairn Second Edition](https://cairnrpg.com/second-edition/). Adapted rules and translations are under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). The chat commands, minute accounting and database protocol are local additions.
