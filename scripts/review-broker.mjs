#!/usr/bin/env node
// Credential broker for the fresh review lane: provider usage, Claude setup tokens, and one serialized Codex lease.
//   node review-broker.mjs <config.json>
// Secrets come from files named in the config, never argv or env, and are never logged.
import { readFileSync, writeFileSync, openSync, fsyncSync, closeSync, renameSync, unlinkSync, copyFileSync, chmodSync, statSync } from 'node:fs';
import { createServer } from 'node:http';
import { execFile } from 'node:child_process';
import { timingSafeEqual } from 'node:crypto';
import { homedir } from 'node:os';
import { dirname, isAbsolute, join } from 'node:path';

import { buildOrigin, buildToken, loadBuildOrigins } from './build-source-access.mjs';
import { configurePolicy, configureReviewPolicy, guestOrigin, sourceToken } from './review-source-access.mjs';
import { readClaudeSetupToken } from './claude-setup-token.mjs';

const ROUTES = { '/build/token': ['POST'], '/source/token': ['POST'], '/usage': ['GET'], '/claude/token': ['GET', 'HEAD'], '/codex/lease': ['GET', 'POST'], '/codex/settle': ['POST'] };
const MAX_BODY = 262144, MAX_AUTH = 65536, CACHE_MS = 60000, PROBE_MS = 60000;
const HOLDER = /^fresh-[a-z0-9-]{1,80}$/, SLOT = /^[a-z0-9-]{1,80}$/;
const object = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const log = (line) => process.stderr.write(`review-broker: ${line}\n`);

function startup(path) {
  const bad = (what) => { log(`invalid config: ${what}`); process.exit(2); };
  let c;
  try { c = JSON.parse(readFileSync(path, 'utf8')); } catch { bad('unreadable'); }
  if (!object(c)) bad('not an object');
  const abs = (v) => typeof v === 'string' && isAbsolute(v);
  if (!object(c.listen) || typeof c.listen.host !== 'string' || !c.listen.host || !Number.isInteger(c.listen.port) || c.listen.port < 1 || c.listen.port > 65535) bad('listen');
  for (const k of ['tokenFile', 'slotKeyFile', 'node', 'probe', 'codexAuth', 'stateDir', 'claudeTokenFile']) if (!abs(c[k])) bad(k);
  try { configurePolicy(c.policyRepo); } catch { bad('policyRepo'); }
  try { configureReviewPolicy(c.reviewPolicyRepo); } catch { bad('reviewPolicyRepo'); }
  if (!abs(c.buildOrigins)) bad('buildOrigins');
  let buildOrigins;
  try { buildOrigins = loadBuildOrigins(c.buildOrigins); } catch { bad('buildOrigins'); }  // never echo operator data
  if (!object(c.probeConfigs) || !abs(c.probeConfigs.claude) || !abs(c.probeConfigs.codex)) bad('probeConfigs');
  const secret = (k) => {
    let s;
    try { s = readFileSync(c[k], 'utf8').trim(); } catch { bad(k); }
    if (!/^[0-9a-fA-F]{32,}$/.test(s)) bad(k);
    return Buffer.from(s);
  };
  const token = secret('tokenFile'), slotKey = secret('slotKeyFile');
  if (token.length === slotKey.length && timingSafeEqual(token, slotKey)) bad('slotKeyFile equals tokenFile');
  try { if (!statSync(c.stateDir).isDirectory()) bad('stateDir'); } catch { bad('stateDir'); }
  const leaseFile = join(c.stateDir, 'lease.json');
  let lease = null, raw;
  try { raw = readFileSync(leaseFile, 'utf8'); } catch (e) { if (e.code !== 'ENOENT') bad('lease.json'); }
  if (raw !== undefined) {
    try { lease = JSON.parse(raw); } catch { bad('lease.json'); }
    if (!object(lease) || typeof lease.holder !== 'string' || !HOLDER.test(lease.holder) || typeof lease.since !== 'string') bad('lease.json');
  }
  return { c, token, slotKey, leaseFile, lease, buildOrigins };
}

const { c: cfg, token, slotKey, leaseFile, lease: restored, buildOrigins } = startup(process.argv[2]);
let lease = restored, codexProbe = null;
const cache = { claude: null, codex: null }, inflight = { claude: null, codex: null };

const same = (given, secret) => {
  if (typeof given !== 'string') return false;
  const b = Buffer.from(given);
  return b.length === secret.length && timingSafeEqual(b, secret);
};
const bearer = (h) => typeof h === 'string' && h.startsWith('Bearer ') ? h.slice(7) : undefined;

