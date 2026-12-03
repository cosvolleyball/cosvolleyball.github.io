"""Run with psql against a disposable local database with the site migration applied."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
import subprocess
from uuid import uuid4

if os.environ.get('PGHOST') not in ('localhost', '127.0.0.1'):
    raise SystemExit('Set PGHOST to the disposable local database.')
event, actor, invite = (str(uuid4()) for _ in range(3))
owner = f"set role authenticated; set request.jwt.claim.sub='{actor}'; "


def sql(query, expected_error=None):
    result = subprocess.run(['psql', '-XqAt', '-v', 'ON_ERROR_STOP=1'], input=query,
                            capture_output=True, text=True, timeout=15)
    if expected_error:
        assert result.returncode and expected_error in result.stderr, result.stderr
    elif result.returncode:
        raise RuntimeError(result.stderr)
    return result.stdout.strip()


def signup(name, key, token=invite):
    return (f"set role anon; select public.register_for_open_gym('{event}','Fixture',"
            f"'{name}@example.invalid',null,'cash','{token}','{key}')")


def race(*queries):
    with ThreadPoolExecutor(len(queries)) as pool:
        return list(pool.map(sql, queries))


try:
    sql(f"""insert into auth.users(id) values('{actor}');
        insert into public.organizers(user_id) values('{actor}');
        insert into public.events(id,title,venue,starts_at,ends_at,capacity,status,visibility,invite_token)
        values('{event}','Integrity fixture','Gym',now()+interval '1 day',now()+interval '2 days',1,'published','private','{invite}');""")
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
    print('PASS receipt replay, duplicate constraint, capacity, ordered cancellation/promotion, access and paid snapshots')
finally:
    sql(f"delete from public.registrations where event_id='{event}'; delete from public.events where id='{event}';"
        f"delete from public.event_audit_log where event_id='{event}'; delete from auth.users where id='{actor}';")
