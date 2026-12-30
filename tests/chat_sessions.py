"""API 25 commit and contention tests. Run with Python 3 and psql on PATH.

Uses the local codex account and pgpass. A disposable database and four
uniquely named NOLOGIN roles isolate real commits from the installed game.
SET ROLE exercises the SQL profile only, not a connector or login pin.
"""

import json
import os
from pathlib import Path
import re
import subprocess
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4


MIGRATIONS = Path(__file__).resolve().parents[1] / "migrations"
ADMIN = "codex_dev"
DB = "qa25_" + uuid4().hex
ROLES = {f"cairn_{r}": f"{DB}_{r}" for r in ("player", "engine", "chat", "chat_engine")}
CHAT = f"SET ROLE {ROLES['cairn_chat']};"
ENV = dict(os.environ, PGCLIENTENCODING="UTF8")


def psql(db):
    return ["psql", "-X", "-qAt", "-w", "-v", "ON_ERROR_STOP=1",
            "-h", "localhost", "-p", "5432", "-U", "codex", "-d", db]


def run(sql, db=DB):
    result = subprocess.run(psql(db), input=sql.encode(), capture_output=True, env=ENV, timeout=90)
    if result.returncode:
        raise RuntimeError(result.stderr.decode(errors="replace")[-2000:])
    return result.stdout.decode().strip()


def migration(version):
    path, = MIGRATIONS.glob(f"{version:03}_*.sql")
    source = path.read_text(encoding="utf-8")
    return re.sub(r"\b(?:%s)\b" % "|".join(ROLES), lambda m: ROLES[m[0]], source)


def chat(expr):
    # Each call opens a new connection, just like a retry after a disconnect.
    return json.loads(run(f"{CHAT} SELECT {expr};"))


def interrupted(steps):
    # Cancel the last command of a batch. Without an explicit COMMIT this
    # disconnect undoes the transaction. Only the test can inspect partial output.
    sql = f"""\\set VERBOSITY verbose
        BEGIN; {CHAT} {steps}
        SET statement_timeout='75ms'; SELECT pg_sleep(2);
    """
    result = subprocess.run(psql(DB), input=sql.encode(), capture_output=True, env=ENV, timeout=30)
    assert result.returncode == 3 and b"57014" in result.stderr, result.stderr.decode(errors="replace")
    return [json.loads(line) for line in result.stdout.splitlines() if line.strip()]


def race(first, second):
    # Hold the first write open until PostgreSQL confirms the second is waiting
    # on this exact backend. No dependence on sleep duration or launch order.
    wait = """
    DO $$ BEGIN
      LOOP
        PERFORM pg_stat_clear_snapshot();
        EXIT WHEN EXISTS (SELECT FROM pg_stat_activity WHERE datname=current_database()
                          AND pg_backend_pid()=ANY(pg_blocking_pids(pid)));
        PERFORM pg_sleep(0.02);
      END LOOP;
    END $$;
    COMMIT;
    """
    with ThreadPoolExecutor(1) as pool, subprocess.Popen(
        psql(DB), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV
    ) as holder:
        try:
            sql = f"SET statement_timeout='15s'; BEGIN; {CHAT} SELECT {first}; RESET ROLE;\n"
            holder.stdin.write((sql + "\\echo ready\n").encode())
            holder.stdin.flush()
            line = holder.stdout.readline()
            if not line:
                raise RuntimeError(holder.stderr.read().decode(errors="replace"))
            assert holder.stdout.readline().strip() == b"ready", line
            other = pool.submit(chat, second)
            _, err = holder.communicate(wait.encode(), timeout=25)
            if holder.returncode:
                raise RuntimeError(err.decode(errors="replace"))
            return json.loads(line), other.result()
        finally:
            if holder.poll() is None:
                holder.kill()


def check(reply, state):
    assert reply.get("ok") is True and reply.get("state") == state, (state, reply)
    if state in ("offered", "accepted", "declined"):
        assert not any(reply.get(k) for k in ("receipt", "result", "draws")), reply
    return reply


