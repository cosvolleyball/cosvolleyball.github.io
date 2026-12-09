begin;

-- Return the current public labels for at most six eligible selections.
create or replace function public.pickup_signup_status(p_team uuid, p_mode text, p_players uuid[])
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  s pickup_internal.sessions;
  admin boolean := pickup_internal.organizer();
  capacity integer := 0;
  eligible jsonb := '[]';
  labels jsonb := '{}';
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
    select coalesce(jsonb_agg(p.id),'[]'),
      coalesce(jsonb_object_agg(p.id,pickup_internal.public_label(p.first_name,p.last_name,p.nickname)),'{}')
      into eligible, labels
      from pickup_internal.players p
      left join pickup_internal.registrations r on r.session_id=s.id and r.player_id=p.id
      left join pickup_internal.substitutes x on x.session_id=s.id and x.player_id=p.id
      left join pickup_internal.cooldown c on c.session_id=s.id and c.player_id=p.id
      where p.id=any(p_players) and p.active
        and ((p_mode='join' and r.player_id is null and c.player_id is null and x.team_id is distinct from p_team)
          or (p_mode<>'join' and x.player_id is null
            and pickup_internal.sub_eligible(s.id,p.id,p_team,p_mode='sub_override')));
  end if;
  return jsonb_build_object('session',s.id,'revision',s.revision,'room',capacity,
    'eligible',eligible,'labels',labels);
end
$$;

notify pgrst, 'reload schema';
commit;
