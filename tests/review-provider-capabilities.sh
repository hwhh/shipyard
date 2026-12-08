#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Fake only the external app-server process and official SDK boundary. All
# selection, projection and verdict validation run through the real entrypoint.
exec docker run --rm --interactive --network none --read-only --tmpfs /tmp:exec --cap-drop ALL \
  --user "$(id -u):$(id -g)" --env HOME=/tmp \
  --volume "$PWD:/repo:ro" --workdir /repo \
  node:24.18.1-slim@sha256:235600a8101ab264e117b1768e925532262668dc9b581ef1dd7d96ced463b8e7 \
  sh -c 'node --check scripts/probe-review-providers.mjs && node --input-type=module' <<'JS'
import { mkdtempSync, writeFileSync, readFileSync, rmSync, chmodSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import assert from 'node:assert/strict';
const dir = mkdtempSync(join(tmpdir(), 'shipyard-provider-test-'));
const entry = resolve('scripts/probe-review-providers.mjs');
const fixture = join(dir, 'fixture.json'), log = join(dir, 'calls.jsonl');
const executable = join(dir, 'provider');
const sdkModule = join(dir, 'sdk.mjs');
const account = { type: 'chatgpt', email: 'ci@example.invalid', planType: 'pro', workspaceName: 'ci' };
const claudeAccount = { apiProvider: 'firstParty', email: 'ci@example.invalid', subscriptionType: 'max', organization: 'ci', tokenSource: 'oauth' };
const digest = (v) => createHash('sha256').update(JSON.stringify(v)).digest('hex');
const bindings = { codex: digest(['codex', 'chatgpt', account.email, account.planType, account.workspaceName]), claude: digest(['claude', 'firstParty', claudeAccount.email, 'ci', 'max', 'oauth']) };
const now = Math.floor(Date.now() / 1000), reset = now + 3600;
const canary = 'SYNTHETIC_PRIVATE_CANARY_NEVER_EMIT';
const codexBase = () => ({
  account, limits: { rateLimitsByLimitId: { codex: { primary: { usedPercent: 35, resetsAt: reset, windowDurationMins: 300 }, credentials: canary } }, access_token: canary },
  catalogue: { data: [{ model: 'test-model', supportedReasoningEfforts: [{ reasoningEffort: 'high', description: canary }], auth: canary }], nextCursor: null },
});
const claudeBase = () => ({
  account: claudeAccount, commands: [{ name: 'usage', builtin: true }],
  catalogue: [{ value: 'test-model', supportedEffortLevels: ['high'], auth: canary }],
  report: { rate_limits: { limits: [{ kind: 'session', group: 'session', percent: 35, resets_at: new Date(reset * 1000).toISOString(), severity: 'normal', is_active: true, scope: { model: { display_name: canary } }, token: canary }], refresh_token: canary }, access_token: canary },
});
writeFileSync(executable, `#!/usr/bin/env node
const fs = require('node:fs');
const f = JSON.parse(fs.readFileSync(${JSON.stringify(fixture)}, 'utf8'));
function record(v) { fs.appendFileSync(${JSON.stringify(log)}, JSON.stringify(v)+'\\n'); }
record({argv:process.argv.slice(2), envKeys:Object.keys(process.env)});
if (process.argv[2] === '--version') { console.log(f.version || (f.provider==='claude'?'2.1.296 (Claude Code)':'codex-cli 0.166.0')); process.exit(0); }
if (process.argv.slice(2).join(' ') !== 'app-server') process.exit(9);
let reads=0;
require('node:readline').createInterface({input:process.stdin}).on('line', line => {
 const r=JSON.parse(line); record(r); if(r.id===undefined) return;
 let result;
 if(r.method==='initialize') result={};
 else if(r.method==='account/read') result={account: ++reads===2 && f.replaced ? {...f.account,email:'other@example.invalid'}:f.account};
 else if(r.method==='account/rateLimits/read') result=f.limits;
 else if(r.method==='model/list') result=f.catalogue;
 else process.exit(8);
 if(f.protocolNull && r.method==='account/rateLimits/read') console.log('null');
 else if(f.malformed && r.method==='account/rateLimits/read') console.log('not-json');
 else { console.log(JSON.stringify({id:r.id,result}));
   if(r.method==='account/rateLimits/read' && f.exitAfterResult) process.exit(0);
   if(r.method==='model/list' && f.errorAfterResult) console.log(JSON.stringify({method:'error',params:{message:f.errorAfterResult}}));
 }
});
`);
chmodSync(executable, 0o700);
writeFileSync(sdkModule, `import fs from 'node:fs';
const f=JSON.parse(fs.readFileSync(${JSON.stringify(fixture)},'utf8'));
const record=v=>fs.appendFileSync(${JSON.stringify(log)},JSON.stringify(v)+'\\n');
export function query({prompt,options}) {
 record({method:'query',options:{...options,stderr:undefined,canUseTool:undefined}});
 let reads=0, finish;
 const closed = new Promise(resolve => { finish = resolve; });
 const firstPrompt=prompt[Symbol.asyncIterator]().next();
 firstPrompt.then(({value,done})=>{if(!done)record({method:'prompt',message:value})});
 return {
 initializationResult:async()=>{record({method:'initializationResult'});return {claude_code_version:f.initVersion||'2.1.296'}},
 accountInfo:async()=>{record({method:'accountInfo'});return ++reads===2&&f.replaced?{...f.account,email:'other@example.invalid'}:f.account},
 supportedModels:async()=>{record({method:'supportedModels'});if(f.hangModels)await closed;return f.catalogue},
 supportedCommands:async()=>{record({method:'supportedCommands'});return f.commands},
 close:()=>{record({method:'close'});finish()},
 async *[Symbol.asyncIterator]() { const {done}=await firstPrompt;if(done)return;if(f.waitForClose){await closed;return;}if(f.providerFailure)throw Error(f.providerFailure);yield {type:'assistant',usage_report:f.report,message:{content:f.tool?[{type:'tool_use'}]:[]}} }
 };
}
`);
writeFileSync(join(dir, 'package.json'), JSON.stringify({ name: '@anthropic-ai/claude-agent-sdk', version: '0.3.296' }));
let count = 0;
function run(provider, data, expected, edit = () => {}, discover = false) {
  writeFileSync(log, '');
  writeFileSync(fixture, JSON.stringify({ ...data, provider }));
  const c = { provider, executable, home: dir, cwd: dir, ...(discover ? {} : { accountBinding: bindings[provider], model: 'test-model', effort: 'high' }), ...(provider === 'claude' ? { sdkModule, sdkVersion: '0.3.296' } : {}) };
  edit(c);
  writeFileSync(join(dir, 'config.json'), JSON.stringify(c));
  const r = spawnSync(process.execPath, [entry, ...(discover ? ['--discover'] : []), '--config', join(dir, 'config.json')], { encoding: 'utf8', timeout: 30000, env: { PATH: process.env.PATH, HOME: dir, ANTHROPIC_API_KEY: canary, OPENAI_API_KEY: canary } });
  assert.equal(r.stderr, '', 'no raw stderr');
  assert.ok(!r.stdout.includes(canary), 'canary escaped projection');
  const out = JSON.parse(r.stdout);
  assert.equal(out.adoption, 'deferred');
  assert.equal(r.status, expected ? 1 : 0, JSON.stringify(out));
  if (Array.isArray(expected)) assert.ok(expected.includes(out.error), JSON.stringify(out));
  else assert.equal(out.error, expected);
  const calls = readFileSync(log, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse);
  for (const call of calls) if (call.envKeys) assert.ok(!call.envKeys.some(k => ['ANTHROPIC_API_KEY','OPENAI_API_KEY'].includes(k)));
  count++;
  return { out, calls };
}
try {
  for (const provider of ['codex', 'claude']) {
    const base = provider === 'codex' ? codexBase : claudeBase;
    const discover = (data = base(), expected, edit) => run(provider, data, expected, edit, true);
    const { out, calls } = discover();
    assert.deepEqual(Object.keys(out).sort(), ['accountBindingMatched','adoption','mode','models','observedAccountBinding','observedAt','provider','schema','versions']);
    assert.equal(out.mode, 'discovery');
    assert.equal(out.accountBindingMatched, false);
    assert.equal(out.observedAccountBinding, bindings[provider]);
    assert.deepEqual(out.models, [{ model: 'test-model', efforts: ['high'] }]);
    assert.ok(!JSON.stringify(out).includes('ci@example.invalid'), 'raw identity escaped');
    assert.deepEqual(calls.filter(c => c.method).map(c => c.method), provider === 'codex'
      ? ['initialize','initialized','account/read','model/list','account/read']
      : ['query','initializationResult','accountInfo','supportedModels','accountInfo','close']);
    if (provider === 'codex') {
      assert.deepEqual(calls.find(c => c.method === 'model/list').params, { limit: 100, includeHidden: false });
      assert.ok(calls.filter(c => c.method === 'account/read').every(c => c.params.refreshToken === false));
    } else {
      const { options } = calls.find(c => c.method === 'query');
      assert.deepEqual(options.tools, []);
      assert.deepEqual(options.mcpServers, {});
      assert.deepEqual(options.settingSources, []);
      assert.equal(options.settings.disableAllHooks, true);
      assert.equal(options.strictMcpConfig, true);
      assert.equal(options.persistSession, false);
    }
    discover({ ...base(), account: null }, 'absent_login');
    discover({ ...base(), account: {} }, 'unsupported_auth');
    discover({ ...base(), account: { ...base().account, email: 7 } }, 'unsupported_auth');
    discover({ ...base(), account: { ...base().account, ...(provider === 'codex' ? { type: 'apiKey' } : { apiKeySource: 'env' }) } }, 'unsupported_auth');
    discover({ ...base(), replaced: true }, 'account_binding_mismatch');
    discover({ ...base(), version: 'wrong' }, 'cli_version_mismatch');
    for (const key of ['accountBinding', 'model', 'effort', 'method']) {
      const bad = discover(base(), 'invalid_config', c => { c[key] = null; });
      assert.deepEqual(bad.calls, [], 'invalid discovery config launched provider');
    }
    for (const key of ['accountBinding', 'model', 'effort']) {
      const bad = run(provider, base(), 'invalid_selection', c => { delete c[key]; });
      assert.deepEqual(bad.calls, [], 'normal config without selection launched provider');
    }
    for (const rows of [null, [null], [{ model: 'test-model', value: 'test-model', supportedReasoningEfforts: [{ reasoningEffort: 'bad effort' }], supportedEffortLevels: ['bad effort'] }], Array(1001).fill({}), provider === 'codex' ? Array(2).fill(base().catalogue.data[0]) : Array(2).fill(base().catalogue[0])]) {
      const data = base(); data.catalogue = provider === 'codex' ? { data: rows, nextCursor: null } : rows;
      discover(data, 'malformed_models');
    }
    const empty = base(); empty.catalogue = provider === 'codex' ? { data: [], nextCursor: null } : [];
    assert.deepEqual(discover(empty).out.models, []); // Empty discovery grants no selection.
    run(provider, empty, 'unsupported_model');
    const brokenQuota = base(); brokenQuota.limits = null; brokenQuota.report = null; brokenQuota.commands = [];
    discover(brokenQuota); // Neither quota nor built-in command is consulted.
  }
  run('codex', { ...codexBase(), catalogue: { ...codexBase().catalogue, nextCursor: 'more' } }, 'incomplete_catalogue', undefined, true);
  const discoverStart = Date.now();
  const discoveryTimeout = run('claude', { ...claudeBase(), hangModels: true }, 'provider_timeout', undefined, true);
  assert.ok(Date.now() - discoverStart >= 20000);
  assert.ok(discoveryTimeout.calls.some(c => c.method === 'close'));
  assert.ok(!discoveryTimeout.calls.some(c => ['prompt','supportedCommands'].includes(c.method)));
  for (const data of ['null', '{', '[]']) {
    writeFileSync(log, ''); writeFileSync(join(dir, 'config.json'), data);
    const r = spawnSync(process.execPath, [entry, '--discover', '--config', join(dir, 'config.json')], { encoding: 'utf8', env: { PATH: process.env.PATH, HOME: dir } });
    assert.equal(r.status, 1); assert.equal(r.stderr, '');
    assert.equal(JSON.parse(r.stdout).adoption, 'deferred');
    assert.equal(readFileSync(log, 'utf8'), '', 'invalid JSON/config launched provider'); count++;
  }
  for (const alias of ['sonnet[1m]', 'opus[1m]']) {
    const selectedAlias = claudeBase(); selectedAlias.catalogue[0].value = alias;
    assert.equal(run('claude', selectedAlias, undefined, c => { c.model = alias; }).out.selected.model, alias);
    const otherAlias = claudeBase(); otherAlias.catalogue.push({ value: alias });
    assert.deepEqual(run('claude', otherAlias).out.models[1], { model: alias, efforts: [] });
    delete selectedAlias.catalogue[0].supportedEffortLevels;
    run('claude', selectedAlias, 'unsupported_effort', c => { c.model = alias; });
  }
  for (const invalid of ['sonnet[1m', 'sonnet1m]', 'sonnet[2m]', 'sonnet[1m][1m]', '[1m]sonnet', 'a'.repeat(121), 'a'.repeat(117) + '[1m]']) {
    const malformed = claudeBase(); malformed.catalogue.push({ value: invalid });
    run('claude', malformed, 'malformed_models');
    run('claude', claudeBase(), 'invalid_selection', c => { c.model = invalid; });
  }
  const longestAlias = 'a'.repeat(116) + '[1m]';
  const boundedAlias = claudeBase(); boundedAlias.catalogue[0].value = longestAlias;
  run('claude', boundedAlias, undefined, c => { c.model = longestAlias; });
  const bracketEffort = claudeBase(); bracketEffort.catalogue[0].supportedEffortLevels = ['high[1m]'];
  run('claude', bracketEffort, 'malformed_models');
  run('claude', claudeBase(), 'invalid_selection', c => { c.effort = 'high[1m]'; });
  const bracketBucket = codexBase(); bracketBucket.limits.rateLimitsByLimitId['codex[1m]'] = bracketBucket.limits.rateLimitsByLimitId.codex;
  run('codex', bracketBucket, 'malformed_quota');
  for (const provider of ['codex', 'claude']) {
    const base = provider === 'codex' ? codexBase : claudeBase;
    const { out, calls } = run(provider, base());
    assert.equal(out.quota.windows[0].usedPercent, 35);
    assert.deepEqual(Object.keys(out).sort(), ['accountBindingMatched','adoption','models','observedAt','provider','quota','schema','selected','versions']);
    if (provider === 'codex') {
      assert.deepEqual(calls.filter(c => c.method).map(c => c.method), ['initialize','initialized','account/read','account/rateLimits/read','model/list','account/read']);
      assert.ok(calls.filter(c => c.method === 'account/read').every(c => c.params.refreshToken === false));
    } else {
      const query = calls.find(c => c.method === 'query');
      assert.deepEqual(query.options.tools, []);
      assert.deepEqual(query.options.settingSources, []);
      assert.equal(query.options.strictMcpConfig, true);
      assert.equal(query.options.settings.disableAllHooks, true);
      assert.deepEqual(calls.filter(c => c.method === 'prompt').map(c => c.message.message.content), ['/usage']);
      assert.equal(out.quota.windows[0].scoped, true);
    }
    run(provider, base(), 'unsupported_model', c => { c.model = 'absent'; });
    run(provider, base(), 'unsupported_effort', c => { c.effort = 'low'; });
    run(provider, base(), 'account_binding_mismatch', c => { c.accountBinding = '0'.repeat(64); });
    run(provider, { ...base(), account: null }, 'absent_login');
    run(provider, { ...base(), replaced: true }, 'account_binding_mismatch');
    run(provider, { ...base(), version: 'wrong' }, 'cli_version_mismatch');
    run(provider, base(), 'invalid_config', c => { c.method = 'turn/start'; });
    for (const value of [-1, 101, '35']) {
      const b = base();
      if (provider === 'codex') b.limits.rateLimitsByLimitId.codex.primary.usedPercent = value;
      else b.report.rate_limits.limits[0].percent = value;
      run(provider, b, 'malformed_percent');
    }
    for (const mode of ['missing', 'null', 'empty', 'stale', 'exhausted', 'null_window', 'malformed_reset']) {
      const b = base();
      const w = provider === 'codex' ? b.limits.rateLimitsByLimitId.codex.primary : b.report.rate_limits.limits[0];
      if (mode === 'missing') { if (provider === 'codex') b.limits = {}; else delete b.report.rate_limits; }
      if (mode === 'null') { if (provider === 'codex') b.limits = { rateLimits: null }; else b.report.rate_limits = null; }
      if (mode === 'empty') { if (provider === 'codex') b.limits = { rateLimitsByLimitId: {} }; else b.report.rate_limits.limits = []; }
      if (mode === 'stale') { if (provider === 'codex') w.resetsAt = now - 1; else w.resets_at = new Date((now - 1) * 1000).toISOString(); }
      if (mode === 'exhausted') { if (provider === 'codex') w.usedPercent = 100; else w.percent = 100; }
      if (mode === 'null_window') { if (provider === 'codex') w.resetsAt = null; else w.resets_at = null; }
      if (mode === 'malformed_reset') { if (provider === 'codex') w.resetsAt = 'tomorrow'; else w.resets_at = 'tomorrow'; }
      const { out: q } = run(provider, b, mode === 'malformed_reset' ? 'malformed_reset' : undefined);
      if (['missing', 'null', 'empty'].includes(mode)) assert.equal(q.quota.state, 'unknown');
      if (['stale', 'exhausted'].includes(mode)) assert.equal(q.quota.windows[0].state, mode);
      if (mode === 'null_window') assert.equal(q.quota.windows[0].reason, 'null_window');
    }
  }
  for (const slug of ['test-model', null, undefined]) {
    for (const nullWindow of [false, true]) {
      const b = codexBase(), snapshot = b.limits.rateLimitsByLimitId.codex;
      snapshot.normalModelSlug = slug;
      if (nullWindow) snapshot.primary = null;
      assert.equal(run('codex', b).out.quota.windows[0].scoped, slug != null);
    }
  }
  for (const slug of ['', 42, {}, []]) {
    const b = codexBase(); b.limits.rateLimitsByLimitId.codex.normalModelSlug = slug;
    run('codex', b, 'malformed_quota');
  }
  const deadlineStart = Date.now();
  const deadline = run('claude', { ...claudeBase(), waitForClose: true }, 'provider_timeout');
  assert.ok(Date.now() - deadlineStart >= 20000, 'actual provider deadline elapsed');
  assert.ok(deadline.calls.some(c => c.method === 'close'), 'deadline closes SDK query');
  run('claude', { ...claudeBase(), providerFailure: canary }, 'invalid_input_or_provider_failure');
  const otherModel = claudeBase(); otherModel.catalogue.push({value:'non-effort-model'});
  assert.deepEqual(run('claude', otherModel).out.models[1].efforts, []);
  run('codex', {...codexBase(),exitAfterResult:true}, ['provider_process_failed','provider_process_exited']);
  run('codex', {...codexBase(),errorAfterResult:canary}, 'provider_request_failed');
  const invalidDate = claudeBase(); invalidDate.report.rate_limits.limits[0].resets_at = '2027-02-30T12:00:00Z';
  run('claude', invalidDate, 'malformed_reset');
  const micro = claudeBase(); micro.report.rate_limits.limits[0].resets_at = new Date((reset + 7200) * 1000).toISOString().replace(/\.\d+Z$/, '.959629+00:00');
  const microQuota = run('claude', micro).out.quota;
  assert.equal(microQuota.state, 'reported');
  assert.equal(microQuota.windows[0].resetsAt, reset + 7200, 'microsecond resets_at floors to epoch seconds');
  for (const bad of ['2026-11-05T20:59:59.1234567890+00:00', '2026-11-05T20:59:59.+00:00']) {
    const badFraction = claudeBase(); badFraction.report.rate_limits.limits[0].resets_at = bad;
    run('claude', badFraction, 'malformed_reset');
  }
  run('codex', {...codexBase(),protocolNull:true}, 'malformed_protocol');
  const shadow = run('claude', { ...claudeBase(), commands: [{ name: 'usage', builtin: false }] }, 'builtin_usage_unavailable');
  assert.ok(!shadow.calls.some(c => c.method === 'prompt'));
  run('claude', { ...claudeBase(), report: undefined }, 'missing_usage_report');
  run('claude', { ...claudeBase(), tool: true }, 'unexpected_tool');
  run('claude', claudeBase(), 'sdk_version_mismatch', c => { c.sdkVersion = 'old'; });
  run('codex', { ...codexBase(), catalogue: { ...codexBase().catalogue, nextCursor: 'more' } }, 'incomplete_catalogue');
  run('codex', { ...codexBase(), malformed: true }, 'malformed_protocol');
  const missingReset = codexBase(); delete missingReset.limits.rateLimitsByLimitId.codex.primary.resetsAt;
  assert.equal(run('codex', missingReset).out.quota.windows[0].reason, 'missing_window');
  const badDuration = codexBase(); badDuration.limits.rateLimitsByLimitId.codex.primary.windowDurationMins = 0;
  run('codex', badDuration, 'malformed_duration');
  const head = 'a'.repeat(40), vpath = join(dir, 'verdict.json');
  const verdict = { sha: head, summary: canary, findings: [{ fingerprint: 'seeded-defect', severity: 'blocking', path: 'sample.js', line: 2, body: canary }] };
  function parse(v, ok) {
    writeFileSync(vpath, typeof v === 'string' ? v : JSON.stringify(v));
    const r = spawnSync(process.execPath, [entry, '--verdict', vpath, '--head', head], { encoding: 'utf8', env: { PATH: process.env.PATH, HOME: dir } });
    assert.equal(r.status, ok ? 0 : 1); assert.ok(!r.stdout.includes(canary)); count++;
    return JSON.parse(r.stdout);
  }
  assert.equal(parse(verdict, true).blocking, 1);
  parse({ ...verdict, sha: 'b'.repeat(40) }, false);
  parse({ ...verdict, findings: null }, false);
  parse({ ...verdict, auth: canary }, false);
  parse({ ...verdict, findings: [verdict.findings[0], verdict.findings[0]] }, false);
  parse({ ...verdict, findings: [{ ...verdict.findings[0], fingerprint: null }] }, false);
  parse({ ...verdict, findings: [{ ...verdict.findings[0], fingerprint: 123 }] }, false);
  parse('{}{}', false); parse(null, false); parse('', false);
  console.log(`provider capability entrypoint: ${count} synthetic cases passed (no account/model access)`);
} finally { rmSync(dir, { recursive: true, force: true }); }
JS
