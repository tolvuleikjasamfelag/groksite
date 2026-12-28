create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table private.duel_broadcasts (
  duel_id uuid primary key references public.duels(id) on delete cascade,
  started_at timestamptz,
  expires_at timestamptz,
  channel text,
  verification text not null default 'ineligible' check (verification in ('verified','missing','ineligible','unknown')),
  blocked boolean not null default false,
  blocked_at timestamptz,
  checked_at timestamptz
);
alter table private.duel_broadcasts enable row level security;
revoke all on table private.duel_broadcasts from public, anon, authenticated;
create index duel_broadcasts_started_idx on private.duel_broadcasts(started_at) where started_at is not null and not blocked;

create function private.duel_broadcast_channel(value text) returns text
language plpgsql immutable set search_path = '' as $$
declare m text[]; ch text;
begin
  if value is null or char_length(value) > 300 or value ~ '[[:space:][:cntrl:]\\]' then return null; end if;
  m := regexp_match(value, '^https://(?:www\.|m\.)?twitch\.tv/([A-Za-z0-9_]{1,25})(?:/(about|videos|clips|schedule|chat|home|collections))?/?(?:[?#].*)?$', 'i');
  if m is null then return null; end if;
  ch := lower(m[1]);
  if ch = any(array['directory','videos','video','clips','clip','settings','subscriptions','inventory','wallet','drops','p','jobs','turbo','prime','store','downloads','download','search','popout','embed','mod','team','teams','collections','products','payments','activate','login','signup','logout','u','broadcast','dashboard','creatorcamp','bits','friends','messages','following','privacy','security','legal','about','sitemap','giftcard','redeem','dmca','safety','support','events','user','users','oauth','auth','api','partner','partners','affiliate','affiliates','help','contact','press','terms','tos','guidelines','communities','esports','storefront','whispers','notifications','account','accounts','verify','password','mobile','apps','extensions','developer','developers','console','admin','studio','browse','categories','discover','gift','checkout','purchase','billing','twitchcon','charity','player','primegaming','creator','creators','subs','followed','tax','reports','appeal','appeals']) then
    return null;
  end if;
  return ch;
end $$;

create function private.track_duel_broadcast() returns trigger
language plpgsql security definer set search_path = '' as $$
declare b private.duel_broadcasts; ch text; v text; ts timestamptz; starting boolean;
begin
  select * into b from private.duel_broadcasts where duel_id = new.id;
  starting := new.stream_live is true and old.stream_live is not true;

  if coalesce(b.blocked,false) then
    if new.stream_live is true then
      raise exception 'Þetta streymi var tekið niður úr Í Beinni og ekki er hægt að hefja það aftur í þessum hólmi.';
    end if;
    return new;
  end if;

  if new.status is distinct from 'accepted' or new.will_stream is not true or new.stream_live is not true then
    if b.duel_id is not null and b.started_at is not null then
      update private.duel_broadcasts
      set started_at=null, expires_at=null, channel=null, verification='ineligible'
      where duel_id=new.id;
    end if;
    return new;
  end if;

  if starting then
    ch := private.duel_broadcast_channel(new.stream_url);
    v := case when ch is null then 'ineligible' else 'unknown' end;
    ts := clock_timestamp();
    insert into private.duel_broadcasts(duel_id,started_at,expires_at,channel,verification)
    values(new.id,ts,ts + interval '4 hours',ch,v)
    on conflict (duel_id) do update
      set started_at=excluded.started_at, expires_at=excluded.expires_at,
          channel=excluded.channel, verification=excluded.verification, checked_at=null;
  elsif new.stream_url is distinct from old.stream_url and b.duel_id is not null and b.started_at is not null then
    ch := private.duel_broadcast_channel(new.stream_url);
    v := case when ch is null then 'ineligible' else 'unknown' end;
    ts := clock_timestamp();
    update private.duel_broadcasts
      set started_at=ts, channel=ch, verification=v, checked_at=null
      where duel_id=new.id;
  end if;
  return new;
end $$;

create trigger duels_zz_broadcast before update on public.duels
for each row execute function private.track_duel_broadcast();

