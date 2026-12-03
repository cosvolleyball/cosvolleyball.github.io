"""Run with psql against a disposable local database with the site migration applied."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
import subprocess
from uuid import uuid4
from time import monotonic, sleep

if os.environ.get('PGHOST') not in ('localhost', '127.0.0.1'):
    raise SystemExit('Set PGHOST to the disposable local database.')
event, race_event, actor, invite = (str(uuid4()) for _ in range(4))
owner = f"set role authenticated; set request.jwt.claim.sub='{actor}'; "


def sql(query, expected_error=None):
    result = subprocess.run(['psql', '-XqAt', '-v', 'ON_ERROR_STOP=1'], input=query,
                            capture_output=True, text=True, timeout=15)
    if expected_error:
        assert result.returncode and expected_error in result.stderr, result.stderr
    elif result.returncode:
        raise RuntimeError(result.stderr)
    return result.stdout.strip()


def signup(name, key, token=invite, event_id=event):
    return (f"set role anon; select public.register_for_open_gym('{event_id}','Fixture',"
            f"'{name}@example.invalid',null,'cash','{token}','{key}')")


def race(*queries):
    with ThreadPoolExecutor(len(queries)) as pool:
        return list(pool.map(sql, queries))


def check_roster_import():
    # Hold the last signup uncommitted. Session startup must wait, then include
    # its newly confirmed player even when no matching profile existed before.
    holder = subprocess.Popen(['psql','-XqAt','-v','ON_ERROR_STOP=1'],
        stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    tag = 'phase2-roster-' + str(uuid4())
    waiter = None
    try:
        holder.stdin.write("begin; " + signup('roster-late',uuid4(),event_id=race_event) + ";\n\\echo LOCKED\n")
        holder.stdin.flush()
        for line in holder.stdout:
            if line.strip() == 'LOCKED':
                break
        else:
            raise RuntimeError(holder.stderr.read())
        # Isolate session, profiles and broadcast side effects in the fixture.
        statement = f"""begin; {owner} select public.tm_org_start_session('{race_event}',6::smallint);
            reset role;
            select count(*) from public.tm_session_players sp join public.tm_sessions s on s.id=sp.session_id
              join public.registrations r on r.id=sp.registration_id where s.event_id='{race_event}'
              and r.player_email='roster-late@example.invalid' and sp.attendance='present';
            rollback;"""
        waiter = subprocess.Popen(['psql','-XqAt','-v','ON_ERROR_STOP=1','-c',statement],
            stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env={**os.environ,'PGAPPNAME':tag})
        deadline=monotonic()+8
        while sql(f"select count(*) from pg_stat_activity where application_name='{tag}' and wait_event_type='Lock'")!='1':
            if waiter.poll() is not None or monotonic()>deadline:
                raise RuntimeError('Roster import did not wait for signup')
            sleep(0.025)
        _, errors = holder.communicate('commit;\n',timeout=10)
        assert holder.returncode==0, errors
        rows, errors = waiter.communicate(timeout=10)
        assert waiter.returncode==0 and rows.splitlines()[-1]=='1', (rows,errors)
    finally:
        for process in (holder,waiter):
            if process and process.poll() is None:
                process.kill()
                process.wait()


try:
    sql(f"""insert into auth.users(id) values('{actor}');
        insert into public.organizers(user_id) values('{actor}');
        insert into public.events(id,title,venue,starts_at,ends_at,capacity,status,visibility,invite_token)
        values('{event}','Integrity fixture','Gym',now()+interval '1 day',now()+interval '2 days',1,'published','private','{invite}');""")
    sql(f"""insert into public.events(id,title,venue,starts_at,ends_at,capacity,status)
        values('{race_event}','Capacity fixture','Gym',now(),now()+interval '1 day',1,'published')""")
    contenders = race(*(signup(f'claim{i}',uuid4(),event_id=race_event) for i in range(6)))
    assert sorted(json.loads(r)['status'] for r in contenders)==['registered']+['waitlisted']*5
    sql(owner+f"update public.events set capacity=7 where id='{race_event}'")
    check_roster_import()
    key = uuid4()
    first, retry = map(json.loads, race(signup('original',key),signup('original',key)))
    assert first == retry and first['status']=='registered' and 'manage_token' not in retry
    sql(signup('original',key,uuid4()), 'invitation')
    sql(signup('other',key), 'does not match')
    sql(signup('ORIGINAL',uuid4()), 'duplicate')
    original = first['id']
    token = sql(f"select manage_token from public.registrations where id='{original}'")
    sql(f"set role anon; select public.organizer_cancel_registration('{original}')", 'permission denied')
    sql(f"set role authenticated; select public.organizer_cancel_registration('{original}')", 'unavailable')
    sql(owner+f"update public.registrations set payment_status='paid' where id='{original}'")
    sql(owner+f"update public.events set price_cents=800 where id='{event}'")
    sql(owner+f"update public.registrations set actual_payment_method='venmo',attendance_status='present' where id='{original}'")
    assert sql(f"select paid_amount_cents from public.registrations where id='{original}'")=='500'
    # Returning a payment and marking a new payment uses the new fee.
    sql(owner+f"update public.registrations set payment_status='refunded' where id='{original}';"
        f"update public.registrations set payment_status='paid' where id='{original}'")
    assert sql(f"select paid_amount_cents from public.registrations where id='{original}'")=='800'
    wait = json.loads(sql(signup('waiting',uuid4())))
    assert wait['status']=='waitlisted'
    race(owner+f"select public.organizer_cancel_registration('{original}')",
         f"set role anon; select public.cancel_my_open_gym_registration('{token}')",
         *(signup(f'concurrent{i}',uuid4()) for i in range(5)))
    assert sql(f"select count(*) from public.registrations where event_id='{event}' and registration_status='registered'")=='1'
    assert sql(f"select registration_status from public.registrations where id='{wait['id']}'")=='registered'
    assert json.loads(sql(f"set role anon; select public.cancel_my_open_gym_registration('{token}')"))['already_cancelled']
    sql(signup('original',key), 'was cancelled')
    assert json.loads(sql(signup('original',uuid4())))['status']=='waitlisted'
    sql(f"""insert into public.registrations(event_id,player_name,player_email,payment_method,registration_status)
        values('{event}','Duplicate',' WAITING@example.invalid ','cash','waitlisted')""",'registrations_one_active_email')
    # A failed registration leaves capacity and existing records intact.
    sql(signup('invalid..email',uuid4()),'valid email')
    assert sql(f"select count(*) from public.registrations where event_id='{event}'")=='8'
    print('PASS receipt replay, duplicate constraint, capacity, ordered cancellation/promotion, access paid snapshots and queued roster import')
finally:
    sql(f"delete from public.registrations where event_id in ('{event}','{race_event}'); delete from public.events where id in ('{event}','{race_event}');"
        f"delete from public.event_audit_log where event_id in ('{event}','{race_event}'); delete from auth.users where id='{actor}';")
