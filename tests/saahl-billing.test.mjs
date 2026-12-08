import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import { billingSite, officeTrialEnd, checkoutParameters, confirmedAdAuthorization, confirmedAdCapture, confirmedAdPayment, verifyStripeEvent } from '../supabase/functions/saahl-billing/stripe.mjs';

test('office trial uses two calendar months in the UAE', () => {
  assert.equal(officeTrialEnd(new Date('2027-01-31T01:15:00Z')), Date.parse('2027-03-31T01:15:00Z') / 1000);
  assert.equal(officeTrialEnd(new Date('2026-12-04T20:00:00Z')), Date.parse('2027-02-04T20:00:00Z') / 1000);
});

test('business membership and ad orders create different Stripe Checkout modes', () => {
  const site = 'https://saahl20str-oss.github.io/SAAHL-2/';
  const office = checkoutParameters({kind:'office',id:'office-order',customer:'cus_x',trialEnd:1799988020,checkoutExpires:1799000000},site,'price_paid');
  assert.equal(office.get('mode'),'subscription');
  assert.equal(office.get('line_items[0][price]'),'price_paid');
  assert.equal(office.get('subscription_data[trial_end]'),'1799988020');
  const ad = checkoutParameters({kind:'transfer',id:'ad-order',amount:5700,checkoutExpires:1799000000},site,'unused');
  assert.equal(ad.get('mode'),'payment');
  assert.equal(ad.get('line_items[0][price_data][unit_amount]'),'5700');
  assert.equal(ad.get('payment_intent_data[capture_method]'),'manual');
  assert.equal(ad.get('payment_intent_data[metadata][order_id]'),'ad-order');
  assert.equal(ad.get('success_url'),site+'kafala.html?billing=return#manage');
});

test('ad fulfilment requires the expected order, amount, currency, and payment state', () => {
  const order={id:'ad-order',amount:5700};
  const complete={livemode:false,status:'complete',mode:'payment',payment_status:'paid',currency:'aed',amount_total:5700,metadata:{order_id:order.id},client_reference_id:order.id,payment_intent:'pi_x'};
  assert.equal(confirmedAdPayment(complete,order,false),true);
  for (const change of [{amount_total:9000},{currency:'usd'},{payment_status:'unpaid'},{livemode:true},{client_reference_id:'other'}]) {
    assert.equal(confirmedAdPayment({...complete,...change},order,false),false);
  }
});

test('an authorized card is not treated as paid until explicit capture', () => {
  const order={id:'ad-order',amount:1900};
  const session={livemode:true,status:'complete',mode:'payment',payment_status:'unpaid',currency:'aed',amount_total:1900,
    metadata:{order_id:order.id},client_reference_id:order.id,payment_intent:'pi_auth'};
  const intent={id:'pi_auth',livemode:true,status:'requires_capture',capture_method:'manual',currency:'aed',amount:1900,
    metadata:{order_id:order.id}};
  assert.equal(confirmedAdAuthorization(session,order,intent,true),true);
  assert.equal(confirmedAdPayment(session,order,true),false);
  assert.equal(confirmedAdAuthorization(session,order,{...intent,status:'succeeded'},true),false);
  assert.equal(confirmedAdAuthorization(session,order,{...intent,amount:2000},true),false);
  const capturedSession={...session,payment_status:'paid'};
  assert.equal(confirmedAdCapture(capturedSession,order,{...intent,status:'succeeded',amount_received:1900},true),true);
  assert.equal(confirmedAdCapture(capturedSession,order,intent,true),false);
  assert.equal(confirmedAdCapture(capturedSession,order,{...intent,status:'succeeded',amount_received:2000},true),false);
});

test('Stripe webhook requires an intact body, a valid signature and a recent timestamp', async () => {
  const raw='{"type":"checkout.session.completed"}';
  const now=1799000000;
  const key='whsec_unit_test';
  const signature=createHmac('sha256',key).update(now+'.'+raw).digest('hex');
  const header='t='+now+',v1='+signature;
  assert.equal(await verifyStripeEvent(raw,header,key,now),true);
  assert.equal(await verifyStripeEvent(raw+' ',header,key,now),false);
  assert.equal(await verifyStripeEvent(raw,header,key,now+301),false);
  assert.equal(await verifyStripeEvent(raw,header,'another_key',now),false);
});

test('Stripe sandbox stays separate from the production site and database', () => {
  const preview = 'https://preview.example.com/billing';
  const testDb = 'https://test-project.supabase.co';
  assert.equal(billingSite('test',preview,testDb),preview+'/');
  assert.equal(billingSite('test','https://saahl20str-oss.github.io/preview/',testDb),null);
  assert.equal(billingSite('test',preview,'https://hkfxikmpfgixrbrboxeb.supabase.co'),null);
  assert.equal(billingSite('test','https://preview.example.com/?value=secret',testDb),null);
  assert.equal(billingSite('test','',testDb),null);
  assert.equal(billingSite('live',preview,testDb),'https://saahl20str-oss.github.io/SAAHL-2/');
});
