create schema if not exists saahl_billing;
revoke all on schema saahl_billing from public, anon, authenticated;

create table saahl_billing.configuration (
  singleton boolean primary key default true check (singleton),
  enabled boolean not null default false
);
insert into saahl_billing.configuration default values;

create table saahl_billing.orders (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('office','strip','transfer')),
  target_id uuid not null,
  amount integer not null check (amount > 0),
  attempt uuid not null default gen_random_uuid(),
  attempt_started_at timestamptz not null default date_trunc('second', now()),
  stripe_session_id text unique,
  stripe_payment_id text unique,
  paid_at timestamptz,
  stripe_customer_id text unique,
  stripe_subscription_id text unique,
  subscription_status text,
  subscription_event_created bigint,
  trial_used boolean not null default false,
  trial_end timestamptz,
  access_until timestamptz,
  unique (kind, target_id)
);

create function public.saahl_billing_enabled()
returns boolean
language sql stable security definer set search_path = ''
as $$ select enabled from saahl_billing.configuration where singleton $$;

revoke all on function public.saahl_billing_enabled() from public, anon, authenticated;
grant execute on function public.saahl_billing_enabled() to anon, authenticated, service_role;

alter table public.strip_ads add column billing_required boolean not null default false;
alter table public.kafala_ads add column billing_required boolean not null default false;
alter table public.strip_ads drop constraint strip_ads_status_check;
alter table public.strip_ads add constraint strip_ads_status_check
  check (status in ('pending','approved','active','rejected','expired','awaiting_payment'));
alter table public.strip_ads drop constraint strip_ads_days_check;
alter table public.strip_ads add constraint strip_ads_days_check check (days between 1 and 90);

-- Paid office and transfer ads stay unpublished after review until Stripe confirms payment.
create function saahl_billing.guard_ad()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  order_kind text := case when tg_table_name = 'strip_ads' then 'strip' else 'transfer' end;
  paid boolean;
begin
  if tg_op = 'INSERT' then
    new.billing_required := public.saahl_billing_enabled();
    if new.billing_required and order_kind = 'strip' then
      new.amount := new.days * 10;
      new.status := 'pending';
      new.starts_at := null;
      new.expires_at := null;
      new.payment_intent_id := null;
    end if;
    return new;
  end if;

  new.billing_required := old.billing_required;
  if not old.billing_required then return new; end if;

  select exists(select 1 from saahl_billing.orders o where o.kind=order_kind and o.target_id=old.id and o.paid_at is not null) into paid;
  if order_kind = 'strip' then
    if old.status = 'pending' and new.status = 'pending' then
      new.amount := new.days * 10;
    else
      new.amount := old.amount;
      new.days := old.days;
    end if;
    if not paid and new.status in ('approved','active') then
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

create trigger saahl_billing_strip before insert or update on public.strip_ads
for each row execute function saahl_billing.guard_ad();
create trigger saahl_billing_transfer before insert or update on public.kafala_ads
for each row execute function saahl_billing.guard_ad();

