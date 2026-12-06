-- Enable the existing Stripe billing flows for all accounts.
-- Prices, trial eligibility, payment confirmation, review gates, and prior records
-- remain governed by the existing billing functions and policies.
update saahl_billing.configuration
set enabled = true
where singleton;
