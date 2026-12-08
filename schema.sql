-- Schuldenbuch (Mehrbenutzer): einmal im Supabase "SQL Editor" ausführen.
-- Jede Schuld gehört dem Gläubiger (creditor). Der Schuldner sieht sie, sobald er sich
-- mit der E-Mail-Adresse anmeldet, die der Gläubiger eingetragen hat.

create table if not exists public.debts(
  id uuid primary key default gen_random_uuid(),
  creditor_id uuid not null default auth.uid() references auth.users on delete cascade,
  creditor_name text not null check (char_length(creditor_name) between 1 and 80),
  debtor_email text not null check (debtor_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  debtor_name text not null check (char_length(debtor_name) between 1 and 80),
  title text not null check (char_length(title) between 1 and 120),
  amount_cents integer not null check (amount_cents > 0 and amount_cents < 100000000),
  category text not null default 'none' check (category in ('ff','none')),
  lent_on date not null default current_date,
  due date not null,
  defer_days integer not null default 0 check (defer_days between 0 and 30),
  paid_on date,
  claimed_paid_on date,
  disputed boolean not null default false,
  debtor_phone text check (debtor_phone is null or debtor_phone ~ '^[0-9]{6,15}$'),
  created_at timestamptz not null default now());

create index if not exists debts_creditor on public.debts(creditor_id);
create index if not exists debts_debtor on public.debts(lower(debtor_email));

alter table public.debts enable row level security;

create or replace function public.my_email() returns text language sql stable as
$$ select lower(coalesce(auth.jwt()->>'email','')) $$;

drop policy if exists debts_read on public.debts;
create policy debts_read on public.debts for select to authenticated
  using (creditor_id = auth.uid() or lower(debtor_email) = public.my_email());
drop policy if exists debts_insert on public.debts;
create policy debts_insert on public.debts for insert to authenticated
  with check (creditor_id = auth.uid() and lower(debtor_email) <> public.my_email());
drop policy if exists debts_update on public.debts;
create policy debts_update on public.debts for update to authenticated
  using (creditor_id = auth.uid() or lower(debtor_email) = public.my_email());
drop policy if exists debts_delete on public.debts;
create policy debts_delete on public.debts for delete to authenticated
  using (creditor_id = auth.uid());

-- Der Schuldner darf nur aufschieben (nie zurück), "bezahlt" melden und widersprechen.
create or replace function public.debts_guard() returns trigger language plpgsql as $$
begin
  new.creditor_id := old.creditor_id;
  if old.creditor_id = auth.uid() then
    return new;
  end if;
  if (new.creditor_name, new.debtor_email, new.debtor_name, new.debtor_phone, new.title, new.amount_cents, new.category,
      new.lent_on, new.due, new.paid_on, new.created_at)
     is distinct from
     (old.creditor_name, old.debtor_email, old.debtor_name, old.debtor_phone, old.title, old.amount_cents, old.category,
      old.lent_on, old.due, old.paid_on, old.created_at) then
    raise exception 'Nur der Gläubiger kann diesen Posten ändern';
  end if;
  if new.defer_days < old.defer_days then
    raise exception 'Ein Aufschub kann nicht zurückgenommen werden';
  end if;
  return new;
end $$;
drop trigger if exists debts_guard on public.debts;
create trigger debts_guard before update on public.debts for each row execute function public.debts_guard();

drop function if exists public.debtor_view(text);

-- Zahlungsdaten des Empfängers (PayPal.me, IBAN). Sichtbar nur für den Besitzer
-- und für Leute, die ihm laut einem Posten etwas schulden.
create table if not exists public.payment_info(
  user_id uuid primary key default auth.uid() references auth.users on delete cascade,
  paypal text check (paypal ~ '^[A-Za-z0-9]{1,40}$'),
  iban text check (iban ~ '^[A-Z]{2}[0-9]{2}[A-Z0-9]{11,30}$'),
  holder text check (char_length(holder) <= 70),
  updated_at timestamptz not null default now());
alter table public.payment_info enable row level security;
drop policy if exists pay_own on public.payment_info;
create policy pay_own on public.payment_info for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists pay_debtors on public.payment_info;
create policy pay_debtors on public.payment_info for select to authenticated
  using (exists (select 1 from public.debts d where d.creditor_id = payment_info.user_id
                 and lower(d.debtor_email) = public.my_email() and d.paid_on is null));
