\set ON_ERROR_STOP on
begin;

-- Run on a fresh isolated database only. Roll back every fixture and test action.
insert into auth.users(id) values ('71111111-1111-4111-8111-111111111111');
insert into public.organizers(user_id) values ('71111111-1111-4111-8111-111111111111');

create function pg_temp.expect(ok boolean, message text) returns void language plpgsql as $$
begin
  if ok is distinct from true then raise exception 'Assertion failed: %',message; end if;
end
$$;

create function pg_temp.request_uuid(age interval default interval '0') returns uuid language sql as $$
  select (substr(ms,1,8) || '-' || substr(ms,9) || '-7' || substr(gen_random_uuid()::text,16))::uuid
  from (select lpad(to_hex(floor(extract(epoch from clock_timestamp()-age)*1000)::bigint),12,'0') as ms) x
$$;

create function pg_temp.act(verb text, payload jsonb default '{}', token text default repeat('a',64),
  request_key uuid default pg_temp.request_uuid(), sid uuid default null)
returns jsonb language plpgsql as $$
declare
  state jsonb := public.pickup_read()->'session';
  old_signup jsonb;
begin
  if verb in ('end','active_profile') and not (payload ? 'revision') then
    payload := payload || jsonb_build_object('revision',state->'revision');
  end if;
  if verb in ('edit_profile','active_profile','reset_pin') and not (payload ? 'version') then
    select p into old_signup from generate_series(0,80,40) page,
      lateral jsonb_array_elements(public.pickup_directory('',page,'admin')) p
      where p->'id'=payload->'player';
    payload := payload || jsonb_build_object('version',old_signup->'version');
  end if;
  if verb in ('leave','move','withdraw_sub') and not (payload ? 'membership') then
    select p into old_signup from jsonb_array_elements(public.pickup_directory('',0,'manage')) p
      where p->'id'=payload->'player';
    payload := payload || jsonb_build_object('membership',old_signup->
      case when verb='withdraw_sub' then 'sub_membership' else 'membership' end);
  end if;
  return public.pickup_action(verb,case when verb='start' then sid else coalesce(sid,(state->>'id')::uuid) end,
    request_key,token,payload);
end
$$;

create function pg_temp.require_success(verb text, payload jsonb default '{}', token text default repeat('a',64),
  request_key uuid default pg_temp.request_uuid(), sid uuid default null)
returns jsonb language plpgsql as $$
declare result jsonb;
begin
  result := pg_temp.act(verb,payload,token,request_key,sid);
  if (result->>'ok')::boolean is distinct from true then raise exception '% failed: %',verb,result; end if;
  return result;
end
$$;

create function pg_temp.fail(verb text, payload jsonb default '{}', token text default repeat('a',64),
  must_contain text default null, sid uuid default null)
returns void language plpgsql as $$
declare result jsonb;
begin
  begin
    result := pg_temp.act(verb,payload,token,pg_temp.request_uuid(),sid);
  exception when raise_exception then
    result := jsonb_build_object('ok',false,'error',sqlerrm);
  end;
  perform pg_temp.expect(result->>'ok'='false' and
    (must_contain is null or strpos(result->>'error',must_contain)>0),
    'expected failure of ' || verb || ': ' || result::text);
end
$$;

create function pg_temp.progress(verb text, pin text default '6789', token text default repeat('a',64))
returns jsonb language sql as $$
  select pg_temp.act(verb,jsonb_build_object(
    'target',public.pickup_read()->'session'->case when verb='previous' then 'undo' else 'front' end,
    'revision',public.pickup_read()->'session'->'revision','pin',pin
  ),token)
$$;

create function pg_temp.team(n integer) returns uuid language sql as $$
  select (t->>'id')::uuid from jsonb_array_elements(public.pickup_read()->'teams') t
  where (t->>'number')::integer=n
$$;
-- Gameplay tests resolve fixture identities independently of public eligibility.
create function pg_temp.player(n integer) returns uuid language sql security definer set search_path = '' as $$
  select id from pickup_internal.players where first_name='Fixture' and last_name='Number ' || lpad(n::text,2,'0')
$$;
create function pg_temp.join_team(t uuid, a integer, b integer, token text default repeat('a',64))
returns jsonb language sql as $$
  select pg_temp.require_success('join',jsonb_build_object('team',t,'players',
    (select jsonb_agg(pg_temp.player(i)) from generate_series(a,b) i)),token)
$$;
create function pg_temp.account(role_name text, uid text default '') returns void language plpgsql as $$
begin
  perform set_config('role',role_name,true);
  perform set_config('request.jwt.claim.sub',uid,true);
end
$$;

