# API 7 · Optional d20 saves and integrity fixes

Migration [007](../migrations/007_integrity.sql) extends API 6. The existing bonuses, 2d6 checks, combat, inventory and health rules remain available. Campaigns begin without d20 scores. The current character can opt in at any time outside an encounter while active.

## Using saves

Read `cairn.start_context` and the current campaign version before acting. Choose either a 2d6 check or a d20 save before resolving a risk. For a d20 save the narrator states the threatened consequence and the relevant attribute. In a joint effort or contest the character facing the greatest risk makes the save.

Use the same command and version contract as other actions. The following examples use placeholders. Bind the latest version and a new command UUID each time. Retry a request only with exactly the original arguments.

```sql
SELECT cairn.d20_action(:campaign, :version, :command,
  'roll', 'Attribute auswürfeln', '{}');

SELECT cairn.d20_action(:campaign, :version, :command,
  'swap', 'Stärke und Geschick tauschen', '{"first":"str","second":"dex"}');

SELECT cairn.d20_action(:campaign, :version, :command,
  'save', 'Lautlos vorbeischleichen. Bei Misserfolg hört die Wache dich.',
  '{"attribute":"dex"}');
```

- **roll** generates three separate 3d6 sums in STR, DEX, WIL order. The returned `dice` object records all nine faces. The campaign and hero generation identify a single profile. Do not replace or convert the original bonus fields.
- **swap** exchanges any two distinct scores once before the first save. Skip this command if the player keeps the initial assignment. Read `d20.can_swap` for current eligibility.
- **save** takes only an attribute key, one of `str`, `dex` or `wil`. PostgreSQL reads the target and rolls a single d20. A natural 1 succeeds and a natural 20 fails. Other rolls succeed at or below the target. Read `target`, `dice[0]` and `outcome` (success or failure). The first save ends the swap option.

There is no partial result, automatic charge or fatigue modifier for a save. Apply the announced consequence through the appropriate public actions. Record the resulting fiction with a scene. Never roll twice for the same risk. During combat the current encounter rules still apply. Incapacitated characters and closed campaigns reject new d20 actions.

The current profile appears as `d20` in both resume views. A successor starts with no profile. Earlier profiles remain in `cairn.save_attributes` under the original generation. Replaying a historical command returns its stored result even after succession or closure.

## Corrected behavior

- `economy.claimable` lists up to 20 currently collectible bundles in creation order. Location, quest completion, lifecycle, encounter, coins, supplies and weight are checked before the limit. Each reward is evaluated separately against current balances. Read again after claiming. The unclaimed count still includes unavailable rewards.
- Versioned mutations stamp a campaign once after locking it. A new event uses that exact timestamp. Timestamps increase within a campaign even when a transaction began earlier. Existing timestamps remain unchanged. Version order is authoritative.
- The event insert checks all new command strings, including fields in the data object. Whitespace, control characters and common invisible separators alone are rejected. Validation runs in the same statement as the action, so failures roll back every effect. Existing command replays and multiline text are preserved.

## Verification

Run `bash tests/parallel.sh` as a regular user with PostgreSQL 18 tools on PATH. It starts a disposable cluster on a private Unix socket, runs the original tests at their respective versions, checks the earlier groups on API 7 with only the startup version expectation adjusted, exercises two sessions and removes the temporary cluster. The [API 7 tests](../tests/007_integrity.sql) also run as two standalone DO blocks with fixture rollback on an isolated API 7 development database.

## Attribution and scope

The optional attribute generation, exchange and saves adapt Yochai Gal's *Cairn 2e Player’s Guide*, version 1.0.0 (April 2026), pages 9 and 62. The source text is available under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). See [character creation](https://cairnrpg.com/second-edition/players-guide/character-creation/) and [core rules](https://cairnrpg.com/second-edition/players-guide/core-rules/).

Changes include the optional use alongside the original engine, persistent per-character rolls, timing of the swap and integration with encounter and lifecycle restrictions. Adapted rules material is shared under the same [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) license. The guide, its artwork and its tables are not bundled. This update covers the save subsystem only.
