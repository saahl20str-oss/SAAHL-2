alter table public.strip_ads
  drop constraint strip_ads_days_check,
  add constraint strip_ads_days_check check (days between 1 and 90);

create function public.saahl2_extend_pending_strip_ad(p_ad uuid,p_days integer)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := auth.uid();
begin
  if actor is null or p_days is null or p_days not between 1 and 90 then
    return false;
  end if;

  update public.strip_ads a
  set days=p_days,amount=p_days*10
  from public.offices o
  where a.id=p_ad and a.owner_id=actor and a.office_id=o.id and o.owner_id=actor
    and o.status='approved' and a.placement='strip' and a.advertiser_type='office'
    and a.status='pending' and a.archived_with_office is null and a.payment_intent_id is null
    and p_days>a.days;
  return found;
end;
$$;

revoke all on function public.saahl2_extend_pending_strip_ad(uuid,integer) from public,anon,authenticated;
grant execute on function public.saahl2_extend_pending_strip_ad(uuid,integer) to authenticated;