select pg_temp.expect(not exists(
  select 1 from pg_class c join pg_namespace n on n.oid=c.relnamespace
  where n.nspname='pickup_internal' and c.relkind='r' and
    (not c.relrowsecurity or has_table_privilege('anon',c.oid,'SELECT,INSERT,UPDATE,DELETE')
      or has_table_privilege('authenticated',c.oid,'SELECT,INSERT,UPDATE,DELETE'))
), 'all internal tables have RLS and no direct browser access');
select pg_temp.expect(not exists(
  select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='pickup_internal' and
    (has_function_privilege('anon',p.oid,'EXECUTE') or has_function_privilege('authenticated',p.oid,'EXECUTE'))
), 'private helpers are not executable by browser roles');
select pg_temp.account('anon');
select pg_temp.expect(not has_schema_privilege('pickup_internal','USAGE'), 'anonymous schema access denied');
select pg_temp.expect(not has_table_privilege((select c.oid from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='pickup_internal' and c.relname='credentials'),'SELECT'), 'anonymous credential reads denied');
select pg_temp.expect(not has_function_privilege((select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='pickup_internal' and p.proname='hash_pin'),'EXECUTE'), 'anonymous private function denied');
select pg_temp.fail('start','{}',repeat('a',64),'Organizer');
do $$ begin
  perform public.pickup_directory('' ,0,'requests',null);
  raise exception 'Read unexpectedly succeeded';
exception when raise_exception then
  if sqlerrm <> 'Organizer access required.' then raise; end if;
end $$;
select pg_temp.require_success('request_profile','{"first":" Mia ","last":"Martinez","nickname":"Sky Box","pin":"0042"}');
select pg_temp.require_success('request_profile','{"first":"Mia","last":"martinez","nickname":"sky box","pin":"1234"}',repeat('b',64));
select pg_temp.expect(public.pickup_directory('Mia',0,'join',gen_random_uuid())='[]', 'picker requires a live team');
select pg_temp.expect((public.pickup_read()->>'pending') is null, 'pending count hidden');
select pg_temp.fail('request_profile','{"first":"Bad","last":"Pin","pin":"123"}',repeat('a',64),'four-digit');
select pg_temp.account('authenticated','72222222-2222-4222-8222-222222222222');
select pg_temp.fail('create_profile','{"first":"Not","last":"Organizer","pin":"1122"}',repeat('a',64),'Organizer');
select pg_temp.fail('shared_pin','{"pin":"0012"}',repeat('a',64),'Organizer');
select pg_temp.expect(not has_schema_privilege('pickup_internal','USAGE'), 'non-organizer schema access denied');
select pg_temp.account('authenticated','71111111-1111-4111-8111-111111111111');
select pg_temp.expect((public.pickup_read()->>'pending')::int=2, 'separate same-name requests are retained');
select pg_temp.require_success('approve_profile',jsonb_build_object('request',(
  select p->'id' from jsonb_array_elements(public.pickup_directory('',0,'requests')) p
  where p->>'name'='Mia Martinez (Sky Box)')));
select pg_temp.expect(jsonb_array_length(public.pickup_directory('MIA',0,'admin'))=1, 'approval creates a directory profile');
select pg_temp.expect((public.pickup_read()->>'pending')::int=1, 'approval consumes only its pending request');
select pg_temp.fail('approve_profile',jsonb_build_object('request',public.pickup_directory('',0,'requests')->0->'id'),
  repeat('a',64),'display name');
select pg_temp.require_success('reject_profile',jsonb_build_object('request',public.pickup_directory('',0,'requests')->0->'id'));
select pg_temp.fail('create_profile','{"first":"mia","last":"Martinez","nickname":"sky box","pin":"0009"}',repeat('a',64),'display name');
select pg_temp.require_success('create_profile','{"first":"Mia","last":"Martinez","pin":"0043"}');
select pg_temp.expect(jsonb_array_length(public.pickup_directory('Mia',0,'admin'))=2,
  'identical first and last name with a distinguishable nickname');
select pg_temp.expect(public.pickup_directory('Mia')='[]', 'legacy public listing is disabled');
do $$ begin
  for i in 1..42 loop
    perform pg_temp.require_success('create_profile',jsonb_build_object(
      'first','Fixture','last','Number ' || lpad(i::text,2,'0'),'pin','0042'));
  end loop;
end $$;
select pg_temp.expect(jsonb_array_length(public.pickup_directory('Fixture',0,'admin'))=41
  and jsonb_array_length(public.pickup_directory('Fixture',40,'admin'))=2, 'directory pagination across 40');

select pg_temp.require_success('start','{}',repeat('a',64),pg_temp.request_uuid());
select pg_temp.expect(public.pickup_read()->'session'->>'total'='4','four initial placeholders');
select pg_temp.fail('start','{}',repeat('c',64),'already running');

