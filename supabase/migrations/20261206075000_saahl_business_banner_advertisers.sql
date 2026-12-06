create function saahl_billing.strip_ad_eligible(p_type text,p_office uuid,p_worker uuid,p_owner uuid)
returns boolean language sql stable set search_path = '' as $$
  select p_owner is not null and (
    (p_type in ('company','business_office') and p_office is null and p_worker is null)
    or (p_type='office' and exists (
      select 1 from public.offices where id=p_office and owner_id=p_owner and status='approved'
    ))
  );
$$;
revoke all on function saahl_billing.strip_ad_eligible(text,uuid,uuid,uuid) from public,anon,authenticated;
alter policy saahl2_banner_office_insert on public.strip_ads with check (
  owner_id=(select auth.uid())
  and (
    (advertiser_type in ('company','business_office') and office_id is null and worker_id is null
      and worker_photo_url is null and placement='strip')
    or (advertiser_type='office' and exists (
      select 1 from public.offices o where o.id=strip_ads.office_id
        and o.owner_id=(select auth.uid()) and o.status='approved'
        and (strip_ads.worker_id is null or (o.phone=strip_ads.phone
          and coalesce(nullif(o.whatsapp,''),o.phone)=strip_ads.whatsapp))
    ))
  )
  and (
    (worker_id is null and phone ~ '^\+[1-9][0-9]{7,14}$'
      and (whatsapp is null or whatsapp ~ '^\+[1-9][0-9]{7,14}$')
      and char_length(btrim(advertiser_name)) between 2 and 80
      and char_length(btrim(ad_topic)) between 2 and 90
      and char_length(btrim(ad_details)) between 2 and 650)
    or (advertiser_type='office' and exists (
      select 1 from public.workers w where w.id=strip_ads.worker_id
        and w.office_id=strip_ads.office_id and w.status='available'
        and w.publication_consent_at is not null
    ))
  )
);
alter policy saahl2_banner_office_read on public.strip_ads using (
  advertiser_type='office' or owner_id=(select auth.uid()) or (select public.is_saahl_admin())
  or (advertiser_type in ('company','business_office') and owner_id is not null and billing_required)
);

CREATE OR REPLACE FUNCTION saahl_billing.guard_ad()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  order_kind text := case when tg_table_name = 'strip_ads' then 'strip' else 'transfer' end;
  paid boolean;
begin
  if tg_op = 'INSERT' then
    new.billing_required := public.saahl_billing_enabled()
      or exists (select 1 from saahl_billing.configuration where singleton and preview_user_id is not null);
    if new.billing_required and order_kind = 'strip' then
      new.amount := new.days * 10;
      new.status := 'pending';
      new.starts_at := null;
      new.expires_at := null;
      new.payment_intent_id := null;
    end if;
    return new;
  end if;

  new.billing_required := old.billing_required
    or (order_kind = 'transfer' and exists (
      select 1 from saahl_billing.configuration
      where singleton and preview_transfer_id = old.id
    ));
  if not new.billing_required then return new; end if;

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
$function$;

CREATE OR REPLACE FUNCTION public.saahl2_extend_pending_strip_ad(p_ad uuid, p_days integer)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid := auth.uid();
begin
  if actor is null or p_days is null or p_days not between 1 and 90 then
    return false;
  end if;

  update public.strip_ads a
  set days=p_days,amount=p_days*10
  where a.id=p_ad and a.owner_id=actor and saahl_billing.strip_ad_eligible(a.advertiser_type,a.office_id,a.worker_id,actor)
    and a.placement='strip'
    and a.status='pending' and a.archived_with_office is null and a.payment_intent_id is null
    and p_days>a.days;
  return found;
end;
$function$;