def ack(reply):
    check(reply, "settled")
    assert not any(reply.get(k) for k in ("receipt", "result", "draws", "turn")), reply


def separate(reply):
    assert reply.get("ok") is False and reply.get("code") == "SEPARATE_TRANSACTION", reply


class Action:
    def __init__(self, game, version, topic, option, data):
        cursor = 0
        while True:
            view = chat(f"cairn.chat_view('{game}','{topic}',{cursor})")
            assert view.get("ok") and view.get("version") == version, view
            options = [o for o in view["available"] if o.get("data") == data] + view["forms"]
            choice = next((o for o in options if o["option"] == option), None)
            if choice:
                break
            assert not view["complete"] and view["cursor"] > cursor, (option, view)
            cursor = view["cursor"]
        request = uuid4()
        inputs = json.dumps(data, ensure_ascii=False).replace("'", "''")
        scope = f"'{game}',{version}"
        self.offer = f"cairn.chat_offer({scope},'{choice['option_id']}','{inputs}','{request}')"
        if version == -1:
            # Even a data dependency in one SQL statement cannot auto-confirm.
            pair = chat(f"""
                (WITH q AS MATERIALIZED (SELECT {self.offer} AS j)
                 SELECT jsonb_build_array(j,cairn.chat_decide({scope},
                     (j->>'action_id')::uuid,(j->>'revision')::int,'accept')) FROM q)
            """)
            self.question = check(pair[0], "offered")
            separate(pair[1])
        else:
            self.question = check(chat(self.offer), "offered")
        assert self.question["complete"] and self.question["question_de"].strip(), self.question
        self.action = self.question["action_id"]
        args = f"{scope},'{self.action}'"
        decide = f"cairn.chat_decide({args},{self.question['revision']},"
        self.yes, self.no = decide + "'accept')", decide + "'decline')"
        self.resolve = f"cairn.chat_resolve({args})"
        self.status = f"cairn.chat_status('{game}','{self.action}')"
        self.by_request = f"cairn.chat_status('{game}','{request}')"

    def finish(self):
        check(chat(self.yes), "accepted")
        ack(chat(self.resolve))
        result = check(chat(self.status), "settled")
        assert result["receipt"]["receipt_de"].strip(), result
        return result


def adventure(game):
    # Play exclusively through the chat role. The admin only checks balances
    # and counts after the corresponding public receipts have been read.
    balance = f"SELECT coins FROM cairn.campaigns WHERE id='{game}';"
    initial = int(run(balance))
    version = 1
    for topic, option, data, events in [
        ("character", "ready", {}, 1),
        ("world", "world_village", {"name": "Waldau", "description": "Dorf am Wald"}, 2),
        ("world", "world_market", {}, 2),
        ("world", "world_road", {"name": "Steinfurt", "description": "Flacher Fluss"}, 2),
        ("world", "world_quest", {}, 2),
        ("travel", "travel", {"to": "ford"}, 1),
        ("world", "world_milestone", {}, 1),
        ("travel", "travel", {"to": "village"}, 1),
        ("quests", "quest_claim", {"key": "crossing"}, 1),
        ("world", "world_gift", {}, 1),
        ("quests", "loot_claim", {"key": "thanks"}, 1),
        ("travel", "travel", {"to": "ford"}, 1),
        ("world", "world_encounter", {}, 1),
    ]:
        action = Action(game, version, topic, option, data)
        settled = action.finish()
        version += events
        assert settled["current_version"] == version, (option, settled)
        assert settled["receipt"]["event_count"] == events, settled
        changes = settled["receipt"]["changes"]
        if option == "travel":
            assert changes["minutes"] == 60 and changes["place_key"][1] == data["to"], settled
        if option in ("quest_claim", "loot_claim"):
            ack(chat(action.resolve))
            expected = [initial, initial + 2] if option == "quest_claim" else [initial + 2, initial + 3]
            assert changes["gold"] == expected and int(run(balance)) == expected[1], settled

    # The wolf can win initiative and cause an immediate injury or death.
    # In all cases a pending decision must exclude ordinary travel.
    travel = chat(f"cairn.chat_view('{game}','travel')")
    assert (travel.get("mandatory_action") in ("combat", "critical", "mortal", "dead", "release")
            or travel.get("code") == "MANDATORY_ACTION"), travel
    assert not any(o["option"] == "travel" for o in travel.get("available", [])), travel
    assert int(run(f"SELECT count(*) FROM cairn.events WHERE campaign_id='{game}';")) == version + 1
    return version


