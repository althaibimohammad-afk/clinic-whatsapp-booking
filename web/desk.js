'use strict';
const $ = id => document.getElementById(id);
const el = (tag, cls, text) => { const n = document.createElement(tag); if (cls) n.className = cls; if (text !== undefined) n.textContent = text; return n; };  // text only, never HTML
const TZ = 'Asia/Amman', L = 'ar-JO-u-nu-latn';
const fmt = (d, o) => new Intl.DateTimeFormat(L, { timeZone: TZ, ...o }).format(new Date(d));
const dayKey = d => new Intl.DateTimeFormat('en-CA', { timeZone: TZ }).format(new Date(d));
const when = d => dayKey(d) === dayKey(Date.now()) ? fmt(d, { hour: 'numeric', minute: '2-digit' }) : fmt(d, { day: 'numeric', month: 'numeric', hour: 'numeric', minute: '2-digit' });
// desk.html?demo hides the middle of every phone number, for screenshots and videos
const DEMO = new URLSearchParams(location.search).has('demo');
const mask = t => DEMO ? String(t).replace(/(\+?\d{4})\d{5,}(\d{2})/g, '$1•••••$2') : t;
const KIND = { image: 'صورة', audio: 'رسالة صوتية', video: 'فيديو', document: 'ملف', sticker: 'ملصق', location: 'موقع', contacts: 'جهة اتصال' };
const STATUS = { booked: ['محجوز', 'plain'], confirmed: ['أكّد حضوره', 'ok'], no_show: ['ما حضر', 'off'], cancelled: ['ملغي', 'off'] };
const QUICK = ['أهلًا، معك موظف العيادة. كيف بقدر أساعدك؟', 'لحظة وبتأكد لك.', 'ممكن نتصل فيك على هذا الرقم؟'];
let token = sessionStorage.getItem('desk') || '', view = 'chats', current = null, stamp = '', date = null, timer = null, configured = true;
const drafts = {};

class ApiError extends Error { constructor(m, code) { super(m); this.code = code; } }
async function api(action, data = {}) {
  let r, j;
  try {
    r = await fetch('/api/desk', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ ...data, action, token }) });
    j = await r.json();
  } catch { $('offline').hidden = false; throw new ApiError('ما في اتصال بالنظام. تأكد إن Docker و n8n شغالين.', 0); }
  $('offline').hidden = true;
  if (r.ok) return j;
  if (r.status === 401 && action !== 'login') { signOut(); showLogin(j.error); }
  throw new ApiError(j.error || 'صار خطأ في النظام. جرّب مرة ثانية.', r.status);
}
const digest = async t => [...new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode('clinic-desk:' + t)))].map(b => b.toString(16).padStart(2, '0')).join('');
const tag = ([text, cls]) => el('span', 'tag ' + cls, text);

// ---------------------------------------------------------------- login
function signOut() { token = ''; sessionStorage.removeItem('desk'); clearTimeout(timer); current = null; stamp = ''; for (const k in drafts) delete drafts[k]; $('messages').replaceChildren(); $('reply').value = ''; }
async function showLogin(note = '') {
  $('app').hidden = true; $('login').hidden = false; $('loginError').textContent = note;
  try { const s = await api('status'); configured = s.configured; $('loginClinic').textContent = 'مكتب ' + s.clinic; }
  catch (e) { $('loginError').textContent = e.message; return; }
  $('loginHint').textContent = configured ? 'اكتب كلمة سر الموظفين.' : 'أول مرة: اختر كلمة سر للموظفين، من 8 خانات أو أكثر، واحفظها عندك.';
  $('password').autocomplete = configured ? 'current-password' : 'new-password'; $('password').focus();
}
$('loginForm').addEventListener('submit', async e => {
  e.preventDefault(); const b = e.target.querySelector('button'); b.disabled = true; $('loginError').textContent = '';
  try {
    if (!configured && $('password').value.length < 8) throw new ApiError('اختر كلمة سر من 8 خانات على الأقل.', 422);
    const r = await api(configured ? 'login' : 'setup', { password: await digest($('password').value) }); token = r.token; sessionStorage.setItem('desk', token); $('password').value = ''; start(); }
  catch (x) { if (x.code === 409) await showLogin(); $('loginError').textContent = x.message; }
  finally { b.disabled = false; }
});
$('logout').addEventListener('click', async () => { try { await api('logout'); } catch { } signOut(); showLogin(); });

