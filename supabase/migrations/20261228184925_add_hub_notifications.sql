-- HUB notifications (Tilkynningar). Only database triggers create notifications.
set local lock_timeout = '5s';

create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  -- Internal only: removes alerts when the person who caused them deletes their account.
  -- Never stored for masked Admin alerts and never readable through the API.
  actor_id uuid references public.profiles(id) on delete cascade,
  kind text not null check (kind in (
    'thread_reply', 'live_request_reply', 'duel_challenge', 'duel_accepted',
    'duel_declined', 'duel_result_reported', 'duel_result_confirmed', 'duel_cancel_requested'
  )),
  actor_name text,
  title text,
  target_id uuid,
  read_at timestamptz,
  created_at timestamptz not null default now(),
  constraint notifications_live_reply_masked check (kind <> 'live_request_reply' or (actor_name is not distinct from 'Admin' and actor_id is null))
);

create index notifications_user_created_idx on public.notifications (user_id, created_at desc);
create index notifications_user_unread_idx on public.notifications (user_id) where read_at is null;
create index notifications_read_prune_idx on public.notifications (read_at) where read_at is not null;
create index notifications_target_idx on public.notifications (target_id);
create index notifications_actor_idx on public.notifications (actor_id) where actor_id is not null;

alter table public.notifications enable row level security;
revoke all on table public.notifications from public, anon, authenticated;
grant select (id, user_id, kind, actor_name, title, target_id, read_at, created_at) on table public.notifications to authenticated;

create policy notifications_select_own on public.notifications
  for select to authenticated
  using ((select auth.uid()) = user_id);

create function private.prune_notifications()
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from public.notifications n
  where n.id in (
    select o.id from public.notifications o
    where o.read_at is not null
      and o.read_at < now() - interval '30 days'
    for update skip locked
  );
end;
$$;