def creation():
    start = chat("cairn.chat_start()")
    assert start["api_version"] == 25 and start["open_games"] == [], start
    game = start["new_id"]
    initial = (game, -1, "creation", "start",
               {"name": "Ödland", "hero": "Mara", "difficulty": "mittel", "narration": "Brücke"})
    declined = Action(*initial)
    winner, loser = race(declined.no, declined.yes)
    check(winner, "declined")
    assert loser.get("ok") is False, loser
    check(chat(declined.status), "declined")
    assert run(f"SELECT count(*) FROM cairn.campaigns WHERE id='{game}';") == "0"

    action = Action(*initial)
    for lookup in (action.by_request, action.offer):
        assert check(chat(lookup), "offered")["action_id"] == action.action

    # A rolls back. A resolve inside a savepoint must see the same outer xid.
    reply, blocked = interrupted(f"SELECT {action.yes}; SAVEPOINT inner_step; SELECT {action.resolve};")
    check(reply, "accepted")
    separate(blocked)
    check(chat(action.status), "offered")

    # A commits, the reply is lost. Concurrent refusal cannot undo consent.
    winner, loser = race(action.yes, action.no)
    check(winner, "accepted")
    assert loser.get("ok") is False, loser
    check(chat(action.status), "accepted")
    assert check(chat(f"cairn.chat_status('{game}')"), "accepted")["action_id"] == action.action
    check(chat(action.yes), "accepted")

    # B races a retry. C is interrupted and repeated after B has committed.
    for result in race(action.resolve, action.resolve):
        ack(result)
    lost, = interrupted(f"SELECT {action.status};")
    created = check(chat(action.status), "settled")
    assert created["receipt"] and lost["receipt"] == created["receipt"]
    assert created["current_version"] == 1
    assert run(f"SELECT count(*) FROM cairn.events WHERE campaign_id='{game}';") == "2"

    version = adventure(game)
    ack(chat(action.resolve))
    later = check(chat(action.status), "settled")
    assert later["current_version"] == version
    assert later["receipt"] == created["receipt"] and later["receipt"]["version"] == 1
    index = check(chat(f"cairn.chat_status('{game}')"), "index")
    assert not index["complete"] and index["cursor"] == len(index["receipts"]) == 10
    page = check(chat(f"cairn.chat_view('{game}','receipts',{index['cursor']})"), "index")
    assert page["complete"] and page["cursor"] is None
    ids = [row["action_id"] for row in index["receipts"] + page["receipts"]]
    assert len(set(ids)) == len(ids) == 14 and ids[-1] == action.action, ids
    assert declined.action not in ids
    check(chat(declined.status), "declined")
    print("Creation, consent races, concurrent settlement, quest, wolf and delayed recovery passed.")


