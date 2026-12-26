# API 11 · Character creation

[Migration 011](../migrations/011_creation.sql) extends API 10. PostgreSQL records the draft and rolls once per character generation. The owner uses a trusted connection and a German-speaking narrator. The development log records which branch runs this migration. Use the database alone during play.

## A new game

> Lass mich einen Hintergrund wählen oder mit einem W20 auswürfeln. Zeige mir meine Werte, beide Geschichten, alle Bindungen und mein Gepäck. Frage mich nach offenen Entscheidungen und biete mir den einmaligen Tausch zweier Attribute an. Bestätige die Figur erst, wenn ich zustimme.

Start with these reads. Use the fresh UUID from the first read only after the player asks for a new campaign.

```sql
SELECT * FROM cairn.instant_start;
SELECT cairn.play_help('herkunft');
SELECT id,de,name,intro FROM cairn.backgrounds ORDER BY id;
```

For example, the following player chose a Fieldwarden, then rat repellent, no swap and the name Seed. Substitute the actual UUID, scene and returned version each time. These are separate decisions. Stop at every choice.

```sql
SELECT cairn.play('NEW_ID',-1,'begin','Am Waldrand liegt ein verlassener Hof.',
                  '{"name":"Das leere Feld","background":6}');
SELECT cairn.turn('ID');
SELECT cairn.play('ID',2,'choose','Das Mittel vertreibt Ratten.',
                  '{"index":1,"answer":"Ratten"}');
```

Read `turn.next` and `turn.origin`. Check the load and wait for confirmation. If the kit fits and the player accepts the load, this example continues as follows.

```sql
SELECT cairn.play('ID',3,'finish','Seed bricht auf.','{"hero":"Seed"}');
SELECT cairn.character_sheet('ID');
SELECT cairn.play('ID',4,'equip','Seed zieht die Handaxt.',
                  '{"body":"brigandine","weapon":"kit_handaxt"}');
```

Use the [API 8 replay protocol](engine-v08.md). A timeout calls for the exact same request. A stale version calls for another read. The result belongs to the original action and the returned turn reflects the current state. `begin` atomically creates version 0, rolls attributes at 1 and saves the origin at 2. `background` accepts a number from 1 to 20 or the string `random` for one d20. Optional `hero` sets an initial name. The ten printed names are suggestions. Custom names are allowed.

## Decisions and persistence

- Each background has two d6 tables. The database rolls STR, DEX and WIL separately with 3d6, HP with 1d6, money with 3d6, each of eight traits with 1d10 and age with 2d20+10. It stores both stories, the bond roll and any bonuses, including second bonds, extra HP, money and rations. The two bond rolls are independent.
- In this single-hero game the default is `youngest:true`. Specify `false` at creation to skip a public omen. A Foundling always receives one private omen. A Mountebank with first-table result 3 receives an additional private omen. Private means the narrator only tells the owner. There is no separate database viewer role.
- `turn.origin.pending` and `open_games[].creating` identify drafts. On resumption use `turn(id)`. The first unanswered question takes the next one-based index. Answers are short free text. The narrator checks that each answer makes sense. A single optional `swap {"first":"str","second":"dex"}` is available before confirmation. `scene` remains available. Normal play is blocked during creation, including through direct action calls. Closure or retirement still requires explicit player authorization.
- For a Kettlewright with first-table result 2, spend exactly 20 gp on gear. For a Rill Runner with second-table result 3, choose one piece worth at most 20 gp. Read `SELECT * FROM cairn.creation_market;` and send `market {"items":["tent"]}` only when chosen. A gift leaves the purse intact. The engine allows up to ten copies of each item.
- The kit shows one index per physical item. `slots` includes rations and the purse. If necessary use a player-approved `finish {"hero":"Seed","leave":[1,4]}`. Leaving equipment means it is absent from the starting inventory. It creates no retrievable cache. A swallowed spirit, cursed sapphire and bound pipe cannot be left behind. Exactly ten slots sets current HP to zero without a scar. Maximum HP stays as rolled. Higher loads require another decision.
- `finish` seals the attribute swap and grants the kit, gold, supplies, backpack, HP and combat profile once. A weapon or armor must be equipped to take effect. Use `bracers` for iron bracers alongside body armor. Standard magic items have individual keys in `turn.magic` and use the [casting rules](engine-v10.md). Read the current inventory and fighter for live values. The character sheet keeps the original rolls, kit, decisions and omissions under `origin`.
- For a fresh successor use `roll`, then `origin {"background":"random"}`. The latter also works immediately after the previous `start` shortcut. A played or combat-ready character cannot claim starting possessions. Original generations remain in `cairn.character_origins`. Legacy games retain the optional quick path through `start` and `ready`. Existing saves are left intact. The direct UUID interface for origin, choose, market and finish is `cairn.origin_action`.

## Load and limits

A confirmed hero with an origin carries three uses of rations in one slot. Four to six use two slots. Zero uses no slot. The [API 9 load](engine-v09.md) includes those slots in the item subtotal, trade checks and eligible rewards. With pending Fatigue, `release {"item":"rations"}` discards the smallest bundle that frees one slot. Show the number first. All losses require player consent. A legacy fighter keeps separate supplies.

The Warden interprets companions, horse and cart capacity, special conditions, alternative forms, vows and ongoing background powers. Ordinary item uses on the sheet describe starting quantities. Record their consumption and fictional effects in scenes. The engine does not yet apply every exception to standard automatic costs, damage, death or recovery. Examples include food exemptions, the spirit's daily absorption, involuntary transformations, the Blood Pail and the Pain Band. The existing clock, prices outside the creation market and single-opponent combat still apply. The 2d6 mode remains available. Use a single resolution method per risk.

## Verification and credits

Run `bash tests/parallel.sh` with PostgreSQL 18 tools. [Seven rollback blocks](../tests/011_creation.sql) check all 720 pairs of background results, item references, every playable background, market grants, retries, draft guards, succession, full packs and rations. The [development log](../DEVELOPMENT.md#current-continuation-checkpoint) records additional checks and remaining gaps.

Adapted from Yochai Gal, *Cairn 2e Player’s Guide*, v1.0.0 (April 2026), pp. 8–17, 20–59, 62–67, supplied by the owner. [Cairn 2e](https://cairnrpg.com/second-edition/) · [Second-edition sources](https://github.com/yochaigal/cairn/tree/main/second-edition) · [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). The German translations, condensed descriptions, character tables and adapted rules are shared under the same license. Adaptations include the solo omen default, free names, explicit confirmation and inventory decisions, grouped supplies and the item stack limit. The book and illustrations are excluded.
