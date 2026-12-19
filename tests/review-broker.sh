#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Run both production runtimes in one network-isolated fixture. Only the pinned OIDC package manifests enter the build context.
fixture_image=$(docker build --quiet -f - scripts/broker-oidc <<'DOCKER'
FROM node:24.18.1-slim@sha256:235600a8101ab264e117b1768e925532262668dc9b581ef1dd7d96ced463b8e7 AS node
WORKDIR /oidc
COPY package.json package-lock.json ./
RUN npm ci --ignore-scripts --no-audit --no-fund
FROM ruby:3.2.3-slim@sha256:0d7326044980c6c4707af9a4de7c441df38794d35ca8e69eebc84983c578646b
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /oidc/node_modules /opt/shipyard-broker/node_modules
DOCKER
)
exec docker run --rm --interactive --network none --read-only --tmpfs /tmp:exec --cap-drop ALL \
  --user "$(id -u):$(id -g)" --env HOME=/tmp \
  --volume "$PWD/scripts:/opt/shipyard-broker/scripts:ro" --workdir /opt/shipyard-broker \
  "$fixture_image" \
  sh -c 'node --check scripts/review-broker.mjs && node --input-type=module' <<'JS'
import { mkdtempSync, writeFileSync, readFileSync, rmSync, existsSync, statSync, renameSync, linkSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { request, createServer } from 'node:http';
import { generateKeyPairSync, randomBytes, sign, verify } from 'node:crypto';
import { connect } from 'node:net';
import assert from 'node:assert/strict';

setTimeout(() => { console.error('review broker test: timed out'); process.exit(1); }, 240000).unref();
const dir = mkdtempSync(join(tmpdir(), 'shipyard-broker-test-'));
const entry = resolve('scripts/review-broker.mjs');
const port = 18765, plog = join(dir, 'probe.log'), store = join(dir, 'auth.json'), state = join(dir, 'state');
const token = 'a1'.repeat(32), slotKey = 'b2'.repeat(32);
const claudeToken = 'sk-ant-oat01-' + 'canary'.repeat(5), claudeTokenFile = join(dir, 'claude-setup-token');
const canaries = [token, slotKey, claudeToken, 'RT_OLD_CANARY', 'AT_OLD_CANARY', 'RT_NEW_CANARY', 'PROBE_STDOUT_CANARY'];
const oldAuth = JSON.stringify({ auth_mode: 'chatgpt', OPENAI_API_KEY: null, tokens: { id_token: 'x', access_token: 'AT_OLD_CANARY', refresh_token: 'RT_OLD_CANARY', account_id: 'acct-1' }, last_refresh: '2026-11-01T00:00:00Z' }, null, 2);
const newAuth = (edit = () => {}) => { const a = JSON.parse(oldAuth); a.tokens.refresh_token = 'RT_NEW_CANARY'; a.last_refresh = '2026-11-05T00:00:00Z'; edit(a); return JSON.stringify(a, null, 2); };
const quotaOf = (p) => ({ state: 'reported', windows: [{ kind: p, usedPercent: 35, state: 'ok' }] });
const fake = join(dir, 'probe.mjs');
writeFileSync(fake, `import fs from 'node:fs';
const provider = JSON.parse(fs.readFileSync(process.argv[3], 'utf8')).provider;
const ctl = JSON.parse(fs.readFileSync(${JSON.stringify(dir)} + '/' + provider + '.ctl', 'utf8'));
fs.writeFileSync(${JSON.stringify(dir)} + '/' + provider + '.env', JSON.stringify(Object.keys(process.env).sort()));
fs.appendFileSync(${JSON.stringify(plog)}, provider + ' start\\n');
await new Promise(r => setTimeout(r, ctl.sleep ?? 0));
fs.appendFileSync(${JSON.stringify(plog)}, provider + ' end\\n');
process.stdout.write(typeof ctl.out === 'string' ? ctl.out : JSON.stringify(ctl.out));
process.exitCode = ctl.exit ?? 0;
`);
const ok = (p) => ({ out: { schema: 1, provider: p, accountBindingMatched: true, quota: quotaOf(p), secret: 'PROBE_STDOUT_CANARY' } });
function control(p, c = ok(p)) { writeFileSync(join(dir, `${p}.ctl`), JSON.stringify(c)); }
for (const p of ['claude', 'codex']) writeFileSync(join(dir, `${p}.cfg`), JSON.stringify({ provider: p }));
writeFileSync(join(dir, 'token'), `${token}\n`);
writeFileSync(join(dir, 'slotkey'), `${slotKey}\n`);
spawnSync('mkdir', [state]);
const originsFile = join(dir, 'build-origins.json');
const buildOrigins = {
  'example-org/app-one': { id: '1001', peer: 'example-org/peer-lib', peerId: 2001, dispatchWorkflow: 'xcode.yml' },
  'example-org/app-two': { id: '1002', peer: 'example-org/peer-lib', peerId: 2001, checkout: true },
  'example-org/app-three': { id: '1003', peer: 'example-org/web-dashboard', peerId: 1004, checkout: true },
  'example-org/web-dashboard': { id: '1004', peer: 'example-org/app-three', peerId: 1003 },
  'example-org/AppFour': { id: '1005', peer: 'example-org/ApiServer', peerId: 1006, checkout: true },
  'example-org/apiserver': { id: '1006', peer: 'example-org/AppFour', peerId: 1005 },
};
writeFileSync(originsFile, JSON.stringify(buildOrigins));
const config = { policyRepo: 'example-org/policy-repo', reviewPolicyRepo: 'example-org/review-policy', buildOrigins: originsFile, listen: { host: '127.0.0.1', port }, tokenFile: join(dir, 'token'), slotKeyFile: join(dir, 'slotkey'), node: process.execPath, probe: fake, probeConfigs: { claude: join(dir, 'claude.cfg'), codex: join(dir, 'codex.cfg') }, codexAuth: store, stateDir: state, claudeTokenFile };
const cfgPath = join(dir, 'config.json');
writeFileSync(cfgPath, JSON.stringify(config));
const starts = (p) => readFileSync(plog, 'utf8').split('\n').filter((l) => l === `${p} start`).length;
const env = { PATH: process.env.PATH, HOME: dir, OPENAI_API_KEY: 'ENV_CANARY' };
let count = 0;

function noSecrets(text) { for (const c of [...canaries, 'ENV_CANARY']) assert.ok(!text.includes(c), 'stderr leaked a credential'); }
async function start(preload = []) {
  const proc = spawn(process.execPath, [...preload, entry, cfgPath], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  let err = '', out = '';
  proc.stdout.on('data', d => { out += d; });
  proc.stderr.on('data', (d) => { err += d; });
  const exited = new Promise((r) => proc.on('exit', r));
  await new Promise((r, j) => { const t = setInterval(() => { if (err.includes('listening')) { clearInterval(t); r(); } if (proc.exitCode !== null) { clearInterval(t); j(Error(err)); } }, 20); });
  return { stderr: () => err, async stop() { proc.kill('SIGTERM'); await exited; noSecrets(err); noSecrets(out); } };
}
function http(method, path, { body, auth = token, key, raw } = {}) {
  return new Promise((r, j) => {
    const headers = {};
    if (auth !== null) headers.authorization = `Bearer ${auth}`;
    if (key) headers['x-shipyard-slot-key'] = key;
    const data = raw ?? (body === undefined ? undefined : Buffer.from(JSON.stringify(body)));
    if (data) { headers['content-type'] = 'application/json'; headers['content-length'] = data.length; }
    const q = request({ host: '127.0.0.1', port, method, path, headers, agent: false }, (res) => {
      const chunks = [];
      res.on('data', (d) => chunks.push(d));
      res.on('end', () => { const buf = Buffer.concat(chunks); let json; try { json = JSON.parse(buf); } catch {} count++; r({ status: res.statusCode, buf, json, type: res.headers['content-type'], cache: res.headers['cache-control'] }); });
    });
    q.on('error', j);
    q.end(data);
  });
}
function rawTarget(target) {  // http clients normalise the path, so write the request line by hand
  return new Promise((r, j) => {
    const sock = connect(port, '127.0.0.1', () => sock.end(`GET ${target} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer ${token}\r\nConnection: close\r\n\r\n`));
    let out = '';
    sock.on('data', (d) => { out += d; });
    sock.on('end', () => { count++; r(out.split('\r\n')[0]); });
    sock.on('error', j);
  });
}
const lease = (holder = 'fresh-appfour-1-a1b2c3', opts = {}) => http('POST', '/codex/lease', { body: { holder }, ...opts });
const holder = async () => (await http('GET', '/codex/lease?slot=appfour-1', { key: slotKey })).json.holder;
const settle = (body, opts = { key: slotKey }) => http('POST', '/codex/settle', { body: { slot: 'appfour-1', ...body }, ...opts });
function reset() {
  writeFileSync(plog, '');
  writeFileSync(store, oldAuth, { mode: 0o644 });
  rmSync(`${store}.bak`, { force: true });
  rmSync(join(state, 'lease.json'), { force: true });
  control('claude'); control('codex');
}
async function fresh(fn) { reset(); const s = await start(); try { await fn(s); } finally { await s.stop(); } }

try {
  // 1. usage shape, cache, probe env
  await fresh(async (s) => {
    const r = await http('GET', '/usage');
    assert.equal(r.status, 200);
    assert.equal(r.type, 'application/json');
    assert.deepEqual(Object.keys(r.json).sort(), ['observedAt', 'providers', 'schema']);
    assert.equal(r.json.schema, 1);
    assert.ok(!Number.isNaN(Date.parse(r.json.observedAt)));
    assert.deepEqual(r.json.providers, { claude: { quota: quotaOf('claude') }, codex: { quota: quotaOf('codex'), lease: { held: false } } });
    for (const p of ['claude', 'codex']) assert.deepEqual(JSON.parse(readFileSync(join(dir, `${p}.env`), 'utf8')), ['HOME', 'PATH']);
    assert.match(s.stderr(), /probe codex start/); assert.match(s.stderr(), /probe claude exit 0/);
    const before = readFileSync(plog, 'utf8');
    assert.deepEqual((await http('GET', '/usage')).json.providers, r.json.providers);
    assert.equal(readFileSync(plog, 'utf8'), before, 'cached usage ran a probe');
  });

  // 2. bearer
  await fresh(async (s) => {
    for (const auth of [null, 'c3'.repeat(32), 'a1', `${token}00`]) {
      assert.equal((await http('GET', '/usage', { auth })).status, 401);
      assert.equal((await lease(undefined, { auth })).status, 401);
      assert.equal((await http('GET', '/nope', { auth })).status, 401);
      assert.equal((await http('GET', '/CANARY_PATH_xyz?slot=appfour-1', { auth })).status, 401);
    }
    assert.match(s.stderr(), /GET \(unknown\) 401/);
    assert.ok(!s.stderr().includes('CANARY_PATH'), 'logged an unauthenticated path');
    assert.equal(readFileSync(plog, 'utf8'), '', 'unauthenticated request probed');
    assert.equal(existsSync(join(state, 'lease.json')), false, 'unauthenticated request leased');
  });

  // 3. one provider failing never affects the other
  for (const [p, ctl, reason] of [
    ['claude', { out: { schema: 1, error: 'provider_timeout' }, exit: 1 }, 'provider_timeout'],
    ['claude', { out: 'not json' }, 'probe_failed'],
    ['claude', { out: { schema: 1, error: 'Bad Code' }, exit: 1 }, 'probe_failed'],
    ['claude', { out: { ...ok('claude').out, accountBindingMatched: false } }, 'probe_failed'],
    ['claude', { ...ok('claude'), exit: 1 }, 'probe_failed'],
    ['codex', { out: { schema: 1, error: 'absent_login' }, exit: 1 }, 'absent_login'],
  ]) {
    await fresh(async () => {
      control(p, ctl);
      const other = p === 'claude' ? 'codex' : 'claude';
      const r = await http('GET', '/usage');
      assert.deepEqual(r.json.providers[p].quota, { state: 'unknown', reason });
      assert.deepEqual(r.json.providers[other].quota, quotaOf(other));
    });
  }
  await fresh(async () => {
    control('claude', { ...ok('claude'), sleep: 70000 });
    const t = Date.now(), r = await http('GET', '/usage');
    assert.ok(Date.now() - t >= 59000 && Date.now() - t < 69000, 'probe timeout');
    assert.deepEqual(r.json.providers.claude.quota, { state: 'unknown', reason: 'probe_failed' });
    assert.deepEqual(r.json.providers.codex.quota, quotaOf('codex'));
  });

  // 4. concurrent misses share one probe per provider, providers in parallel
  await fresh(async () => {
    control('claude', { ...ok('claude'), sleep: 500 }); control('codex', { ...ok('codex'), sleep: 500 });
    const rs = await Promise.all(Array.from({ length: 6 }, () => http('GET', '/usage')));
    for (const r of rs) assert.deepEqual(r.json.providers, rs[0].json.providers);
    assert.equal(starts('claude'), 1); assert.equal(starts('codex'), 1);
    const lines = readFileSync(plog, 'utf8').trim().split('\n');
    assert.ok(lines.findIndex((l) => l.endsWith('end')) === 2, 'probes ran one after another');
  });

  // 5. a lease waits for the in-flight codex probe
  await fresh(async () => {
    control('codex', { ...ok('codex'), sleep: 1500 });
    const u = http('GET', '/usage').catch((e) => e); // awaited after the assertion below
    while (!readFileSync(plog, 'utf8').includes('codex start')) await new Promise((r) => setTimeout(r, 20));
    const r = await lease();
    assert.equal(r.status, 200);
    assert.ok(readFileSync(plog, 'utf8').includes('codex end'), 'lease answered while a codex probe held the store');
    await u;
  });

  // 6. lease, second lease, usage while leased, store missing
  await fresh(async () => {
    const r = await lease();
    assert.equal(r.status, 200);
    assert.equal(r.buf.toString(), oldAuth);
    assert.equal(JSON.parse(readFileSync(join(state, 'lease.json'), 'utf8')).holder, 'fresh-appfour-1-a1b2c3');
    const again = await lease('fresh-other-1-abcdef');
    assert.equal(again.status, 409); assert.deepEqual(again.json, { held: true });
    const u = await http('GET', '/usage');
    assert.deepEqual(u.json.providers.codex, { quota: { state: 'unknown', reason: 'leased' }, lease: { held: true } });
    assert.deepEqual(u.json.providers.claude.quota, quotaOf('claude'));
    assert.equal(starts('codex'), 0, 'codex probed while leased');
  });
  await fresh(async () => {
    renameSync(store, `${store}.away`);
    assert.equal((await lease()).status, 503);
    assert.equal(await holder(), null);
    assert.equal(existsSync(join(state, 'lease.json')), false);
    renameSync(`${store}.away`, store);
  });

  // 7. the lease survives a restart
  reset();
  let s = await start();
  assert.equal((await lease()).status, 200);
  await s.stop();
  s = await start();
  assert.equal((await lease('fresh-other-1-abcdef')).status, 409);
  assert.equal(await holder(), 'fresh-appfour-1-a1b2c3');

  // 8. host routes need the slot key; slot is validated
  for (const key of [undefined, 'c3'.repeat(32), 'b2']) {
    assert.equal((await http('GET', '/codex/lease?slot=appfour-1', { key })).status, 403);
    assert.equal((await settle({ holder: 'fresh-appfour-1-a1b2c3', auth: newAuth() }, { key })).status, 403);
  }
  // the bearer is never a slot key
  assert.equal((await http('GET', '/codex/lease?slot=appfour-1', { key: token })).status, 403);
  assert.equal(await holder(), 'fresh-appfour-1-a1b2c3');
  assert.equal(readFileSync(store, 'utf8'), oldAuth);
  for (const q of ['', '?slot=', '?slot=CoPay-1', `?slot=${'a'.repeat(81)}`, '?other=x']) assert.equal((await http('GET', `/codex/lease${q}`, { key: slotKey })).status, 400);
  assert.equal((await http('GET', `/codex/lease?slot=${'a'.repeat(80)}`, { key: slotKey })).status, 200);
  assert.match(s.stderr(), /GET \/codex\/lease slot=appfour-1 200/);

  // 11. a non-holder is ignored
  const ignored = await settle({ holder: 'fresh-other-1-abcdef', auth: newAuth() });
  assert.deepEqual(ignored.json, { ignored: true });
  assert.equal(await holder(), 'fresh-appfour-1-a1b2c3');
  assert.equal(readFileSync(store, 'utf8'), oldAuth);

  // 9. a valid refreshed login is swapped in and the lock released
  writeFileSync(plog, '');
  const swapped = await settle({ holder: 'fresh-appfour-1-a1b2c3', auth: newAuth() });
  assert.deepEqual(swapped.json, { released: true, swapped: true });
  assert.equal(readFileSync(store, 'utf8'), newAuth());
  assert.equal(readFileSync(`${store}.bak`, 'utf8'), oldAuth);
  assert.equal(statSync(store).mode & 0o777, 0o600);
  assert.equal(statSync(`${store}.bak`).mode & 0o777, 0o600);
  assert.equal(await holder(), null);
  assert.equal(existsSync(join(state, 'lease.json')), false);
  assert.deepEqual((await http('GET', '/usage')).json.providers.codex, { quota: quotaOf('codex'), lease: { held: false } });
  assert.equal(starts('codex'), 1, 'release did not invalidate the codex cache');
  await s.stop();

  // 10, 12. settle without a swap: released, store byte-identical
  await fresh(async () => {
    await http('GET', '/usage');
    assert.equal((await lease()).status, 200);
    assert.deepEqual((await settle({ holder: 'fresh-appfour-1-a1b2c3', auth: null })).json, { released: true, swapped: false });
    assert.equal((await http('GET', '/usage')).json.providers.codex.quota.state, 'reported');
    assert.equal(starts('codex'), 2, 'release did not invalidate the codex cache');
    const bad = [
      [null, undefined],
      ['x'.repeat(10), 'not_json'],
      [newAuth((a) => { a.pad = 'p'.repeat(65536); }), 'too_large'],
      [newAuth((a) => { delete a.tokens.refresh_token; }), 'no_refresh_token'],
      [newAuth((a) => { a.tokens.refresh_token = ''; }), 'no_refresh_token'],
      ...['access_token', 'id_token'].flatMap((k) => [
        [newAuth((a) => { delete a.tokens[k]; }), 'bad_tokens'],
        [newAuth((a) => { a.tokens[k] = { t: 'x' }; }), 'bad_tokens'],
        [newAuth((a) => { a.tokens[k] = 42; }), 'bad_tokens'],
        [newAuth((a) => { a.tokens[k] = ''; }), 'bad_tokens'],
      ]),
      [newAuth((a) => { a.tokens.account_id = 'acct-2'; }), 'account_mismatch'],
      [newAuth((a) => { a.last_refresh = '2026-10-01T00:00:00Z'; }), 'stale'],
      [newAuth((a) => { a.last_refresh = 'yesterday'; }), 'stale'],
      [newAuth((a) => { a.OPENAI_API_KEY = 'sk-x'; }), 'api_key'],
      [newAuth((a) => { a.auth_mode = 'apikey'; }), 'auth_mode'],
      ['[]', 'not_object'],
      [{ refresh_token: 'RT_NEW_CANARY' }, 'auth_not_string'],
    ];
    for (const [auth, reason] of bad) {
      assert.equal((await lease()).status, 200);
      const r = await settle({ holder: 'fresh-appfour-1-a1b2c3', auth });
      assert.deepEqual(r.json, reason ? { released: true, swapped: false, reason } : { released: true, swapped: false });
      assert.equal(readFileSync(store, 'utf8'), oldAuth, `store changed by ${reason}`);
      assert.equal(existsSync(`${store}.bak`), false);
      assert.equal(await holder(), null);
    }
  });

  // 10b. a broker-side store fault is a 500 that keeps the lease; the guest's login is not lost
  await fresh(async () => {
    const h = 'fresh-appfour-1-a1b2c3';
    const faults = [
      ['missing', () => rmSync(store)],
      ['not json', () => writeFileSync(store, 'not json')],
      ['no account_id', () => writeFileSync(store, JSON.stringify({ tokens: {}, last_refresh: '2026-11-01T00:00:00Z' }))],
      ['bad last_refresh', () => writeFileSync(store, JSON.stringify({ tokens: { account_id: 'acct-1' }, last_refresh: 'yesterday' }))],
    ];
    for (const [name, break_] of faults) {
      rmSync(`${store}.bak`, { force: true });
      writeFileSync(store, oldAuth);
      assert.equal((await lease()).status, 200);
      break_();
      const before = existsSync(store) ? readFileSync(store) : null;
      const r = await settle({ holder: h, auth: newAuth() });
      assert.equal(r.status, 500, name);
      assert.deepEqual(r.json, { error: 'store_unreadable' }, name);
      assert.equal(await holder(), h, `${name}: lease released`);
      assert.equal(existsSync(join(state, 'lease.json')), true, name);
      assert.deepEqual(existsSync(store) ? readFileSync(store) : null, before, `${name}: store changed`);
      assert.equal(existsSync(`${store}.bak`), false);
      writeFileSync(store, oldAuth);
      assert.deepEqual((await settle({ holder: h, auth: newAuth() })).json, { released: true, swapped: true }, name);
      assert.equal(await holder(), null);
      assert.equal(readFileSync(store, 'utf8'), newAuth());
    }
  });

  // 13. lease holders
  await fresh(async () => {
    for (const h of ['fresh-appfour-1-a1b2c3', `fresh-${'a'.repeat(80)}`]) {
      assert.equal((await lease(h)).status, 200);
      assert.deepEqual((await settle({ holder: h, auth: null })).json, { released: true, swapped: false });
    }
    for (const h of ['fresh-Upper-1', 'x-1', `fresh-${'a'.repeat(81)}`, 'fresh-', 42, null, ['fresh-a']]) assert.equal((await lease(h)).status, 400);
    assert.equal((await http('POST', '/codex/lease', { body: {} })).status, 400);
    assert.equal(await holder(), null);
  });

  // 14. bodies, paths, methods
  await fresh(async (s) => {
    const big = Buffer.from(JSON.stringify({ holder: 'fresh-appfour-1-a1b2c3', pad: 'p'.repeat(262144) }));
    assert.equal((await http('POST', '/codex/lease', { raw: big })).status, 413);
    assert.equal(await holder(), null);
    for (const raw of ['[1]', '"fresh-a"', 'null', 'not json', '']) assert.equal((await http('POST', '/codex/lease', { raw: Buffer.from(raw) })).status, 400);
    for (const raw of ['[1]', 'not json']) assert.equal((await http('POST', '/codex/settle', { raw: Buffer.from(raw), key: slotKey })).status, 400);
    assert.equal((await http('GET', '/nope')).status, 404);
    assert.equal((await http('POST', '/CANARY_PATH_xyz', { raw: Buffer.from('{}') })).status, 404);
    assert.match(s.stderr(), /POST \(unknown\) 404/);
    assert.ok(!s.stderr().includes('CANARY_PATH') && !s.stderr().includes('/nope'), 'logged an unknown path');
    assert.equal((await http('GET', '/codex/settle')).status, 405);
    assert.equal((await http('DELETE', '/usage')).status, 405);
    assert.equal(readFileSync(plog, 'utf8'), '');
  });

  // 16. an unparseable request target is a 400, and the broker keeps serving
  await fresh(async (s) => {
    for (const target of ['//[', 'http://[']) assert.equal(await rawTarget(target), 'HTTP/1.1 400 Bad Request', target);
    assert.equal((await http('GET', '/usage')).status, 200);
    assert.match(s.stderr(), /GET \(bad target\) 400/);
    assert.ok(!s.stderr().includes('['), 'logged the raw target');
  });

  // 17. a stalled request body is cut off, and the broker keeps serving
  await fresh(async (s) => {
    const sock = connect(port, '127.0.0.1');
    let got = '';
    sock.on('data', (d) => { got += d; });
    sock.on('error', () => {});
    sock.write(`POST /codex/lease HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer ${token}\r\nContent-Type: application/json\r\nContent-Length: 1000\r\n\r\n{"holder"`);
    const closed = new Promise((r) => sock.on('close', r));
    const t0 = Date.now();
    assert.equal(await Promise.race([closed.then(() => 'closed'), new Promise((r) => setTimeout(() => r('open'), 15000))]), 'closed', 'stalled body held the socket');
    assert.ok(Date.now() - t0 >= 5000, 'cut off before the timeout');
    assert.ok(got === '' || got.startsWith('HTTP/1.1 408'), got.split('\r\n')[0]);
    assert.equal((await http('GET', '/usage')).status, 200);
    assert.equal(await holder(), null);
  });

  // 18. a stale wider-mode tmp never holds the secret, and does not survive a settle
  await fresh(async () => {
    assert.equal((await lease()).status, 200);
    writeFileSync(`${store}.tmp`, 'STALE', { mode: 0o644 });
    const stale = join(dir, 'stale-inode');
    linkSync(`${store}.tmp`, stale);  // reusing the old inode would write the secret into this file
    assert.equal((await settle({ holder: 'fresh-appfour-1-a1b2c3', auth: newAuth() })).status, 200);
    assert.equal(statSync(store).mode & 0o777, 0o600);
    assert.ok(readFileSync(store, 'utf8').includes('RT_NEW_CANARY'));
    assert.ok(!existsSync(`${store}.tmp`), 'tmp survived');
    assert.equal(readFileSync(stale, 'utf8'), 'STALE', 'secret was written into the stale tmp inode');
  });

  // The real broker and operator signer talk to a local GitHub HTTP fixture. Only the destination changes.
  reset();
  const appFile = join(dir, 'app.json'), { privateKey, publicKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const privatePem = privateKey.export({ type: 'pkcs8', format: 'pem' });
  canaries.push(privatePem.trim().split('\n')[1]);
  writeFileSync(appFile, JSON.stringify({ clientId: '123', installation: 456, privateKey: privatePem }));
  const pinFile = join(dir, 'producer-sha'), pin = 'b'.repeat(40);
  writeFileSync(cfgPath, JSON.stringify({ ...config, sourceConfigFile: appFile, buildPinFile: pinFile }));
  const oidc = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const jwk = { ...oidc.publicKey.export({format: 'jwk'}), kid: 'fixture-key', alg: 'RS256', use: 'sig' };
  const issuer = 'https://token.actions.githubusercontent.com';
  function jwt(changes = {}, signingKey = oidc.privateKey, header = {}) {
    const now = Math.floor(Date.now() / 1000);
    const claims = { iss: issuer, aud: 'shipyard:build-source', iat: now, nbf: now - 10, exp: now + 300,
      repository: 'example-org/app-one', repository_id: '1001', repository_visibility: 'private',
      event_name: 'pull_request', ref: 'refs/pull/12/merge',
      workflow_ref: 'example-org/app-one/.github/workflows/pr.yml@refs/pull/12/merge',
      job_workflow_ref: 'example-org/policy-repo/.github/workflows/prepare-build-source.yml@' + pin,
      job_workflow_sha: pin, ...changes };
    const encode = o => Buffer.from(JSON.stringify(o)).toString('base64url');
    const payload = encode({ alg: 'RS256', kid: jwk.kid, ...header }) + '.' + encode(claims);
    const signed = payload + '.' + sign('RSA-SHA256', Buffer.from(payload), signingKey).toString('base64url');
    canaries.push(signed);
    return signed;
  }
  const sourceEntry = resolve('scripts/review-source-access.mjs');
  function enroll(repo, id) {
    const result = spawnSync(process.execPath, [sourceEntry, 'identity', cfgPath, repo, String(id)], { encoding: 'utf8' });
    assert.equal(result.status, 0); assert.equal(result.stderr, '');
    const credential = result.stdout.trimEnd(); canaries.push(credential); return credential;
  }
  const origin = enroll('example-org/Origin', 17);
  const permissions = { contents: 'read', pull_requests: 'read' };
  let policyText = '["example-org/origin", example-org/Peer, example-org/also]';
  const metadata = { origin: 17, peer: 18, also: 19, 'policy-repo': 20, 'review-policy': 22, ungrouped: 21 };
  const posts = [], credentials = new Map();
  let fault = '', fixtureError = null, jwksReads = 0, appRequests = 0;
  const upstream = createServer(async (req, res) => {
    function reply(status, body) { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(body)); }
    try {
      if (req.url === '/.well-known/jwks') {
        jwksReads++;
        assert.equal(req.method, 'GET');
        assert.ok(!req.headers.authorization, 'credential sent to JWKS');
        return reply(200, { keys: [jwk] });
      }
      appRequests++;
      const auth = req.headers.authorization.slice(7);
      const policy = [policyText, '- example-org/peer\n- example-org/indirect\n'];
      if (req.url.startsWith('/app/') || req.url.endsWith('/installation')) {
        canaries.push(auth);
        const [header, payload, sig] = auth.split('.');
        assert.ok(verify('RSA-SHA256', Buffer.from(header + '.' + payload), publicKey, Buffer.from(sig, 'base64url')));
        assert.equal(JSON.parse(Buffer.from(header, 'base64url')).alg, 'RS256');
        const claims = JSON.parse(Buffer.from(payload, 'base64url')), now = Date.now() / 1000;
        assert.equal(claims.iss, '123'); assert.ok(claims.iat < now && claims.exp > now && claims.exp < now + 600);
        if (req.url === '/app/installations/456') {
          return reply(200, { id: 456, account: { login: 'example-org' }, suspended_at: null,
            repository_selection: fault === 'all' ? 'all' : 'selected', permissions: { metadata: 'read', ...permissions } });
        }
        if (req.url.endsWith('/installation')) {
          assert.ok(['/repos/example-org/peer/installation', '/repos/example-org/also/installation'].includes(req.url));
          return reply(fault === 'absent' && req.url.includes('/also/') ? 404 : 200, { id: 456 });
        }
        assert.equal(req.url, '/app/installations/456/access_tokens'); assert.equal(req.method, 'POST');
        let raw = ''; for await (const chunk of req) raw += chunk; const body = JSON.parse(raw);
        posts.push(body);
        if (body.permissions.pull_requests && ['absent', 'ambiguous'].includes(fault)) return reply(422, {});
        const buildTargets = { 2001: 'peer-lib', 1004: 'web-dashboard', 1003: 'app-three', 1006: 'ApiServer', 1005: 'AppFour' };
        const names = body.repository_ids ? body.repository_ids.map(id => buildTargets[id]) : body.repositories;
        assert.ok(Array.isArray(names) && names.length);
        const token = randomBytes(32).toString('hex'); canaries.push(token);
        credentials.set(token, body);
        const returned = names.map(n => ({ full_name: 'example-org/' + ((n === 'origin' || body.repository_ids) && fault === 'rename' ? 'renamed' : n), private: !(fault === 'public' && (n === 'peer' || body.repository_ids)),
          id: fault === 'recreated' ? 94 : (body.repository_ids?.[0] ?? metadata[n] ?? 17) }));
        if (fault === 'extra' && (body.permissions.pull_requests || body.repository_ids)) returned.push({ full_name: 'example-org/extra', id: 99, private: true });
        const issuerTime = (Math.floor(Date.now() / 1000) + 5) * 1000;
        res.setHeader('date', new Date(issuerTime).toUTCString());
        return reply(201, { token, expires_at: new Date(issuerTime + (fault === 'expired' ? -1000 : fault === 'long' ? 7200000 : 3600000)).toISOString(),
          permissions: { metadata: 'read', ...body.permissions, ...(fault === 'wide' && { issues: 'write' }), ...(fault === 'extra-read' && permissions) }, repositories: returned });
      }
      const grant = credentials.get(auth);
      assert.deepEqual(grant.permissions, { contents: 'read' });
      // The groups come from the review policy repository, never from the build producer's.
      assert.ok(grant.repositories.includes('review-policy') && !grant.repositories.includes('policy-repo') && grant.repositories.length <= 2);
      assert.equal(req.url, '/graphql'); assert.equal(req.method, 'POST');
      let raw = ''; for await (const chunk of req) raw += chunk;
      const { query, variables } = JSON.parse(raw);
      assert.deepEqual(variables, { owner: 'example-org', name: 'review-policy' });
      assert.match(query, /repository\(owner: \$owner, name: \$name\)/);
      assert.match(query, /object\(expression:"HEAD:review-groups"\)/);
      // The default branch decides membership, never a hard-coded main that may differ from it.
      assert.doesNotMatch(query, /refs\/heads/);
      reply(200, { data: { repository: { object: { entries: policy.map((text, i) => ({
        mode: fault === 'symlink' ? 0o120000 : 0o100644, name: i + '.yml', object: { text, isTruncated: fault === 'truncated' },
      })) } } } });
    } catch (e) { fixtureError = e; reply(500, {}); }
  });
  await new Promise(r => upstream.listen(0, '127.0.0.1', r));
  const preload = join(dir, 'github.mjs');
  const unexpectedUrl = join(dir, 'unexpected-destination');
  writeFileSync(preload, `import { writeFileSync } from 'node:fs';
    const http = globalThis.fetch; globalThis.fetch = (url, options) => {
    if (url === '${issuer}/.well-known/jwks') return http('http://127.0.0.1:${upstream.address().port}/.well-known/jwks', options);
    if (!url.startsWith('https://api.github.com/')) {
      writeFileSync(${JSON.stringify(unexpectedUrl)}, 'unexpected destination');
      throw Error();
    }
    return http(url.replace('https://api.github.com', 'http://127.0.0.1:${upstream.address().port}'), options);
  };`);
  const source = (repositories, auth = origin) => http('POST', '/source/token', { auth, body: { repositories } });
  const broker = await start(['--import', preload]);
  try {
    // Readiness and retrieval require a signed guest origin; they never exercise the full provider login.
    const claude = (method, auth = origin, path = '/claude/token') => http(method, path, { auth });
    const denied = async (method, auth, status) => {
      const r = await claude(method, auth);
      assert.equal(r.status, status);
      assert.equal(r.cache, 'no-store');
      noSecrets(r.buf.toString());
      if (method === 'HEAD') assert.equal(r.buf.length, 0);
    };
    for (const method of ['GET', 'HEAD']) await denied(method, origin, 503);
    writeFileSync(claudeTokenFile, claudeToken + '\n');
    const ready = await claude('HEAD');
    assert.equal(ready.status, 204); assert.equal(ready.buf.length, 0); assert.equal(ready.cache, 'no-store');
    const retrieved = await claude('GET');
    assert.equal(retrieved.status, 200); assert.equal(retrieved.type, 'text/plain'); assert.equal(retrieved.cache, 'no-store');
    assert.ok(retrieved.buf.equals(Buffer.from(claudeToken)), 'retrieval changed token bytes');
    assert.equal((await claude('POST')).status, 405);
    for (const method of ['GET', 'HEAD']) {
      await denied(method, token, 403);
      for (const auth of [null, 'bad', origin.replace('.17.', '.18.'), jwt()]) await denied(method, auth, 401);
    }
    assert.equal((await claude('GET', origin, '/claude/token?slot=' + claudeToken)).status, 200);
    assert.equal((await claude('GET', origin, '/not-a-route?slot=' + claudeToken)).status, 404);
    for (const bad of ['', 'sk-ant-api03-' + 'a'.repeat(64), 'sk-ant-oat01-short', claudeToken + '\n\n', claudeToken + '\r\n',
      ' ' + claudeToken, claudeToken + ' ', claudeToken + '\u0000', claudeToken + '\u2028', 'sk-ant-oat01-' + 'a'.repeat(4097)]) {
      writeFileSync(claudeTokenFile, bad);
      for (const method of ['GET', 'HEAD']) await denied(method, origin, 503);
    }
    rmSync(claudeTokenFile);
    symlinkSync(store, claudeTokenFile);
    for (const method of ['GET', 'HEAD']) await denied(method, origin, 503);
    rmSync(claudeTokenFile);
    writeFileSync(claudeTokenFile, claudeToken);
    assert.ok((await claude('GET')).buf.equals(Buffer.from(claudeToken)), 'unterminated token not returned');
    assert.equal((await claude('HEAD', enroll('example-org/ungrouped', 21))).status, 204);
    assert.equal((await lease(undefined, { auth: origin })).status, 200);
    // Removing the file disables issuance immediately, including while Codex is leased.
    rmSync(claudeTokenFile);
    for (const method of ['GET', 'HEAD']) await denied(method, origin, 503);
    assert.equal(await holder(), 'fresh-appfour-1-a1b2c3');
    assert.equal((await http('GET', '/usage', { auth: origin })).status, 200);
    // The longest slug issuance accepts must still authenticate: the verifier's bound derives from the same limits.
    assert.equal((await http('GET', '/usage', { auth: enroll('example-org/' + 'a'.repeat(100), 30) })).status, 200, 'maximum-length slug');
    assert.equal((await http('GET', '/codex/lease?slot=a', { auth: origin, key: slotKey })).status, 403);
    assert.equal((await settle({ holder: 'fresh-appfour-1-a1b2c3', auth: null }, { auth: origin, key: slotKey })).status, 403);
    assert.equal((await settle({ holder: 'fresh-appfour-1-a1b2c3', auth: null })).status, 200);
    assert.deepEqual((await source(['example-org/peer'], token)).json, { error: 'source_identity_required' });
    assert.equal((await source(['example-org/peer'], origin.replace('.17.', '.18.'))).status, 401);
    for (const bad of [null, [], [17], ['example-org/..'], ['example-org/peer', 'example-org/Peer']]) assert.equal((await source(bad)).status, 400);
    assert.equal(posts.length, 0);
    for (const peer of ['example-org/indirect', 'example-org/other', 'example-org/origin']) assert.deepEqual((await source([peer])).json, { error: 'outside_group' });
    assert.deepEqual((await source(['example-org/peer'], enroll('example-org/ungrouped', 21))).json, { error: 'outside_group' });
    assert.ok(posts.every(p => p.repositories?.includes('review-policy') && !p.permissions.pull_requests));
    posts.length = 0;
    const good = await source(['example-org/Peer', 'example-org/also']);
    assert.equal(good.status, 200);
    assert.deepEqual(posts, [
      { repositories: ['review-policy','origin'], permissions: { contents: 'read' } },
      { repositories: ['peer','also'], permissions },
    ]);
    assert.deepEqual(credentials.get(good.json.token), posts.at(-1));
    assert.ok((await source(['example-org/peer','example-org/also'])).json.token !== good.json.token);
    for (fault of ['all', 'public', 'rename', 'recreated', 'truncated', 'symlink', 'wide', 'long', 'extra']) {
      assert.deepEqual((await source(['example-org/peer'])).json, { error: 'source_denied' }, fault);
    }
    for (fault of ['absent', 'ambiguous']) {
      posts.length = 0;
      assert.deepEqual((await source(['example-org/peer','example-org/also'])).json, fault === 'absent'
        ? { error: 'installation_unavailable', repository: 'example-org/also' } : { error: 'source_denied' });
      assert.equal(posts.length, 2, 'retried a failed mint');
    }
    fault = '';
    policyText = '- example-org/origin\n- example-org/also\n';
    assert.deepEqual((await source(['example-org/peer'])).json, { error: 'outside_group' });
    policyText += '---\n- example-org/peer\n';
    assert.deepEqual((await source(['example-org/peer'])).json, { error: 'source_denied' });
    // The build route uses a GitHub-signed identity and mints once, by the one approved immutable target ID.
    const build = (auth, body = { repository: 'example-org/peer-lib', operation: 'pull-metadata' }) => http('POST', '/build/token', { auth, body });
    const goodJwt = jwt();
    const second = 'c'.repeat(40), shas = (n) => Array.from({ length: n }, (_, i) => String(i).repeat(40).slice(0, 40));
    // A missing, malformed or oversized producer set grants nothing, and the broker keeps serving everything else.
    for (const setting of [undefined, 'main', pin + 'x', pin + '\r\n', pin + '\n\n', '\n' + pin, pin + '\nnothex\n', pin.toUpperCase(),
      [pin, ...shas(8)].join('\n') + '\n', '']) {
      if (setting === undefined) rmSync(pinFile, { force: true }); else writeFileSync(pinFile, setting);
      assert.equal((await build(goodJwt)).status, 401, 'disabled build');
      assert.equal((await http('GET', '/usage')).status, 200);
    }
    assert.equal(jwksReads, 0, 'a missing or malformed producer set must not reach the OIDC keys');
    // A legacy one-line file loads, with or without its newline; eight producers are the most.
    for (const setting of [pin, pin + '\n']) { writeFileSync(pinFile, setting); assert.equal((await build(goodJwt)).status, 200, 'legacy one-line set'); }
    writeFileSync(pinFile, [...shas(7), pin].join('\n') + '\n');
    assert.equal((await build(goodJwt)).status, 200, 'eight producers');
    // Each member of a set is accepted, and only members: the signed sha and the signed ref must agree.
    writeFileSync(pinFile, pin + '\n' + second + '\n');
    const producerRef = (sha, repo = 'example-org/policy-repo', file = 'prepare-build-source.yml') => `${repo}/.github/workflows/${file}@${sha}`;
    assert.equal((await build(jwt({ job_workflow_sha: second, job_workflow_ref: producerRef(second) }))).status, 200, 'second producer');
    // GitHub owner and repository names are case-insensitive, so only that part of the signed ref may differ in case.
    assert.equal((await build(jwt({ job_workflow_ref: producerRef(pin, 'Example-Org/Policy-Repo') }))).status, 200, 'owner/repo case');
    for (const claims of [
      { job_workflow_sha: 'd'.repeat(40), job_workflow_ref: producerRef('d'.repeat(40)) },
      { job_workflow_sha: second, job_workflow_ref: producerRef(pin) },
      { job_workflow_sha: pin, job_workflow_ref: producerRef(pin, 'example-org/policy-repo', 'other.yml') },
      { job_workflow_sha: pin, job_workflow_ref: producerRef(pin, 'example-org/policy-repo', 'Prepare-Build-Source.yml') },
      { job_workflow_sha: pin, job_workflow_ref: producerRef(pin).replace('/.github/workflows/', '/.GitHub/Workflows/') },
      { job_workflow_sha: pin, job_workflow_ref: producerRef(pin, 'example-org/another-repo') },
    ]) assert.equal((await build(jwt(claims))).status, 401, JSON.stringify(claims));
    writeFileSync(pinFile, pin + '\n');
    const badRef = 'refs/heads/feature';
    const now = Math.floor(Date.now() / 1000);
    for (const claims of [
      { iss: 'another' }, { aud: 'another' }, { aud: ['another', 'shipyard:build-source'] },
      { exp: now - 1 }, { iat: now + 60 }, { nbf: now + 60 }, { exp: now + 86400 },
      { exp: undefined }, { nbf: undefined }, { iat: undefined },
      { job_workflow_sha: 'a'.repeat(40) }, { job_workflow_ref: 'example-org/policy-repo/.github/workflows/prepare-build-source.yml@main' },
      { job_workflow_ref: 'example-org/policy-repo/.github/workflows/pr-ci.yml@' + pin },
      { repository_visibility: 'public' }, { repository_id: '1002' }, { repository: 'other/app-one' },
      { event_name: 'push' }, { event_name: 'pull_request_target' }, { event_name: 'workflow_dispatch' },
      { workflow_ref: 'example-org/app-one/.github/workflows/other.yml@refs/pull/12/merge' },
      { ref: 'refs/pull/13/merge' }, { ref: badRef, workflow_ref: 'example-org/app-one/.github/workflows/pr.yml@' + badRef },
    ]) assert.equal((await build(jwt(claims))).status, 401);
    for (const auth of [null, token, origin, jwt({}, privateKey, {jku: 'https://example.invalid/keys'}), jwt({}, oidc.privateKey, {alg: 'HS256'})]) {
      assert.equal((await build(auth)).status, 401);
    }
    for (const path of ['/usage', '/codex/lease', '/codex/settle', '/source/token']) {
      assert.equal((await http(path === '/usage' ? 'GET' : 'POST', path, { auth: goodJwt, key: slotKey, body: {} })).status, 401);
    }
    const beforeBuild = appRequests;
    for (const body of [
      { repository: 'example-org/AppFour', operation: 'pull-metadata' }, { repository: ['example-org/peer-lib', 'example-org/peer-lib'], operation: 'pull-metadata' },
      { repository: 'example-org/peer-lib', operation: 'write' }, { repository: 'example-org/peer-lib', operation: 'checkout' },
      { repository: 'example-org/peer-lib', operation: 'pull-metadata', permissions: {contents: 'write'} },
    ]) assert.equal((await build(goodJwt, body)).status, 403);
    assert.equal(appRequests, beforeBuild, 'invalid build request contacted the App');
    const contents = { contents: 'read' };
    const pulls = { pull_requests: 'read' };
    const checkoutReads = { contents: 'read', pull_requests: 'read' };
    const routes = [
      ['app-one','1001','peer-lib',2001,'commit-metadata',contents],
      ['app-two','1002','peer-lib',2001,'checkout',checkoutReads],
      ['app-three','1003','web-dashboard',1004,'checkout',checkoutReads],
      ['web-dashboard','1004','app-three',1003,'pull-metadata',pulls],
      ['AppFour','1005','ApiServer',1006,'checkout',checkoutReads],
      ['ApiServer','1006','AppFour',1005,'pull-metadata',pulls],
    ];
    for (const [name, id, peer, peerId, operation, expectedReads] of routes) {
      const repository = 'example-org/' + name;
      const auth = jwt({ repository, repository_id: id, workflow_ref: repository + '/.github/workflows/pr.yml@refs/pull/12/merge' });
      posts.length = 0;
      const body = { repository: 'example-org/' + peer, operation };
      const result = await build(auth, body);
      assert.equal(result.status, 200, name);
      assert.deepEqual(posts, [{repository_ids: [peerId], permissions: expectedReads}]);
      assert.equal(credentials.get(result.json.token), posts[0]);
      assert.ok(Date.parse(result.json.expires_at) > Date.now());
      if (operation === 'pull-metadata') {
        assert.equal((await build(auth, {...body, operation: 'checkout'})).status, 403);
        assert.equal((await build(auth, {...body, operation: 'commit-metadata'})).status, 200);
        assert.deepEqual(posts.at(-1).permissions, { contents: 'read' });
      }
    }
    const dispatch = { event_name: 'workflow_dispatch', ref: 'refs/heads/main', workflow_ref: 'example-org/app-one/.github/workflows/xcode.yml@refs/heads/main' };
    const checkout = {repository: 'example-org/peer-lib', operation: 'checkout'};
    assert.equal((await build(jwt(dispatch), checkout)).status, 200);
    assert.deepEqual(posts.at(-1), {repository_ids: [2001], permissions: checkoutReads});
    for (const changes of [
      { workflow_ref: 'example-org/app-one/.github/workflows/pr.yml@refs/heads/main' },
      { ref: badRef, workflow_ref: 'example-org/app-one/.github/workflows/xcode.yml@' + badRef },
      { repository: 'example-org/app-two', repository_id: '1002', workflow_ref: 'example-org/app-two/.github/workflows/xcode.yml@refs/heads/main' },
    ]) assert.equal((await build(jwt({...dispatch, ...changes}), checkout)).status, 401);
    for (fault of ['all','public','rename','recreated','wide','extra-read','long','expired','extra']) {
      const result = await build(goodJwt);
      assert.equal(result.status, 403, fault);
      assert.ok(!Object.hasOwn(result.json, 'token'));
    }
    assert.equal(jwksReads, 1, 'expected a cached JWKS from the fixed issuer');
    assert.equal((await http('POST', '/build/token?slot=' + token, { auth: goodJwt, body: {} })).status, 403);
    assert.equal((await lease()).status, 200);
    rmSync(pinFile);
    assert.equal((await build(goodJwt)).status, 401);
    assert.equal(await holder(), 'fresh-appfour-1-a1b2c3');
    assert.equal((await settle({ holder: 'fresh-appfour-1-a1b2c3', auth: null })).status, 200);
    assert.ok(!existsSync(unexpectedUrl), 'broker fetched an untrusted destination');
    assert.equal(fixtureError, null);
  } catch (e) { console.error('review broker test failed:', String(e.message).slice(0, 400)); throw e;
  } finally { await broker.stop(); await new Promise(r => upstream.close(r)); }

  // A replacement signing key revokes all old guest credentials, even after issuance is enabled again.
  const rotated = 'd4'.repeat(32); canaries.push(rotated);
  writeFileSync(config.slotKeyFile, rotated + '\n');
  const newOrigin = enroll('example-org/origin', 17);
  await fresh(async () => {
    for (const enabled of [false, true]) {
      if (enabled) writeFileSync(claudeTokenFile, claudeToken);
      for (const method of ['GET', 'HEAD']) {
        const old = await http(method, '/claude/token', { auth: origin });
        assert.equal(old.status, 401); noSecrets(old.buf.toString());
      }
      assert.equal((await http('HEAD', '/claude/token', { auth: newOrigin })).status, enabled ? 204 : 503);
    }
    assert.ok((await http('GET', '/claude/token', { auth: newOrigin })).buf.equals(Buffer.from(claudeToken)));
  });
  rmSync(claudeTokenFile);
  writeFileSync(config.slotKeyFile, slotKey + '\n');
  // 15. config problems exit 2 before listening
  const exit2 = (cfg, why) => {
    writeFileSync(join(dir, 'bad.json'), typeof cfg === 'string' ? cfg : JSON.stringify(cfg));
    const r = spawnSync(process.execPath, [entry, join(dir, 'bad.json')], { encoding: 'utf8', env, timeout: 5000 });
    assert.equal(r.status, 2, why); assert.ok(!r.stderr.includes('listening'), why); noSecrets(r.stderr); count++;
  };
  reset();
  for (const k of Object.keys(config)) { const c = { ...config }; delete c[k]; exit2(c, `missing ${k}`); }
  exit2({ ...config, tokenFile: join(dir, 'absent') }, 'unreadable token');
  exit2({ ...config, slotKeyFile: join(dir, 'config.json') }, 'non-hex slot key');
  writeFileSync(join(dir, 'sametoken'), `${token}\n`);
  exit2({ ...config, slotKeyFile: join(dir, 'sametoken') }, 'slot key equal to token');
  exit2({ ...config, probeConfigs: { claude: config.probeConfigs.claude } }, 'missing probe config');
  exit2({ ...config, listen: { host: '127.0.0.1', port: '1' } }, 'bad port');
  exit2('[]', 'not an object');
  // The policy repository and the build origins are allowlisted at startup, and the failure names the key.
  const exit2Names = (cfg, key) => {
    writeFileSync(join(dir, 'bad.json'), JSON.stringify(cfg));
    const r = spawnSync(process.execPath, [entry, join(dir, 'bad.json')], { encoding: 'utf8', env, timeout: 5000 });
    assert.equal(r.status, 2, key); assert.match(r.stderr, new RegExp(`invalid config: ${key}`)); assert.ok(!r.stderr.includes('listening'), key); count++;
  };
  for (const bad of ['no-slash', 'example-org/', '/policy-repo', 'example-org/a/b', 'example-org/..', '../policy-repo', 'example-org/pol icy', '.example/policy-repo', '-x/y', 'x-/y', 'example-org/policy-repo\n', ' example-org/policy-repo', 42, null, ['example-org/policy-repo']]) {
    exit2Names({ ...config, policyRepo: bad }, 'policyRepo');
  }
  const exit2Origins = (origins, why, file = join(dir, 'origins.json')) => {
    writeFileSync(file, typeof origins === 'string' ? origins : JSON.stringify(origins));
    exit2Names({ ...config, buildOrigins: file }, 'buildOrigins'); count++;
  };
  // A rejected origins file is operator data: the log names the key and nothing it contained.
  const leak = (origins, why) => {
    writeFileSync(join(dir, 'origins.json'), origins);
    const r = spawnSync(process.execPath, [entry, (writeFileSync(join(dir, 'bad.json'), JSON.stringify({ ...config, buildOrigins: join(dir, 'origins.json') })), join(dir, 'bad.json'))], { encoding: 'utf8', env, timeout: 5000 });
    assert.equal(r.status, 2, why); assert.ok(!r.stderr.includes('ORIGINS_CANARY'), `${why}: origins content reached the log`); count++;
  };
  leak('{"ORIGINS_CANARY', 'malformed json');
  leak(JSON.stringify({ 'example-org/ORIGINS_CANARY': {} }), 'bad entry');
  leak(JSON.stringify({ 'example-org/app-two': { id: 'ORIGINS_CANARY', peer: 'example-org/x', peerId: 1 } }), 'bad value');
  const one = buildOrigins['example-org/app-two'];
  exit2Origins('{', 'malformed'); exit2Origins({}, 'empty'); exit2Origins([], 'array'); exit2Origins({ 'example-org/app-two': null }, 'null origin');
  exit2Origins({ 'other-org/app-two': one }, 'owner differs from the policy repository');
  exit2Origins({ 'example-org/app-two': { ...one, peer: 'other-org/peer-lib' } }, 'peer owner differs');
  exit2Origins({ 'example-org/app-two': { ...one, extra: 1 } }, 'unknown key');
  // JSON.parse keeps the last duplicate, so a repeated name must be refused wherever it is, including spelled with an escape.
  const entry2 = (checkout) => `{"id":"1002","peer":"example-org/peer-lib","peerId":2001,"checkout":${checkout}}`;
  exit2Origins(`{"example-org/app-two":${entry2(true)},"example-org/app-two":${entry2(false)}}`, 'same origin twice, conflicting checkout');
  exit2Origins(`{"example-org/app-two":${entry2(true)},"example-org/app-tw\\u006f":${entry2(true)}}`, 'same origin twice, one spelled with an escape');
  exit2Origins('{"example-org/app-two":{"id":"1002","peer":"example-org/peer-lib","peerId":2001,"checkout":true,"checkout":false}}', 'repeated field in one origin');
  exit2Origins('{"example-org/app-two":{"id":"1002","id":"1003","peer":"example-org/peer-lib","peerId":2001}}', 'repeated id in one origin');
  exit2Origins({ 'example-org/app-two': one, 'example-org/APP-Two': one }, 'duplicate after normalization');
  exit2Origins({ 'example-org/app-two': { ...one, id: '12a' } }, 'id not digits');
  exit2Origins({ 'example-org/app-two': { ...one, id: 1002 } }, 'id not a string');
  exit2Origins({ 'example-org/app-two': { ...one, peerId: '2001' } }, 'peerId not a number');
  exit2Origins({ 'example-org/app-two': { ...one, checkout: 'yes' } }, 'checkout not a bool');
  exit2Origins({ 'example-org/app-two': { ...one, dispatchWorkflow: '../x.yml' } }, 'dispatchWorkflow not a file name');
  // The installer runs the same validators on its staged inputs before publishing anything.
  const checkInputs = (policy, originsPath, review = 'example-org/review-policy\n') => {
    writeFileSync(join(dir, 'policy-repo'), policy);
    writeFileSync(join(dir, 'review-policy-repo'), review);
    return spawnSync(process.execPath, [resolve('scripts/check-broker-inputs.mjs'), join(dir, 'policy-repo'), originsPath, join(dir, 'review-policy-repo')], { encoding: 'utf8' });
  };
  for (const review of ['not-a-slug\n', 'example-org/review-policy\n\n', ' example-org/review-policy\n', 'other-org/review-policy\n', '']) {
    const r = checkInputs('example-org/policy-repo\n', originsFile, review); assert.equal(r.status, 1, JSON.stringify(review)); count++;
  }
  assert.equal(checkInputs('example-org/policy-repo\n', originsFile, 'example-org/review-policy').status, 0, 'unterminated review policy');
  assert.equal(checkInputs('example-org/policy-repo\n', originsFile).status, 0);
  assert.equal(checkInputs('example-org/policy-repo', originsFile).status, 0, 'unterminated');
  for (const [policy, file] of [['not-a-slug\n', originsFile], ['example-org/policy-repo\n', join(dir, 'origins.json')], ['other-org/policy-repo\n', originsFile],
    ['example-org/policy-repo\n\n', originsFile], ['.example/policy-repo\n', originsFile], ['-x/y\n', originsFile], [' example-org/policy-repo\n', originsFile]]) {
    const r = checkInputs(policy, file); assert.equal(r.status, 1, policy); assert.ok(!r.stderr.includes('ORIGINS_CANARY')); count++;
  }
  // The review policy repository is required and must be a slug owned by the policy repository's owner.
  for (const bad of [undefined, null, 'no-slash', 'example-org/..', 'example-org/review-policy\n', 'other-org/review-policy', 42]) {
    const { reviewPolicyRepo: _omit, ...rest } = config;
    exit2Names(bad === undefined ? rest : { ...config, reviewPolicyRepo: bad }, 'reviewPolicyRepo');
  }
  exit2Names({ ...config, buildOrigins: 'build-origins.json' }, 'buildOrigins');
  exit2Names({ ...config, buildOrigins: join(dir, 'absent.json') }, 'buildOrigins');
  writeFileSync(join(state, 'lease.json'), '{"holder":');
  exit2(config, 'malformed lease.json');
  writeFileSync(join(state, 'lease.json'), JSON.stringify({ holder: 'Fresh-x', since: 'now' }));
  exit2(config, 'invalid lease holder');
  console.log(`review broker: ${count} synthetic requests and starts passed`);
} finally { rmSync(dir, { recursive: true, force: true }); }
JS
