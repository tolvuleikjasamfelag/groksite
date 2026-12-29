-- 🏅 Opt-in streamer achievements.
-- Only members who opt in and prove they own a Twitch channel are tracked.
-- The curated streamers.json list is never tracked for achievements.
set local lock_timeout = '5s';

-- Pending claims: one per member, short-lived, private.
create table private.streamer_claims (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  channel text not null check (channel ~ '^[a-z0-9_]{1,25}$'),
  code text not null check (code ~ '^GLHF-[A-Z2-9]{8}$'),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '1 hour',
  last_checked_at timestamptz,
  checks integer not null default 0
);
alter table private.streamer_claims enable row level security;
revoke all on table private.streamer_claims from public, anon, authenticated;

-- Verified, opted-in streamers. Deleting this row deletes all history and badges.
create table public.declared_streamers (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  platform text not null default 'twitch' check (platform = 'twitch'),
  platform_user_id text not null check (platform_user_id ~ '^[0-9]{1,20}$'),
  handle text not null check (handle ~ '^[a-z0-9_]{1,25}$'),
  verified_at timestamptz not null default now(),
  last_stream_at timestamptz,
  blocked boolean not null default false,
  unique (platform, platform_user_id)
);
comment on table public.declared_streamers is 'Members who opted in to streamer achievements and proved ownership of a Twitch channel.';
alter table public.declared_streamers enable row level security;
revoke all on table public.declared_streamers from public, anon, authenticated;
grant select (user_id, platform, handle, verified_at, last_stream_at, blocked) on table public.declared_streamers to authenticated;
create policy declared_streamers_select_own on public.declared_streamers
  for select to authenticated using ((select auth.uid()) = user_id);

-- Staff hide list. Survives opt-out and re-linking so it cannot be dodged.
create table private.streamer_blocks (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles(id) on delete cascade,
  platform_user_id text not null unique check (platform_user_id ~ '^[0-9]{1,20}$'),
  handle text not null check (handle ~ '^[a-z0-9_]{1,25}$'),
  blocked_at timestamptz not null default now()
);
create index streamer_blocks_user_idx on private.streamer_blocks (user_id);
alter table private.streamer_blocks enable row level security;
revoke all on table private.streamer_blocks from public, anon, authenticated;

create table public.stream_sessions (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.declared_streamers(user_id) on delete cascade,
  platform text not null default 'twitch' check (platform = 'twitch'),
  handle text not null check (handle ~ '^[a-z0-9_]{1,25}$'),
  stream_id text not null check (char_length(stream_id) between 1 and 40),
  started_at timestamptz not null,
  last_seen_at timestamptz not null,
  ended_at timestamptz,
  end_approx boolean not null default false,
  games text[] not null default '{}' check (cardinality(games) <= 8),
  game_ids text[] not null default '{}' check (cardinality(game_ids) <= 8),
  unique (user_id, stream_id),
  check (last_seen_at >= started_at),
  check (ended_at is null or ended_at >= started_at)
);
create index stream_sessions_user_start_idx on public.stream_sessions (user_id, started_at desc);
create unique index stream_sessions_one_open_idx on public.stream_sessions (user_id) where ended_at is null;
alter table public.stream_sessions enable row level security;
revoke all on table public.stream_sessions from public, anon, authenticated;
revoke all on sequence public.stream_sessions_id_seq from public, anon, authenticated;
grant select on table public.stream_sessions to authenticated;
create policy stream_sessions_select_own on public.stream_sessions
  for select to authenticated using ((select auth.uid()) = user_id);

-- Earned badges persist while the member stays opted in. tier: 1 brons, 2 silfur, 3 gull.
create table public.streamer_badges (
  user_id uuid not null references public.declared_streamers(user_id) on delete cascade,
  badge text not null check (badge ~ '^[a-z_]{2,32}$'),
  tier smallint not null check (tier between 1 and 3),
  earned_at timestamptz not null default now(),
  primary key (user_id, badge)
);
alter table public.streamer_badges enable row level security;
revoke all on table public.streamer_badges from public, anon, authenticated;
grant select on table public.streamer_badges to authenticated;
create policy streamer_badges_select_own on public.streamer_badges
  for select to authenticated using ((select auth.uid()) = user_id);

