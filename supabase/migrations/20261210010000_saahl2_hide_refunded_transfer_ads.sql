begin;

-- A refunded transfer ad must never be visible to visitors after the refund.
drop policy if exists public_active_kafala_only on public.kafala_ads;
create policy public_active_kafala_only on public.kafala_ads
for select to anon,authenticated
using (
  archived_at is null and is_active and review_status='approved' and ends_at>now()
  and (not billing_required or payment_status='paid')
);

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
    and (not a.billing_required or a.payment_status='paid')
  order by a.created_at desc limit 200;
$$;
revoke all on function public.saahl2_public_transfer_profiles_v2() from public,anon,authenticated;
grant execute on function public.saahl2_public_transfer_profiles_v2() to anon,authenticated;

notify pgrst,'reload schema';
commit;
