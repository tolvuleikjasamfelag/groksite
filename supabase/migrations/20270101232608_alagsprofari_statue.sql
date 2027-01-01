-- Álagsprófari statue: ownership comes from member_manual_titles; remember the one-time unlock notice.
set local lock_timeout = '5s';

alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind = any (array[
    'thread_reply'::text, 'live_request_reply'::text, 'duel_challenge'::text, 'duel_accepted'::text,
    'duel_declined'::text, 'duel_result_reported'::text, 'duel_result_confirmed'::text,
    'duel_cancel_requested'::text, 'secret_admirer'::text, 'spil_dagsins'::text, 'theme_unlock'::text,
    'pako_message'::text, 'pako_reply'::text, 'statue_unlock'::text
  ]));

create table public.member_statue_notices (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  notified_at timestamptz not null default now(),
  seen_at timestamptz
);
alter table public.member_statue_notices enable row level security;
revoke all on table public.member_statue_notices from public, anon, authenticated, service_role;

create or replace function private.notify_alagsprofari_statue(p_user uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_user is null then return; end if;
  if exists (select 1 from public.profiles p where p.id = p_user and p.is_admin) then return; end if;
  if not exists (
    select 1 from public.member_manual_titles t
    where t.user_id = p_user and t.badge_key = 'alagsprofari'
  ) then return; end if;
  insert into public.member_statue_notices (user_id) values (p_user) on conflict (user_id) do nothing;
  if found then
    insert into public.notifications (user_id, kind, title)
    values (p_user, 'statue_unlock', '🏛️ Þú opnaðir Álagsprófari-styttuna! Hún bíður þín í Hlutir → Styttur.');
  end if;
end;
$$;
revoke all on function private.notify_alagsprofari_statue(uuid) from public, anon, authenticated, service_role;

create or replace function private.member_manual_titles_statue()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.badge_key = 'alagsprofari' then
    perform private.notify_alagsprofari_statue(new.user_id);
  end if;
  return new;
end;
$$;
revoke all on function private.member_manual_titles_statue() from public, anon, authenticated, service_role;

create trigger member_manual_titles_statue
after insert on public.member_manual_titles
for each row execute function private.member_manual_titles_statue();

-- Current holders get the notice the next time they are checked, or now.
select private.notify_alagsprofari_statue(t.user_id)
from public.member_manual_titles t
where t.badge_key = 'alagsprofari';

create or replace function public.get_alagsprofari_statue(p_user_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  target uuid := coalesce(p_user_id, uid);
  owns boolean;
  show_popup boolean := false;
begin
  if target is null then
    return jsonb_build_object('owns', false, 'show_popup', false);
  end if;
  owns := exists (
    select 1 from public.member_manual_titles t
    where t.user_id = target and t.badge_key = 'alagsprofari'
  );
  if uid is not null and target = uid and owns then
    perform private.notify_alagsprofari_statue(uid);
    show_popup := not exists (select 1 from public.profiles p where p.id = uid and p.is_admin)
      and exists (
        select 1 from public.member_statue_notices n
        where n.user_id = uid and n.seen_at is null
      );
  end if;
  return jsonb_build_object('owns', owns, 'show_popup', show_popup);
end;
$$;
revoke all on function public.get_alagsprofari_statue(uuid) from public, anon, authenticated, service_role;
grant execute on function public.get_alagsprofari_statue(uuid) to anon, authenticated;

create or replace function public.mark_alagsprofari_statue_seen()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
begin
  if uid is null then return; end if;
  update public.member_statue_notices
     set seen_at = coalesce(seen_at, now())
   where user_id = uid;
end;
$$;
revoke all on function public.mark_alagsprofari_statue_seen() from public, anon, authenticated, service_role;
grant execute on function public.mark_alagsprofari_statue_seen() to authenticated;

comment on table public.member_statue_notices is 'One-time Álagsprófari statue unlock notice and popup, per owner.';
notify pgrst, 'reload schema';
