begin;

-- New request IDs use the same clock as the existing replay-window check.
create function public.pickup_server_time()
returns bigint
language sql stable security invoker set search_path = ''
as $$
  select floor(extract(epoch from statement_timestamp()) * 1000)::bigint
$$;

revoke all on function public.pickup_server_time() from public, anon, authenticated;
grant execute on function public.pickup_server_time() to anon, authenticated;
notify pgrst, 'reload schema';

commit;
