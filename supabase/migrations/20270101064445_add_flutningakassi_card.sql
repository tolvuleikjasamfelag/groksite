-- Spil dagsins: flutningakassi. Offered from the 3rd distinct active day if the moving box is open.
-- The choice is not an unlock and grants no item.
set local lock_timeout = '5s';

alter table public.member_cards add column if not exists choice text;
alter table public.member_cards add constraint member_cards_choice_check
  check (choice is null or (card_key = 'flutningakassi' and choice in ('throw', 'keep')));
comment on column public.member_cards.choice is 'Member choice for the flutningakassi card: throw the empty moving box away or keep it.';
grant select (choice) on public.member_cards to authenticated;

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
  if p_card = 'flutningakassi' then
    return days >= 3 and exists (
      select 1 from public.crib_state c
      where c.user_id = p_user
        and coalesce(
          c.placed_items->>'box_stage' in ('unpacked', 'plugged')
          or (
            coalesce(c.placed_items->>'box_stage', '') not in ('sealed', 'unpacked', 'plugged')
            and (c.active_console = 'retro-32bit' or 'retro-32bit' = any (coalesce(c.unlocked_themes, '{}')))
          ), false)
    );
  end if;
  return false;
end;
$$;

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
  new_day boolean;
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
  new_day := found;

  perform private.notify_member_card(uid, 'thvottadagur');
  -- The moving-box card is offered at the start of an active day.
  -- Opening the box after that waits until the member's next active day.
  if new_day then
    perform private.notify_member_card(uid, 'flutningakassi');
  end if;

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
      and not exists (select 1 from public.profiles p where p.id = uid and p.is_admin)
      and (k.card_key <> 'flutningakassi' or exists (
        select 1 from public.member_card_notices n where n.user_id = uid and n.card_key = k.card_key)),
    'claimed', exists (
      select 1 from public.member_cards c
      where c.user_id = uid and c.card_key = k.card_key
    )
  ) || case when k.card_key = 'flutningakassi' then jsonb_build_object(
    'choice', (select c.choice from public.member_cards c where c.user_id = uid and c.card_key = k.card_key)
  ) else '{}'::jsonb end), '[]'::jsonb)
  into cards
  from (values ('thvottadagur'), ('flutningakassi')) as k(card_key);

  if exists (select 1 from public.profiles p where p.id = uid and p.is_admin) then
    return jsonb_build_object('active_days', days, 'cards', cards, 'master_viewer', true);
  end if;
  return jsonb_build_object('active_days', days, 'cards', cards);
end;
$function$;

create function public.choose_flutningakassi(p_choice text)
returns jsonb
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
  if p_choice is null or p_choice not in ('throw', 'keep') then
    raise exception 'invalid choice' using errcode = '22023';
  end if;
  if exists (select 1 from public.profiles p where p.id = uid and p.is_admin)
     or not exists (select 1 from public.profiles p where p.id = uid) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if not private.member_card_eligible(uid, 'flutningakassi')
     or not exists (select 1 from public.member_card_notices n where n.user_id = uid and n.card_key = 'flutningakassi') then
    raise exception 'not eligible' using errcode = '42501';
  end if;
  insert into public.member_cards (user_id, card_key, choice)
  values (uid, 'flutningakassi', p_choice)
  on conflict do nothing;
  if not found then
    raise exception 'already claimed' using errcode = '23505';
  end if;
  return jsonb_build_object('card_key', 'flutningakassi', 'choice', p_choice);
end;
$$;
revoke all on function public.choose_flutningakassi(text) from public, anon, authenticated, service_role;
grant execute on function public.choose_flutningakassi(text) to authenticated;

-- Visitors see the same room as the owner.
create or replace function public.get_crib_collectibles(p_user_id uuid)
returns table(item_key text)
language sql
stable
security definer
set search_path = ''
as $$
  select i.item_key
  from public.member_items i
  where i.user_id = p_user_id
    and i.item_key = 'tv_geimstjorinn'
  union all
  select 'flutningakassi_thrown'::text
  from public.member_cards c
  where c.user_id = p_user_id
    and c.card_key = 'flutningakassi'
    and c.choice = 'throw';
$$;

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
    insert into public.notifications (user_id, kind, title, target_id)
    values (p_user, 'spil_dagsins', '🎴 Þú fékkst Spil dagsins!',
            case when p_card = 'flutningakassi' then 'f1a00000-0000-4000-8000-000000000001'::uuid else null end);
  end if;
end;
$function$;

-- Members who already qualify get the bell notification once. Admins are skipped.
with added as (
  insert into public.member_card_notices (user_id, card_key)
  select p.id, 'flutningakassi'
  from public.profiles p
  where p.is_admin is not true
    and private.member_card_eligible(p.id, 'flutningakassi')
    and not exists (select 1 from public.member_cards c where c.user_id = p.id and c.card_key = 'flutningakassi')
  on conflict do nothing
  returning user_id
)
insert into public.notifications (user_id, kind, title, target_id)
select user_id, 'spil_dagsins', '🎴 Þú fékkst Spil dagsins!', 'f1a00000-0000-4000-8000-000000000001'::uuid from added;

notify pgrst, 'reload schema';
