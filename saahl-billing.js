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
        processing:'Stripe ما زالت تؤكد العملية. لا تبدأ دفعًا جديدًا الآن؛ أعد تحديث حالة الإعلان بعد قليل.',
        pending_review:'لا يمكن الدفع حتى يصبح الإعلان جاهزًا للدفع.',
        manage_subscription:'يمكنك متابعة الاشتراك من زر إدارة الاشتراك.',
        disabled:'حُفظ الطلب بانتظار الدفع. الدفع غير متاح حاليًا، ولن يُرسل الطلب للمراجعة أو النشر.',
        unavailable:'تعذّر بدء الدفع. بقي الطلب محفوظًا بانتظار الدفع ولن يُرسل للمراجعة أو النشر.',
        duration_locked:'تعذّر زيادة المدة. حدّث القائمة للتحقق من حالة الإعلان.',
        retry:'تعذّر إتمام الطلب. حدّث الصفحة قبل إعادة المحاولة.'
      };
      throw new Error(messages[result?.error]||'تعذّر الاتصال ببوابة الدفع. حاول مرة أخرى.');
    }
    return data;
  },
  async redirect(db, body) {
    const {url}=await this.call(db,body);
    const target=new URL(url);
    if(target.protocol!=='https:' || !['checkout.stripe.com','billing.stripe.com'].includes(target.hostname))
      throw new Error('رابط بوابة الدفع غير صالح.');
    // Completing Stripe Checkout is the customer's confirmation. There is no
    // extra SAAHL+ confirmation or capture action after the bank OTP.
    location.assign(target.href);
  },
  async reconcileReturn(db,body){
    const state=new URLSearchParams(location.search).get('billing');
    if(!['return','cancelled'].includes(state))return;
    const notice=document.createElement('aside');
    notice.setAttribute('role','status');
    notice.style.cssText='position:fixed;z-index:99999;inset:12px 12px auto 12px;max-width:520px;margin:auto;background:#fff;color:#29251c;border:1px solid #d9c489;border-radius:10px;padding:10px 14px;box-shadow:0 4px 16px #0002;font:600 13px/1.6 system-ui,sans-serif';
    notice.textContent='نتحقق من حالة عملية الدفع لدى Stripe…';
    document.body.append(notice);
    let tries=0;
    const check=async()=>{
      try{
        const result=await this.call(db,{...body,action:'status'});
        if(result.paid){
          notice.textContent=body.kind==='office'?'تم تأكيد الاشتراك.':'تم تأكيد الدفع وإرسال الإعلان إلى الإدارة للمراجعة.';
          window.dispatchEvent(new CustomEvent('saahl:billing-state-changed',{detail:{kind:body.kind,paid:true}}));
          clearInterval(timer);return;
        }
        if(state==='cancelled'&&!result.hasSession){notice.textContent='لم تكتمل عملية الدفع؛ لم يُرسل الإعلان للمراجعة.';clearInterval(timer);return;}
        if(++tries>=12){notice.textContent='لم يصل تأكيد Stripe بعد. لم نُرسل الإعلان للمراجعة. حدّث الحالة لاحقًا، ولا تبدأ دفعة أخرى.';clearInterval(timer);}
      }catch{
        if(++tries>=12){notice.textContent='تعذّر التحقق الآن. لا تعِد الدفع؛ أعد فتح إدارة الإعلان بعد قليل.';clearInterval(timer);}
      }
    };
    const timer=setInterval(check,2500);
    await check();
  }
};
