alter table saahl_billing.configuration add column preview_transfer_ids uuid[] not null default '{}';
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
    from public.strip_ads a join public.offices o on o.id=a.office_id
    where a.id=p_target and a.owner_id=p_user and o.owner_id=p_user
      and o.status='approved' and a.billing_required and a.archived_with_office is null;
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
