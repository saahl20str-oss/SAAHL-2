begin;

-- Billable top-strip ads are private checkout requests until Stripe confirms payment.
create policy strip_ads_paid_admin_gate on public.strip_ads
  as restrictive for select to anon,authenticated
  using (
    case when public.is_saahl_admin() then (not billing_required or payment_intent_id is not null)
    else owner_id=(select auth.uid()) or (
      (not billing_required or payment_intent_id is not null)
      and status in ('approved','active') and starts_at<=now() and expires_at>now()
    ) end
  );

drop policy if exists strip_ads_guest_submit on public.strip_ads;
drop policy if exists strip_ads_submit on public.strip_ads;
create policy strip_ads_submit on public.strip_ads
  for insert to authenticated
  with check (owner_id=auth.uid() and placement='strip' and billing_required
    and status='awaiting_payment' and payment_intent_id is null);

create or replace function saahl_billing.guard_ad()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  order_kind text := case when tg_table_name='strip_ads' then 'strip' else 'transfer' end;
  preview_ids uuid[];
  paid boolean;
  order_exists boolean;
begin
  if tg_op='INSERT' then
    if order_kind='transfer' then
      new.billing_required := true;
    else
      new.billing_required := new.placement='strip';
    end if;
    if new.billing_required and order_kind='strip' then
      if new.days is null or new.days not between 1 and 90 then
        raise exception 'Select an advertising duration between 1 and 90 days' using errcode='22023';
      end if;
      new.amount := new.days*10;
      new.status := 'awaiting_payment';
      new.starts_at := null;
      new.expires_at := null;
      new.payment_intent_id := null;
    end if;
    return new;
  end if;

  if order_kind='transfer' then
    select array_remove(array_append(preview_transfer_ids,preview_transfer_id),null)
      into preview_ids from saahl_billing.configuration where singleton;
  end if;
  new.billing_required := old.billing_required
    or (order_kind='transfer' and old.id=any(coalesce(preview_ids,'{}'::uuid[])));
  if not new.billing_required then return new; end if;

  select exists(select 1 from saahl_billing.orders o
    where o.kind=order_kind and o.target_id=old.id and o.paid_at is not null) into paid;

  if order_kind='strip' then
    if not paid then
      select exists(select 1 from saahl_billing.orders o
        where o.kind='strip' and o.target_id=old.id) into order_exists;
      if old.status='awaiting_payment' and new.status='awaiting_payment' and not order_exists then
        if new.days is null or new.days not between 1 and 90 then
          raise exception 'Select an advertising duration between 1 and 90 days' using errcode='22023';
        end if;
        new.amount := new.days*10;
      else
        new.amount := old.amount;
        new.days := old.days;
      end if;
      new.status := 'awaiting_payment';
      new.payment_intent_id := old.payment_intent_id;
      new.starts_at := null;
      new.expires_at := null;
    else
      new.amount := old.amount;
      new.days := old.days;
      if old.payment_intent_id is not null then new.payment_intent_id := old.payment_intent_id; end if;
    end if;
  elsif not paid and new.is_active then
    new.is_active := false;
    new.starts_at := null;
    new.ends_at := null;
  end if;
  return new;
end;
$$;

create or replace function public.saahl_billing_extend_strip(p_user uuid,p_target uuid,p_days integer)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare saved_days integer;
begin
  if not saahl_billing.enabled_for(p_user) or p_days is null or p_days not between 1 and 90 then
    return jsonb_build_object('error','invalid');
  end if;
  update public.strip_ads a set days=p_days
  where a.id=p_target and a.owner_id=p_user
    and saahl_billing.strip_ad_eligible(a.advertiser_type,a.office_id,a.worker_id,p_user)
    and a.status='awaiting_payment' and a.billing_required and a.payment_intent_id is null
    and a.archived_with_office is null and p_days>a.days
    and not exists(select 1 from saahl_billing.orders o where o.kind='strip' and o.target_id=a.id)
  returning a.days into saved_days;
  if not found then return jsonb_build_object('error','duration_locked'); end if;
  return jsonb_build_object('days',saved_days,'amount',saved_days*1000);
end;
$$;

create or replace function public.saahl_billing_apply_ad(p_id uuid,p_session text,p_payment text,p_amount integer)
returns text language plpgsql security definer set search_path = '' as $$
declare o saahl_billing.orders;
begin
  select * into o from saahl_billing.orders where id=p_id for update;
  if not found or o.kind='office' or o.amount<>p_amount or o.stripe_session_id is distinct from p_session then return 'mismatch'; end if;
  if o.paid_at is not null then return case when o.stripe_payment_id=p_payment then 'paid' else 'mismatch' end; end if;
  begin
    update saahl_billing.orders set paid_at=now(),stripe_payment_id=p_payment where id=o.id;
    if o.kind='transfer' then
      update public.kafala_ads a set payment_status='paid',stripe_session_id=p_session,
        is_active=a.review_status='approved',
        starts_at=case when a.review_status='approved' then now() end,
        ends_at=case when a.review_status='approved' then now()+make_interval(days=>a.ad_days) end
      where a.id=o.target_id and a.billing_required and not a.is_active and a.starts_at is null
        and (a.review_status='pending_review'
          or (a.review_status='approved' and a.launch_verified_at is not null
            and not exists(select 1 from kafala_private.owner_access oa where oa.ad_id=a.id and oa.draft_status='pending')));
    else
      update public.strip_ads a set status='pending',payment_intent_id=p_payment,starts_at=null,expires_at=null
      where a.id=o.target_id and a.billing_required and a.status='awaiting_payment'
        and a.payment_intent_id is null and a.archived_with_office is null
        and saahl_billing.strip_ad_eligible(a.advertiser_type,a.office_id,a.worker_id,a.owner_id);
    end if;
    if not found then raise check_violation; end if;
  exception when check_violation then return 'no_longer_eligible';
  end;
  return 'paid';
end;
$$;

commit;
