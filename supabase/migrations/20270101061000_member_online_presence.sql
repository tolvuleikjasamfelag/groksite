-- Ephemeral online status for Meðlimir & ELO. No presence data is stored.
create policy "hub members can read online presence"
on realtime.messages
for select
to authenticated
using (
  (select realtime.topic()) = 'glhf-online-members'
  and realtime.messages.extension = 'presence'
  and (select auth.uid()) is not null
);

create policy "hub members can publish online presence"
on realtime.messages
for insert
to authenticated
with check (
  (select realtime.topic()) = 'glhf-online-members'
  and realtime.messages.extension = 'presence'
  and (select auth.uid()) is not null
);