-- Icelandic games for the Landinn badge, keyed by Twitch category id.
create table private.icelandic_games (
  game_id text primary key check (game_id ~ '^[0-9]{1,20}$'),
  name text not null check (char_length(name) between 1 and 120),
  created_at timestamptz not null default now()
);
alter table private.icelandic_games enable row level security;
revoke all on table private.icelandic_games from public, anon, authenticated;
insert into private.icelandic_games (game_id, name) values
  ('13263', 'EVE Online'),
  ('325234148', 'EVE Frontier'),
  ('398492262', 'EVE Vanguard'),
  ('1646364456', 'Starborne: Frontiers'),
  ('499725', 'Starborne: Sovereign Space'),
  ('1966489811', 'Echoes of the End'),
  ('2121585330', 'Island of Winds');

create table private.stream_tracker_state (
  id boolean primary key default true check (id),
  last_run_at timestamptz,
  last_count integer
);
insert into private.stream_tracker_state default values;
alter table private.stream_tracker_state enable row level security;
revoke all on table private.stream_tracker_state from public, anon, authenticated;

create function private.require_streamer_staff()
returns void language plpgsql stable security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null or coalesce(public.get_my_role(), '') not in ('master','moderator','developer') then
    raise exception 'Ekki heimilt' using errcode = '42501';
  end if;
end $$;

-- ===== Member actions =====
create function public.start_streamer_claim(p_url text)
returns table (channel text, code text, expires_at timestamptz)
language plpgsql volatile security definer set search_path = '' as $$
declare
  uid uuid := (select auth.uid());
  ch text := private.duel_broadcast_channel(trim(p_url));
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  bytes bytea;
  c text := 'GLHF-';
begin
  if uid is null or not exists (select 1 from public.profiles where id = uid) then
    raise exception 'not_signed_in' using errcode = '42501';
  end if;
  if ch is null then raise exception 'invalid_twitch_url'; end if;
  perform pg_advisory_xact_lock(hashtextextended('declared_streamer:' || uid::text, 0));
  if exists (select 1 from public.declared_streamers d where d.user_id = uid) then
    raise exception 'already_declared';
  end if;
  if exists (select 1 from private.streamer_claims s where s.user_id = uid and s.created_at > now() - interval '30 seconds') then
    raise exception 'too_soon';
  end if;
  bytes := extensions.gen_random_bytes(8);
  for i in 0..7 loop c := c || substr(alphabet, (get_byte(bytes, i) % 32) + 1, 1); end loop;
  delete from private.streamer_claims s where s.user_id = uid or s.expires_at < now() - interval '1 day';
  insert into private.streamer_claims (user_id, channel, code) values (uid, ch, c);
  return query select s.channel, s.code, s.expires_at from private.streamer_claims s where s.user_id = uid;
end $$;

create function public.get_my_streamer_status()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'streamer', (select jsonb_build_object('handle', d.handle, 'verified_at', d.verified_at,
        'last_stream_at', d.last_stream_at, 'blocked', d.blocked,
        'active', coalesce(d.last_stream_at > now() - interval '30 days', false))
      from public.declared_streamers d where d.user_id = (select auth.uid())),
    'claim', (select jsonb_build_object('channel', s.channel, 'code', s.code, 'expires_at', s.expires_at)
      from private.streamer_claims s where s.user_id = (select auth.uid()) and s.expires_at > now()),
    'badges', coalesce((select jsonb_agg(jsonb_build_object('b', b.badge, 't', b.tier) order by b.tier desc, b.earned_at desc)
      from public.streamer_badges b where b.user_id = (select auth.uid())), '[]'::jsonb));
$$;

-- Turning the toggle off: stop tracking and erase everything.
create function public.stop_streamer_tracking()
returns void language plpgsql volatile security definer set search_path = '' as $$
declare uid uuid := (select auth.uid());
begin
  if uid is null then raise exception 'not_signed_in' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('declared_streamer:' || uid::text, 0));
  delete from private.streamer_claims where user_id = uid;
  delete from public.declared_streamers where user_id = uid;
