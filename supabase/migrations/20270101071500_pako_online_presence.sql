-- Ephemeral Pakó presence. Logged-in members can read it; only admins can publish it.
create policy "hub members can read pako presence"
on realtime.messages
for select
to authenticated
using (
  (select realtime.topic()) = 'glhf-online-pako'
  and realtime.messages.extension = 'presence'
  and (select auth.uid()) is not null
);

create policy "hub admins can publish pako presence"
on realtime.messages
for insert
to authenticated
with check (
  (select realtime.topic()) = 'glhf-online-pako'
  and realtime.messages.extension = 'presence'
  and (select auth.uid()) is not null
  and exists (
    select 1 from public.profiles
    where profiles.id = (select auth.uid())
      and profiles.is_admin = true
  )
);
