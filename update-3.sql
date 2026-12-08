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