end $$;

-- ===== Service-only: verify-streamer Edge Function =====
create function public.claim_streamer_check(p_user_id uuid)
returns table (channel text, code text)
language sql volatile security definer set search_path = '' as $$
  update private.streamer_claims s
     set last_checked_at = now(), checks = s.checks + 1
   where s.user_id = p_user_id and s.expires_at > now() and s.checks < 30
     and (s.last_checked_at is null or s.last_checked_at < now() - interval '10 seconds')
  returning s.channel, s.code;
$$;

create function public.finish_streamer_claim(p_user_id uuid, p_channel text, p_code text, p_platform_user_id text)
returns text language plpgsql volatile security definer set search_path = '' as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('declared_streamer:' || p_user_id::text, 0));
  perform pg_advisory_xact_lock(hashtextextended('streamer_channel:' || p_platform_user_id, 0));
  delete from private.streamer_claims s
   where s.user_id = p_user_id and s.channel = p_channel and s.code = p_code and s.expires_at > now();
  if not found then return 'expired'; end if;
  if exists (select 1 from public.declared_streamers d where d.platform = 'twitch' and d.platform_user_id = p_platform_user_id) then
    return 'taken';
  end if;
  insert into public.declared_streamers (user_id, platform_user_id, handle, blocked)
  values (p_user_id, p_platform_user_id, p_channel,
    exists (select 1 from private.streamer_blocks k where k.platform_user_id = p_platform_user_id or k.user_id = p_user_id));
  return 'verified';
end $$;

-- Qualifying sessions: at least 30 minutes, observed server-side.
create view private.qualifying_sessions with (security_invoker = true) as
  select x.user_id, x.started_at, coalesce(x.ended_at, x.last_seen_at) as ended,
         (x.started_at at time zone 'UTC')::date as day,
         extract(epoch from coalesce(x.ended_at, x.last_seen_at) - x.started_at) / 60 as minutes,
         x.game_ids
    from public.stream_sessions x
   where coalesce(x.ended_at, x.last_seen_at) - x.started_at >= interval '30 minutes';
revoke all on table private.qualifying_sessions from public, anon, authenticated;

-- Monthly totals. Each day contributes at most 10 hours.
create function private.streamer_month(p_month date, p_user uuid default null)
returns table (user_id uuid, days integer, minutes integer, best_streak integer)
language sql stable set search_path = '' as $$
  with per_day as (
    select q.user_id as uid, q.day, least(sum(q.minutes), 600) as m
      from private.qualifying_sessions q
     where q.started_at >= (p_month::timestamp at time zone 'UTC')
       and q.started_at < ((p_month + interval '1 month')::timestamp at time zone 'UTC')
       and (p_user is null or q.user_id = p_user)
     group by 1, 2),
  runs as (
    select r.uid, max(r.n) as n from (
      select z.uid, count(*) as n from (
        select per_day.uid, per_day.day - (row_number() over (partition by per_day.uid order by per_day.day))::integer as g
          from per_day) z
       group by z.uid, z.g) r
     group by r.uid)
  select p.uid, count(*)::integer, sum(p.m)::integer, max(runs.n)::integer
    from per_day p join runs on runs.uid = p.uid
   group by p.uid;
$$;

