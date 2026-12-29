-- ⭐ Meðmæli: members can recommend up to 3 streamers shown in Raunheimar's Í Beinni.
-- streamer_key is "platform:handle" of the streamer's primary channel in streamers.json
-- (Twitch first, then YouTube, then other), lowercased and without a leading "@",
-- e.g. "twitch:gametiviis". A Hólmar stream from an unlisted channel uses "twitch:<channel>".
-- Each meðmæli lasts 30 days. After that it no longer counts and its slot is free again.
set local lock_timeout = '5s';

create table public.streamer_promotes (
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  streamer_key text not null check (streamer_key ~ '^[a-z][a-z0-9_]{1,15}:[a-z0-9._-]{1,64}$'),
  created_at timestamptz not null default now(),
  primary key (user_id, streamer_key)
);
comment on table public.streamer_promotes is 'Member recommendations (Meðmæli) for Í Beinni streamers. Private per member; only 30-day totals are public.';
comment on column public.streamer_promotes.streamer_key is 'Lowercased platform:handle of the streamer''s primary channel in streamers.json (Twitch > YouTube > other).';

create index streamer_promotes_created_key_idx on public.streamer_promotes (created_at, streamer_key);

alter table public.streamer_promotes enable row level security;
revoke all on table public.streamer_promotes from public, anon, authenticated;
grant select (user_id, streamer_key, created_at) on table public.streamer_promotes to authenticated;
grant insert (user_id, streamer_key) on table public.streamer_promotes to authenticated;
grant delete on table public.streamer_promotes to authenticated;

create policy streamer_promotes_select_own on public.streamer_promotes
  for select to authenticated
  using ((select auth.uid()) = user_id);
create policy streamer_promotes_insert_own on public.streamer_promotes
  for insert to authenticated
  with check ((select auth.uid()) = user_id);
create policy streamer_promotes_delete_own on public.streamer_promotes
  for delete to authenticated
  using ((select auth.uid()) = user_id);

create function private.enforce_streamer_promote_limit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cutoff timestamptz := now() - interval '30 days';
begin
  -- Serialize inserts per member so two quick clicks cannot both pass the limit.
  perform pg_advisory_xact_lock(hashtextextended('streamer_promotes:' || new.user_id::text, 0));
  new.created_at := now();

  delete from public.streamer_promotes p
  where p.user_id = new.user_id and p.created_at <= v_cutoff;

  -- Tidy up other expired rows opportunistically without waiting on locked rows.
  delete from public.streamer_promotes p
  where (p.user_id, p.streamer_key) in (
    select o.user_id, o.streamer_key from public.streamer_promotes o
    where o.created_at <= v_cutoff
    limit 200
    for update skip locked
  );

  if (select count(*) from public.streamer_promotes p
      where p.user_id = new.user_id and p.created_at > v_cutoff) >= 3 then
    raise exception 'streamer_promotes_limit' using errcode = 'P0001',
      hint = 'Each member can have at most 3 active meðmæli.';
  end if;
  return new;
end;
$$;
revoke all on function private.enforce_streamer_promote_limit() from public, anon, authenticated;

create trigger streamer_promotes_limit
  before insert on public.streamer_promotes
  for each row execute function private.enforce_streamer_promote_limit();

-- Public 30-day totals only. Never exposes who recommended whom.
create function public.get_streamer_promote_counts()
returns table (streamer_key text, count integer)
language sql
stable
security definer
set search_path = ''
as $$
  select p.streamer_key, count(*)::integer
  from public.streamer_promotes p
  where p.created_at > now() - interval '30 days'
  group by p.streamer_key;
$$;
revoke all on function public.get_streamer_promote_counts() from public, anon, authenticated;
grant execute on function public.get_streamer_promote_counts() to anon, authenticated;

notify pgrst, 'reload schema';
