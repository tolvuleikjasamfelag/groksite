-- My Crib collectible cards and rewards.
-- Card 'thvottadagur' grants item 'tv_geimstjorinn' after 3 distinct logged-in days.
set local lock_timeout = '5s';

create table public.member_active_days (
  user_id uuid not null references public.profiles(id) on delete cascade,
  day date not null,
  primary key (user_id, day)
);
comment on table public.member_active_days is 'Calendar days (UTC) on which a logged-in member used the site. Dates only, used for unlocks.';

create table public.member_items (
  user_id uuid not null references public.profiles(id) on delete cascade,
  item_key text not null,
  granted_at timestamptz not null default now(),
  primary key (user_id, item_key),
  constraint member_items_key_format check (item_key ~ '^[a-z0-9_]{1,40}$')
);
comment on table public.member_items is 'Collectible room items owned by a member, and when each was granted. Granted only by the server.';

create table public.member_cards (
  user_id uuid not null references public.profiles(id) on delete cascade,
  card_key text not null,
  claimed_at timestamptz not null default now(),
  primary key (user_id, card_key),
  constraint member_cards_key_format check (card_key ~ '^[a-z0-9_]{1,40}$')
);
comment on table public.member_cards is 'Cards a member has claimed, one row per card.';

create table public.member_card_notices (
  user_id uuid not null references public.profiles(id) on delete cascade,
  card_key text not null,
  notified_at timestamptz not null default now(),
  primary key (user_id, card_key)
);
comment on table public.member_card_notices is 'Records that a member was sent the bell notification for a card, so it is sent once.';

alter table public.member_active_days enable row level security;
alter table public.member_items enable row level security;
alter table public.member_cards enable row level security;
alter table public.member_card_notices enable row level security;

revoke all on table public.member_active_days from public, anon, authenticated;
revoke all on table public.member_items from public, anon, authenticated;
revoke all on table public.member_cards from public, anon, authenticated;
revoke all on table public.member_card_notices from public, anon, authenticated;

grant select (user_id, day) on table public.member_active_days to authenticated;
grant select (user_id, item_key, granted_at) on table public.member_items to authenticated;
grant select (user_id, card_key, claimed_at) on table public.member_cards to authenticated;

create policy member_active_days_select_own on public.member_active_days
  for select to authenticated
  using ((select auth.uid()) = user_id);

create policy member_items_select_own on public.member_items
  for select to authenticated
  using ((select auth.uid()) = user_id);

create policy member_cards_select_own on public.member_cards
  for select to authenticated
  using ((select auth.uid()) = user_id);

-- Backfill distinct days from existing timestamped activity. No invented days.
insert into public.member_active_days (user_id, day)
select distinct s.user_id, s.day
from (
  select id as user_id, (created_at at time zone 'UTC')::date as day from public.profiles
  union
  select author_id, (created_at at time zone 'UTC')::date from public.forum_threads
  union
  select author_id, (created_at at time zone 'UTC')::date from public.forum_replies
  union
  select user_id, (created_at at time zone 'UTC')::date from public.forum_votes
  union
  select user_id, (created_at at time zone 'UTC')::date from public.forum_reply_votes
  union
  select user_id, (updated_at at time zone 'UTC')::date from public.crib_state where updated_at is not null
  union
  select user_id, (created_at at time zone 'UTC')::date from auth.sessions where created_at is not null
  union
  select user_id, (updated_at at time zone 'UTC')::date from auth.sessions where updated_at is not null
  union
  select user_id, (refreshed_at at time zone 'UTC')::date from auth.sessions where refreshed_at is not null
  union
  select user_id::uuid, (created_at at time zone 'UTC')::date from auth.refresh_tokens where created_at is not null and user_id ~ '^[0-9a-f-]{36}$'
  union
  select user_id::uuid, (updated_at at time zone 'UTC')::date from auth.refresh_tokens where updated_at is not null and user_id ~ '^[0-9a-f-]{36}$'
) s
join public.profiles p on p.id = s.user_id
where s.day is not null
on conflict do nothing;

alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind = any (array[
    'thread_reply'::text, 'live_request_reply'::text, 'duel_challenge'::text, 'duel_accepted'::text,
    'duel_declined'::text, 'duel_result_reported'::text, 'duel_result_confirmed'::text,
    'duel_cancel_requested'::text, 'secret_admirer'::text, 'spil_dagsins'::text
  ]));