create function private.award_streamer_badges(p_uid uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare
  d public.declared_streamers;
  vals jsonb;
begin
  select * into d from public.declared_streamers x where x.user_id = p_uid;
  if not found then return; end if;

  with q as (select * from private.qualifying_sessions s where s.user_id = p_uid),
  mo as (select * from private.streamer_month(date_trunc('month', now() at time zone 'UTC')::date, p_uid)),
  wk as (select distinct (date_trunc('week', q.day::timestamp))::date as w from q),
  wkr as (select count(*) as n from (select wk.w - (row_number() over (order by wk.w))::integer * 7 as g from wk) z group by z.g)
  select jsonb_build_object(
    'first', (select count(*) from q),
    'streak', coalesce((select mo.best_streak from mo), 0),
    'hours', coalesce((select mo.minutes from mo), 0) / 60,
    'days', coalesce((select mo.days from mo), 0),
    'weeks', coalesce((select max(wkr.n) from wkr), 0),
    'marathon', (select count(*) from q where q.minutes >= 360),
    'night', (select count(*) from q where (
        select coalesce(max(extract(epoch from
            least(q.ended, (g + interval '5 hours') at time zone 'UTC')
          - greatest(q.started_at, g at time zone 'UTC'))), 0)
          from generate_series(date_trunc('day', q.started_at at time zone 'UTC'), q.ended at time zone 'UTC', interval '1 day') g) >= 1800),
    'morning', (select count(*) from q where extract(hour from q.started_at at time zone 'UTC') between 5 and 8),
    'favourite', case when coalesce((select mo.days from mo), 0) >= 3 then (select count(*) from public.streamer_promotes p
        where p.streamer_key = 'twitch:' || d.handle and p.user_id <> p_uid and p.created_at > now() - interval '30 days') else 0 end,
    'duel', (select count(distinct (case when du.challenger_id = p_uid then du.opponent_id else du.challenger_id end, date_trunc('month', du.completed_at)))
               from public.duels du
              where du.status = 'completed' and du.winner_id = p_uid and du.will_stream
                and du.completed_at >= d.verified_at
                and exists (select 1 from q
                             where q.started_at < du.completed_at and q.ended > greatest(du.created_at, du.completed_at - interval '4 hours'))),
    'icelandic', (select count(*) from q where q.game_ids && array(select i.game_id from private.icelandic_games i)),
    'anniversary', case when d.verified_at <= now() - interval '1 year'
         and (select count(distinct q.day) from q where q.started_at >= now() - interval '1 year') >= 20
         then 1 else 0 end
  ) into vals;

  insert into public.streamer_badges as b (user_id, badge, tier)
  select p_uid, r.badge, r.tier from (
    select t.badge,
           case when (vals->>t.badge)::integer >= t.gold then 3
                when (vals->>t.badge)::integer >= t.silver then 2
                when (vals->>t.badge)::integer >= t.bronze then 1 end as tier
      from (values
        ('first'::text, 1, null::integer, null::integer), ('streak', 3, 5, 7), ('hours', 10, 25, 50),
        ('days', 5, 10, 15), ('marathon', 1, null, null), ('night', 3, 10, null),
        ('morning', 3, 10, null), ('weeks', 4, 8, 12), ('favourite', 3, 5, 10),
        ('duel', 1, 3, 5), ('icelandic', 1, 3, 5), ('anniversary', 1, null, null)
      ) as t(badge, bronze, silver, gold)) r
   where r.tier is not null
  on conflict (user_id, badge) do update set tier = excluded.tier, earned_at = now()
   where excluded.tier > b.tier;
end $$;

-- ===== Service-only: stream-tracker Edge Function =====
-- The GitHub Action only triggers a run. At most one run every 10 minutes.
create function public.begin_stream_tracking_run()
returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
begin
  update private.stream_tracker_state t set last_run_at = now()
   where t.id and (t.last_run_at is null or t.last_run_at <= now() - interval '10 minutes');
  if not found then return jsonb_build_object('run', false); end if;
  return jsonb_build_object('run', true, 'streamers', coalesce((
    select jsonb_agg(jsonb_build_object('user_id', d.user_id, 'platform_user_id', d.platform_user_id, 'handle', d.handle))
      from (select * from public.declared_streamers x where not x.blocked order by x.verified_at limit 300) d), '[]'::jsonb));
end $$;

-- Observations built by the Edge Function from Twitch GQL:
-- [{user_id, handle, live:{id,start,game,game_id}|null, last_broadcast, vods:[{id,start,end,game,game_id}]}]
create function private.observe_stream(o jsonb)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare
  uid uuid := (o->>'user_id')::uuid;
  d public.declared_streamers;
  cur public.stream_sessions;
  lv jsonb := o->'live';
  v jsonb;
  s_start timestamptz; s_end timestamptz; lb timestamptz;
  is_live boolean := coalesce(jsonb_typeof(o->'live') = 'object', false);
  gid text; gname text;
begin
  perform pg_advisory_xact_lock(hashtextextended('declared_streamer:' || uid::text, 0));
  select * into d from public.declared_streamers x where x.user_id = uid and not x.blocked;
  if not found then return; end if;
  if (o->>'handle') ~ '^[a-z0-9_]{1,25}$' and o->>'handle' <> d.handle then
    update public.declared_streamers x set handle = o->>'handle' where x.user_id = uid;
    d.handle := o->>'handle';
  end if;
  select * into cur from public.stream_sessions x where x.user_id = uid and x.ended_at is null for update;

  if is_live then
    s_start := least(coalesce((lv->>'start')::timestamptz, now()), now());
    if s_start < now() - interval '48 hours' and cur.id is null then
      s_start := now() - interval '48 hours';
    end if;
  end if;

  -- Close an open session that is no longer the current stream.
  if cur.id is not null and (not is_live or cur.stream_id <> lv->>'id') then
    if is_live and s_start <= cur.last_seen_at + interval '20 minutes'
       and not exists (select 1 from public.stream_sessions x where x.user_id = uid and x.stream_id = lv->>'id') then
      update public.stream_sessions x set stream_id = lv->>'id' where x.id = cur.id;
      cur.stream_id := lv->>'id';
    else
      s_end := null;
      if not is_live then
        lb := (o->>'last_broadcast')::timestamptz;
        if lb > cur.started_at and lb >= cur.last_seen_at - interval '2 minutes' and lb <= now()
           and lb <= cur.started_at + interval '48 hours' then
          s_end := greatest(lb, cur.last_seen_at);
        end if;
      end if;
      update public.stream_sessions x set
        ended_at = least(coalesce(s_end, cur.last_seen_at), case when is_live then greatest(s_start, cur.started_at) else now() end),
        end_approx = s_end is null
       where x.id = cur.id;
      cur := null;
    end if;
  end if;

  if is_live then
    s_start := greatest(s_start, d.verified_at);
    if cur.id is null then
      insert into public.stream_sessions as x (user_id, handle, stream_id, started_at, last_seen_at)
      values (uid, d.handle, lv->>'id', s_start, greatest(now(), s_start))
      on conflict (user_id, stream_id) do update set ended_at = null, end_approx = false, last_seen_at = now()
      returning x.* into cur;
    end if;
    gid := nullif(lv->>'game_id', '');
    gname := left(nullif(lv->>'game', ''), 80);
    update public.stream_sessions x set
      last_seen_at = greatest(now(), x.started_at),
      games = case when gname is not null and not (gname = any(x.games)) and cardinality(x.games) < 8 then array_append(x.games, gname) else x.games end,
      game_ids = case when gid is not null and not (gid = any(x.game_ids)) and cardinality(x.game_ids) < 8 then array_append(x.game_ids, gid) else x.game_ids end
    where x.id = cur.id;
  end if;

  -- Saved broadcasts refine end times and recover streams missed between runs.
  for v in select e from jsonb_array_elements(coalesce(o->'vods', '[]'::jsonb)) e loop
    s_start := (v->>'start')::timestamptz;
    s_end := (v->>'end')::timestamptz;
    continue when s_start is null or s_end is null or s_end <= s_start or s_start < d.verified_at or s_end > now();
    update public.stream_sessions x set ended_at = s_end, end_approx = false
     where x.user_id = uid and x.ended_at is not null and x.end_approx
       and abs(extract(epoch from x.started_at - s_start)) <= 300 and s_end >= x.last_seen_at;
    continue when found or s_end - s_start < interval '30 minutes';
    continue when exists (
      select 1 from public.stream_sessions x where x.user_id = uid
         and x.started_at - interval '5 minutes' <= s_end
         and coalesce(x.ended_at, now()) + interval '5 minutes' >= s_start);
    insert into public.stream_sessions (user_id, handle, stream_id, started_at, last_seen_at, ended_at, games, game_ids)
    values (uid, d.handle, 'v' || left(v->>'id', 38), s_start, s_end, s_end,
            case when coalesce(v->>'game', '') = '' then '{}'::text[] else array[left(v->>'game', 80)] end,
            case when coalesce(v->>'game_id', '') = '' then '{}'::text[] else array[v->>'game_id'] end)
    on conflict (user_id, stream_id) do nothing;
  end loop;

  -- Sessions under 30 minutes are dropped once no archive can still refine them.
  delete from public.stream_sessions x
   where x.user_id = uid and x.ended_at is not null
     and x.ended_at - x.started_at < interval '30 minutes'
     and (not x.end_approx or x.ended_at < now() - interval '3 hours');

  update public.declared_streamers y set last_stream_at = greatest(y.last_stream_at, (
      select max(q.ended) from private.qualifying_sessions q where q.user_id = uid))
   where y.user_id = uid;

  perform private.award_streamer_badges(uid);
end $$;

create function public.record_stream_observations(p_observations jsonb)
returns integer language plpgsql volatile security definer set search_path = '' as $$
declare o jsonb; n integer := 0;
begin
  for o in select e from jsonb_array_elements(coalesce(p_observations, '[]'::jsonb)) e limit 300 loop
    perform private.observe_stream(o);
    n := n + 1;
  end loop;
  update private.stream_tracker_state set last_count = n where id;
  return n;
end $$;

-- ===== Staff =====
create function public.get_staff_streamers()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.require_streamer_staff();
  return jsonb_build_object(
    'streamers', coalesce((select jsonb_agg(jsonb_build_object('handle', d.handle,
        'display_name', coalesce(nullif(p.display_name, ''), d.handle), 'blocked', d.blocked) order by d.blocked desc, d.handle)
      from public.declared_streamers d join public.profiles p on p.id = d.user_id), '[]'::jsonb),
    'blocks', coalesce((select jsonb_agg(jsonb_build_object('id', k.id, 'handle', k.handle) order by k.blocked_at desc)
      from private.streamer_blocks k
     where not exists (select 1 from public.declared_streamers d where d.blocked and (d.platform_user_id = k.platform_user_id or d.user_id = k.user_id))), '[]'::jsonb),
    'games', coalesce((select jsonb_agg(jsonb_build_object('id', g.game_id, 'name', g.name) order by g.name)
      from private.icelandic_games g), '[]'::jsonb));
end $$;

create function public.set_streamer_blocked(p_handle text, p_blocked boolean)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare d public.declared_streamers;
begin
  perform private.require_streamer_staff();
  select * into d from public.declared_streamers x where x.handle = lower(p_handle) limit 1;
  if not found then raise exception 'Streymari fannst ekki'; end if;
  perform pg_advisory_xact_lock(hashtextextended('declared_streamer:' || d.user_id::text, 0));
  if p_blocked then
    insert into private.streamer_blocks (user_id, platform_user_id, handle) values (d.user_id, d.platform_user_id, d.handle)
    on conflict (platform_user_id) do update set user_id = excluded.user_id, handle = excluded.handle;
    update public.stream_sessions x set ended_at = x.last_seen_at, end_approx = true where x.user_id = d.user_id and x.ended_at is null;
  else
    delete from private.streamer_blocks k where k.platform_user_id = d.platform_user_id or k.user_id = d.user_id;
  end if;
  update public.declared_streamers x set blocked = coalesce(p_blocked, false) where x.user_id = d.user_id;
end $$;

create function public.remove_streamer_block(p_id bigint)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform private.require_streamer_staff();
  delete from private.streamer_blocks k where k.id = p_id;
end $$;

create function public.remove_icelandic_game(p_game_id text)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  perform private.require_streamer_staff();
  delete from private.icelandic_games g where g.game_id = p_game_id;
end $$;

-- Service-only: the Edge Function resolves the exact Twitch category first.
create function public.add_icelandic_game(p_staff_id uuid, p_game_id text, p_name text)
returns void language plpgsql volatile security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.profiles p where p.id = p_staff_id and p.is_admin is true)
     and not exists (select 1 from public.admin_roles r where r.user_id = p_staff_id and r.role in ('moderator','developer')) then
    raise exception 'Ekki heimilt' using errcode = '42501';
  end if;
  if (select count(*) from private.icelandic_games) >= 200 then raise exception 'too_many_games'; end if;
  insert into private.icelandic_games (game_id, name) values (p_game_id, left(trim(p_name), 120))
  on conflict (game_id) do update set name = excluded.name;
