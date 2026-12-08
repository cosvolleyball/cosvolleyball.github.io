"""Exercise the real pickup RPCs from concurrent sessions in an isolated PostgreSQL database."""
import json
import os
import subprocess
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from time import time
from uuid import uuid4

database = os.environ["PICKUP_TEST_DATABASE"]
if not database.startswith("pickup_"):
    raise SystemExit("Set PICKUP_TEST_DATABASE to a disposable pickup_* database.")
organizer = "74444444-4444-4444-8444-444444444444"
token = "7" * 64
second = "8" * 64


def query(sql):
    return subprocess.run(
        ["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", database],
        input=sql, text=True, capture_output=True, check=True,
    ).stdout.strip()


def literal(value):
    return "null" if value is None else "'" + str(value).replace("'", "''") + "'"


def request_id():
    stamp = f"{int(time() * 1000):012x}"
    return f"{stamp[:8]}-{stamp[8:]}-7{str(uuid4())[15:]}"


def act(name, sid=None, payload=None, browser=token, admin=False, key=None):
    role = "authenticated" if admin else "anon"
    uid = organizer if admin else ""
    args = ", ".join(map(literal, [name, sid, key or request_id(), browser, json.dumps(payload or {})]))
    sql = f"set role {role}; set request.jwt.claim.sub='{uid}'; select public.pickup_action({args});"
    try:
        return json.loads(query(sql))
    except subprocess.CalledProcessError as error:
        if any(message in error.stderr for message in ("already running", "ended or changed", "profile changed")):
            return {"ok": False, "error": error.stderr.splitlines()[0]}
        raise


def race(*operations):
    ready = Barrier(len(operations))

    def run(operation):
        ready.wait(timeout=10)
        return operation()

    with ThreadPoolExecutor(max_workers=len(operations)) as pool:
        return list(pool.map(run, operations))


def snapshot():
    return json.loads(query("set role anon; select public.pickup_read();"))


def team(number):
    return next(t["id"] for t in snapshot()["teams"] if t["number"] == number)


if snapshot()["session"] is not None:
    raise SystemExit("Use a fresh database without an active session.")
query(f"insert into auth.users(id) values ('{organizer}'); "
      f"insert into public.organizers(user_id) values ('{organizer}');")
player_ids = json.loads(query("""
    with added as (
      insert into pickup_internal.players(first_name,last_name)
        select 'Concurrency', lpad(n::text,2,'0') from generate_series(1,24) n returning id,last_name
    ) select json_agg(id order by last_name) from added;
"""))

try:
    applicant = {"first": "Concurrent Request", "pin": "0123"}
    same_key = request_id()
    results = race(
        lambda: act("request_profile", payload=applicant, key=same_key),
        lambda: act("request_profile", payload=applicant, key=same_key),
        lambda: act("request_profile", payload={**applicant, "pin": "0124"}, browser=second),
    )
    assert all(result["ok"] for result in results), results
    assert query("select count(*) from pickup_internal.requests where first_name='Concurrent Request';") == "2"
    edit = {"player": player_ids[0], "first": "Concurrency", "version": 0}
    results = race(
        lambda: act("edit_profile", payload={**edit, "last": "Edit A"}, admin=True),
        lambda: act("edit_profile", payload={**edit, "last": "Edit B"}, admin=True, browser=second),
    )
    assert sum(result["ok"] for result in results) == 1, results
    starts = race(lambda: act("start", admin=True), lambda: act("start", admin=True, browser=second))
    assert sum(result["ok"] for result in starts) == 1, starts
    sid = next(result["session"] for result in starts if result["ok"])
    one, two = team(1), team(2)
    results = race(
        lambda: act("join", sid, {"team": one, "players": player_ids[:3]}),
        lambda: act("join", sid, {"team": two, "players": player_ids[2:5]}, second),
    )
    assert sum(r["ok"] for r in results) == 1, results
    assert snapshot()["session"]["occupied"] == 1
    front = snapshot()["session"]["front"]
    assert front == (one if results[0]["ok"] else two)
    assert sum(len(t["players"]) for t in snapshot()["teams"]) == 3

    # Two disjoint groups contend for the last three slots. The rejected group must have no spots.
    results = race(
        lambda: act("join", sid, {"team": front, "players": player_ids[6:9]}),
        lambda: act("join", sid, {"team": front, "players": player_ids[9:12]}, second),
    )
    assert sum(r["ok"] for r in results) == 1, results
    assert snapshot()["session"]["front_room"] == 0
    second_team = team(5)
    assert act("join", sid, {"team": second_team, "players": player_ids[12:18]})["ok"]

    revision = snapshot()["session"]["revision"]
    payload = {"target": front, "revision": revision, "pin": "6789"}
    same_key = uuid4()
    results = race(
        lambda: act("next", sid, payload, key=same_key),
        lambda: act("next", sid, payload, key=same_key),
        lambda: act("next", sid, payload, second),
    )
    assert snapshot()["session"]["calls"] == 1, results
    assert results[0] == results[1], results
    assert results[0]["ok"] != results[2]["ok"], results
    assert snapshot()["session"]["front"] == second_team
    assert act("close", sid, admin=True)["ok"]
    stale = snapshot()["session"]
    results = race(
        lambda: act("end", sid, {"confirm": True, "revision": stale["revision"]}, admin=True),
        lambda: act("next", sid, {"target": second_team, "revision": stale["revision"], "pin": "6789"}, second),
    )
    assert sum(result["ok"] for result in results) == 1, results
    if results[1]["ok"]:
        assert "queue changed" in results[0]["error"], results
        revision = snapshot()["session"]["revision"]
        assert act("end", sid, {"confirm": True, "revision": revision}, admin=True)["ok"]
    assert snapshot()["session"] is None, results
    assert query("select count(*) from pickup_internal.receipts;") == "0"
    fresh = act("start", admin=True)["session"]
    assert not act("join", sid, {"team": one, "players": player_ids[:3]})["ok"]
    assert snapshot()["session"]["id"] == fresh
    print("Concurrent same-name intake, edit versions, singleton start, last-slot contention, Next retries and End passed.")
finally:
    # Only synthetic data in the isolated test database.
    query("delete from pickup_internal.sessions; delete from pickup_internal.limits; "
          "delete from pickup_internal.requests where first_name='Concurrent Request'; "
          "delete from pickup_internal.players where first_name='Concurrency'; "
          f"delete from public.organizers where user_id='{organizer}'; "
          f"delete from auth.users where id='{organizer}';")
