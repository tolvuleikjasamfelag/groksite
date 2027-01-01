-- Private staff ideas and feedback.
create table public.staff_ideas (
  id uuid primary key default gen_random_uuid(),
  author_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  body text not null check (char_length(body) between 1 and 2000 and body ~ '[^[:space:]]'),
  status text not null default 'ny' check (status in ('ny', 'i_skodun', 'gert', 'nei_takk')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index staff_ideas_author_id_created_at_idx on public.staff_ideas (author_id, created_at desc);
create index staff_ideas_created_at_idx on public.staff_ideas (created_at desc);

alter table public.staff_ideas enable row level security;

revoke all on table public.staff_ideas from public, anon, authenticated;
grant select, insert, update, delete on table public.staff_ideas to authenticated;
grant all on table public.staff_ideas to service_role;

create policy staff_ideas_insert on public.staff_ideas
for insert to authenticated
with check (
  author_id = (select auth.uid())
  and status = 'ny'
  and (select public.get_my_role()) in ('moderator', 'developer', 'master')
);

create policy staff_ideas_select on public.staff_ideas
for select to authenticated
using (
  (select public.get_my_role()) in ('master', 'developer')
  or (
    (select public.get_my_role()) = 'moderator'
    and author_id = (select auth.uid())
  )
);

create policy staff_ideas_update on public.staff_ideas
for update to authenticated
using ((select public.get_my_role()) in ('master', 'developer'))
with check ((select public.get_my_role()) in ('master', 'developer'));

create policy staff_ideas_delete on public.staff_ideas
for delete to authenticated
using ((select public.get_my_role()) = 'master');

create function public.staff_ideas_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
declare
  my_role text := public.get_my_role();
begin
  if tg_op = 'INSERT' then
    if current_user in ('authenticated', 'anon') then
      if (select auth.uid()) is null or my_role is null or my_role not in ('moderator', 'developer', 'master') then
        raise exception 'Not allowed to submit staff ideas' using errcode = '42501';
      end if;
    end if;
    new.body := btrim(new.body);
    new.status := 'ny';
    new.created_at := now();
    new.updated_at := now();
    return new;
  end if;

  if current_user in ('authenticated', 'anon') then
    if (select auth.uid()) is null or my_role is null or my_role not in ('master', 'developer') then
      raise exception 'Not allowed to change staff ideas' using errcode = '42501';
    end if;
  end if;

  if new.id is distinct from old.id
     or new.author_id is distinct from old.author_id
     or new.body is distinct from old.body
     or new.created_at is distinct from old.created_at then
    raise exception 'Submitted staff ideas cannot be edited' using errcode = '42501';
  end if;

  new.updated_at := now();
  return new;
end;
$$;

revoke all on function public.staff_ideas_guard() from public, anon, authenticated;

create trigger staff_ideas_guard
before insert or update on public.staff_ideas
for each row execute function public.staff_ideas_guard();
