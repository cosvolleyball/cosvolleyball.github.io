begin;

set local lock_timeout = '5s';

alter table pickup_internal.players alter column last_name drop not null;
alter table pickup_internal.requests alter column last_name drop not null;

-- Existing nonempty last names produce identical labels, so stored labels and the
-- expression index stay valid without rewriting any existing rows.
create or replace function pickup_internal.label(first_name text, last_name text, nickname text)
returns text language sql immutable set search_path = '' as $$
  select first_name || coalesce(' ' || nullif(last_name,''), '') || coalesce(' (' || nickname || ')', '')
$$;

create or replace function pickup_internal.profile_action(action text, payload jsonb, browser bytea,
  request_id uuid, admin boolean, secret bytea)
returns jsonb language plpgsql set search_path = '' as $$
declare
  pid uuid := (payload->>'player')::uuid;
  pending pickup_internal.requests;
  first text := btrim(regexp_replace(payload->>'first','[[:space:]]+',' ','g'));
  last text := nullif(btrim(regexp_replace(payload->>'last','[[:space:]]+',' ','g')),'');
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
    if not (payload ? 'last') then last := pending.last_name; end if;
    if not (payload ? 'nickname') then chosen_nickname := pending.nickname; end if;
    verifier := pending.pin_hash;
  end if;
  if action in ('request_profile','create_profile','approve_profile','edit_profile') then
    if coalesce(char_length(first),0) not between 1 and 60 or coalesce(char_length(last),0) > 60
      or coalesce(char_length(chosen_nickname),0) > 60
      or (first || coalesce(last,'') || coalesce(chosen_nickname,'')) ~ '[[:cntrl:]]' then
      raise exception 'Enter a first name. Names and nicknames may have up to 60 characters each.';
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
      update pickup_internal.players set first_name=first,
        last_name=case when payload ? 'last' then last else last_name end,
        nickname=chosen_nickname where id=pid;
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

create or replace function public.pickup_directory(p_search text default '', p_offset integer default 0,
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
          where lower(p.first_name)=lower(r.first_name)
            and lower(p.last_name) is not distinct from lower(r.last_name)) as similar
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

notify pgrst, 'reload schema';
commit;
