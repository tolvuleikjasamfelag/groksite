-- Þræðir: reply to a specific comment.
-- Adds a nullable reply_to_id on forum_replies. A reply must point at a comment
-- in the same thread. If the parent comment is deleted, the reply stays and
-- reply_to_gone becomes true so the site can show "Athugasemd var eytt".

alter table public.forum_replies
  add column if not exists reply_to_id uuid,
  add column if not exists reply_to_gone boolean not null default false;

alter table public.forum_replies
  drop constraint if exists forum_replies_reply_to_id_fkey;
alter table public.forum_replies
  add constraint forum_replies_reply_to_id_fkey
  foreign key (reply_to_id) references public.forum_replies(id) on delete set null;

alter table public.forum_replies
  drop constraint if exists forum_replies_reply_to_not_self;
alter table public.forum_replies
  add constraint forum_replies_reply_to_not_self
  check (reply_to_id is null or reply_to_id <> id);

create index if not exists forum_replies_reply_to_id_idx
  on public.forum_replies (reply_to_id)
  where reply_to_id is not null;

-- Same-thread check, and clients cannot mark a new comment as "parent deleted".
create or replace function private.forum_reply_parent_check()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  parent_thread uuid;
begin
  new.reply_to_gone := false;
  if new.reply_to_id is null then
    return new;
  end if;
  select r.thread_id into parent_thread
    from public.forum_replies r
   where r.id = new.reply_to_id;
  if parent_thread is null then
    raise exception using errcode = 'P0001', message = 'REPLY_TO_MISSING';
  end if;
  if parent_thread is distinct from new.thread_id then
    raise exception using errcode = 'P0001', message = 'REPLY_TO_OTHER_THREAD';
  end if;
  return new;
end;
$$;

revoke all on function private.forum_reply_parent_check() from public, anon, authenticated;

drop trigger if exists forum_replies_parent_check on public.forum_replies;
create trigger forum_replies_parent_check
  before insert on public.forum_replies
  for each row execute function private.forum_reply_parent_check();

-- Before the parent row disappears, mark replies that pointed at it.
-- The foreign key then sets their reply_to_id to null; the replies themselves stay.
create or replace function private.forum_reply_parent_gone()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.forum_replies
     set reply_to_gone = true
   where reply_to_id = old.id;
  return old;
end;
$$;

revoke all on function private.forum_reply_parent_gone() from public, anon, authenticated;

drop trigger if exists forum_replies_parent_gone on public.forum_replies;
create trigger forum_replies_parent_gone
  before delete on public.forum_replies
  for each row execute function private.forum_reply_parent_gone();

comment on column public.forum_replies.reply_to_id is
  'Optional comment in the same thread that this comment replies to.';
comment on column public.forum_replies.reply_to_gone is
  'True when this comment replied to a comment that has since been deleted.';
