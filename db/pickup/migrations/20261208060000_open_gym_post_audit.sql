begin;

set local lock_timeout = '5s';

-- Keep migration and application writes in the same lock order.
select singleton from pickup_internal.settings for update;

alter table pickup_internal.settings
  add column directory_revision bigint not null default 0,
  add column organizer_directory_revision bigint not null default 0;
alter table pickup_internal.players add column version bigint not null default 0;
alter table pickup_internal.registrations add column membership uuid;
alter table pickup_internal.substitutes add column membership uuid;
update pickup_internal.registrations set membership = gen_random_uuid();
update pickup_internal.substitutes set membership = gen_random_uuid();
alter table pickup_internal.registrations alter column membership set not null;
alter table pickup_internal.substitutes alter column membership set not null;
drop index pickup_internal.pickup_pending_names;
create index pickup_sub_browser on pickup_internal.substitutes (session_id,browser_hash);

-- A transfer or insertion (including restoration from a pre-migration undo
-- snapshot) creates a fresh identity for the signup being acted on.
create function pickup_internal.identify_membership()
returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    new.membership := gen_random_uuid();
  elsif (new.team_id,new.browser_hash) is distinct from (old.team_id,old.browser_hash) then
    new.membership := gen_random_uuid();
  end if;
  return new;
end
$$;

create trigger identify_membership before insert or update of team_id,browser_hash
  on pickup_internal.registrations for each row execute function pickup_internal.identify_membership();
create trigger identify_membership before insert or update of team_id,browser_hash
  on pickup_internal.substitutes for each row execute function pickup_internal.identify_membership();

-- The UUID's time bound prevents a delayed replay even after the receipt is
-- purged. Digests are keyed and contain no stored profile, PIN or session data.
create table pickup_internal.operation_receipts (
  request_key bytea primary key,
  fingerprint bytea not null,
  expires_at timestamptz not null
);
create index pickup_operation_expiry on pickup_internal.operation_receipts (expires_at);
alter table pickup_internal.operation_receipts enable row level security;
revoke all on pickup_internal.operation_receipts from public, anon, authenticated;
revoke all on function pickup_internal.identify_membership() from public, anon, authenticated;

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
      insert into pickup_internal.requests(first_name,last_name,nickname,pin_hash,browser_hash,request_id)
        values (first,last,chosen_nickname,pickup_internal.hash_pin(pin,secret),browser,request_id);
      return '{"ok":true}';
    end if;
    verifier := pickup_internal.hash_pin(pin,secret);
  end if;

  if action in ('edit_profile','active_profile','reset_pin') and not exists (
    select 1 from pickup_internal.players p where p.id=pid
      and p.version = nullif(payload->>'version','')::bigint
  ) then
    raise exception 'This player profile changed. Refresh and review it before trying again.';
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
    if action in ('edit_profile','active_profile','reset_pin') then
      update pickup_internal.players set version=version+1 where id=pid;
    end if;
  exception when unique_violation then
    raise exception 'That display name is already in use. Add a distinguishing nickname.';
  end;
  return jsonb_build_object('ok',true,'removed_subs',removed);
end
$$;

