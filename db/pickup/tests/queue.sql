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

create function pg_temp.act(verb text, payload jsonb default '{}', token text default repeat('a',64),
  request_key uuid default gen_random_uuid(), sid uuid default null)
returns jsonb language sql as $$
  select public.pickup_action(verb,coalesce(sid,(public.pickup_read()->'session'->>'id')::uuid),
    request_key,token,payload)
$$;

create function pg_temp.require_success(verb text, payload jsonb default '{}', token text default repeat('a',64),
  request_key uuid default gen_random_uuid(), sid uuid default null)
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
    result := pg_temp.act(verb,payload,token,gen_random_uuid(),sid);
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
create function pg_temp.player(n integer) returns uuid language sql as $$
  select (p->>'id')::uuid from jsonb_array_elements(public.pickup_directory('Fixture Number ' || lpad(n::text,2,'0'))) p limit 1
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
select pg_temp.require_success('request_profile','{"first":" Mia ","last":"Martinez","nickname":"M","pin":"0042"}');
select pg_temp.require_success('request_profile','{"first":"Mia","last":"martinez","nickname":"m","pin":"1234"}',repeat('b',64));
select pg_temp.expect(public.pickup_directory('Mia')='[]', 'pending request hidden');
select pg_temp.expect((public.pickup_read()->>'pending') is null, 'pending count hidden');
select pg_temp.fail('request_profile','{"first":"Bad","last":"Pin","pin":"123"}',repeat('a',64),'four-digit');
select pg_temp.account('authenticated','72222222-2222-4222-8222-222222222222');
select pg_temp.fail('create_profile','{"first":"Not","last":"Organizer","pin":"1122"}',repeat('a',64),'Organizer');
select pg_temp.fail('shared_pin','{"pin":"0012"}',repeat('a',64),'Organizer');
select pg_temp.expect(not has_schema_privilege('pickup_internal','USAGE'), 'non-organizer schema access denied');
select pg_temp.account('authenticated','71111111-1111-4111-8111-111111111111');
select pg_temp.expect((public.pickup_read()->>'pending')::int=1, 'only one request retained for the same display name');
select pg_temp.require_success('approve_profile',jsonb_build_object('request',public.pickup_directory('',0,'requests',null)->0->'id'));
select pg_temp.expect(jsonb_array_length(public.pickup_directory('MIA'))=1, 'approval creates selectable profile');
select pg_temp.expect((public.pickup_read()->>'pending')::int=0, 'approval consumes pending request');
select pg_temp.fail('create_profile','{"first":"mia","last":"Martinez","nickname":"m","pin":"0009"}',repeat('a',64),'display name');
select pg_temp.require_success('create_profile','{"first":"Mia","last":"Martinez","pin":"0043"}');
select pg_temp.expect(jsonb_array_length(public.pickup_directory('Mia'))=2, 'identical first and last name with a distinguishable nickname');
do $$ begin
  for i in 1..42 loop
    perform pg_temp.require_success('create_profile',jsonb_build_object(
      'first','Fixture','last','Number ' || lpad(i::text,2,'0'),'pin','0042'));
  end loop;
end $$;
select pg_temp.expect(jsonb_array_length(public.pickup_directory('Fixture'))=41
  and jsonb_array_length(public.pickup_directory('Fixture',40))=2, 'directory pagination across 40');

select pg_temp.require_success('start','{}',repeat('a',64),'73333333-3333-4333-8333-333333333333');
select pg_temp.expect(public.pickup_read()->'session'->>'total'='4','four initial placeholders');
select pg_temp.fail('start','{}',repeat('c',64),'already running');

select pg_temp.account('anon');
select pg_temp.join_team(pg_temp.team(3),1,1);
select pg_temp.expect(public.pickup_read()->'session'->>'front_number'='3' and
  public.pickup_read()->'session'->>'total'='7','later team retains preceding empty placeholders and four tails');
