-- Hide member unlock popups and notices from Master on the real site.
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION private.notify_member_card(p_user uuid, p_card text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if p_user is null or not private.member_card_eligible(p_user, p_card) then
    return;
  end if;
  if exists (select 1 from public.profiles p where p.id = p_user and p.is_admin) then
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
$function$;

CREATE OR REPLACE FUNCTION public.touch_active_day()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

  -- Master gets every collectible silently, without member cards or notices.
  if exists (select 1 from public.profiles p where p.id = uid and p.is_admin) then
    insert into public.member_items (user_id, item_key)
    values (uid, 'tv_geimstjorinn')
    on conflict do nothing;
  end if;

  select count(*) into days from public.member_active_days d where d.user_id = uid;
  select coalesce(jsonb_agg(jsonb_build_object(
    'card_key', k.card_key,
    'eligible', private.member_card_eligible(uid, k.card_key)
      and not exists (select 1 from public.profiles p where p.id = uid and p.is_admin),
    'claimed', exists (
      select 1 from public.member_cards c
      where c.user_id = uid and c.card_key = k.card_key
    )
  )), '[]'::jsonb)
  into cards
  from (values ('thvottadagur')) as k(card_key);

  if exists (select 1 from public.profiles p where p.id = uid and p.is_admin) then
    return jsonb_build_object('active_days', days, 'cards', cards, 'master_viewer', true);
  end if;
  return jsonb_build_object('active_days', days, 'cards', cards);
end;
$function$;

CREATE OR REPLACE FUNCTION public.get_my_unlocks()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

  if exists (select 1 from public.profiles p where p.id = uid and p.is_admin) then
    update public.member_unlock_state
       set first_theme_tip = 'done', updated_at = now()
     where user_id = uid and first_theme_tip in ('none', 'pending');
    return jsonb_build_object(
      'bliss_box', false,
      'bliss_unlocked', s.bliss_opened_at is not null,
      'noble_story', false,
      'noble_unlocked', s.noble_unlocked_at is not null,
      'first_theme_tip', false,
      'master_viewer', true
    );
  end if;

  return jsonb_build_object(
    'bliss_box', bliss_box,
    'bliss_unlocked', s.bliss_opened_at is not null,
    'noble_story', noble_story,
    'noble_unlocked', s.noble_unlocked_at is not null,
    'first_theme_tip', s.first_theme_tip = 'pending'
  );
end;
$function$;

update public.notifications n
   set read_at = now()
  from public.profiles p
 where p.id = n.user_id and p.is_admin
   and n.kind in ('spil_dagsins', 'theme_unlock')
   and n.read_at is null;

insert into public.member_unlock_state (user_id, first_theme_tip)
select p.id, 'done' from public.profiles p where p.is_admin
on conflict (user_id) do update
   set first_theme_tip = 'done', updated_at = now();