function atomicWrite(path, data, beforeRename = () => {}) {
  const tmp = `${path}.tmp`;
  try { unlinkSync(tmp); } catch (e) { if (e.code !== 'ENOENT') throw e; }  // a stale tmp keeps its old mode
  const fd = openSync(tmp, 'wx', 0o600);
  try { writeFileSync(fd, data); fsyncSync(fd); } finally { closeSync(fd); }
  chmodSync(tmp, 0o600);
  beforeRename();
  renameSync(tmp, path);
  const dir = openSync(dirname(path), 'r');
  try { fsyncSync(dir); } finally { closeSync(dir); }
}

function probe(provider) {
  log(`probe ${provider} start`);
  return new Promise((resolve) => {
    const opts = { timeout: PROBE_MS, maxBuffer: 65536, env: { HOME: homedir(), PATH: process.env.PATH ?? '' } };
    execFile(cfg.node, [cfg.probe, '--config', cfg.probeConfigs[provider]], opts, (err, stdout) => {
      log(`probe ${provider} exit ${err ? err.code ?? err.signal ?? 'error' : 0}`);
      let out;
      try { out = JSON.parse(stdout); } catch { out = null; }
      if (!err && object(out) && out.accountBindingMatched === true && object(out.quota)) return resolve(out.quota);
      const reason = object(out) && typeof out.error === 'string' && /^[a-z_]{1,64}$/.test(out.error) ? out.error : 'probe_failed';
      resolve({ state: 'unknown', reason });
    });
  });
}

function quota(provider) {
  if (provider === 'codex' && lease) return { state: 'unknown', reason: 'leased' };
  const hit = cache[provider];
  if (hit && Date.now() - hit.at < CACHE_MS) return hit.quota;
  if (inflight[provider]) return inflight[provider];
  const p = probe(provider).then((q) => { cache[provider] = { at: Date.now(), quota: q }; return q; })
    .finally(() => { inflight[provider] = null; if (provider === 'codex') codexProbe = null; });
  inflight[provider] = p;
  if (provider === 'codex') codexProbe = p;
  return p;
}

async function usage() {
  const [claude, codex] = await Promise.all([quota('claude'), quota('codex')]);
  return [200, { schema: 1, observedAt: new Date().toISOString(), providers: { claude: { quota: claude }, codex: { quota: codex, lease: { held: lease !== null } } } }];
}

async function takeLease(body) {
  if (typeof body.holder !== 'string' || !HOLDER.test(body.holder)) return [400, { error: 'bad_holder' }];
  while (codexProbe) await codexProbe;
  // Synchronous from here on: no probe or other lease can interleave.
  if (lease) return [409, { held: true }];
  let auth;
  try { auth = readFileSync(cfg.codexAuth); } catch { return [503, { error: 'store_unavailable' }]; }
  const next = { holder: body.holder, since: new Date().toISOString() };
  atomicWrite(leaseFile, JSON.stringify(next));
  lease = next;
  return [200, auth, 'application/octet-stream'];
}

function release() {
  try { unlinkSync(leaseFile); } catch (e) { if (e.code !== 'ENOENT') throw e; }
  lease = null;
  cache.codex = null;
}

// Why the guest's auth.json may not replace the store, or null when it may.
function rejectAuth(text, s) {
  if (typeof text !== 'string') return 'auth_not_string';
  if (Buffer.byteLength(text) > MAX_AUTH) return 'too_large';
  let a;
  try { a = JSON.parse(text); } catch { return 'not_json'; }
  if (!object(a)) return 'not_object';
  if (a.OPENAI_API_KEY !== undefined && a.OPENAI_API_KEY !== null) return 'api_key';
  if (a.auth_mode !== undefined && a.auth_mode !== 'chatgpt') return 'auth_mode';
  if (!object(a.tokens) || typeof a.tokens.refresh_token !== 'string' || !a.tokens.refresh_token) return 'no_refresh_token';
  if (!['id_token', 'access_token', 'account_id'].every((k) => typeof a.tokens[k] === 'string' && a.tokens[k])) return 'bad_tokens';
  if (a.tokens.account_id !== s.tokens.account_id) return 'account_mismatch';
  const fresh = typeof a.last_refresh === 'string' ? Date.parse(a.last_refresh) : NaN;
  if (!(fresh >= Date.parse(s.last_refresh))) return 'stale';
  return null;
}

