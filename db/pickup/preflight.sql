-- Read-only compatibility checks. Run before the approved release.
do $$
begin
  if current_setting('server_version_num')::int < 150000 then
    raise exception 'Open Gym requires PostgreSQL 15 or newer.';
  end if;
  if to_regprocedure('auth.uid()') is null
    or to_regprocedure('realtime.send(jsonb,text,text,boolean)') is null
    or to_regprocedure('extensions.hmac(bytea,bytea,text)') is null
    or to_regprocedure('extensions.digest(bytea,text)') is null
    or to_regprocedure('extensions.crypt(text,text)') is null
    or to_regprocedure('extensions.gen_salt(text,integer)') is null
    or to_regprocedure('extensions.gen_random_bytes(integer)') is null
    or not exists(select 1 from information_schema.columns where table_schema='public'
      and table_name='organizers' and column_name='user_id' and udt_name='uuid') then
    raise exception 'The COS organizer, pgcrypto or Realtime prerequisites are missing.';
  end if;
  if to_regnamespace('pickup_internal') is not null or exists(
    select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and left(p.proname,7)='pickup_'
  ) then
    raise exception 'Open Gym objects already exist. Inspect the installation before proceeding.';
  end if;
end
$$;
