create policy saahl2_strip_ads_unarchived_submission on public.strip_ads as restrictive
for insert to anon,authenticated with check (archived_with_office is null);
