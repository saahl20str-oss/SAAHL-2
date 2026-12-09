-- A banner ad is paid before review, but the paid charge must still wait for
-- admin approval before its publication period starts.
create or replace function public.saahl_billing_apply_ad(
  p_id uuid, p_session text, p_payment text, p_amount integer
)
returns text
language plpgsql
security definer
set search_path = ''
as $function$
declare
  o saahl_billing.orders;
begin
  select * into o from saahl_billing.orders where id=p_id for update;
  if not found or o.kind='office' or o.amount<>p_amount or o.stripe_session_id is distinct from p_session then
    return 'mismatch';
  end if;
  if o.paid_at is not null then
    return case when o.stripe_payment_id=p_payment then 'paid' else 'mismatch' end;
  end if;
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
      update public.strip_ads a set status='pending',payment_intent_id=p_payment,
        starts_at=null,expires_at=null
      where a.id=o.target_id and a.billing_required and a.status='awaiting_payment'
        and a.archived_with_office is null
        and saahl_billing.strip_ad_eligible(a.advertiser_type,a.office_id,a.worker_id,a.owner_id);
    end if;
    if not found then raise check_violation; end if;
  exception when check_violation then
    return 'no_longer_eligible';
  end;
  return 'paid';
end;
$function$;

revoke all on function public.saahl_billing_apply_ad(uuid,text,text,integer) from public, anon, authenticated;
grant execute on function public.saahl_billing_apply_ad(uuid,text,text,integer) to service_role;
