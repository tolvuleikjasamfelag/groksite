-- Pakó hint bubble: remember how many Pakó hints a member has used.
-- A hint is ready when (unlocks / 2) > hints_seen, where unlocks counts
-- 32-Bit, HUB, Geimstjórinn, Noble-3310, Bliss and the birthday poster.
set local lock_timeout = '5s';

alter table public.member_unlock_state
  add column if not exists hints_seen integer not null default 0;
alter table public.member_unlock_state
  drop constraint if exists member_unlock_state_hints_seen_check;
alter table public.member_unlock_state
  add constraint member_unlock_state_hints_seen_check check (hints_seen >= 0);
comment on column public.member_unlock_state.hints_seen is 'How many Pakó header hints this member has closed. Read and written only through get_my_pako_hint / mark_pako_hint_seen.';

create or replace function private.pako_hint_state(p_user uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  c public.crib_state%rowtype;
  seen integer := 0;
  u32 boolean;
  uhub boolean;
  ugeim boolean;
  unoble boolean;
  bliss boolean;
  ubday boolean;
  n integer;
  nxt text;
begin
  select * into c from public.crib_state where user_id = p_user;
  select coalesce(s.hints_seen, 0) into seen from public.member_unlock_state s where s.user_id = p_user;
  seen := coalesce(seen, 0);

  u32 := 'retro-32bit' = any (coalesce(c.unlocked_themes, '{}'))
      or c.active_console = 'retro-32bit'
      or c.placed_items->>'box_stage' in ('unpacked', 'plugged');
  u32 := coalesce(u32, false);
  uhub := exists (select 1 from public.hub_unlocks h where h.user_id = p_user);
  ugeim := exists (select 1 from public.member_items i where i.user_id = p_user and i.item_key = 'tv_geimstjorinn')
        or exists (select 1 from public.member_cards m where m.user_id = p_user and m.card_key = 'thvottadagur')
        or exists (select 1 from public.member_card_notices k where k.user_id = p_user and k.card_key = 'thvottadagur');
  unoble := exists (select 1 from public.member_unlock_state s where s.user_id = p_user and s.noble_unlocked_at is not null);
  bliss := exists (select 1 from public.member_unlock_state s where s.user_id = p_user and s.bliss_opened_at is not null);
  ubday := case
    when jsonb_typeof(c.placed_items->'prefs'->'unlocked_items') = 'array' then exists (
      select 1 from jsonb_array_elements_text(c.placed_items->'prefs'->'unlocked_items') x
      where x like 'poster\_%')
    else false end
    or coalesce(c.placed_items->'prefs'->'uncle_bday_gift'->>'delivered', '') = 'true';
  ubday := coalesce(ubday, false);

  n := u32::int + uhub::int + ugeim::int + unoble::int + bliss::int + ubday::int;

  nxt := case
    when not u32 then 'crib_box'
    when not uhub then 'like_thread'
    when not ugeim then 'another_day'
    when not unoble then 'noble'
    when not bliss then 'bliss'
    else 'all_done'
  end;

  return jsonb_build_object(
    'unlock_count', n,
    'hints_seen', seen,
    'ready', (n / 2) > seen,
    'next_step', nxt
  );
end;
$$;
revoke all on function private.pako_hint_state(uuid) from public, anon, authenticated, service_role;

create or replace function public.get_my_pako_hint()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
begin
  if uid is null or not exists (select 1 from public.profiles p where p.id = uid) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if exists (select 1 from public.profiles p where p.id = uid and p.is_admin) then
    return jsonb_build_object('enabled', false);
  end if;
  insert into public.member_unlock_state (user_id) values (uid) on conflict (user_id) do nothing;
  return private.pako_hint_state(uid) || jsonb_build_object('enabled', true);
end;
$$;

create or replace function public.mark_pako_hint_seen()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  st jsonb;
begin
  if uid is null or not exists (select 1 from public.profiles p where p.id = uid) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if exists (select 1 from public.profiles p where p.id = uid and p.is_admin) then
    return jsonb_build_object('enabled', false);
  end if;
  insert into public.member_unlock_state (user_id) values (uid) on conflict (user_id) do nothing;
  st := private.pako_hint_state(uid);
  -- Only consume a hint that is actually ready, so repeated calls cannot skip ahead.
  if (st->>'ready')::boolean then
    update public.member_unlock_state
       set hints_seen = hints_seen + 1, updated_at = now()
     where user_id = uid;
  end if;
  return private.pako_hint_state(uid) || jsonb_build_object('enabled', true);
end;
$$;

revoke all on function public.get_my_pako_hint() from public, anon, authenticated, service_role;
revoke all on function public.mark_pako_hint_seen() from public, anon, authenticated, service_role;
grant execute on function public.get_my_pako_hint() to authenticated;
grant execute on function public.mark_pako_hint_seen() to authenticated;