savepoint player_privacy;
do $$
declare
  owner text := repeat('a',64);
  actor text := '71111111-1111-4111-8111-111111111111';
  outsider text := '72222222-2222-4222-8222-222222222222';
  team uuid := pg_temp.team(1);
  player uuid;
  substitute uuid;
  rows jsonb;
begin
  perform pg_temp.require_success('create_profile','{"first":"Private","last":"Substitute","nickname":"High Five","pin":"0042"}');
  perform pg_temp.fail('create_profile','{"first":"Other","last":"Person","nickname":"high five","pin":"0042"}',owner,'display name');
  perform pg_temp.fail('create_profile','{"first":"High","last":"Five","pin":"0042"}',owner,'display name');
  substitute := (public.pickup_directory('Private Substitute',0,'admin')->0->>'id')::uuid;
  perform pg_temp.require_success('active_profile',jsonb_build_object('player',substitute,'active',false));
  perform pg_temp.require_success('create_profile','{"first":"High","last":"Five","pin":"0042"}');
  perform pg_temp.fail('active_profile',jsonb_build_object('player',substitute,'active',true),owner,'display name');
  perform pg_temp.fail('edit_profile',jsonb_build_object(
    'player',public.pickup_directory('High Five',0,'admin')->0->'id','first','Other','nickname','sky box'),owner,'display name');
  perform pg_temp.require_success('active_profile',jsonb_build_object(
    'player',public.pickup_directory('High Five',0,'admin')->0->'id','active',false));
  perform pg_temp.require_success('active_profile',jsonb_build_object('player',substitute,'active',true));

  perform pg_temp.account('authenticated',outsider);
  begin
    perform public.pickup_directory('',0,'admin');
    raise exception 'Read unexpectedly succeeded';
  exception when raise_exception then
    if sqlerrm <> 'Organizer access required.' then raise; end if;
  end;
  perform pg_temp.account('anon');
  perform pg_temp.expect(public.pickup_directory('Mia',0,'join',gen_random_uuid())='[]', 'invalid team cannot list profiles');
  rows := public.pickup_directory('Mia',0,'join',team);
  perform pg_temp.expect(jsonb_array_length(rows)=1 and rows->0->>'name'='Mia Martinez',
    'legal-name search only finds the profile using that public name');
  rows := public.pickup_directory('sky box',0,'join',team);
  select (r->>'id')::uuid into player from jsonb_array_elements(rows) r where r->>'name'='Sky Box';
  perform pg_temp.expect(rows @> jsonb_build_array(jsonb_build_object('id',player,'name','Sky Box'))
    and ((select r from jsonb_array_elements(rows) r where r->>'name'='Sky Box')-'id'-'name')='{}',
    'picker returns only the player ID and nickname');
  perform pg_temp.expect(public.pickup_signup_status(team,'join',array[player])->'labels'
    =jsonb_build_object(player::text,'Sky Box')
    and public.pickup_signup_status(gen_random_uuid(),'join',array[player])->'labels'='{}',
    'signup status only returns the public label for an eligible selection on a valid team');
  perform pg_temp.require_success('join',jsonb_build_object('team',team,'players',jsonb_build_array(player)));
  perform pg_temp.expect(public.pickup_directory('sky box',0,'join',team) @> jsonb_build_array(jsonb_build_object('id',player)) is false,
    'a signed-up player cannot be selected again');
  perform pg_temp.expect(public.pickup_signup_status(team,'join',array[player])->'labels'='{}'
    and public.pickup_signup_status(team,'sub',array[substitute])->'labels'=jsonb_build_object(substitute::text,'High Five'),
    'signup status omits ineligible IDs and uses the public label for substitutions');
  perform pg_temp.expect(public.pickup_directory('Private Substitute',0,'sub',team)='[]'
    and public.pickup_directory('High Five',0,'sub',team)=jsonb_build_array(jsonb_build_object('id',substitute,'name','High Five')),
    'substitute search uses the same public label');
  perform pg_temp.require_success('sub',jsonb_build_object('team',team,'player',substitute));
  perform pg_temp.expect(public.pickup_read()->'up_next'->'players' @> '[{"name":"Sky Box"},{"name":"High Five","sub":true}]'
    and public.pickup_read(null,0,true)->'teams'->0->'players' @> '[{"name":"Sky Box"},{"name":"High Five","sub":true}]'
    and public.pickup_owned(owner)->'rows' @> '[{"name":"Sky Box"},{"name":"High Five","sub":true}]'
    and public.pickup_directory('High Five',0,'manage')->0->>'name'='High Five'
    and public.pickup_directory('Private Substitute',0,'manage')='[]',
    'queue, display, owned signups and signup management all use public labels');
  perform pg_temp.account('authenticated',actor);
  perform pg_temp.require_success('close');
  perform pg_temp.account('anon');
  perform pg_temp.expect(public.pickup_directory('',0,'join',pg_temp.team(2))='[]',
    'closed regular registration does not return choices');
