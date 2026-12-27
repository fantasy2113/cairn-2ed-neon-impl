# API 20 — Player’s Guide corrections and expanded play

[Migration 020](../migrations/020_full.sql) extends [API 19](engine-v19.md). Check [current deployment](../DEVELOPMENT.md#current-continuation-checkpoint) before choosing a branch.

## Quick start

Route a request to play to the intended Neon project and branch. Read `SELECT * FROM cairn.instant_start;` and check for API 20. The German instructions request a difficulty only if missing. Resume with `SELECT cairn.turn('ID');`. For a new campaign, agree on title, scene, difficulty and origin, then use `abenteuer`. Inspect the current choices before `finish`. Once the player confirms, read the current origin guide and bonds. The database supplies a role after a client connects. Selecting a model and granting the chat access are client settings.

Use `SELECT cairn.play_help('?');` for topics. Use `SELECT cairn.play('ID', VERSION, 'ACTION', 'Beschreibung', '{}');` with the current version and action data. Never modify state directly during play. Read outcomes once and avoid doubling automatic effects. On a timeout retry the same request.

## Vald and the current hero

Read `cairn.play_help('vald')` and `SELECT * FROM cairn.vald_guide ORDER BY item` alongside the existing Warden instructions. Rows 1–6 describe the settlements, travelers, Wood, Heart Trees, Roots and Gates of Vald (Player’s Guide pp. 86–87). Use them as setting material when agreed with the player. Preserve existing campaign facts and the agreed opening scene. Rows 7–11 cover neutral adjudication, player agency, doors, marching order and time. The principles on p. 5 address the players. Ask who is at risk before resolving a door, trap or area effect. Read `play_help('türen')` and keep the order and door state in the scene. The Warden judges exposure and the passage of time within a dungeon.

After `finish`, read `play_help('talente')` and query with the campaign ID.

```sql
SELECT * FROM cairn.origin_guide WHERE campaign_id = 'ID' ORDER BY story;
```

Story 0 shows the current background and stories 1–2 show its two actual rolls. The view omits unconfirmed and retired heroes and private omens. `held` gives current quantities for the listed kit, including carried magic marked with `@`. It grants nothing. `power_keys` links to the live options in `turn.powers.options`, where readiness and costs must still be checked. For magic, consult `turn.magic`. Check the player’s choices, passive effects, actual equipment and companions too. The Warden resolves the circumstances and consequences of narrative abilities, tracks remaining conditions in the scene, and uses the existing actions for mechanical changes. Reading either view never advances time, changes resources or rolls dice.

## Hero protections and deprivation

Read `cairn.play_help('schutz')` and check `turn.fighter` before naming consequences. Use `turn.pack` for current load. See the supplied Player’s Guide pp. 12–13, 22–23, 31, 62 and 66.

- A confirmed Mischievous Spirit (bond 10) and the actual bound spirit in inventory absorb the first point of Fatigue per game day. Compare `fighter.spirit_at` to the result version and inspect `fighter.spirit_day`. Multiple charges in one action lose just one point. If an event lists the gross cost, the returned pack shows what was actually charged. Midnight renews the effect. Do not spend it again while releasing an item.
- The Barber-Surgeon’s sigils add one armor without metal armor. The implementation treats helmets, brigandine, mail, plate and iron bracers as metal. Cloth, leather and a held shield do not cancel the bonus. The three-point ceiling remains.
- A carried Everbloom Band converts a failed Critical Damage save to a success. The original die and target stay visible and `band_consumed` records the loss. Strength loss remains. A successful natural save leaves the circlet intact. Zero STR causes death directly, with no Critical Damage save for the circlet to convert.
- Quicksilver now guarantees the WIL checks on scars 8 and 10 during its active hour. The growth die is still rolled. A deprived hero cannot use an item to restore an attribute until deprivation ends. A hungry companion cannot receive such healing either.
- Bond 15 prevents a final death while the debt is outstanding. The book leaves the method of returning open. This implementation ends the fight, leaves the hero helpless at zero HP with at least one STR, and requires actual aid or treatment of a mortal scar. Follow `stone_saved` and the urgent decision in `turn.next`. No automatic successor, treatment or closure. After the player confirms the debt has been fulfilled in play, send `settle_debt {"fulfilled":true}` with the reason as the action text.
- A month is interpreted as 30 complete game days since the hero was confirmed. Each month adds one bound slot until settlement. `fighter.extra_load` counts charged slots, including a slot forfeited by a vow. `load_due` shows unpaid weight. Existing Fatigue choices are resolved first. When `release_bound` is set, ask for a chosen `release`. It frees space for the added weight without charging more Fatigue. If only bound items and Fatigue remain, extra weight takes the next available space. Settlement ends both the protection and the heart’s added load.

## Forms, vows and training

- Use `shift {"confirm":true}` only after a confirmed eligible roll. Put down equipped gear and park a cart first. One transformation per calendar day. A werewolf uses 8 HP, 15 STR, 14 DEX and the hero's WIL. Use `attack` for claws or add `"bite":true` for d8. Each surviving opponent takes one WIL save against infection on its first surviving contact per encounter. Use `shift` again for the WIL save to return. For the Order of Canaas, agree on the wolf's profile first and supply e.g. `"wolf":{"str":10,"dex":14,"hp":5,"die":6}` once. The chain is required for reversion. Both forms carry injuries across changes. The Warden judges what is possible as a wolf. A change in combat risks a counterattack.
- For Honesty, attach `"weapon_type":"Klingen"` or the matching player choice to the opponent. For Mercy, tag unusual attacks with that choice. Several standard blade, blunt and bow types match automatically. Honesty impairs matching enemy blows. Mercy enhances matching attacks and forbids them after a breach. Only the original bearer can use the Poverty spellbook. Selflessness resists magical influence. Charity is a daily fatigue reduction via `power`. Valor grants d4 temporary HP on the first qualifying critical hit of a fight.
- Explain the consequences and wait for confirmation before `break_vow {"confirm":true}` outside combat. This permanently ends the benefit. The order of vows on page 43 determines the cost, respectively d4 WIL, destruction of the book and d12 STR, d6 WIL, the weapon ban, one permanently occupied slot or death. The Warden judges what constitutes a breach.
- Use agreed completed training keys. `parry` gives d4 temporary HP when entering combat with a free hand. The bonus ends on filling both hands or leaving the fight. `weapon_sword`, for example, enhances attacks with a sword as primary weapon. `herbology` allows `herbology {"ingredients":"Three bitter herbs","spent":true,"safe":true}` to make one healing salve as a safe downtime action. The Warden verifies that the named ingredients have been acquired and spent. The text field does not debit an inventory item. Other keys include `troutmaster` and `storm_navigation`. For free-form training agree on its effects and track them in the story.

See `play_help('gestalt')`, `play_help('gelübde')` and `play_help('training')`. Mechanical choices beyond the examples in the book, such as a persistent agreed wolf profile, injury conversion, infection timing and training bonuses, are table rulings.

## Combat, area effects and actions

Read `cairn.play_help('verbände')` with `fläche` and `gruppenkampf`. Establish distances, cover and exposure before rolling. Commands extend the existing `cairn.play` payloads.

- Use `"detachment":true` for one formation, on a single foe or on a member of an enemy roster. Individual blows are impaired against it except for blast. The formation attacks individuals with enhanced blast. A failed critical save routs it. Zero STR destroys it.
- A single opponent with `"blast":true` or a detachment can hit a declared `"area":["@","ida"]`. For a group use `"targets":{"a":["@","ida"],"b":"ida"}`. Declare all affected targets before each possible response. The default is the hero. Armor applies once to the highest simultaneous hit. A separate hit on a companion following friendly fire starts from the updated HP. A dead target cannot be revived by the second hit.
- Use `attack` with the usual `target` and `blast` for grouped enemies. Include `"exposed":["ida"]` for companions in the same blast. The opening war bow shot requires first initiative. A critical hit primes the bloodvine whip for one blast or the blood-stained bone knife for one enhanced strike. A blast requires a single wielded weapon. The engine treats a combined critical hit on a target the hero attacked as qualifying, including a supported blow.
- A custom spell with a previously established area and damage die can add `"blast_area":{"die":6,"foes":["a","b"],"party":["@","ida"]}` to its cast. For a single enemy use `"foes":["@"]`. The Warden decides where a spell lands, what it affects and its non-damage effects.
- For a different combat action describe the plan with `maneuver {}` or e.g. `maneuver {"attribute":"dex","counter_mode":"impaired"}`. The response follows in the same action. Record fictional consequences with `scene`. Use a counter mode only where the situation warrants one. The Warden still manages position, surprise, negotiations and individual exceptions. For a mental magical influence resolve `influence {}` as a reaction.
- For incoming attacks use `"melee":true` on a melee opponent. The bow fighter's first-strike training can impair melee responses until STR damage. The ash bow provides one point of armor against melee. Tournament training requires `"immobile":true` on a shot against one stationary target.

### Other damage

Outside combat `harm {"attribute":"dex","amount":2}` records direct loss. Replace `amount` with `die` for random loss. A Pain Band trades missing STR with a wounded present ally after confirmation via `pain_band {"ally":"ida","confirm":true}`. Check both resulting scores first. Recharging it at full health with `{"recharge":true,"confirm":true}` costs one point of permanent STR. See `play_help('schaden')`.

## Market and vehicles

`SELECT * FROM cairn.handbook_market ORDER BY category,code` lists the prices on pages 16–17 of the Player’s Guide and the command for each entry. See `play_help('markt')` and `play_help('wagen')`. The Warden establishes what is available locally and agrees on purchases with the player.

* For any of the 70 inventory products, use `shop_offer` with `{"npc":"ada","product":"spear","quantity":1,"pricing":"guide"}`. Use the same keys without `pricing` for `buy` and `sell`. Existing goods retain the original default tariff. Newly listed goods always use the guide price. Merchant stock is per campaign. For the unabridged list, filter `cairn.market_offers` by campaign and merchant. Resale at half price rounded down is a table convention. Guide merchants take complete packs.
* At a safe stop, `service {"product":"carriage","confirm":true}` pays 5 gp for a seat. Use `passage` for a 10 gp ship ticket. Play the journey separately. Use the existing `hire` and `mount` actions for hirelings and animals.
* For a safe overnight stay use `camp {"safe_rest":true,"room":"private","feed":["board:ida","stable:pony"]}`. The 35 gp private room covers the hero and up to three named hirelings with the `board:` prefix. A single room with food costs 10 gp with `"room":"room"`. Each `stable:` entry adds 5 gp for one mount with feed. The separate `fodder:` prefix consumes one of three uses of a bulky animal feed sack. This also works outdoors. A hungry mount can receive `feed_ally {"key":"pony","fodder":true}`. For a paid week of qualified care use `care {"supplied_healer":true,"medical":true}` for 50 gp.
* `vehicle {"key":"c","product":"cart","confirm":true}` buys a four-slot cart for 30 gp. Use `wagon` for eight slots at 200 gp. The Mountebank starts with a cart and the Bonekeeper’s burial wagon roll grants a six-slot wagon along with the donkey. Check `turn.vehicles` for each vehicle’s cargo and space. Transfer a load with `load_vehicle {"key":"c","item":"coil_rope","quantity":1}` or `unload_vehicle` with the same keys. Active lights, open packages, bound items and equipped gear stay with the hero.
* Use `pull_cart {"key":"c","pull":true}` before leaving. Pulling uses two hands and two slots. Setting `pull` to false parks the cart at the current site. The hero lets go automatically to fight or cast. The Warden judges access, draft animals, roads and slow wagon travel. Use `saddle {"key":"donkey","mode":"wagon"}` when hitching the burial wagon, reducing the donkey’s own capacity to two slots.

## Wilderness play

Use `cairn.play_help('teilgruppen')` alongside `reise` and `wildnis`.

- Buying `supplies` during an expedition at a point spends one Supply watch and queues an event. The purchase, eight hours, event, any missed camp and new weather are atomic. Resolve the event before the next purchase. Do not book a second watch.
- For wilderness event 4, `wild_event {"choice":"item","item":"coil_rope"}` loses one spare item. Equipped, burning or bound items are protected. Ration, delay and fatigue options remain available according to the event.
- Night travel rolls two events. The default ruling is half speed. Night marches on a route alternate one extra watch and zero extra watches. This permits progress on a journey made entirely at night. For favorable or unusually poor visibility, agree on `night_delay` of 0 or 2 in advance and include it with `watch {"action":"travel"}`. The amount is a Warden ruling, independent of terrain and weather.
- For dungeon event 5, a brief pause can still trigger another event roll when the adventurer cannot recover HP.

#### Splitting the expedition

At a point, ask who leaves with how much food. Use `team_split {"team":"east","members":["ida"],"supplies":2}`. The actual allies and their cargo leave the main party. Each free slot holds up to three meals. Check `turn.wild.teams.east` for the separated party's position, roster, provisions, route, weather, local time and unresolved events.

1. Plan its path with `team_route {"team":"east","to":"lake","path":"road","terrain":"easy","distance":"short"}`. The standard route rules apply without the hero's mount bonus.
2. Spend a watch with the main party. Resolve its events. For each party whose `due` is true use `team_watch {"team":"east","action":"travel"}`, or choose explore, supply, orient, delay or camp. Each detached party plays the same eight hours. The campaign clock advances only once. Weather is shared by day.
3. For camp, confirm actual sleep and select each fed hireling and mount, e.g. `team_watch {"team":"east","action":"camp","sleep":true,"feed":["ida"]}`. This spends the team's own provisions. Foraging requires an available hireling.
4. Use `team_event` with `team` and the usual `wild_event` fields. Include the cargo carrier's `owner` key for item loss. The Warden narrates detached encounters. The combat engine still follows the hero.
5. Once both parties are at the same point and hour, settle any pending events and delays and use `team_join {"team":"east"}`. Meals return to the hero. With player approval, include `leave` as a meal count if the pack is full. Reunite all parties before `end_wild`.

### Route knowledge and camp lookouts

Read `cairn.play_help('reisewissen')` for current action syntax. The following effects apply only to the group with the relevant knowledge or equipment. Avoid counting them a second time in `speed`, `risk_delta` or `boost`.

- Scouting from the bowman's first story reduces route risk by one automatically. If the beast specialist knows the area and their chosen beasts dominate the terrain, include `"beast_land":true`. With the metal foot, use `"metal_foot":true` for suitable tough terrain only. All three require the matching confirmed origin roll.
- With `"ride":"horse"` the Blacklegged Dandy eases terrain as before. The Stray Fogger reduces duration by one watch, minimum one. Choose a single applicable `aid` when planning. A compass (`kit_kompass`) or relevant map (`kit_reisekarte`) reduces risk by one. Spike and twine (`kit_dorn_und_schnur`) eases difficult terrain by one step. Spiked boots (`kit_stachelstiefel`) reduce risk by one but cost an extra watch on foot. These numerical equipment and speed effects are Warden rulings. The item must be in the group's own inventory or detached cargo when planning.
- Completed training with skill `storm_navigation` reduces the chance of getting lost by one in inclement or extreme weather. The actual risk is recalculated at each travel roll and recorded in `result.detail.risk`. This ruling implements the bad-weather training example. It does not change the route's base risk, the weather or the cost of crossing.
- On `watch` or `team_watch` with `action` set to `camp`, optionally record a lookout rotation using `"lookouts":["@","ida"]`. As in combat, `@` means the main hero. Every named lookout must be present and available. An empty array records an explicitly unguarded camp. Omitting the field leaves the rotation unspecified. Describe any interruption and confirm sleep separately. The rotation itself never guarantees rest.

## Scope and verification

[Tests 020](../tests/020_full.sql) and the [isolated cumulative runner](../tests/parallel.sh) cover the changes. The tests use artificial heroes inside rolled-back blocks. Older migrations are unchanged. The guide prices, party rules, original checks and opt-in d20 saves remain available. Rules with open fictional prerequisites still depend on the Warden. The engine does not model every object in the world or automate the prose of every spell.

Adapted and translated from Yochai Gal, [Cairn Second Edition](https://cairnrpg.com/second-edition/), supplied Player’s Guide v1.0.0, April 2026, pp. 4–5, 12–17, 20–59, 62–67, 70–83 and 86–87. Adapted text and procedures are licensed under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). The chat protocol, persisted data model, local rulings and difficulty profiles are additions.
