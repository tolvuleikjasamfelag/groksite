-- Activity-based theme unlocks (TH-173).
-- 1) Þvottadagur card qualifies on the 2nd distinct active day (was 3rd).
-- 2) 2 · Bliss 2001: old man's PC box appears once a member has >= 3 comments, >= 6 comment likes given
--    and >= 2 Þræðir. Opening the box unlocks bliss-xp. Admin / Spil dagsins gate removed.
-- 3) Noble-3310: >= 2 streamer stars (meðmæli) given, >= 2 comments, >= 3 comment likes given.
-- 4) First-theme congratulations tip, tracked once per member; existing members who already have a theme are skipped.
set local lock_timeout = '5s';

-- ---------- 1. Þvottadagur on day 2 ----------
create or replace function private.member_card_eligible(p_user uuid, p_card text)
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
    return days >= 2;
  end if;
  return false;
end;
$$;

-- ---------- unlock state ----------
create table public.member_unlock_state (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  bliss_opened_at timestamptz,
  noble_unlocked_at timestamptz,
  first_theme_tip text not null default 'none',
  updated_at timestamptz not null default now(),
  constraint member_unlock_state_tip_check check (first_theme_tip in ('none', 'pending', 'done', 'skip'))
);
comment on table public.member_unlock_state is 'Theme unlocks earned by a member (2 · Bliss 2001 PC box opened, Noble-3310 unlocked) and whether the first-theme tip was shown. Written only by the server.';

alter table public.member_unlock_state enable row level security;
revoke all on table public.member_unlock_state from public, anon, authenticated;
grant select (user_id, bliss_opened_at, noble_unlocked_at, first_theme_tip) on table public.member_unlock_state to authenticated;
create policy member_unlock_state_select_own on public.member_unlock_state
  for select to authenticated
  using ((select auth.uid()) = user_id);

-- Existing members who already have an unlockable theme never get the first-theme tip retroactively.
insert into public.member_unlock_state (user_id, first_theme_tip)
select p.id,
  case when p.is_admin
    or 'retro-32bit' = any (coalesce(c.unlocked_themes, '{}'))
    or c.active_console = 'retro-32bit'
    or c.placed_items->>'box_stage' in ('unpacked', 'plugged')
  then 'skip' else 'none' end
from public.profiles p
left join public.crib_state c on c.user_id = p.id
on conflict (user_id) do nothing;

-- ---------- goal checks (real rows only) ----------
create function private.member_activity_counts(p_user uuid)
returns table(comments integer, comment_likes integer, threads integer, stars integer)
language sql
stable
security definer
set search_path = ''
as $$
  select
    (select count(*)::integer from public.forum_replies r where r.author_id = p_user),
    (select count(*)::integer from public.forum_reply_votes v where v.user_id = p_user),
    (select count(*)::integer from public.forum_threads t where t.author_id = p_user and t.category is distinct from 'Í Beinni'),
    (select count(*)::integer from public.streamer_promotes s where s.user_id = p_user);
$$;

create function private.bliss_goals_met(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select a.comments >= 3 and a.comment_likes >= 6 and a.threads >= 2
                   from private.member_activity_counts(p_user) a), false);
$$;

create function private.noble_goals_met(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select a.stars >= 2 and a.comments >= 2 and a.comment_likes >= 3
                   from private.member_activity_counts(p_user) a), false);
$$;

-- ---------- first theme tip ----------
alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind = any (array[
    'thread_reply'::text, 'live_request_reply'::text, 'duel_challenge'::text, 'duel_accepted'::text,
    'duel_declined'::text, 'duel_result_reported'::text, 'duel_result_confirmed'::text,
    'duel_cancel_requested'::text, 'secret_admirer'::text, 'spil_dagsins'::text, 'theme_unlock'::text
  ]));