create function private.member_card_eligible(p_user uuid, p_card text)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  days integer;
begin
  if p_user is null or p_card is null then
    return false;
  end if;
  select count(*) into days from public.member_active_days d where d.user_id = p_user;
  if p_card = 'thvottadagur' then
    return days >= 3;
  end if;
  return false;
end;
$$;

create function private.notify_member_card(p_user uuid, p_card text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_user is null or not private.member_card_eligible(p_user, p_card) then
    return;
  end if;
  if exists (
    select 1 from public.member_cards c
    where c.user_id = p_user and c.card_key = p_card
  ) then
    return;
  end if;
  insert into public.member_card_notices (user_id, card_key)
  values (p_user, p_card)
  on conflict do nothing;
  if found then
    insert into public.notifications (user_id, kind, title)
    values (p_user, 'spil_dagsins', '🎴 Þú fékkst Spil dagsins!');
  end if;
end;
$$;

create function public.touch_active_day()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  today date := (now() at time zone 'UTC')::date;
  days integer;
  cards jsonb;
begin
  if uid is null then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if not exists (select 1 from public.profiles p where p.id = uid) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  insert into public.member_active_days (user_id, day)
  values (uid, today)
  on conflict do nothing;

  perform private.notify_member_card(uid, 'thvottadagur');

  select count(*) into days from public.member_active_days d where d.user_id = uid;
  select coalesce(jsonb_agg(jsonb_build_object(
    'card_key', k.card_key,
    'eligible', private.member_card_eligible(uid, k.card_key),
    'claimed', exists (
      select 1 from public.member_cards c
      where c.user_id = uid and c.card_key = k.card_key
    )
  )), '[]'::jsonb)
  into cards
  from (values ('thvottadagur')) as k(card_key);

  return jsonb_build_object('active_days', days, 'cards', cards);
end;
$$;

create function public.claim_member_card(p_card_key text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  reward text;
begin
  if uid is null then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_card_key is distinct from 'thvottadagur' then
    raise exception 'unknown card' using errcode = '22023';
  end if;
  if not private.member_card_eligible(uid, p_card_key) then
    raise exception 'not eligible' using errcode = '42501';
  end if;
  insert into public.member_cards (user_id, card_key)
  values (uid, p_card_key)
  on conflict do nothing;
  if not found then
    raise exception 'already claimed' using errcode = '23505';
  end if;
  reward := 'tv_geimstjorinn';
  insert into public.member_items (user_id, item_key)
  values (uid, reward)
  on conflict do nothing;
  return jsonb_build_object('card_key', p_card_key, 'item_key', reward);
end;
$$;

create function public.get_crib_collectibles(p_user_id uuid)
returns table(item_key text)
language sql
stable
security definer
set search_path = ''
as $$
  select i.item_key
  from public.member_items i
  where i.user_id = p_user_id
    and i.item_key = 'tv_geimstjorinn';
$$;

revoke all on function private.member_card_eligible(uuid, text) from public, anon, authenticated, service_role;
revoke all on function private.notify_member_card(uuid, text) from public, anon, authenticated, service_role;
revoke all on function public.touch_active_day() from public, anon, authenticated, service_role;
revoke all on function public.claim_member_card(text) from public, anon, authenticated, service_role;
revoke all on function public.get_crib_collectibles(uuid) from public, anon, authenticated, service_role;

grant execute on function public.touch_active_day() to authenticated;
grant execute on function public.claim_member_card(text) to authenticated;
grant execute on function public.get_crib_collectibles(uuid) to anon, authenticated;

-- Members who already qualify get the bell notification once.
insert into public.member_card_notices (user_id, card_key)
select d.user_id, 'thvottadagur'
from public.member_active_days d
group by d.user_id
having count(*) >= 3
on conflict do nothing;

insert into public.notifications (user_id, kind, title)
select n.user_id, 'spil_dagsins', '🎴 Þú fékkst Spil dagsins!'
from public.member_card_notices n
where n.card_key = 'thvottadagur'
  and not exists (
    select 1 from public.notifications x
    where x.user_id = n.user_id and x.kind = 'spil_dagsins'
  );

notify pgrst, 'reload schema';
