# cairn-2ed-neon-impl

## Chat RPG v0.25

[API 25](docs/engine-v25.md) supports direct German chat play through six PostgreSQL functions. The database supplies a question with binding terms, records a decision, fixes the dice for retries and returns the committed result. Opt in per game. Seven limited world templates cover a first village, a shop, a road, a quest, an earned milestone, a gift and an encounter. This protocol requires no separate application or self-hosted server. Connector isolation and actual ChatGPT behavior need separate verification.

[API 24](docs/engine-v24.md) adds restricted play, character creation, quests, registered rewards and separate world authoring. [API 23](docs/engine-v23.md) extends the [API 22](docs/engine-v22.md) confirmation protocol to combat, magic, travel, the party and downtime. Ask the database for local options, show the exact preview and execute the chosen quote only after the player agrees.

A German-language chat RPG with PostgreSQL as the authoritative game state and ChatGPT as the narrator. The game uses original mechanics. API 7 adds optional attribute saves adapted from [Cairn 2e](https://cairnrpg.com/second-edition/) by Yochai Gal. See [rules, scope and attribution](docs/engine-v07.md). API 8 adds [single-opponent combat and a compact German interface](docs/engine-v08.md). API 9 adds [slot inventory, Fatigue, deprivation and camp](docs/engine-v09.md) for heroes using the combat profile. API 10 integrates [spellbooks, scrolls and relics](docs/engine-v10.md) with inventory and combat. API 11 adds [resumable character creation](docs/engine-v11.md) with all 20 backgrounds. API 12 adds [dungeon turns, light, panic and traps](docs/engine-v12.md). API 13 adds [wilderness watches, weather and orientation](docs/engine-v13.md). API 14 adds [downtime projects, research, training and relationships](docs/engine-v14.md). API 15 adds [hirelings, animal companions and shared attacks](docs/engine-v15.md). API 16 adds [multiple opponents and group morale](docs/engine-v16.md). API 17 adds [background powers, timed effects and consumable gear](docs/engine-v17.md). API 18 adds [rule corrections, blast attacks and optional handbook prices](docs/engine-v18.md). API 19 adds [German Warden guidance and a persistent difficulty choice per campaign](docs/engine-v19.md). API 20 adds [guide corrections, forms, vows, vehicles, battle and split travel](docs/engine-v20.md). API 21 adds [short journeys, voluntary gifts and improved Warden guidance](docs/engine-v21.md). The earlier travel clock and market remain available.

## Setup

For a new local installation apply migrations 001 through 025 in order, exactly once each, to the dedicated `cairn` schema. On API 22 apply [023](migrations/023_decisions.sql) followed by [024](migrations/024_access.sql). Review [the role requirements](docs/engine-v24.md#installation-and-access) first. Migration 024 creates two cluster-wide NOLOGIN roles and revokes existing PUBLIC access in the schema. On API 24 apply [025](migrations/025_chat.sql) once as the administrator after reviewing the [chat role and migration requirements](docs/engine-v25.md#installation-and-access). It creates two more cluster-wide NOLOGIN roles. No extensions or application server are required. Check the [current deployment record](DEVELOPMENT.md#current-continuation-checkpoint) before choosing a database. APIs 22–25 were installed locally. Remote access and production migrations require separate authorization.

On Windows with the configured local PostgreSQL 18 database `cairn_dev`, run `pwsh -NoProfile -File tests/local.ps1` for the cumulative tests in a rollback transaction. For the separate commit and concurrency tests run `python tests/chat_sessions.py` with local database and role creation privileges. It creates and removes a disposable database and temporary role names. On Unix use `bash tests/parallel.sh` with PostgreSQL 18 tools for a fresh disposable cluster, incremental upgrades and concurrent clients.

## Chat runtime

For a verified API 25 chat connection start with `SELECT cairn.chat_start();`. The chat role uses [the six-call protocol](docs/engine-v25.md#direct-chat-play) exclusively. The following instructions cover the other profiles.

On API 8+ use the compact entry point. It gives the narrator German instructions, a fresh ID for a new campaign and a directory of open games. For an existing game, read `SELECT cairn.turn(id);` with the selected UUID.

```sql
SELECT * FROM cairn.instant_start;
```

On API 24 read `SELECT cairn.play_help('zugriff');`. Use the [restricted protocol](docs/engine-v24.md) for all game actions. Examples of direct commands below describe older or trusted interfaces. The full entry point remains available to administrators.

```sql
SELECT * FROM cairn.start_context;
```

With the owner's configured chat instructions, use `Cairn Start` or `Cairn spielen`. For an existing adventure use `Cairn fortsetzen` and optionally its title. The client needs Neon access and the routing instructions. Keep development fixtures separate.

On API 19+ use [the German Warden entry point](docs/engine-v19.md). The chat needs a one-time project instruction that points to the appropriate Neon database and requests the first query. Use `abenteuer` after confirming the difficulty.

On APIs 11–18 read `SELECT cairn.play_help('herkunft');` for a new game. Agree on the scene and a chosen or random background. Use `begin`, follow `turn.next` for choices, then confirm with `finish`. Read `cairn.character_sheet(id)` for the full character. The player chooses what to leave behind and whether to swap two scores.

### Original 2d6 path

Create a player character with three bonuses (each -1 to +2, sum 2), 6 health, 4 supplies, and an original opening scene.

```sql
SELECT cairn.create_campaign(
  '11111111-1111-4111-8111-111111111111',
  'The Lantern Road', 'Mara', 1, 0, 1, 'A storm approaches an old ferry.');
```

Example IDs only. Use fresh UUIDs for real campaigns and actions. Use the actual campaign version in every action; if the request times out, retry only the same UUID and payload.

```sql
SELECT cairn.act(
  '11111111-1111-4111-8111-111111111111', 0,
  '22222222-2222-4222-8222-222222222222',
  'check', 'Cross swollen river', 'finesse', 'health');
```

- **check:** 2d6 + vigor/finesse/insight. 10+: success, 7–9: partial, 6 or less: setback. Partial loses 1 of the declared resource, setback loses 2 (clamped to zero).
- **rest:** consumes 1 supply, restores up to 2 health. Only in a safe situation, determined in the fiction.
- **scene:** records newly established narrative state.
- **oracle:** a d6 gives six yes/no variants for open questions.
- At zero health, the character is incapacitated; use the v0.6 lifecycle API only after explicit player confirmation.

Read campaign snapshots via `cairn.campaign_context`; full history via `cairn.events`. Startup view returns rules and campaigns even when there are no saves.

## Status

The core supports versioned state, idempotent commands, logged dice, persistent scenes, basic resource costs and the oracle. The narrator adjudicates when a roll is needed and what is fictionally possible. The game assumes one trusted group. The optional `cairn_player` role limits writes to the quote interface. Trusted administrators retain legacy commands. Database checks bind execution to a quote. They cannot verify chat text or player consent.

## Development continuity

Development follows the [Dev Log Manifest](https://github.com/fantasy2113/dev-log-manifest/blob/main/README.md). Read [AGENTS.md](AGENTS.md) and the [current continuation checkpoint](DEVELOPMENT.md#current-continuation-checkpoint) before resuming development. Runtime play remains database-only.

## v0.2

Inventory, carrying capacity, and persistent encounter/withdrawal mechanics are implemented and tested on the development branch. See [engine v0.2](docs/engine-v02.md), [migration 002](migrations/002_inventory_encounters.sql), and [tests](tests/002_inventory_encounters.sql).

## v0.3

Persistent connected locations, travel, NPC locations and relationships, and quest progress/closure are implemented and tested on the development branch. See [engine v0.3](docs/engine-v03.md), [migration 003](migrations/003_world.sql), and [tests](tests/003_world.sql).

## v0.4

Coins, fixed-price local commerce, bounded supplies, one-time loot and predeclared quest rewards are implemented and tested on the development branch. See [engine v0.4](docs/engine-v04.md), [migration 004](migrations/004_economy.sql), and [tests](tests/004_economy.sql).

## v0.5

Persistent game clock, route duration, travel/rest time, ration pressure and fatigue penalties are implemented and tested on the development branch. See [engine v0.5](docs/engine-v05.md), [migration 005](migrations/005_time.sql), and [tests](tests/005_time.sql).

## v0.6

Explicit recovery, successor/retirement, archive and final campaign closure are implemented and tested on the development branch. See [engine v0.6](docs/engine-v06.md), [migration 006](migrations/006_lifecycle.sql), and [tests](tests/006_lifecycle.sql).

## v0.7

API 7 offers `cairn.d20_action` alongside the original `cairn.act` checks. It also corrects the reward list, campaign timestamps and validation of blank text. See [engine v0.7](docs/engine-v07.md), [migration 007](migrations/007_integrity.sql) and [tests](tests/007_integrity.sql). The status lines in earlier engine guides describe their respective development milestones.

## v0.8

The [play interface](docs/engine-v08.md) returns one current turn and a compact action result. Optional duels support hit protection, equipment, armor, initiative, counterattacks, morale, critical wounds and scars. See [migration 008](migrations/008_play.sql) and [tests](tests/008_play.sql). The original API 8 carry limit is superseded by API 9 for fighter profiles.

## v0.9

After `ready`, check `turn.pack`. The hero has ten slots including a six-slot backpack. Full inventory reduces HP to zero. A forced loss waits for player input and survives chat changes. `SELECT cairn.play_help('gepäck');` explains recovery, ration costs and time. See [engine v0.9](docs/engine-v09.md), [migration 009](migrations/009_pack.sql) and [tests](tests/009_pack.sql).

## v0.24

See [world decisions and restricted play](docs/engine-v24.md). A separate trusted author establishes stock, quests, milestones and one-time rewards. Use the actual player role to enforce the database boundary.

## v0.23

See [decisions, costs and rolls](docs/engine-v23.md). Check forced choices before normal actions. Distinguish available examples from open input forms and certain costs from roll-dependent outcomes.

## v0.22

Read [the API 22 guide](docs/engine-v22.md) or `SELECT cairn.play_help('aktionen');`. Check `turn.mandatory_action`. Use `actions`, `preview`, then `execute` after confirmation or `cancel_quote` on refusal. A quote never advances the game until execution. Check the updated turn before continuing.

## v0.21

Use the [API 21 guide](docs/engine-v21.md). New German help topics include `kurzweg`, `rationen`, `verband`, `silbermoos` and `zuwendung`. Follow the current turn when resuming an old adventure. Never apply an old failed request automatically.

## v0.20

Use the [API 20 guide](docs/engine-v20.md). Check `cairn.play_help('talente')` and the current hero's bonds after creation. The guide covers the nine audited discrepancies, party travel, Vald, the handbook market, new combat actions, training and the limits of automation. Keep exposure, timing and player decisions explicit.

## v0.19

Read `cairn.play_help('spielleiter')` and `cairn.play_help('schwierigkeit')`. Ask for Leicht, Mittel or Hart before a new adventure only when unspecified. Use `abenteuer` with the level in `difficulty` after the player agrees on title, scene and background. On resume follow `turn.warden` and `turn.next`. Only for a missing level use `cairn.choose_difficulty` after the player's choice. Levels guide narration. Keep all rolls and costs unchanged. See [engine v0.19](docs/engine-v19.md), [migration 019](migrations/019_warden.sql) and [tests](tests/019_warden.sql).

## v0.18

Use `cairn.play_help('fläche')` for blast and reload. For a new handbook offer select `pricing` = `guide` with player approval. Check the actual bundle and coins. For a transit pickup confirm the find on the same road. Automatic benefits never require a second roll. See [engine v0.18](docs/engine-v18.md), [migration 018](migrations/018_edges.sql) and [tests](tests/018_edges.sql).

## v0.17

Read `cairn.play_help('kräfte')`, `turn.passive`, `turn.powers` and `turn.needs_meal`. Confirm circumstances, current ownership, costs, doses and the intended target. Apply automatic results once. Use ride only on an established mount. See [engine v0.17](docs/engine-v17.md), [migration 017](migrations/017_powers.sql) and [tests](tests/017_powers.sql).

## v0.16

Use `cairn.play_help('gegner')` when `turn.foe.members` exists. Declare the hero's target, allied support and enemy targets before rolling. Read `attacks`, `morale`, `counters` and `final_foe`. Never roll a second enemy turn. See [engine v0.16](docs/engine-v16.md), [migration 016](migrations/016_groups.sql) and [tests](tests/016_groups.sql).

## v0.15

Use `SELECT cairn.play_help('gruppe');` and `turn.party`. Check daily wages, remaining hours, load and camp meals. Confirm costs with the player. Declare participants and counter target before a shared attack against one foe. After death the player may choose an available hireling to take over. See [engine v0.15](docs/engine-v15.md), [migration 015](migrations/015_party.sql) and [tests](tests/015_party.sql).

## v0.14

For safe activities between adventures use `SELECT cairn.play_help('zwischenzeit');`. A hero can research a question, train with a teacher, build ties or pursue a custom goal. Check `turn.downtime` for the pending step and `turn.learned` for training. Always ask before a payment, loss or WIL risk. See [engine v0.14](docs/engine-v14.md), [migration 014](migrations/014_downtime.sql) and [tests](tests/014_downtime.sql).

## v0.13

Use `SELECT cairn.play_help('wildnis');` for wilderness journeys. Start at an established point, plan connected legs and follow `turn.wild` and `turn.next` on resume. See [engine v0.13](docs/engine-v13.md), [migration 013](migrations/013_wilderness.sql) and [tests](tests/013_wilderness.sql).

## v0.12

Use `SELECT cairn.play_help('dungeon');` for dangerous sites. Movement, multi-turn searches, light, rest, six events, panic and traps share the regular character and inventory. Resume from `turn.dungeon` and `turn.next`. See [engine v0.12](docs/engine-v12.md), [migration 012](migrations/012_dungeon.sql) and [tests](tests/012_dungeon.sql).

## v0.11

Character creation covers 200 names, 240 background results, traits, age, bonds, omens, starting gear, magic and ration slots. For companion state on API 15 see the party guide. Some special powers need a narrator. See [engine v0.11](docs/engine-v11.md), [migration 011](migrations/011_creation.sql) and [tests](tests/011_creation.sql).

## v0.10

Read `SELECT cairn.play_help('magie');` on API 10. The German magic catalog has six spellbooks, two scrolls and eight relics. `turn.magic` lists individual possessions, charges and conditions. A cast resolves any declared WIL risk, item costs, Fatigue and the opponent's response together. The narrator establishes fictional effects. See [engine v0.10](docs/engine-v10.md), [migration 010](migrations/010_magic.sql) and [tests](tests/010_magic.sql).

## QA status

[Local API 23 and 24 verification](DEVELOPMENT.md#api-23-and-24-local-implementation-and-verification-2026-12-30) passed 198 blocks on API 23 and 206 on API 24, including a privilege audit. A separate local database verified a populated upgrade, lock timeout and concurrent replay.

### Historical 0.22 verification

[API 22 local verification](DEVELOPMENT.md#api-22-local-implementation-and-verification-2026-12-30) passed 184 blocks across 22 suites on PostgreSQL 18.7. A separate local database verified upgrade preservation and concurrent submission of a single quote.

### Historical 0.21 verification

[Version 0.21](DEVELOPMENT.md#api-21-development-and-main-deployment-2026-12-28) passed 168 blocks on development and a populated local upgrade. Main was upgraded in place with transactional data retention checks. A read-only check confirmed API 21, user-facing guidance and the existing campaign state.

### Historical 0.20 verification

The [0.20 Main installation](DEVELOPMENT.md#api-20-main-installation-2026-12-27) was verified after a fresh deployment. All 159 blocks passed on development. Main started with zero campaigns. The start command was tested through a read-only first turn.

### Historical 0.6 verification

The v0.6 cumulative upgrade from Main-shaped migration 001 to 006 and connected multi-call playthrough passed on an isolated Neon QA branch. See [QA evidence and reproduction](docs/qa-v06.md). Production Main was upgraded on 2026-12-26; read-only verification confirmed API 6, migrations 001–006, and zero campaigns and events at deployment. No QA data was copied. See the [development log](DEVELOPMENT.md) for deployment evidence. An [independent handoff check](DEVELOPMENT.md#independent-handoff-check-2026-12-26) passed all five criteria. Owner gameplay acceptance and balancing remain open.
