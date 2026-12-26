# cairn-2ed-neon-impl

## Chat RPG v0.6

A German-language chat RPG with PostgreSQL as the authoritative game state and ChatGPT as the narrator. This is an original prototype; it is **not** a faithful implementation of Cairn 2e. [Cairn](https://cairnrpg.com/second-edition/) by Yochai Gal is an inspiration for the lightweight tabletop genre. No Cairn rules text, illustrations, settings, character tables or adventures are included.

## Setup

For a new installation, apply migrations 001 through 006 in order, exactly once each, to the dedicated `cairn` schema (tested on Neon). The owner's Neon Main is already at 006; do not reapply. No extensions or application server required. Existing unrelated schemas are not touched. Run regression tests only on an isolated development or QA branch; see [QA guide](docs/qa-v06.md).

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
- At zero health, the character is incapacitated; use the v0.6 lifecycle API only after explicit player confirmation.

Read campaign snapshots via `cairn.campaign_context`; full history via `cairn.events`. Startup view returns rules and campaigns even when there are no saves.

## Status

Core v0.1: versioned state, command idempotency, logged dice, scene persistence, basic resource costs and oracle. The narrator adjudicates when a roll is needed and what is fictionally possible. These core mechanics are extended by versions 0.2–0.6 below; all six migrations are deployed on Neon Main. This is intended for single-user play via a trusted database connection; multi-user authorization is not implemented.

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

## QA status

The v0.6 cumulative upgrade from Main-shaped migration 001 to 006 and connected multi-call playthrough passed on an isolated Neon QA branch. See [QA evidence and reproduction](docs/qa-v06.md). Production Main was upgraded on 2026-12-26; read-only verification confirmed API 6, migrations 001–006, and zero campaigns and events at deployment. No QA data was copied. See the [development log](DEVELOPMENT.md) for deployment evidence. An [independent handoff check](DEVELOPMENT.md#independent-handoff-check-2026-12-26) passed all five criteria. Owner gameplay acceptance and balancing remain open.
