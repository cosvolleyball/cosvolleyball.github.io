begin;

create schema pickup_internal;
revoke all on schema pickup_internal from public, anon, authenticated;
alter default privileges in schema pickup_internal revoke execute on functions from public;

-- This row is the first lock for every mutation, including approval and session start.
create table pickup_internal.settings (
  singleton boolean primary key default true check (singleton),
  pepper bytea not null,
  pin_hash text not null
);

create function pickup_internal.pin_input(pin text, secret bytea)
returns text language sql immutable strict set search_path = '' as $$
  select encode(extensions.hmac(convert_to(pin, 'UTF8'), secret, 'sha256'), 'hex')
$$;

create function pickup_internal.hash_pin(pin text, secret bytea)
returns text language sql volatile strict set search_path = '' as $$
  select extensions.crypt(pickup_internal.pin_input(pin, secret), extensions.gen_salt('bf', 10))
$$;

create function pickup_internal.check_pin(pin text, secret bytea, verifier text)
returns boolean language sql stable set search_path = '' as $$
  select case when pin ~ '^[0-9]{4}$' and verifier is not null then
    extensions.crypt(pickup_internal.pin_input(pin, secret), verifier) = verifier
  else false end
$$;

insert into pickup_internal.settings (pepper, pin_hash)
select pepper, pickup_internal.hash_pin('6789', pepper)
from (select extensions.gen_random_bytes(32) as pepper) s;

create function pickup_internal.label(first_name text, last_name text, nickname text)
returns text language sql immutable set search_path = '' as $$
  select first_name || ' ' || last_name || coalesce(' (' || nickname || ')', '')
$$;

create table pickup_internal.players (
  id uuid primary key default gen_random_uuid(),
  first_name text not null check (char_length(first_name) between 1 and 60),
  last_name text not null check (char_length(last_name) between 1 and 60),
  nickname text check (char_length(nickname) between 1 and 60),
  display_name text generated always as (pickup_internal.label(first_name,last_name,nickname)) stored,
  active boolean not null default true
);
create unique index pickup_active_names on pickup_internal.players (lower(display_name)) where active;

create table pickup_internal.credentials (
  player_id uuid primary key references pickup_internal.players on delete cascade,
  pin_hash text not null
);

create table pickup_internal.requests (
  id uuid primary key default gen_random_uuid(),
  first_name text not null check (char_length(first_name) between 1 and 60),
  last_name text not null check (char_length(last_name) between 1 and 60),
  nickname text check (char_length(nickname) between 1 and 60),
  pin_hash text not null,
  browser_hash bytea not null,
  request_id uuid not null,
  created_at timestamptz not null default now(),
  unique (browser_hash, request_id)
);
create unique index pickup_pending_names on pickup_internal.requests
  (lower(pickup_internal.label(first_name,last_name,nickname)));

create table pickup_internal.sessions (
  id uuid primary key default gen_random_uuid(),
  singleton boolean not null default true unique check (singleton),
  started_at timestamptz not null default now(),
  registration_open boolean not null default true,
  paused boolean not null default false,
  calls integer not null default 0 check (calls >= 0),
  next_number integer not null default 1 check (next_number > 0),
  revision bigint not null default 0
);

create table pickup_internal.teams (
  session_id uuid not null references pickup_internal.sessions on delete cascade,
  id uuid not null default gen_random_uuid(),
  number integer not null check (number > 0),
  position bigint not null,
  had_players boolean not null default false,
  captain_hash bytea,
  primary key (session_id,id),
  unique (session_id,number),
  unique (session_id,position) deferrable initially deferred
);

create table pickup_internal.registrations (
  session_id uuid not null,
  player_id uuid not null references pickup_internal.players,
  team_id uuid not null,
  browser_hash bytea,
  joined_call integer not null,
  primary key (session_id,player_id),
  foreign key (session_id,team_id) references pickup_internal.teams on delete cascade
);
create index pickup_regular_team on pickup_internal.registrations (session_id,team_id);
create index pickup_regular_browser on pickup_internal.registrations (session_id,browser_hash);

create table pickup_internal.substitutes (
  session_id uuid not null,
  player_id uuid not null references pickup_internal.players,
  team_id uuid not null,
  browser_hash bytea,
  position_override boolean not null default false,
  primary key (session_id,player_id),
  foreign key (session_id,team_id) references pickup_internal.teams on delete cascade
);
create index pickup_sub_team on pickup_internal.substitutes (session_id,team_id);

create table pickup_internal.cooldown (
  session_id uuid not null references pickup_internal.sessions on delete cascade,
  player_id uuid not null references pickup_internal.players,
  primary key (session_id,player_id)
);

create table pickup_internal.undo (
  session_id uuid primary key references pickup_internal.sessions on delete cascade,
  team_id uuid not null,
  snapshot jsonb not null
);

