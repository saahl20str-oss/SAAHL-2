begin;

-- A transfer ad is not reviewable or visible to administrators until payment settles.
-- Keep unpaid rows intact so the owner can resume Checkout and track the same request.
drop policy if exists admin_review_kafala_read on public.kafala_ads;
create policy admin_review_kafala_read on public.kafala_ads
for select to authenticated
using (
  public.is_saahl_admin()
  and (not billing_required or payment_status in ('paid','refund_pending','refunded'))
);

drop policy if exists public_active_kafala_only on public.kafala_ads;
create policy public_active_kafala_only on public.kafala_ads
for select to anon, authenticated
using (
  is_active and review_status='approved' and ends_at>now()
  and (not billing_required or payment_status in ('paid','refund_pending','refunded'))
);

create or replace function public.saahl2_admin_transfers()
returns setof public.kafala_ads
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_saahl_admin() then raise insufficient_privilege; end if;
  return query
    select * from public.kafala_ads
    where not billing_required or payment_status in ('paid','refund_pending','refunded')
    order by created_at desc;
end;
$$;

create or replace function public.kafala_pending_edits()
returns table(ad_id uuid, revision uuid, draft jsonb)
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_saahl_admin() then raise exception 'Unauthorized'; end if;
  return query
    select o.ad_id,o.revision,o.draft
    from kafala_private.owner_access o
    join public.kafala_ads a on a.id=o.ad_id
    where o.draft_status='pending'
      and (not a.billing_required or a.payment_status in ('paid','refund_pending','refunded'));
end;
$$;

create or replace function public.saahl2_transfer_requested_changes()
returns table(ad_id uuid, note text)
language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null or not coalesce(public.is_saahl_admin(),false) then raise insufficient_privilege; end if;
  return query
    select o.ad_id,o.requested_changes
    from kafala_private.owner_access o
    join public.kafala_ads a on a.id=o.ad_id
    where o.requested_changes is not null
      and (not a.billing_required or a.payment_status in ('paid','refund_pending','refunded'));
end;
$$;

create or replace function public.saahl2_request_transfer_changes(p_id uuid,p_note text,p_revision uuid default null)
returns void language plpgsql security definer set search_path = '' as $$
declare
  owner_row kafala_private.owner_access;
  ad public.kafala_ads;
  note text := nullif(btrim(p_note),'');
begin
  if auth.uid() is null or not coalesce(public.is_saahl_admin(),false) then raise insufficient_privilege; end if;
  if note is null or char_length(note)>600 then raise exception 'Enter a correction note' using errcode='22023'; end if;
  select * into owner_row from kafala_private.owner_access where ad_id=p_id for update;
  if not found then raise exception 'Transfer cannot be returned' using errcode='22023'; end if;
  select * into ad from public.kafala_ads where id=p_id for update;
  if not found
    or (ad.billing_required and ad.payment_status is distinct from 'paid')
    or (ad.review_status is distinct from 'pending_review' and owner_row.draft_status is distinct from 'pending')
    or (owner_row.draft_status='pending' and owner_row.revision is distinct from p_revision)
    or (owner_row.draft_status is distinct from 'pending' and p_revision is not null) then
    raise exception 'Transfer changed or payment is not confirmed' using errcode='22023';
  end if;
  update kafala_private.owner_access set requested_changes=note,revision=gen_random_uuid() where ad_id=p_id;
end;
$$;

create or replace function public.review_kafala_ad(p_id uuid,p_action text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  o kafala_private.owner_access;
begin
  if not public.is_saahl_admin() then raise exception 'Unauthorized'; end if;
  select * into o from kafala_private.owner_access where ad_id=p_id for update;
  if exists (select 1 from public.kafala_ads where id=p_id and billing_required and payment_status is distinct from 'paid') then
    raise exception 'Payment required before review' using errcode='22023';
  end if;
  if p_action='approve' and o.requested_changes is not null then raise exception 'Wait for the advertiser to resubmit' using errcode='22023'; end if;
  if p_action in ('approve','reject') and o.draft_status='pending' then raise exception 'Review the pending edit first'; end if;
  if p_action='approve' then
    update public.kafala_ads set review_status='approved',is_active=true,starts_at=now(),
      ends_at=now()+make_interval(days=>greatest(1,ad_days))
    where id=p_id and review_status in ('pending_review','rejected')
      and (not billing_required or payment_status='paid');
  elsif p_action='reject' then
    update public.kafala_ads set review_status='rejected',is_active=false,
      payment_status=case when billing_required and review_status='pending_review' and payment_status='paid'
        then 'refund_pending' else payment_status end
    where id=p_id;
    update kafala_private.owner_access set requested_changes=null where ad_id=p_id;
  elsif p_action='stop' then
    update public.kafala_ads set is_active=false where id=p_id;
  elsif p_action='resume' then
    update public.kafala_ads set is_active=true where id=p_id and review_status='approved' and ends_at>now()
      and (not billing_required or payment_status='paid');
  else raise exception 'Invalid action'; end if;
end;
$$;

create or replace function public.kafala_review_edit(p_id uuid,p_revision uuid,p_approve boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare
  o kafala_private.owner_access;
  a public.kafala_ads;
  actor uuid := auth.uid();
begin
  if actor is null or not coalesce(public.is_saahl_admin(),false) then raise insufficient_privilege; end if;
  select * into strict a from public.kafala_ads where id=p_id for update;
  if a.billing_required and a.payment_status is distinct from 'paid' then
    raise exception 'Payment required before review' using errcode='22023';
  end if;
  select * into o from kafala_private.owner_access where ad_id=p_id for update;
  if not found or o.draft_status is distinct from 'pending' or o.revision is distinct from p_revision or p_approve is null then
    raise exception 'The edit has changed. Reload before reviewing.';
  end if;
  if p_approve and o.requested_changes is not null then
    raise exception 'Wait for the advertiser to resubmit' using errcode='22023';
  end if;
  if not p_approve then
    update kafala_private.owner_access set draft_status='rejected',revision=gen_random_uuid() where ad_id=p_id;
    return;
  end if;
  if a.launch_declarations_at is null and a.launch_verified_at is null then
    raise exception 'Valid transfer declarations required' using errcode='23514';
  end if;
  perform kafala_private.apply_fields(p_id,kafala_private.validated(o.draft));
  update kafala_private.owner_access set draft=null,draft_status=null,revision=gen_random_uuid() where ad_id=p_id;
  update public.kafala_ads set launch_verified_at=now(),launch_verified_by=actor,
    launch_evidence_ref=coalesce(a.launch_evidence_ref,'advertiser-declarations:'||p_id::text)
  where id=p_id;
  if a.review_status in ('pending_review','rejected') then
    perform public.review_kafala_ad(p_id,'approve');
  elsif a.review_status='approved' and a.is_active and a.ends_at>now() then
    update public.kafala_ads set is_active=true where id=p_id and (not billing_required or payment_status='paid');
  end if;
end;
$$;

commit;
