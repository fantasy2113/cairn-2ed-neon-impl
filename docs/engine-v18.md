# API 18 — Rule checks and edge cases

[Migration 018](../migrations/018_edges.sql) follows [background powers](engine-v17.md) and [group combat](engine-v16.md). Check [deployment status](../DEVELOPMENT.md#current-continuation-checkpoint) before choosing a branch. Read the German help in Neon during play. Use the actual turn, version and campaign ID, then retry only the exact request on timeout.

## Findings and corrections

| Situation | API 18 resolution |
| --- | --- |
| A declared injury from magic outside battle | Roll the declared die and reduce STR directly. No HP, armor or scar. Zero STR is fatal. In battle the existing injury roll follows combat damage. |
| A hireling's contract ends exactly as the night watch ends | Check participation when the watch starts. Missing sleep costs Fatigue even if the contract has since expired. Renewal does not cure sleep loss. |
| Dungeon event 5 with a full pack or deprivation | A safe, lit break permits a fresh event roll even if HP cannot be restored. Check `hp_restored`. Darkness, panic or a lack of safety still prevent that break. Ordinary exploration rest is separate. |
| Dropping a magic item in transit, including a forced loss | `dropped_at` records `@from/to/watch`. The Warden confirms rediscovery on the same leg in either direction with `magic_pickup {"key":"mind","found":true}`. Reaching either endpoint alone grants no retrieval. Pre-map and point drops keep the earlier rules. Historical positions are preserved. |

## Enemy groups and blast

Read `SELECT cairn.play_help('fläche');`. Before dice are rolled identify all affected foes. With one blast weapon, use `attack {"target":"a","blast":["b","c"],"support":{"ida":"b"},"targets":{"a":"@","b":"ida"}}`. Only additional targets go in the blast list. Each target receives a separate hero roll. Combine with any allied rolls on that target, keep the highest and subtract armor once. Consume one use per attack. Group morale applies after the entire volley. The hero may be explicitly named as `@` or omitted as the default recipient of enemy attacks.

Supported weapons are fireseeds, fire eggs, seed bombs, a blast sphere and a blunderbuss. The Fletchwind's war result grants the effect to the original bow on an opening first-round attack. A blunderbuss must be reloaded between shots in the same fight. Use `reload {}` for one action with an enemy response, or `reload {"draw":true}` with free hands after stowing it. Preparation between fights is assumed. The Warden determines distance and area. Offhand combinations, friendly fire, temporary weapon enchantments, large detachments and arbitrary blast spells remain outside this procedure.

## Optional handbook prices

Use `SELECT * FROM cairn.guide_prices ORDER BY code;` for 20 existing products priced from the Player’s Guide, pp. 16–17. For a new local offer use `shop_offer {"npc":"ida","product":"supplies","quantity":2,"pricing":"guide"}`. Read `campaign_context.economy.local_shop` for the actual offer before asking the player about a purchase. Send `buy` or `sell` with just NPC, product and quantity. Price and package size stay with that merchant's offer. Check `units_per_pack` on guide offers. One stock unit of guide supplies contains three meals and costs 10 gold. Two units therefore add six meals for 20 gold. Other products contain one item each. The existing resale convention pays half the purchase price per full pack, rounded down. Sales of guide supplies require three meals per pack.

Existing offers and offers created without `pricing` retain the legacy catalog, including individual meals. Only the original prices are available for `trail_kit` and `sealed_parcel`, which lack exact equivalents in the book. Coin, stock, supply and load limits still apply to the entire transaction. The new option does not convert stock or alter old event results.

## What the tests establish

The [new suite](../tests/018_edges.sql) checks prices, full packs, expiry, injury, new event rolls, route identity, explicit targets, opening bow shots, blast damage, spending, reloading and replay. Run [the cumulative PostgreSQL 18 runner](../tests/parallel.sh) on an isolated local cluster. Existing data may contain rulings recorded before these fixes. Past outcomes are never recalculated.

Based on Yochai Gal, [Cairn Second Edition](https://github.com/yochaigal/cairn/tree/main/second-edition), supplied Player's Guide pp. 9, 16–17, 21, 29, 33, 39, 49, 62–67, 71 and 74–79. German help and adapted procedures under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). Group size, targeting syntax, resale rate, route markers and choices for ambiguous situations are implementation decisions.
