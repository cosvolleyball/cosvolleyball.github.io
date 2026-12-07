-- Recovery only. Re-enable after confirming the intended Pickup schema and code.
begin;
revoke execute on function public.pickup_read(text,integer,boolean),
  public.pickup_directory(text,integer,text,uuid),
  public.pickup_action(text,uuid,uuid,text,jsonb) from public;
grant execute on function public.pickup_read(text,integer,boolean),
  public.pickup_directory(text,integer,text,uuid),
  public.pickup_action(text,uuid,uuid,text,jsonb) to anon, authenticated;
notify pgrst, 'reload schema';
commit;
