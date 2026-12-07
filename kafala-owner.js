(() => {
  const el = id => document.getElementById(id);
  const fields = {
    worker_name: 'wName', nationality: 'wNat', age: 'wAge', profession: 'wProf',
    experience_years: 'wExp', monthly_salary: 'wSalary', religion: 'wReligion',
    current_status: 'wStatus', emirate: 'wEmirate', reason: 'wReason',
    contact_phone: 'wContact', sponsor_display_name: 'sponsorDisplayName'
  };
  const labels = {
    nationality: 'الجنسية', age: 'العمر', experience_years: 'الخبرة', monthly_salary: 'الراتب الشهري',
    religion: 'الديانة', current_status: 'الوضع الحالي', contact_phone: 'رقم التواصل',
    sponsor_display_name: 'اسم الكفيل', skills: 'المهارات', reason: 'سبب النقل'
  };
  const customFields = new Set(['wNat', 'wProf', 'wStatus']);
  const validPin = value => /^[0-9]{6}$/.test(value);
  const numberFrom = value => toEnglishDigits(value).trim().replace(/[\s-]/g, '').toUpperCase();
  const validNumber = value => /^(?:[0-9]{8}|[0-9A-F]{16})$/.test(value);
  const recentKey = 'saahl2-kafala-request-numbers';
  let requestKey;
  let reservation;
  let requestNumber;
  let submittedNumber;
  let owner;
  let loginTimer;
  let viewVersion = 0;

  function message(id, value) {
    el(id).textContent = value;
  }

  function statusText(active, status, endsAt) {
    if (status === 'approved' && endsAt && Date.parse(endsAt) <= Date.now()) return 'منتهي';
    if (active) return 'منشور';
    if (status === 'approved') return 'موقوف';
    if (status === 'rejected') return 'مرفوض';
    return 'بانتظار مراجعة الإدارة';
  }

  function savedNumbers() {
    try {
      const numbers = JSON.parse(localStorage.getItem(recentKey) || '[]');
      return Array.isArray(numbers) ? numbers.filter(value => typeof value === 'string' && validNumber(value)) : [];
    } catch { return []; }
  }

  function renderSavedNumbers() {
    const numbers = savedNumbers();
    el('ownerRecent').hidden = !numbers.length;
    el('ownerRecentNumbers').replaceChildren(new Option('اختر رقم طلب', ''), ...numbers.map(number => new Option(number, number)));
    return numbers;
  }

  function updateSavedNumbers(number, removedNumber) {
    const numbers = savedNumbers().filter(value => value !== number && value !== removedNumber);
    if (number) numbers.unshift(number);
    try { localStorage.setItem(recentKey, JSON.stringify(numbers.slice(0, 12))); } catch { /* Optional browser storage */ }
    renderSavedNumbers();
  }

  async function copyNumber(inputId, messageId) {
    const input = el(inputId);
    try {
      await navigator.clipboard.writeText(input.value);
      message(messageId, 'تم نسخ رقم الطلب.');
    } catch {
      input.focus();
      input.select();
      message(messageId, 'تم تحديد الرقم. انسخه يدويًا.');
    }
  }

  async function reserveNumber() {
    if (requestNumber) return requestNumber;
    if (reservation) return reservation;
    requestKey ||= crypto.randomUUID();
    el('retryReservedNumber').hidden = true;
    message('reserveNumberStatus', '');
    reservation = (async () => {
      const {data,error} = await _db.rpc('kafala_reserve_number', {p_request:requestKey});
      if (error || !validNumber(data)) {
        message('reserveNumberStatus', 'تعذّر تجهيز رقم الطلب.');
        el('retryReservedNumber').hidden = false;
        return null;
      }
      requestNumber = data;
      el('reservedNumber').value = data;
      el('copyReservedNumber').disabled = false;
      return data;
    })();
    try { return await reservation; }
    finally { reservation = null; }
  }

  el('retryReservedNumber').onclick = reserveNumber;
  el('ownerCopyNumber').onclick = () => copyNumber('ownerNumberInfo','ownerCopyStatus');
  el('ownerPhoto').onerror = () => { el('ownerPhotoFrame').hidden = true; };
  el('copyReservedNumber').onclick = () => copyNumber('reservedNumber','reserveNumberStatus');
  el('createOwnerPin').addEventListener('focus', reserveNumber);
  el('ownerRecentNumbers').onchange = event => {
    if (!event.target.value) return;
    el('ownerNumber').value = event.target.value;
    el('ownerPin').focus();
  };

  function setOwnerForm(editing) {
    editingKafala = editing;
    for (const id of ['kafalaPricing', 'kafalaTerms', 'kafalaAgree', 'kafalaPinFields']) el(id).hidden = editing;
    el('kafalaCancelEdit').hidden = !editing;
    el('formContent').style.display = '';
    el('formSuccess').classList.remove('show');
    message('kafalaFormTitle', editing ? 'تعديل الإعلان' : 'أضف عاملك للقائمة');
    message('kafalaFormSubtitle', editing ? 'تراجع الإدارة التعديلات قبل نشرها.' : 'ادفع رسوم الإعلان عبر Stripe لإرساله إلى الإدارة للمراجعة. يبدأ عرض الإعلان بعد الاعتماد.');
    message('kafala-pay-btn', editing ? 'إرسال التعديل للمراجعة' : 'ادفع وأرسل الإعلان للمراجعة');
    message('kafala-pay-msg', '');
  }

  function fillFields(values = {}) {
    for (const [key, id] of Object.entries(fields)) {
      const input = el(id);
      const value = String(values[key] ?? '');
      const custom = value && customFields.has(id) && !Array.from(input.options).some(option => option.value === value);
      input.value = custom ? '__other__' : value;
      if (customFields.has(id)) {
        const other = el(id + 'Other');
        other.value = custom ? value : '';
        other.required = Boolean(custom);
        other.style.display = custom ? 'block' : 'none';
      }
      setErr(id, false);
    }
    const extras = new Set(values.skills || []);
    for (const chip of el('skillsWrap').querySelectorAll('.skill-chip')) {
      const selected = extras.delete(chip.textContent.trim());
      chip.classList.toggle('on', selected);
      chip.setAttribute('aria-pressed', String(selected));
    }
    el('wExtraSkills').value = Array.from(extras).join(', ');
    message('skillsSelected', values.skills?.length ? 'المهارات المختارة (' + values.skills.length + ')' : 'اضغط على أي مهارة لاختيارها.');
    selectedPhotoFile = null;
    el('page-form').querySelector('input[type=file]').value = '';
    showKafalaPhoto(safeKafalaImageUrl(values.worker_photo_url));
    el('publishWorkerPhoto').checked = values.publish_worker_photo === true;
    el('publishWorkerDetails').checked = values.publish_worker_details === true;
    el('allowTransferWhatsapp').checked = values.whatsapp_contact_allowed === true;
  }

  async function readPhoto() {
    let image, bitmap, photoUrl;
    try {
      if (typeof createImageBitmap === 'function') {
        try { bitmap = await createImageBitmap(selectedPhotoFile); } catch { /* Use Safari-safe fallback */ }
      }
      if (bitmap) {
        image = bitmap;
      } else {
        photoUrl = URL.createObjectURL(selectedPhotoFile);
        image = new Image();
        await new Promise((resolve, reject) => {
          image.onload = resolve;
          image.onerror = reject;
          image.src = photoUrl;
        });
      }
      const canvas = document.createElement('canvas');
      const scale = Math.min(1, 1000 / Math.max(image.width, image.height));
      canvas.width = Math.max(1, Math.round(image.width * scale));
      canvas.height = Math.max(1, Math.round(image.height * scale));
      const context = canvas.getContext('2d', {alpha: false});
      if (!context) throw new Error('Canvas unavailable');
      context.drawImage(image, 0, 0, canvas.width, canvas.height);
      const photo = canvas.toDataURL('image/jpeg', 0.82);
      if (!safeKafalaImageUrl(photo)) throw new Error('Invalid image');
      return photo;
    } catch {
      throw new Error('تعذّرت معالجة الصورة. اختر صورة أخرى.');
    } finally {
      if (bitmap) bitmap.close();
      if (photoUrl) URL.revokeObjectURL(photoUrl);
    }
  }

  async function collectFields() {
    const values = {};
    for (const [key, id] of Object.entries(fields)) {
      const raw = customFields.has(id) ? kafalaFieldValue(id) : el(id).value.trim();
      values[key] = ['age', 'experience_years', 'monthly_salary'].includes(key) ? (raw === '' ? null : Number(raw)) : raw || null;
    }
    values.skills = collectSkills();
    values.publish_worker_photo = el('publishWorkerPhoto').checked;
    values.publish_worker_details = el('publishWorkerDetails').checked;
    values.whatsapp_contact_allowed = el('allowTransferWhatsapp').checked;
    const phone = (values.contact_phone || '').replace(/[^+0-9]/g,'');
    if (values.whatsapp_contact_allowed
        && !/^(0(?:5[0-9]{8}|[234679][0-9]{7})|(?:[+]|00)?971(?:5[0-9]{8}|[234679][0-9]{7})|(?:[+]|00)(?!971)[1-9][0-9]{7,14})$/.test(phone)) {
      throw new Error('أدخل رقم واتساب إماراتيًا صحيحًا أو رقمًا دوليًا يبدأ بمفتاح الدولة.');
    }
    if (values.publish_worker_photo && !selectedPhotoFile
        && !safeKafalaImageUrl(owner?.data?.fields?.worker_photo_url).startsWith('data:image/')) {
      throw new Error('أرفق صورة العامل لتفعيل نشرها، أو اترك خيار نشر الصورة غير محدد.');
    }
    if (selectedPhotoFile) values.worker_photo_url = await readPhoto();
    return values;
  }

  // New transfer ads are saved privately, then sent directly to Stripe.
  if(!editingKafala)message('kafala-pay-btn','ادفع وأرسل الإعلان للمراجعة');

  async function showTransferBilling(session){
    const pay=el('transferBillingCheckout');
    const status=el('transferBillingStatus');
    pay.hidden=true;
    status.hidden=true;
    if(!session.data.payment_required||session.data.requested_changes||session.data.active||session.data.expired||
      !['pending_review','approved'].includes(session.data.status))return;
    const args={kind:'transfer',number:session.number,pin:session.pin};
    try{
      const result=await SaahlBilling.call(_db,{...args,action:'status'});
      if(owner!==session||!result.canCheckout)return;
      if(result.paid){
        const refreshed=await manage(session.number,session.pin,'open');
        if(owner===session)showOwner(refreshed);
        return;
      }
      status.hidden=false;
      status.textContent=(session.data.status==='approved'?'تم اعتماد الإعلان. ':'سيُراجع الإعلان بعد تأكيد الدفعة. ')+
        'إجمالي الإعلان '+result.amount/100+' درهمًا.';
      pay.hidden=false;
      pay.disabled=false;
      pay.onclick=async()=>{
        pay.disabled=true;
        try{await SaahlBilling.redirect(_db,{...args,action:'checkout'});}
        catch(error){if(owner===session){status.textContent=error.message;pay.disabled=false;}}
      };
    }catch{ /* Older ads keep the normal management view. */ }
  }

  function showOwner(data, note = '') {
    owner.data = data;
    void showTransferBilling(owner);
    el('ownerLogin').hidden = true;
    el('ownerPanel').hidden = false;
    el('ownerChangeForm').hidden = true;
    el('ownerChange').setAttribute('aria-expanded', 'false');
    const ad = data.fields;
    message('ownerName', ad.worker_name);
    const summary = [ad.profession, ad.emirate].filter(Boolean).join(' · ');
    message('ownerSummary', summary);
    el('ownerSummary').hidden = !summary;
    const needsChanges=Boolean(data.requested_changes);
    const awaitingPayment=!data.active&&!data.expired&&data.payment_required&&['pending_review','approved'].includes(data.status);
    message('ownerStatus', needsChanges?'مطلوب تعديل':awaitingPayment?'بانتظار الدفع':statusText(data.active, data.status, data.ends_at));
    const decision=needsChanges?'طلبت الإدارة تعديل إعلانك. '+data.requested_changes
      :data.active?'اعتمدت الإدارة إعلانك وهو منشور الآن.'
      :awaitingPayment&&data.status==='approved'?'اعتمدت الإدارة إعلانك. سيُنشر بعد تأكيد الدفع.'
      :data.status==='pending_review'&&data.payment_status==='paid'?'تم الدفع. إعلانك بانتظار مراجعة الإدارة.'
      :data.payment_status==='refund_pending'?'لم تعتمد الإدارة الإعلان. ستتواصل معك لاستكمال رد الرسوم.'
      :data.payment_status==='refunded'?'سجّلت الإدارة رد رسوم الإعلان.':'';
    message('ownerDecisionNotice', decision);
    el('ownerDecisionNotice').hidden=!decision;
    el('ownerStatus').dataset.state = data.expired ? 'expired' : data.active ? 'active' : 'review';
    el('ownerExpiry').hidden = !data.ends_at;
    message('ownerExpiryDate', data.ends_at ? formatArabicDate(data.ends_at) : '');
    const draft = needsChanges?'':({pending:'التعديل بانتظار المراجعة', rejected:'التعديل مرفوض'}[data.draft_status] || '');
    message('ownerDraftNotice', draft);
    el('ownerDraftNotice').hidden = !draft;
    el('ownerNumberInfo').value = data.request_number;
    message('ownerCopyStatus', '');
    const rejectedDeletion = data.status === 'rejected' && !data.active && data.draft_status !== 'pending' && data.payment_status !== 'refund_pending';
    const canDelete = Boolean(data.expired || rejectedDeletion);
    el('ownerDelete').hidden = !canDelete;
    el('ownerDelete').textContent = rejectedDeletion ? 'حذف الطلب المرفوض' : 'حذف الإعلان المنتهي';
    el('ownerExpiredNotice').hidden = !canDelete;
    el('ownerExpiredNotice').textContent = rejectedDeletion
      ? 'تم رفض الإعلان ولم يُنشر. يمكنك حذفه نهائيًا من هنا.'
      : 'انتهت فترة الإعلان وهو غير ظاهر للزوار. يمكنك حذفه من هنا.';
    el('ownerEdit').hidden = Boolean(data.expired||['refund_pending','refunded'].includes(data.payment_status));
    const photo = safeKafalaImageUrl(ad.worker_photo_url);
    el('ownerPhotoFrame').hidden = !photo;
    if (photo) el('ownerPhoto').src = photo;
    else el('ownerPhoto').removeAttribute('src');
    const detail = el('ownerDetails');
    detail.replaceChildren();
    for (const [key, label] of Object.entries(labels)) {
      const value = ad[key];
      if (value == null || value === '' || (Array.isArray(value) && !value.length)) continue;
      const item = document.createElement('div');
      const dt = document.createElement('dt');
      dt.textContent = label;
      const dd = document.createElement('dd');
      dd.textContent = Array.isArray(value) ? value.join('، ') : value;
      if (key === 'contact_phone') dd.dir = 'ltr';
      if (key === 'monthly_salary') dd.textContent = Number(value).toLocaleString('en-AE') + ' درهم';
      if (key === 'reason' || key === 'skills') item.classList.add('owner-detail-wide');
      item.append(dt, dd);
      detail.append(item);
    }
    el('ownerDetailsSection').hidden = !detail.childElementCount;
    message('ownerMessage', note);
    showPage('manage');
  }

  function closeOwner(note = '') {
    viewVersion++;
    clearTimeout(loginTimer);
    owner = null;
    el('ownerPin').value = '';
    el('ownerPanel').hidden = true;
    el('ownerChangeForm').reset();
    el('ownerChangeForm').hidden = true;
    el('ownerPhoto').removeAttribute('src');
    el('ownerDetails').replaceChildren();
    el('ownerNumberInfo').value = '';
    message('ownerCopyStatus', '');
    message('ownerName', '');
    message('ownerStatus', '');
    el('ownerLogin').hidden = false;
    if (editingKafala) {
      setOwnerForm(false);
      fillFields();
    }
    message('ownerMessage', note);
  }

  const feedback = {
    invalid: 'تحقق من رقم الطلب والرمز السري.',
    locked: 'تم إيقاف المحاولات مؤقتًا. حاول مرة أخرى بعد 15 دقيقة.',
    closed: 'أُغلق هذا الطلب بعد الرفض. تابع حالة رد الرسوم من هنا.',
    changed: 'تم تحديث الإعلان منذ فتحه. أغلق الطلب وافتحه مجددًا قبل التعديل.',
    not_expired: 'الحذف متاح بعد انتهاء فترة الإعلان.',
    not_deletable: 'الحذف متاح للطلب المرفوض أو الإعلان المنتهي فقط، وبعد انتهاء أي مراجعة معلّقة.',
    invalid_pin: 'أدخل رمزًا سريًا من 6 أرقام.'
  };

  async function manage(number, pin, action, options = {}) {
    const {data, error} = await _db.rpc('kafala_manage_request', {p_number:number, p_pin:pin, p_action:action, ...options});
    if (error) throw new Error(action === 'edit'
      ? 'تعذّر حفظ التعديل. تحقق من البيانات وحاول مرة أخرى.'
      : 'تعذّر الاتصال. حاول مرة أخرى.');
    if (data.error) throw new Error(feedback[data.error] || 'تعذّر إتمام العملية. حاول مرة أخرى.');
    return data;
  }

  el('ownerLogin').addEventListener('submit', async event => {
    event.preventDefault();
    const number = numberFrom(el('ownerNumber').value);
    const pin = el('ownerPin').value;
    if (!validNumber(number) || !validPin(pin)) return message('ownerMessage', feedback.invalid);
    const button = event.submitter;
    const version = viewVersion;
    button.disabled = true;
    message('ownerMessage', 'جارٍ فتح الطلب…');
    try {
      const data = await manage(number, pin, 'open');
      if (version !== viewVersion) return;
      el('ownerPin').value = '';
      owner = {number:data.request_number, pin, data};
      el('ownerNumber').value = data.request_number;
      updateSavedNumbers(data.request_number, number);
      clearTimeout(loginTimer);
      loginTimer = setTimeout(() => {
        const showingOwner = el('page-manage').classList.contains('on') || editingKafala;
        closeOwner('انتهت جلسة إدارة الإعلان. أدخل الرمز مجددًا.');
        if (showingOwner) showPage('manage');
      }, 15 * 60 * 1000);
      showOwner(data);
    } catch (error) {
      if (version === viewVersion) message('ownerMessage', error.message);
    } finally { button.disabled = false; }
  });

  el('ownerLogout').onclick = () => closeOwner();
  el('ownerDelete').onclick = async () => {
    const session = owner;
    if (!session) return;
    const rejected = session.data.status === 'rejected' && !session.data.active;
    if (!confirm(rejected
      ? 'تم رفض طلبك. هل تريد حذفه نهائيًا؟ لا يمكن التراجع عن الحذف.'
      : 'انتهت فترة الإعلان. هل تريد حذف الإعلان نهائيًا؟ لا يمكن التراجع عن الحذف.')) return;
    const button = el('ownerDelete');
    button.disabled = true;
    try {
      if (rejected) {
        const {data, error} = await _db.rpc('kafala_delete_rejected_owner', {
          p_number: session.number, p_pin: session.pin
        });
        if (error) throw new Error('تعذّر حذف الطلب المرفوض. حاول مرة أخرى.');
        if (data?.error) throw new Error(feedback[data.error] || 'لا يمكن حذف هذا الطلب حاليًا.');
        if (!data?.deleted) throw new Error('لم يتم تأكيد الحذف.');
      } else {
        await manage(session.number,session.pin,'delete');
      }
      updateSavedNumbers(null,session.number);
      if (session !== owner) return;
      closeOwner(rejected ? 'تم حذف الطلب المرفوض.' : 'تم حذف الإعلان المنتهي.');
      el('ownerNumber').value = '';
      history.replaceState(null,'','#manage');
    } catch (error) {
      if (session === owner) message('ownerMessage',error.message);
    } finally { button.disabled = false; }
  };
  el('ownerRefresh').onclick = async () => {
    if (!owner) return;
    const session=owner;
    const button=el('ownerRefresh');
    button.disabled=true;
    try {
      const data=await manage(session.number,session.pin,'open');
      if(owner===session)showOwner(data);
    } catch(error) {
      if(owner===session)message('ownerMessage',error.message);
    } finally {button.disabled=false;}
  };
  window.addEventListener('saahl:billing-state-changed', event => {
    if(event.detail?.kind==='transfer'&&owner)void el('ownerRefresh').click();
  });
  el('ownerEdit').onclick = () => {
    setOwnerForm(true);
    fillFields(owner.data.fields);
    showPage('form');
  };
  el('kafalaCancelEdit').onclick = () => {
    setOwnerForm(false);
    showOwner(owner.data);
  };
  el('ownerChange').onclick = () => {
    const form = el('ownerChangeForm');
    form.hidden = !form.hidden;
    el('ownerChange').setAttribute('aria-expanded', String(!form.hidden));
    if (!form.hidden) el('newOwnerPin').focus();
  };
  el('ownerChangeForm').addEventListener('submit', async event => {
    event.preventDefault();
    const pin = el('newOwnerPin').value;
    if (!validPin(pin) || pin !== el('newOwnerPinAgain').value) {
      return message('ownerMessage', 'أدخل 6 أرقام متطابقة في خانتي الرمز.');
    }
    const session = owner;
    const button = event.submitter;
    button.disabled = true;
    try {
      const data = await manage(session.number, session.pin, 'change_pin', {p_new_pin:pin});
      if (session !== owner) return;
      owner.pin = pin;
      event.target.reset();
      showOwner(data, 'تم تغيير الرمز السري.');
    } catch (error) {
      if (session === owner) message('ownerMessage', error.message);
    } finally { button.disabled = false; }
  });

  window.newKafalaAd = () => {
    if (el('kafala-pay-btn').disabled) return;
    closeOwner();
    setOwnerForm(false);
    if (submittedNumber) {
      submittedNumber = null;
      requestKey = null;
      requestNumber = null;
      el('reservedNumber').value = '';
      el('copyReservedNumber').disabled = true;
      fillFields();
      for(const id of declarationIds) el(id).checked = false;
    }
    showPage('form');
    reserveNumber();
    refreshQuote();
  };

  el('wContact').addEventListener('input', () => { el('allowTransferWhatsapp').checked = false; });

  let currentQuote = null;

  function quoteText(quote, days) {
    const daily = quote.offer_title
      ? quote.offer_title + ' · ' + quote.daily_rate + ' درهمًا لليوم بدل ' + quote.base_daily_rate
      : quote.daily_rate + ' درهمًا لليوم';
    return daily + (Number.isInteger(days) && days >= 1 && days <= 90
      ? ' · الإجمالي لـ ' + days + ' يوم: ' + (quote.total ?? quote.daily_rate * days) + ' درهمًا'
      : '');
  }

  function renderQuote() {
    message('kafalaQuoteStatus', currentQuote
      ? quoteText(currentQuote, Number(el('adDays').value))
      : 'السعر غير متاح حاليًا. اضغط إعادة تحميل السعر.');
    el('kafalaReloadPrice').hidden = Boolean(currentQuote);
  }

  async function refreshQuote() {
    try {
      const {data, error} = await _db.rpc('saahl2_kafala_quote');
      currentQuote = error ? null : data;
    } catch {
      currentQuote = null;
    }
    renderQuote();
  }

  el('adDays').addEventListener('input', renderQuote);
  el('kafalaReloadPrice').addEventListener('click', refreshQuote);

  const declarationIds = ['agreeWorker','agreeSponsor','agreeAccuracy','agreeTerms','agreePrivacy'];
  window.processPayment = async () => {
    let paymentWindow = null;
    const msg = 'kafala-pay-msg';
    if (!validateForm()) return message(msg, 'أكمل الحقول المطلوبة.');
    const session = editingKafala ? owner : null;
    const acceptedQuote = currentQuote;
    const age = Number(el('wAge').value);
    const days = Number(el('adDays').value);
    if (!Number.isInteger(age) || age < 18 || age > 60) return message(msg, 'أدخل عمرًا بين 18 و60 سنة.');
    const pin = el('createOwnerPin').value;
    if (!session) {
      if (!acceptedQuote) return message(msg, 'حمّل السعر أولًا ثم أرسل الطلب.');
      if (!Number.isInteger(days) || days < 1 || days > 90) return message(msg, 'اختر مدة بين يوم واحد و90 يومًا.');
      if (!declarationIds.every(id => el(id).checked)) return message(msg, 'أكمل جميع إقرارات الإعلان قبل الإرسال.');
      if (!validPin(pin) || pin !== el('createOwnerPinAgain').value) return message(msg, 'أدخل 6 أرقام متطابقة في خانتي الرمز.');
    }
    const whatsappConsent = el('allowTransferWhatsapp');
    if (!whatsappConsent.checked && !window.confirm(
      'التواصل عبر واتساب غير مفعّل، لذلك لن يتمكن الزوار من مراسلتك. هل تريد متابعة الإرسال بدون واتساب؟'
    )) {
      whatsappConsent.focus();
      return;
    }
    if (!session) paymentWindow = SaahlBilling.prepareCheckoutTab();
    const button = el('kafala-pay-btn');
    button.disabled = true;
    message(msg, 'جارٍ الحفظ…');
    try {
      const payload = await collectFields();
      if (session) {
        if (session !== owner) return;
        const data = await manage(session.number, session.pin, 'edit', {p_fields:payload, p_revision:session.data.revision});
        if (session !== owner) return;
        setOwnerForm(false);
        showOwner(data, 'تم إرسال التعديل إلى الإدارة للمراجعة.');
      } else {
        const number = await reserveNumber();
        if (!number) throw new Error('أعد محاولة تجهيز رقم الطلب قبل الإرسال.');
        const {data,error} = await _db.rpc('saahl2_submit_priced_transfer', {
          p_daily_rate:acceptedQuote.daily_rate,p_offer_id:acceptedQuote.offer_id,
          p_request:requestKey,p_number:number,p_pin:pin,p_days:days,p_fields:payload,
          p_declarations:{version:'2026-11-21',worker_consent:el('agreeWorker').checked,current_sponsor:el('agreeSponsor').checked,
            accuracy:el('agreeAccuracy').checked,official_procedure:el('agreeTerms').checked,privacy:el('agreePrivacy').checked}
        });
        if (error?.code === 'P4100') {
          requestNumber = null;
          el('reservedNumber').value = '';
          el('copyReservedNumber').disabled = true;
          await reserveNumber();
          throw new Error('انتهت صلاحية الرقم السابق. احفظ الرقم الظاهر ثم أرسل الطلب مرة أخرى.');
        }
        if (error?.code === 'P4101') {
          await refreshQuote();
          throw new Error('تغيّر السعر قبل الإرسال. راجع الإجمالي المحدّث ثم أرسل الطلب مرة أخرى.');
        }
        if (error) throw new Error('تعذّر إرسال الطلب. تحقق من البيانات وحاول مرة أخرى.');
        submittedNumber = data.number;
        message('kafalaSavedPrice', 'السعر المثبّت · ' + quoteText(data.price, data.price.days));
        el('createOwnerPin').value = '';
        el('createOwnerPinAgain').value = '';
        el('formContent').style.display = 'none';
        el('formSuccess').classList.add('show');
        el('adNum').value = submittedNumber;
        updateSavedNumbers(submittedNumber);
        message('copySuccessNumber','');
        const link = new URL('kafala.html', location.href);
        link.hash = 'manage=' + submittedNumber;
        el('trackingLink').value = link.href;
        el('trackingActions').style.display = 'block';
        message('trackingCopyStatus', '');
        window.scrollTo({top: 0, behavior: 'smooth'});
        try{
          SaahlBilling.paymentTab = paymentWindow;
          await SaahlBilling.redirect(_db,{kind:'transfer',action:'checkout',number:submittedNumber,pin});
        }catch(error){
          message('kafalaSavedPaymentStatus','حُفظ الطلب بانتظار الدفع ولم يُرسل للمراجعة. أكمل الدفع من «إدارة إعلاني» بالرقم والرمز، أو سجّل الدخول بحساب التجربة إذا ظهرت رسالة تعذّر الدفع.');
        }
      }
    } catch (error) {
      if(paymentWindow&&!paymentWindow.closed&&paymentWindow.location.href==='about:blank')paymentWindow.close();
      SaahlBilling.paymentTab=null;
      message(msg, error.message);
    }
    finally { button.disabled = false; }
  };

  window.copyKafalaTracking = async (numberOnly = false) => {
    if (numberOnly) return copyNumber('adNum','copySuccessNumber');
    try {
      await navigator.clipboard.writeText(el('trackingLink').value);
      message('trackingCopyStatus', 'تم نسخ الرابط.');
    } catch {
      const input = el('trackingLink');
      input.focus();
      input.select();
      message('trackingCopyStatus', 'يمكنك تحديد النص ونسخه يدويًا.');
    }
  };

  window.openKafalaTracking = () => { location.assign(el('trackingLink').value); };

  async function openFromLocation() {
    const hash = location.hash.slice(1);
    if(new URLSearchParams(location.search).get('billing')==='cancelled'&&hash.startsWith('manage')){
      message('ownerMessage','لم يصل تأكيد الدفع من Stripe. يبقى الطلب بانتظار الدفع ولا يظهر للإدارة حتى تأكيده. يمكنك استكمال الدفع للطلب نفسه من هذه الصفحة.');
    }
    if (hash === 'new') {
      window.newKafalaAd();
      return;
    }
    if (hash === 'manage' || hash.startsWith('manage=')) {
      const number = numberFrom(hash.slice(7));
      if (!owner || (number && number !== owner.number)) closeOwner();
      const saved = renderSavedNumbers();
      const current = validNumber(number) ? number : saved[0];
      if (current) el('ownerNumber').value = current;
      showPage('manage');
      if (!owner) (current ? el('ownerPin') : el('ownerNumber')).focus();
      return;
    }
    const token = new URLSearchParams(location.search).get('track');
    if (!token || !/^[0-9a-f-]{36}$/i.test(token)) return;
    showPage('manage');
    el('ownerLogin').hidden = true;
    message('ownerMessage', 'جارٍ جلب حالة الطلب السابق…');
    const {data,error} = await _db.rpc('kafala_track', {p_token:token});
    const ad = data?.[0];
    message('ownerMessage', error ? 'تعذّر تحميل حالة الطلب.' : ad
      ? 'حالة الطلب السابق: ' + statusText(ad.is_active, ad.review_status, ad.ends_at)
      : 'تعذّر العثور على الطلب السابق.');
  }

  window.addEventListener('hashchange', openFromLocation);
  document.querySelector('a[href="kafala.html#manage"]').addEventListener('click', event => {
    if (location.hash !== '#manage') return;
    event.preventDefault();
    openFromLocation();
  });
  openFromLocation();
})();