function settle(body) {
  if (typeof body.slot !== 'string' || !SLOT.test(body.slot) || typeof body.holder !== 'string' || !('auth' in body)) return [400, { error: 'bad_request' }];
  if (!lease || body.holder !== lease.holder) return [200, { ignored: true }];
  if (body.auth === null) { release(); return [200, { released: true, swapped: false }]; }
  // A fault in the broker's own store is not the guest's: keep the lease so the guest's login survives.
  let stored;
  try { stored = JSON.parse(readFileSync(cfg.codexAuth, 'utf8')); } catch { return [500, { error: 'store_unreadable' }]; }
  if (!object(stored) || !object(stored.tokens) || typeof stored.tokens.account_id !== 'string' || !stored.tokens.account_id || Number.isNaN(Date.parse(stored.last_refresh))) return [500, { error: 'store_unreadable' }];
  const reason = rejectAuth(body.auth, stored);
  if (!reason) atomicWrite(cfg.codexAuth, body.auth, () => { copyFileSync(cfg.codexAuth, `${cfg.codexAuth}.bak`); chmodSync(`${cfg.codexAuth}.bak`, 0o600); });
  release();
  return [200, reason ? { released: true, swapped: false, reason } : { released: true, swapped: true }];
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on('data', (d) => { size += d.length; if (size <= MAX_BODY) chunks.push(d); });
    req.on('end', () => resolve(size > MAX_BODY ? null : Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

async function jsonRequest(req, handleBody) {
  const text = await readBody(req);
  if (text === null) return [413, { error: 'too_large' }];
  let body;
  try { body = JSON.parse(text); } catch { return [400, { error: 'bad_json' }]; }
  if (!object(body)) return [400, { error: 'bad_json' }];
  return handleBody(body);
}

async function route(req, url) {
  const credential = bearer(req.headers.authorization);
  if (url.pathname === '/build/token') {
    if (req.method !== 'POST') return [405, { error: 'method_not_allowed' }];
    const origin = await buildOrigin(cfg.buildPinFile, buildOrigins, credential);
    if (!origin) return [401, { error: 'unauthorized' }];
    return jsonRequest(req, body => buildToken(cfg.sourceConfigFile, origin, body));
  }
  const shared = same(credential, token);
  const origin = shared ? null : guestOrigin(slotKey, credential);
  if (!shared && !origin) return [401, { error: 'unauthorized' }];
  const methods = ROUTES[url.pathname];
  if (!methods) return [404, { error: 'not_found' }];
  if (!methods.includes(req.method)) return [405, { error: 'method_not_allowed' }];
  if (url.pathname === '/usage') return usage();
  if (url.pathname === '/claude/token') {
    if (!origin) return [403, { error: 'source_identity_required' }];
    let setup;
    try { setup = readClaudeSetupToken(cfg.claudeTokenFile); } catch { return [503, { error: 'store_unavailable' }]; }
    return req.method === 'HEAD' ? [204, null] : [200, Buffer.from(setup), 'text/plain'];
  }
  const host = req.method === 'GET' || url.pathname === '/codex/settle';
  if (url.pathname === '/source/token' && !origin) return [403, { error: 'source_identity_required' }];
  if (host && (!shared || !same(req.headers['x-shipyard-slot-key'], slotKey))) return [403, { error: 'forbidden' }];
  if (req.method === 'GET') {
    const slot = url.searchParams.get('slot');
    if (slot === null || !SLOT.test(slot)) return [400, { error: 'bad_slot' }];
    return [200, { holder: lease ? lease.holder : null }];
  }
  return jsonRequest(req, body => {
    if (url.pathname === '/source/token') return sourceToken(cfg.sourceConfigFile, origin, body);
    return url.pathname === '/codex/lease' ? takeLease(body) : settle(body);
  });
}

async function handle(req, res) {
  let url = null, status, body, type = 'application/json';
  try { url = new URL(req.url, 'http://broker'); } catch { [status, body] = [400, { error: 'bad_target' }]; }
  if (url) {
    try {
      [status, body, type = type] = await route(req, url);
    } catch (e) {
      log(`error ${e?.code ?? 'internal'}`);
      [status, body] = [500, { error: 'internal' }];
    }
  }
  const slot = url?.pathname === '/codex/lease' && req.method === 'GET' && status === 200 ? url.searchParams.get('slot') : null;
  // The target is client data: only a known route name and a valid slot are logged.
  const name = !url ? '(bad target)' : ROUTES[url.pathname] ? url.pathname : '(unknown)';
  const target = `${name}${slot !== null && SLOT.test(slot) ? ` slot=${slot}` : ''}`;
  log(`${req.method} ${target} ${status}`);
  req.resume();
  res.writeHead(status, { 'content-type': type, 'cache-control': 'no-store' });
  res.end(Buffer.isBuffer(body) ? body : JSON.stringify(body));
}

// A bearer holder must not pin memory with a stalled body; the 1s check interval makes the 10s limits bite.
const server = createServer({ requestTimeout: 10000, headersTimeout: 10000, connectionsCheckingInterval: 1000 }, (req, res) => {
  handle(req, res).catch((e) => { log(`error ${e?.code ?? 'internal'}`); res.destroy(); });
});
server.listen(cfg.listen.port, cfg.listen.host, () => log(`listening on ${cfg.listen.host}:${cfg.listen.port}`));
