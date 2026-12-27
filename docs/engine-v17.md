# API 17 — Background abilities

Apply [migration 017](../migrations/017_powers.sql) only after 016. Consult the [checkpoint](../DEVELOPMENT.md#current-continuation-checkpoint) before choosing a branch. During play use Neon only. Each confirmed background shows two short German reminders in `turn.passive`. They follow the two actual story rolls. Verify equipment and the current situation. The reminders do not grant any item or disclose a private omen.

### Using a power

Read `SELECT cairn.play_help('kräfte');` and `turn.powers` after character creation. `options` lists the current keys. Check the original stories and the fiction before using a power. A ready flag covers the charge and time checks, while the actual action also checks equipment, health, pending choices and the target. An expired effect disappears from `active`, whose values are remaining game hours. `last` contains the last activation for this hero. Keep the same request on timeout.

Use `power` outside combat with the key chosen by the player. The engine derives eligibility, charges, dice and Fatigue. It never advances time for the activation itself. Account for an actual dungeon action with one `delve`, then follow `turn.next`. Narrate consequences and persist established facts via `scene`. Use the separate magic commands for books, scrolls and relics.

| Key | Behavior |
| --- | --- |
| `ghost_sense`, `ask_dead`, `mask_off` | One Fatigue per activation. The pet or item must be present. Supply the question as `target` for the dead. Use the mask command when removing it. |
| `animal_trait`, `ward`, `sap`, `charity` | Once per calendar day, resetting at midnight on `turn.clock`. Declare the trait or warded species in `target`. The animal trait costs one Fatigue. An unbroken charity vow permits removing one existing Fatigue. The Warden tracks the harvested sap in the fiction. |
| `true_name`, `break_glass` | A single lifetime summons with the service in `target`, or a glass that repairs itself after 24 full hours. |
| `echo`, `whisper` | Record a short string in `target`. Replay it by omitting that field. The vial empties, the stone remembers. Messages are game data and stay in the event history. |
| `oil` | A metal foot or alchemical limb draws one use from the actual lamp oil supply. |
| `kit_…`, `bandages` | Use one portion of a carried item. Check `uses` in the option. For example, `{"key":"kit_sturmsamenextrakt"}` spends one dose and adds two Fatigue. Resolve any pending losses with the player. |

Use `{"key":"kit_blutegel","ally":"ida"}` to heal a present injured ally. Omit `ally` for the hero. All nine healing items restore at most the missing attribute points. The Rootflower restores WIL, the others STR. Woundwax requires `"target":"fire"` or `"target":"chemical"` for the actual cause. For Aqua Vita, `"target":"water"` spends it on purification only. The healing potion counts as a single dose. A candle helmet remains as armor after its light is spent. The open package stays with the hero when transferring full spares. A discarded package loses its residual uses.

The Warden handles the effect of ordinary consumables beyond their recorded costs and any listed healing or timers. This includes special lighting, poison, addiction and daily upkeep, fractional dose adjudication, vows and side effects. The clock uses a full hour for an undivided dose of Delphinium or the upper duration of Sproutcup. The reverse teetotum is a fictional rewind with no event deletion. Active powers do not automatically select a combat action or change the narrative. Use a single resolution for any risk or cost.

### Automatic rules

A dose of Milkflower protects against new panic for one game hour. During one hour of Quicksilver the hero wins initiative and WIL saves succeed automatically. Existing panic still forfeits the first round. This covers ordinary saves, dungeon actions, panic, calming, magic, the death whistle and negotiations. No die is spent for a guaranteed outcome. Check `automatic` before narrating dice. Enemy and ally rolls remain separate.

In battle, an attack with equipped fireseeds, fire eggs, seed bombs or a blast sphere uses one charge per weapon and removes a depleted weapon from the loadout. Read `result.spent`. For the Blacklegged Dandy declare `"ride":"horse"` when planning a mounted route to lower Tough or Perilous terrain one step. For a mounted Linden White use `escape {"to":"Hof","ride":"horse"}`. Availability and breed are checked, and the Warden establishes whether riding is possible.

The Bonekeeper's revenant and the green-skinned Greenwise need no hero meal at safe camp or wilderness camp. Check `turn.needs_meal`. Other members still eat. The Warden tracks sunlight, water and associated deprivation. The legacy 2d6 travel clock and original rest system retain their existing resource rules. The two reminders for every background supplement the actual rule automation. Many fictional effects still need judgment.

[Tests](../tests/017_powers.sql) cover origin combinations, daily resets, current ownership, finite items, timing, travel, combat and replay. Based on Yochai Gal, [Cairn Second Edition](https://github.com/yochaigal/cairn/tree/main/second-edition), supplied Player's Guide pp. 20–59, 62–67 and 74–79. German reminders, structured rules and help adapted under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).
