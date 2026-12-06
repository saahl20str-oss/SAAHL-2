-- Keep payment required independent from pilot/public Checkout eligibility.
-- This only affects newly submitted paid placements; existing ads retain their
-- previously recorded billing_required value and are not charged retroactively.
create or replace function saahl_billing.guard_ad()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  order_kind text := case when tg_table_name = 'strip_ads' then 'strip' else 'transfer' end;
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

  -- Preserve legacy free ads as recorded, while enforcing payment for every
  -- new paid placement and every ad already marked as billable.
  new.billing_required := old.billing_required;
  if not old.billing_required then return new; end if;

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
