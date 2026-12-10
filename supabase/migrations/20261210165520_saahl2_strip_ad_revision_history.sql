begin;

create table if not exists public.strip_ad_revision_events (
  id uuid primary key default gen_random_uuid(),
  strip_ad_id uuid not null,
  owner_id uuid not null,
  actor_id uuid,
  actor_kind text not null check (actor_kind in ('admin','advertiser','system')),
  event_type text not null check (event_type in ('revision_requested','revision_submitted')),
  note text,
  changes jsonb not null default '{}'::jsonb check (jsonb_typeof(changes)='object'),
  created_at timestamptz not null default now()
);

create index if not exists strip_ad_revision_events_ad_time_idx
  on public.strip_ad_revision_events(strip_ad_id,created_at);
create index if not exists strip_ad_revision_events_owner_time_idx
  on public.strip_ad_revision_events(owner_id,created_at desc);

alter table public.strip_ad_revision_events enable row level security;
revoke all on public.strip_ad_revision_events from public,anon,authenticated;
grant select on public.strip_ad_revision_events to authenticated;
drop policy if exists strip_ad_revision_events_owner_admin_read on public.strip_ad_revision_events;
create policy strip_ad_revision_events_owner_admin_read
  on public.strip_ad_revision_events for select to authenticated
  using (owner_id=(select auth.uid()) or (select public.is_saahl_admin()));

create or replace function public.saahl2_admin_request_strip_changes(p_id uuid,p_note text)
returns text
language plpgsql
security definer
set search_path = ''
as $function$
declare
  changed_owner uuid;
  actor uuid := auth.uid();
begin
  if not coalesce(public.is_saahl_admin(),false) then
    raise insufficient_privilege using message='Administrator access required';
  end if;
  if p_note is null or char_length(btrim(p_note)) not between 3 and 1000 then
    raise exception 'A clear revision note is required' using errcode='22023';
  end if;
  update public.strip_ads
     set status='changes_requested',admin_note=btrim(p_note),starts_at=null,expires_at=null
   where id=p_id and placement='strip' and status='pending'
     and billing_required and payment_intent_id is not null
   returning owner_id into changed_owner;
  if changed_owner is null then return 'not_eligible'; end if;
  insert into public.strip_ad_revision_events(strip_ad_id,owner_id,actor_id,actor_kind,event_type,note)
    values(p_id,changed_owner,actor,'admin','revision_requested',btrim(p_note));
  return 'requested';
end;
$function$;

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
  changed_fields jsonb;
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
  changed_fields := jsonb_strip_nulls(jsonb_build_object(
    'advertiser_name',case when current_ad.advertiser_name is distinct from btrim(p_name) then btrim(p_name) end,
    'phone',case when current_ad.phone is distinct from p_phone then p_phone end,
    'whatsapp',case when current_ad.whatsapp is distinct from p_whatsapp then p_whatsapp end,
    'ad_topic',case when current_ad.ad_topic is distinct from btrim(p_topic) then btrim(p_topic) end,
    'ad_details',case when current_ad.ad_details is distinct from btrim(p_details)||coalesce(worker_context,'') then btrim(p_details) end
  ));
  update public.strip_ads set
    advertiser_name=btrim(p_name),phone=p_phone,whatsapp=p_whatsapp,
    ad_topic=btrim(p_topic),ad_details=btrim(p_details)||coalesce(worker_context,''),status='pending',
    revision_submitted_at=now(),starts_at=null,expires_at=null
  where id=current_ad.id;
  insert into public.strip_ad_revision_events(strip_ad_id,owner_id,actor_id,actor_kind,event_type,note,changes)
    values(current_ad.id,actor,actor,'advertiser','revision_submitted','أعاد المعلن إرسال الإعلان بعد تنفيذ ملاحظات الإدارة.',changed_fields);
  return 'resubmitted';
end;
$function$;

revoke all on function public.saahl2_admin_request_strip_changes(uuid,text) from public,anon;
grant execute on function public.saahl2_admin_request_strip_changes(uuid,text) to authenticated;
revoke all on function public.saahl2_owner_resubmit_strip_ad(uuid,text,text,text,text,text) from public,anon;
grant execute on function public.saahl2_owner_resubmit_strip_ad(uuid,text,text,text,text,text) to authenticated;

commit;
