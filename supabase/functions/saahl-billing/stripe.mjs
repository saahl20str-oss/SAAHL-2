export const PRODUCTION_SITE = 'https://saahl20str-oss.github.io/SAAHL-2/';
const productionSupabaseOrigin = 'https://hkfxikmpfgixrbrboxeb.supabase.co';

export function billingSite(mode, testSite, projectUrl) {
  if (mode === 'live') return PRODUCTION_SITE;
  if (mode !== 'test' || !testSite || !projectUrl) return null;
  try {
    const site = new URL(testSite);
    const project = new URL(projectUrl);
    if (site.protocol !== 'https:' || site.username || site.password || site.search || site.hash ||
        site.origin === new URL(PRODUCTION_SITE).origin || project.origin === productionSupabaseOrigin) return null;
    if (!site.pathname.endsWith('/')) site.pathname += '/';
    return site.href;
  } catch {
    return null;
  }
}

export const OFFICE_MONTHLY_FILS = 7000;
export const STRIP_DAILY_FILS = 1000;

// Trial starts in the UAE calendar, which has a fixed UTC+04:00 offset.
export function officeTrialEnd(start) {
  const dubaiOffset = 4 * 60 * 60 * 1000;
  const local = new Date(start.getTime() + dubaiOffset);
  const day = local.getUTCDate();
  local.setUTCDate(1);
  local.setUTCMonth(local.getUTCMonth() + 2);
  const lastDay = new Date(Date.UTC(local.getUTCFullYear(), local.getUTCMonth() + 1, 0)).getUTCDate();
  local.setUTCDate(Math.min(day, lastDay));
  return Math.floor((local.getTime() - dubaiOffset) / 1000);
}

export function checkoutParameters(order, site, monthlyPrice) {
  const isOffice = order.kind === 'office';
  const route = isOffice ? 'office.html' : order.kind === 'strip' ? 'advertise.html' : 'kafala.html';
  const hash = order.kind === 'transfer' ? '#manage' : '';
  const mode = isOffice ? 'subscription' : 'payment';
  const params = new URLSearchParams({
    mode,
    success_url: site + route + '?billing=return' + hash,
    cancel_url: site + route + '?billing=cancelled' + hash,
    client_reference_id: order.id,
    'metadata[order_id]': order.id,
    'line_items[0][quantity]': '1',
    'payment_method_types[0]': 'card',
    expires_at: String(order.checkoutExpires),
  });
  if (isOffice) {
    params.set('customer', order.customer);
    params.set('line_items[0][price]', monthlyPrice);
    params.set('subscription_data[metadata][order_id]', order.id);
    if (order.trialEnd) params.set('subscription_data[trial_end]', String(order.trialEnd));
  } else {
    // Authorize the card first. The platform captures only after the customer
    // explicitly confirms on SAAHL+; closing Checkout must never charge by itself.
    params.set('payment_intent_data[capture_method]', 'manual');
    params.set('payment_intent_data[metadata][order_id]', order.id);
    params.set('line_items[0][price_data][currency]', 'aed');
    params.set('line_items[0][price_data][unit_amount]', String(order.amount));
    params.set('line_items[0][price_data][product_data][name]',
      order.kind === 'strip' ? 'ساهل+ | إعلان الشريط العلوي' : 'ساهل+ | إعلان نقل الكفالة');
  }
  return params;
}

export function confirmedAdPayment(session, order, live) {
  return session.livemode === live && session.status === 'complete' &&
    session.mode === 'payment' && session.payment_status === 'paid' &&
    session.currency === 'aed' && session.amount_total === order.amount &&
    session.metadata?.order_id === order.id && session.client_reference_id === order.id &&
    typeof session.payment_intent === 'string' && session.payment_intent.startsWith('pi_');
}

export function confirmedAdAuthorization(session, order, intent, live) {
  return session.livemode === live && session.status === 'complete' && session.mode === 'payment' &&
    session.payment_status !== 'paid' && session.currency === 'aed' && session.amount_total === order.amount &&
    session.metadata?.order_id === order.id && session.client_reference_id === order.id &&
    session.payment_intent === intent.id && intent.livemode === live && intent.status === 'requires_capture' &&
    intent.capture_method === 'manual' && intent.currency === 'aed' && intent.amount === order.amount &&
    intent.metadata?.order_id === order.id;
}

export function confirmedAdCapture(session, order, intent, live) {
  return confirmedAdPayment(session, order, live) && intent.id === session.payment_intent &&
    intent.livemode === live && intent.status === 'succeeded' && intent.amount_received === order.amount &&
    intent.currency === 'aed' && (!intent.metadata?.order_id || intent.metadata.order_id === order.id);
}

export async function verifyStripeEvent(raw, header, secret, nowSeconds) {
  const parts = header.split(',').map(part => part.trim().split('=', 2));
  const timestamp = parts.find(([key]) => key === 't')?.[1] ?? '';
  const signatures = parts.filter(([key, value]) => key === 'v1' && /^[a-f0-9]{64}$/i.test(value ?? ''));
  if (!/^\d+$/.test(timestamp) || Math.abs(nowSeconds - Number(timestamp)) > 300 || !signatures.length) return false;
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey('raw', encoder.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['verify']);
  const payload = encoder.encode(timestamp + '.' + raw);
  for (const [, signature] of signatures) {
    const bytes = Uint8Array.from(signature.match(/../g), hex => parseInt(hex, 16));
    if (await crypto.subtle.verify('HMAC', key, bytes, payload)) return true;
  }
  return false;
}
