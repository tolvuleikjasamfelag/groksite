-- 🎁 Verðlaunaspil — Master-only draft reward cards for "Leikjastjórnandi · Spil dagsins".
-- Kept apart from dm_draft_store / site_settings so these cards never enter the normal
-- Spil dagsins flow. Every card stays status = 'draft' until the member side exists.
-- Later: a per-member claim table can reference dm_reward_cards(id) and dm_reward_items(id).
set local lock_timeout = '5s';

create table public.dm_reward_cards (
  id uuid primary key default gen_random_uuid(),
  prompt text not null check (char_length(btrim(prompt)) between 1 and 320),
  button_label text not null check (char_length(btrim(button_label)) between 1 and 60),
  reward_mode text not null default 'fixed' check (reward_mode in ('fixed', 'random')),
  fixed_reward_id uuid,
  status text not null default 'draft' check (status = 'draft'),
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
comment on table public.dm_reward_cards is 'Master-only draft reward cards (1 answer button). Never published; status is locked to draft.';
create index dm_reward_cards_created_by_idx on public.dm_reward_cards (created_by);

create table public.dm_reward_items (
  id uuid primary key default gen_random_uuid(),
  card_id uuid not null references public.dm_reward_cards(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 1 and 60),
  kind text not null check (kind in ('afrek', 'hlutur', 'verdlaun')),
  description text check (description is null or char_length(description) <= 160),
  position smallint not null default 0 check (position between 0 and 19),
  created_at timestamptz not null default now()
);
comment on table public.dm_reward_items is 'Rewards typed by Master for a draft reward card. kind: afrek / hlutur / verdlaun.';
create index dm_reward_items_card_idx on public.dm_reward_items (card_id, position);

alter table public.dm_reward_cards
  add constraint dm_reward_cards_fixed_reward_fk
  foreign key (fixed_reward_id) references public.dm_reward_items(id) on delete set null;
create index dm_reward_cards_fixed_reward_idx on public.dm_reward_cards (fixed_reward_id);

alter table public.dm_reward_cards enable row level security;
alter table public.dm_reward_items enable row level security;
revoke all on table public.dm_reward_cards from public, anon, authenticated;
revoke all on table public.dm_reward_items from public, anon, authenticated;
grant select, insert, update, delete on table public.dm_reward_cards to authenticated;
grant select, insert, update, delete on table public.dm_reward_items to authenticated;

-- Master = profiles.is_admin, same test as the other Master-only tables.
create policy dm_reward_cards_master_select on public.dm_reward_cards for select to authenticated
  using ((select exists (select 1 from public.profiles where profiles.id = (select auth.uid()) and profiles.is_admin = true)));
create policy dm_reward_cards_master_insert on public.dm_reward_cards for insert to authenticated
  with check ((select exists (select 1 from public.profiles where profiles.id = (select auth.uid()) and profiles.is_admin = true)));
create policy dm_reward_cards_master_update on public.dm_reward_cards for update to authenticated
  using ((select exists (select 1 from public.profiles where profiles.id = (select auth.uid()) and profiles.is_admin = true)))
  with check ((select exists (select 1 from public.profiles where profiles.id = (select auth.uid()) and profiles.is_admin = true)));
create policy dm_reward_cards_master_delete on public.dm_reward_cards for delete to authenticated
  using ((select exists (select 1 from public.profiles where profiles.id = (select auth.uid()) and profiles.is_admin = true)));

create policy dm_reward_items_master_select on public.dm_reward_items for select to authenticated
  using ((select exists (select 1 from public.profiles where profiles.id = (select auth.uid()) and profiles.is_admin = true)));
create policy dm_reward_items_master_insert on public.dm_reward_items for insert to authenticated
  with check ((select exists (select 1 from public.profiles where profiles.id = (select auth.uid()) and profiles.is_admin = true)));
create policy dm_reward_items_master_update on public.dm_reward_items for update to authenticated
  using ((select exists (select 1 from public.profiles where profiles.id = (select auth.uid()) and profiles.is_admin = true)))
  with check ((select exists (select 1 from public.profiles where profiles.id = (select auth.uid()) and profiles.is_admin = true)));
create policy dm_reward_items_master_delete on public.dm_reward_items for delete to authenticated
  using ((select exists (select 1 from public.profiles where profiles.id = (select auth.uid()) and profiles.is_admin = true)));

-- Limits and invariants (run as the caller, so RLS still applies).
create function private.dm_reward_cards_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' and (select count(*) from public.dm_reward_cards) >= 40 then
    raise exception 'Hámark 40 verðlaunaspil' using errcode = '22023';
  end if;
  new.status := 'draft';
  new.prompt := btrim(new.prompt);
  new.button_label := btrim(new.button_label);
  if tg_op = 'UPDATE' then
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.updated_at := now();
  if new.fixed_reward_id is not null and not exists (
    select 1 from public.dm_reward_items i where i.id = new.fixed_reward_id and i.card_id = new.id
  ) then
    raise exception 'Fasta verðlaunin tilheyra ekki þessu spili' using errcode = '22023';
  end if;
  return new;
end $$;
revoke all on function private.dm_reward_cards_guard() from public, anon, authenticated;
create trigger dm_reward_cards_guard before insert or update on public.dm_reward_cards
  for each row execute function private.dm_reward_cards_guard();

create function private.dm_reward_items_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' and (select count(*) from public.dm_reward_items where card_id = new.card_id) >= 20 then
    raise exception 'Hámark 20 verðlaun á spil' using errcode = '22023';
  end if;
  if tg_op = 'UPDATE' then
    new.card_id := old.card_id;
  end if;
  new.name := btrim(new.name);
  new.description := nullif(btrim(coalesce(new.description, '')), '');
  return new;
end $$;
revoke all on function private.dm_reward_items_guard() from public, anon, authenticated;
create trigger dm_reward_items_guard before insert or update on public.dm_reward_items
  for each row execute function private.dm_reward_items_guard();

-- Atomic save of one card with its reward list. Security invoker: RLS decides who may write.
create function public.master_save_dm_reward_card(p_card jsonb)
returns uuid language plpgsql security invoker set search_path = '' as $$
declare
  v_id uuid;
  v_mode text := coalesce(p_card->>'reward_mode', 'fixed');
  v_rewards jsonb := coalesce(p_card->'rewards', '[]'::jsonb);
  v_fixed_idx integer;
  v_fixed uuid;
  v_keep uuid[] := '{}';
  v_item uuid;
  r jsonb;
  i integer := 0;
begin
  if (select auth.uid()) is null or coalesce(public.get_my_role(), '') <> 'master' then
    raise exception 'Aðeins Master' using errcode = '42501';
  end if;
  if jsonb_typeof(p_card) <> 'object' or jsonb_typeof(v_rewards) <> 'array' then
    raise exception 'Ógilt verðlaunaspil' using errcode = '22023';
  end if;
  if jsonb_array_length(v_rewards) > 20 then
    raise exception 'Hámark 20 verðlaun á spil' using errcode = '22023';
  end if;
  if v_mode not in ('fixed', 'random') then
    raise exception 'Ógild verðlaunaleið' using errcode = '22023';
  end if;

  if nullif(p_card->>'id', '') is null then
    insert into public.dm_reward_cards (prompt, button_label, reward_mode)
    values (p_card->>'prompt', p_card->>'button_label', v_mode)
    returning id into v_id;
  else
    v_id := (p_card->>'id')::uuid;
    update public.dm_reward_cards
      set prompt = p_card->>'prompt', button_label = p_card->>'button_label', reward_mode = v_mode, fixed_reward_id = null
      where id = v_id;
    if not found then raise exception 'Verðlaunaspil fannst ekki' using errcode = 'P0002'; end if;
  end if;

  for r in select value from jsonb_array_elements(v_rewards) loop
    v_item := null;
    if nullif(r->>'id', '') is not null then
      update public.dm_reward_items
        set name = r->>'name', kind = r->>'kind', description = r->>'description', position = i
        where id = (r->>'id')::uuid and card_id = v_id
        returning id into v_item;
    end if;
    if v_item is null then
      insert into public.dm_reward_items (card_id, name, kind, description, position)
      values (v_id, r->>'name', r->>'kind', r->>'description', i)
      returning id into v_item;
    end if;
    v_keep := v_keep || v_item;
    i := i + 1;
  end loop;
  delete from public.dm_reward_items where card_id = v_id and not (id = any (v_keep));

  if v_mode = 'fixed' and jsonb_array_length(v_rewards) > 0 then
    v_fixed_idx := coalesce((p_card->>'fixed_index')::integer, 0);
    if v_fixed_idx < 0 or v_fixed_idx >= cardinality(v_keep) then v_fixed_idx := 0; end if;
    v_fixed := v_keep[v_fixed_idx + 1];
    update public.dm_reward_cards set fixed_reward_id = v_fixed where id = v_id;
  end if;
  return v_id;
end $$;
revoke all on function public.master_save_dm_reward_card(jsonb) from public, anon;
grant execute on function public.master_save_dm_reward_card(jsonb) to authenticated;