end $$;
rollback to savepoint player_privacy;

select pg_temp.account('anon');
select pg_temp.join_team(pg_temp.team(3),1,1);
select pg_temp.expect(public.pickup_read()->'session'->>'front_number'='3' and
  public.pickup_read()->'session'->>'total'='7','later team retains preceding empty placeholders and four tails');
select pg_temp.expect(public.pickup_owned('invalid')->'rows'='[]','invalid ownership token claims nothing');
select pg_temp.fail('join',jsonb_build_object('team',pg_temp.team(1),'players',jsonb_build_array(pg_temp.player(2),pg_temp.player(1))),
  repeat('a',64),'Nobody was added');
select pg_temp.expect(public.pickup_read()->'session'->>'occupied'='1','conflict rolls back whole group');
select pg_temp.expect(pg_temp.progress('next')->>'ok'='false','failed advance cannot remove earlier placeholders');
select pg_temp.expect(public.pickup_read()->'session'->>'total'='7','leading placeholders preserved after failed call');
select pg_temp.expect(pg_temp.progress('skip')->>'ok'='false','only occupied team cannot skip');
select pg_temp.join_team(pg_temp.team(4),2,3,repeat('b',64));
select pg_temp.expect(pg_temp.progress('skip','6789',repeat('c',64))->>'ok'='false','shared PIN cannot authorize skip');
select pg_temp.require_success('sub',jsonb_build_object('team',pg_temp.team(3),'player',pg_temp.player(2)),repeat('b',64));
select pg_temp.expect(pg_temp.progress('skip')->>'ok'='true','forming browser can skip incomplete team');
select pg_temp.expect(public.pickup_read()->'session'->>'front_number'='4','skip moves behind next occupied');
select pg_temp.expect(jsonb_array_length(public.pickup_owned(repeat('b',64))->'rows')=2,'skip clears sub while regular signup remains');
select pg_temp.fail('move',jsonb_build_object('player',pg_temp.player(2),'from_team',pg_temp.team(4),'team',pg_temp.team(3),'pin','0000'),
  repeat('c',64),'incorrect');
select pg_temp.require_success('move',jsonb_build_object('player',pg_temp.player(2),'from_team',pg_temp.team(4),'team',pg_temp.team(3),'pin','0042'),repeat('c',64));
select pg_temp.expect(jsonb_array_length(public.pickup_owned(repeat('b',64))->'rows')=1 and
  jsonb_array_length(public.pickup_owned(repeat('c',64))->'rows')=1,'personal PIN transfer moves just one ownership');
select pg_temp.fail('leave',jsonb_build_object('player',pg_temp.player(2),'from_team',pg_temp.team(4)),
  repeat('c',64),'signup changed');

select pg_temp.account('authenticated','71111111-1111-4111-8111-111111111111');
select pg_temp.require_success('close');
select pg_temp.require_success('pause');
select pg_temp.account('anon');
select pg_temp.fail('move',jsonb_build_object('player',pg_temp.player(2),'from_team',pg_temp.team(3),'team',pg_temp.team(4)),repeat('c',64),'paused');
select pg_temp.require_success('request_profile','{"first":"During","last":"Pause","pin":"0021"}',repeat('d',64));
select pg_temp.account('authenticated','71111111-1111-4111-8111-111111111111');
select pg_temp.require_success('resume');
select pg_temp.account('anon');
select pg_temp.fail('join',jsonb_build_object('team',pg_temp.team(1),'players',jsonb_build_array(pg_temp.player(4))),
  repeat('c',64),'closed');
select pg_temp.fail('move',jsonb_build_object('player',pg_temp.player(2),'from_team',pg_temp.team(3),'team',pg_temp.team(5)),
  repeat('c',64),'occupied teams');
select pg_temp.require_success('sub',jsonb_build_object('team',pg_temp.team(4),'player',pg_temp.player(4)),repeat('d',64));
select pg_temp.require_success('withdraw_sub',jsonb_build_object('player',pg_temp.player(4),'from_team',pg_temp.team(4),'pin','0042'),repeat('e',64));
select pg_temp.require_success('move',jsonb_build_object('player',pg_temp.player(2),'from_team',pg_temp.team(3),'team',pg_temp.team(4)),repeat('c',64));

