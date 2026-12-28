-- Heimsóknir: do not count visits from logged-in staff (Master, Moderator, Developer, or any future staff role).
-- Still strictly anonymous: only the daily hit count is stored, never a user id.
create or replace function public.record_site_visit()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
begin
  if uid is not null and (
       exists (select 1 from public.profiles p where p.id = uid and p.is_admin is true)
    or exists (select 1 from public.admin_roles r where r.user_id = uid)
  ) then
    return;
  end if;

  insert into public.site_daily_visits as v (day, hits)
  values ((now() at time zone 'Atlantic/Reykjavik')::date, 1)
  on conflict (day) do update
    set hits = v.hits + 1;
end;
$$;

revoke all on function public.record_site_visit() from public;
grant execute on function public.record_site_visit() to anon, authenticated;