def retry_roll(game):
    assert json.loads(run(f"SELECT cairn.chat_enroll('{game}');"))["ok"]
    action = Action(game, 1, "character", "roll", {})
    interrupted(f"SELECT {action.yes}; COMMIT;")
    check(chat(action.status), "accepted")
    audit = f"""
        SELECT jsonb_build_object('draws',d.draws,'dice',e.result->'dice',
               'attributes',e.result->'d20','outcome',e.result->'outcome')
          FROM cairn.chat_decisions d JOIN cairn.events e
            ON e.campaign_id=d.game_id AND e.version=2
         WHERE d.game_id='{game}' AND d.action_id='{action.action}';
    """
    # B rolls back after the admin has captured the actual private audit.
    first, blocked, before = map(json.loads, run(f"""
        BEGIN; {CHAT} SELECT setseed(-0.75); SELECT {action.resolve};
        SAVEPOINT readback;
        SELECT jsonb_build_array({action.status},cairn.chat_view('{game}','character'),
            cairn.chat_start(),{action.resolve},{action.yes},{action.offer});
        RESET ROLE; {audit} ROLLBACK;
    """).splitlines())
    ack(first)
    for reply in blocked:
        separate(reply)
    check(chat(action.status), "accepted")
    assert run(audit) == ""
    assert run(f"SELECT version FROM cairn.campaigns WHERE id='{game}';") == "1"
    committed, = interrupted(f"SELECT setseed(0.75); SELECT {action.resolve}; COMMIT;")
    ack(committed)
    after = json.loads(run(audit))
    assert before == after and len(after["draws"]) == 9, (before, after)
    assert after["outcome"] == "rolled"
    assert [d["face"] for d in after["draws"]] == [
        face for stat in ("str", "dex", "wil") for face in after["dice"][stat]]
    for stat in ("str", "dex", "wil"):
        assert sum(after["dice"][stat]) == after["attributes"][stat]
    settled = check(chat(action.status), "settled")
    assert settled["receipt"]["draws"] == after["draws"] and settled["current_version"] == 2
    print("Same nine draws, faces and attributes after rollback and retry with another seed.")

    closing = Action(game, 2, "character", "close", {})
    closed = closing.finish()
    assert closed["current_version"] == 3 and closed["mandatory_action"] == "closed"
    resume = chat("cairn.chat_start()")
    assert str(game) in {row["game"] for row in resume["closed_games"]}
    assert str(game) not in {row["game"] for row in resume["open_games"]}
    ack(chat(closing.resolve))
    ack(chat(action.resolve))
    later = check(chat(action.by_request), "settled")
    assert later["current_version"] == 3 and later["mandatory_action"] == "closed"
    assert later["receipt"] == settled["receipt"]
    assert check(chat(closing.status), "settled")["receipt"] == closed["receipt"]
    print("Closed legacy game retained both receipts and did not reopen.")