create function public.get_duel_broadcast_status(p_ids uuid[])
returns table(duel_id uuid, state text, remaining_seconds integer)
language sql stable security definer set search_path = '' as $$
  select b.duel_id,
    case
      when b.blocked then 'blocked'
      when b.expires_at <= now() then 'expired'
      when b.verification <> 'verified' then b.verification
      when b.started_at > now() - interval '5 minutes' then 'countdown'
      else 'visible'
    end,
    case
      when not b.blocked and b.verification in ('verified', 'unknown') and b.expires_at > now()
        then greatest(0,ceil(extract(epoch from (b.started_at + interval '5 minutes' - now())))::integer)
      else 0
    end
  from private.duel_broadcasts b
  join public.duels d on d.id=b.duel_id
  where b.duel_id = any(p_ids[1:100])
    and (b.blocked or (d.status='accepted' and d.will_stream is true and d.stream_live is true and b.started_at is not null));
$$;

create function public.get_staff_duel_broadcasts()
returns table(duel_id uuid, channel text, challenger_name text, opponent_name text, game text, state text)
language plpgsql stable security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null or coalesce(public.get_my_role(),'') not in ('master','moderator','developer') then
    raise exception 'Ekki heimilt' using errcode='42501';
  end if;
  return query
    select d.id, b.channel,
      coalesce(nullif(c.display_name,''),nullif(c.username,''),'Meðlimur'),
      coalesce(nullif(o.display_name,''),nullif(o.username,''),'Meðlimur'),
      d.game,
      case
        when b.started_at is null then 'idle'
        when b.expires_at <= now() then 'expired'
        when b.verification <> 'verified' then b.verification
        when b.started_at > now() - interval '5 minutes' then 'countdown'
        else 'visible'
      end
    from public.duels d
    left join private.duel_broadcasts b on b.duel_id=d.id
    left join public.profiles c on c.id=d.challenger_id
    left join public.profiles o on o.id=d.opponent_id
    where d.status='accepted' and d.will_stream is true and d.stream_live is true
      and not coalesce(b.blocked,false)
    order by b.started_at desc nulls last
    limit 100;
end $$;

create function public.take_down_duel_broadcast(p_duel_id uuid)
returns void
language plpgsql volatile security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null or coalesce(public.get_my_role(),'') not in ('master','moderator','developer') then
    raise exception 'Ekki heimilt' using errcode='42501';
  end if;
  perform 1 from public.duels where id=p_duel_id for update;
  if not found then raise exception 'Hólmur fannst ekki'; end if;

  insert into private.duel_broadcasts(duel_id,blocked,blocked_at)
  values(p_duel_id,true,clock_timestamp())
  on conflict (duel_id) do update
    set blocked=true, blocked_at=coalesce(private.duel_broadcasts.blocked_at,excluded.blocked_at),
        started_at=null, expires_at=null, channel=null, verification='ineligible';

  update public.duels set stream_live=false where id=p_duel_id and stream_live is true;
end $$;

revoke all on function private.duel_broadcast_channel(text) from public, anon, authenticated;
revoke all on function private.track_duel_broadcast() from public, anon, authenticated;
revoke all on function public.get_duel_broadcast_status(uuid[]) from public, anon, authenticated;
revoke all on function public.get_staff_duel_broadcasts() from public, anon, authenticated;
revoke all on function public.take_down_duel_broadcast(uuid) from public, anon, authenticated;
grant execute on function public.get_duel_broadcast_status(uuid[]) to anon, authenticated;
grant execute on function public.get_staff_duel_broadcasts() to authenticated;
grant execute on function public.take_down_duel_broadcast(uuid) to authenticated;