// ---------------------------------------------------------------- views
function start() { $('login').hidden = true; $('app').hidden = false; go('chats'); }
function go(v) {
  view = v;
  for (const s of ['chats', 'day', 'report']) $(s).hidden = s !== v;
  document.querySelectorAll('nav button').forEach(b => b.dataset.view === v ? b.setAttribute('aria-current', 'page') : b.removeAttribute('aria-current'));
  refresh();
}
document.querySelectorAll('nav button').forEach(b => b.addEventListener('click', () => go(b.dataset.view)));
async function refresh() {
  clearTimeout(timer); if (!token) return;
  try { if (!document.hidden) { await Promise.all([loadOverview(), view === 'day' && loadDay(), view === 'report' && loadReport()]); } } catch { }
  clearTimeout(timer); if (token) timer = setTimeout(refresh, 8000);
}
document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });

// ---------------------------------------------------------------- conversations
async function loadOverview() {
  const o = await api('overview'), waiting = o.conversations.filter(c => c.waiting);
  $('clinicName').textContent = o.clinic; $('waitingCount').textContent = waiting.length; $('waitingCount').hidden = !waiting.length;
  document.title = (waiting.length ? '(' + waiting.length + ') ' : '') + 'مكتب العيادة';
  const groups = [['بتستنى ردك', waiting], ['مع موظف', o.conversations.filter(c => c.mode === 'human' && !c.waiting)], ['البوت بيرد عليها', o.conversations.filter(c => c.mode === 'bot')]];
  const focus = document.activeElement?.dataset?.conv, box = document.createDocumentFragment();
  for (const [title, list] of groups) {
    if (!list.length) { if (title === groups[0][0]) box.append(el('h3', '', title), el('p', 'empty', 'ما في محادثات بتستنى ردك.')); continue; }
    box.append(el('h3', '', title));
    for (const c of list) {
      const b = el('button', 'conv'), line = el('span', 'line'), name = el('b', '', mask(c.name)); b.dataset.conv = c.id; name.dir = 'auto';
      line.append(name, el('time', '', when(c.last_at))); b.append(line);
      const kind = /^\[(\w+)\]$/.exec(c.last), last = el('span', 'last', (c.last_author === 'patient' ? '' : c.last_author === 'staff' ? 'أنت: ' : 'البوت: ') + (kind ? KIND[kind[1]] || 'مرفق' : c.last)); b.append(last);
      if (c.mode === 'human') { b.append(el('span', 'tag' + (c.emergency ? ' urgent' : ''), c.reason_label)); if (c.unread) b.append(' ', el('span', 'count', c.unread)); }
      if (c.id === current) b.setAttribute('aria-current', 'true');
      b.addEventListener('click', () => openThread(c.id)); box.append(b);
    }
  }
  $('convList').replaceChildren(box); if (focus) $('convList').querySelector(`[data-conv="${focus}"]`)?.focus();
  const ev = o.events.map(e => {
    const li = el('li'), text = e.conversation_id ? el('button', 'link', mask(e.body)) : el('span', '', mask(e.body)); if (e.kind === 'emergency' || e.kind === 'error') text.classList.add('urgent');
    if (e.conversation_id) text.addEventListener('click', () => openThread(e.conversation_id)); li.append(el('time', '', when(e.created_at)), text); return li;
  });
  $('eventList').replaceChildren(...(ev.length ? ev : [el('li', 'none', 'لسه ما في أحداث. أول حجز بيظهر هون.')]));
  const cur = o.conversations.find(c => c.id === current); if (view === 'chats' && cur && cur.last_at + cur.mode !== stamp) await loadThread(current);
}
async function openThread(id) {
  if (view !== 'chats') { view = 'chats'; go('chats'); }
  if (current) drafts[current] = $('reply').value;
  current = id; stamp = ''; $('reply').value = drafts[id] || ''; $('replyError').textContent = ''; $('messages').replaceChildren();
  $('chats').classList.add('open'); $('threadEmpty').hidden = true; $('thread').hidden = false; $('info').hidden = false;
  try { await loadThread(id); await loadOverview(); if (!$('reply').disabled) $('reply').focus(); } catch (e) { $('replyError').textContent = e.message; }
}
async function loadThread(id) {
  const t = await api('thread', { id }); if (id !== current) return;
  stamp = (t.messages.at(-1)?.at || '') + t.mode;
  $('tName').textContent = mask(t.name); $('tSub').textContent = '\u2066+' + mask(t.phone) + '\u2069 · ' + (t.mode === 'human' ? (t.reason_label || 'مع موظف') + '. البوت ساكت.' : 'البوت بيرد عليه.'); $('tSub').dir = 'rtl';
  $('toggleBot').textContent = t.mode === 'human' ? 'رجّع البوت' : 'استلم المحادثة'; $('toggleBot').dataset.action = t.mode === 'human' ? 'release' : 'takeover';
  $('reply').disabled = $('send').disabled = !t.can_reply; $('quick').hidden = !t.can_reply;
  if (!t.can_reply) $('replyError').textContent = 'مرّ أكثر من 24 ساعة على آخر رسالة من المريض، وواتساب يمنع الرد. اتصل فيه على \u2066+' + mask(t.phone) + '\u2069';
  const box = $('messages'), bottom = !box.childElementCount || box.scrollHeight - box.scrollTop - box.clientHeight < 80;
  box.replaceChildren(...t.messages.map(m => {
    const d = el('div', 'msg ' + m.author), p = el('p', '', /^\[\w+\]$/.test(m.body) && m.kind !== 'text' ? 'أرسل: ' + (KIND[m.kind] || 'مرفق') + '. ما بينعرض هون، اطلب منه يوصفه أو اتصل فيه.' : m.body);
    p.dir = 'auto'; d.append(p, el('small', '', (m.author === 'bot' ? 'البوت · ' : m.author === 'staff' ? 'موظف · ' : '') + when(m.at))); return d;
  }));
  if (bottom) box.scrollTop = box.scrollHeight;
  $('patientAppts').replaceChildren(...(t.appointments.length ? t.appointments.map(a => { const li = el('li', '', a.service); li.append(el('span', '', a.when), el('span', '', a.doctor), tag(a.past && a.status !== 'no_show' && a.status !== 'cancelled' ? ['انتهى', 'plain'] : STATUS[a.status])); return li; }) : [el('li', '', 'ما عنده مواعيد.')]));
}
$('back').addEventListener('click', () => { drafts[current] = $('reply').value; current = null; $('chats').classList.remove('open'); $('thread').hidden = $('info').hidden = true; $('threadEmpty').hidden = false; refresh(); });
$('toggleBot').addEventListener('click', async e => {
  const b = e.target, id = current; b.disabled = true; $('replyError').textContent = '';
  try { await api(b.dataset.action, { id }); stamp = ''; await loadOverview(); } catch (x) { $('replyError').textContent = x.message; } finally { b.disabled = false; }
});
$('quick').append(...QUICK.map(q => { const b = el('button', '', q); b.type = 'button'; b.addEventListener('click', () => { $('reply').value = q; $('reply').focus(); }); return b; }));
$('reply').addEventListener('keydown', e => { if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); $('composer').requestSubmit(); } });
$('composer').addEventListener('submit', async e => {
  e.preventDefault(); const text = $('reply').value.trim(), id = current; if (!text || $('send').disabled) return;
  $('send').disabled = true; $('send').textContent = 'جاري الإرسال'; $('replyError').textContent = '';
  try { await api('reply', { id, text }); drafts[id] = ''; if (id === current) { $('reply').value = ''; $('messages').scrollTop = 1e9; } stamp = ''; }
  catch (x) { if (id === current) $('replyError').textContent = x.message; }                   // the text stays in the box
  finally { $('send').disabled = false; $('send').textContent = 'إرسال'; }
  try { await loadOverview(); } catch { } $('reply').focus();
});

