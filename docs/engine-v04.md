# Engine v0.4 — economy, loot and rewards

Status: tested on Neon development branch; Main remains v0.1. Requires migrations 001–003. Migration 004 introduces a purse of 5 coins for new and existing campaigns. Coins are limited to 0–999; supplies to 0–6; inventory remains weight 8.

## API and pricing

```sql
SELECT * FROM cairn.trade_catalog ORDER BY code;
SELECT cairn.economy_action(:campaign, :version, :command,
 'shop_offer', 'Merchant offers rope',
 '{"npc":"trader","product":"coil_rope","quantity":2}'::jsonb);
SELECT cairn.economy_action(:campaign, :next_version, :new_command,
 'buy', 'Buy one rope',
 '{"npc":"trader","product":"coil_rope","quantity":1}'::jsonb);
```

Variables are placeholders: bind actual campaign UUID, current version, and new command UUID. Reuse UUID only with identical payload to retry. Every successful mutation is versioned and recorded with the same event ledger as the other APIs. All prices are fixed by the database: buy_price, resale floor(buy_price/2). No price overrides. The special product supplies affects supplies rather than inventory weight.

| kind | JSON data | Effect |
|---|---|---|
| shop_offer | npc, product, quantity | Register merchant stock once (0–99) |
| buy / sell | npc, product, quantity | Buy/sell 1–8 units, only at local NPC |
| loot_register | key, coins, supplies, quantity, optional item | Establish a one-time cache at current location |
| quest_offer | key, coins, supplies, quantity, optional item | Promise one reward before quest completion, giver local if set |
| loot_claim / quest_claim | key | Collect a registered reward once |

Register reward amounts with 0–30 coins, 0–6 supplies, and at most one type of catalog item (0–8 units, actual maximum by weight). If no item, quantity must be 0; at least one resource must be nonzero. A reward with item heavier than capacity in isolation is rejected at registration. Loot collection requires current location; quest collection requires completed quest and local giver (if a giver exists). Abandoned quests are not claimable. If any resource would exceed a limit, the entire claim/trade fails and can be retried after resolving capacity. Failed actions do not consume stock, claim status, currency or version.

The narrator establishes merchant availability, discoveries and rewards before recording them. Never use free `manage take/drop` to bypass a purchase or registered reward; that API remains valid for directly established free acquisition/loss. A cache or reward key is never reused. All economy actions blocked during encounters and incapacitation. No automatic restock, merchant cash budget, price fluctuation, random loot or reward generation in this version.

## Resume

`cairn.start_context` now returns API 4 with coins and an economy snapshot per campaign. Snapshot lists up to 30 local shop offers, 20 claimable rewards and unclaimed reward count. Query campaign-filtered `cairn.shop_stock`, `cairn.rewards` and `cairn.trade_catalog` for full detail. Runtime uses Neon only.

## Verification

Migration and v4 assertions passed on development branch. Tested starting purse, merchant locality and cross-campaign rejection, fixed price, stock/coin bounds, unowned sale, purchase/sale, supply cap, rollback after failed trade, remote loot denial, loot replay and double claim, pre-completion/remote quest claim denial, capacity rollback and subsequent collection, encounter guard, and resume/event count. V1, v2 and v3 regression assertions passed; v2/v3 expected startup API adjusted in memory to 4. No owner acceptance, Main deployment or multi-client concurrency stress test.