create function private.live_duel_streams()
returns table(channel text, challenger_name text, opponent_name text, game text)
language sql stable security definer set search_path = '' as $$
  select x.channel, x.challenger_name, x.opponent_name, x.game
  from (
    select distinct on (b.channel)
      b.channel,
      coalesce(nullif(c.display_name,''),nullif(c.username,''),'Meðlimur') as challenger_name,
      coalesce(nullif(o.display_name,''),nullif(o.username,''),'Meðlimur') as opponent_name,
      d.game,
      b.started_at
    from private.duel_broadcasts b
    join public.duels d on d.id=b.duel_id
    left join public.profiles c on c.id=d.challenger_id
    left join public.profiles o on o.id=d.opponent_id
    where d.status='accepted' and d.will_stream is true and d.stream_live is true
      and not b.blocked and b.verification='verified' and b.channel is not null
      and b.channel = private.duel_broadcast_channel(d.stream_url)
      and b.started_at <= now() - interval '5 minutes'
      and b.expires_at > now()
    order by b.channel, b.started_at desc
  ) x
  order by x.started_at desc
  limit 20;
$$;


-- Service-only functions used by the verify-duel-broadcast Edge Function.
create function public.claim_duel_broadcast_checks(p_duel_id uuid default null, p_user_id uuid default null)
returns table(duel_id uuid, channel text, started_at timestamptz)
language plpgsql volatile security definer set search_path = '' as $$
begin
  if p_duel_id is not null then
    if p_user_id is null or not exists (
      select 1 from public.duels d
      where d.id=p_duel_id and p_user_id in (d.challenger_id,d.opponent_id)
    ) then
      raise exception 'Ekki heimilt' using errcode='42501';
    end if;
  end if;

  return query
  with candidates as (
    select b.duel_id
    from private.duel_broadcasts b
    join public.duels d on d.id=b.duel_id
    where d.status='accepted' and d.will_stream is true and d.stream_live is true
      and not b.blocked and b.verification='unknown' and b.channel is not null
      and b.started_at is not null and b.expires_at > now()
      and (
        (p_duel_id is not null and b.duel_id=p_duel_id)
        or (p_duel_id is null and b.started_at <= now() - interval '5 minutes')
      )
      and (b.checked_at is null or b.checked_at <= now() - interval '30 seconds')
    order by b.started_at
    limit 3
    for update of b skip locked
  )
  update private.duel_broadcasts b
     set checked_at=now()
    from candidates c
   where b.duel_id=c.duel_id
  returning b.duel_id,b.channel,b.started_at;
end $$;

create function public.finish_duel_broadcast_check(p_duel_id uuid, p_channel text, p_started_at timestamptz, p_verification text)
returns boolean
language plpgsql volatile security definer set search_path = '' as $$
declare n integer;
begin
  if p_verification not in ('verified','missing','unknown') or p_verification is null then
    raise exception 'Invalid verification';
  end if;
  update private.duel_broadcasts b
     set verification=p_verification
   where b.duel_id=p_duel_id and b.channel=p_channel and b.started_at=p_started_at
     and not b.blocked and b.verification='unknown';
  get diagnostics n=row_count;
  return n=1;
end $$;

create function private.has_pending_duel_broadcast_checks()
returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from private.duel_broadcasts b
    join public.duels d on d.id=b.duel_id
    where d.status='accepted' and d.will_stream is true and d.stream_live is true
      and not b.blocked and b.verification='unknown' and b.channel is not null
      and b.started_at <= now() - interval '5 minutes' and b.expires_at > now()
      and (b.checked_at is null or b.checked_at <= now() - interval '30 seconds')
  );
$$;

revoke all on function public.claim_duel_broadcast_checks(uuid,uuid) from public, anon, authenticated;
revoke all on function public.finish_duel_broadcast_check(uuid,text,timestamptz,text) from public, anon, authenticated;
grant execute on function public.claim_duel_broadcast_checks(uuid,uuid) to service_role;
grant execute on function public.finish_duel_broadcast_check(uuid,text,timestamptz,text) to service_role;

create function public.get_live_duel_streams()
returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'streams',coalesce((select jsonb_agg(to_jsonb(x)) from private.live_duel_streams() x),'[]'::jsonb),
    'needs_verification',private.has_pending_duel_broadcast_checks()
  );
$$;
revoke all on function private.live_duel_streams() from public, anon, authenticated;
revoke all on function private.has_pending_duel_broadcast_checks() from public, anon, authenticated;
revoke all on function public.get_live_duel_streams() from public, anon, authenticated;
grant execute on function public.get_live_duel_streams() to anon, authenticated;
