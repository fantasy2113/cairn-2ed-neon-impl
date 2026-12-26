# API 9 · Load, Fatigue and camp

[Migration 009](../migrations/009_pack.sql) follows API 8. The current development database runs API 9. Production Main remains at API 6. This is a trusted single-owner game with one active hero per campaign.

## Quick start for a German chat

> Leite das Abenteuer auf Deutsch. Nutze nur Neon. Lies zuerst `SELECT * FROM cairn.instant_start;`. Frage mich nach einem neuen oder gespeicherten Spiel. Verwende W20 und Einzelkampf. Zeige mir vor `ready` die Werte und biete mir den Tausch an. Lies die Hilfe mit `SELECT cairn.play_help('gepäck');`. Prüfe nach jedem Zug `turn.pack`. Bei `pending` entscheide ich, was ich aufgebe. Ein Lager bucht ab der aktuellen Uhrzeit acht Stunden und insgesamt einen Vorrat. Erzähle nach der Spieluhr.

Follow the [API 8 startup and retry protocol](engine-v08.md). Select the development branch explicitly. Use only `cairn.play(id,version,kind,text,data)` for a normal chat. The explicit-UUID alternative is `cairn.pack_action(id,version,command_id,kind,text,data)`. On a timeout, retry identically. The command result is historical and the accompanying turn is current. The original command namespace is preserved.

## What changes at ready

Every fighter, including an API 8 fighter, starts with a backpack. Before activation the original eight-unit weight rules apply. When a character retires or dies, his successor starts with no equipment and receives a new backpack on activation. Existing events and their results are preserved.

- `turn.inventory` lists owned items with a slot cost **per unit**. `turn.pack` reports used and free space, equipment, coin and Fatigue totals, backpack status, pending choice, unmet needs and hours to the next deprivation charge. For a character without a fighter profile, `pack` is null.
- `SELECT code,name,slots FROM cairn.slot_catalog;` lists current items. A normal item costs one slot, a bulky item two and a petty item zero. The game treats the coin balance as one purse, charging a single slot from 100 coins. Existing abstract travel supplies remain separate. A single item code is limited to ten copies. Existing shop transaction and reward quantities still cap at eight.
- The backpack supplies six of ten slots. Taking it off requires a load of four or less. Re-equipping it requires actual access in the fiction. This command changes carrying capacity only. Ownership, external caches and retrieving abandoned articles remain narrator decisions.
- Filling all ten slots sets current HP to zero, preserving maximum HP. This causes no scar. Four occupied slots without a backpack leave HP unchanged. Unloading allows future recovery. Use `breathe` after a safe drink of water to recover HP.
- `take`, `drop`, shop transactions, loot and quest claims use the actual hero and projected coin balance. An invalid transfer rolls back the entire action, including its stock and claim flags. Equipped items remain protected during ordinary sales or drops.

## Action reference

| Kind | Data | Effect |
|---|---|---|
| `backpack` | `{"worn":false}` or `{"worn":true}` | Put down or retrieve the backpack. |
| `exhaust` | `{}` | Add one Fatigue from an established fictional consequence. |
| `release` | `{"item":"sword"}` | After player selection, discard a single slot-bearing item and apply the pending Fatigue. Remove it from the loadout if necessary. |
| `release` | `{"item":"coins"}` | Only if the purse takes a slot. Ask before losing the entire amount over 99. |
| `deprive` | `{"need":"water"}` | Record the absence of `food`, `water` or `other`. |
| `relieve` | `{"need":"water"}` | Resolve that specific need when satisfied. Food spends one available supply. |
| `skip_camp` | `{}` | Record omitted sleep and add one Fatigue after time already passed. At most once in 24 hours. |
| `camp` | `{"safe_rest":true}` | Spend one uninterrupted watch in safety outside a dungeon. One supply and eight hours total, including any crossed meal boundary. |

If there is no free slot, the charge waits outside the inventory. Save a scene if appropriate and wait for an explicit `release` choice. The choice survives a new chat. A bulky item frees two spaces, then the pending charge occupies one. Petty items cannot pay the charge. When all available slots already contain Fatigue there is no object to discard. This implementation caps Fatigue there, reports the limit on explicit exhaustion and allows recovery. Actions in the table require an active fighter outside combat. A pending loss can also be resolved at zero legacy health. Emergency treatment and explicit lifecycle decisions take priority.

## Time and recovery

The 2d6 clock still tracks its own effort penalty. Its missed meals additionally trigger hunger at the missed 12-hour boundary. For other causes the narrator records the unmet need explicitly. More than one full day of uninterrupted deprivation adds a slot of Fatigue at hour 25 and every 24 hours thereafter. Overlapping needs share one timer. Removing a single cause preserves other needs, including scars. For previously deprived API 8 heroes, the timer starts at migration.

Deprivation prevents HP, attribute and slot Fatigue recovery. A safe camp feeds the hero, satisfies sleep and resolves each pending scar 3 with a recorded roll. If nothing else prevents recovery the camp clears all slot Fatigue. A fully provisioned week of care also clears it. Short rests and legacy `rest` do not. Healing scar 11 cannot restore HP while the pack is full or another deprivation continues.

Read `result.detail.from_hour`, `to_hour` and `crossed_midnight` for camp. A watch started at 08:00 ends at 16:00 that day. Resolve any intervening activity before beginning a specifically requested night watch. The database never charges extra hours simply to match narration.

## Verification and source

Run `bash tests/parallel.sh` with PostgreSQL 18 tools. [Seven rollback test blocks](../tests/009_pack.sql) cover capacity, trade, deprivation, recovery, forced choices, transitions and replay. See the [development log](../DEVELOPMENT.md#current-continuation-checkpoint) for external verification and approvals.

Rules adapted from Yochai Gal, *Cairn 2e Player’s Guide*, v1.0.0 (April 2026), pp. 9, 16–17, 62, 66, 72, 74, 77 and 79. [Cairn 2e](https://cairnrpg.com/second-edition/) · [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). Adapted rules and translated material are shared under that license. Changes include the single purse, explicit need commands, saturation, the integrated clock, and the original economy. The source book and illustrations are excluded. Equipment charges, mounts, hirelings, transport, full backgrounds, magic and full exploration procedures remain outside this version.
