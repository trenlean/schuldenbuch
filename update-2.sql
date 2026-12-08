-- Update 2: Telefonnummer für WhatsApp. Einmal im Supabase "SQL Editor" ausführen.
alter table public.debts add column if not exists debtor_phone text
  check (debtor_phone is null or debtor_phone ~ '^[0-9]{6,15}$');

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
