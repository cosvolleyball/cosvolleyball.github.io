-- Recovery only. Re-enable after confirming the intended Pickup schema and code.
begin;
revoke execute on function public.pickup_read(text,integer,boolean),
  public.pickup_directory(text,integer,text,uuid),
  public.pickup_action(text,uuid,uuid,text,jsonb),
  public.pickup_owned(text,integer), public.pickup_signup_status(uuid,text,uuid[]),
  public.pickup_server_time() from public;
grant execute on function public.pickup_read(text,integer,boolean),
  public.pickup_directory(text,integer,text,uuid),
  public.pickup_action(text,uuid,uuid,text,jsonb),
  public.pickup_owned(text,integer), public.pickup_signup_status(uuid,text,uuid[]),
  public.pickup_server_time() to anon, authenticated;
notify pgrst, 'reload schema';
commit;
