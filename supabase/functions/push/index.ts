// 教練手帳：送推播。每分鐘由排程呼叫：先排上課提醒，再把到時間的通知送出。
// 推播金鑰第一次執行時自動產生，存在 push_config（只有伺服器讀得到）。
import { createClient } from 'jsr:@supabase/supabase-js@2';
// Web Push（RFC 8291 aes128gcm + RFC 8292 VAPID），只用 WebCrypto，Deno 與 Node 共用
const enc = new TextEncoder();
const b64u = (buf) => { let s = ''; const b = new Uint8Array(buf); for (let i = 0; i < b.length; i++) s += String.fromCharCode(b[i]); return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, ''); };
const unb64u = (str) => { const s = atob(str.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((str.length + 3) % 4)); const b = new Uint8Array(s.length); for (let i = 0; i < s.length; i++) b[i] = s.charCodeAt(i); return b; };
const cat = (...a) => { const n = a.reduce((x, y) => x + y.length, 0), o = new Uint8Array(n); let p = 0; for (const x of a) { o.set(x, p); p += x.length; } return o; };
const hmac = async (key, data) => new Uint8Array(await crypto.subtle.sign('HMAC', await crypto.subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']), data));
const expand = async (prk, info, len) => (await hmac(prk, cat(info, new Uint8Array([1])))).slice(0, len);

async function makeVapidKeys() {
  const kp = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
  const jwk = await crypto.subtle.exportKey('jwk', kp.privateKey);
  const pub = new Uint8Array(await crypto.subtle.exportKey('raw', kp.publicKey));
  return { publicKey: b64u(pub), privateJwk: jwk };
}

async function vapidHeader(endpoint, cfg, subject) {
  const aud = new URL(endpoint).origin;
  const h = b64u(enc.encode(JSON.stringify({ typ: 'JWT', alg: 'ES256' })));
  const p = b64u(enc.encode(JSON.stringify({ aud, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: subject })));
  const key = await crypto.subtle.importKey('jwk', cfg.privateJwk, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  const sig = new Uint8Array(await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, enc.encode(h + '.' + p)));
  return `vapid t=${h}.${p}.${b64u(sig)}, k=${cfg.publicKey}`;
}

async function encryptPayload(sub, text) {
  const uaPub = unb64u(sub.p256dh), auth = unb64u(sub.auth);
  const as = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']);
  const asPub = new Uint8Array(await crypto.subtle.exportKey('raw', as.publicKey));
  const uaKey = await crypto.subtle.importKey('raw', uaPub, { name: 'ECDH', namedCurve: 'P-256' }, false, []);
  const shared = new Uint8Array(await crypto.subtle.deriveBits({ name: 'ECDH', public: uaKey }, as.privateKey, 256));
  const prkKey = await hmac(auth, shared);
  const ikm = await expand(prkKey, cat(enc.encode('WebPush: info\0'), uaPub, asPub), 32);
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const prk = await hmac(salt, ikm);
  const cek = await expand(prk, enc.encode('Content-Encoding: aes128gcm\0'), 16);
  const nonce = await expand(prk, enc.encode('Content-Encoding: nonce\0'), 12);
  const key = await crypto.subtle.importKey('raw', cek, 'AES-GCM', false, ['encrypt']);
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce }, key, cat(enc.encode(text), new Uint8Array([2]))));
  const rs = new Uint8Array([0, 0, 16, 0]);
  return cat(salt, rs, new Uint8Array([65]), asPub, ct);
}

async function sendPush(sub, payload, cfg, subject) {
  const body = await encryptPayload(sub, JSON.stringify(payload));
  const res = await fetch(sub.endpoint, { method: 'POST', headers: {
    TTL: '86400', 'Content-Encoding': 'aes128gcm', 'Content-Type': 'application/octet-stream', Urgency: 'normal',
    Authorization: await vapidHeader(sub.endpoint, cfg, subject) }, body });
  return res.status;
}

const SUBJECT = 'mailto:noreply@coachbook.app';
const secretKey = (() => { try { const o = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}'); return o.default || Object.values(o)[0]; } catch (_) { return null; } })()
  || Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
const db = createClient(Deno.env.get('SUPABASE_URL')!, secretKey!, { auth: { persistSession: false } });

async function config() {
  let { data } = await db.from('push_config').select('*').eq('id', 1).maybeSingle();
  if (!data) {
    const k = await makeVapidKeys();
    const up = await db.from('push_config').upsert({ id: 1, public_key: k.publicKey, private_jwk: k.privateJwk }, { onConflict: 'id', ignoreDuplicates: true });
    if (up.error) throw new Error('push_config: ' + up.error.message);
    ({ data } = await db.from('push_config').select('*').eq('id', 1).maybeSingle());
    if (!data) throw new Error('push_config still empty');
  }
  return { publicKey: data.public_key, privateJwk: data.private_jwk };
}

Deno.serve(async () => {
  let cfg;
  try { cfg = await config(); } catch (e) { return new Response(JSON.stringify({ ok: false, error: String(e) }), { status: 500, headers: { 'Content-Type': 'application/json' } }); }
  await db.rpc('push_enqueue_reminders');
  const { data: due } = await db.from('push_queue').select('*').is('sent_at', null).lte('not_before', new Date().toISOString()).order('id').limit(200);
  let sent = 0, gone = 0;
  for (const q of due || []) {
    const { data: subs } = await db.from('push_subs').select('*').eq('user_id', q.user_id);
    for (const s of subs || []) {
      try {
        const st = await sendPush(s, { title: q.title, body: q.body, url: q.url, tag: 'q' + q.id }, cfg, SUBJECT);
        if (st === 404 || st === 410) { await db.from('push_subs').delete().eq('endpoint', s.endpoint); gone++; }
        else if (st < 300) sent++;
      } catch (_) { /* 單支手機失敗不影響其他 */ }
    }
    await db.from('push_queue').update({ sent_at: new Date().toISOString() }).eq('id', q.id);
  }
  return new Response(JSON.stringify({ ok: true, queued: (due || []).length, sent, gone, publicKey: cfg.publicKey }), { headers: { 'Content-Type': 'application/json' } });
});
