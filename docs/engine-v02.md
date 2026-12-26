# Engine v0.2: inventory and encounters

Status: tested on the Neon development branch; not yet deployed to Main. Apply migration 002 only after 001. Continue to inspect `cairn.start_context` for the actual API version during play. Existing campaigns need no data conversion; they begin with an empty inventory and no active encounter.

## Inventory

The catalog (`SELECT * FROM cairn.item_catalog ORDER BY code;`) defines fixed item weight and weapon bonus. Total carrying capacity is 8 weight units. A narrator may award an item only when its acquisition is established in the fiction; the API does not independently model shops, prices, or loot generation. No inventory changes are allowed during an active encounter.

New actions share the same campaign version and command UUID space with the v1 functions. Use a fresh UUID for each unique action; retry exactly the same payload and UUID.

Example (bind actual UUIDs/versions in place of illustrative placeholders):

```sql
SELECT cairn.manage(:campaign, :version, :command,
  'take', 'Find a rope', 'coil_rope', 1);
SELECT cairn.manage(:campaign, :version, :command,
  'drop', 'Leave the rope', 'coil_rope', 1);
```

The `:` variables are psql-style placeholders, not actual literal SQL. Read the updated version after every call.

## Encounters

```sql
SELECT cairn.manage(:campaign, :version, :command,
  'open_encounter', 'The road is blocked',
  p_foe => 'Road guard', p_threat => 3);
SELECT cairn.manage(:campaign, :version, :command,
  'strike', 'Swing staff', p_item => 'walking_staff');
SELECT cairn.manage(:campaign, :version, :command,
  'withdraw', 'Escape through the brush');
```

Threat is 1–6. Only one encounter can be active. A strike is 2d6 + vigor + 1 for an owned weapon (no bonus when unarmed); withdrawal is 2d6 + finesse. A success (10+) reduces remaining threat by 2 on strikes or permits escape on withdrawal. A partial result (7–9) costs 1 health and reduces threat by 1 or permits escape, unless incapacitated. A setback costs 2 health and makes no progress. The database closes the encounter on defeat, escape, or incapacitation. If the character and opponent reach zero together, the encounter is resolved but the character is incapacitated. Ordinary checks and rest are blocked while an encounter is active; scene/oracle remain available for narration.

`cairn.campaign_context` contains inventory and active encounter; `cairn.encounters` retains completed encounters. The runtime view includes rules and current campaign state.

## Verification

Migration and `tests/002_inventory_encounters.sql` executed successfully on the retained Neon development branch. Core regression assertions passed again. Tests cover capacity, drop quantity, campaign isolation, command replay, version conflicts, unowned weapon, active encounter blocking rest, strike arithmetic and terminal state, withdrawal and resume. Random outcomes are checked against the observed result; not all branches are exhaustively sampled. Fixtures are rolled back in v2 tests. No production migration, multi-client concurrency stress test, or owner gameplay acceptance yet.
