alter table kafala_private.owner_access
  add column requested_changes text check (char_length(requested_changes) between 1 and 600);

create function public.saahl2_request_transfer_changes(p_id uuid, p_note text, p_revision uuid default null)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  owner_row kafala_private.owner_access;
  ad public.kafala_ads;
  note text := nullif(btrim(p_note), '');
begin
  if auth.uid() is null or not coalesce(public.is_saahl_admin(),false) then raise insufficient_privilege; end if;
  if note is null or char_length(note) > 600 then raise exception 'Enter a correction note' using errcode='22023'; end if;
  select * into owner_row from kafala_private.owner_access where ad_id=p_id for update;
  if not found then raise exception 'Transfer cannot be returned' using errcode='22023'; end if;
  select * into ad from public.kafala_ads where id=p_id for update;
  if not found or (ad.review_status is distinct from 'pending_review' and owner_row.draft_status is distinct from 'pending')
    or (owner_row.draft_status='pending' and owner_row.revision is distinct from p_revision)
    or (owner_row.draft_status is distinct from 'pending' and p_revision is not null) then
    raise exception 'Transfer changed before the decision' using errcode='22023';
  end if;
  update kafala_private.owner_access set requested_changes=note, revision=gen_random_uuid() where ad_id=p_id;
end
$$;

create function public.saahl2_transfer_requested_changes()
returns table(ad_id uuid, note text)
language plpgsql stable security definer set search_path = ''
as $$
begin
  if auth.uid() is null or not coalesce(public.is_saahl_admin(),false) then raise insufficient_privilege; end if;
  return query select o.ad_id,o.requested_changes from kafala_private.owner_access o where o.requested_changes is not null;
end
$$;

revoke all on function public.saahl2_request_transfer_changes(uuid,text,uuid) from public,anon,authenticated;
revoke all on function public.saahl2_transfer_requested_changes() from public,anon,authenticated;
grant execute on function public.saahl2_request_transfer_changes(uuid,text,uuid) to authenticated;
grant execute on function public.saahl2_transfer_requested_changes() to authenticated;

