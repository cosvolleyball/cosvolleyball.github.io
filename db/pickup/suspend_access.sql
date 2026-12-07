-- Recovery only. Disable Pickup without clearing any queue or directory data.
begin;
revoke execute on function public.pickup_read(text,integer,boolean),
  public.pickup_directory(text,integer,text,uuid),
  public.pickup_action(text,uuid,uuid,text,jsonb) from public, anon, authenticated;
notify pgrst, 'reload schema';
commit;
