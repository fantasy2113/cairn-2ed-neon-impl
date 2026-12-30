# API 24 — Restricted play and world decisions

[Migration 024](../migrations/024_access.sql) builds on [API 23](engine-v23.md) and [API 22](engine-v22.md). The [development log](../DEVELOPMENT.md#current-continuation-checkpoint) identifies the installed database. This version assumes one trusted game group sharing the database.

## Installation and access

Install once on API 23 as the trusted schema administrator with permission to create roles, manage object ownership and change privileges. The migration creates two **cluster-wide NOLOGIN roles** and stops on a name collision. Check existing application grants and plan access before any deployment. It removes PUBLIC privileges on the Cairn schema, relations, sequences and existing routines. No login, password or membership is created. Existing privileged logins retain their independent rights.

| Identity | Scope |
| --- | --- |
| `cairn_player` | Select `instant_start`, `backgrounds` and `creation_market`. Execute `start_menu`, `turn`, `character_sheet`, `play_help`, `actions`, `preview`, `execute` and `cancel_quote`. No direct table writes, legacy commands, authoring functions or quote table reads. |
| `cairn_engine` | Non-login owner of the eight security-definer functions. Has explicit game DML and routine access. Keep it private. Temporary objects come last on the fixed search path. |
| Trusted administrator | World authoring, maintenance and compatibility interfaces. Never give these credentials to a restricted client. |

For a local permission check, run this from a development administrator connection.

```sql
BEGIN;
SET LOCAL ROLE cairn_player;
SELECT * FROM cairn.instant_start;
SELECT cairn.play_help('zugriff');
ROLLBACK;
```

Role switching from a privileged session is for testing. A real restricted client needs an independently provisioned login with only the intended access. Never expose a connection that can reset its role to an administrator. The role applies across the game database. Game IDs bind actions to a campaign and guard against mix-ups. They provide no per-user isolation.

## New game and character

Agree on the difficulty, title, scene and background. Set the psql variable `id` to a fresh `new_id` from the menu. Use the same ID throughout.

```sql
SELECT cairn.preview(:'id',-1,'abenteuer',
  '{"name":"Der Fährweg","background":11,"difficulty":"mittel","narration":"Nebel am Fluss."}');
```

Read and present the preview. Only after confirmation use `SELECT cairn.execute(:'id',-1,:'action_id');`. A refusal uses `cancel_quote`. Creation quotes have a proposed ID until confirmation. A lock on that ID prevents duplicate creation. The first execution rolls the character and stores the original result. `begin` and `start` are also available with an explicit difficulty. Existing campaigns require their actual version.

Use `actions(id,'character')` for current choices, including `choose`, `market`, `swap`, `finish`, recovery, succession and closure. Consult `character_sheet(id)` for the origin guide. Respect `turn.mandatory_action`. Use `story` for checks, saves, oracle and scenes. A scene requires `{"narration":"..."}`. It cannot confer goods or move the party. Use `choose_difficulty` only for an existing campaign without a level. The quoted choice records a versioned scene event preserving the current scene text.

## World registration and claims

The trusted author uses `warden_actions(id,'world')` to inspect input forms. Establish the fictional fact first. Use `warden_preview` followed by `warden_execute` only after agreement, or `warden_cancel` on refusal. A player cannot replace an open world decision. Like earlier versions, each active campaign has one current decision slot. Coordinate between clients before issuing a different offer.

```sql
-- Trusted author. The party is already at an established map location.
SELECT cairn.warden_preview(:'id', :version, 'loot_register',
  '{"key":"host_gift","coins":0,"supplies":1,"quantity":0,"narration":"Geschenk der Wirtin"}');
-- After confirmation, use the returned ID and original version.
SELECT cairn.warden_execute(:'id', :version, :'action_id');
```

The player reads the new turn and `actions(id,'quests')`. A registered local gift can now be claimed using `preview(id,version,'loot_claim','{"key":"host_gift"}')` and the usual confirmation flow. Inspect `reward`, `quest` when present, inventory, load and currency changes. A retry of a successful claim returns its receipt. A new claim against the same reward is rejected.

* The trusted author creates locations, links, NPCs, stock, lodging, encounters and quests. Register new goods with `pricing="guide"`. Existing tariffs and old receipts survive. There is no separate warm meal tariff.
* Record each actual milestone with `quest_step`. A registered `quest_offer` requires completion and, where applicable, the local giver before `quest_claim`. The player can abandon an active quest.
* Direct `take` is absent from both quote paths. An ordinary find or gift goes through registration. Magical finds, herbal preparation, missing animal statistics, traps and imposed hazards require an author. So do an attached trap in `delve` and an attitude change in `work`.
* The existing mechanical commands still validate such facts as prices, stock, positions, progression, charge counts and remaining capacity. Fictional predicates such as safe shelter, a fulfilled recharge condition or the presence of a prospective hireling still need a trusted narrator.

## Boundaries and verification

After execution use `result`, the canonical `receipt` and the latest `turn`. The player wrapper also returns `receipt_text`. Retry only the original campaign, version and ID after a timeout. Exactly-once replay applies to committed operations. A client with transaction control could roll back after seeing a roll or influence session randomness. To require fair rolls and verifiable consent, use a trusted client that presents exact terms, captures the player's confirmation and commits before returning the result. SQL cannot independently verify a conversation.

[Tests 024](../tests/024_access.sql) audit effective routine and relation privileges and compare the command policy with the actual dispatcher. Extend the policy, field rules, tests and privilege audit when adding a command. Revoke PUBLIC execution on future functions explicitly. Use [the cumulative Windows runner](../tests/local.ps1) against a dedicated installed database or [the Unix runner](../tests/parallel.sh) in its disposable cluster for incremental upgrades, lock timeout and concurrency.

Adapted from Yochai Gal, [Cairn Second Edition](https://cairnrpg.com/second-edition/). Adapted rules and translations are under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). The role and quote protocols are local additions.