def food(night=False):
    # Reuse the API 22 town scenario with an origin and six occupied slots.
    # Only the synthetic setup and simulated passage of real time use admin rights.
    game = uuid4()
    run("""
        DO $fixture$
        DECLARE cid uuid:='GAME_ID';
        BEGIN
          PERFORM cairn.play(cid,-1,'abenteuer','Town','{"name":"Provisions","background":11,"difficulty":"mittel"}');
          UPDATE cairn.character_origins SET data=cairn.prepare_kit(data||'{"bonds":[],"questions":[]}'::jsonb,'["torch"]')
            WHERE campaign_id=cid;
          PERFORM cairn.play(cid,2,'finish','Start','{"hero":"Mara"}');
          UPDATE cairn.campaigns SET coins=14,supplies=0 WHERE id=cid;
          UPDATE cairn.fighters SET pack_fatigue=6-(SELECT item_slots FROM cairn.carry_state WHERE id=cid)
            WHERE campaign_id=cid;
          PERFORM cairn.play(cid,3,'location_add','Market','{"key":"a","name":"Market","description":"Stalls"}');
          PERFORM cairn.play(cid,4,'travel','First placement','{"to":"a"}');
          PERFORM cairn.play(cid,5,'npc_add','Ada','{"key":"ada","name":"Ada","description":"Food","location":"a"}');
          PERFORM cairn.play(cid,6,'shop_offer','Bundles','{"npc":"ada","product":"supplies","quantity":4,"pricing":"guide"}');
          IF NIGHT_WATCH THEN
            UPDATE cairn.campaigns SET elapsed_hours=16 WHERE id=cid;
            PERFORM cairn.play(cid,7,'wilderness','Forest','{"season":"summer"}');
          END IF;
          PERFORM cairn.chat_enroll(cid);
        END $fixture$;
    """.replace("GAME_ID", str(game)).replace("NIGHT_WATCH", str(night)))
    version = 8 if night else 7
    order = (game, version, "food", "buy", {"npc": "ada", "product": "supplies", "quantity": 1})
    snapshot = f"""
        SELECT jsonb_build_object('turn',cairn.turn(id),'hours',elapsed_hours,
            'events',(SELECT count(*) FROM cairn.events WHERE campaign_id='{game}'),
            'stock',(SELECT quantity FROM cairn.market_offers WHERE campaign_id='{game}'),
            'weather',(SELECT count(*) FROM cairn.weather_days WHERE campaign_id='{game}'))
          FROM cairn.campaigns WHERE id='{game}';
    """
    before = json.loads(run(snapshot))
    declined = Action(*order)
    refusal = check(chat(declined.no), "declined")
    assert refusal["message_de"] == "Du kaufst nichts. Du hast weiterhin 14 Gold und keine Rationen."
    assert chat(declined.resolve)["code"] == "NOT_ACCEPTED"
    assert json.loads(run(snapshot)) == before

    purchase = Action(*order)
    q = purchase.question
    assert purchase.action != declined.action and q["revision"] > declined.question["revision"]
    assert q["question_de"] == declined.question["question_de"]
    terms = {"merchant": "ada", "product": "supplies", "pricing": "guide", "packs": 1, "meals": 3, "gold": 10}
    assert all(q["terms"][k] == v for k, v in terms.items()), q
    expected = {"gold": [14, 4], "meals": [0, 3], "stock": [4, 3], "minutes": 480 if night else 0}
    if night:
        assert q["warnings_de"] and "8 Stunden" in q["question_de"]
        assert q["changes"]["resupply"]["missed_camp"] and before["weather"] == 1
    else:
        expected["slots"] = [6, 7]
        assert q["question_de"] == (
            "Ada bietet dir 3 Mahlzeiten als Bündel für 10 Gold an. Danach hast du 4 Gold, "
            "3 Mahlzeiten und 7 von 10 Plätzen belegt. Es vergeht keine Zeit. Kaufen?")
    assert all(q["changes"][k] == v for k, v in expected.items()), q
    check(chat(purchase.yes), "accepted")
    run(f"""UPDATE cairn.chat_decisions SET expires_at=clock_timestamp()-interval '1 minute'
            WHERE action_id='{purchase.action}' AND state='accepted';""")
    check(chat(purchase.by_request), "accepted")
    assert json.loads(run(snapshot)) == before
    ack(chat(purchase.resolve))
    receipt = check(chat(purchase.status), "settled")["receipt"]
    ack(chat(purchase.resolve))
    assert check(chat(purchase.by_request), "settled")["receipt"] == receipt
    check(chat(declined.status), "declined")
    assert receipt["result"]["outcome"] == "bought" and receipt["event_count"] == 1
    assert all(receipt["changes"][k] == v for k, v in expected.items()), receipt
    after = json.loads(run(snapshot))
    turn = after["turn"]
    assert turn["version"] == version + 1 and after["events"] == before["events"] + 1
    assert (turn["coins"], turn["supplies"], after["stock"]) == (4, 3, 3)
    assert turn["pack"]["used"] == q["changes"]["slots"][1]
    message = "Du hast bei Ada 3 Mahlzeiten für 10 Gold gekauft. Du hast noch 4 Gold."
    if night:
        assert after["hours"] == 24 and after["weather"] == 2 and turn["mandatory_action"] == "wild_event"
        assert turn["pack"]["deprived"] and turn["pack"]["fatigue"] > before["turn"]["pack"]["fatigue"]
        assert receipt["changes"]["fatigue"] == q["changes"]["fatigue"]
        assert len(receipt["events"]) == len(turn["wild"]["pending"]) == 1
        assert receipt["events"][0]["face"] == turn["wild"]["pending"][0]["face"]
        assert receipt["receipt_de"].startswith(message) and "8 Stunden" in receipt["receipt_de"]
    else:
        assert turn["clock"] == before["turn"]["clock"] and not receipt["draws"]
        assert receipt["receipt_de"] == message
    print("Night watch" if night else "Town", "refusal, purchase after accepted expiry and retry passed.")