create function private.mark_first_theme(p_user uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  st text;
begin
  if p_user is null then return; end if;
  if exists (select 1 from public.profiles p where p.id = p_user and p.is_admin) then return; end if;
  insert into public.member_unlock_state (user_id) values (p_user) on conflict (user_id) do nothing;
  select first_theme_tip into st from public.member_unlock_state where user_id = p_user for update;
  if st is distinct from 'none' then return; end if;
  update public.member_unlock_state set first_theme_tip = 'pending', updated_at = now() where user_id = p_user;
  insert into public.notifications (user_id, kind, title)
  values (p_user, 'theme_unlock', '🎉 Til hamingju! Þú opnaðir þitt fyrsta þema');
end;
$$;

create function private.crib_state_first_theme()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if 'retro-32bit' = any (coalesce(new.unlocked_themes, '{}'))
     or new.active_console = 'retro-32bit'
     or new.placed_items->>'box_stage' in ('unpacked', 'plugged') then
    perform private.mark_first_theme(new.user_id);
  end if;
  return new;
end;
$$;

create trigger crib_state_first_theme
  after insert or update on public.crib_state
  for each row execute function private.crib_state_first_theme();

-- ---------- member RPCs ----------
create function public.get_my_unlocks()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  s public.member_unlock_state%rowtype;
  c public.crib_state%rowtype;
  bliss_box boolean;
  noble_story boolean;
begin
  if uid is null then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  insert into public.member_unlock_state (user_id) values (uid) on conflict (user_id) do nothing;
  select * into s from public.member_unlock_state where user_id = uid;
  select * into c from public.crib_state where user_id = uid;

  -- Catch a 32-Bit unlock saved before this feature's trigger existed but after the backfill.
  if s.first_theme_tip = 'none' and (
       'retro-32bit' = any (coalesce(c.unlocked_themes, '{}'))
       or c.active_console = 'retro-32bit'
       or c.placed_items->>'box_stage' in ('unpacked', 'plugged')) then
    perform private.mark_first_theme(uid);
    select * into s from public.member_unlock_state where user_id = uid;
  end if;

  bliss_box := s.bliss_opened_at is null and private.bliss_goals_met(uid);
  noble_story := s.noble_unlocked_at is null and private.noble_goals_met(uid);

  return jsonb_build_object(
    'bliss_box', bliss_box,
    'bliss_unlocked', s.bliss_opened_at is not null,
    'noble_story', noble_story,
    'noble_unlocked', s.noble_unlocked_at is not null,
    'first_theme_tip', s.first_theme_tip = 'pending'
  );
end;
$$;

create function public.open_bliss_box()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  opened timestamptz;
begin
  if uid is null then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  insert into public.member_unlock_state (user_id) values (uid) on conflict (user_id) do nothing;
  select bliss_opened_at into opened from public.member_unlock_state where user_id = uid for update;
  if opened is null then
    if not private.bliss_goals_met(uid) then
      raise exception 'not eligible' using errcode = '42501';
    end if;
    update public.member_unlock_state set bliss_opened_at = now(), updated_at = now() where user_id = uid;
    perform private.mark_first_theme(uid);
  end if;
  return jsonb_build_object('bliss_unlocked', true);
end;
$$;

create function public.claim_noble_unlock()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  got timestamptz;
begin
  if uid is null then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  insert into public.member_unlock_state (user_id) values (uid) on conflict (user_id) do nothing;
  select noble_unlocked_at into got from public.member_unlock_state where user_id = uid for update;
  if got is null then
    if not private.noble_goals_met(uid) then
      raise exception 'not eligible' using errcode = '42501';
    end if;
    update public.member_unlock_state set noble_unlocked_at = now(), updated_at = now() where user_id = uid;
    perform private.mark_first_theme(uid);
  end if;
  return jsonb_build_object('noble_unlocked', true);
end;
$$;

create function public.dismiss_first_theme_tip()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
begin
  if uid is null then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  update public.member_unlock_state
     set first_theme_tip = 'done', updated_at = now()
   where user_id = uid and first_theme_tip = 'pending';
end;
$$;

revoke all on function private.member_activity_counts(uuid) from public, anon, authenticated, service_role;
revoke all on function private.bliss_goals_met(uuid) from public, anon, authenticated, service_role;
revoke all on function private.noble_goals_met(uuid) from public, anon, authenticated, service_role;
revoke all on function private.mark_first_theme(uuid) from public, anon, authenticated, service_role;
revoke all on function private.crib_state_first_theme() from public, anon, authenticated, service_role;
revoke all on function public.get_my_unlocks() from public, anon, authenticated, service_role;
revoke all on function public.open_bliss_box() from public, anon, authenticated, service_role;
revoke all on function public.claim_noble_unlock() from public, anon, authenticated, service_role;
revoke all on function public.dismiss_first_theme_tip() from public, anon, authenticated, service_role;
grant execute on function public.get_my_unlocks() to authenticated;
grant execute on function public.open_bliss_box() to authenticated;
grant execute on function public.claim_noble_unlock() to authenticated;
grant execute on function public.dismiss_first_theme_tip() to authenticated;

-- ---------- Þvottadagur backfill for members who now qualify (2 days) ----------
with newly as (
  insert into public.member_card_notices (user_id, card_key)
  select d.user_id, 'thvottadagur'
  from public.member_active_days d
  group by d.user_id
  having count(*) >= 2
  on conflict do nothing
  returning user_id
)
insert into public.notifications (user_id, kind, title)
select n.user_id, 'spil_dagsins', '🎴 Þú fékkst Spil dagsins!'
from newly n;

notify pgrst, 'reload schema';
