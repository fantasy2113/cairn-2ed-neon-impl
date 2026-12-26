# API 10 · Magic in the chat game

[Migration 010](../migrations/010_magic.sql) extends API 9. Development runs API 10. Neon Main still runs API 6. This is a trusted, single-owner chat game. No changes to migrations 001–009 are needed.

## Entry point

> Leite das Abenteuer auf Deutsch. Nutze ausschließlich Neon. Lies zuerst `SELECT * FROM cairn.instant_start;`. Frage mich, welches Abenteuer wir spielen. Zeige mir bei einer neuen Figur vor `ready` die Werte und biete mir den Tausch an. Lies vor Magie `SELECT cairn.play_help('magie');`. Prüfe meine Ausrüstung und nenne das Risiko vor der Probe. Übernimm die Folgen aus der Datenbank. Wenn Platz fehlt, entscheide ich, was ich aufgebe.

Use the [API 8 startup and retry protocol](engine-v08.md) and [API 9 load rules](engine-v09.md). The primary interface is `cairn.play(id,version,kind,text,data)`. On a timeout repeat the exact request. An identical request returns its original result plus the current turn. On a version conflict read `cairn.turn(id)` again. The direct-UUID API for the five magic commands is `cairn.combat_action`. Forced losses use `release` through play or pack_action.

## A spellbook, a scroll and a relic

```sql
SELECT cairn.play_help('magie');
SELECT cairn.play_help('fund');
SELECT code,form,name,effect,slots,max_charges,recharge,page
FROM cairn.magic_catalog ORDER BY form,name;
```

Record only established finds. The catalog holds six books, two scrolls and eight relics from the supplied guide. A `code` selects a template. A `key` identifies an individual item for the current hero and remains unique across losses, consumption and destruction. Use a lowercase letter followed by up to 39 lowercase letters, digits or underscores. Two copies of a relic receive distinct keys. Their charges are independent.

| Kind | Example data | Effect |
|---|---|---|
| `magic_find` | `{"key":"dorn","code":"thicket"}` | Acquire the spellbook once the fictional find is established. |
| `cast` | `{"key":"dorn","aloud":true,"stow":true,"enhance":true}` | With time and safety, stow held weapons and shield, read aloud and enhance the effect. One Fatigue. |
| `magic_find` | `{"key":"auge","code":"arcane_eye"}` | Acquire the petty scroll. |
| `cast` | `{"key":"auge","aloud":true}` | Use and consume the scroll. No base Fatigue. |
| `magic_find` | `{"key":"wind","code":"breeze_knot"}` | Acquire a three-charge relic. |
| `cast` | `{"key":"wind"}` | Use one charge to call a strong breeze. No Fatigue. |
| `recharge` | `{"key":"wind","fulfilled":true}` | Restore all charges after tying it to a mast in a storm. Record the evidence in the action text. |
| `magic_drop` or `magic_pickup` | `{"key":"wind"}` | Set down or retrieve the same item, preserving charges. |

The narrator confirms the location and continued availability of dropped objects. A drop before the first map placement is assigned to the starting location on placement. A different mapped location blocks retrieval. Items do not transfer to a successor. Closed campaigns reject all new actions.

For a custom object omit `code` and supply `key`, `form`, `name` and `effect`. A book has one spell and costs one slot. A scroll costs zero. A relic accepts `slots` from zero to two, default one. Optional `charges` from 1 to 99 set its maximum. Omit charges for unlimited use. Omitting `recharge` means a finite relic cannot be restored. All held magic and its fictional restrictions appear in `turn.magic`. The item slot subtotal includes magic. `turn.pack.magic_slots` is the part attributable to magic.

## Casting and danger

- Books and scrolls require two free hands and audible reading. Use `stow:true` only if putting away hand gear is possible and chosen. Worn body armor and helmet remain. Losing the shield immediately changes defense. The next attack with empty hands may use `{"draw":{"weapon":"sword","shield":"shield"}}` to draw owned equipment as part of the attack.
- `enhance:true` asserts sufficient time and safety. The narrator describes the greater impact. The database rejects enhancement in combat or declared danger. Any meaningful preparation time is recorded separately before the cast.
- In combat, during deprivation or with `danger:true`, explicitly choose `risk` for books and scrolls. A Warden can choose `none` for no save. Otherwise announce the consequence before the command. Roll once against current WIL. A natural 1 passes and 20 fails. A failed save adds an ill effect. The intended spell still works.
- `fatigue` adds one extra Fatigue. `destroy` breaks the book. `injury` requires `hurt_die` set to 4, 6, 8, 10 or 12 and resolves a normal hit against current armor, HP and STR. `story` records the predeclared fictional consequence in the action text. Persist resulting facts via `scene`. Avoid recording any mechanical consequence twice.
- A duel cast uses one action. It includes the counter if both actors can still act. For a justified effect the narrator may declare `response:"impaired"` or `response:"blocked"` before casting. The Death Whistle tests WIL for each hearing duelist, including the caster. A failed save forces flight. Established protection may be signaled by `ears_covered:true` for the hero or `foe_deaf:true` for the foe. Other listeners and actual movement remain fictional.
- The new load applies before any backlash injury or counter. At ten occupied slots HP falls to zero without a scar. If the inventory is already full, fatigue waits outside it. Check `turn.pack.pending_count` and ask the player. A loss uses `release {"item":"tent"}` or `release {"magic":"dorn"}`. One bulky item can free two places. Recheck after each choice. A release costs no additional enemy turn. Urgent wounds take priority. All-Fatigue saturation still uses the [API 9 cap](engine-v09.md).

## Scope and evidence

The narrator verifies actual spellbook restrictions, vows, terrain, witnesses, safe preparation and recharge conditions. For example, the vines around Thicket must be removed before each use. The engine cannot infer those facts from prose. It records descriptive effects. Environment and background-specific powers still depend on the narrator. A magical find has no automatic shop or quest price. The catalog is a selection of objects from the supplied Player’s Guide. Background generation, group combat and complete exploration procedures remain open.

Run `bash tests/parallel.sh` with PostgreSQL 18 tools. [Seven rollback blocks](../tests/010_magic.sql) cover ownership, charge isolation, capacity, casting, counters, forced choices, recovery of dropped items and replay. See the [development log](../DEVELOPMENT.md#current-continuation-checkpoint) for live verification.

Adapted from Yochai Gal, *Cairn 2e Player’s Guide*, v1.0.0 (April 2026), pp. 9, 25, 27, 29, 31, 35, 40, 43, 45, 47, 51, 53, 57, 62–67. [Cairn 2e](https://cairnrpg.com/second-edition/) · [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). Translated and adapted descriptions and rules are shared under that same license. Adaptations include explicit risk choices, the injury die, automatic counters, drawing hand gear, location tracking and full recharging. The source book and artwork are excluded.