create table pickup_internal.receipts (
  session_id uuid not null references pickup_internal.sessions on delete cascade,
  browser_hash bytea not null,
  request_id uuid not null,
  fingerprint bytea not null,
  result jsonb not null,
  primary key (session_id,browser_hash,request_id)
);

-- Fixed windows and a capped global bucket bound both guessing and new scope creation.
create table pickup_internal.limits (
  scope text primary key,
  until_at timestamptz not null,
  attempts integer not null
);

do $$
declare t text;
begin
  foreach t in array array['settings','players','credentials','requests','sessions','teams',
    'registrations','substitutes','cooldown','undo','receipts','limits']
  loop
    execute format('alter table pickup_internal.%I enable row level security',t);
  end loop;
end $$;

create function pickup_internal.organizer()
returns boolean language sql stable set search_path = '' as $$
  select exists(select 1 from public.organizers where user_id = auth.uid())
$$;

create function pickup_internal.browser_key(token text)
returns bytea language sql immutable set search_path = '' as $$
  select case when token ~ '^[0-9a-f]{64}$' then extensions.digest(convert_to(token,'UTF8'),'sha256') end
$$;

create function pickup_internal.hit(key text, ceiling integer, lifetime interval)
returns boolean language sql volatile set search_path = '' as $$
  insert into pickup_internal.limits as l values (key, statement_timestamp() + lifetime, 1)
  on conflict (scope) do update
    set until_at = case when l.until_at <= statement_timestamp() then excluded.until_at else l.until_at end,
        attempts = case when l.until_at <= statement_timestamp() then 1 else least(l.attempts+1, ceiling+1) end
  returning attempts <= ceiling;
$$;

create function pickup_internal.pin_allowed(browser bytea, target text)
returns boolean language plpgsql set search_path = '' as $$
begin
  -- Bound verification work independently. Only incorrect PINs count against a browser or target.
  if not pickup_internal.hit('pin:checks', 150, interval '10 minutes') then return false; end if;
  return not exists (select 1 from pickup_internal.limits
    where until_at > statement_timestamp()
      and ((scope='pin:failures' and attempts >= 100)
        or (scope in ('pin:b:' || encode(browser,'hex'),'pin:t:' || target) and attempts >= 8)));
end
$$;

create function pickup_internal.pin_failed(browser bytea, target text)
returns void language plpgsql set search_path = '' as $$
begin
  perform pickup_internal.hit('pin:failures', 100, interval '10 minutes');
  perform pickup_internal.hit('pin:b:' || encode(browser,'hex'), 8, interval '10 minutes');
  perform pickup_internal.hit('pin:t:' || target, 8, interval '10 minutes');
end
$$;

create function pickup_internal.room(sid uuid, tid uuid)
returns integer language sql stable set search_path = '' as $$
  select (6 - (select count(*) from pickup_internal.registrations where session_id=sid and team_id=tid)
            - (select count(*) from pickup_internal.substitutes where session_id=sid and team_id=tid))::int
$$;

create function pickup_internal.front(sid uuid)
returns uuid language sql stable set search_path = '' as $$
  select t.id from pickup_internal.teams t where t.session_id=sid
    and exists(select 1 from pickup_internal.registrations r where r.session_id=sid and r.team_id=t.id)
  order by t.position limit 1
$$;

create function pickup_internal.sub_eligible(sid uuid, pid uuid, tid uuid, override_position boolean)
returns boolean language sql stable set search_path = '' as $$
  select exists(select 1 from pickup_internal.players where id=pid and active)
    and tid = pickup_internal.front(sid)
    and not exists (select 1 from pickup_internal.cooldown where session_id=sid and player_id=pid)
    and not exists (select 1 from pickup_internal.registrations
                    where session_id=sid and team_id=tid and player_id=pid)
    and (override_position or (select calls from pickup_internal.sessions where id=sid) < 4
      or exists (
        select 1 from pickup_internal.registrations r join pickup_internal.teams source
          on source.session_id=sid and source.id=r.team_id
        where r.session_id=sid and r.player_id=pid
          and (select count(*) from pickup_internal.teams t where t.session_id=sid
              and t.position < source.position and exists(select 1 from pickup_internal.registrations x
                where x.session_id=sid and x.team_id=t.id)) >= 3
      ))
$$;

create function pickup_internal.append_team(sid uuid)
returns uuid language plpgsql set search_path = '' as $$
declare n integer; tid uuid;
begin
  update pickup_internal.sessions set next_number=next_number+1 where id=sid returning next_number-1 into n;
  insert into pickup_internal.teams(session_id,number,position)
    select sid,n,coalesce(max(position),0)+1 from pickup_internal.teams where session_id=sid
    returning id into tid;
  return tid;
end
$$;