end $$;

-- ===== Public reads =====
-- Dormant streamers stay in this list so they appear the moment they go live again.
create function public.get_declared_streamers()
returns table (handle text, display_name text, active boolean, badges jsonb)
language sql stable security definer set search_path = '' as $$
  select d.handle, coalesce(nullif(p.display_name, ''), d.handle),
         coalesce(d.last_stream_at > now() - interval '30 days', false),
         case when d.last_stream_at > now() - interval '30 days' then coalesce((
           select jsonb_agg(jsonb_build_object('b', b.badge, 't', b.tier) order by b.tier desc, b.earned_at desc)
             from public.streamer_badges b where b.user_id = d.user_id), '[]'::jsonb) else '[]'::jsonb end
    from public.declared_streamers d join public.profiles p on p.id = d.user_id
   where not d.blocked
   order by d.verified_at
   limit 300;
$$;

-- 🏅 Afrek mánaðarins: at least 3 qualifying days this month and not dormant.
create function public.get_streamer_leaderboard()
returns table (category text, handle text, display_name text, value integer, place integer)
language sql stable security definer set search_path = '' as $$
  with m as (
    select s.days, s.minutes, s.best_streak, d.handle as h, coalesce(nullif(p.display_name, ''), d.handle) as nm
      from private.streamer_month(date_trunc('month', now() at time zone 'UTC')::date) s
      join public.declared_streamers d on d.user_id = s.user_id
      join public.profiles p on p.id = d.user_id
     where not d.blocked and d.last_stream_at > now() - interval '30 days' and s.days >= 3),
  c as (
    select 'days'::text as cat, m.h, m.nm, m.days as v from m
    union all select 'hours', m.h, m.nm, m.minutes / 60 from m
    union all select 'streak', m.h, m.nm, m.best_streak from m),
  r as (select c.*, rank() over (partition by c.cat order by c.v desc)::integer as pl,
               row_number() over (partition by c.cat order by c.v desc, c.nm)::integer as rn from c)
  select r.cat, r.h, r.nm, r.v, r.pl from r where r.rn <= 3 order by r.cat, r.pl, r.nm;
