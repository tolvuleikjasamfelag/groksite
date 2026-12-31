-- Umræðan -> HUB unlock: remember that a member has ever upvoted someone else's Þráður.
-- The row stays even if the like is later removed or the thread is deleted, so HUB stays unlocked.
set local lock_timeout = '5s';

create table public.hub_unlocks (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  unlocked_at timestamptz not null default now()
);
comment on table public.hub_unlocks is 'Members who have unlocked the HUB button by upvoting another member''s Þráður at least once. Private per member.';

alter table public.hub_unlocks enable row level security;
revoke all on table public.hub_unlocks from public, anon, authenticated;
grant select (user_id, unlocked_at) on table public.hub_unlocks to authenticated;

create policy hub_unlocks_select_own on public.hub_unlocks
  for select to authenticated
  using ((select auth.uid()) = user_id);

create function private.record_hub_unlock()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.value = 1 then
    insert into public.hub_unlocks (user_id)
    select new.user_id
    from public.forum_threads t
    where t.id = new.thread_id and t.author_id <> new.user_id
    on conflict (user_id) do nothing;
  end if;
  return null;
end;
$$;
revoke all on function private.record_hub_unlock() from public, anon, authenticated;

create trigger forum_votes_hub_unlock
  after insert or update of value on public.forum_votes
  for each row execute function private.record_hub_unlock();

-- Members who already upvoted someone else's Þráður are unlocked from the start.
insert into public.hub_unlocks (user_id, unlocked_at)
select v.user_id, min(v.created_at)
from public.forum_votes v
join public.forum_threads t on t.id = v.thread_id
where v.value = 1 and t.author_id <> v.user_id
group by v.user_id
on conflict (user_id) do nothing;