create function pickup_internal.normalize(sid uuid)
returns integer language plpgsql set search_path = '' as $$
declare removed integer; tail integer; last_occupied bigint;
begin
  delete from pickup_internal.substitutes s where s.session_id=sid
    and not coalesce(pickup_internal.sub_eligible(sid,s.player_id,s.team_id,s.position_override),false);
  get diagnostics removed = row_count;
  delete from pickup_internal.teams t where session_id=sid and had_players
    and not exists(select 1 from pickup_internal.registrations r where r.session_id=sid and r.team_id=t.id);
  update pickup_internal.teams t set captain_hash=null where session_id=sid and captain_hash is not null
    and not exists(select 1 from pickup_internal.registrations r
      where r.session_id=sid and r.team_id=t.id and r.browser_hash=t.captain_hash);
  select max(position) filter(where had_players) into last_occupied
    from pickup_internal.teams where session_id=sid;
  select count(*) into tail from pickup_internal.teams where session_id=sid
    and (last_occupied is null or position > last_occupied);
  for i in tail+1..4 loop perform pickup_internal.append_team(sid); end loop;
  return removed;
end
$$;

create function pickup_internal.signal()
returns void language plpgsql set search_path = '' as $$
begin
  perform realtime.send('{}'::jsonb,'changed','pickup:public',false);
exception when others then
  -- The browser also polls. Realtime failure must never abort a committed queue action.
  return;
end
$$;

create function pickup_internal.advance(s pickup_internal.sessions, front_id uuid)
returns void language plpgsql set search_path = '' as $$
declare pos bigint; state jsonb;
begin
  if front_id is null or pickup_internal.room(s.id,front_id) <> 0 then
    raise exception 'Up Next needs all six players before it can be called.';
  end if;
  select position into pos from pickup_internal.teams where session_id=s.id and id=front_id;
  select jsonb_build_object(
    'team',(select to_jsonb(t) from pickup_internal.teams t where session_id=s.id and id=front_id),
    'regular',(select coalesce(jsonb_agg(r),'[]') from pickup_internal.registrations r
      where session_id=s.id and team_id=front_id),
    'subs',(select coalesce(jsonb_agg(x),'[]') from pickup_internal.substitutes x
      where session_id=s.id and team_id=front_id),
    'cooldown',(select coalesce(jsonb_agg(c),'[]') from pickup_internal.cooldown c where session_id=s.id),
    'calls',s.calls) into state;
  insert into pickup_internal.undo values(s.id,front_id,state)
    on conflict(session_id) do update set team_id=excluded.team_id,snapshot=excluded.snapshot;
  delete from pickup_internal.cooldown where session_id=s.id;
  insert into pickup_internal.cooldown
    select s.id, (a->>'player_id')::uuid from jsonb_array_elements((state->'regular') || (state->'subs')) a;
  delete from pickup_internal.teams where session_id=s.id and position <= pos;
  update pickup_internal.sessions set calls=calls+1 where id=s.id;
end
$$;

create function pickup_internal.restore(s pickup_internal.sessions, snapshot jsonb)
returns void language plpgsql set search_path = '' as $$
declare old_team pickup_internal.teams;
begin
  if exists(select 1 from pickup_internal.substitutes where session_id=s.id)
    or exists(select 1 from jsonb_populate_recordset(null::pickup_internal.registrations,snapshot->'regular') x
      join pickup_internal.registrations r using (session_id,player_id))
    or exists(select 1 from jsonb_populate_recordset(null::pickup_internal.cooldown,snapshot->'cooldown') x
      join pickup_internal.registrations r using (session_id,player_id) where r.joined_call >= s.calls)
    or exists(select 1 from jsonb_array_elements((snapshot->'regular') || (snapshot->'subs')) x
      join pickup_internal.players p on p.id=(x->>'player_id')::uuid where not p.active)
  then
    raise exception 'Previous Team conflicts with a later signup or an inactive player. Resolve the conflict first.';
  end if;
  select * into old_team from jsonb_populate_record(null::pickup_internal.teams,snapshot->'team');
  select coalesce(min(position),0)-1 into old_team.position from pickup_internal.teams where session_id=s.id;
  insert into pickup_internal.teams select old_team.*;
  insert into pickup_internal.registrations
    select * from jsonb_populate_recordset(null::pickup_internal.registrations,snapshot->'regular');
  insert into pickup_internal.substitutes
    select * from jsonb_populate_recordset(null::pickup_internal.substitutes,snapshot->'subs');
  delete from pickup_internal.cooldown where session_id=s.id;
  insert into pickup_internal.cooldown
    select * from jsonb_populate_recordset(null::pickup_internal.cooldown,snapshot->'cooldown');
  update pickup_internal.sessions set calls=(snapshot->>'calls')::int where id=s.id;
  if exists(select 1 from pickup_internal.substitutes x where x.session_id=s.id
    and not coalesce(pickup_internal.sub_eligible(s.id,x.player_id,x.team_id,x.position_override),false)) then
    raise exception 'Previous Team conflicts with current substitute eligibility.';
  end if;
  delete from pickup_internal.undo where session_id=s.id;
end
$$;

alter table pickup_internal.sessions
  add column start_request uuid not null,
  add column start_browser bytea not null;

