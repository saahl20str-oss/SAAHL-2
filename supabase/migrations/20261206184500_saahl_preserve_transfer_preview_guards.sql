-- Preserve the existing private-preview protection for already-created ads.
-- New transfer ads are covered by saahl_mandatory_ad_billing; these selected
-- records also remain billable if edited while the pilot is in progress.
create or replace function saahl_billing.guard_ad()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  order_kind text := case when tg_table_name = 'strip_ads' then 'strip' else 'transfer' end;
  preview_ids uuid[];
  paid boolean;
begin
  if tg_op = 'INSERT' then
    new.billing_required := order_kind = 'transfer'
      or (order_kind = 'strip' and new.placement = 'strip');
    if new.billing_required and order_kind = 'strip' then
      new.amount := new.days * 10;
      new.status := 'pending';
      new.starts_at := null;
      new.expires_at := null;
      new.payment_intent_id := null;
    end if;
    return new;
  end if;

  if order_kind = 'transfer' then
    select array_remove(array_append(preview_transfer_ids, preview_transfer_id), null)
      into preview_ids from saahl_billing.configuration where singleton;
  end if;
  new.billing_required := old.billing_required
    or (order_kind = 'transfer' and old.id = any(coalesce(preview_ids, '{}'::uuid[])));
  if not new.billing_required then return new; end if;

  select exists(
    select 1 from saahl_billing.orders o
    where o.kind = order_kind and o.target_id = old.id and o.paid_at is not null
  ) into paid;

  if order_kind = 'strip' then
    if old.status = 'pending' and new.status = 'pending' then
      new.amount := new.days * 10;
    else
      new.amount := old.amount;
      new.days := old.days;
    end if;
    if not paid and new.status in ('approved', 'active') then
      new.status := 'awaiting_payment';
      new.starts_at := null;
      new.expires_at := null;
    end if;
  elsif not paid and new.is_active then
    new.is_active := false;
    new.starts_at := null;
    new.ends_at := null;
  end if;
  return new;
end;
$$;