-- Ownership comes from an authenticated account or the existing, rate-limited transfer PIN flow.
create function public.saahl_billing_order(
  p_kind text,p_target uuid,p_user uuid,p_number text,p_pin text,p_create boolean default false
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  target uuid;
  due integer;
  order_row saahl_billing.orders;
  current_status text;
  accepted boolean;
begin
  if not public.saahl_billing_enabled() then return jsonb_build_object('error','disabled'); end if;
  if p_kind = 'office' then
    select id,7000,status into target,due,current_status from public.offices
    where id=p_target and owner_id=p_user;
    accepted := current_status='approved';
  elsif p_kind = 'strip' then
    select a.id,a.days*1000,a.status into target,due,current_status
    from public.strip_ads a join public.offices o on o.id=a.office_id
    where a.id=p_target and a.owner_id=p_user and o.owner_id=p_user
      and o.status='approved' and a.billing_required and a.archived_with_office is null;
    accepted := current_status='awaiting_payment';
  elsif p_kind = 'transfer' then
    if public.kafala_manage_request(p_number,p_pin,'open') ? 'error' then
      return jsonb_build_object('error','unavailable');
    end if;
    select a.id,(a.price_snapshot->>'total')::integer*100,a.review_status,
      a.review_status='approved' and not a.is_active and a.starts_at is null
        and a.launch_verified_at is not null and o.draft_status is distinct from 'pending'
    into target,due,current_status,accepted
    from kafala_private.owner_access o
    join kafala_private.request_numbers n on n.creation_key=o.creation_key
    join public.kafala_ads a on a.id=o.ad_id
    where (n.number=p_number or o.request_number=p_number) and a.billing_required;
  end if;
  if target is null or due is null then return jsonb_build_object('error','unavailable'); end if;
  if p_create and accepted then
    insert into saahl_billing.orders(kind,target_id,amount) values(p_kind,target,due)
    on conflict(kind,target_id) do nothing;
  end if;
  select * into order_row from saahl_billing.orders where kind=p_kind and target_id=target;
  return jsonb_build_object('order',to_jsonb(order_row),'amount',due,'can_checkout',coalesce(accepted,false),
    'review_status',current_status);
end;
$$;

create function public.saahl_billing_private_order(p_id uuid)
returns jsonb language sql stable security definer set search_path = ''
as $$ select to_jsonb(o) from saahl_billing.orders o where id=p_id $$;

create function public.saahl_billing_rotate(p_id uuid,p_attempt uuid)
returns jsonb language sql security definer set search_path = ''
as $$
  update saahl_billing.orders set attempt=gen_random_uuid(),attempt_started_at=date_trunc('second',now()),stripe_session_id=null
  where id=p_id and attempt=p_attempt and paid_at is null
    and (kind<>'office' or subscription_status is null or subscription_status in ('canceled','incomplete_expired'))
  returning to_jsonb(orders)
$$;

create function public.saahl_billing_bind(p_id uuid,p_attempt uuid,p_session text,p_customer text)
returns boolean language plpgsql security definer set search_path = ''
as $$
begin
  update saahl_billing.orders set stripe_session_id=p_session,
     stripe_customer_id=coalesce(stripe_customer_id,p_customer)
  where id=p_id and attempt=p_attempt and (stripe_session_id is null or stripe_session_id=p_session)
    and (stripe_customer_id is null or p_customer is null or stripe_customer_id=p_customer);
  return found;
end;
$$;

create function public.saahl_billing_apply_ad(p_id uuid,p_session text,p_payment text,p_amount integer)
returns text language plpgsql security definer set search_path = ''
as $$
declare
  o saahl_billing.orders;
begin
  select * into o from saahl_billing.orders where id=p_id for update;
  if not found or o.kind='office' or o.amount<>p_amount or o.stripe_session_id is distinct from p_session then return 'mismatch'; end if;
  if o.paid_at is not null then return case when o.stripe_payment_id=p_payment then 'paid' else 'mismatch' end; end if;
  begin
    update saahl_billing.orders set paid_at=now(),stripe_payment_id=p_payment where id=o.id;
    if o.kind='transfer' then
      update public.kafala_ads a set payment_status='paid',stripe_session_id=p_session,is_active=true,starts_at=now(),
        ends_at=now()+make_interval(days=>a.ad_days)
      where a.id=o.target_id and a.billing_required and a.review_status='approved'
        and a.launch_verified_at is not null and not a.is_active and a.starts_at is null
        and not exists(select 1 from kafala_private.owner_access oa where oa.ad_id=a.id and oa.draft_status='pending');
    else
      update public.strip_ads a set status='approved',payment_intent_id=p_payment,starts_at=now(),
        expires_at=now()+make_interval(days=>a.days)
      where a.id=o.target_id and a.billing_required and a.status='awaiting_payment'
        and a.archived_with_office is null and exists(select 1 from public.offices ofc where ofc.id=a.office_id and ofc.status='approved');
    end if;
    if not found then raise check_violation; end if;
  exception when check_violation then return 'no_longer_eligible';
  end;
  return 'paid';
end;
$$;

create function public.saahl_billing_apply_subscription(
  p_id uuid,p_session text,p_customer text,p_subscription text,p_status text,p_trial_end timestamptz,
  p_access_until timestamptz,p_event_created bigint
)
returns boolean language plpgsql security definer set search_path = ''
as $$
begin
  update saahl_billing.orders set stripe_customer_id=p_customer,stripe_subscription_id=p_subscription,
    subscription_status=p_status,trial_used=trial_used or p_trial_end is not null,
    trial_end=coalesce(p_trial_end,trial_end),access_until=p_access_until,
    subscription_event_created=p_event_created
  where id=p_id and kind='office' and stripe_customer_id=p_customer
    and (stripe_subscription_id=p_subscription or (p_session is not null and stripe_session_id=p_session
      and (stripe_subscription_id is null or subscription_status in ('canceled','incomplete_expired'))))
    and (subscription_event_created is null or p_event_created>=subscription_event_created);
  return found;
end;
$$;

revoke all on function public.saahl_billing_order(text,uuid,uuid,text,text,boolean),
  public.saahl_billing_private_order(uuid),public.saahl_billing_rotate(uuid,uuid),
  public.saahl_billing_bind(uuid,uuid,text,text),public.saahl_billing_apply_ad(uuid,text,text,integer),
  public.saahl_billing_apply_subscription(uuid,text,text,text,text,timestamptz,timestamptz,bigint)
  from public,anon,authenticated;
grant execute on function public.saahl_billing_order(text,uuid,uuid,text,text,boolean),
  public.saahl_billing_private_order(uuid),public.saahl_billing_rotate(uuid,uuid),
  public.saahl_billing_bind(uuid,uuid,text,text),public.saahl_billing_apply_ad(uuid,text,text,integer),
  public.saahl_billing_apply_subscription(uuid,text,text,text,text,timestamptz,timestamptz,bigint)
  to service_role;

create function public.saahl_billing_strip_list(p_user uuid)
returns jsonb language sql stable security definer set search_path = ''
as $$
  select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at desc),'[]'::jsonb)
  from (
    select s.id,s.ad_topic,s.status,s.days,(s.days*1000) as amount,s.created_at
    from public.strip_ads s join public.offices o on o.id=s.office_id
    where public.saahl_billing_enabled() and s.owner_id=p_user and o.owner_id=p_user
      and o.status='approved' and s.billing_required and s.archived_with_office is null
    order by s.created_at desc limit 50
  ) a
