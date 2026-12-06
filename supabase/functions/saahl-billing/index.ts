import { billingSite, checkoutParameters, confirmedAdPayment, officeTrialEnd, OFFICE_MONTHLY_FILS, verifyStripeEvent } from './stripe.mjs';

const project = Deno.env.get('SUPABASE_URL') ?? '';
const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
const stripeKey = Deno.env.get('SAAHL_STRIPE_SECRET_KEY') ?? '';
const stripeHook = Deno.env.get('SAAHL_STRIPE_WEBHOOK_SECRET') ?? '';
const officePrice = Deno.env.get('SAAHL_STRIPE_OFFICE_PRICE_ID') ?? '';
const mode = Deno.env.get('SAAHL_STRIPE_MODE');
const isLive = mode === 'live';
const site = billingSite(mode, Deno.env.get('SAAHL_STRIPE_TEST_SITE_URL'), project);
const ready = site !== null &&
  new RegExp('^(sk|rk)_' + mode + '_').test(stripeKey) && stripeHook.startsWith('whsec_');
const siteOrigin = site ? new URL(site).origin : '';
const cors = {
  'access-control-allow-origin': siteOrigin,
  'access-control-allow-headers': 'authorization, apikey, content-type, x-client-info',
  'access-control-allow-methods': 'POST, OPTIONS',
};
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;

function response(data: unknown, status = 200) {
  return Response.json(data, { status, headers: { ...cors, 'cache-control': 'no-store' } });
}

async function rpc(name: string, args: Record<string, unknown> = {}) {
  const res = await fetch(project + '/rest/v1/rpc/' + name, {
    method: 'POST',
    headers: { authorization: 'Bearer ' + service, apikey: service, 'content-type': 'application/json' },
    body: JSON.stringify(args),
  });
  if (!res.ok) throw new Error('Billing database operation failed: ' + name);
  return res.json();
}

async function stripe(path: string, params?: URLSearchParams, requestKey?: string) {
  const headers = new Headers({
    Authorization: 'Bearer ' + stripeKey,
    'Stripe-Version': '2025-04-30.basil',
  });
  if (requestKey) headers.set('Idempotency-Key', requestKey);
  const res = await fetch('https://api.stripe.com/v1/' + path, {
    method: params ? 'POST' : 'GET', headers, body: params,
  });
  if (!res.ok) throw new Error('Stripe request failed with status ' + res.status);
  return res.json();
}

async function getUser(request: Request) {
  const authorization = request.headers.get('authorization');
  if (!authorization?.startsWith('Bearer ')) return null;
  const res = await fetch(project + '/auth/v1/user', { headers: { authorization, apikey: service } });
  if (!res.ok) return null;
  const user = await res.json();
  return typeof user.id === 'string' && uuid.test(user.id) ? user : null;
}

async function applySubscription(subscriptionId: string, eventCreated: number, sessionId: string | null) {
  const subscription = await stripe('subscriptions/' + encodeURIComponent(subscriptionId));
  const id = subscription.metadata?.order_id;
  if (subscription.livemode !== isLive || !uuid.test(id ?? '')) return;
  if (!subscription.items?.data?.some((item: { price?: { id?: string } }) => item.price?.id === officePrice)) return;
  const periodEnd = subscription.items?.data[0]?.current_period_end;
  const iso = (seconds: number) => Number.isFinite(seconds) ? new Date(seconds * 1000).toISOString() : null;
  await rpc('saahl_billing_apply_subscription', {
    p_id: id, p_session: sessionId, p_customer: subscription.customer, p_subscription: subscription.id,
    p_status: subscription.status, p_trial_end: iso(subscription.trial_end),
    p_access_until: iso(periodEnd), p_event_created: eventCreated,
  });
}

async function webhook(request: Request) {
  if (!stripeHook) return response({ error: 'unavailable' }, 503);
  const raw = await request.text();
  const signature = request.headers.get('stripe-signature') ?? '';
  if (!await verifyStripeEvent(raw, signature, stripeHook, Math.floor(Date.now() / 1000))) {
    return response({ error: 'invalid_signature' }, 400);
  }
  const event = JSON.parse(raw);
  if (event.livemode !== isLive) return response({ received: true });
  const object = event.data.object;
  if (event.type === 'checkout.session.completed') {
    const id = object.metadata?.order_id;
    if (!uuid.test(id ?? '')) return response({ received: true });
    const order = await rpc('saahl_billing_private_order', { p_id: id });
    if (!order || order.stripe_session_id !== object.id) return response({ received: true });
    if (order.kind === 'office') {
      if (object.mode === 'subscription' && object.customer === order.stripe_customer_id &&
          object.client_reference_id === id && typeof object.subscription === 'string') {
        await applySubscription(object.subscription, event.created, object.id);
      }
    } else if (confirmedAdPayment(object, order, isLive)) {
      const result = await rpc('saahl_billing_apply_ad', {
        p_id: id, p_session: object.id, p_payment: object.payment_intent, p_amount: order.amount,
      });
      if (result === 'no_longer_eligible') {
        await stripe('refunds', new URLSearchParams({ payment_intent: object.payment_intent }), 'saahl-refund-' + object.payment_intent);
      } else if (result !== 'paid') {
        throw new Error('Paid order did not reconcile');
      }
    }
  } else if (event.type === 'customer.subscription.updated' || event.type === 'customer.subscription.deleted') {
    if (typeof object.id === 'string') await applySubscription(object.id, event.created, null);
  }
  return response({ received: true });
}

