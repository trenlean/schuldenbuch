-- Update 5: Chatraum mit Ereignissen. Einmal im Supabase "SQL Editor" ausführen.
create table if not exists public.messages(
  id bigint generated always as identity primary key,
  sender uuid not null default auth.uid() references auth.users on delete cascade,
  recipient uuid not null references auth.users on delete cascade,
  kind text not null default 'text' check (kind in ('text','event')),
  body text not null check (char_length(body) between 1 and 2000),
  debt_id uuid references public.debts on delete set null,
  meta jsonb,
  created_at timestamptz not null default now(),
  read_at timestamptz,
  check (sender <> recipient));
create index if not exists messages_pair on public.messages (least(sender, recipient), greatest(sender, recipient), created_at);
alter table public.messages enable row level security;
drop policy if exists msg_read on public.messages;
create policy msg_read on public.messages for select to authenticated using (auth.uid() in (sender, recipient));
drop policy if exists msg_ins on public.messages;
create policy msg_ins on public.messages for insert to authenticated
  with check (sender = auth.uid() and kind = 'text' and debt_id is null and meta is null and read_at is null
              and public.is_friend(auth.uid(), recipient));
drop policy if exists msg_upd on public.messages;
create policy msg_upd on public.messages for update to authenticated using (recipient = auth.uid()) with check (recipient = auth.uid());
revoke update on public.messages from authenticated;
grant update (read_at) on public.messages to authenticated;
grant select, insert on public.messages to authenticated;

-- Ereignisse schreibt die Datenbank selbst, damit sie niemand fälschen kann
create or replace function public.debt_events() returns trigger language plpgsql security definer set search_path = public as $$
declare
  r record; actor uuid; other uuid; ev text; m jsonb;
begin
  r := coalesce(new, old);
  if r.debtor_id is null then return null; end if;
  actor := coalesce(auth.uid(), r.creditor_id);
  other := case when actor = r.creditor_id then r.debtor_id else r.creditor_id end;
  m := jsonb_build_object('title', r.title, 'amount_cents', r.amount_cents);
  if tg_op = 'INSERT' then ev := 'new';
  elsif tg_op = 'DELETE' then ev := 'deleted';
  elsif new.paid_on is not null and old.paid_on is null then ev := 'paid';
  elsif new.paid_on is null and old.paid_on is not null then ev := 'unpaid';
  elsif new.claimed_paid_on is not null and old.claimed_paid_on is null then ev := 'claim';
  elsif new.claimed_paid_on is null and old.claimed_paid_on is not null then ev := 'unclaim';
  elsif new.defer_days > old.defer_days then ev := 'defer'; m := m || jsonb_build_object('days', new.defer_days - old.defer_days);
  elsif new.disputed and not old.disputed then ev := 'dispute';
  elsif old.disputed and not new.disputed then ev := 'undispute';
  else return null;
  end if;
  insert into public.messages(sender, recipient, kind, body, debt_id, meta)
  values (actor, other, 'event', ev, case when tg_op = 'DELETE' then null else r.id end, m);
  return null;
end $$;
drop trigger if exists debts_events on public.debts;
create trigger debts_events after insert or update or delete on public.debts for each row execute function public.debt_events();

-- Live-Updates in der App
do $$ begin
  alter publication supabase_realtime add table public.messages;
exception when others then null; end $$;
