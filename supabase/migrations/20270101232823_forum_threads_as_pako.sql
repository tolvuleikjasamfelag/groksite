set local lock_timeout = '5s';

alter table public.forum_threads
  add column as_pako boolean not null default false;

create or replace function public.guard_forum_thread_as_pako()
returns trigger
language plpgsql
set search_path to ''
as $function$
declare
  v_master boolean;
begin
  if tg_op = 'INSERT' then
    if new.as_pako is not true then return new; end if;
  else
    if new.as_pako is not distinct from old.as_pako then return new; end if;
  end if;

  if current_user in ('postgres', 'supabase_admin', 'service_role') then
    return new;
  end if;

  select exists (
    select 1 from public.profiles p
    where p.id = (select auth.uid()) and p.is_admin is true
  ) into v_master;

  if not v_master then
    raise exception using errcode = '42501', message = 'FORUM_PAKO_MASTER_ONLY';
  end if;
  return new;
end;
$function$;

revoke all on function public.guard_forum_thread_as_pako() from public, anon, authenticated;

create trigger forum_threads_guard_as_pako
  before insert or update on public.forum_threads
  for each row execute function public.guard_forum_thread_as_pako();

-- Master can change the display author; the trigger rejects every other member.
grant update (as_pako) on public.forum_threads to authenticated;

update public.forum_threads
set as_pako = true
where id = '77062e65-6ca8-4f68-8f4f-81a2dd0ac5ca'
  and author_id = 'ae984377-a1f2-4c21-8992-54c192894f35';

notify pgrst, 'reload schema';
