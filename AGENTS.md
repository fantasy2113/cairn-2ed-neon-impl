# Chat RPG development and play

This repository is for development only. Runtime state and startup rules live in PostgreSQL. Do not query GitHub during play. Use only the dedicated cairn schema; never modify unrelated schemas.

## In play
- Begin with `SELECT * FROM cairn.start_context;`.
- Select a campaign explicitly if there is more than one, or create one with the player.
- Narrate in German. Fiction and mechanical outcomes are separate. Determine an action's risk before rolling; never fabricate the DB result.
- Generate a UUID for each new action and retain it if retrying. Pass the campaign version read from the database. On conflict, refresh and clarify rather than blindly retry.
- Use only the public functions create_campaign and act to mutate runtime state. Record established scenery in scene actions after interpreting the mechanical result.
- If the DB is unavailable, state that play cannot continue mechanically. Do not simulate persistent results.
- New schema changes: additive SQL migrations, test on a separate development branch, then deploy only the version-controlled migration. Do not commit credentials or runtime data.