create or replace function public.pickup_action(p_action text, p_session_id uuid, p_request_id uuid,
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
  membership_id uuid;
  operation_key bytea;
  request_expires timestamptz;
  stored_fingerprint bytea;
  is_profile boolean := p_action in ('request_profile','approve_profile','reject_profile','create_profile',
    'edit_profile','reset_pin','active_profile');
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

  if p_action not in ('request_profile','join','move','leave','sub','withdraw_sub','skip','next','previous')
    and not admin then
    raise exception 'Organizer access required.';
  end if;
  select * into s from pickup_internal.sessions;

  if is_profile or p_action='start' then
    -- UUIDv7 has a 48-bit Unix millisecond timestamp. Old clients cannot
    -- replay an operation from before these protections were installed.
    if substr(p_request_id::text,15,1) <> '7' then
      raise exception 'Refresh Open Gym before sending a new request.';
    end if;
    request_expires := to_timestamp(
      (('x' || left(replace(p_request_id::text,'-',''),12))::bit(48)::bigint) / 1000.0
    ) + interval '24 hours';
    if request_expires <= statement_timestamp()
      or request_expires > statement_timestamp() + interval '24 hours 10 minutes' then
      raise exception 'This request is outside the retry window. Check the current state and refresh Open Gym.';
    end if;
    delete from pickup_internal.operation_receipts where expires_at <= statement_timestamp();
    operation_key := extensions.hmac(convert_to(jsonb_build_array(
      encode(browser,'hex'),p_request_id,case when p_action <> 'request_profile' then auth.uid() end
    )::text,'UTF8'),config.pepper,'sha256');
    fingerprint := extensions.hmac(convert_to(jsonb_build_array(p_action,p_session_id,p_payload)::text,'UTF8'),
      config.pepper,'sha256');
    select r.fingerprint into stored_fingerprint from pickup_internal.operation_receipts r
      where r.request_key=operation_key;
    if found then
      if stored_fingerprint <> fingerprint then
        raise exception 'Use a new request after editing your selection.';
      end if;
      if p_action='start' and s.start_request=p_request_id and s.start_browser=browser then
        return jsonb_build_object('ok',true,'session',s.id);
      end if;
      return '{"ok":true}';
    end if;

    if p_action='start' then
      if s.id is not null then raise exception 'An Open Gym session is already running.'; end if;
      if p_session_id is not null then raise exception 'Refresh before starting a session.'; end if;
      insert into pickup_internal.sessions(start_request,start_browser)
        values(p_request_id,browser) returning * into s;
      perform pickup_internal.normalize(s.id);
      outcome := jsonb_build_object('ok',true,'session',s.id);
    else
      if p_action='active_profile' and (p_payload->>'active')::boolean is false
        and (s.id is distinct from p_session_id or s.revision is distinct from (p_payload->>'revision')::bigint) then
        raise exception 'The queue changed. Review the player and current signups before deactivating.';
      end if;
      outcome := pickup_internal.profile_action(p_action,p_payload,browser,p_request_id,admin,config.pepper);
    end if;
    if (outcome->>'ok')::boolean then
      insert into pickup_internal.operation_receipts values(operation_key,fingerprint,request_expires);
      if is_profile then
        update pickup_internal.settings set
          organizer_directory_revision=organizer_directory_revision+1,
          directory_revision=directory_revision+case
            when p_action in ('approve_profile','create_profile','edit_profile','active_profile') then 1 else 0 end;
      end if;
      perform pickup_internal.signal();
    end if;
    return outcome;
  end if;

  if p_action='shared_pin' then
    if not coalesce((p_payload->>'pin') ~ '^[0-9]{4}$',false) then raise exception 'Enter a four-digit PIN.'; end if;
    update pickup_internal.settings set pin_hash=pickup_internal.hash_pin(p_payload->>'pin',config.pepper);
    delete from pickup_internal.limits where scope='pin:t:shared';
    return '{"ok":true}';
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
        if (p_payload->>'revision')::bigint is distinct from s.revision then
          raise exception 'The queue changed. Review the latest signups before confirming End Session.';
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
      elsif p_action in ('leave','move','withdraw_sub') then
        pid := (p_payload->>'player')::uuid;
        if p_action='withdraw_sub' then
          select browser_hash,team_id,membership into owner_hash,source_team,membership_id from pickup_internal.substitutes where session_id=s.id and player_id=pid;
        else
          select browser_hash,team_id,membership into owner_hash,source_team,membership_id from pickup_internal.registrations where session_id=s.id and player_id=pid;
        end if;
        if not found then raise exception 'That signup no longer exists.'; end if;
        if (p_payload->>'from_team')::uuid is distinct from source_team
          or (p_payload->>'membership')::uuid is distinct from membership_id then
          raise exception 'That signup changed. Review the current signup before changing it.';
        end if;
        if not admin and owner_hash is distinct from browser then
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

create or replace function public.pickup_read(p_browser text default null, p_offset integer default 0,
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
  ), visible as (
    select id from page union select id from front where not p_display
  ), roster as (
    select r.team_id,p.id,p.display_name,false as sub,r.membership,
      coalesce(r.browser_hash=pickup_internal.browser_key(p_browser),false) as mine
    from s join pickup_internal.registrations r on r.session_id=s.id join visible v on v.id=r.team_id join pickup_internal.players p on p.id=r.player_id
    union all
    select x.team_id,p.id,p.display_name,true,x.membership,
      coalesce(x.browser_hash=pickup_internal.browser_key(p_browser),false)
    from s join pickup_internal.substitutes x on x.session_id=s.id join visible v on v.id=x.team_id join pickup_internal.players p on p.id=x.player_id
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
        'undo_number',(select snapshot->'team'->'number' from pickup_internal.undo where session_id=s.id),
        'occupied',(select count(*) from ordered where had_players),
        'total',(select count(*) from ordered)
      ) from s),
    'up_next',case when not p_display then (select jsonb_build_object(
        'id',f.id,'number',f.number,'players',
        (select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'name',r.display_name,
          'sub',r.sub,'mine',r.mine,'membership',r.membership) order by r.sub,r.display_name),'[]') from roster r where r.team_id=f.id)
      ) from front f) end,
    'teams',(select coalesce(jsonb_agg(jsonb_build_object(
        'id',p.id,'number',p.number,'players',
        (select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'name',r.display_name,
           'sub',r.sub,'mine',r.mine and not p_display,
           'membership',case when not p_display then r.membership end) order by r.sub,r.display_name),'[]') from roster r where r.team_id=p.id)
      ) order by p.position),'[]') from page p),
    'directory_revision',case when not p_display then
      (select case when pickup_internal.organizer() then organizer_directory_revision else directory_revision end
        from pickup_internal.settings) end,
    'pending',case when not p_display and pickup_internal.organizer()
      then (select count(*) from pickup_internal.requests) else null end
  )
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
        exists(select 1 from pickup_internal.requests other where other.id<>r.id and
          lower(pickup_internal.label(other.first_name,other.last_name,other.nickname)) =
          lower(pickup_internal.label(r.first_name,r.last_name,r.nickname))) as same_pending_name,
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
        case when p_mode='manage' then x.team_id end as sub_team,
        case when p_mode='manage' then r.membership end as membership,
        case when p_mode='manage' then x.membership end as sub_membership,
        case when p_mode='admin' then p.version end as version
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