create function pickup_internal.profile_action(action text, payload jsonb, browser bytea,
  request_id uuid, admin boolean, secret bytea)
returns jsonb language plpgsql set search_path = '' as $$
declare
  pid uuid := (payload->>'player')::uuid;
  pending pickup_internal.requests;
  first text := btrim(regexp_replace(payload->>'first','[[:space:]]+',' ','g'));
  last text := btrim(regexp_replace(payload->>'last','[[:space:]]+',' ','g'));
  chosen_nickname text := nullif(btrim(regexp_replace(payload->>'nickname','[[:space:]]+',' ','g')),'');
  pin text := payload->>'pin';
  verifier text;
  sid uuid;
  removed integer := 0;
  existing bytea;
begin
  if not admin and action <> 'request_profile' then raise exception 'Organizer access required.'; end if;
  if action in ('approve_profile','reject_profile') then
    select * into pending from pickup_internal.requests where id=(payload->>'request')::uuid;
    if not found then raise exception 'That profile request has already been resolved.'; end if;
    if action='reject_profile' then
      delete from pickup_internal.requests where id=pending.id;
      return '{"ok":true}';
    end if;
    first := coalesce(first,pending.first_name);
    last := coalesce(last,pending.last_name);
    if not (payload ? 'nickname') then chosen_nickname := pending.nickname; end if;
    verifier := pending.pin_hash;
  end if;
  if action in ('request_profile','create_profile','approve_profile','edit_profile') then
    if coalesce(char_length(first),0) not between 1 and 60 or coalesce(char_length(last),0) not between 1 and 60
      or coalesce(char_length(chosen_nickname),0) > 60
      or (first || last || coalesce(chosen_nickname,'')) ~ '[[:cntrl:]]' then
      raise exception 'Enter a first and last name. Names and nicknames may have up to 60 characters each.';
    end if;
  end if;
  if action in ('request_profile','create_profile','reset_pin') then
    if not coalesce(pin ~ '^[0-9]{4}$',false) then raise exception 'Enter a four-digit PIN.'; end if;
    if action='request_profile' then
      select r.browser_hash into existing from pickup_internal.requests r
        where r.browser_hash=browser and r.request_id=profile_action.request_id;
      if found then return '{"ok":true}'; end if;
      if not pickup_internal.hit('request:global', 60, interval '1 hour')
        or not pickup_internal.hit('request:b:' || encode(browser,'hex'), 4, interval '1 hour') then
        return '{"ok":false,"error":"Too many profile requests. Try again later or see an organizer."}';
      end if;
      if exists(select 1 from pickup_internal.players p
        where p.active and lower(p.display_name)=lower(pickup_internal.label(first,last,chosen_nickname))) then
        return '{"ok":false,"error":"That player name is already in use. Choose a distinguishing nickname or ask an organizer."}';
      end if;
      if exists(select 1 from pickup_internal.requests r
        where lower(pickup_internal.label(r.first_name,r.last_name,r.nickname))
          =lower(pickup_internal.label(first,last,chosen_nickname))) then
        -- Pending names and their authors are organizer-only.
        return '{"ok":true}';
      end if;
      insert into pickup_internal.requests(first_name,last_name,nickname,pin_hash,browser_hash,request_id)
        values (first,last,chosen_nickname,pickup_internal.hash_pin(pin,secret),browser,request_id);
      return '{"ok":true}';
    end if;
    verifier := pickup_internal.hash_pin(pin,secret);
  end if;

  begin
    if action in ('create_profile','approve_profile') then
      insert into pickup_internal.players(first_name,last_name,nickname)
        values(first,last,chosen_nickname) returning id into pid;
      insert into pickup_internal.credentials values(pid,verifier);
      if action='approve_profile' then delete from pickup_internal.requests where id=pending.id; end if;
    elsif action='edit_profile' then
      update pickup_internal.players set first_name=first,last_name=last,nickname=chosen_nickname where id=pid;
      if not found then raise exception 'Player not found.'; end if;
    elsif action='active_profile' then
      update pickup_internal.players set active=(payload->>'active')::boolean where id=pid;
      if not found then raise exception 'Player not found.'; end if;
      if not (payload->>'active')::boolean then
        select id into sid from pickup_internal.sessions;
        delete from pickup_internal.substitutes where session_id=sid and player_id=pid;
        get diagnostics removed = row_count;
        delete from pickup_internal.registrations where session_id=sid and player_id=pid;
        if sid is not null then
          removed := removed + pickup_internal.normalize(sid);
          update pickup_internal.sessions set revision=revision+1 where id=sid;
        end if;
      end if;
    elsif action='reset_pin' then
      update pickup_internal.credentials set pin_hash=verifier where player_id=pid;
      if not found then raise exception 'Player not found.'; end if;
      delete from pickup_internal.limits where scope='pin:t:' || pid::text;
    end if;
  exception when unique_violation then
    raise exception 'That display name is already in use. Add a distinguishing nickname.';
  end;
  return jsonb_build_object('ok',true,'removed_subs',removed);
