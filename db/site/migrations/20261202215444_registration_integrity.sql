-- Apply as one migration. Existing clients can still call the six-argument RPC.
lock table public.events in share row exclusive mode;
alter table public.registrations
  add column request_id uuid,
  add column registration_notice text,
  add column paid_amount_cents integer check (paid_amount_cents >= 0);

create unique index registrations_one_active_email
  on public.registrations(event_id, lower(btrim(player_email)))
  where registration_status <> 'cancelled';
create unique index registrations_event_request
  on public.registrations(event_id, request_id) where request_id is not null;

-- A legacy payment has no amount column. Preserve the previously displayed
-- total only if the event history contains no contradictory price evidence.
do $$
begin
  if exists (
    select 1 from public.registrations r join public.event_audit_log a on a.event_id=r.event_id
    where r.payment_status='paid' and a.action='updated' and a.changes ? 'price_cents'
  ) then raise exception 'Review legacy paid amounts for events with price edits before migration'; end if;
end $$;
update public.registrations r set paid_amount_cents=e.price_cents
from public.events e where r.event_id=e.id and r.payment_status='paid';

create function volleyball_internal.snapshot_paid_amount() returns trigger
language plpgsql set search_path='' as $$
begin
  if new.payment_status='paid' and (tg_op='INSERT' or old.payment_status <> 'paid') then
    select price_cents into strict new.paid_amount_cents from public.events where id=new.event_id;
  elsif tg_op='UPDATE' then
    new.paid_amount_cents := old.paid_amount_cents;
  else
    new.paid_amount_cents := null;
  end if;
  return new;
end $$;
revoke all on function volleyball_internal.snapshot_paid_amount() from public, anon, authenticated;
create trigger registration_paid_amount before insert or update on public.registrations
for each row execute function volleyball_internal.snapshot_paid_amount();
alter table public.registrations add constraint registrations_paid_amount_required
  check (payment_status <> 'paid' or paid_amount_cents is not null);

create function public.register_for_open_gym(
  p_event_id uuid, p_name text, p_email text, p_phone text, p_payment_method text,
  p_invite_token uuid, p_request_id uuid
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  event public.events%rowtype;
  previous public.registrations%rowtype;
  receipt jsonb;
begin
  if p_request_id is null then raise exception 'Registration request ID required'; end if;
  select * into event from public.events where id=p_event_id for update;
  if not found or event.status <> 'published' or event.ends_at <= now() then
    raise exception 'This event is not available for registration.';
  end if;
  if event.visibility='private' and event.invite_token is distinct from p_invite_token then
    raise exception 'A valid invitation link is required for this event.';
  end if;
  select * into previous from public.registrations where event_id=p_event_id and request_id=p_request_id;
  if found then
    if previous.player_email is distinct from lower(btrim(p_email)) then
      raise exception 'Registration request does not match this email.';
    end if;
    if previous.registration_status='cancelled' then
      raise exception 'This registration was cancelled. Submit again to register.' using errcode='VB002';
    end if;
    if previous.player_name is distinct from btrim(p_name)
       or previous.payment_method is distinct from p_payment_method
       or previous.player_phone is distinct from nullif(btrim(p_phone),'') then
      raise exception 'Your earlier registration was saved with different details. Check your confirmation email.';
    end if;
    return jsonb_build_object('id',previous.id,'status',previous.registration_status,
      'eligibility_notice',case when previous.registration_status='waitlisted' then previous.registration_notice end);
  end if;

  -- The existing implementation owns validation, promotion, capacity and email
  -- notification. Recording the retry key shares its transaction.
  receipt := public.register_for_open_gym(p_event_id,p_name,p_email,p_phone,p_payment_method,p_invite_token);
  update public.registrations set request_id=p_request_id, registration_notice=receipt->>'eligibility_notice'
    where id=(receipt->>'id')::uuid;
  return receipt - 'manage_token';
end $$;
revoke all on function public.register_for_open_gym(uuid,text,text,text,text,uuid,uuid) from public;
grant execute on function public.register_for_open_gym(uuid,text,text,text,text,uuid,uuid) to anon,authenticated;

-- RLS applies to the entire operation. Lock the event before the registration,
-- matching signup, promotion and cancellation by emailed management token.
create function public.organizer_cancel_registration(p_registration_id uuid) returns void
language plpgsql security invoker set search_path='' as $$
declare
  parent_id uuid;
begin
  select e.id into parent_id from public.events e join public.registrations r on r.event_id=e.id
  where r.id=p_registration_id for update of e;
  if not found then raise exception 'Registration unavailable'; end if;
  update public.registrations set registration_status='cancelled'
  where id=p_registration_id and event_id=parent_id and registration_status <> 'cancelled';
end $$;
revoke all on function public.organizer_cancel_registration(uuid) from public,anon;
grant execute on function public.organizer_cancel_registration(uuid) to authenticated;
