// Local stand-ins for Meta and Gemini. Used only by the test run; no real service is contacted.
const https = require('https'), fs = require('fs');
exports.state = { wa: [], ai: [], waFail: 0, aiMode: 'ok', script: {} };
const S = exports.state; let n = 0;
exports.start = dir => new Promise(done => https.createServer({ key: fs.readFileSync(dir + '/s.key'), cert: fs.readFileSync(dir + '/s.crt') }, (req, res) => {
  const chunks = []; req.on('data', c => chunks.push(c)); req.on('end', async () => {
    const raw = Buffer.concat(chunks).toString(), host = req.headers.host, url = new URL(req.url, 'https://' + host);
    const send = (code, o) => { res.writeHead(code, { 'content-type': 'application/json' }); res.end(JSON.stringify(o)); };
    let body = {}; try { body = JSON.parse(raw) } catch { body = Object.fromEntries(new URLSearchParams(raw)) }
    if (host.startsWith('graph.')) {
      if (url.pathname.endsWith('/messages')) {
        if (S.waFail > 0) { S.waFail--; return send(400, { error: { message: '(#131030) Recipient phone number not in allowed list', code: 131030 } }); }
        S.wa.push(body); return send(200, { messages: [{ id: 'wamid.out' + ++n }] });
      }
    }
    if (host.startsWith('generativelanguage')) {
      S.ai.push(raw); if (S.aiMode === 'down') return send(503, { error: { code: 503, message: 'overloaded', status: 'UNAVAILABLE' } });
      const key = Object.keys(S.script).find(k => raw.includes('Patient message:\\n' + k + '"'));
      const out = { intent: 'other', service: '', doctor: '', date: '', time: '', period: '', choice: '', faq_key: '', ...(S.script[key] || {}) };
      const o = { candidates: [{ content: { role: 'model', parts: [{ text: S.aiMode === 'garbage' ? 'I will book it for you!' : '```json\n' + JSON.stringify(out) + '\n```' }] }, finishReason: 'STOP', index: 0 }], usageMetadata: { promptTokenCount: 1, candidatesTokenCount: 1, totalTokenCount: 2 } };
      if (url.pathname.includes('stream')) { res.writeHead(200, { 'content-type': 'text/event-stream' }); return res.end('data: ' + JSON.stringify(o) + '\r\n\r\n'); }
      return send(200, o);
    }
    send(404, { error: { message: 'mock: ' + req.method + ' ' + host + req.url } });
  });
}).listen(443, '127.0.0.1', done));