select pg_temp.account('authenticated','71111111-1111-4111-8111-111111111111');
select pg_temp.require_success('reopen');
select pg_temp.join_team(pg_temp.team(4),5,7);
select pg_temp.require_success('sub',jsonb_build_object('team',pg_temp.team(4),'player',pg_temp.player(1)));
select pg_temp.expect(jsonb_array_length(public.pickup_read(null,0,true)->'teams')=2,'TV shows occupied teams only');
select pg_temp.expect(pg_temp.progress('next')->>'ok'='true','call full roster, including a substitute');
select pg_temp.expect(public.pickup_read()->'session'->>'calls'='1' and pg_temp.team(1) is null
  and pg_temp.team(2) is null and pg_temp.team(3) is not null,'call drops only leading placeholders and called team');
select pg_temp.expect((public.pickup_owned(repeat('a',64))->'rows'->0->>'id')::uuid=pg_temp.player(1),'called substitute retains original signup');
select pg_temp.fail('sub',jsonb_build_object('team',pg_temp.team(3),'player',pg_temp.player(5)),repeat('c',64),'eligible');
select pg_temp.expect(pg_temp.progress('previous')->>'ok'='true','undo restores call, cooldown and ownership');
select pg_temp.expect(pg_temp.progress('previous')->>'ok'='false','undo consumed');
select pg_temp.expect(pg_temp.team(4) is not null and public.pickup_read()->'session'->>'calls'='0','undo does not resurrect discarded placeholders');
select pg_temp.expect(jsonb_array_length(public.pickup_owned(repeat('c',64))->'rows')=1,'undo restored source signup ownership');
select pg_temp.expect(pg_temp.progress('next')->>'ok'='true','call restored team');
select pg_temp.join_team(pg_temp.team(3),8,12);
select pg_temp.expect(pg_temp.progress('next')->>'ok'='true','one more successful call releases earlier cooldown');
select pg_temp.join_team(pg_temp.team(5),5,5);
select pg_temp.expect(pg_temp.progress('previous')->>'ok'='false','undo blocks conflict with later signup and restored cooldown');
select pg_temp.expect(public.pickup_read()->'session'->>'calls'='2','failed undo rolls back entirely');

select pg_temp.require_success('shared_pin','{"pin":"0123"}');
select pg_temp.account('anon');
do $$
declare i int; result jsonb;
begin
  for i in 1..9 loop
    result := pg_temp.progress('next','9999',lpad(i::text,64,'f'));
  end loop;
  perform pg_temp.expect((result->>'error') like 'Too many PIN attempts%', 'rotating browsers does not reset target PIN limit');
end $$;
select pg_temp.account('authenticated','71111111-1111-4111-8111-111111111111');
select pg_temp.require_success('shared_pin','{"pin":"0123"}');
select pg_temp.fail('end','{"confirm":true}',repeat('a',64),'Close registrations');
select pg_temp.require_success('close');
select pg_temp.fail('end','{}',repeat('a',64),'explicitly confirm');

do $$
declare sid uuid := (public.pickup_read()->'session'->>'id')::uuid;
begin
  perform pg_temp.require_success('end','{"confirm":true}');
  perform pg_temp.require_success('start');
  perform pg_temp.fail('join','{}',repeat('a',64),'ended or changed',sid);
end $$;
select pg_temp.expect(public.pickup_read()->>'pending'='1' and
  public.pickup_read()->'session'->>'total'='4' and public.pickup_read()->'session'->>'calls'='0',
  'session end clears queue but retains pending profile requests');
reset role;

select pg_temp.expect((select count(*)=1 from pickup_internal.sessions) and
  not exists(select 1 from pickup_internal.cooldown) and
  not exists(select 1 from pickup_internal.undo) and
  not exists(select 1 from pickup_internal.receipts), 'session cascade removes temporary history');
select pg_temp.expect((select pickup_internal.check_pin('0123',pepper,pin_hash) from pickup_internal.settings),
  'shared PIN persists across sessions');
select pg_temp.expect((select pickup_internal.check_pin('0042',s.pepper,c.pin_hash)
  from pickup_internal.players p join pickup_internal.credentials c on c.player_id=p.id
  cross join pickup_internal.settings s where p.display_name='Mia Martinez (Sky Box)'),
  'direct approval preserves the selected applicant credential');
select pg_temp.expect((select bool_and(pin_hash like '$2a$10$%') from pickup_internal.credentials),
  'credentials use salted cost-10 bcrypt');
select pg_temp.expect((select count(distinct pin_hash)=count(*) from pickup_internal.credentials),
  'identical PINs receive different salts');