def background():
    game = chat("cairn.chat_start()")["new_id"]
    menu = chat(f"cairn.chat_view('{game}','creation')")
    assert len(menu["backgrounds"]) == 20
    action = Action(game, -1, "creation", "abenteuer",
                    {"name": "Wald", "background": 11, "difficulty": "mittel", "narration": "Weg"})
    born = action.finish()
    assert born["current_version"] == 2 and born["mandatory_action"] == "origin", born
    assert born["receipt"]["event_count"] == 3 and len(born["receipt"]["draws"]) >= 20
    assert born["receipt"]["generation"] == 1
    view = chat(f"cairn.chat_view('{game}','character')")
    assert view["origin"]["id"] == 11 and len(view["origin"]["stories"]) == 2
    assert any(o["option"] == "finish" and "leave" in o["fields"] for o in view["forms"]), view
    assert not chat(f"cairn.chat_view('{game}','world')")["forms"]
    print("Background creation, draft and mandatory character choices passed.")


def other_dice():
    # Synthetic world facts are prepared by the test owner before enrollment.
    game = uuid4()
    run("""
        DO $fixture$
        DECLARE cid uuid:='GAME_ID';
        BEGIN
          PERFORM cairn.play(cid,-1,'start','Road','{"name":"Party","hero":"Mara"}');
          PERFORM cairn.play(cid,1,'ready','Begin');
          UPDATE cairn.campaigns SET coins=80 WHERE id=cid;
          PERFORM cairn.play(cid,2,'location_add','Inn','{"key":"a","name":"Inn","description":"Bed"}');
          PERFORM cairn.play(cid,3,'travel','Arrive','{"to":"a"}');
          PERFORM cairn.play(cid,4,'npc_add','Ida','{"key":"ida","name":"Ida","description":"Guide","location":"a"}');
          PERFORM cairn.play(cid,5,'npc_attitude','Friend','{"key":"ida","delta":1}');
          PERFORM cairn.lodging_offer(cid,6,'ida','private',true);
          PERFORM cairn.chat_enroll(cid);
        END $fixture$;
    """.replace("GAME_ID", str(game)))
    hire = Action(game, 7, "party", "hire", {"key": "ida", "name": "Ida", "role": "local_guide", "days": 2})
    hired = hire.finish()["receipt"]
    assert len(hired["draws"]) >= 4 and "ida" in hired["changes"]["party"], hired
    camp = Action(game, 8, "food", "camp",
                  {"npc": "ida", "room": "private", "safe_rest": True, "feed": ["board:ida"]})
    assert "ida" in camp.question["question_de"]
    assert camp.finish()["receipt"]["changes"]["minutes"] == 480

    game = uuid4()
    run("""
        DO $fixture$
        DECLARE cid uuid:='GAME_ID';
          foe jsonb:='{"name":"Scout","hp":90,"str":10,"wil":10,"armor":1,"die":4}';
        BEGIN
          PERFORM cairn.play(cid,-1,'start','Road','{"name":"Guards","hero":"Mara"}');
          PERFORM cairn.play(cid,1,'ready','Begin');
          UPDATE cairn.campaigns SET coins=20 WHERE id=cid;
          PERFORM cairn.play(cid,2,'hire','Guide','{"key":"ida","name":"Ida","role":"local_guide","days":1}');
          UPDATE cairn.allies SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
          UPDATE cairn.fighters SET unit=unit||'{"hp":50,"max_hp":50}' WHERE campaign_id=cid;
          PERFORM cairn.play(cid,3,'fight','Guards',jsonb_build_object('name','Guards','members',jsonb_build_object('a',foe,'b',foe)));
          PERFORM cairn.chat_enroll(cid);
        END $fixture$;
    """.replace("GAME_ID", str(game)))
    attack = Action(game, 4, "combat", "attack", {"target": "a", "support": {"ida": "b"}, "targets": {"a": "ida"}})
    check(chat(attack.yes), "accepted")
    # Discard B deliberately. Compare the actors, damage, targets, costs
    # and automatic enemy responses as well as the ordered faces.
    first, snapshot = run(f"""
        BEGIN; {CHAT} SELECT setseed(0.1); SELECT {attack.resolve}; RESET ROLE;
        SELECT receipt FROM cairn.chat_decisions WHERE action_id='{attack.action}'; ROLLBACK;
    """).splitlines()
    ack(json.loads(first))
    ack(json.loads(run(f"{CHAT} SELECT setseed(0.95); SELECT {attack.resolve};")))
    receipt = check(chat(attack.status), "settled")["receipt"]
    before = json.loads(snapshot)
    for field in ("draws", "changes", "receipt_de", "mandatory_action"):
        assert receipt[field] == before[field], field
    assert len(receipt["draws"]) >= 4 and set(receipt["result"]["attacks"]) == {"a", "b"}
    assert set(receipt["result"]["counters"]) == {"@", "ida"}
    assert receipt["result"]["counters"] == before["result"]["counters"]

    game = uuid4()
    run("""
        DO $fixture$
        DECLARE cid uuid:='GAME_ID';
        BEGIN
          PERFORM cairn.play(cid,-1,'start','Road','{"name":"Risk","hero":"Mara"}');
          PERFORM cairn.play(cid,1,'ready','Begin');
          PERFORM cairn.play(cid,2,'magic_find','Book','{"key":"mind","code":"read_mind"}');
          PERFORM cairn.play(cid,3,'deprive','Thirst','{"need":"water"}');
          PERFORM cairn.chat_enroll(cid);
        END $fixture$;
    """.replace("GAME_ID", str(game)))
    spell = Action(game, 4, "magic", "cast", {"key": "mind", "aloud": True, "risk": "injury", "hurt_die": 6})
    cast = spell.finish()["receipt"]
    assert cast["draws"][0]["die"] == 20 and "wil_save" in cast["result"], cast
    print("Hiring, room recipients, group combat rollback and spell passed.")


