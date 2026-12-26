# cairn-2ed-neon-impl

## Chat RPG prototype v0.1

A German-language chat RPG with PostgreSQL as the authoritative game state and ChatGPT as the narrator. This is an original prototype; it is **not** a faithful implementation of Cairn 2e. [Cairn](https://cairnrpg.com/second-edition/) by Yochai Gal is an inspiration for the lightweight tabletop genre. No Cairn rules text, illustrations, settings, character tables or adventures are included.

## Setup

Apply `migrations/001_core.sql` once to a dedicated PostgreSQL schema (tested on Neon). No extensions or application server required. Existing schemas are not touched. On an isolated development branch run `tests/001_core.sql` (fixtures roll back).

## Chat runtime

```sql
SELECT * FROM cairn.start_context;
```

Ask which campaign to resume, or create a new one. Create a player character with three bonuses (each -1 to +2, sum 2), 6 health, 4 supplies, and an original opening scene.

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
- At zero health, the character is incapacitated and further actions are blocked.

Read campaign snapshots via `cairn.campaign_context`; full history via `cairn.events`. Startup view returns rules and campaigns even when there are no saves.

## Status

Core v0.1: versioned state, command idempotency, logged dice, scene persistence, basic resource costs and oracle. The narrator adjudicates when a roll is needed and what is fictionally possible. Structured inventory, encounters, combat, NPCs, quest and map storage, recovery/end-of-campaign workflow are not yet implemented. This is intended for single-user play via a trusted database connection; multi-user authorization is not implemented.

## Development continuity

Development follows the [Dev Log Manifest](https://github.com/fantasy2113/dev-log-manifest/blob/main/README.md). Read [AGENTS.md](AGENTS.md) and the [current continuation checkpoint](DEVELOPMENT.md#current-continuation-checkpoint) before resuming development. Runtime play remains database-only.

## v0.2 candidate

Inventory, carrying capacity, and persistent encounter/withdrawal mechanics are implemented and tested on the development branch. Main remains v0.1 until migration 002 is authorized. See [engine v0.2](docs/engine-v02.md), [migration 002](migrations/002_inventory_encounters.sql), and [tests](tests/002_inventory_encounters.sql).

## v0.3 candidate

Persistent connected locations, travel, NPC locations and relationships, and quest progress/closure are implemented and tested on the development branch. Main remains v0.1; migrations 002 and 003 require deployment authorization. See [engine v0.3](docs/engine-v03.md), [migration 003](migrations/003_world.sql), and [tests](tests/003_world.sql).

## v0.4 candidate

Coins, fixed-price local commerce, bounded supplies, one-time loot and predeclared quest rewards are implemented and tested on the development branch. Main remains v0.1; migrations 002–004 await deployment authorization. See [engine v0.4](docs/engine-v04.md), [migration 004](migrations/004_economy.sql), and [tests](tests/004_economy.sql).

## v0.5 candidate

Persistent game clock, route duration, travel/rest time, ration pressure and fatigue penalties are implemented and tested on the development branch. Main remains v0.1; migrations 002–005 await deployment authorization. See [engine v0.5](docs/engine-v05.md), [migration 005](migrations/005_time.sql), and [tests](tests/005_time.sql).

## v0.6 candidate

Explicit recovery, successor/retirement, archive and final campaign closure are implemented and tested on the development branch. Main remains v0.1; migrations 002–006 await deployment authorization. See [engine v0.6](docs/engine-v06.md), [migration 006](migrations/006_lifecycle.sql), and [tests](tests/006_lifecycle.sql).

## QA status

The v0.6 cumulative upgrade from Main-shaped migration 001 to 006 and connected multi-call playthrough passed on an isolated Neon QA branch. See [QA evidence and reproduction](docs/qa-v06.md). Main remains v0.1 until the owner authorizes deployment.
