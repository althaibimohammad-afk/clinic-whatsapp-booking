// End-to-end tests: real n8n, real PostgreSQL, real workflows. Meta and Gemini are simulated by mock.js.
// Usage: node run.js <tls-dir>. The two API host names must point to 127.0.0.1 and n8n must trust the test certificate.
// Environment: N8N (base url), PG (psql arguments)
// For the test run only, the reminder schedule is shortened to every 5 seconds.
const { execFileSync } = require('child_process'), crypto = require('crypto'), fs = require('fs'), M = require('./mock');
const S = M.state, N8N = process.env.N8N, SECRET = 'test-secret', hash = t => crypto.createHash('sha256').update('clinic-desk:' + t).digest('hex'), PW = hash('clinic-desk-1');
const sql = q => execFileSync('psql', [...process.env.PG.split(' '), '-qAt', '-c', q]).toString().trim();
const sleep = ms => new Promise(r => setTimeout(r, ms));
const until = async (f, what, ms = 25000) => { const t = Date.now(); while (Date.now() - t < ms) { if (await f()) return; await sleep(150); } throw Error('timed out: ' + what); };
const ok = (c, what) => { if (!c) throw Error(what); };
const day = n => sql(`select (local_ts(now())::date + ${n})::text`);
const nextDow = d => sql(`select g::date::text from generate_series(local_ts(now())::date+2, local_ts(now())::date+9,'1 day') g where extract(dow from g)=${d} limit 1`);
const waUrl = N8N + '/webhook/clinic-whatsapp', deskUrl = N8N + '/webhook/clinic-desk'; let seq = 0, token = '';
const postRaw = (value, secret = SECRET) => { const body = JSON.stringify({ object: 'whatsapp_business_account', entry: [{ id: 'WABA', changes: [{ field: 'messages', value: { messaging_product: 'whatsapp', ...value } }] }] });
  return fetch(waUrl, { method: 'POST', body, headers: { 'content-type': 'application/json', 'x-hub-signature-256': 'sha256=' + crypto.createHmac('sha256', secret).update(body).digest('hex') } }); };
async function post(phone, msg, { id = 'wamid.' + ++seq + '.' + Date.now(), secret = SECRET, name = 'ليلى' } = {}) {
  const m = typeof msg === 'string' ? { type: 'text', text: { body: msg } } : msg;
  return postRaw({ metadata: { display_phone_number: '15550000000', phone_number_id: 'PN1' }, contacts: [{ profile: { name }, wa_id: phone }], messages: [{ from: phone, id, timestamp: '1', ...m }] }, secret);
}
const sent = p => S.wa.filter(x => x.to === p);
async function say(phone, msg, ai, opt) { if (ai) S.script[msg] = ai; const n = sent(phone).length; await post(phone, msg, opt); await until(() => sent(phone).length > n, 'reply to "' + JSON.stringify(msg) + '"'); return sent(phone).at(-1).text.body; }
async function desk(action, data = {}, tk = token) { const r = await fetch(deskUrl, { method: 'POST', body: JSON.stringify({ ...data, action, token: tk }), headers: { 'content-type': 'application/json' } }); return { code: r.status, ...(await r.json()) }; }
const conv = p => Number(sql(`select c.id from conversations c join patients p on p.id=c.patient_id where phone='${p}'`));
const event = like => sql(`select count(*) from staff_events where body like '%${like}%'`) !== '0';
const lead = b => fetch(N8N + '/webhook/clinic-lead', { method: 'POST', headers: { 'content-type': 'application/json', origin: 'https://site.example' }, body: JSON.stringify(b) });
const upcoming = p => sql(`select count(*) from appointments a join patients p on p.id=a.patient_id where p.phone='${p}' and a.status in ('booked','confirmed')`);
const T = [];
const test = (title, input, expected, f) => T.push({ title, input, expected, f });