select pg_temp.expect((select count(*)=0 from realtime.tm_test_broadcast where topic='pickup:public'
  and (payload<>'{}' or is_private or event<>'changed')),'pickup broadcasts carry only invalidation');
select pg_temp.account('authenticated','71111111-1111-4111-8111-111111111111');
select pg_temp.join_team(pg_temp.team(1),1,6);
select pg_temp.join_team(pg_temp.team(2),7,12);
select pg_temp.join_team(pg_temp.team(3),13,18);
select pg_temp.join_team(pg_temp.team(4),19,24);
do $$ begin
  for i in 1..4 loop
    perform pg_temp.expect(pg_temp.progress('next')->>'ok'='true','each of the first four calls succeeds');
  end loop;
end $$;
select pg_temp.account('anon');
select pg_temp.join_team(pg_temp.team(5),25,25);
select pg_temp.join_team(pg_temp.team(7),26,26,repeat('b',64));
select pg_temp.join_team(pg_temp.team(9),27,27,repeat('d',64));
select pg_temp.join_team(pg_temp.team(11),28,28,repeat('b',64));
select pg_temp.fail('sub',jsonb_build_object('team',pg_temp.team(5),'player',pg_temp.player(27),'override',true),
  repeat('b',64),'eligible');
select pg_temp.fail('sub',jsonb_build_object('team',pg_temp.team(5),'player',pg_temp.player(29)),repeat('b',64),'eligible');
select pg_temp.require_success('sub',jsonb_build_object('team',pg_temp.team(5),'player',pg_temp.player(28)),repeat('b',64));
select pg_temp.account('authenticated','71111111-1111-4111-8111-111111111111');
select pg_temp.require_success('sub',jsonb_build_object('team',pg_temp.team(5),'player',pg_temp.player(29),'override',true));
select pg_temp.fail('sub',jsonb_build_object('team',pg_temp.team(7),'player',pg_temp.player(30),'override',true),
  repeat('b',64),'eligible');
select pg_temp.account('anon');
select pg_temp.expect(pg_temp.require_success('leave',
  jsonb_build_object('player',pg_temp.player(28),'from_team',pg_temp.team(11)),repeat('b',64))->>'removed_subs'='1',
  'removing source membership drops its invalid substitute with feedback');
select pg_temp.expect(jsonb_array_length(public.pickup_read()->'up_next'->'players')=2,
  'organizer override kept after unrelated source withdrawal');

select pg_temp.join_team(pg_temp.team(5),30,30,repeat('d',64));
select pg_temp.expect(pg_temp.require_success('leave',jsonb_build_object('player',pg_temp.player(25),
  'from_team',pg_temp.team(5)))->>'ok'='true','captain leaves remaining regulars');
select pg_temp.join_team(pg_temp.team(5),25,25);
select pg_temp.expect(pg_temp.progress('skip')->>'error' like '%forming browser%',
  'captain authority is revoked and cannot be reacquired by rejoining');
select pg_temp.account('authenticated','71111111-1111-4111-8111-111111111111');
select pg_temp.expect(pg_temp.progress('skip')->>'ok'='true','organizer override skip');
select pg_temp.expect(public.pickup_read()->'session'->>'front_number'='7' and
  jsonb_array_length(public.pickup_read()->'up_next'->'players')=1,'skip cleared override substitute');
select pg_temp.require_success('active_profile',jsonb_build_object('player',pg_temp.player(26),'active',false));
select pg_temp.expect(pg_temp.team(7) is null
  and public.pickup_directory('Fixture Number 26',0,'admin')->0->'active'='false'::jsonb,
  'deactivating last regular player removes team and retains the inactive profile');

select pg_temp.require_success('close');
select pg_temp.require_success('end','{"confirm":true}');
select pg_temp.require_success('start');
do $$ begin
  for i in 1..18 loop perform pg_temp.require_success('add_team'); end loop;
end $$;
select pg_temp.expect(jsonb_array_length(public.pickup_read()->'teams')=20
  and jsonb_array_length(public.pickup_read(null,20)->'teams')=2,
  'queue pagination retains intentionally skipped empty positions');
select pg_temp.require_success('join',jsonb_build_object(
  'team',public.pickup_read(null,20)->'teams'->1->'id','players',jsonb_build_array(pg_temp.player(42))));
select pg_temp.expect(public.pickup_read()->'up_next'->>'number'='22'
  and public.pickup_read(null,0,true)->'teams'->0->>'number'='22',
  'Up Next remains visible in the first public page and Gym Display when twenty-one earlier teams are empty');

