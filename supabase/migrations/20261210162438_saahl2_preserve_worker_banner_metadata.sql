create or replace function public.saahl2_owner_resubmit_strip_ad(
  p_id uuid,p_name text,p_phone text,p_whatsapp text,p_topic text,p_details text
)
returns text
language plpgsql
security definer
set search_path = ''
as $function$
declare
  actor uuid := auth.uid();
  current_ad public.strip_ads%rowtype;
  worker_context text;
begin
  if actor is null then raise insufficient_privilege using message='Sign in is required'; end if;
  select * into current_ad from public.strip_ads
   where id=p_id and owner_id=actor and placement='strip' for update;
  if not found then return 'not_found'; end if;
  if current_ad.status<>'changes_requested' or not current_ad.billing_required
     or current_ad.payment_intent_id is null then
    return 'not_eligible';
  end if;
  if p_name is null or char_length(btrim(p_name)) not between 2 and 80
     or p_phone is null or p_phone !~ '^\+[1-9][0-9]{7,14}$'
     or (p_whatsapp is not null and p_whatsapp !~ '^\+[1-9][0-9]{7,14}$')
     or p_topic is null or char_length(btrim(p_topic)) not between 2 and 90
     or p_details is null or char_length(btrim(p_details)) not between 2 and 650 then
    raise exception 'Invalid banner ad revision data' using errcode='22023';
  end if;
  if current_ad.worker_id is not null then
    worker_context := substring(current_ad.ad_details from '(\s*\|\s*رابط العاملة:.*)$');
  end if;
  update public.strip_ads set
    advertiser_name=btrim(p_name),phone=p_phone,whatsapp=p_whatsapp,
    ad_topic=btrim(p_topic),ad_details=btrim(p_details)||coalesce(worker_context,''),status='pending',
    revision_submitted_at=now(),starts_at=null,expires_at=null
  where id=current_ad.id;
  return 'resubmitted';
end;
$function$;

revoke all on function public.saahl2_owner_resubmit_strip_ad(uuid,text,text,text,text,text) from public,anon;
grant execute on function public.saahl2_owner_resubmit_strip_ad(uuid,text,text,text,text,text) to authenticated;
