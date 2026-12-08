import { billingSite, checkoutParameters, confirmedAdAuthorization, confirmedAdCapture, confirmedAdPayment, officeTrialEnd, OFFICE_MONTHLY_FILS, verifyStripeEvent } from './stripe.mjs';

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

async function stripe(path: string, params?: URLSearchParams, requestKey?: string, method?: 'GET' | 'POST' | 'DELETE') {
  const headers = new Headers({
    Authorization: 'Bearer ' + stripeKey,
    'Stripe-Version': '2025-04-30.basil',
  });
  if (requestKey) headers.set('Idempotency-Key', requestKey);
  const res = await fetch('https://api.stripe.com/v1/' + path, {
    method: method ?? (params ? 'POST' : 'GET'), headers, body: params,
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

async function reconcileAdPayment(order: Record<string, any>, session: Record<string, any>) {
  if (!confirmedAdPayment(session, order, isLive)) return false;
  const intent = await stripe('payment_intents/' + encodeURIComponent(session.payment_intent));
  if (!confirmedAdCapture(session, order, intent, isLive)) return false;
  const result = await rpc('saahl_billing_apply_ad', {
    p_id: order.id, p_session: session.id, p_payment: session.payment_intent, p_amount: order.amount,
  });
  if (result === 'no_longer_eligible') {
    await stripe('refunds', new URLSearchParams({ payment_intent: session.payment_intent }),
      'saahl-refund-' + session.payment_intent);
    return false;
  }
  if (result !== 'paid') throw new Error('Paid order did not reconcile');
  return true;
}

async function authorizedAdPayment(order: Record<string, any>, session: Record<string, any>) {
  if (!order || order.kind === 'office' || typeof session.payment_intent !== 'string') return null;
  const intent = await stripe('payment_intents/' + encodeURIComponent(session.payment_intent));
  if (!confirmedAdAuthorization(session, order, intent, isLive)) return null;
  return intent;
}

async function cancelUncapturedIntent(intentId: string) {
  const intent = await stripe('payment_intents/' + encodeURIComponent(intentId));
  if (intent.livemode !== isLive) return false;
  if (intent.status === 'requires_capture' || intent.status === 'requires_action' ||
      intent.status === 'requires_confirmation' || intent.status === 'requires_payment_method') {
    await stripe('payment_intents/' + encodeURIComponent(intent.id) + '/cancel', new URLSearchParams());
    return true;
  }
  return intent.status === 'canceled';
}

async function cancelCheckout(order: Record<string, any>) {
  if (!order || order.paid_at) return { paid: Boolean(order?.paid_at), cancelled: false };
  if (!order.stripe_session_id) return { paid: false, cancelled: true };

  const session = await stripe('checkout/sessions/' + encodeURIComponent(order.stripe_session_id));
  if (session.id !== order.stripe_session_id || session.metadata?.order_id !== order.id ||
      session.livemode !== isLive) return { paid: false, cancelled: false, processing: true };

  if (order.kind !== 'office' && await reconcileAdPayment(order, session)) {
    return { paid: true, cancelled: false };
  }
  if (order.kind !== 'office' && session.status === 'complete' && typeof session.payment_intent === 'string') {
    const intent = await authorizedAdPayment(order, session);
    if (intent && await cancelUncapturedIntent(intent.id)) return { paid: false, cancelled: true, authorizationReleased: true };
  }
  if (session.status === 'open') {
    await stripe('checkout/sessions/' + encodeURIComponent(session.id) + '/expire', new URLSearchParams());
    if (typeof session.payment_intent === 'string') await cancelUncapturedIntent(session.payment_intent);
    return { paid: false, cancelled: true };
  }
  if (session.status === 'expired') {
    if (typeof session.payment_intent === 'string') await cancelUncapturedIntent(session.payment_intent);
    return { paid: false, cancelled: true };
  }

  // A completed but unpaid Checkout can still be settling with the issuer.
  // Never create a second attempt or claim cancellation until Stripe resolves it.
  return { paid: false, cancelled: false, processing: true };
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
    } else if (confirmedAdPayment(object, order, isLive) &&
        confirmedAdCapture(object, order,
          await stripe('payment_intents/' + encodeURIComponent(object.payment_intent)), isLive)) {
      const result = await rpc('saahl_billing_apply_ad', {
        p_id: id, p_session: object.id, p_payment: object.payment_intent, p_amount: order.amount,
      });
      if (result === 'no_longer_eligible') {
        await stripe('refunds', new URLSearchParams({ payment_intent: object.payment_intent }), 'saahl-refund-' + object.payment_intent);
      } else if (result !== 'paid') {
        throw new Error('Paid order did not reconcile');
      }
    }
  } else if (event.type === 'checkout.session.expired') {
    const id = object.metadata?.order_id;
    if (uuid.test(id ?? '')) {
      const order = await rpc('saahl_billing_private_order', { p_id: id });
      if (order && order.stripe_session_id === object.id && typeof object.payment_intent === 'string') {
        const intent = await stripe('payment_intents/' + encodeURIComponent(object.payment_intent));
        if (intent.livemode === isLive && intent.status === 'requires_capture') {
          await stripe('payment_intents/' + encodeURIComponent(intent.id) + '/cancel', new URLSearchParams());
        }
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
        !['status', 'checkout', 'confirm', 'cancel', 'portal', 'strip-list', 'strip-extend'].includes(action)) return response({ error: 'invalid' }, 400);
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
      let paid = Boolean(order?.paid_at);
      let authorized = false;
      let liveSubscription: Record<string, any> | null = null;
      if (!paid && order?.stripe_session_id && kind !== 'office') {
        const session = await stripe('checkout/sessions/' + encodeURIComponent(order.stripe_session_id));
        paid = await reconcileAdPayment(order, session);
        if (!paid) authorized = Boolean(await authorizedAdPayment(order, session));
      }
      if (!paid && order?.stripe_session_id && kind === 'office' && !order.stripe_subscription_id) {
        const session = await stripe('checkout/sessions/' + encodeURIComponent(order.stripe_session_id));
        if (session.status === 'complete' && session.mode === 'subscription' &&
            session.client_reference_id === order.id && session.metadata?.order_id === order.id &&
            session.customer === order.stripe_customer_id && typeof session.subscription === 'string') {
          liveSubscription = await stripe('subscriptions/' + encodeURIComponent(session.subscription));
          await applySubscription(session.subscription, Math.floor(Date.now() / 1000), session.id);
        }
      }
      return response({ amount: result.amount, canCheckout: result.can_checkout, paid, authorized,
        hasSession: Boolean(order?.stripe_session_id),
        hasCustomer: Boolean(order?.stripe_subscription_id || liveSubscription),
        subscription: liveSubscription?.status ?? order?.subscription_status,
        trialUsed: Boolean(order?.trial_used || liveSubscription), trialEnd: liveSubscription?.trial_end
          ? new Date(liveSubscription.trial_end * 1000).toISOString() : order?.trial_end,
        accessUntil: liveSubscription?.items?.data?.[0]?.current_period_end
          ? new Date(liveSubscription.items.data[0].current_period_end * 1000).toISOString() : order?.access_until });
    }
    if (action === 'confirm') {
      if (kind === 'office' || !order || order.paid_at || !order.stripe_session_id) return response({ error: 'unavailable' }, 409);
      const session = await stripe('checkout/sessions/' + encodeURIComponent(order.stripe_session_id));
      const intent = await authorizedAdPayment(order, session);
      if (!intent) {
        if (await reconcileAdPayment(order, session)) return response({ paid: true });
        return response({ error: 'not_authorized' }, 409);
      }
      await stripe('payment_intents/' + encodeURIComponent(intent.id) + '/capture', new URLSearchParams(),
        'saahl-capture-' + intent.id);
      const capturedSession = await stripe('checkout/sessions/' + encodeURIComponent(session.id));
      if (!await reconcileAdPayment(order, capturedSession)) return response({ error: 'processing' }, 409);
      return response({ paid: true });
    }
    if (action === 'cancel') {
      let cancellation;
      if (kind === 'office' && order?.stripe_session_id) {
        const session = await stripe('checkout/sessions/' + encodeURIComponent(order.stripe_session_id));
        if (session.status === 'open' && session.metadata?.order_id === order.id &&
            session.client_reference_id === order.id && session.customer === order.stripe_customer_id && session.livemode === isLive) {
          await stripe('checkout/sessions/' + encodeURIComponent(session.id) + '/expire', new URLSearchParams());
          cancellation = { paid: false, cancelled: true };
        } else if (session.status === 'complete' && session.mode === 'subscription' &&
            session.metadata?.order_id === order.id && session.client_reference_id === order.id &&
            session.customer === order.stripe_customer_id && session.livemode === isLive &&
            typeof session.subscription === 'string') {
          const subscription = await stripe('subscriptions/' + encodeURIComponent(session.subscription));
          if (subscription.metadata?.order_id === order.id && subscription.customer === order.stripe_customer_id &&
              subscription.livemode === isLive && subscription.status === 'trialing' &&
              Number(subscription.trial_end) > Math.floor(Date.now() / 1000)) {
            await stripe('subscriptions/' + encodeURIComponent(subscription.id), undefined, undefined, 'DELETE');
            await applySubscription(subscription.id, Math.floor(Date.now() / 1000), session.id);
            cancellation = { paid: false, cancelled: true };
          } else {
            cancellation = { paid: false, cancelled: false, processing: true };
          }
        } else {
          cancellation = { paid: false, cancelled: session.status === 'expired' };
        }
      } else {
        cancellation = await cancelCheckout(order);
      }
      return response(cancellation, cancellation.processing ? 409 : 200);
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