-- Names without a surname use the same normalized label in both directories.
select pg_temp.account('anon');
select pg_temp.fail('request_profile','{"last":"","pin":"0042"}',repeat('e',64),'first name');
select pg_temp.fail('request_profile','{"first":"Solo","pin":"42"}',repeat('e',64),'four-digit');
select pg_temp.require_success('request_profile','{"first":"Solo","last":"  ","pin":"0042"}',repeat('e',64));
select pg_temp.require_success('request_profile','{"first":"solo","last":null,"pin":"0042"}',repeat('e',64));
select pg_temp.require_success('request_profile','{"first":"Solo","nickname":"Ace","pin":"0042"}',repeat('e',64));
select pg_temp.account('authenticated','71111111-1111-4111-8111-111111111111');
select pg_temp.expect(jsonb_array_length(public.pickup_directory('Solo',0,'requests'))=3,
  'blank, omitted and null surnames preserve separate requests');
select pg_temp.require_success('approve_profile',
  jsonb_build_object('request',(select p->'id' from jsonb_array_elements(public.pickup_directory('Solo',0,'requests')) p
    where p->>'name'='Solo')));
select pg_temp.expect(public.pickup_directory('SOLO',0,'admin')->0->>'name'='Solo'
  and public.pickup_directory('Solo',0,'admin')->0->'last_name'='null'::jsonb,
  'single-name approval stores null and generates a clean searchable label');
select pg_temp.expect(public.pickup_directory('Ace',0,'requests')->0->'similar'='["Solo"]'::jsonb,
  'organizer sees similar requests when both surnames are absent');
select pg_temp.require_success('approve_profile',
  jsonb_build_object('request',public.pickup_directory('Ace',0,'requests')->0->'id','last',''));
select pg_temp.expect(jsonb_array_length(public.pickup_directory('solo',0,'admin'))=2
  and public.pickup_directory('ace',0,'admin')->0->>'name'='Solo (Ace)',
  'the organizer directory shows both profiles and the complete names');
select pg_temp.fail('create_profile','{"first":"SOLO","pin":"0042"}',repeat('e',64),'display name');
select pg_temp.require_success('create_profile','{"first":"OneName","pin":"0042"}');
select pg_temp.require_success('edit_profile',jsonb_build_object(
  'player',public.pickup_directory('OneName',0,'admin')->0->'id','first','OneName','last','Family'));
select pg_temp.require_success('edit_profile',jsonb_build_object(
  'player',public.pickup_directory('OneName',0,'admin')->0->'id','first','OneName','last',''));
select pg_temp.expect(public.pickup_directory('OneName',0,'admin')->0->>'name'='OneName'
  and public.pickup_directory('Family',0,'admin')='[]'::jsonb,
  'explicitly clearing a saved surname updates the label and directory search');

-- Post-audit coverage uses explicit values captured at the time of review.
do $$
declare
  owner text := repeat('a',64);
  other text := repeat('b',64);
  actor text := '71111111-1111-4111-8111-111111111111';
  person uuid := pg_temp.player(1);
  sid uuid := (public.pickup_read()->'session'->>'id')::uuid;
  original jsonb;
  command jsonb;
  old_edit jsonb;
  old_deactivate jsonb;
  old_end jsonb;
  reviewed_session uuid := sid;
  profile_request jsonb := '{"first":"Replay Fixture","pin":"0082"}';
  pid uuid;
  regular_team uuid := pg_temp.team(1);
  other_team uuid := pg_temp.team(2);
  old_request uuid := pg_temp.request_uuid();
  start_key uuid := pg_temp.request_uuid();
  edit_key uuid := pg_temp.request_uuid();
  deactivate_key uuid := pg_temp.request_uuid();