test('Full booking', 'Asks for cleaning on Sunday, then sends ١', 'Times listed, appointment saved, patient and staff told', async () => {
  const d = nextDow(0), p = '962790000001';
  const a = await say(p, 'بدي انظف اسناني يوم الاحد', { intent: 'book', service: 'cleaning', date: d });
  ok(/1\. الأحد .*9:00 صباحًا/.test(a), 'slot list'); const calls = S.ai.length;
  const b = await say(p, '١'); ok(b.includes('تم الحجز ✅'), 'confirmation'); ok(S.ai.length === calls, 'number must not call AI');
  ok(sql(`select to_char(local_ts(starts_at),'YYYY-MM-DD HH24:MI') from appointments`) === d + ' 09:00', 'row');
  ok(event('حجز جديد'), 'staff event');
  ok(sql(`select status from leads where phone='${p}'`) === 'booked', 'lead'); return 'Saved for ' + d + ' 09:00; 1 AI call; shown on staff desk; lead = booked';
});
test('Duplicate and grouped delivery', 'Same message delivered 3 times; then one delivery holding 2 patients', '1 reply to the repeated message; each patient handled separately', async () => {
  const p = '962790000002'; S.script['مرحبا'] = { intent: 'greeting' };
  await Promise.all([1, 2, 3].map(() => post(p, 'مرحبا', { id: 'wamid.same' }))); await until(() => sent(p).length, 'reply'); await sleep(2500);
  const n = sql(`select count(*) from messages where wa_message_id='wamid.same'`); ok(n === '1' && sent(p).length === 1, `saved ${n}, replies ${sent(p).length}`); 
  const A = '962790000031', B = '962790000032', m = (from, b) => ({ from, id: 'wamid.g' + from, timestamp: '1', type: 'text', text: { body: b } });
  S.script['سعر'] = { intent: 'question', faq_key: 'prices' }; S.script['موقف'] = { intent: 'question', faq_key: 'parking' };
  await postRaw({ metadata: { phone_number_id: 'PN1' }, contacts: [], messages: [m(A, 'سعر'), m(B, 'موقف')] }); await until(() => sent(A).length && sent(B).length, 'both grouped replies'); ok(sent(A)[0].text.body.includes('دينار') && sent(B)[0].text.body.includes('موقف سيارات'), 'right answer to each');
  return `${n} saved, ${sent(p).length} reply; both grouped patients got their own answer`;
});
test('Two patients, one slot', 'Both choose the same time at the same moment', 'One booking; the other gets new times', async () => {
  const d = nextDow(1), P = ['962790000003', '962790000004'];
  for (const p of P) await say(p, 'تبييض الاثنين', { intent: 'book', service: 'whitening', date: d });
  const n = P.map(p => sent(p).length); await Promise.all(P.map(p => post(p, '1'))); await until(() => P.every((p, i) => sent(p).length > n[i]), 'both replies');
  const r = P.map(p => sent(p).at(-1).text.body); ok(r.filter(x => x.includes('تم الحجز')).length === 1, 'exactly one booked'); ok(r.filter(x => x.includes('انحجز قبل لحظات')).length === 1, 'other re-offered');
  ok(sql(`select count(*) from appointments a join services s on s.id=a.service_id where s.code='whitening'`) === '1', 'rows'); return '1 booked, 1 offered other times';
});
test('Impossible dates', 'Past date, "not-a-date", Friday, 90 days ahead', 'Only real future working times are offered', async () => {
  const p = '962790000005'; let k = 0;
  for (const d of [day(-20), 'not-a-date', nextDow(5), day(90)]) { await say(p, 'حشوة ' + ++k, { intent: 'book', service: 'filling', date: d });
    const bad = sql(`select count(*) from conversations c join patients p on p.id=c.patient_id, jsonb_array_elements(c.context->'slots') s where p.phone='${p}' and ((s->>'starts_at')::timestamptz < now()+interval '2 hours' or extract(dow from local_ts((s->>'starts_at')::timestamptz))=5 or local_ts((s->>'starts_at')::timestamptz)::date > local_ts(now())::date+30)`); ok(bad === '0', 'bad slot for ' + d); }
  let blocked = 0; for (const t of [`'2020-01-01 10:00+03'`, `('${day(3)} 03:00'::timestamp at time zone 'Asia/Amman')`]) try { sql(`insert into appointments(patient_id,doctor_id,service_id,starts_at,ends_at) values (1,1,1,${t}::timestamptz,${t}::timestamptz+interval '30 min')`); } catch { blocked++; }
  ok(blocked === 2, 'database guard'); return 'No invalid time offered; database rejected 2 of 2 bad inserts';
});
test('Move and cancel', 'Reschedules the first booking, then cancels it', 'Same appointment moved, then cancelled', async () => {
  const p = '962790000001', d = nextDow(2);
  await say(p, 'بدي اغير موعدي للثلاثاء', { intent: 'reschedule', date: d }); ok((await say(p, '2')).includes('تم تغيير موعدك'), 'moved');
  ok(sql(`select count(*)||' '||max(to_char(local_ts(starts_at),'YYYY-MM-DD HH24:MI')) from appointments a join patients p on p.id=a.patient_id where p.phone='${p}'`) === `1 ${d} 09:30`, 'one row, new time');
  ok((await say(p, 'إلغاء')).includes('أي موعد'), 'asks first'); ok((await say(p, '1')).includes('تم إلغاء'), 'cancelled'); ok(upcoming(p) === '0', 'none left'); return 'Moved to ' + d + ' 09:30, then cancelled after confirmation';
});
test('Questions', 'Asks opening hours, then something with no stored answer', 'Stored answer word for word; unknown goes to staff', async () => {
  const p = '962790000006', a = await say(p, 'متى بتفتحوا', { intent: 'question', faq_key: 'hours' }); ok(a.startsWith(sql(`select answer_ar from faqs where key='hours'`)), 'exact answer');
  ok((await say(p, 'عندكم فرع باربد', { intent: 'question', faq_key: '' })).includes('حوّلت'), 'handoff'); return 'Exact stored text sent; second question handed to staff';
});
test('Medical and emergency', '"Which antibiotic?" and "heavy bleeding" while the AI is down', 'No medical advice; emergency number sent without AI', async () => {
  ok((await say('962790000007', 'شو آخذ مضاد حيوي', { intent: 'medical' })).includes('سؤال طبي'), 'medical'); S.aiMode = 'down'; const n = S.ai.length;
  const e = await say('962790000008', 'عندي نزيف شديد بعد الخلع'); S.aiMode = 'ok'; ok(e.includes('911'), '911'); ok(S.ai.length === n, 'no AI'); const first = (await desk('overview')).conversations[0]; ok(first.emergency && first.waiting && first.id === conv('962790000008'), 'emergency first on desk'); return 'Handed to staff; 911 message sent with 0 AI calls; emergency is first on the desk';
});
test('Staff desk conversation', 'Staff answer from the page, the patient writes back, WhatsApp rejects one reply, staff return the bot', 'Reply arrives; bot silent, then back; a rejected reply is never shown as sent', async () => {
  const p = '962790000007', id = conv(p); let n = sent(p).length; const text = 'أهلًا، الدكتورة رح تتصل فيك <اليوم>';
  ok((await desk('reply', { id, text })).code === 200 && sent(p).length === n + 1 && sent(p).at(-1).text.body === text, 'exact text delivered');
  n = sent(p).length; await post(p, 'شكرًا <img src=x onerror=alert(1)>'); await until(async () => (await desk('overview')).conversations.find(c => c.id === id).unread === 1, 'unread on desk'); await sleep(1200); ok(sent(p).length === n, 'bot silent');
  S.waFail = 1; const bad = await desk('reply', { id, text: 'رد لن يصل' }); ok(bad.code === 502 && bad.error, 'failure told to staff'); const t = await desk('thread', { id }); ok(!t.messages.some(m => m.body === 'رد لن يصل') && t.messages.at(-1).body.includes('<img'), 'not saved as sent');
  sql(`update conversations set last_inbound_at = now() - interval '25 hours' where id=${id}`); ok((await desk('reply', { id, text: 'متأخر' })).code === 409, '24 hour rule'); sql(`update conversations set last_inbound_at = now() where id=${id}`);
  ok((await desk('release', { id })).code === 200, 'release'); ok((await say(p, 'السلام عليكم', { intent: 'greeting' })).includes('المساعد الآلي'), 'bot back'); return 'Delivered; bot silent, then back; rejected reply reported and not saved; 24-hour rule enforced';
});
test('Staff login', 'Wrong passwords, no login, second setup, expired session, password in the n8n history', 'Every one refused; nothing leaks', async () => {
  ok((await desk('setup', { password: hash('another-one') })).code === 409, 'second setup'); for (const a of ['overview', 'thread', 'reply', 'day', 'report', 'release']) ok((await desk(a, { id: 1, text: 'x' }, 'guess')).code === 401, a + ' without login');
  const codes = []; for (let i = 0; i < 6; i++) codes.push((await desk('login', { password: hash('wrong-pass-' + i) })).code); ok(codes.join() === '401,401,401,401,401,429', codes.join()); ok((await desk('login', { password: PW })).code === 429, 'blocked'); sql('delete from staff_login_failures');
  const t2 = (await desk('login', { password: PW })).token; ok(t2, 'login'); await desk('logout', {}, t2); ok((await desk('overview', {}, t2)).code === 401, 'logout ends session');
  ok(sql(`select count(*) from settings where value like '%${PW}%'`) === '0' && sql(`select count(*) from staff_sessions where token_hash='${token}'`) === '0', 'only hashes stored'); return '6 actions refused without login; blocked after 5 wrong passwords; only hashes stored';
});
test('AI failure', 'Gemini returns 503, then nonsense text; patient also uses the word حجز', 'Nobody is left without a reply', async () => {
  S.aiMode = 'down'; ok((await say('962790000009', 'بدي موعد بكرا')).includes('حوّلت'), '503 handoff'); ok((await say('962790000010', 'حجز')).includes('شو الخدمة'), 'keyword booking');
  S.aiMode = 'garbage'; ok((await say('962790000011', 'بدي موعد')).includes('حوّلت'), 'garbage handoff'); S.aiMode = 'ok'; return '2 handed to staff; keyword booking worked without AI';
});
test('Website form and forged messages', 'Valid form twice, bad form, bot-filled form, WhatsApp message with a wrong signature, Meta address check', '1 lead; clear errors; forged message dropped', async () => {
  const good = { name: "سامي O'Neil", phone: '٠٧٩١٢٣٤٥٦٧', service: 'cleaning' }, a = await lead(good), j = await a.json(); await lead(good); ok(a.status === 200 && decodeURIComponent(j.whatsapp_url).includes("أنا سامي O'Neil"), 'link');
  ok(sql(`select count(*) from leads where phone='962791234567'`) === '1', 'one lead'); const b = await lead({ name: 'x', phone: '12' }); ok(b.status === 422 && Object.keys((await b.json()).errors).length === 3, 'errors'); ok((await lead({ ...good, phone: '0790000099', website: 'spam' })).status === 200, 'honeypot'); ok(sql(`select count(*) from leads where phone='962790000099'`) === '0', 'honeypot not saved');
  await post('962790000012', 'مزور', { secret: 'wrong' }); ok((await post('962790000012', 'مزور', { secret: 'wrong' })).status === 403, 'forged gets 403'); 
  const code = sql(`select value from settings where key='meta_verify_token'`), hs = t => fetch(waUrl + '?hub.mode=subscribe&hub.challenge=778899&hub.verify_token=' + t); ok(await (await hs(code)).text() === '778899', 'handshake'); ok((await hs('guess')).status === 403, 'wrong code word');
  ok((await postRaw({ statuses: [{ id: 'x', status: 'read' }] })).status === 200, 'status event answered'); await sleep(1500); ok(sql(`select count(*) from patients where phone='962790000012'`) === '0', 'forged'); return '1 lead from 2 submits; 3 field errors; forged message refused (403); address check passed';
});
test('Reminders', '3 appointments due: normal, first send fails, booked last minute; workflow runs every 5 seconds', '2 reminders in total, never repeated', async () => {
  sql(`alter table appointments disable trigger appointments_check; insert into patients(phone,name) values ('962790000021','رنا'),('962790000022','خالد'),('962790000023','هبة'); insert into appointments(patient_id,doctor_id,service_id,starts_at,ends_at,scheduled_at) select p.id,1,1,now()+interval '20 hours'+(row_number() over (order by p.id))*interval '40 min',now()+interval '20 hours 30 min'+(row_number() over (order by p.id))*interval '40 min',now()-case when phone like '%23' then interval '0' else interval '3 days' end from patients p where phone like '96279000002_'; alter table appointments enable trigger appointments_check`);
  S.waFail = 1; await sleep(16000); const r = S.wa.filter(x => x.type === 'template'); ok(r.length === 2, 'sent ' + r.length); ok(new Set(r.map(x => x.to)).size === 2 && !r.some(x => x.to.endsWith('23')), 'right people');
  ok(r[0].template.name === 'appointment_reminder' && r[0].template.language.code === 'ar' && r[0].template.components[0].parameters.length === 4, 'template'); ok(sql(`select string_agg(status||attempts,',' order by attempts) from reminders`) === 'sent1,sent2', 'states'); return '2 sent (one on the 2nd attempt), last-minute booking skipped';
});
test('Appointments page and no-show', 'A past appointment is marked as missed, then undone; a future one is refused', 'Only past appointments change', async () => {
  const past = sql(`with x as (insert into patients(phone,name) values ('962790000041','مها') returning id) select id from x`); sql(`alter table appointments disable trigger appointments_check; insert into appointments(patient_id,doctor_id,service_id,starts_at,ends_at) values (${past},2,1,now()-interval '1 day',now()-interval '23 hours 30 min'); alter table appointments enable trigger appointments_check`);
  const a = sql(`select id from appointments where patient_id=${past}`), f = sql(`select id from appointments where starts_at>now() and status='booked' limit 1`), st = () => sql(`select status from appointments where id=${a}`);
  ok((await desk('day', { date: day(-1) })).appointments.some(x => String(x.id) === a), 'listed'); ok((await desk('noshow', { id: a })).code === 200 && st() === 'no_show', 'marked'); ok((await desk('report')).stats.missed >= 1, 'counted'); ok((await desk('undo_noshow', { id: a })).code === 200 && st() === 'booked', 'undone'); ok((await desk('noshow', { id: f })).code === 409, 'future refused'); return 'Marked, counted in the report, undone; future appointment refused';
});
test('Failures and report', 'WhatsApp rejects a reply; a database table disappears', 'Every failure logged and shown on the desk', async () => {
  S.script['هلا'] = { intent: 'greeting' }; S.waFail = 3; await post('962790000013', 'هلا'); await until(() => event('Reply to Patient'), 'send failure event', 30000);
  sql('alter table services rename to services_x'); await lead({ name: 'علي حسن', phone: '0790000014', service: 'cleaning' }); await until(() => sql(`select count(*) from error_log where node='Save Lead'`) === '1', 'workflow error logged', 30000); sql('alter table services_x rename to services');
  const r = await desk('report'); ok(r.code === 200 && r.stats.errors >= 2 && r.errors.some(e => e.node === 'Save Lead') && event('Save Lead'), 'report'); return 'Both failures logged and shown in the report';
});

