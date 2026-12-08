-- Schuldenbuch: einmal im Supabase "SQL Editor" ausführen
create table if not exists public.friends(
  id uuid primary key default gen_random_uuid(),
  owner uuid not null default auth.uid() references auth.users on delete cascade,
  name text not null check (char_length(name) between 1 and 80),
  token text not null unique default replace(gen_random_uuid()::text,'-',''),
  created_at timestamptz not null default now());

create table if not exists public.debts(
  id uuid primary key default gen_random_uuid(),
  owner uuid not null default auth.uid() references auth.users on delete cascade,
  friend_id uuid not null references public.friends on delete cascade,
  title text not null check (char_length(title) between 1 and 120),
  amount_cents integer not null check (amount_cents > 0),
  category text not null default 'none' check (category in ('ff','none')),
  lent_on date not null default current_date,
  due date not null,
  defer_days integer not null default 0 check (defer_days between 0 and 30),
  paid_on date,
  created_at timestamptz not null default now());

alter table public.friends enable row level security;
alter table public.debts enable row level security;

drop policy if exists own_friends on public.friends;
create policy own_friends on public.friends for all to authenticated
  using (owner = auth.uid()) with check (owner = auth.uid());
drop policy if exists own_debts on public.debts;
create policy own_debts on public.debts for all to authenticated
  using (owner = auth.uid())
  with check (owner = auth.uid() and exists (select 1 from public.friends f where f.id = friend_id and f.owner = auth.uid()));

-- Freundes-Ansicht: gibt nur die Posten zur passenden geheimen Kennung zurück
create or replace function public.debtor_view(p_token text) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('name', f.name, 'debts', coalesce((
    select json_agg(json_build_object('title', d.title, 'amount', d.amount_cents, 'category', d.category,
      'date', d.lent_on, 'due', d.due, 'deferDays', d.defer_days, 'paidAt', d.paid_on) order by d.due)
    from public.debts d where d.friend_id = f.id), '[]'::json))
  from public.friends f where length(p_token) = 32 and f.token = p_token;
$$;
revoke all on function public.debtor_view(text) from public;
grant execute on function public.debtor_view(text) to anon, authenticated;