begin
  perform pg_temp.require_success('close');
  old_end := jsonb_build_object('confirm',true,'revision',public.pickup_read()->'session'->'revision');
  perform pg_temp.require_success('reopen');
  perform pg_temp.account('anon');
  perform pg_temp.join_team(regular_team,1,2);
  perform pg_temp.account('authenticated',actor);
  perform pg_temp.require_success('close');
  perform pg_temp.fail('end',old_end,owner,'queue changed');
  perform pg_temp.expect(jsonb_array_length(public.pickup_read()->'up_next'->'players')=2,
    'H1 stale End preserves newer registrations');
  perform pg_temp.require_success('reopen');

  perform pg_temp.account('anon');
  original := public.pickup_owned(owner)->'rows'->0;
  command := jsonb_build_object('from_team',regular_team,'player',person,'membership',original->'membership');
  perform pg_temp.require_success('leave',command);
  perform pg_temp.join_team(regular_team,1,1);
  perform pg_temp.fail('leave',command,owner,'signup changed');
  perform pg_temp.fail('move',command || jsonb_build_object('team',other_team,'pin','0042'),other,'signup changed');
  perform pg_temp.require_success('sub',jsonb_build_object('team',regular_team,'player',pg_temp.player(3)));
  select p into original from jsonb_array_elements(public.pickup_owned(owner)->'rows') p where (p->>'sub')::boolean;
  command := jsonb_build_object('from_team',regular_team,'player',pg_temp.player(3),'membership',original->'membership');
  perform pg_temp.require_success('withdraw_sub',command);
  perform pg_temp.require_success('sub',jsonb_build_object('team',regular_team,'player',pg_temp.player(3)));
  perform pg_temp.fail('withdraw_sub',command,owner,'signup changed');
  perform pg_temp.expect(jsonb_array_length(public.pickup_read()->'up_next'->'players')=3,
    'M2 replacement regular and substitute signups remain');
  perform pg_temp.expect(public.pickup_signup_status(regular_team,'join',array[person,pg_temp.player(4)])->'eligible'
    =jsonb_build_array(pg_temp.player(4)), 'M4 chosen IDs are reconciled against current availability');
  perform pg_temp.require_success('request_profile',profile_request,other,old_request);

  perform pg_temp.account('authenticated',actor);
  pid := (public.pickup_directory('Replay Fixture',0,'requests')->0->>'id')::uuid;
  perform pg_temp.require_success('reject_profile',jsonb_build_object('request',pid));
  perform pg_temp.require_success('request_profile',profile_request,other,old_request);
  perform pg_temp.expect(public.pickup_directory('Replay Fixture',0,'requests')='[]',
    'M1 completed request replay does not recreate a rejected request');
  begin
    perform pg_temp.act('request_profile',profile_request,other,pg_temp.request_uuid(interval '25 hours'));
    raise exception 'Expired operation was accepted';
  exception when raise_exception then
    if sqlerrm not like '%retry window%' then raise; end if;
  end;
  perform pg_temp.require_success('request_profile',profile_request,other);
  perform pg_temp.expect(jsonb_array_length(public.pickup_directory('Replay Fixture',0,'requests'))=1,
    'M1 a deliberate new submission still reaches review');

  old_edit := jsonb_build_object('player',person,'first','Temporary','version',0);
  perform pg_temp.require_success('edit_profile',old_edit,owner,edit_key);
  perform pg_temp.require_success('edit_profile',jsonb_build_object('player',person,'first','Fixture','version',1));
  perform pg_temp.require_success('edit_profile',old_edit,owner,edit_key);
  perform pg_temp.fail('edit_profile',old_edit,owner,'profile changed');
  perform pg_temp.expect(public.pickup_directory('Fixture Number 01',0,'admin')->0->>'id'=person::text,
    'H2 a replayed edit preserves the later profile');
  old_deactivate := jsonb_build_object('player',person,'active',false,'version',2,
    'revision',public.pickup_read()->'session'->'revision');
  perform pg_temp.require_success('active_profile',old_deactivate,owner,deactivate_key,sid);
  perform pg_temp.require_success('active_profile',jsonb_build_object('player',person,'active',true,'version',3));
  perform pg_temp.require_success('close');
  perform pg_temp.require_success('end','{"confirm":true}');
  sid := (pg_temp.require_success('start','{}',owner,start_key)->>'session')::uuid;
  perform pg_temp.join_team(pg_temp.team(1),1,6);
  perform pg_temp.require_success('active_profile',old_deactivate,owner,deactivate_key,reviewed_session);
  perform pg_temp.expect(jsonb_array_length(public.pickup_read()->'up_next'->'players')=6,
    'H2 old deactivation replay preserves the later session signup');
  perform pg_temp.account('anon');
  perform pg_temp.join_team(pg_temp.team(2),7,12);
  perform pg_temp.join_team(pg_temp.team(3),13,18);
  perform pg_temp.join_team(pg_temp.team(4),19,24);
  perform pg_temp.join_team(pg_temp.team(5),27,29);
  perform pg_temp.expect(not(public.pickup_read(owner) ? 'mine')
    and jsonb_array_length(public.pickup_owned(owner)->'rows')=21
    and jsonb_array_length(public.pickup_owned(owner,20)->'rows')=1
    and public.pickup_owned(other)->'rows'='[]', 'L2 owned signups are scoped and paginated');
  perform pg_temp.account('authenticated',actor);
  perform pg_temp.require_success('close');
  perform pg_temp.require_success('end','{"confirm":true}');
  perform pg_temp.require_success('start','{}',owner,start_key);
  perform pg_temp.expect(public.pickup_read()->'session'='null', 'M1 Start replay does not reopen an ended session');
end $$;

select 'Open Gym queue, privacy, credentials and session contracts passed' as result;
rollback;
