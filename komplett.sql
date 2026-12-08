-- Schuldenbuch: KOMPLETTES Datenbank-Setup (Stand 2026-12-08).
-- Alles in einem. Kann gefahrlos mehrfach ausgeführt werden, vorhandene Daten bleiben erhalten.
-- Supabase → SQL Editor → New query → alles einfügen → Run. Hier gehört NUR dieser SQL-Code hinein.


-- ===== schema.sql =====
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

-- ===== update-3.sql =====
-- Update 3: PIN pro Konto. Einmal im Supabase "SQL Editor" ausführen.
create extension if not exists pgcrypto with schema extensions;

create table if not exists public.user_pins(
  user_id uuid primary key references auth.users on delete cascade,
  pin_hash text not null,
  fails integer not null default 0,
  updated_at timestamptz not null default now());
alter table public.user_pins enable row level security;
-- keine Policies: niemand liest die Tabelle direkt, nur über die Funktionen unten
revoke all on public.user_pins from anon, authenticated;

-- wurde in den letzten 10 Minuten per E-Mail-Code bestätigt?
create or replace function public.recent_email_code() returns boolean language sql stable as $$
  select exists (select 1 from jsonb_array_elements(coalesce(auth.jwt()->'amr','[]'::jsonb)) a
    where a->>'method' in ('otp','magiclink','email/signup')
      and (a->>'timestamp')::bigint > extract(epoch from now())::bigint - 600)
$$;

create or replace function public.has_pin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.user_pins where user_id = auth.uid())
$$;

create or replace function public.set_pin(p_pin text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if auth.uid() is null then raise exception 'Nicht angemeldet'; end if;
  if p_pin !~ '^[0-9]{6}$' then raise exception 'PIN muss 6 Ziffern haben'; end if;
  if exists (select 1 from public.user_pins where user_id = auth.uid()) and not public.recent_email_code() then
    raise exception 'PIN ändern geht nur nach Bestätigung per E-Mail-Code';
  end if;
  insert into public.user_pins(user_id, pin_hash, fails, updated_at)
    values (auth.uid(), crypt(p_pin, gen_salt('bf', 8)), 0, now())
  on conflict (user_id) do update set pin_hash = excluded.pin_hash, fails = 0, updated_at = now();
end $$;

-- 'ok', 'wrong:<übrige Versuche>', 'locked' oder 'none'
create or replace function public.check_pin(p_pin text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare r public.user_pins;
begin
  select * into r from public.user_pins where user_id = auth.uid() for update;
  if not found then return 'none'; end if;
  if r.fails >= 5 then return 'locked'; end if;
  if r.pin_hash = crypt(coalesce(p_pin,''), r.pin_hash) then
    update public.user_pins set fails = 0 where user_id = auth.uid();
    return 'ok';
  end if;
  update public.user_pins set fails = fails + 1 where user_id = auth.uid();
  if r.fails + 1 >= 5 then return 'locked'; end if;
  return 'wrong:' || (5 - r.fails - 1);
end $$;

revoke all on function public.has_pin(), public.set_pin(text), public.check_pin(text) from public, anon;
grant execute on function public.has_pin(), public.set_pin(text), public.check_pin(text) to authenticated;

-- ===== update-4.sql =====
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

-- ===== update-5.sql =====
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

-- ===== update-6.sql =====
-- Update 6: Push-Benachrichtigungen.
create table if not exists public.push_subs(
  endpoint text primary key,
  user_id uuid not null references auth.users on delete cascade,
  p256dh text not null,
  auth text not null,
  lang text not null default 'de' check (lang in ('de','en')),
  created_at timestamptz not null default now());
create index if not exists push_subs_user on public.push_subs(user_id);
alter table public.push_subs enable row level security;
revoke all on public.push_subs from anon, authenticated;

create or replace function public.save_push(p_endpoint text, p_p256dh text, p_auth text, p_lang text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Nicht angemeldet'; end if;
  if p_endpoint !~ '^https://' then raise exception 'Ungültig'; end if;
  insert into public.push_subs(endpoint, user_id, p256dh, auth, lang)
    values (p_endpoint, auth.uid(), p_p256dh, p_auth, case when p_lang = 'en' then 'en' else 'de' end)
  on conflict (endpoint) do update set user_id = auth.uid(), p256dh = excluded.p256dh, auth = excluded.auth, lang = excluded.lang;
end $$;
create or replace function public.drop_push(p_endpoint text) returns void
language sql security definer set search_path = public as $$
  delete from public.push_subs where endpoint = p_endpoint and user_id = auth.uid()
$$;
revoke all on function public.save_push(text,text,text,text), public.drop_push(text) from public, anon;
grant execute on function public.save_push(text,text,text,text), public.drop_push(text) to authenticated;

alter table public.messages add column if not exists pushed_at timestamptz;