$$;

-- Privileges
revoke all on function private.require_streamer_staff(), private.streamer_month(date, uuid),
  private.award_streamer_badges(uuid), private.observe_stream(jsonb) from public, anon, authenticated;
revoke all on function public.start_streamer_claim(text), public.get_my_streamer_status(), public.stop_streamer_tracking(),
  public.claim_streamer_check(uuid), public.finish_streamer_claim(uuid, text, text, text),
  public.begin_stream_tracking_run(), public.record_stream_observations(jsonb),
  public.get_staff_streamers(), public.set_streamer_blocked(text, boolean), public.remove_streamer_block(bigint),
  public.remove_icelandic_game(text), public.add_icelandic_game(uuid, text, text),
  public.get_declared_streamers(), public.get_streamer_leaderboard() from public, anon, authenticated;
grant execute on function public.start_streamer_claim(text), public.get_my_streamer_status(), public.stop_streamer_tracking(),
  public.get_staff_streamers(), public.set_streamer_blocked(text, boolean), public.remove_streamer_block(bigint),
  public.remove_icelandic_game(text) to authenticated;
grant execute on function public.claim_streamer_check(uuid), public.finish_streamer_claim(uuid, text, text, text),
  public.begin_stream_tracking_run(), public.record_stream_observations(jsonb), public.add_icelandic_game(uuid, text, text) to service_role;
grant execute on function public.get_declared_streamers(), public.get_streamer_leaderboard() to anon, authenticated;

notify pgrst, 'reload schema';
