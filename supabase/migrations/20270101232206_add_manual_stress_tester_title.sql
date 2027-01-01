-- Hand-given rare member titles. Only Master can grant, change or remove them.
set local lock_timeout = '5s';

create table public.member_manual_titles (
  user_id uuid not null references public.profiles(id) on delete cascade,
  badge_key text not null check (badge_key = 'alagsprofari'),
  granted_at timestamptz not null default now(),
  primary key (user_id, badge_key)
);

alter table public.member_manual_titles enable row level security;
revoke all on table public.member_manual_titles from public, anon, authenticated, service_role;
grant select, insert, update, delete on table public.member_manual_titles to authenticated;

create policy member_manual_titles_read
on public.member_manual_titles
for select to authenticated
using ((select auth.uid()) is not null);

create policy member_manual_titles_master_insert
on public.member_manual_titles
for insert to authenticated
with check ((select public.get_my_role()) = 'master');

create policy member_manual_titles_master_update
on public.member_manual_titles
for update to authenticated
using ((select public.get_my_role()) = 'master')
with check ((select public.get_my_role()) = 'master');

create policy member_manual_titles_master_delete
on public.member_manual_titles
for delete to authenticated
using ((select public.get_my_role()) = 'master');

insert into public.member_manual_titles (user_id, badge_key)
select p.id, 'alagsprofari'
from public.profiles p
where p.id in (
  '6ea604b5-52ad-442d-aa28-cdd72ba41f71'::uuid,
  '0b4e7684-f22c-48a1-b054-6acb9d9c5861'::uuid
);

do $$
begin
  if (select count(*) from public.member_manual_titles) <> 2 then
    raise exception 'Expected exactly two title recipients';
  end if;
end;
$$;

create or replace function public.get_member_badges(p_user_ids uuid[])
returns table (user_id uuid, badge_key text)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
begin
  if uid is null or not exists (select 1 from public.profiles p where p.id = uid) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_user_ids is null then
    return;
  end if;
  if coalesce(cardinality(p_user_ids), 0) > 100 then
    raise exception 'too many members' using errcode = '22023';
  end if;

  return query
  select c.user_id, d.badge_key
  from public.member_cards c
  join (values
    ('flutningakassi'::text, 'throw'::text, 'snyrtipinni'::text, 1),
    ('flutningakassi'::text, 'keep'::text, 'safnari'::text, 2)
  ) as d(card_key, choice, badge_key, sort_order)
    on d.card_key = c.card_key and d.choice = c.choice
  where c.user_id = any (p_user_ids)
  order by d.sort_order, c.user_id;

  return query
  select t.user_id, t.badge_key
  from public.member_manual_titles t
  where t.user_id = any (p_user_ids)
  order by t.user_id;
end;
$$;

comment on table public.member_manual_titles is 'Rare member titles granted by hand by Master only.';
comment on function public.get_member_badges(uuid[]) is 'Returns only member IDs and title badge keys for the listed members. Logged-in members only.';
revoke all on function public.get_member_badges(uuid[]) from public, anon, authenticated, service_role;
grant execute on function public.get_member_badges(uuid[]) to authenticated;
notify pgrst, 'reload schema';
