-- Local Phase 2 site fixture with the privacy migration applied.
begin;
insert into public.events(id,title,venue,starts_at,ends_at,capacity,status)
values ('17a71140-1c8a-490b-91fa-ef3c38b08995','Receipt fixture','Gym',now(),now()+interval '1 day',5,'published');
set local role anon;
do $$
declare
  event_id constant uuid := '17a71140-1c8a-490b-91fa-ef3c38b08995';
  request_id constant uuid := gen_random_uuid();
  legacy jsonb;
  receipt jsonb;
begin
  legacy := public.register_for_open_gym(event_id,'Player','legacy@example.invalid',null,'cash',null);
  receipt := public.register_for_open_gym(event_id,'Player','retry@example.invalid',null,'cash',null,request_id);
  if legacy ? 'manage_token' or receipt ? 'manage_token'
     or legacy->>'status' is distinct from 'registered' or receipt->>'status' is distinct from 'registered'
     or receipt is distinct from public.register_for_open_gym(event_id,'Player','retry@example.invalid',null,'cash',null,request_id)
  then raise exception 'Registration receipt contract changed'; end if;
end $$;
reset role;
do $$
declare rel text; perm text;
begin
  foreach rel in array array['public.events','public.registrations','public.organizers'] loop
    foreach perm in array array['TRUNCATE','TRIGGER','REFERENCES'] loop
      if has_table_privilege('authenticated',rel,perm) then raise exception 'Unexpected % on %',perm,rel; end if;
    end loop;
    if not has_table_privilege('authenticated',rel,'SELECT') then raise exception 'Organizer lookup lost'; end if;
  end loop;
  if (select count(distinct manage_token) from public.registrations
      where event_id='17a71140-1c8a-490b-91fa-ef3c38b08995') <> 2 then
    raise exception 'Email management credentials missing'; end if;
end $$;
rollback;