(async () => {
  await M.start(process.argv[2]); console.log('READY'); await until(async () => { try { return (await desk('status')).configured === false } catch { } }, 'webhooks registered', 120000); ok((await desk('setup', { password: 'short' })).code === 422, 'short password'); token = (await desk('setup', { password: PW })).token; ok(token, 'setup');
  const rows = []; let failed = 0;
  for (const [i, t] of T.entries()) { let actual, pass = true; try { actual = await t.f(); } catch (e) { pass = false; failed++; actual = e.message.slice(0, 600); } S.aiMode = 'ok'; S.waFail = 0; console.log(pass ? 'PASS' : 'FAIL', i + 1, t.title, '-', actual); rows.push(`| ${i + 1} | ${t.title} | ${t.input} | ${t.expected} | ${actual.replace(/[|\n]/g, ' ')} | ${pass ? 'Pass' : 'FAIL'} |`); }
  fs.writeFileSync(__dirname + '/RESULTS.md', `# Test results\n\nRun on ${new Date().toISOString().slice(0, 10)} with n8n 2.44.6 and PostgreSQL 16. ${T.length - failed} of ${T.length} passed.\n\n**What was real:** n8n, the six workflows, the database, the webhook signature check.\n**What was simulated:** Meta and Gemini (\`mock.js\`). The AI replies were scripted, so these tests check the logic, not how well Gemini understands Arabic. The reminder schedule was shortened to every 5 seconds.\n\n| # | Test | Input | Expected | Actual | Result |\n|---|---|---|---|---|---|\n${rows.join('\n')}\n`);
  process.exit(failed ? 1 : 0);
})();
