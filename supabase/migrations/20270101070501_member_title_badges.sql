-- Small member title badges in Meðlimir. Derived from stored data; nothing additional is stored.
set local lock_timeout = '5s';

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
end;
$$;

comment on function public.get_member_badges(uuid[]) is 'Returns only member IDs and earned title badge keys for the listed members. Logged-in members only.';
revoke all on function public.get_member_badges(uuid[]) from public, anon, authenticated, service_role;
grant execute on function public.get_member_badges(uuid[]) to authenticated;
notify pgrst, 'reload schema';