-- Only the requested browser's page is assembled, using the ownership indexes.
create function public.pickup_owned(p_browser text, p_offset integer default 0)
returns jsonb language sql stable security definer set search_path = '' as $$
  with s as (select id,revision from pickup_internal.sessions),
  owner_key as (select pickup_internal.browser_key(p_browser) as hash),
  owned as (
    select r.player_id,r.team_id,r.membership,false as sub
    from s join pickup_internal.registrations r on r.session_id=s.id
    where r.browser_hash=(select hash from owner_key)
    union all
    select x.player_id,x.team_id,x.membership,true
    from s join pickup_internal.substitutes x on x.session_id=s.id
    where x.browser_hash=(select hash from owner_key)
  ), page as (
    select p.id,p.display_name as name,o.membership,o.sub,t.id as team,t.number,t.position
    from s join owned o on true
    join pickup_internal.players p on p.id=o.player_id
    join pickup_internal.teams t on t.session_id=s.id and t.id=o.team_id
    order by t.position,o.sub,p.display_name,p.id offset greatest(p_offset,0) limit 21
  )
  select jsonb_build_object('session',(select id from s),'revision',(select revision from s),
    'rows',(select coalesce(jsonb_agg(to_jsonb(p)-'position' order by p.position,p.sub,p.name,p.id),'[]')
      from page p))
$$;

-- Reconcile up to six selections even when they span search result pages.
create function public.pickup_signup_status(p_team uuid, p_mode text, p_players uuid[])
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  s pickup_internal.sessions;
  admin boolean := pickup_internal.organizer();
  capacity integer := 0;
  eligible jsonb := '[]';
begin
  if p_mode not in ('join','sub','sub_override') or p_mode is null
    or coalesce(cardinality(p_players),0)>6 then
    raise exception 'Invalid signup check.';
  end if;
  if p_mode='sub_override' and not admin then raise exception 'Organizer access required.'; end if;
  select * into s from pickup_internal.sessions;
  if s.id is not null and (admin or not s.paused)
    and ((p_mode='join' and (s.registration_open or admin))
      or (p_mode<>'join' and p_team=pickup_internal.front(s.id)))
    and exists(select 1 from pickup_internal.teams where session_id=s.id and id=p_team) then
    capacity := pickup_internal.room(s.id,p_team);
    select coalesce(jsonb_agg(p.id),'[]') into eligible
      from pickup_internal.players p
      left join pickup_internal.registrations r on r.session_id=s.id and r.player_id=p.id
      left join pickup_internal.substitutes x on x.session_id=s.id and x.player_id=p.id
      left join pickup_internal.cooldown c on c.session_id=s.id and c.player_id=p.id
      where p.id=any(p_players) and p.active
        and ((p_mode='join' and r.player_id is null and c.player_id is null and x.team_id is distinct from p_team)
          or (p_mode<>'join' and x.player_id is null
            and pickup_internal.sub_eligible(s.id,p.id,p_team,p_mode='sub_override')));
  end if;
  return jsonb_build_object('session',s.id,'revision',s.revision,'room',capacity,'eligible',eligible);
end
$$;

revoke all on function public.pickup_owned(text,integer), public.pickup_signup_status(uuid,text,uuid[])
  from public, anon, authenticated;
grant execute on function public.pickup_owned(text,integer), public.pickup_signup_status(uuid,text,uuid[])
  to anon, authenticated;

notify pgrst, 'reload schema';
commit;
