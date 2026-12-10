begin;

set local lock_timeout = '5s';

-- Target the singleton row explicitly. The hosted database rejects unfiltered UPDATEs.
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
            when p_action in ('approve_profile','create_profile','edit_profile','active_profile') then 1 else 0 end
        where singleton;
      end if;
      perform pickup_internal.signal();
    end if;
    return outcome;
  end if;

  if p_action='shared_pin' then
    if not coalesce((p_payload->>'pin') ~ '^[0-9]{4}$',false) then raise exception 'Enter a four-digit PIN.'; end if;
    update pickup_internal.settings set pin_hash=pickup_internal.hash_pin(p_payload->>'pin',config.pepper)
    where singleton;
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

commit;
