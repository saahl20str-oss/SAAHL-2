begin;

alter table public.kafala_ads
  add column if not exists archived_at timestamptz,
  add column if not exists archived_by uuid references auth.users(id) on delete set null,
  add column if not exists archive_was_active boolean not null default false;

create table if not exists kafala_private.transfer_ad_archive_log (
  id bigint generated always as identity primary key,
  ad_id uuid not null,
  action text not null check (action in ('archive','restore','purge')),
  actor_id uuid references auth.users(id) on delete set null,
  billing_required boolean not null,
  payment_status text not null,
  ad_price numeric not null,
  ad_days integer not null,
  created_at timestamptz not null default now()
);
alter table kafala_private.transfer_ad_archive_log enable row level security;
revoke all on kafala_private.transfer_ad_archive_log from public,anon,authenticated;

drop policy if exists public_active_kafala_only on public.kafala_ads;
create policy public_active_kafala_only on public.kafala_ads
for select to anon,authenticated
using (
  archived_at is null and is_active and review_status='approved' and ends_at>now()
  and (not billing_required or payment_status in ('paid','refund_pending','refunded'))
);

create or replace function public.kafala_admin_archive_ad(p_id uuid,p_archive boolean)
returns text language plpgsql security definer set search_path = '' as $$
declare
  ad public.kafala_ads;
  actor uuid := auth.uid();
begin
  if actor is null or not coalesce(public.is_saahl_admin(),false) then raise insufficient_privilege; end if;
  if p_id is null or p_archive is null then raise exception 'Invalid archive request' using errcode='22023'; end if;
  select * into ad from public.kafala_ads where id=p_id for update;
  if not found then raise no_data_found; end if;
  if p_archive then
    if ad.archived_at is not null then return 'archived'; end if;
    if ad.payment_status='refund_pending' then
      raise exception 'Complete the pending refund before archiving' using errcode='22023';
    end if;
    update public.kafala_ads set archived_at=now(),archived_by=actor,
      archive_was_active=is_active,is_active=false where id=p_id;
    insert into kafala_private.transfer_ad_archive_log(ad_id,action,actor_id,billing_required,payment_status,ad_price,ad_days)
      values(p_id,'archive',actor,ad.billing_required,ad.payment_status,ad.ad_price,ad.ad_days);
    return 'archived';
  end if;
  if ad.archived_at is null then return 'not_archived'; end if;
  update public.kafala_ads set archived_at=null,archived_by=null,
    is_active=archive_was_active and review_status='approved' and ends_at>now()
      and (not billing_required or payment_status='paid'),archive_was_active=false
    where id=p_id;
  insert into kafala_private.transfer_ad_archive_log(ad_id,action,actor_id,billing_required,payment_status,ad_price,ad_days)
    values(p_id,'restore',actor,ad.billing_required,ad.payment_status,ad.ad_price,ad.ad_days);
  return 'restored';
end;
$$;

create or replace function public.kafala_admin_purge_archived_ad(p_id uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  ad public.kafala_ads;
  actor uuid := auth.uid();
begin
  if actor is null or not coalesce(public.is_saahl_admin(),false) then raise insufficient_privilege; end if;
  select * into ad from public.kafala_ads where id=p_id and archived_at is not null for update;
  if not found then raise exception 'Archive the ad before permanent deletion' using errcode='22023'; end if;
  if ad.payment_status='refund_pending' then
    raise exception 'Complete the pending refund before permanent deletion' using errcode='22023';
  end if;
  insert into kafala_private.transfer_ad_archive_log(ad_id,action,actor_id,billing_required,payment_status,ad_price,ad_days)
    values(p_id,'purge',actor,ad.billing_required,ad.payment_status,ad.ad_price,ad.ad_days);
  delete from public.kafala_ads where id=p_id;
  return found;
end;
$$;

revoke all on function public.kafala_admin_archive_ad(uuid,boolean),
  public.kafala_admin_purge_archived_ad(uuid) from public,anon,authenticated;
grant execute on function public.kafala_admin_archive_ad(uuid,boolean),
  public.kafala_admin_purge_archived_ad(uuid) to authenticated;

create or replace function public.saahl2_public_transfer_profiles_v2()
returns table(id uuid,profession text,emirate text,age integer,experience_years integer,
  monthly_salary numeric,starts_at timestamptz,ends_at timestamptz,nationality text,
  skills text[],worker_photo_url text,whatsapp_available boolean)
language sql stable security definer set search_path = '' as $$
  select a.id,a.profession,a.emirate,a.age,a.experience_years,a.monthly_salary,a.starts_at,a.ends_at,
    case when a.publish_worker_details then a.nationality end,
    case when a.publish_worker_details then a.skills end,
    case when a.publish_worker_photo and a.worker_photo_url ~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/]+={0,2}$'
      and length(a.worker_photo_url)<=700000 then a.worker_photo_url end,
    public.saahl2_transfer_whatsapp(a.id) is not null
  from public.kafala_ads a
  where a.archived_at is null and a.is_active and a.review_status='approved' and a.ends_at>now()
    and a.launch_verified_at is not null and a.age between 18 and 60
    and (not a.billing_required or a.payment_status in ('paid','refund_pending','refunded'))
  order by a.created_at desc limit 200;
$$;
revoke all on function public.saahl2_public_transfer_profiles_v2() from public,anon,authenticated;
grant execute on function public.saahl2_public_transfer_profiles_v2() to anon,authenticated;

notify pgrst,'reload schema';
commit;
