-- 💌 Anonymous "secret admirer" alerts: when a member gives a ⭐ Meðmæli to a
-- verified, opted-in streamer, that streamer gets a notification that never stores
-- or reveals who gave it.
set local lock_timeout = '5s';

alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind in (
  'thread_reply', 'live_request_reply', 'duel_challenge', 'duel_accepted',
  'duel_declined', 'duel_result_reported', 'duel_result_confirmed', 'duel_cancel_requested',
  'secret_admirer'
));

-- Internal merge counter for unread secret-admirer alerts. No API role can read it.
alter table public.notifications add column admirer_count integer;
revoke all (admirer_count) on table public.notifications from public, anon, authenticated;

alter table public.notifications add constraint notifications_secret_admirer_anonymous check (
  kind <> 'secret_admirer' or (actor_id is null and actor_name is null and target_id is null)
);

create index notifications_secret_admirer_unread_idx on public.notifications (user_id)
  where kind = 'secret_admirer' and read_at is null;

create function private.secret_admirer_message(p_count integer)
returns text
language sql
volatile
set search_path = ''
as $$
  select case
    when p_count <= 1 then (array[
      '💌 Þú átt leynilegan aðdáanda… x0x0x0',
      '💌 u''ve got a secret admirer.. x0x0x0',
      '🕵️ Leynilegur aðdáandi gaf þér ⭐ — GG!',
      '🎮 Einhver mælti með rásinni þinni… en við segjum ekki hver 🤫 x0x0'
    ])[1 + floor(random() * 4)::integer]
    else (array[
      '💌 ' || p_count || ' leynilegir aðdáendur… x0x0x0',
      '💌 u''ve got ' || p_count || ' secret admirers.. x0x0x0',
      '🕵️ ' || p_count || ' leynilegir aðdáendur gáfu þér ⭐ — GG!',
      '🎮 ' || p_count || ' meðlimir mæltu með rásinni þinni… en við segjum ekki hverjir 🤫 x0x0'
    ])[1 + floor(random() * 4)::integer]
  end;
$$;

create function private.notify_secret_admirer()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_key text := lower(new.streamer_key);
  v_owner uuid;
  v_existing uuid;
  v_count integer;
begin
  if v_key !~ '^twitch:' then
    return new;
  end if;

  -- Only verified, opted-in, non-hidden streamers who are members.
  select d.user_id into v_owner
    from public.declared_streamers d
   where d.platform = 'twitch'
     and lower(d.handle) = substr(v_key, 8)
     and not d.blocked
     and not exists (select 1 from private.streamer_blocks b where b.platform_user_id = d.platform_user_id)
   limit 1;

  if v_owner is null or v_owner = new.user_id then
    return new;  -- not a member streamer, hidden, or self-meðmæli
  end if;
  if not exists (select 1 from public.profiles p where p.id = v_owner) then
    return new;
  end if;

  -- Serialize per recipient so two simultaneous meðmæli merge into one alert.
  perform pg_advisory_xact_lock(hashtextextended('secret_admirer:' || v_owner::text, 0));

  select n.id, coalesce(n.admirer_count, 1) into v_existing, v_count
    from public.notifications n
   where n.user_id = v_owner and n.kind = 'secret_admirer' and n.read_at is null
   order by n.created_at desc
   limit 1
   for update;

  if v_existing is not null then
    v_count := v_count + 1;
    update public.notifications n
       set admirer_count = v_count,
           title = private.secret_admirer_message(v_count),
           created_at = clock_timestamp()
     where n.id = v_existing;
  else
    perform private.prune_notifications();
    insert into public.notifications (user_id, actor_id, kind, actor_name, title, target_id, created_at, admirer_count)
    values (v_owner, null, 'secret_admirer', null, private.secret_admirer_message(1), null, clock_timestamp(), 1);
  end if;
  return new;
exception when others then
  -- A notification problem must never block a member's meðmæli.
  raise warning 'secret admirer notification failed: %', sqlerrm;
  return new;
end;
$$;

revoke all on function private.secret_admirer_message(integer) from public, anon, authenticated;
revoke all on function private.notify_secret_admirer() from public, anon, authenticated;

create trigger streamer_promotes_secret_admirer
  after insert on public.streamer_promotes
  for each row execute function private.notify_secret_admirer();

notify pgrst, 'reload schema';