end
$$;

create function pickup_internal.queue_action(action text, s pickup_internal.sessions, payload jsonb,
  browser bytea, admin boolean, front_id uuid)
returns void language plpgsql set search_path = '' as $$
declare
  tid uuid := (payload->>'team')::uuid;
  pid uuid := (payload->>'player')::uuid;
  destination pickup_internal.teams;
  original pickup_internal.registrations;
  other pickup_internal.teams;
  override_position boolean := admin and coalesce((payload->>'override')::boolean,false);
  chosen uuid[];
begin
  if action in ('join','move','sub','remove_team','reorder') then
    select * into destination from pickup_internal.teams where session_id=s.id and id=tid;
    if not found then raise exception 'That team is no longer available.'; end if;
  end if;
  if action='join' then
    if not s.registration_open and not admin then raise exception 'Regular registration is closed.'; end if;
    if jsonb_typeof(payload->'players') is distinct from 'array'
      or jsonb_array_length(payload->'players') not between 1 and 6 then
      raise exception 'Select one to six players.';
    end if;
    select array_agg(value::uuid) into chosen from jsonb_array_elements_text(payload->'players');
    if (select count(distinct x) from unnest(chosen) x) <> cardinality(chosen) then
      raise exception 'A player was selected twice.';
    end if;
    if pickup_internal.room(s.id,tid) < cardinality(chosen) then
      raise exception 'That team no longer has enough spots. Review the queue and try again.';
    end if;
    if exists(select 1 from unnest(chosen) x
        left join pickup_internal.players p on p.id=x
        left join pickup_internal.registrations r on r.session_id=s.id and r.player_id=x
        left join pickup_internal.cooldown c on c.session_id=s.id and c.player_id=x
        left join pickup_internal.substitutes sub on sub.session_id=s.id and sub.player_id=x and sub.team_id=tid
        where p.active is distinct from true or r.player_id is not null or c.player_id is not null
          or sub.player_id is not null) then
      raise exception 'At least one selected player is no longer available. Nobody was added.';
    end if;
    if not destination.had_players then
      update pickup_internal.teams set had_players=true,captain_hash=case when not admin then browser end
        where session_id=s.id and id=tid;
    end if;
    insert into pickup_internal.registrations
      select s.id,x,tid,case when not admin then browser end,s.calls from unnest(chosen) x;
  elsif action='move' then
    select * into original from pickup_internal.registrations where session_id=s.id and player_id=pid;
    if not found then raise exception 'That player no longer has a regular signup.'; end if;
    if (payload ? 'from_team') and (payload->>'from_team')::uuid is distinct from original.team_id then
      raise exception 'That signup moved. Review the current queue before changing it.';
    end if;
    if original.team_id=tid then raise exception 'That player is already on this team.'; end if;
    if not admin and not s.registration_open and not destination.had_players then
      raise exception 'While registration is closed, transfers must be to occupied teams.';
    end if;
    if pickup_internal.room(s.id,tid) < 1 then raise exception 'That team is full.'; end if;
    if exists(select 1 from pickup_internal.substitutes where session_id=s.id and player_id=pid and team_id=tid)
    then raise exception 'Withdraw the substitute spot on that team before transferring.'; end if;
    if not destination.had_players then
      update pickup_internal.teams set had_players=true,captain_hash=case when not admin then browser end
        where session_id=s.id and id=tid;
    end if;
    update pickup_internal.registrations set team_id=tid,
      browser_hash=case when admin then original.browser_hash else browser end
      where session_id=s.id and player_id=pid;
  elsif action='leave' then
    delete from pickup_internal.registrations where session_id=s.id and player_id=pid
      and (not (payload ? 'from_team') or team_id=(payload->>'from_team')::uuid);
    if not found then raise exception 'That player no longer has that regular signup.'; end if;
  elsif action='sub' then
    if not coalesce(pickup_internal.sub_eligible(s.id,pid,tid,override_position),false) then
      raise exception 'That player is no longer eligible to substitute for Up Next.';
    end if;
    if pickup_internal.room(s.id,tid) < 1 then raise exception 'Up Next is full.'; end if;
    if exists(select 1 from pickup_internal.substitutes where session_id=s.id and player_id=pid) then
      raise exception 'That player already has an active substitute spot.';
    end if;
    insert into pickup_internal.substitutes values (s.id,pid,tid,case when not admin then browser end,override_position);
  elsif action='withdraw_sub' then
    delete from pickup_internal.substitutes where session_id=s.id and player_id=pid
      and (not (payload ? 'from_team') or team_id=(payload->>'from_team')::uuid);
    if not found then raise exception 'That player no longer has that substitute spot.'; end if;
  elsif action='skip' then
    if front_id is null or pickup_internal.room(s.id,front_id)=0 then
      raise exception 'Only an incomplete Up Next team can skip.';
    end if;
    select * into destination from pickup_internal.teams where session_id=s.id and id=front_id;
    if not admin and destination.captain_hash is distinct from browser then
      raise exception 'Only the forming browser or an organizer can skip this team.';
    end if;
    select * into other from pickup_internal.teams where session_id=s.id
      and position > destination.position and had_players order by position limit 1;
    if not found then raise exception 'Another occupied team must be waiting before Up Next can skip.'; end if;
    update pickup_internal.teams set position=case when id=front_id then other.position else position-1 end
      where session_id=s.id and position between destination.position and other.position;
  elsif action='add_team' then
    perform pickup_internal.append_team(s.id);
  elsif action='remove_team' then
    delete from pickup_internal.teams where session_id=s.id and id=tid;
  elsif action='reorder' then
    select * into other from pickup_internal.teams where session_id=s.id and id=(payload->>'relative')::uuid;
    if not found or other.id=tid then raise exception 'Choose a different team to reorder against.'; end if;
    update pickup_internal.teams set position=case
        when id=tid then other.position
        when destination.position < other.position then position-1 else position+1 end
      where session_id=s.id and position between least(destination.position,other.position)
        and greatest(destination.position,other.position);
  else
    raise exception 'Unknown pickup action.';
  end if;
