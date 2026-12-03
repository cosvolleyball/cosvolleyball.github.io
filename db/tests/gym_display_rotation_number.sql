-- Run on an isolated database with the release migrations applied.
begin;
update public.tm_sessions set status='ended',ended_at=now() where status='active';
insert into public.tm_sessions(id,event_title,event_visibility,format)
values('a4d66350-ffb8-415c-b627-b833e65c83a8','Rotation fixture','private',6);
insert into public.tm_rotations(session_id,sequence,playing_format,status)
values ('a4d66350-ffb8-415c-b627-b833e65c83a8',2,6,'completed'),
       ('a4d66350-ffb8-415c-b627-b833e65c83a8',3,4,'published'),
       ('a4d66350-ffb8-415c-b627-b833e65c83a8',4,6,'draft');
set local role anon;
do $$
declare payload jsonb := public.tm_public_snapshot();
begin
  if payload->>'rotation_number' is distinct from '3'
     or payload->>'rotation_status' is distinct from 'published'
     or payload->>'format' is distinct from '4'
     or payload->'allowed_formats' is distinct from '[4,6]'::jsonb
     or payload - array['active','session_id','event_title','format','allowed_formats',
       'revision','rotation_id','rotation_status','rotation_number','teams','games'] <> '{}'::jsonb
  then raise exception 'Public snapshot must show the published rotation and its allowlisted fields'; end if;
end $$;
rollback;
