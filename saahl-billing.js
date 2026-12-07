'use strict';

window.SaahlBilling = {
  async enabled(db) {
    const {data,error}=await db.rpc('saahl_billing_enabled');
    return !error && data===true;
  },
  async call(db, body) {
    const {data,error}=await db.functions.invoke('saahl-billing',{body});
    if(error){
      const result=await error.context?.json?.().catch(()=>null);
      const messages={
        processing:'جارٍ التحقق من الدفعة. أعد فتح الصفحة بعد قليل.',
        pending_review:'يصبح الدفع متاحًا بعد مراجعة الإدارة.',
        manage_subscription:'يمكنك متابعة الاشتراك من زر إدارة الاشتراك.',
        disabled:'حُفظ الطلب بانتظار الدفع. الدفع غير متاح لهذا الحساب حاليًا، ولن يُرسل الطلب للمراجعة أو النشر.',
        unavailable:'حُفظ الطلب بانتظار الدفع. تعذّر بدء عملية الدفع؛ لن يُرسل الطلب للمراجعة أو النشر قبل تأكيد الدفعة.',
        duration_locked:'تعذّر زيادة المدة. حدّث القائمة للتأكد من أن الإعلان ما زال قيد المراجعة وأن المدة الجديدة أطول.',
        retry:'أعد المحاولة بعد لحظات.'
      };
      throw new Error(messages[result?.error]||'تعذّر الاتصال ببوابة الدفع. حاول مرة أخرى.');
    }
    return data;
  },
  async redirect(db, body) {
    const checkout=body.action==='checkout';
    const paymentTab=checkout?this.paymentTab:null;
    this.paymentTab=null;
    const tab=checkout?(paymentTab||window.open('about:blank','_blank')):null;
    if(tab)tab.opener=null;
    try{
      const {url}=await this.call(db,body);
      const target=new URL(url);
      if(target.protocol!=='https:' || !['checkout.stripe.com','billing.stripe.com'].includes(target.hostname)){
        throw new Error('رابط بوابة الدفع غير صالح.');
      }
      if(tab){tab.location.replace(target.href);this.showCancel(db,body);}
      else if(checkout){this.showCancel(db,body,target.href);}
      else location.assign(target.href);
    }catch(error){
      if(tab&&!tab.closed)tab.close();
      throw error;
    }
  },
  showCancel(db,body,url=''){
    if(!body||body.action!=='checkout')return;
    let panel=document.getElementById('saahlCheckoutControl');
    if(!panel){
      panel=document.createElement('aside');panel.id='saahlCheckoutControl';
      panel.setAttribute('role','status');
      panel.style.cssText='position:fixed;z-index:99999;inset:auto 16px 16px 16px;max-width:560px;margin:auto;background:#171717;color:#fff;border:1px solid #c9a84c;border-radius:14px;padding:14px 16px;box-shadow:0 10px 32px #0004;font:600 14px/1.7 system-ui,sans-serif;display:flex;gap:10px;align-items:center;justify-content:space-between;flex-wrap:wrap';
      document.body.append(panel);
    }
    panel.replaceChildren();
    const label=document.createElement('span');label.textContent='أكمل الدفع في نافذة Stripe. إذا ألغيت العملية، اضغط «إلغاء الدفع» هنا.';
    panel.append(label);
    let open=null;
    if(url){
      open=document.createElement('a');open.href=url;open.target='_blank';open.rel='noopener noreferrer';open.textContent='فتح Stripe';
      open.style.cssText='color:#171717;background:#c9a84c;padding:8px 12px;border-radius:8px;text-decoration:none';panel.append(open);
    }
    const cancel=document.createElement('button');cancel.type='button';cancel.textContent='إلغاء الدفع';
    cancel.style.cssText='background:transparent;color:#fff;border:1px solid #bbb;border-radius:8px;padding:8px 12px;font:inherit;cursor:pointer';
    cancel.onclick=async()=>{
      cancel.disabled=true;label.textContent='يتحقق النظام من حالة الدفع لدى Stripe…';
      try{
        const result=await this.call(db,{...body,action:'cancel'});
        if(result.paid){label.textContent=body.kind==='office'?'تم تأكيد الاشتراك. لا تبدأ عملية دفع أخرى.':'تم تأكيد الدفع. طلبك محفوظ، ولا تعِد الدفع.';cancel.remove();if(open)open.remove();window.dispatchEvent(new CustomEvent('saahl:billing-state-changed',{detail:{kind:body.kind}}));}
        else if(result.cancelled){label.textContent=body.kind==='office'?'تم إلغاء جلسة الاشتراك قبل التحصيل. يمكنك بدء الاشتراك لاحقًا من لوحة المكتب.':'انتهت جلسة الدفع. لم يُرسل الإعلان للمراجعة. يمكنك استكمال الدفع لاحقًا للطلب نفسه.';cancel.remove();if(open)open.remove();window.dispatchEvent(new CustomEvent('saahl:billing-state-changed',{detail:{kind:body.kind}}));}
        else{label.textContent='ما زالت Stripe تتحقق من العملية. لا تعِد الدفع الآن؛ حدّث الحالة بعد قليل.';cancel.disabled=false;}
      }catch(error){label.textContent=error.message||'تعذّر التحقق. لا تعِد الدفع الآن، وحاول تحديث الحالة لاحقًا.';cancel.disabled=false;}
    };
    panel.append(cancel);
  },
  prepareCheckoutTab(){
    this.paymentTab=window.open('about:blank','_blank');
    if(this.paymentTab)this.paymentTab.opener=null;
    return this.paymentTab;
  }
};
