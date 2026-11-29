alter table public.offices drop constraint offices_status_check;
alter table public.offices add column archived_at timestamptz, add column archived_from_status text;
alter table public.offices add constraint offices_status_check
  check (status in ('pending','approved','rejected','suspended','archived'));
alter table public.offices add constraint offices_archive_state_check check (
  (status='archived' and archived_at is not null and archived_from_status is not null
    and archived_from_status in ('pending','approved','rejected','suspended'))
  or (status<>'archived' and archived_at is null and archived_from_status is null)
);

alter table public.strip_ads add column archived_with_office uuid references public.offices(id);
create index strip_ads_archived_with_office_idx on public.strip_ads(archived_with_office)
  where archived_with_office is not null;

-- The office stays visible to its account owner so the portal can explain its state.
create or replace function public.owns_saahl_office(office_uuid uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists(select 1 from public.offices where id=office_uuid and owner_id=auth.uid() and status<>'archived')
$$;

create policy saahl2_hide_archived_office_ads on public.strip_ads as restrictive
for select to anon,authenticated using (
  (select public.is_saahl_admin()) or (
    archived_with_office is null
    and (office_id is null or exists (
      select 1 from public.offices o where o.id=strip_ads.office_id and o.status='approved'
    ))
  )
);

create function public.saahl2_set_office_archived(p_office uuid, p_archive boolean)
returns text language plpgsql security invoker set search_path = '' as $$
declare
  office_row public.offices%rowtype;
begin
  if auth.uid() is null or public.is_saahl_admin() is distinct from true then
    raise insufficient_privilege;
  end if;
  if p_archive is null then raise exception 'Missing archive action' using errcode='22023'; end if;
  select * into office_row from public.offices where id=p_office for update;
  if not found then raise no_data_found; end if;
  if p_archive then
    if office_row.status='archived' then return 'archived'; end if;
    update public.offices set status='archived',archived_at=now(),archived_from_status=office_row.status where id=p_office;
    update public.strip_ads a set archived_with_office=p_office
      where a.archived_with_office is null and
        (a.office_id=p_office or exists(select 1 from public.workers w where w.id=a.worker_id and w.office_id=p_office)
         or (a.office_id is null and a.worker_id is null and a.advertiser_type='office'
          and a.owner_id=office_row.owner_id));
    return 'archived';
  end if;
  if office_row.status<>'archived' then return office_row.status; end if;
  update public.offices set status='pending',archived_at=null,archived_from_status=null where id=p_office;
  return 'pending';
end
$$;

create function saahl_worker_private.archived_office_details(p_office uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  office_row public.offices%rowtype;
begin
  if auth.uid() is null or public.is_saahl_admin() is distinct from true then
    raise insufficient_privilege;
  end if;
  select * into office_row from public.offices where id=p_office and status='archived';
  if not found then raise no_data_found; end if;
  return jsonb_build_object(
    'office', to_jsonb(office_row),
    'contact_email', (select u.email from auth.users u where u.id=office_row.owner_id),
    'workers', coalesce((select jsonb_agg(to_jsonb(w) order by w.created_at desc)
      from public.workers w where w.office_id=p_office),'[]'::jsonb),
    'ads', coalesce((select jsonb_agg(to_jsonb(a) order by a.created_at desc)
      from public.strip_ads a where a.archived_with_office=p_office),'[]'::jsonb),
    'licenses', coalesce((select jsonb_agg(jsonb_build_object('path',f.name,'created_at',f.created_at) order by f.created_at desc)
      from storage.objects f where f.bucket_id='saahl2-office-licenses'
        and starts_with(f.name,p_office::text||'/')),'[]'::jsonb)
  );
end
$$;

create function public.saahl2_archived_office_details(p_office uuid)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select saahl_worker_private.archived_office_details(p_office)
$$;

revoke all on function public.saahl2_set_office_archived(uuid,boolean),
  public.saahl2_archived_office_details(uuid),saahl_worker_private.archived_office_details(uuid)
  from public,anon,authenticated;
grant execute on function public.saahl2_set_office_archived(uuid,boolean),
  public.saahl2_archived_office_details(uuid),saahl_worker_private.archived_office_details(uuid)
  to authenticated;

notify pgrst, 'reload schema';
