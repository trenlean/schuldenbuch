-- Update 4: Usernamen und Freunde. Einmal im Supabase "SQL Editor" ausführen.
create table if not exists public.profiles(
  id uuid primary key default auth.uid() references auth.users on delete cascade,
  username text not null unique check (username ~ '^[a-z0-9_.]{3,20}$'),
  display_name text not null check (char_length(display_name) between 1 and 80),
  created_at timestamptz not null default now());
alter table public.profiles enable row level security;
drop policy if exists prof_read on public.profiles;
create policy prof_read on public.profiles for select to authenticated using (true);
drop policy if exists prof_ins on public.profiles;
create policy prof_ins on public.profiles for insert to authenticated with check (id = auth.uid());
drop policy if exists prof_upd on public.profiles;
create policy prof_upd on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

create table if not exists public.friendships(
  requester uuid not null default auth.uid() references auth.users on delete cascade,
  addressee uuid not null references auth.users on delete cascade,
  status text not null default 'pending' check (status in ('pending','accepted')),
  created_at timestamptz not null default now(),
  primary key (requester, addressee),
  check (requester <> addressee));
create unique index if not exists friendships_pair on public.friendships (least(requester, addressee), greatest(requester, addressee));
alter table public.friendships enable row level security;
drop policy if exists fr_read on public.friendships;
create policy fr_read on public.friendships for select to authenticated using (auth.uid() in (requester, addressee));
drop policy if exists fr_ins on public.friendships;
create policy fr_ins on public.friendships for insert to authenticated with check (requester = auth.uid() and status = 'pending');
drop policy if exists fr_upd on public.friendships;
create policy fr_upd on public.friendships for update to authenticated using (addressee = auth.uid()) with check (addressee = auth.uid());
revoke update on public.friendships from authenticated;
grant update (status) on public.friendships to authenticated;
drop policy if exists fr_del on public.friendships;
create policy fr_del on public.friendships for delete to authenticated using (auth.uid() in (requester, addressee));

create or replace function public.is_friend(a uuid, b uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.friendships where status = 'accepted'
    and ((requester = a and addressee = b) or (requester = b and addressee = a)))
$$;

-- Schulden können jetzt direkt an einen Freund gehen (debtor_id) statt an eine E-Mail
alter table public.debts add column if not exists debtor_id uuid references auth.users on delete set null;
alter table public.debts alter column debtor_email drop not null;
alter table public.debts drop constraint if exists debts_has_debtor;
alter table public.debts add constraint debts_has_debtor check (debtor_email is not null or debtor_id is not null);

drop policy if exists debts_read on public.debts;
create policy debts_read on public.debts for select to authenticated
  using (creditor_id = auth.uid() or debtor_id = auth.uid() or lower(debtor_email) = public.my_email());
drop policy if exists debts_insert on public.debts;
create policy debts_insert on public.debts for insert to authenticated
  with check (creditor_id = auth.uid()
    and (debtor_id is null or (debtor_id <> auth.uid() and public.is_friend(auth.uid(), debtor_id)))
    and (debtor_email is null or lower(debtor_email) <> public.my_email()));
drop policy if exists debts_update on public.debts;
create policy debts_update on public.debts for update to authenticated
  using (creditor_id = auth.uid() or debtor_id = auth.uid() or lower(debtor_email) = public.my_email());

create or replace function public.debts_guard() returns trigger language plpgsql as $$
begin
  new.creditor_id := old.creditor_id;
  if old.creditor_id = auth.uid() then
    if new.debtor_id is distinct from old.debtor_id and new.debtor_id is not null
       and not public.is_friend(auth.uid(), new.debtor_id) then
      raise exception 'Nur Freunde können Schuldner sein';
    end if;
    return new;
  end if;
  if (new.creditor_name, new.debtor_email, new.debtor_id, new.debtor_name, new.debtor_phone, new.title, new.amount_cents, new.category,
      new.lent_on, new.due, new.paid_on, new.created_at)
     is distinct from
     (old.creditor_name, old.debtor_email, old.debtor_id, old.debtor_name, old.debtor_phone, old.title, old.amount_cents, old.category,
      old.lent_on, old.due, old.paid_on, old.created_at) then
    raise exception 'Nur der Gläubiger kann diesen Posten ändern';
  end if;
  if new.defer_days < old.defer_days then
    raise exception 'Ein Aufschub kann nicht zurückgenommen werden';
  end if;
  return new;
end $$;

-- Zahlungsdaten auch für Freunde sichtbar, die etwas schulden
drop policy if exists pay_debtors on public.payment_info;
create policy pay_debtors on public.payment_info for select to authenticated
  using (exists (select 1 from public.debts d where d.creditor_id = payment_info.user_id and d.paid_on is null
                 and (d.debtor_id = auth.uid() or lower(d.debtor_email) = public.my_email())));