end
$$;

create function public.pickup_action(p_action text, p_session_id uuid, p_request_id uuid,
  p_browser text, p_payload jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  config pickup_internal.settings;
  s pickup_internal.sessions;
  u pickup_internal.undo;
  receipt pickup_internal.receipts;
  browser bytea := pickup_internal.browser_key(p_browser);
  admin boolean := pickup_internal.organizer();
  front_id uuid;
  pid uuid;
  owner_hash bytea;
  source_team uuid;
  verifier text;
  target text;
  fingerprint bytea;
  outcome jsonb;
  removed integer := 0;
begin
  if browser is null or p_request_id is null or jsonb_typeof(p_payload) is distinct from 'object'
    or octet_length(p_payload::text) > 4096 or not coalesce(length(p_action) between 1 and 32,false) then
    raise exception 'Invalid pickup request.';
  end if;
  select * into config from pickup_internal.settings for update;
  delete from pickup_internal.limits where until_at < statement_timestamp() - interval '1 hour';

  if p_action in ('request_profile','approve_profile','reject_profile','create_profile',
      'edit_profile','reset_pin','active_profile') then
    outcome := pickup_internal.profile_action(p_action,p_payload,browser,p_request_id,admin,config.pepper);
    if (outcome->>'ok')::boolean then perform pickup_internal.signal(); end if;
    return outcome;
  end if;

  if p_action not in ('join','move','leave','sub','withdraw_sub','skip','next','previous') and not admin then
    raise exception 'Organizer access required.';
  end if;
  if p_action='shared_pin' then
    if not coalesce((p_payload->>'pin') ~ '^[0-9]{4}$',false) then raise exception 'Enter a four-digit PIN.'; end if;
    update pickup_internal.settings set pin_hash=pickup_internal.hash_pin(p_payload->>'pin',config.pepper);
    delete from pickup_internal.limits where scope='pin:t:shared';
    return '{"ok":true}';
  end if;
  select * into s from pickup_internal.sessions;
  if p_action='start' then
    if s.id is not null then
      if s.start_request=p_request_id and s.start_browser=browser then
        return jsonb_build_object('ok',true,'session',s.id);
      end if;
      raise exception 'An Open Gym session is already running.';
    end if;
    if p_session_id is not null then raise exception 'Refresh before starting a session.'; end if;
    insert into pickup_internal.sessions(start_request,start_browser)
      values(p_request_id,browser) returning * into s;
    perform pickup_internal.normalize(s.id);
    perform pickup_internal.signal();
    return jsonb_build_object('ok',true,'session',s.id);
  end if;
  if s.id is null or s.id is distinct from p_session_id then
    if p_action='end' and s.id is null and p_session_id is not null then return '{"ok":true}'; end if;
    raise exception 'This Open Gym session has ended or changed. Refresh and try again.';
  end if;

  fingerprint := extensions.hmac(convert_to(jsonb_build_array(p_action,p_payload)::text,'UTF8'),config.pepper,'sha256');
  select * into receipt from pickup_internal.receipts
    where session_id=s.id and browser_hash=browser and request_id=p_request_id;
  if found then
    if receipt.fingerprint <> fingerprint then raise exception 'Use a new request after editing your selection.'; end if;
    return receipt.result;
  end if;
  if s.paused and not admin then raise exception 'Open Gym queue changes are paused.'; end if;
  if not admin and (not pickup_internal.hit('queue:global', 240, interval '1 minute')
    or not pickup_internal.hit('queue:b:' || encode(browser,'hex'), 24, interval '1 minute')) then
    return '{"ok":false,"error":"Too many queue requests. Wait a moment and try again."}';
  end if;

  begin
    if p_action in ('close','reopen','pause','resume','end') then
      if p_action='end' then
        if s.registration_open or not coalesce((p_payload->>'confirm')::boolean,false) then
          raise exception 'Close registrations and explicitly confirm before ending the session.';
        end if;
        delete from pickup_internal.sessions where id=s.id;
        delete from pickup_internal.limits where scope like 'queue:%';
        perform pickup_internal.signal();
        return '{"ok":true}';
      end if;
      update pickup_internal.sessions set
        registration_open=case p_action when 'close' then false when 'reopen' then true else registration_open end,
        paused=case p_action when 'pause' then true when 'resume' then false else paused end where id=s.id;
    else
      front_id := pickup_internal.front(s.id);
      if p_action in ('next','skip','previous','reorder','remove_team') then
        if (p_payload->>'revision')::bigint is distinct from s.revision then
          raise exception 'The queue changed. Review the latest teams and try again.';
        end if;
        if p_action='previous' then
          select * into u from pickup_internal.undo where session_id=s.id;
          if u.team_id is null or u.team_id is distinct from (p_payload->>'target')::uuid then
            raise exception 'There is no longer a matching call to restore.';
          end if;
        elsif p_action in ('next','skip') and front_id is distinct from (p_payload->>'target')::uuid then
          raise exception 'Up Next changed. Review the latest queue and try again.';
        end if;
      end if;
      if not admin and p_action in ('next','previous') then
        target := 'shared';
        verifier := config.pin_hash;
      elsif not admin and p_action in ('leave','move','withdraw_sub') then
        pid := (p_payload->>'player')::uuid;
        if p_action='withdraw_sub' then
          select browser_hash,team_id into owner_hash,source_team from pickup_internal.substitutes where session_id=s.id and player_id=pid;
        else
          select browser_hash,team_id into owner_hash,source_team from pickup_internal.registrations where session_id=s.id and player_id=pid;
        end if;
        if not found then raise exception 'That signup no longer exists.'; end if;
        if (p_payload->>'from_team')::uuid is distinct from source_team then
          raise exception 'That signup moved. Review the current queue before changing it.';
        end if;
        if owner_hash is distinct from browser then
          target := pid::text;
          select pin_hash into verifier from pickup_internal.credentials where player_id=pid;
        end if;
      end if;
      if target is not null then
        if not pickup_internal.pin_allowed(browser,target) then
          return '{"ok":false,"error":"Too many PIN attempts. Wait up to 10 minutes or ask an organizer."}';
        end if;
        if not pickup_internal.check_pin(p_payload->>'pin',config.pepper,verifier) then
          perform pickup_internal.pin_failed(browser,target);
          return '{"ok":false,"error":"The PIN is incorrect."}';
        end if;
      end if;

      if p_action='next' then
        perform pickup_internal.advance(s,front_id);
      elsif p_action='previous' then
        perform pickup_internal.restore(s,u.snapshot);
      else
        perform pickup_internal.queue_action(p_action,s,p_payload,browser,admin,front_id);
      end if;
    end if;

    removed := pickup_internal.normalize(s.id);
    update pickup_internal.sessions set revision=revision+1 where id=s.id;
    outcome := jsonb_build_object('ok',true,'removed_subs',removed);
    insert into pickup_internal.receipts values(s.id,browser,p_request_id,fingerprint,outcome);
    perform pickup_internal.signal();
    return outcome;
  exception when raise_exception then
    return jsonb_build_object('ok',false,'error',sqlerrm);
  end;
end
$$;

-- Only display-safe records leave the database. No browser key, credential or undo snapshot leaves it.
create function public.pickup_read(p_browser text default null, p_offset integer default 0,
  p_display boolean default false)
returns jsonb language sql stable security definer set search_path = '' as $$
  with s as (select * from pickup_internal.sessions),
  ordered as (
    select t.id,t.number,t.position,t.had_players,
      coalesce(t.captain_hash=pickup_internal.browser_key(p_browser),false) as captain
    from s join pickup_internal.teams t on t.session_id=s.id
  ), front as (select * from ordered where had_players order by position limit 1),
  page as (
    select * from ordered
    where not p_display or had_players
    order by position offset case when p_display then 0 else greatest(p_offset,0) end
    limit case when p_display then 4 else 20 end
  ), roster as (
    select r.team_id,p.id,p.display_name,false as sub,
      coalesce(r.browser_hash=pickup_internal.browser_key(p_browser),false) as mine
    from s join pickup_internal.registrations r on r.session_id=s.id join pickup_internal.players p on p.id=r.player_id
    union all
    select x.team_id,p.id,p.display_name,true,
      coalesce(x.browser_hash=pickup_internal.browser_key(p_browser),false)
    from s join pickup_internal.substitutes x on x.session_id=s.id join pickup_internal.players p on p.id=x.player_id
  )
  select jsonb_build_object(
    'organizer',case when p_display then false else pickup_internal.organizer() end,
    'session',(select jsonb_build_object(
        'id',s.id,'paused',s.paused,'open',s.registration_open,'calls',s.calls,'revision',s.revision,
        'front',(select id from front),'front_room',(select pickup_internal.room(s.id,id) from front),
        'front_number',(select number from front),
        'can_skip',coalesce((select captain or pickup_internal.organizer() from front),false)
          and (select count(*) from ordered where had_players)>1,
        'undo',(select team_id from pickup_internal.undo where session_id=s.id),
        'occupied',(select count(*) from ordered where had_players),
        'total',(select count(*) from ordered)
      ) from s),
    'up_next',case when not p_display then (select jsonb_build_object(
        'id',f.id,'number',f.number,'players',
        (select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'name',r.display_name,
          'sub',r.sub,'mine',r.mine) order by r.sub,r.display_name),'[]') from roster r where r.team_id=f.id)
      ) from front f) end,
    'teams',(select coalesce(jsonb_agg(jsonb_build_object(
        'id',p.id,'number',p.number,'players',
        (select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'name',r.display_name,
           'sub',r.sub,'mine',r.mine and not p_display) order by r.sub,r.display_name),'[]') from roster r where r.team_id=p.id)
      ) order by p.position),'[]') from page p),
    'mine',case when p_display then '[]'::jsonb else
      (select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'name',r.display_name,
         'sub',r.sub,'team',r.team_id,'number',t.number) order by t.position,r.sub,r.display_name),'[]')
       from roster r join ordered t on t.id=r.team_id where r.mine) end,
    'pending',case when not p_display and pickup_internal.organizer()
      then (select count(*) from pickup_internal.requests) else null end
  )