CREATE OR REPLACE FUNCTION public.kafala_manage(p_number text, p_pin text, p_action text, p_fields jsonb DEFAULT NULL::jsonb, p_new_pin text DEFAULT NULL::text, p_revision uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  o kafala_private.owner_access;
  a public.kafala_ads;
  v public.kafala_ads;
  v_fields jsonb;
begin
  if p_number is null or p_number !~ '^[0-9A-F]{16}$' or p_pin is null or p_pin !~ '^[0-9]{6}$' then
    return jsonb_build_object('error','invalid');
  end if;
  select * into o from kafala_private.owner_access where request_number=p_number for update;
  if not found then return jsonb_build_object('error','invalid'); end if;
  if o.locked_until > now() then return jsonb_build_object('error','locked'); end if;
  if extensions.crypt(p_pin,o.pin_hash) <> o.pin_hash then
    update kafala_private.owner_access
      set failed_attempts=case when o.locked_until is null then o.failed_attempts+1 else 1 end,
          locked_until=case when o.locked_until is null and o.failed_attempts>=4
                            then now()+interval '15 minutes' end
      where ad_id=o.ad_id;
    return jsonb_build_object('error',case when o.locked_until is null and o.failed_attempts>=4 then 'locked' else 'invalid' end);
  end if;
  if o.failed_attempts<>0 or o.locked_until is not null then
    update kafala_private.owner_access set failed_attempts=0,locked_until=null where ad_id=o.ad_id;
  end if;
  select * into a from public.kafala_ads where id=o.ad_id;
  v_fields := coalesce(o.draft,kafala_private.fields(a));
  if p_action='edit' then
    if a.payment_status in ('refund_pending','refunded') then return jsonb_build_object('error','closed'); end if;
    if o.revision is distinct from p_revision then return jsonb_build_object('error','changed'); end if;
    if not (p_fields ? 'worker_photo_url') then
      p_fields := p_fields || jsonb_build_object('worker_photo_url',v_fields->'worker_photo_url');
    end if;
    v := kafala_private.validated(p_fields);
    v_fields := kafala_private.fields(v);
    o.revision := gen_random_uuid();
    o.draft_status := 'pending';
    update kafala_private.owner_access set draft=v_fields,revision=o.revision,draft_status='pending',requested_changes=null where ad_id=o.ad_id;
  elsif p_action='change_pin' then
    if p_new_pin is null or p_new_pin !~ '^[0-9]{6}$' then return jsonb_build_object('error','invalid_pin'); end if;
    update kafala_private.owner_access set pin_hash=extensions.crypt(p_new_pin,extensions.gen_salt('bf',10))
      where ad_id=o.ad_id;
  elsif p_action is distinct from 'open' then
    return jsonb_build_object('error','invalid');
  end if;
  return jsonb_build_object('fields',v_fields,'status',a.review_status,'active',a.is_active,
    'ends_at',a.ends_at,'draft_status',o.draft_status,'revision',o.revision);
end;
$function$;

CREATE OR REPLACE FUNCTION public.kafala_manage_request(p_number text, p_pin text, p_action text, p_fields jsonb DEFAULT NULL::jsonb, p_new_pin text DEFAULT NULL::text, p_revision uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_old text;
  v_number text;
  v_ad uuid;
  v_access jsonb;
begin
  if p_number ~ '^[0-9]{8}$' then
    select o.request_number,n.number,o.ad_id into v_old,v_number,v_ad
    from kafala_private.request_numbers n join kafala_private.owner_access o using (creation_key)
    where n.number=p_number;
  elsif p_number ~ '^[0-9A-F]{16}$' then
    select o.request_number,n.number,o.ad_id into v_old,v_number,v_ad
    from kafala_private.owner_access o join kafala_private.request_numbers n using (creation_key)
    where o.request_number=p_number;
  end if;
  if v_ad is null then return jsonb_build_object('error','invalid'); end if;
  v_access := public.kafala_manage(v_old,p_pin,case when p_action='delete' then 'open' else p_action end,
    p_fields,p_new_pin,p_revision);
  if v_access ? 'error' then return v_access; end if;
  if p_action='delete' then
    if not kafala_private.remove_expired(v_ad) then return jsonb_build_object('error','not_expired'); end if;
    return jsonb_build_object('deleted',true,'request_number',v_number);
  end if;
  return v_access || jsonb_build_object(
    'requested_changes',(select o.requested_changes from kafala_private.owner_access o where o.ad_id=v_ad),
    'payment_required',(select a.billing_required and a.payment_status is distinct from 'paid' from public.kafala_ads a where a.id=v_ad),
    'payment_status',(select a.payment_status from public.kafala_ads a where a.id=v_ad),
    'request_number',v_number,'expired',
    v_access->>'status'='approved' and (v_access->>'ends_at')::timestamptz<=clock_timestamp());
end;
$function$;

CREATE OR REPLACE FUNCTION public.review_kafala_ad(p_id uuid, p_action text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  o kafala_private.owner_access;
begin
  if not public.is_saahl_admin() then raise exception 'Unauthorized'; end if;
  select * into o from kafala_private.owner_access where ad_id=p_id for update;
  if p_action='approve' and o.requested_changes is not null then raise exception 'Wait for the advertiser to resubmit' using errcode='22023'; end if;
  if p_action in ('approve','reject') and o.draft_status='pending' then raise exception 'Review the pending edit first'; end if;
  if p_action='approve' and exists (
    select 1 from public.kafala_ads where id=p_id and billing_required and payment_status is distinct from 'paid'
  ) then raise exception 'Payment required before approval' using errcode='22023'; end if;
  if p_action='approve' then
    update public.kafala_ads set review_status='approved',is_active=true,starts_at=now(),
      ends_at=now()+make_interval(days=>greatest(1,ad_days)) where id=p_id and review_status in ('pending_review','rejected');
  elsif p_action='reject' then
    update public.kafala_ads set review_status='rejected',is_active=false,
      payment_status=case when billing_required and review_status='pending_review' and payment_status='paid'
        then 'refund_pending' else payment_status end
    where id=p_id;
    update kafala_private.owner_access set requested_changes=null where ad_id=p_id;
  elsif p_action='stop' then
    update public.kafala_ads set is_active=false where id=p_id;
  elsif p_action='resume' then
    update public.kafala_ads set is_active=true where id=p_id and review_status='approved' and ends_at>now();
  else raise exception 'Invalid action'; end if;
end;
$function$;

CREATE OR REPLACE FUNCTION public.kafala_review_edit(p_id uuid, p_revision uuid, p_approve boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  o kafala_private.owner_access;
  a public.kafala_ads;
  actor uuid := auth.uid();
begin
  if actor is null or not coalesce(public.is_saahl_admin(),false) then raise insufficient_privilege; end if;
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
  select * into strict a from public.kafala_ads where id=p_id for update;
  if a.launch_declarations_at is null and a.launch_verified_at is null then
    raise exception 'Valid transfer declarations required' using errcode='23514';
  end if;
  perform kafala_private.apply_fields(p_id,kafala_private.validated(o.draft));
  update kafala_private.owner_access set draft=null,draft_status=null,revision=gen_random_uuid() where ad_id=p_id;
  -- Record the editor's review before activating. Keep the original expiry for published ads.
  update public.kafala_ads set launch_verified_at=now(),launch_verified_by=actor,
    launch_evidence_ref=coalesce(a.launch_evidence_ref,'advertiser-declarations:'||p_id::text)
  where id=p_id;
  if a.review_status in ('pending_review','rejected') then
    perform public.review_kafala_ad(p_id,'approve');
  elsif a.review_status='approved' and a.is_active and a.ends_at>now() then
    update public.kafala_ads set is_active=true where id=p_id;
  end if;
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
  preview_transfer uuid;
begin
  if not checkout_enabled then
    if p_kind = 'transfer' then
      select preview_transfer_id into preview_transfer
      from saahl_billing.configuration where singleton;
    end if;
    if preview_transfer is null then return jsonb_build_object('error','disabled'); end if;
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
      and (checkout_enabled or a.id=preview_transfer);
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
        and a.archived_with_office is null and exists(select 1 from public.offices ofc where ofc.id=a.office_id and ofc.status='approved');
    end if;
    if not found then raise check_violation; end if;
  exception when check_violation then return 'no_longer_eligible';
  end;
  return 'paid';
end;
$function$;

create function public.saahl2_confirm_transfer_refund(p_id uuid)
returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if auth.uid() is null or not coalesce(public.is_saahl_admin(),false) then raise insufficient_privilege; end if;
  update public.kafala_ads set payment_status='refunded'
  where id=p_id and review_status='rejected' and payment_status='refund_pending' and not is_active;
  return found;
end
$$;
revoke all on function public.saahl2_confirm_transfer_refund(uuid) from public,anon,authenticated;
grant execute on function public.saahl2_confirm_transfer_refund(uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.kafala_delete_rejected(p_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_draft_status text;
begin
  if not public.is_saahl_admin() then raise exception 'Unauthorized'; end if;
  select draft_status into v_draft_status from kafala_private.owner_access where ad_id=p_id for update;
  if v_draft_status='pending' then return false; end if;
  delete from public.kafala_ads where id=p_id and review_status='rejected' and not is_active and payment_status is distinct from 'refund_pending';
  return found;
end;
$function$;

CREATE OR REPLACE FUNCTION public.kafala_delete_rejected_owner(p_number text, p_pin text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_access jsonb;
  v_ad uuid;
  v_number text;
BEGIN
  -- Existing owner auth validates number, checks PIN and enforces lockout.
  v_access := public.kafala_manage_request(p_number,p_pin,'open');
  IF v_access ? 'error' THEN
    RETURN jsonb_build_object('error',v_access->>'error');
  END IF;
  v_number := v_access->>'request_number';
  SELECT o.ad_id INTO v_ad
  FROM kafala_private.owner_access o
  JOIN kafala_private.request_numbers n USING (creation_key)
  WHERE n.number=v_number
  FOR UPDATE OF o;
  IF v_ad IS NULL THEN
    RETURN jsonb_build_object('error','invalid');
  END IF;

  DELETE FROM public.kafala_ads a
  WHERE a.id=v_ad
    AND a.review_status='rejected'
    AND a.is_active=false
    AND a.payment_status is distinct from 'refund_pending'
    AND EXISTS (
      SELECT 1 FROM kafala_private.owner_access o
      WHERE o.ad_id=a.id AND o.draft_status IS DISTINCT FROM 'pending'
    );

  IF NOT FOUND THEN
    RETURN jsonb_build_object('error','not_deletable');
  END IF;
  RETURN jsonb_build_object('deleted',true,'request_number',v_number);
END;
$function$;