create function private.create_notification(
  p_user uuid, p_actor uuid, p_kind text, p_title text, p_target uuid, p_masked boolean default false
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text;
begin
  if p_user is null or p_user = p_actor or p_user = (select auth.uid()) then
    return;
  end if;
  if not exists (select 1 from public.profiles p where p.id = p_user) then
    return;
  end if;

  if p_masked then
    v_name := 'Admin';
  else
    select coalesce(nullif(btrim(p.display_name), ''), 'Meðlimur') into v_name
    from public.profiles p where p.id = p_actor;
    v_name := coalesce(v_name, 'Meðlimur');
  end if;

  perform private.prune_notifications();

  insert into public.notifications (user_id, actor_id, kind, actor_name, title, target_id, created_at)
  values (
    p_user,
    case when p_masked then null else (select p.id from public.profiles p where p.id = p_actor) end,
    p_kind, left(v_name, 100), left(p_title, 140), p_target, clock_timestamp()
  );
end;
$$;

create function private.notify_forum_reply()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_thread record;
  v_staff boolean;
begin
  select t.author_id, t.category, t.title into v_thread
  from public.forum_threads t where t.id = new.thread_id;
  if not found or v_thread.author_id is null or v_thread.author_id = new.author_id then
    return new;
  end if;

  if v_thread.category = 'Í Beinni' then
    select
      exists (select 1 from public.profiles p where p.id = new.author_id and p.is_admin is true)
      or exists (select 1 from public.admin_roles r where r.user_id = new.author_id)
    into v_staff;
    if v_staff then
      perform private.create_notification(v_thread.author_id, new.author_id, 'live_request_reply', v_thread.title, new.thread_id, true);
      return new;
    end if;
  end if;

  perform private.create_notification(v_thread.author_id, new.author_id, 'thread_reply', v_thread.title, new.thread_id, false);
  return new;
end;
$$;

create function private.notify_duel()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_actor uuid;
  v_recipient uuid;
  v_kind text;
begin
  if tg_op = 'INSERT' then
    if new.status = 'pending' then
      perform private.create_notification(new.opponent_id, new.challenger_id, 'duel_challenge', new.game, new.id, false);
    end if;
    return new;
  end if;

  if old.status = 'pending' and new.status = 'accepted' then
    v_kind := 'duel_accepted';
    v_actor := coalesce(v_uid, new.opponent_id);
  elsif old.status = 'pending' and new.status = 'declined' then
    v_kind := 'duel_declined';
    v_actor := coalesce(v_uid, new.opponent_id);
  elsif old.status is distinct from 'pending_confirm' and new.status = 'pending_confirm' then
    v_kind := 'duel_result_reported';
    v_actor := coalesce(v_uid, new.reported_by);
  elsif old.status is distinct from 'completed' and new.status = 'completed' then
    v_kind := 'duel_result_confirmed';
    v_actor := v_uid;
    if v_actor is null and old.reported_by in (new.challenger_id, new.opponent_id) then
      v_actor := case when old.reported_by = new.challenger_id then new.opponent_id else new.challenger_id end;
    end if;
  end if;

  if v_kind is not null then
    if v_kind in ('duel_accepted', 'duel_declined') then
      perform private.create_notification(
        new.challenger_id, v_actor, v_kind, new.game, new.id,
        v_actor is distinct from new.challenger_id and v_actor is distinct from new.opponent_id
      );
    elsif v_actor = new.challenger_id or v_actor = new.opponent_id then
      v_recipient := case when v_actor = new.challenger_id then new.opponent_id else new.challenger_id end;
      perform private.create_notification(v_recipient, v_actor, v_kind, new.game, new.id, false);
    elsif v_kind = 'duel_result_confirmed' then
      -- A dispute resolved by staff: notify both players without exposing who resolved it.
      perform private.create_notification(new.challenger_id, v_actor, v_kind, new.game, new.id, true);
      perform private.create_notification(new.opponent_id, v_actor, v_kind, new.game, new.id, true);
    end if;
  end if;

  if new.status = 'accepted'
     and new.cancel_requested_by is not null
     and new.cancel_requested_by is distinct from old.cancel_requested_by
     and new.cancel_requested_by in (new.challenger_id, new.opponent_id) then
    v_recipient := case when new.cancel_requested_by = new.challenger_id then new.opponent_id else new.challenger_id end;
    perform private.create_notification(v_recipient, new.cancel_requested_by, 'duel_cancel_requested', new.game, new.id, false);
  end if;

  return new;
end;
$$;

-- Remove alerts that point to deleted threads or duels, including when an account is deleted.
create function private.cleanup_target_notifications()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_table_name = 'forum_threads' then
    delete from public.notifications n
    where n.target_id = old.id and n.kind in ('thread_reply', 'live_request_reply');
  elsif tg_table_name = 'duels' then
    delete from public.notifications n
    where n.target_id = old.id and n.kind not in ('thread_reply', 'live_request_reply');
  end if;
  return old;
end;
$$;

create trigger forum_replies_notify after insert on public.forum_replies
  for each row execute function private.notify_forum_reply();
create trigger duels_notify after insert or update on public.duels
  for each row execute function private.notify_duel();
create trigger forum_threads_notify_cleanup after delete on public.forum_threads
  for each row execute function private.cleanup_target_notifications();
create trigger duels_notify_cleanup after delete on public.duels
  for each row execute function private.cleanup_target_notifications();

create function public.mark_notification_read(p_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
begin
  if v_uid is null then
    raise exception 'Not authenticated' using errcode = '42501';
  end if;
  update public.notifications n
     set read_at = now()
   where n.id = p_id and n.user_id = v_uid and n.read_at is null;
  perform private.prune_notifications();
end;
$$;

create function public.mark_all_notifications_read()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
begin
  if v_uid is null then
    raise exception 'Not authenticated' using errcode = '42501';
  end if;
  perform private.prune_notifications();
  update public.notifications n
     set read_at = now()
   where n.user_id = v_uid and n.read_at is null;
end;
$$;

revoke all on function private.prune_notifications() from public, anon, authenticated;
revoke all on function private.create_notification(uuid, uuid, text, text, uuid, boolean) from public, anon, authenticated;
revoke all on function private.notify_forum_reply() from public, anon, authenticated;
revoke all on function private.notify_duel() from public, anon, authenticated;
revoke all on function private.cleanup_target_notifications() from public, anon, authenticated;
revoke all on function public.mark_notification_read(uuid) from public, anon, authenticated;
revoke all on function public.mark_all_notifications_read() from public, anon, authenticated;
grant execute on function public.mark_notification_read(uuid) to authenticated;
grant execute on function public.mark_all_notifications_read() to authenticated;