CREATE OR REPLACE FUNCTION public.saahl_billing_apply_ad(p_id uuid, p_session text, p_payment text, p_amount integer)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  o saahl_billing.orders;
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
      update public.strip_ads a set status='approved',payment_intent_id=p_payment,starts_at=now(),
        expires_at=now()+make_interval(days=>a.days)
      where a.id=o.target_id and a.billing_required and a.status='awaiting_payment'
        and a.archived_with_office is null and saahl_billing.strip_ad_eligible(a.advertiser_type,a.office_id,a.worker_id,a.owner_id);
    end if;
    if not found then raise check_violation; end if;
  exception when check_violation then return 'no_longer_eligible';
  end;
  return 'paid';
end;
$function$;

CREATE OR REPLACE FUNCTION public.saahl_billing_extend_strip(p_user uuid, p_target uuid, p_days integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  saved_days integer;
begin
  if not saahl_billing.enabled_for(p_user) or p_days is null or p_days not between 1 and 90 then
    return jsonb_build_object('error','invalid');
  end if;
  update public.strip_ads a set days=p_days
  where a.id=p_target and a.owner_id=p_user and saahl_billing.strip_ad_eligible(a.advertiser_type,a.office_id,a.worker_id,p_user)
    and a.status='pending' and a.billing_required
    and a.archived_with_office is null and p_days>a.days
  returning a.days into saved_days;
  if not found then return jsonb_build_object('error','duration_locked'); end if;
  return jsonb_build_object('days',saved_days,'amount',saved_days*1000);
end;
$function$;

CREATE OR REPLACE FUNCTION public.saahl_billing_order(p_kind text, p_target uuid, p_user uuid, p_number text, p_pin text, p_create boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  target uuid;
  due integer;
  order_row saahl_billing.orders;
  current_status text;
  accepted boolean;
  checkout_enabled boolean := saahl_billing.enabled_for(p_user);
  preview_transfers uuid[];
begin
  if not checkout_enabled then
    if p_kind = 'transfer' then
      select array_remove(array_append(preview_transfer_ids,preview_transfer_id),null) into preview_transfers
      from saahl_billing.configuration where singleton;
    end if;
    if coalesce(cardinality(preview_transfers),0)=0 then return jsonb_build_object('error','disabled'); end if;
  end if;
  if p_kind = 'office' then
    select id,7000,status into target,due,current_status from public.offices
    where id=p_target and owner_id=p_user;
    accepted := current_status='approved';
  elsif p_kind = 'strip' then
    select a.id,a.days*1000,a.status into target,due,current_status
    from public.strip_ads a
    where a.id=p_target and a.owner_id=p_user and saahl_billing.strip_ad_eligible(a.advertiser_type,a.office_id,a.worker_id,p_user)
      and a.billing_required and a.archived_with_office is null;
    accepted := current_status='awaiting_payment';
  elsif p_kind = 'transfer' then
    if public.kafala_manage_request(p_number,p_pin,'open') ? 'error' then
      return jsonb_build_object('error','unavailable');
    end if;
    select a.id,(a.price_snapshot->>'total')::integer*100,a.review_status,
      not a.is_active and a.starts_at is null and a.payment_status is distinct from 'paid'
        and o.requested_changes is null
        and (a.review_status='pending_review' or (a.review_status='approved'
          and a.launch_verified_at is not null and o.draft_status is distinct from 'pending'))
    into target,due,current_status,accepted
    from kafala_private.owner_access o
    join kafala_private.request_numbers n on n.creation_key=o.creation_key
    join public.kafala_ads a on a.id=o.ad_id
    where (n.number=p_number or o.request_number=p_number) and a.billing_required
      and (checkout_enabled or a.id=any(preview_transfers));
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
$function$;

CREATE OR REPLACE FUNCTION public.saahl_billing_strip_list(p_user uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at desc),'[]'::jsonb)
  from (
    select s.id,s.ad_topic,s.status,s.days,(s.days*1000) as amount,s.created_at
    from public.strip_ads s
    where saahl_billing.enabled_for(p_user) and s.owner_id=p_user and saahl_billing.strip_ad_eligible(s.advertiser_type,s.office_id,s.worker_id,p_user)
      and s.billing_required and s.archived_with_office is null
    order by s.created_at desc limit 50
  ) a
$function$;