$$;

revoke all on function public.saahl_billing_strip_list(uuid) from public,anon,authenticated;
grant execute on function public.saahl_billing_strip_list(uuid) to service_role;

alter table public.offices add column billing_required boolean not null default false;

create function saahl_billing.mark_new_office()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  new.billing_required := case when tg_op='INSERT' then public.saahl_billing_enabled() else old.billing_required end;
  return new;
end;
$$;
create trigger saahl_billing_new_office before insert or update of billing_required on public.offices
for each row execute function saahl_billing.mark_new_office();

create function public.saahl_billing_office_visible(p_office uuid)
returns boolean language sql stable security definer set search_path = ''
as $$
  select not public.saahl_billing_enabled() or exists (
    select 1
    from public.offices o left join saahl_billing.orders b on b.kind='office' and b.target_id=o.id
    where o.id=p_office and (
      o.owner_id=(select auth.uid()) or public.is_saahl_admin()
      or (not o.billing_required and b.stripe_subscription_id is null)
      or (b.subscription_status='trialing' and b.trial_end>now())
      or (b.subscription_status='active' and b.access_until>now())
    )
  )
$$;
revoke all on function public.saahl_billing_office_visible(uuid) from public,anon,authenticated;
grant execute on function public.saahl_billing_office_visible(uuid) to anon,authenticated;

create policy saahl_billing_office_access on public.offices as restrictive for select
to anon,authenticated using (public.saahl_billing_office_visible(id));
create policy saahl_billing_workers_access on public.workers as restrictive for select
to anon,authenticated using (public.saahl_billing_office_visible(office_id));
create policy saahl_billing_strip_access on public.strip_ads as restrictive for select
to anon,authenticated using (
  (office_id is null or public.saahl_billing_office_visible(office_id))
  and (not billing_required or owner_id=(select auth.uid()) or public.is_saahl_admin()
       or (status in ('approved','active') and starts_at<=now() and expires_at>now()))
);

-- Serialize edits with approval through the ad row. The owner may only extend pending ads.
create function public.saahl_billing_extend_strip(p_user uuid,p_target uuid,p_days integer)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  saved_days integer;
begin
  if not public.saahl_billing_enabled() or p_days is null or p_days not between 1 and 90 then
    return jsonb_build_object('error','invalid');
  end if;
  update public.strip_ads a set days=p_days
  from public.offices o
  where a.id=p_target and a.owner_id=p_user and o.id=a.office_id and o.owner_id=p_user
    and o.status='approved' and a.status='pending' and a.billing_required
    and a.archived_with_office is null and p_days>a.days
  returning a.days into saved_days;
  if not found then return jsonb_build_object('error','duration_locked'); end if;
  return jsonb_build_object('days',saved_days,'amount',saved_days*1000);
end;
$$;

revoke all on function public.saahl_billing_extend_strip(uuid,uuid,integer) from public,anon,authenticated;
grant execute on function public.saahl_billing_extend_strip(uuid,uuid,integer) to service_role;
