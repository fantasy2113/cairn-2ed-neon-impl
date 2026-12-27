# API 14 · Downtime between adventures

[Migration 014](../migrations/014_downtime.sql) gives each hero one open project. Progress, individual payments, WIL decisions and learned abilities survive a change of chat. The [checkpoint](../DEVELOPMENT.md#current-continuation-checkpoint) identifies the installed versions.

## Playing from chat

Read `SELECT * FROM cairn.instant_start;`, choose the campaign with the player and read `SELECT cairn.turn('ID');`. The four German help topics are `zwischenzeit`, `meilensteine`, `kosten` and `ausbildung`. Use `cairn.play(id,version,kind,text,data)` for each step. The direct command is `cairn.downtime_action(campaign,expected,command,kind,text,data)`. On a timeout, retry exactly the same request. After a version conflict read the turn again and check what has changed.

A ready hero after `finish` or `ready` may work between sessions when the Warden confirms that the action is safe and the hero is outside recovery. Use `"safe":true`. An active dungeon, wilderness visit, fight, pending pack loss, incapacity, panic, deprivation or healing of scars 3, 4, 5, 7 or 11 blocks work. A deaf hero may still undertake safe written research. The Warden checks the particular task and any other recovery or threat in the fiction. The guide sets no fixed duration. Searching for a source or completing a milestone spends one downtime action. The database records the action without adding clock hours, consuming extra meals or granting automatic recovery.

## Example with a known source

| Action | Description for the event | JSON data |
| --- | --- | --- |
| `downtime` | Mara asks about the seal from her last expedition. | `{"type":"research","goal":"Whose seal is this?","inspiration":"Seal from the mill","source":"Town archive","safe":true}` |
| `plan` | Mara agrees on two steps. | `{"steps":[{"task":"Read the register","cost":{"gold":2}},{"task":"Compare the letter","cost":{}}]}` |
| `work` | An entry mentions the ferry house. | `{"safe":true,"pay":{"gold":2}}` |
| `work` | The letter identifies Ada as the owner. | `{"safe":true,"pay":{}}` |

Stop before each action that needs the player's decision. The table illustrates four separate requests. Never run the whole sequence merely because a plan exists. Use the actual result or discovery in the text of `work`. Take exactly the price from `turn.downtime.current.cost`. The player must agree to each expense, sacrifice and declared risk. The event, payment, optional change to NPC attitude, new ability and milestone are committed together.

## Starting and resuming

- **Research** requires one question and an experience that inspired it. Omit `source` to begin looking. An unsuccessful `seek {"safe":true,"found":false}` records the attempt. A successful `seek {"safe":true,"found":true,"source":"Archivist"}` unlocks planning. Let the events in play determine whether a source is found. There is no universal success roll.
- **Training** requires the exact improvement, its inspiration, a teacher, a unique skill key and the intended effect. For example, `downtime {"type":"training","goal":"Catch trout","inspiration":"Hunger on the trail","master":"Ada","skill":"troutmaster","effect":"One extra die step at cold fresh water","safe":true}`. Only completion adds it to `turn.learned`. For [wilderness](engine-v13.md) use `watch {"action":"supply","cold_water":true}` only near cold fresh water. This skill adds a die step, stacking with the existing hunting or survival story and declared boosts up to d12. Never add another boost for the same training. Other abilities are recorded with their agreed effect and require the Warden to apply it.
- **Strengthening ties** requires a contact and an intent. Use `downtime {"type":"ties","npc":"ida","goal":"Rebuild trust","safe":true}` for a registered NPC. Use `"target":"Boatmen's Guild"` in place of `npc` for a faction or other contact. Describe the change in the relationship on every milestone. For a registered NPC only, an optional `attitude` of −1, 0 or 1 in `work` also adjusts the campaign attitude within its usual limits of −3 to 3. No change is assumed.
- **Custom** projects use `downtime {"type":"custom","goal":"Rebuild the well","safe":true}` with optional inspiration.

The compact turn shows `downtime.stage`, `current`, `later`, `done`, `total`, `decision` and the most recent result. Ordinary adventures can interrupt a project. Finish the expedition or dungeon and regain safety before resuming. `turn.next` gives priority to combat, injuries, pack losses and exploration. Finishing or abandoning a project clears `turn.downtime` and records `turn.last_project`. For the complete journal, replace the ID and read the appropriate generation.

```sql
SELECT j.started, j.brief, j.stage, j.searches, j.last_search,
       j.completed, j.remaining, j.decision, j.result
FROM cairn.projects j
JOIN cairn.campaigns c ON c.id=j.campaign_id AND c.hero_generation=j.generation
WHERE c.id='ID'
ORDER BY j.started DESC LIMIT 5;
```

A successor does not inherit the previous hero's open projects or skills. Their records remain indexed by generation. Use `cancel_project {"confirm":true}` only on an explicit player decision. Cancellation leaves previous costs and outcomes in place.

## Milestones and costs

The Warden defines one to five concrete tasks including those already completed. Each task has one cost object. Agree on the strategy and show prices in advance. Use `plan` with `steps`, and optionally `"safe":true`. For a real change of circumstances send all remaining tasks with `"revise":true`, explaining why in the action text. Completed milestones cannot be edited. A negotiated first step and its adjusted price must stay in place when changing later tasks. To retire that step entirely use `"replace_current":true` in the revision, remove the original task and agree a genuine alternative. The previous decision remains attached as evidence. This does not grant another roll.

| Cost | Effect at `work` |
| --- | --- |
| `{}` | No charge. Still one action. |
| `{"gold":2}` | Deduct two coins. Valid amounts are 1–999. |
| `{"rations":2}` | Deduct two individual meals within the available balance. |
| `{"item":"walking_staff","quantity":1}` | Relinquish 1–10 copies of the named catalog item. Bound items and copies needed by the current loadout are protected. Giving away the last torch or oil stack clears its spent uses. |
| `{"magic":"lens"}` | Permanently surrender that specific held magical object. It cannot be picked up again. |
| `{"resource":"Oak timber"}`, `{"reputation":"Public guarantee"}`, `{"loss":"A secret"}` | For a cost established in the fiction, include a short `evidence` string in `work` explaining how it was met. Use the actual item or magic key for inventoried possessions. |

The Warden and player can agree a lower price because of abilities or contacts. `discount {"safe":true,"reason":"Guild member","pay":{"gold":1}}` changes the price only. For a risky appeal declare the stakes first. With permission, `bargain {"safe":true,"risk":"Excluded from the archive","pay":{}}` rolls once against current WIL. A 1 succeeds and a 20 fails. A reduction can lower a quantity of the same kind or waive a nonzero cost entirely. Each milestone has one such decision.

On failure the original price remains. Record the announced consequence in the text of `consequence {"safe":true}` before continuing. Only scene notes and that resolution are permitted while the decision is pending. When a consequence bars the planned approach, agree an alternative or abandon the project. A successful concession still needs a separate `work` after the player accepts the final price.

## Verification and credits

The [API 14 tests](../tests/014_downtime.sql) cover validation, safety, search outcomes, changed plans, payments, replay, WIL decisions, learning, relationships, fishing and succession. Run [the PostgreSQL harness](../tests/parallel.sh) on an isolated local cluster.

Adapted from Yochai Gal, *Cairn 2e Player’s Guide*, v1.0.0 (April 2026), supplied by the owner, pp. 62, 66, 79–83. [Second-edition sources](https://github.com/yochaigal/cairn/tree/main/second-edition) · [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). The translated and adapted rules share that license. Implementation decisions include one open project per hero, one price and one negotiation per milestone, explicit safety and evidence, no automatic hours, numerical NPC attitude and the fishing integration. The Warden provides facts about sources, answers, effects and consequences. The guide and artwork are excluded.
