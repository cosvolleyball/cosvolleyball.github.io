create or replace function public.tm_org_start_session(
  p_event_id uuid,
  p_format smallint default 6,
  p_balance_skill boolean default true,
  p_balance_gender boolean default false,
  p_balance_positions boolean default false
)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_session uuid;
  v_event public.events%rowtype;
begin
  if auth.uid() is null or not exists
    (select 1 from public.organizers where user_id = auth.uid()) then
    raise exception 'Organizer access required' using errcode = '42501';
  end if;
  -- Signup, promotion and cancellation lock the event before changing its roster.
  -- Read the event once and keep it stable through both roster import queries.
  select * into v_event from public.events
    where id=p_event_id and status='published' for share;
  if not found then
    raise exception 'Published source event not found' using errcode = '22023';
  end if;
  if p_format not in (4, 5, 6) then
    raise exception 'Format must be 4v4, 5v5 or 6v6' using errcode = '22023';
  end if;
  if p_format=5 and v_event.visibility='private' then
    raise exception 'Private competitive events support only 4v4 or 6v6'
      using errcode='22023';
  end if;
  -- The unique active-session index rejects concurrent starts atomically.
  insert into public.tm_sessions(event_id, event_title, event_visibility,
    format, balance_skill, balance_gender, balance_positions, created_by)
  values(v_event.id, v_event.title, v_event.visibility, p_format, coalesce(p_balance_skill,true),
    coalesce(p_balance_gender,false),
    case when p_format = 4 then false else coalesce(p_balance_positions,false) end,
    auth.uid())
  returning id into v_session;

  -- A returning player's curated profile (skill, gender, positions)
  -- must never be overwritten by a registration import.
  insert into public.tm_profiles (email, display_name)
  select distinct on (lower(btrim(r.player_email)))
    lower(btrim(r.player_email)), btrim(r.player_name)
  from public.registrations r
  where r.event_id = p_event_id
    and r.registration_status in ('registered','waitlisted')
  order by lower(btrim(r.player_email)),
    case when r.registration_status='registered' then 0 else 1 end,
    r.created_at asc, r.id asc
  on conflict (email) do nothing;

  -- Confirmed registrations are presumed present, saving the organizer
  -- from checking everyone in individually. Waitlisted players are visible
  -- in the roster but excluded from teams until explicitly included.
  -- Absence/walk-ins are tracked here ONLY, never in registrations/payments.
  insert into public.tm_session_players
    (session_id, profile_id, registration_id, display_name, attendance)
  select distinct on (p.id)
    v_session, p.id, r.id, btrim(r.player_name),
    case when r.registration_status='registered'
      then 'present' else 'candidate' end
  from public.registrations r
  join public.tm_profiles p on p.email = lower(btrim(r.player_email))
  where r.event_id = p_event_id
    and r.registration_status in ('registered','waitlisted')
  order by p.id, case when r.registration_status='registered' then 0 else 1 end,
    r.created_at asc, r.id asc;

  insert into public.tm_action_audit(session_id, action, actor_user_id)
    values (v_session, 'start_session', auth.uid());
  return v_session;
end $$;