select pg_temp.expect(public.pickup_read('invalid')->'mine'='[]','invalid ownership token claims nothing');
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
select pg_temp.expect(jsonb_array_length(public.pickup_read(repeat('b',64))->'mine')=2,'skip clears sub while regular signup remains');
select pg_temp.fail('move',jsonb_build_object('player',pg_temp.player(2),'from_team',pg_temp.team(4),'team',pg_temp.team(3),'pin','0000'),
  repeat('c',64),'incorrect');
select pg_temp.require_success('move',jsonb_build_object('player',pg_temp.player(2),'from_team',pg_temp.team(4),'team',pg_temp.team(3),'pin','0042'),repeat('c',64));
select pg_temp.expect(jsonb_array_length(public.pickup_read(repeat('b',64))->'mine')=1 and
  jsonb_array_length(public.pickup_read(repeat('c',64))->'mine')=1,'personal PIN transfer moves just one ownership');
select pg_temp.fail('leave',jsonb_build_object('player',pg_temp.player(2),'from_team',pg_temp.team(4)),
  repeat('c',64),'signup moved');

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
select pg_temp.expect((public.pickup_read(repeat('a',64))->'mine'->0->>'id')::uuid=pg_temp.player(1),'called substitute retains original signup');
select pg_temp.fail('sub',jsonb_build_object('team',pg_temp.team(3),'player',pg_temp.player(5)),repeat('c',64),'eligible');
select pg_temp.expect(pg_temp.progress('previous')->>'ok'='true','undo restores call, cooldown and ownership');
select pg_temp.expect(pg_temp.progress('previous')->>'ok'='false','undo consumed');
select pg_temp.expect(pg_temp.team(4) is not null and public.pickup_read()->'session'->>'calls'='0','undo does not resurrect discarded placeholders');
select pg_temp.expect(jsonb_array_length(public.pickup_read(repeat('c',64))->'mine')=1,'undo restored source signup ownership');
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
select pg_temp.expect(pg_temp.team(7) is null and public.pickup_directory('Fixture Number 26')='[]',
  'deactivating last regular player removes team and excludes profile from public directory');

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
select pg_temp.expect(jsonb_array_length(public.pickup_directory('Solo',0,'requests'))=2,
  'blank, omitted and null surnames follow the same duplicate check');
select pg_temp.require_success('approve_profile',
  jsonb_build_object('request',public.pickup_directory('Solo',0,'requests')->0->'id'));
select pg_temp.expect(public.pickup_directory('SOLO',0,'admin')->0->>'name'='Solo'
  and public.pickup_directory('Solo',0,'admin')->0->'last_name'='null'::jsonb,
  'single-name approval stores null and generates a clean searchable label');
select pg_temp.expect(public.pickup_directory('Ace',0,'requests')->0->'similar'='["Solo"]'::jsonb,
  'organizer sees similar requests when both surnames are absent');
select pg_temp.require_success('approve_profile',
  jsonb_build_object('request',public.pickup_directory('Ace',0,'requests')->0->'id','last',''));
select pg_temp.expect(public.pickup_directory('solo')->0->>'name'='Solo'
  and public.pickup_directory('solo')->1->>'name'='Solo (Ace)'
  and public.pickup_directory('ace')->0->>'name'='Solo (Ace)',
  'nicknames distinguish and sort alongside a single-name profile');
select pg_temp.fail('create_profile','{"first":"SOLO","pin":"0042"}',repeat('e',64),'display name');
select pg_temp.require_success('create_profile','{"first":"OneName","pin":"0042"}');
select pg_temp.require_success('edit_profile',jsonb_build_object(
  'player',public.pickup_directory('OneName')->0->'id','first','OneName','last','Family'));
select pg_temp.require_success('edit_profile',jsonb_build_object(
  'player',public.pickup_directory('OneName')->0->'id','first','OneName','last',''));
select pg_temp.expect(public.pickup_directory('OneName')->0->>'name'='OneName'
  and public.pickup_directory('Family')='[]'::jsonb,
  'explicitly clearing a saved surname updates the label and directory search');

select 'Open Gym queue, privacy, credentials and session contracts passed' as result;
rollback;