// ---------------------------------------------------------------- appointments
async function loadDay() {
  const d = await api('day', { date }), noon = d.date + 'T09:00:00Z', key = JSON.stringify(d); if (date && d.date !== date) return; date = d.date;
  $('dayTitle').textContent = (d.date === d.today ? 'اليوم، ' : '') + fmt(noon, { weekday: 'long', day: 'numeric', month: 'long' });
  if ($('appts').dataset.key === key) return; $('appts').dataset.key = key;
  $('appts').replaceChildren(...(d.appointments.length ? d.appointments.map(a => {
    const li = el('li'), who = el('div', '', mask(a.name)), what = el('div', '', a.service), act = el('div', 'act'), st = el('div'); who.append(el('span', 'sub', '+' + mask(a.phone))); who.lastChild.dir = 'ltr'; who.lastChild.style.textAlign = 'right'; what.append(el('span', 'sub', a.doctor));
    st.append(tag(STATUS[a.status])); const btn = (t, f) => { const b = el('button', 'quiet', t); b.addEventListener('click', f); act.append(b); };
    if (a.past && (a.status === 'booked' || a.status === 'confirmed')) btn('ما حضر', () => mark('noshow', a.id)); else if (a.status === 'no_show') btn('تراجع', () => mark('undo_noshow', a.id)); else if (a.conversation_id) btn('افتح المحادثة', () => openThread(a.conversation_id));
    li.append(el('div', 'time', a.time + ' - ' + a.end), who, what, st, act); li.firstChild.dir = 'ltr'; li.firstChild.style.textAlign = 'right'; return li;
  }) : [el('li', 'empty', 'ما في مواعيد في هذا اليوم.')]));
}
async function mark(action, id) { $('dayError').textContent = ''; try { await api(action, { id }); await loadDay(); } catch (e) { $('dayError').textContent = e.message; } }
const shift = n => { const d = new Date((date || dayKey(Date.now())) + 'T12:00:00Z'); d.setUTCDate(d.getUTCDate() + n); date = d.toISOString().slice(0, 10); refresh(); };
$('prevDay').addEventListener('click', () => shift(-1)); $('nextDay').addEventListener('click', () => shift(1)); $('today').addEventListener('click', () => { date = null; refresh(); });