$$;

create function public.pickup_directory(p_search text default '', p_offset integer default 0,
  p_mode text default 'public', p_team uuid default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  sid uuid;
  result jsonb;
begin
  if p_mode not in ('public','join','sub','manage','admin','requests','sub_override') then
    raise exception 'Unknown directory view.';
  end if;
  if p_mode in ('admin','requests','sub_override') and not pickup_internal.organizer() then
    raise exception 'Organizer access required.';
  end if;
  select id into sid from pickup_internal.sessions;
  if p_mode='requests' then
    select coalesce(jsonb_agg(to_jsonb(q)),'[]') into result from (
      select r.id,r.first_name,r.last_name,r.nickname,
        pickup_internal.label(r.first_name,r.last_name,r.nickname) as name,
        (select coalesce(jsonb_agg(p.display_name order by p.display_name),'[]') from pickup_internal.players p
          where lower(p.first_name)=lower(r.first_name) and lower(p.last_name)=lower(r.last_name)) as similar
      from pickup_internal.requests r
      where strpos(lower(pickup_internal.label(r.first_name,r.last_name,r.nickname)),lower(left(coalesce(p_search,''),120)))>0
      order by r.created_at,r.id offset greatest(p_offset,0) limit 41
    ) q;
  else
    select coalesce(jsonb_agg(to_jsonb(q)),'[]') into result from (
      select p.id,p.display_name as name,p.active,
        case when p_mode='admin' then p.first_name end as first_name,
        case when p_mode='admin' then p.last_name end as last_name,
        case when p_mode='admin' then p.nickname end as nickname,
        case when p_mode='manage' then r.team_id end as team,
        case when p_mode='manage' then x.team_id end as sub_team
      from pickup_internal.players p
      left join pickup_internal.registrations r on r.session_id=sid and r.player_id=p.id
      left join pickup_internal.substitutes x on x.session_id=sid and x.player_id=p.id
      left join pickup_internal.cooldown c on c.session_id=sid and c.player_id=p.id
      where (p.active or p_mode='admin')
        and strpos(lower(p.display_name),lower(left(coalesce(p_search,''),120)))>0
        and (p_mode <> 'join' or (r.player_id is null and c.player_id is null and x.team_id is distinct from p_team))
        and (p_mode not in ('sub','sub_override') or (x.player_id is null
          and pickup_internal.sub_eligible(sid,p.id,p_team,p_mode='sub_override')))
        and (p_mode <> 'manage' or r.player_id is not null or x.player_id is not null)
      order by lower(p.display_name),p.id offset greatest(p_offset,0) limit 41
    ) q;
  end if;
  return result;
end
$$;

revoke all on all tables in schema pickup_internal from public, anon, authenticated;
revoke all on all functions in schema pickup_internal from public, anon, authenticated;
revoke all on function public.pickup_read(text,integer,boolean),
  public.pickup_directory(text,integer,text,uuid),
  public.pickup_action(text,uuid,uuid,text,jsonb) from public, anon, authenticated;
grant execute on function public.pickup_read(text,integer,boolean),
  public.pickup_directory(text,integer,text,uuid),
  public.pickup_action(text,uuid,uuid,text,jsonb) to anon, authenticated;

notify pgrst, 'reload schema';
commit;
