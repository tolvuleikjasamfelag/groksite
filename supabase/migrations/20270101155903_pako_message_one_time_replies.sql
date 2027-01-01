create table public.pako_message_replies (
  id uuid primary key default gen_random_uuid(),
  notification_id uuid unique references public.notifications(id) on delete set null,
  user_id uuid not null references public.profiles(id) on delete cascade,
  body text not null,
  created_at timestamptz not null default now(),
  constraint pako_message_replies_body_check check (
    char_length(regexp_replace(body, '^[[:space:]]+|[[:space:]]+$', '', 'g')) between 1 and 500
    and char_length(body) <= 500
  )
);
create index pako_message_replies_user_id_idx on public.pako_message_replies(user_id);

alter table public.pako_message_replies enable row level security;
revoke all on public.pako_message_replies from public, anon, authenticated;
grant select on public.pako_message_replies to authenticated;

create policy pako_message_replies_select_own
on public.pako_message_replies for select to authenticated
using ((select auth.uid()) = user_id);

create policy pako_message_replies_select_master
on public.pako_message_replies for select to authenticated
using (exists (
  select 1 from public.profiles p
  where p.id = (select auth.uid()) and p.is_admin = true
));

alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
check (kind = any (array[
  'thread_reply','live_request_reply','duel_challenge','duel_accepted',
  'duel_declined','duel_result_reported','duel_result_confirmed',
  'duel_cancel_requested','secret_admirer','spil_dagsins','theme_unlock',
  'pako_message','pako_reply'
]::text[]));

create function public.reply_to_pako_message(p_notification_id uuid, p_body text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_body text;
  v_id uuid;
  v_name text;
begin
  if v_uid is null then
    raise exception 'Þú þarft að vera innskráð(ur).' using errcode = '42501';
  end if;

  perform 1 from public.notifications n
   where n.id = p_notification_id
     and n.user_id = v_uid
     and n.kind = 'pako_message'
   for update;
  if not found then
    raise exception 'Þú getur ekki svarað þessum skilaboðum.' using errcode = '42501';
  end if;

  if exists (select 1 from public.pako_message_replies r where r.notification_id = p_notification_id) then
    raise exception 'Þú hefur þegar svarað þessum skilaboðum.' using errcode = 'P0001', detail = 'pako_reply_exists';
  end if;

  v_body := regexp_replace(coalesce(p_body, ''), '^[[:space:]]+|[[:space:]]+$', '', 'g');
  if char_length(v_body) < 1 or char_length(v_body) > 500 then
    raise exception 'Svarið þarf að vera 1 til 500 stafir.' using errcode = '22023';
  end if;

  if not exists (select 1 from public.profiles p where p.is_admin = true) then
    raise exception 'Ekki tókst að senda svarið. Reyndu aftur.';
  end if;

  insert into public.pako_message_replies (notification_id, user_id, body)
  values (p_notification_id, v_uid, v_body)
  on conflict (notification_id) do nothing
  returning id into v_id;

  if v_id is null then
    raise exception 'Þú hefur þegar svarað þessum skilaboðum.' using errcode = 'P0001', detail = 'pako_reply_exists';
  end if;

  select coalesce(nullif(btrim(p.display_name), ''), 'Meðlimur') into v_name
    from public.profiles p where p.id = v_uid;

  -- The full reply is kept in the Master's notification so it can be read in the bell.
  insert into public.notifications (user_id, actor_id, kind, actor_name, title, target_id, created_at)
  select p.id, v_uid, 'pako_reply', left(coalesce(v_name, 'Meðlimur'), 100), v_body, v_id, clock_timestamp()
    from public.profiles p
   where p.is_admin = true;

  return v_id;
end;
$$;

revoke all on function public.reply_to_pako_message(uuid, text) from public, anon, authenticated;
grant execute on function public.reply_to_pako_message(uuid, text) to authenticated;
