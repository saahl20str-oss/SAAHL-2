-- Limit checkout to one authenticated pilot account while public checkout is closed.
alter table saahl_billing.configuration
  add column preview_user_id uuid references auth.users(id) on delete set null;

create function saahl_billing.enabled_for(p_user uuid)
returns boolean
language sql stable set search_path = ''
as $$
  select coalesce((
    select enabled or coalesce(preview_user_id = p_user, false)
    from saahl_billing.configuration where singleton
  ), false)
$$;

revoke all on function saahl_billing.enabled_for(uuid) from public, anon, authenticated;

create or replace function public.saahl_billing_enabled()
returns boolean
language sql stable security definer set search_path = ''
as $$
  select saahl_billing.enabled_for((select auth.uid()))
$$;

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
  from public.offices o
  where a.id=p_target and a.owner_id=p_user and o.id=a.office_id and o.owner_id=p_user
    and o.status='approved' and a.status='pending' and a.billing_required
    and a.archived_with_office is null and p_days>a.days
  returning a.days into saved_days;
  if not found then return jsonb_build_object('error','duration_locked'); end if;
  return jsonb_build_object('days',saved_days,'amount',saved_days*1000);
end;
$function$;

CREATE OR REPLACE FUNCTION public.saahl_billing_office_visible(p_office uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select not saahl_billing.enabled_for(null::uuid) or exists (
    select 1
    from public.offices o left join saahl_billing.orders b on b.kind='office' and b.target_id=o.id
    where o.id=p_office and (
      o.owner_id=(select auth.uid()) or public.is_saahl_admin()
      or (not o.billing_required and b.stripe_subscription_id is null)
      or (b.subscription_status='trialing' and b.trial_end>now())
      or (b.subscription_status='active' and b.access_until>now())
    )
  )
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
begin
  if not saahl_billing.enabled_for(p_user) then return jsonb_build_object('error','disabled'); end if;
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
    from public.strip_ads s join public.offices o on o.id=s.office_id
    where saahl_billing.enabled_for(p_user) and s.owner_id=p_user and o.owner_id=p_user
      and o.status='approved' and s.billing_required and s.archived_with_office is null
    order by s.created_at desc limit 50
  ) a
$function$;
