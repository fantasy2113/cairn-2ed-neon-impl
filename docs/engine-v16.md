# API 16 — Multiple opponents and group morale

Use [migration 016](../migrations/016_groups.sql) after API 15. Read the [checkpoint](../DEVELOPMENT.md#current-continuation-checkpoint) before choosing an installation. Use only Neon during play. Read `SELECT cairn.play_help('gegner');` for the German instructions. Use the existing versioned `play` interface, with exact retries only.

## One fight, several targets

For a single opponent use the [existing format](engine-v15.md). For a group use `fight` with data like this.

```json
{"name":"Torwache","leader":"rot","members":{
 "rot":{"name":"Rot","hp":4,"str":12,"wil":13,"die":8,"armor":1},
 "blau":{"name":"Blau","hp":3,"str":8,"wil":7,"die":6,"armor":0}
}}
```

Choose 2–24 distinct keys, each with a complete stat line. A second weapon may add `second_die`. A named leader is optional. Opening DEX initiative, panic, automatic enemy responses and the existing encounter lock still apply. No time passes between chats. Read `turn.foe.members`, `turn.party` and `turn.next`.

Declare both sides' intentions before rolling. Example `attack` data follows.

```json
{"target":"rot","support":{"ida":"blau","falcon":"rot"},"targets":{"blau":"ida"}}
```

The hero and falcon aim at Rot. Ida aims at Blau. If Blau can still act, he attacks Ida. Rot defaults to the hero. All attack fields except `target` are optional. Hero mode, draw and the falcon's optional bite still apply. Enemy targets can also be set on fight, panic, calm, escape and cast. A spell response modifier applies to the enemy side. The death whistle rolls WIL separately for hearing foes. The group hearing flag affects the whole side. The Warden handles other listeners.

## Resolution

- Roll each declared participant's weapon dice. Keep the highest die per defending target and subtract that target's armor once. Resolve all friendly attacks before checking morale. Resolve all remaining opponents simultaneously under the same damage rule. In `result.attacks` and `result.counters` the key `@` means the hero.
- Keep the original roster. A death counts as a casualty. Anyone fleeing is out of the fight. Every still-active foe saves when the first casualty occurs and when deaths reach at least half the starting roster. A volley crossing both thresholds triggers one set of saves. The active leader at the start of the check supplies WIL to every roll when named. Record every source and result. No solo morale for original group members or extra checks caused by flight. These are rulings for simultaneous losses and rounding.
- The whole combat costs one dungeon turn. On withdrawal, incapacitation or defeat use `result.final_foe` to narrate the remaining roster. Never charge a second retaliation. The narrator establishes positioning, reach and fictional consequences. This version handles individual opponents. Large detachments, arbitrary area effects and separate player characters are outside this scope.

[Tests](../tests/016_groups.sql) cover thresholds, leaders, target validation, split and concentrated fire, spells, flight, dungeon time, ending and replay. Based on Yochai Gal, [Cairn Second Edition](https://github.com/yochaigal/cairn/tree/main/second-edition), supplied Player's Guide pp. 63–65. German help and adapted procedures under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).
