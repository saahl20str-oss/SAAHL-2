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
        not_authorized:'لم يكتمل التحقق من البطاقة بعد؛ لم يتم تحصيل المبلغ.',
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
      if(tab){tab.location.replace(target.href);this.showCancel(db,body,'',tab);}
      else if(checkout){this.showCancel(db,body,target.href,null);}
      else location.assign(target.href);
    }catch(error){
      if(tab&&!tab.closed)tab.close();
      throw error;
    }
  },
  showCancel(db,body,url='',checkoutTab=null){
    if(!body||body.action!=='checkout')return;
    let panel=document.getElementById('saahlCheckoutControl');
    if(!panel){
      panel=document.createElement('aside');panel.id='saahlCheckoutControl';
      panel.setAttribute('role','status');
      panel.style.cssText='position:fixed;z-index:99999;inset:auto 16px 16px 16px;max-width:560px;margin:auto;background:#171717;color:#fff;border:1px solid #c9a84c;border-radius:14px;padding:14px 16px;box-shadow:0 10px 32px #0004;font:600 14px/1.7 system-ui,sans-serif;display:flex;gap:10px;align-items:center;justify-content:space-between;flex-wrap:wrap';
      document.body.append(panel);
    }
    if(this.pollTimer)clearInterval(this.pollTimer);
    if(this.closeTimer)clearInterval(this.closeTimer);
    let trackedTab=checkoutTab;
    panel.replaceChildren();
    const label=document.createElement('span');label.textContent=body.kind==='office'
      ?'أكمل إعداد الاشتراك في نافذة Stripe. إذا ألغيت العملية، اضغط «إلغاء الدفع» هنا.'
      :'أكمل التحقق من البطاقة في Stripe. لا يتم التحصيل النهائي إلا بعد تأكيدك هنا. إذا ألغيت، اضغط «إلغاء الدفع».';
    panel.append(label);
    let open=null;
    if(url){
      open=document.createElement('a');open.href=url;open.target='_blank';open.rel='noopener noreferrer';open.textContent='فتح Stripe';
      open.style.cssText='color:#171717;background:#c9a84c;padding:8px 12px;border-radius:8px;text-decoration:none';
      open.addEventListener('click',event=>{const popup=window.open(url,'_blank');if(popup){event.preventDefault();popup.opener=null;trackedTab=popup;}});
      panel.append(open);
    }
    const style='border-radius:8px;padding:8px 12px;font:inherit;cursor:pointer';
    const confirm=document.createElement('button');confirm.type='button';confirm.textContent='تأكيد الدفع وإرسال الإعلان';
    confirm.hidden=true;confirm.style.cssText=style+';background:#c9a84c;color:#171717;border:0;font-weight:700';
    confirm.onclick=async()=>{
      confirm.disabled=true;label.textContent='يجري تحصيل الدفعة والتحقق منها لدى Stripe…';
      try{
        const result=await this.call(db,{...body,action:'confirm'});
        if(result.paid){label.textContent='تم التحصيل وتأكيد الدفع. أُرسل الإعلان للإدارة للمراجعة.';confirm.remove();cancel.remove();if(open)open.remove();if(this.pollTimer)clearInterval(this.pollTimer);if(this.closeTimer)clearInterval(this.closeTimer);window.dispatchEvent(new CustomEvent('saahl:billing-state-changed',{detail:{kind:body.kind}}));}
        else{label.textContent='لم يصل تأكيد التحصيل بعد. لا تبدأ دفعة أخرى؛ أعد تحديث الحالة بعد قليل.';confirm.disabled=false;}
      }catch(error){label.textContent=error.message||'تعذّر تأكيد التحصيل. لا تعِد الدفع؛ حدّث الحالة بعد قليل.';confirm.disabled=false;}
    };
    panel.append(confirm);
    const cancel=document.createElement('button');cancel.type='button';cancel.textContent='إلغاء الدفع';
    cancel.style.cssText=style+';background:transparent;color:#fff;border:1px solid #bbb';
    cancel.onclick=async()=>{
      cancel.disabled=true;label.textContent='يتحقق النظام من حالة الدفع لدى Stripe…';
      try{
        const result=await this.call(db,{...body,action:'cancel'});
        if(result.paid){label.textContent=body.kind==='office'?'تم تأكيد الاشتراك. لا تبدأ عملية دفع أخرى.':'تم تحصيل الدفع مسبقًا وتأكيده. طلبك محفوظ، ولا تعِد الدفع.';cancel.remove();confirm.remove();if(open)open.remove();if(this.pollTimer)clearInterval(this.pollTimer);if(this.closeTimer)clearInterval(this.closeTimer);window.dispatchEvent(new CustomEvent('saahl:billing-state-changed',{detail:{kind:body.kind}}));}
        else if(result.cancelled){label.textContent=result.authorizationReleased?'أُلغي التفويض لدى Stripe ولم تُحصّل الدفعة. قد يتأخر رفع الحجز الظاهر في البنك حسب البنك المُصدر.':'أُلغيت جلسة الدفع قبل التحصيل. لم يُرسل الإعلان للمراجعة.';cancel.remove();confirm.remove();if(open)open.remove();if(this.pollTimer)clearInterval(this.pollTimer);if(this.closeTimer)clearInterval(this.closeTimer);window.dispatchEvent(new CustomEvent('saahl:billing-state-changed',{detail:{kind:body.kind}}));}
        else{label.textContent='ما زالت Stripe تتحقق من العملية. لا تعِد الدفع الآن؛ حدّث الحالة بعد قليل.';cancel.disabled=false;}
      }catch(error){label.textContent=error.message||'تعذّر التحقق. لا تعِد الدفع الآن، وحاول تحديث الحالة لاحقًا.';cancel.disabled=false;}
    };
    panel.append(cancel);
    if(body.kind!=='office'){
      this.pollTimer=setInterval(async()=>{
        if(!panel.isConnected){clearInterval(this.pollTimer);return;}
        try{
          const state=await this.call(db,{...body,action:'status'});
          if(state.paid){label.textContent='تم تأكيد الدفعة. طلبك محفوظ ولا تعِد الدفع.';confirm.remove();cancel.remove();if(open)open.remove();clearInterval(this.pollTimer);window.dispatchEvent(new CustomEvent('saahl:billing-state-changed',{detail:{kind:body.kind}}));}
          else if(state.authorized){confirm.hidden=false;label.textContent='تحققت البطاقة. لم يتم التحصيل النهائي؛ قد يظهر حجز مؤقت في البنك. اضغط «تأكيد الدفع وإرسال الإعلان» لإتمام التحصيل، أو «إلغاء الدفع» لإلغاء التفويض.';}
        }catch{}
      },4000);
      let cancelling=false;
      this.closeTimer=setInterval(async()=>{
        if(cancelling||!trackedTab)return;
        let shouldCancel=trackedTab.closed;
        if(!shouldCancel){
          try{const returned=new URL(trackedTab.location.href);shouldCancel=returned.origin===location.origin&&returned.searchParams.get('billing')==='cancelled';}catch{}
        }
        if(!shouldCancel)return;
        cancelling=true;label.textContent='أُغلقت نافذة Stripe؛ يجري إلغاء أي تفويض غير محصّل والتحقق من حالة الدفعة…';
        try{
          const result=await this.call(db,{...body,action:'cancel'});
          if(result.paid){label.textContent='تم تحصيل الدفعة قبل إغلاق Stripe، والطلب محفوظ. لا تعِد الدفع.';confirm.remove();cancel.remove();if(open)open.remove();if(this.pollTimer)clearInterval(this.pollTimer);clearInterval(this.closeTimer);window.dispatchEvent(new CustomEvent('saahl:billing-state-changed',{detail:{kind:body.kind}}));}
          else if(result.cancelled){label.textContent=result.authorizationReleased?'أُلغي التفويض غير المحصّل لدى Stripe. قد يحتاج البنك بعض الوقت لرفع الحجز المؤقت.':'أُلغيت جلسة الدفع؛ لم يُرسل الإعلان للمراجعة.';confirm.remove();cancel.remove();if(open)open.remove();if(this.pollTimer)clearInterval(this.pollTimer);clearInterval(this.closeTimer);window.dispatchEvent(new CustomEvent('saahl:billing-state-changed',{detail:{kind:body.kind}}));}
          else{label.textContent='Stripe ما زالت تحسم حالة العملية. لا تعِد الدفع؛ اضغط «إلغاء الدفع» للتحقق مرة أخرى.';cancelling=false;}
        }catch(error){label.textContent=error.message||'تعذّر إلغاء التفويض الآن. لا تعِد الدفع؛ اضغط «إلغاء الدفع» لإعادة التحقق.';cancelling=false;}
      },800);
    }
  },
  prepareCheckoutTab(){
    this.paymentTab=window.open('about:blank','_blank');
    if(this.paymentTab)this.paymentTab.opener=null;
    return this.paymentTab;
  }
};

if(new URLSearchParams(location.search).get('billing')==='return'){
  window.addEventListener('DOMContentLoaded',()=>{
    const notice=document.createElement('aside');
    notice.setAttribute('role','status');
    notice.style.cssText='position:fixed;z-index:99999;inset:16px 16px auto 16px;max-width:620px;margin:auto;background:#171717;color:#fff;border:1px solid #c9a84c;border-radius:12px;padding:14px 16px;box-shadow:0 10px 32px #0004;font:600 14px/1.7 system-ui,sans-serif';
    notice.textContent=location.pathname.endsWith('office.html')
      ?'تم الرجوع من Stripe. راجع حالة اشتراك المكتب في هذه الصفحة.'
      :'تم التحقق من البطاقة فقط؛ لم يتم التحصيل النهائي بعد. ارجع إلى النافذة التي بدأت منها الدفع واضغط «تأكيد الدفع وإرسال الإعلان»، أو «إلغاء الدفع». لا تكرر العملية.';
    document.body.append(notice);
  });
}
