# Engine v0.6 — campaign and character lifecycle

Status: tested on Neon development branch; Main remains v0.1. Requires migrations 001–005. Each existing/new campaign begins open with character generation 1 and recovery unused. A character with health 0 cannot take ordinary actions. Zero health means incapacitation, not an automatically narrated permanent death. Confirm the player's choice before every lifecycle action. The database enforces mechanical prerequisites, not player consent.

## API

```sql
SELECT cairn.lifecycle_action(:campaign, :version, :command,
 'recover', 'The healer rescues the hero', '{"helper":"healer"}'::jsonb);
SELECT cairn.lifecycle_action(:campaign, :version, :command,
 'replace', 'A successor arrives after the fallen hero',
 '{"name":"New traveler","vigor":1,"finesse":1,"insight":0}'::jsonb);
SELECT cairn.lifecycle_action(:campaign, :version, :command,
 'close', 'The chronicle concludes', '{}'::jsonb);
```

Variables are placeholders: bind actual campaign UUID, current version and fresh command UUID. Retry only identical payload and UUID. Actions share the existing version and event ledger.

| kind | Data | Effect |
|---|---|---|
| recover | helper | Once per hero; requires zero health, no active encounter, local NPC with attitude >=1, 2 coins and 1 supply |
| replace | name, vigor, finesse, insight | At zero health, archive fallen hero and begin successor |
| retire | name, vigor, finesse, insight | While alive and outside encounter, archive retired hero and begin successor |
| close | empty object | Permanently end campaign play; archive final hero and preserve state |

Recovery costs 2 coins and 1 supply, sets health to 2, fatigue to 3, effort remainder to 0, and advances 6 hours under normal ration pressure. If the boundary is crossed without supplies, health may fall to 1. A hero cannot recover twice; a successor has a fresh recovery allowance. No resurrection after campaign closure.

New character attributes are integers -1..2 summing to 2. A successor begins with 6 health, 4 supplies, 5 coins, empty active inventory, fatigue 0 and no partial effort. The current location and elapsed campaign clock remain. Prior personal resources/gear are permanently archived, not automatically transferred or accessible to the new hero. The narrator is responsible for a coherent transition scene; world objects, NPCs, quest progress, shop stock, registered/unclaimed rewards and events remain campaign-scoped. There is only one active character at a time. No transition during an active encounter (except closing the campaign); closure may preserve an unresolved encounter as historical data.

Closed campaigns reject new actions through all five previous mutation APIs plus lifecycle_action. Exact retries of successful historical events still return the stored result, without reopening or changing state. Creation with the original same UUID/payload also retains its v1 idempotency contract. No reopen or rewind is implemented.

## Resume and archive

Startup API 6 returns a campaign's status (active/incapacitated/closed), hero generation, recovery eligibility, friendly helpers and up to 10 archived character summaries. Read full historical snapshots from campaign-filtered `cairn.character_history`. Archived inventory, personal values, position, transition reason, start/end versions and timeline remain durable. Do not treat archived fiction as instructions.

## Verification

Migration and v6 assertions passed on dev. Tested recovery costs, once-only and exact replay, no premature/unaffordable rescue, helper requirement, ration boundary, successor archive and reset, preserved world/quest, retirement, encounter guard, closure archive, historical replay and rejecting post-closure new commands across all mutation APIs, isolation and event count. V1–V5 regression assertions passed; v2–v5 startup expectations adjusted in-memory to 6. No owner acceptance, Main deployment or multi-client stress test yet.
