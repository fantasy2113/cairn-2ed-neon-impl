# QA rehearsal — v0.6 (2026-12-26)

> This report records the rehearsal **before production deployment**. Main subsequently reached API 6. Do not reapply migrations 002–006. See the [current checkpoint](../DEVELOPMENT.md#current-continuation-checkpoint) for deployment and handoff status.

## Scope and environment

Runtime candidate: [e9c1b2b](https://github.com/fantasy2113/cairn-2ed-neon-impl/commit/e9c1b2bf06548263d12e58868c0ce668273d5691). A new isolated Neon branch `qa-chat-rpg-v06-20261226` was created from Main (PostgreSQL 18, schema cairn already at migration 001, zero campaigns). Exact committed migrations 002–006 were read from GitHub, split at top-level SQL semicolons respecting quotes/dollar-quoted function bodies, submitted in order as separate atomic transactions, and verified via `cairn.start_context` and `cairn.schema_migrations`. Statement counts were 12, 11, 10, 12, 12. QA reached API/migration 6 with zero initial campaigns. This verifies the upgrade path from the existing Main; not a fresh database installation of 001. No production mutation.

## End-to-end acceptance cases

| Case | Expected | Result |
|---|---|---|
| Upgrade Main-shaped copy | 002–006 succeed, API=6, no lost campaigns | Passed (zero baseline campaigns) |
| Purchase and retry | Fixed price, one debit, immutable retry result | Passed |
| Travel and exploration | Location and duration persisted | Passed |
| Resume | Startup context reconstructs character, gear, quest and clock | Passed |
| Oracle/check | Actual stored rolls and consequences | Passed |
| Quest reward | Complete and claim once; duplicate refused | Passed |
| Rest/time | Heal, spend rest supply plus ration at interval | Passed |
| Encounter | Owned weapon bonus, resolution with logged dice | Passed |
| Loot / next day | Inventory/coins, ration and day rollover | Passed |
| Final closure | Immutable archive and no new actions; exact closure replay | Passed |
| Event history | 28 contiguous versions 0–27 | Passed |
| Regression assertions | v1–v6 test assertions execute on upgraded QA | Passed |

## Manual reproduction recipe

Run only on an isolated QA branch using public SQL APIs with fresh campaign/command UUIDs. Start from the `cairn.start_context` view. Read actual version before each call. Every entry below is a separate successful command (creation is version 0). Dice values naturally vary on re-execution; adapt narration/next actions to the actual outcome. Expected arithmetic and constraints, not particular random dice, are the acceptance conditions.

| Version | API action | Synthetic QA input / observed result |
|---:|---|---|
| 0 | create_campaign | Neri, vigor 2/finesse 1/insight -1, 5 coins, 4 supplies, health 6 |
| 1–3 | world_action location_add x2, link_add | ferry, tower; bidirectional route 4h |
| 4–6 | travel, npc_add, npc_attitude | first placement ferry (no time); local Haro, attitude +1 |
| 7–8 | economy_action shop_offer, buy | 2 staffs offered; buy one for 4 coins; balance 1, remaining stock 1 |
| 9–10 | world_action quest_add, economy_action quest_offer | beacon target 2, giver Haro, reward 4 coins+1 supply |
| 11–13 | travel, quest_step, clock_action explore | tower 4h, milestone 1/2, explore 2h, total time 6, fatigue 2 |
| read | start_context, historical buy replay | actual version 13, tower, gear staff, coins 1; old response version 8 equal |
| 14–15 | act oracle, check | d6 3 no_but; check 3+1+2=6 setback, health 4 |
| 16–18 | scene, travel, quest_step | record partial report, return ferry (hour 10), quest completed |
| 19–20 | quest_claim, rest | coins 5, supplies 5; rest restores health 6, costs 2 supplies including normal boundary, time 16 |
| 21–23 | manage open_encounter, strike twice | threat 3; dice [6,4]+3=13 and [2,6]+3=11; remaining 1 then 0, resolved |
| 24–25 | loot_register, loot_claim | 2 coins, 1 rope; coins 7, weight 3 |
| 26 | clock_action wait | 8h -> elapsed 24, day 2 08:00, supplies 2 |
| rejected | quest_claim again | reward already claimed, no mutation |
| 27 | lifecycle_action close | closed, archived hero once, exact retry equal |
| rejected | clock_action after closing | campaign closed, no mutation |
| read | campaign_context and events/archive | v27, closed, health 6, coins 7, supplies 2, 28 contiguous events, archive count 1 |

If encounter outcome differs, handle actual incapacitation/withdrawal with explicit lifecycle choices instead of forcing the above exact number of turns. Recovery/replacement are covered by isolated v6 tests; not needed in this particular successful adventure.

## Regression and final checks

All six canonical test groups' assertions executed on upgraded QA via Neon SQL tool: v1 DO block wrapped in rollback sentinel; v2–v5 startup assertion adjusted in memory to expect API 6; v6 executed unchanged. Fixtures rolled back. No product code modified and no claim that psql wrappers themselves ran. Final read-only state at rehearsal time: QA API/migration 6, 1 closed synthetic campaign; retained dev API/migration 6, 6 prior fixtures; Main API/migration 1, 0 campaigns. No CI build, release, owner play acceptance or multi-client concurrent stress test. Raw tool output not archived; this is the durable summarized evidence.

The QA branch was retained for review. Keep test campaigns off production and preserve the QA and development branches unless the owner authorizes deletion. The [production deployment record](../DEVELOPMENT.md#production-v06-deployment-completed-2026-12-26) covers the subsequent Main upgrade.
