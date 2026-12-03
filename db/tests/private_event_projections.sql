-- Run against a disposable site schema with the public event and management RPCs installed.
begin;
insert into public.events(id,title,venue,starts_at,ends_at,capacity,status,visibility,invite_token)
values ('bc309e37-c47a-4ce8-b590-b82c74c85782','Private fixture','Gym',now(),now()+interval '1 day',5,'published','private','a4883a6d-4258-47b7-883c-40125f0dcba2');
insert into public.registrations(event_id,player_name,player_email,payment_method,registration_status,manage_token)
values ('bc309e37-c47a-4ce8-b590-b82c74c85782','Test Player','projection@example.invalid','cash','registered','33bf03f7-6925-4d63-a32f-fe5da89769f1');
set local role anon;
do $$
declare
 e constant uuid := 'bc309e37-c47a-4ce8-b590-b82c74c85782';
 invite constant uuid := 'a4883a6d-4258-47b7-883c-40125f0dcba2';
 m constant uuid := '33bf03f7-6925-4d63-a32f-fe5da89769f1';
 row jsonb;
begin
 if exists(select 1 from public.public_open_gym_events() where id=e)
 or exists(select 1 from public.event_player_roster(e,null))
 or exists(select 1 from public.private_open_gym_event(gen_random_uuid()))
 or exists(select 1 from public.my_open_gym_registration(gen_random_uuid()))
 then raise exception 'Private projection failed'; end if;
 if not exists(select 1 from public.private_open_gym_event(invite) where id=e) then raise exception 'Valid invitation missing'; end if;
 select to_jsonb(r) into strict row from public.event_player_roster(e,invite) r;
 if row - array['player_name','registration_status'] <> '{}' then raise exception 'Extra roster fields'; end if;
 select to_jsonb(r) into strict row from public.my_open_gym_registration(m) r;
 if row - array['player_name','registration_status','event_title','event_venue','starts_at'] <> '{}' then raise exception 'Extra management fields'; end if;
end $$;
reset role;
set local role authenticated;
set local request.jwt.claim.sub='d806006c-8e37-428a-b953-0bdf8df2d53b';
do $$ begin
 if exists(select 1 from public.events where id='bc309e37-c47a-4ce8-b590-b82c74c85782') or
 exists(select 1 from public.registrations where event_id='bc309e37-c47a-4ce8-b590-b82c74c85782') then raise exception 'Non-member read private rows'; end if;
end $$;
rollback;