async function startCheckout(order: Record<string, any>, user: { email?: string } | null) {
  if (!order || order.paid_at) return response({ error: 'unavailable' }, 409);
  if (order.kind === 'office' && order.stripe_subscription_id &&
      !['canceled', 'incomplete_expired'].includes(order.subscription_status)) {
    return response({ error: 'manage_subscription' }, 409);
  }
  if (order.stripe_session_id) {
    const previous = await stripe('checkout/sessions/' + encodeURIComponent(order.stripe_session_id));
    if (previous.status === 'open' && previous.url) return response({ url: previous.url });
    const endedSubscription = order.kind === 'office' && order.stripe_subscription_id &&
      ['canceled', 'incomplete_expired'].includes(order.subscription_status);
    if (previous.status !== 'expired' && !endedSubscription) return response({ error: 'processing' }, 409);
  }
  const checkoutExpires = (row: Record<string, any>) => Math.floor(Date.parse(row.attempt_started_at) / 1000) + 7200;
  if (order.stripe_session_id || checkoutExpires(order) < Math.floor(Date.now() / 1000) + 1860) {
    order = await rpc('saahl_billing_rotate', { p_id: order.id, p_attempt: order.attempt });
    if (!order) return response({ error: 'retry' }, 409);
  }
  let customer = order.stripe_customer_id;
  if (order.kind === 'office') {
    if (!officePrice.startsWith('price_')) return response({ error: 'unavailable' }, 503);
    const price = await stripe('prices/' + encodeURIComponent(officePrice));
    if (price.livemode !== isLive || !price.active || price.currency !== 'aed' ||
        price.unit_amount !== OFFICE_MONTHLY_FILS || price.recurring?.interval !== 'month' ||
        price.recurring?.interval_count !== 1) return response({ error: 'unavailable' }, 503);
    if (!customer) {
      const params = new URLSearchParams({ 'metadata[office_id]': order.target_id });
      // Keep the customer creation request stable on retries.
      customer = (await stripe('customers', params, 'saahl-office-' + order.id)).id;
      if (user?.email) await stripe('customers/' + encodeURIComponent(customer), new URLSearchParams({ email: user.email }));
    }
  }
  const params = checkoutParameters({
    id: order.id, kind: order.kind, amount: order.amount, customer, checkoutExpires: checkoutExpires(order),
    trialEnd: order.kind === 'office' && !order.trial_used ? officeTrialEnd(new Date(order.attempt_started_at)) : undefined,
  }, site!, officePrice);
  const session = await stripe('checkout/sessions', params, 'saahl-checkout-' + order.attempt);
  if (!await rpc('saahl_billing_bind', { p_id: order.id, p_attempt: order.attempt, p_session: session.id, p_customer: customer })) {
    return response({ error: 'retry' }, 409);
  }
  return response({ url: session.url });
}

Deno.serve(async request => {
  if (request.method === 'OPTIONS') return new Response(null, { headers: cors });
  if (request.method !== 'POST') return response({ error: 'method' }, 405);
  if (!ready) return response({ error: 'unavailable' }, 503);

  try {
    if (request.headers.has('stripe-signature')) return await webhook(request);
    if (request.headers.get('origin') !== siteOrigin) return response({ error: 'origin' }, 403);
    const payload = await request.json();
    const { action, kind, id, number, pin } = payload;
    if (!['office', 'strip', 'transfer'].includes(kind) ||
        !['status', 'checkout', 'portal', 'strip-list', 'strip-extend'].includes(action)) return response({ error: 'invalid' }, 400);
    const user = await getUser(request);
    if (kind !== 'transfer' && !user) return response({ error: 'unauthorized' }, 401);
    if (action === 'strip-list') {
      if (kind !== 'strip') return response({ error: 'invalid' }, 400);
      return response(await rpc('saahl_billing_strip_list', { p_user: user.id }));
    }
    if (kind !== 'transfer' && (typeof id !== 'string' || !uuid.test(id))) return response({ error: 'invalid' }, 400);
    if (action === 'strip-extend') {
      if (kind !== 'strip' || !Number.isInteger(payload.days) || payload.days < 1 || payload.days > 90) {
        return response({ error: 'invalid' }, 400);
      }
      const result = await rpc('saahl_billing_extend_strip', { p_user: user.id, p_target: id, p_days: payload.days });
      return response(result, result.error ? 409 : 200);
    }
    if (kind === 'transfer' && (typeof number !== 'string' || !/^(\d{8}|[0-9A-F]{16})$/.test(number) ||
        typeof pin !== 'string' || !/^\d{6}$/.test(pin))) return response({ error: 'invalid' }, 400);
    const result = await rpc('saahl_billing_order', {
      p_kind: kind, p_target: kind === 'transfer' ? null : id, p_user: user?.id ?? null,
      p_number: kind === 'transfer' ? number : null, p_pin: kind === 'transfer' ? pin : null, p_create: action === 'checkout',
    });
    if (result.error) return response({ error: result.error }, 409);
    const order = result.order;
    if (action === 'status') {
      return response({ amount: result.amount, canCheckout: result.can_checkout, paid: Boolean(order?.paid_at),
        hasCustomer: Boolean(order?.stripe_subscription_id), subscription: order?.subscription_status,
        trialUsed: Boolean(order?.trial_used), trialEnd: order?.trial_end, accessUntil: order?.access_until });
    }
    if (action === 'portal') {
      if (kind !== 'office' || !order?.stripe_subscription_id) return response({ error: 'unavailable' }, 409);
      const portal = await stripe('billing_portal/sessions', new URLSearchParams({
        customer: order.stripe_customer_id, return_url: site + 'office.html',
      }));
      return response({ url: portal.url });
    }
    if (!result.can_checkout) return response({ error: 'pending_review' }, 409);
    return await startCheckout(order, user);
  } catch (error) {
    console.error(error instanceof Error ? error.message : 'Billing error');
    return response({ error: 'unavailable' }, 500);
  }
});
