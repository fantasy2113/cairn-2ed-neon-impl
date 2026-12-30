# API 22 — Confirmed actions for food, trade and inventory

[Migration 022](../migrations/022_actions.sql) extends [API 21](engine-v21.md) in place. Check the [deployment record](../DEVELOPMENT.md#current-continuation-checkpoint) for the intended database. Verify that `SELECT * FROM cairn.instant_start;` reports API 22. Read `SELECT cairn.play_help('aktionen');` for the German instructions.

## From a request to a receipt

When a player asks for food, first distinguish buying provisions, eating a carried meal and paying for a room with board. Ask which they mean if the choice matters. Discover local options before quoting prices. Show the player the database's German question, costs and warnings. Wait for a decision.

The examples use psql variables. Set `id` to an existing campaign UUID. Here Ada is an established local merchant selling guide provisions. Use the actual version, merchant and data returned by your game.

```sql
SELECT cairn.turn(:'id');
SELECT cairn.actions(:'id', 'food');
```

1. Check `turn.mandatory_action`. A value such as `combat`, `resolve` or `wild_event` takes priority. Follow `turn.next`. For `release`, ask for the player's choice from `actions(id, 'inventory')`. Recheck after each loss. When no decision is pending, `mandatory_action` is null.
2. Read `turn.action_categories` for the relevant lookups. A category such as `trade` means a lookup is possible. It does not imply a shop exists. In the lookup result, use an entry from `available`. Check blocked options for a reason. A failed database call leaves availability unknown.
3. Use the chosen `option` and `data`. Preview the exact quantity. This step stores quote metadata. It spends no resources or game time, makes no game rolls and creates no campaign event.

```sql
-- Example only. The lookup returned version 7 and Ada's offer.
SELECT cairn.preview(:'id', 7, 'buy',
  '{"npc":"ada","product":"supplies","quantity":1}'::jsonb);
```

For `allowed: true`, keep the returned `action_id` (UUID text) and version. Inspect `description`, `offer` when present, `changes` and `warnings`. With 14 gold, no supplies, six occupied slots and four guide packs in stock, a town purchase adds three meals for 10 gold. The hero would have 4 gold and seven occupied slots, and the shop would have three packs. No time passes in this example. If the player heard an offer of a single meal for 3 gold, correct the discrepancy and ask again.

Set `action_id` to the exact returned value. Issue only the statement matching the player's decision.

| Decision | SQL |
| --- | --- |
| Accept the displayed terms | `SELECT cairn.execute(:'id', 7, :'action_id');` |
| Decline the offer | `SELECT cairn.cancel_quote(:'id', :'action_id');` |
| Change any term | Cancel the old quote, request a fresh preview and ask again. |

On success check `ok`, narrate the actual `result`, retain the accepted `receipt` and use the latest `turn`. The engine rechecks the quote under the campaign lock and records the action once. After a timeout, retry **the same campaign, original version and ID**. An already committed request returns its original result even after later turns. Compare `result.version` with `turn.version` before deciding what remains to be done.

Each campaign has one current quote. Repeating an identical preview returns the same ID and expiry. A different valid preview cancels its predecessor. An unexecuted quote expires after 30 minutes of wall time, independent of the game clock. A later campaign version or changed terms can invalidate it earlier. A refusal, expiry or stale quote cannot authorize a new purchase. On rejection check `code` and `reason`, refresh the turn and present valid alternatives. Never replace a failed offer with a free pickup, a reward or a direct purchase.

## Food and trade

Use `food` to find provisions, hunger relief and established rooms. Use `trade` for local purchases and sales. The lookup checks all local offers, including products beyond the first 30 entries in the older economy summary. Existing offers retain their tariff.

| Option | Data | Effect |
| --- | --- | --- |
| `buy` or `sell` | `{"npc":"ada","product":"supplies","quantity":1}` | One guide pack contains three meals and costs 10 gold. A legacy unit contains one meal and costs 2. Resale pays 5 or 1 gold respectively. |
| `relieve` | `{"need":"food"}` | Spend one carried meal to clear recorded hunger. Buying provisions alone leaves that need in place. |
| `camp` | `{"npc":"ada","room":"room","safe_rest":true}` | Spend eight hours at a safe local inn. The hero's food is included. |

Trade quantity counts whole stock units, from 1 to 8. Only send `npc`, `product` and `quantity`. The merchant determines `pricing`, `units_per_pack` and `unit_price`. Check `total_gold` and the resulting load. A purchase can free a purse slot by bringing the balance below 100 gold. Filling the tenth slot sets HP to zero.

At a wilderness stop a provision purchase spends a full eight-hour watch and queues an event. Review nightfall, missed sleep, Fatigue, expiring contracts, loss of a foraged meal and possible forced losses before confirming. Resolve the actual event after execution. Never add a second watch.

The load calculation respects the hero profile. With an origin, each started bundle of up to three meals takes one slot. A fighter created through the older `start` and `ready` path has a separate supply balance without ration slots. Earlier games without a fighter use weight.

### Establishing a room

The Warden first establishes a local host and an available room in the fiction. Outside danger use `SELECT cairn.lodging_offer(:'id', :version, 'ada', 'room', true);` to open that service. Use `false` to close it. Each change records a world event and advances the version. Read the returned turn before discovery. Moving the host away makes the room unavailable. Registering a room spends no player gold. For merchant stock see [the market guide](engine-v20.md#market-and-vehicles).

A single room costs 10 gold. A `private` room costs 35 and can include up to three hirelings. When eligible companions are present, agree on every recipient and include `feed` explicitly. A `CHOOSE_FEED` response identifies the choice still needed. For example, `{"npc":"ada","room":"private","safe_rest":true,"feed":["board:ida","stable:pony"]}` costs 40 gold. A stable adds 5 gold per mount. Plain keys spend carried meals and `fodder:pony` spends a use of animal feed. Use `[]` only after a deliberate choice to skip feeding the group. Review warnings for omitted companions.

## Inventory

Read `actions(id, 'inventory')` alongside `turn.pack`. Select the exact proposed changes and review the resulting free capacity. The following examples show the shape of the data. Actual choices depend on the hero and current gear.

| Option | Example data | Check before confirming |
| --- | --- | --- |
| `equip` | `{"weapon":"sword","shield":"shield"}` | Provide the complete resulting loadout. Omitted pieces are taken off. |
| `backpack` | `{"worn":false}` | Removing the pack leaves four slots. |
| `power` (alias `use`) | `{"key":"bandages"}` | Review remaining uses, any target, Fatigue, healing range and separate dungeon action. |
| `drop` | `{"item":"rations","quantity":2}` | Give up the exact number of meals. For ordinary items use their catalog code. |
| `magic_drop` | `{"key":"mind"}` | Check the specific possession and drop site. |
| `release` | `{"item":"rations"}` | Resolve a mandatory loss. Check the size of the bundle, any equipment changes and further decisions. |

## Compatibility and limits

Use `cairn.scene(id, version, text)` for narrative developments. A scene advances the campaign version. It cannot settle an offer, consume a ration or move the hero to another map location.

API 22 keeps existing saves and the earlier command interfaces. Continue using the established procedures for actions outside these categories, including combat, spells and wilderness event resolution. The new interface binds the executed terms to the quote. A trusted database connection can still call older functions. PostgreSQL cannot verify the wording shown in chat or prove the player consented. A client requiring that guarantee must display the canonical quote and capture the player's own decision against its ID.

[Tests 022](../tests/022_actions.sql) use synthetic campaigns. Run tests only on an isolated development database. The [development log](../DEVELOPMENT.md#current-continuation-checkpoint) records which checks were run and where.

Adapted from Yochai Gal, [Cairn Second Edition](https://cairnrpg.com/second-edition/). Adapted rules and translations are under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). The quote protocol and chat interface are local additions.
