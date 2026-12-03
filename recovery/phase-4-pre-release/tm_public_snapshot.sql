-- Phase 4 COS pre-release definition captured from production.
-- Owner: postgres. Function ACL: {postgres=X/postgres,anon=X/postgres,authenticated=X/postgres}
-- CREATE OR REPLACE keeps the existing owner and execution grants.
CREATE OR REPLACE FUNCTION public.tm_public_snapshot()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_session public.tm_sessions%rowtype;
  v_rotation uuid;
  v_rotation_status text;
  v_rotation_format smallint;
  v_title text;
  v_teams jsonb;
  v_games jsonb;
begin
  select * into v_session from public.tm_sessions
  where status = 'active' limit 1;
  if not found then
    return jsonb_build_object('active',false);
  end if;

  v_title := v_session.event_title;
  select id,status,playing_format into v_rotation,v_rotation_status,v_rotation_format
    from public.tm_rotations
    where session_id=v_session.id
      and status in ('published','completed','ended_early')
    order by sequence desc limit 1;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', t.id, 'label', t.label, 'court',t.court, 'seed',t.seed,
    'players', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', sp.id, 'name', sp.display_name) order by sp.display_name,sp.id)
      from public.tm_memberships m
      join public.tm_session_players sp on sp.id = m.session_player_id
      where m.team_id=t.id
    ),'[]'::jsonb)
  ) order by t.seed),'[]'::jsonb)
  into v_teams from public.tm_teams t where t.rotation_id=v_rotation;

  select coalesce(jsonb_agg(jsonb_build_object(
    'id', g.id, 'round',g.round_number, 'court',g.court,
    'team_a_id',g.team_a_id, 'team_b_id',g.team_b_id,
    'winner_team_id',g.winner_team_id,'status',g.status
  ) order by g.round_number,g.court),'[]'::jsonb)
  into v_games from public.tm_games g where g.rotation_id=v_rotation;

  return jsonb_build_object(
    'active',true,
    'session_id',v_session.id,
    'event_title',v_title,
    'format',coalesce(v_rotation_format,v_session.format),
    'allowed_formats',case when v_session.event_visibility='private'
      then jsonb_build_array(4,6) else jsonb_build_array(4,5,6) end,
    'revision',v_session.revision,
    'rotation_id',v_rotation,
    'rotation_status',v_rotation_status,
    'teams',v_teams,
    'games',v_games
  );
end $function$;
