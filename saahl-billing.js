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
    const {url}=await this.call(db,body);
    const target=new URL(url);
    if(target.protocol!=='https:' || !['checkout.stripe.com','billing.stripe.com'].includes(target.hostname)){
      throw new Error('رابط بوابة الدفع غير صالح.');
    }
    location.assign(target.href);
  }
};
