begin;

set local lock_timeout = '5s';

-- Serialize with profile actions. A conflicting active name aborts the transaction
-- and leaves the profiles intact.
select singleton from pickup_internal.settings for update;

create function pickup_internal.public_label(first_name text, last_name text, nickname text)
returns text language sql immutable set search_path = '' as $$
  select coalesce(nullif(nickname,''),pickup_internal.label(first_name,last_name,null))
$$;

revoke all on function pickup_internal.public_label(text,text,text) from public, anon, authenticated;

-- Preserve the existing private display name and its uniqueness check. The same
-- profile action error handles collisions on this public label.
create unique index pickup_active_public_labels on pickup_internal.players
  (lower(pickup_internal.public_label(first_name,last_name,nickname))) where active;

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
    select r.team_id,p.id,pickup_internal.public_label(p.first_name,p.last_name,p.nickname) as name,false as sub,r.membership,
      coalesce(r.browser_hash=pickup_internal.browser_key(p_browser),false) as mine
    from s join pickup_internal.registrations r on r.session_id=s.id join visible v on v.id=r.team_id join pickup_internal.players p on p.id=r.player_id
    union all
    select x.team_id,p.id,pickup_internal.public_label(p.first_name,p.last_name,p.nickname) as name,true,x.membership,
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
        (select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'name',r.name,
          'sub',r.sub,'mine',r.mine,'membership',r.membership) order by r.sub,r.name),'[]') from roster r where r.team_id=f.id)
      ) from front f) end,
    'teams',(select coalesce(jsonb_agg(jsonb_build_object(
        'id',p.id,'number',p.number,'players',
        (select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'name',r.name,
           'sub',r.sub,'mine',r.mine and not p_display,
           'membership',case when not p_display then r.membership end) order by r.sub,r.name),'[]') from roster r where r.team_id=p.id)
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
  -- Keep the old call signature for open tabs, but retire the standalone listing.
  if p_mode='public' then return '[]'; end if;
  if p_mode is null or p_mode not in ('join','sub','manage','admin','requests','sub_override') then
    raise exception 'Unknown directory view.';
  end if;
  if p_mode in ('admin','requests','sub_override') and not pickup_internal.organizer() then
    raise exception 'Organizer access required.';
  end if;
  if p_mode in ('join','sub','sub_override') and
    (public.pickup_signup_status(p_team,p_mode,'{}')->>'room')::integer=0 then
    return '[]';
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
  elsif p_mode='admin' then
    select coalesce(jsonb_agg(to_jsonb(q)),'[]') into result from (
      select p.id,p.display_name as name,p.active,p.first_name,p.last_name,p.nickname,p.version
      from pickup_internal.players p
      where strpos(lower(p.display_name),lower(left(coalesce(p_search,''),120)))>0
      order by lower(p.display_name),p.id offset greatest(p_offset,0) limit 41
    ) q;
  else
    select coalesce(jsonb_agg(case when p_mode='manage' then to_jsonb(q)
      else jsonb_build_object('id',q.id,'name',q.name) end),'[]') into result from (
      select p.id,label.name,r.team_id as team,x.team_id as sub_team,
        r.membership,x.membership as sub_membership
      from pickup_internal.players p
      left join pickup_internal.registrations r on r.session_id=sid and r.player_id=p.id
      left join pickup_internal.substitutes x on x.session_id=sid and x.player_id=p.id
      left join pickup_internal.cooldown c on c.session_id=sid and c.player_id=p.id
      cross join lateral (select pickup_internal.public_label(p.first_name,p.last_name,p.nickname) as name) label
      where p.active
        and strpos(lower(label.name),lower(left(coalesce(p_search,''),120)))>0
        and (p_mode <> 'join' or (r.player_id is null and c.player_id is null and x.team_id is distinct from p_team))
        and (p_mode not in ('sub','sub_override') or (x.player_id is null
          and pickup_internal.sub_eligible(sid,p.id,p_team,p_mode='sub_override')))
        and (p_mode <> 'manage' or r.player_id is not null or x.player_id is not null)
      order by lower(label.name),p.id offset greatest(p_offset,0) limit 41
    ) q;
  end if;
  return result;
end
$$;

create or replace function public.pickup_owned(p_browser text, p_offset integer default 0)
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
    select p.id,pickup_internal.public_label(p.first_name,p.last_name,p.nickname) as name,o.membership,o.sub,t.id as team,t.number,t.position
    from s join owned o on true
    join pickup_internal.players p on p.id=o.player_id
    join pickup_internal.teams t on t.session_id=s.id and t.id=o.team_id
    order by t.position,o.sub,name,p.id offset greatest(p_offset,0) limit 21
  )
  select jsonb_build_object('session',(select id from s),'revision',(select revision from s),
    'rows',(select coalesce(jsonb_agg(to_jsonb(p)-'position' order by p.position,p.sub,p.name,p.id),'[]')
      from page p))
$$;

notify pgrst, 'reload schema';
commit;
