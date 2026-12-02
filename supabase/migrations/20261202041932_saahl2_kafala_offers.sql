create table public.saahl2_kafala_offers (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(btrim(title)) between 1 and 80),
  daily_rate integer not null check (daily_rate between 1 and 29),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  enabled boolean not null default true,
  check (starts_at < ends_at),
  exclude using gist (tstzrange(starts_at, ends_at, '[)') with &&) where (enabled)
);

alter table public.saahl2_kafala_offers enable row level security;
revoke all on public.saahl2_kafala_offers from public, anon, authenticated;
grant select on public.saahl2_kafala_offers to anon, authenticated;
grant insert (title, daily_rate, starts_at, ends_at),
      update (title, daily_rate, starts_at, ends_at, enabled)
on public.saahl2_kafala_offers to authenticated;

create policy kafala_offers_public_active on public.saahl2_kafala_offers
for select to anon, authenticated
using (enabled and tstzrange(starts_at, ends_at, '[)') @> statement_timestamp());

create policy kafala_offers_admin_read on public.saahl2_kafala_offers
for select to authenticated using ((select public.is_saahl_admin()));

create policy kafala_offers_admin_insert on public.saahl2_kafala_offers
for insert to authenticated
with check ((select public.is_saahl_admin()) and ends_at > statement_timestamp());

create policy kafala_offers_admin_update on public.saahl2_kafala_offers
for update to authenticated
using ((select public.is_saahl_admin()) and enabled and ends_at > statement_timestamp())
with check ((select public.is_saahl_admin()) and ends_at > statement_timestamp());

create function public.saahl2_kafala_quote()
returns jsonb
language sql stable security invoker set search_path = ''
as $$
  select jsonb_build_object(
    'base_daily_rate', 30,
    'daily_rate', coalesce(o.daily_rate, 30),
    'offer_id', o.id,
    'offer_title', o.title,
    'ends_at', o.ends_at,
    'quoted_at', statement_timestamp()
  )
  from (values (1)) as one(row)
  left join public.saahl2_kafala_offers o
    on o.enabled and tstzrange(o.starts_at, o.ends_at, '[)') @> statement_timestamp();
$$;

revoke all on function public.saahl2_kafala_quote() from public, anon, authenticated;
grant execute on function public.saahl2_kafala_quote() to anon, authenticated;

alter table public.kafala_ads add column price_snapshot jsonb;

create function kafala_private.store_transfer_price()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  quote jsonb;
begin
  if tg_op = 'UPDATE' then
    new.price_snapshot := old.price_snapshot;
    if old.price_snapshot is not null then
      new.ad_price := (old.price_snapshot->>'total')::integer;
      new.ad_days := (old.price_snapshot->>'days')::integer;
    end if;
    return new;
  end if;

  if new.ad_days is null or new.ad_days not between 1 and 90 then
    raise exception 'Invalid transfer duration' using errcode = '22023';
  end if;

  quote := public.saahl2_kafala_quote();
  new.ad_price := (quote->>'daily_rate')::integer * new.ad_days;
  new.price_snapshot := quote || jsonb_build_object('days', new.ad_days, 'total', new.ad_price);
  return new;
end;
$$;

revoke all on function kafala_private.store_transfer_price() from public, anon, authenticated;
create trigger saahl2_store_transfer_price
before insert or update of ad_price, ad_days, price_snapshot on public.kafala_ads
for each row execute function kafala_private.store_transfer_price();

create function public.saahl2_submit_priced_transfer(
  p_request uuid, p_number text, p_pin text, p_days integer, p_fields jsonb,
  p_declarations jsonb, p_daily_rate integer, p_offer_id uuid
)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  request_number text;
  snapshot jsonb;
begin
  request_number := public.saahl2_submit_transfer(
    p_request, p_number, p_pin, p_days, p_fields, p_declarations
  );

  select a.price_snapshot into strict snapshot
  from kafala_private.owner_access o
  join public.kafala_ads a on a.id = o.ad_id
  where o.creation_key = p_request
    and extensions.crypt(p_pin, o.pin_hash) = o.pin_hash;

  if snapshot is null
     or (snapshot->>'daily_rate')::integer is distinct from p_daily_rate
     or (snapshot->>'offer_id')::uuid is distinct from p_offer_id
     or (snapshot->>'days')::integer is distinct from p_days then
    raise exception 'Transfer quote changed' using errcode = 'P4101';
  end if;

  return jsonb_build_object('number', request_number, 'price', snapshot);
end;
$$;

revoke all on function public.saahl2_submit_priced_transfer(
  uuid, text, text, integer, jsonb, jsonb, integer, uuid
) from public, anon, authenticated;
grant execute on function public.saahl2_submit_priced_transfer(
  uuid, text, text, integer, jsonb, jsonb, integer, uuid
) to anon, authenticated;
