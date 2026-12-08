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