def upgrade():
    run("\n".join(migration(i) for i in range(1, 25)))
    game = uuid4()
    quote = json.loads(run(f"""
        SELECT cairn.create_campaign('{game}','Resume','Mara',1,1,0,'Road');
        SET ROLE {ROLES['cairn_player']};
        SELECT cairn.preview('{game}',0,'choose_difficulty','{{"difficulty":"leicht"}}');
    """).splitlines()[-1])
    reply = run(f"SET ROLE {ROLES['cairn_player']}; SELECT cairn.execute('{game}',0,'{quote['action_id']}');")
    assert json.loads(reply)["ok"]
    fixture = f"""
        SELECT to_jsonb(c) FROM cairn.campaigns c WHERE id='{game}';
        SELECT to_jsonb(e) FROM cairn.events e WHERE campaign_id='{game}' ORDER BY version;
        SELECT to_jsonb(q) FROM cairn.action_quotes q WHERE campaign_id='{game}';
    """
    old = run(fixture)
    run(migration(25))
    assert len(old.splitlines()) == 4 and run(fixture) == old
    print("Populated upgrade preserved the API 24 campaign, events and quote.")
    return game


def main():
    if not __debug__ or os.getenv("PGSERVICE") or os.getenv("PGHOSTADDR"):
        raise RuntimeError("Run without -O, PGSERVICE or PGHOSTADDR")
    roles = ", ".join(ROLES.values())
    if run(f"""SELECT inet_server_addr() IN ('127.0.0.1'::inet,'::1'::inet)
           AND current_database()='{ADMIN}' AND NOT EXISTS
           (SELECT FROM pg_roles WHERE rolname IN ({', '.join(map(repr, ROLES.values()))}));""", ADMIN) != "t":
        raise RuntimeError("Expected local codex_dev and unused QA roles")
    run(f"CREATE DATABASE {DB} TEMPLATE template0 ENCODING 'UTF8';", ADMIN)
    print("Isolated local database", DB, flush=True)
    try:
        game = upgrade()
        creation()
        retry_roll(game)
        food()
        food(night=True)
        background()
        other_dice()
    finally:
        run(f"DROP DATABASE {DB};", ADMIN)
        run(f"DROP ROLE IF EXISTS {roles};", ADMIN)
        print("Removed disposable database and roles.")


if __name__ == "__main__":
    main()