// ---------------------------------------------------------------- report
async function loadReport() {
  const r = await api('report'), s = r.stats, pct = (a, b) => b ? Math.round(100 * a / b) + '%' : '';
  const nums = el('dl', 'nums'); for (const [t, n, sub] of [
    ['عملاء محتملون', s.leads, s.leads_web + ' من الموقع'], ['تحوّلوا لحجز', s.leads_booked, s.leads ? pct(s.leads_booked, s.leads) + ' من العملاء' : 'لسه ما في عملاء'],
    ['ما حضروا', s.missed, 'من ' + s.due + ' موعد انتهى'], ['مواعيد قادمة', s.next7, 'خلال 7 أيام']]) { const d = el('div'); d.append(el('dt', '', t), el('dd', '', n), el('span', '', sub)); nums.append(d); }
  const cols = el('div', 'cols'), a = el('div'), b = el('div'), bars = el('div', 'bars'), max = Math.max(1, ...s.top.map(x => x.n));
  a.append(el('h3', '', 'الخدمات الأكثر طلبًا'));
  for (const x of s.top) { const row = el('div', 'bar'), i = el('i'); i.style.width = 100 * x.n / max + '%'; row.append(el('span', '', x.name), i, el('b', '', x.n)); bars.append(row); } a.append(s.top.length ? bars : el('p', 'empty', 'لسه ما في حجوزات هذا الأسبوع.'));
  a.append(el('p', 'empty', 'حجوزات جديدة: ' + s.booked + '، ألغي منها: ' + s.cancelled + '. تحويلات لموظف: ' + s.handoffs + '. تذكيرات فشلت: ' + s.reminders_failed + '.'));
  const errs = el('ul', 'errs'); for (const e of r.errors) { const li = el('li', '', e.workflow + ' / ' + e.node); li.append(el('p', '', when(e.created_at) + ' · ' + mask(e.message))); errs.append(li); }
  b.append(el('h3', '', 'الأخطاء التقنية (' + s.errors + ')'), r.errors.length ? errs : el('p', 'empty', 'ما في أخطاء.')); cols.append(a, b);
  $('report').replaceChildren(el('h2', '', 'آخر 7 أيام'), nums, cols);
}

token ? start() : showLogin();
