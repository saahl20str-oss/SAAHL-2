# Stripe billing for Saahl+

This integration starts disabled. Test it on a separate Supabase project with a Stripe sandbox before adding any live credentials or enabling billing on the public site.

## Stripe configuration

- Create an AED recurring Stripe Price for **AED 70 every month**. The checkout function validates the amount, currency, and interval.
- Activate Stripe's hosted customer portal and enable cancellation and payment-method updates. The office checkout shows the trial end and the recurring price. The office is eligible for one three-calendar-month trial.
- Add a webhook destination ending in `/functions/v1/saahl-billing` and subscribe to `checkout.session.completed`, `customer.subscription.updated`, and `customer.subscription.deleted`. Use event API version `2025-04-30.basil`.
- In Supabase Edge Function secrets, set `SAAHL_STRIPE_MODE` to `test` or `live`, and set `SAAHL_STRIPE_SECRET_KEY`, `SAAHL_STRIPE_WEBHOOK_SECRET`, and `SAAHL_STRIPE_OFFICE_PRICE_ID` from the same Stripe environment. Keep the keys in Supabase secrets. The function uses its built-in `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY`.
- Deploy the Edge Function with gateway JWT verification disabled. The function verifies office JWTs against Supabase Auth, checks transfer credentials through the existing limited-PIN flow, and verifies Stripe webhook signatures from the raw request.

## Release verification

- Set `SAAHL_STRIPE_TEST_SITE_URL` to the isolated HTTPS test site and point the test site's Supabase client configuration at the isolated database. Test mode refuses to start with the production website origin or production database.
- Run `node --test tests/saahl-billing.test.mjs`.
- Apply the migration to the isolated database and enable `saahl_billing.configuration.enabled` there. Verify a three-month trial, cancellation in the customer portal, office visibility after ending the subscription, and sandbox settlements for a strip ad and a discounted transfer ad. Confirm that approvals do not publish unpaid ads, refreshing the return page never grants access, and duplicate webhook deliveries do not extend an ad.
- Confirm tax treatment, the invoice issuer, and the published terms for trial cancellation and ad refunds before enabling the public checkout. The integration uses the prices shown in the application and does not add tax automatically.
- Only after completing the sandbox exercise and confirming the Stripe live account, deploy the code and migration, verify the live webhook destination, and enable billing in the database. Existing approved offices remain listed until they enroll. New offices and enrolled offices require an active trial or subscription for public listing. Previously created ads retain their original payment treatment.
