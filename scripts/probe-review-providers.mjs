#!/usr/bin/env node
// Trusted preflight only. Never publish a verdict or start a review here.
import { readFileSync, statSync } from 'node:fs';
import { spawn, spawnSync } from 'node:child_process';
import { createInterface } from 'node:readline';
import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';
import { isAbsolute, dirname, join } from 'node:path';

const pins = { claude: '2.1.296', sdk: '0.3.296', codex: '0.166.0' };
const fail = (code) => { throw new Error(code); };
const object = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const id = (v) => typeof v === 'string' && /^[a-zA-Z0-9][a-zA-Z0-9._/-]{0,119}$/.test(v);
const modelId = (v) => typeof v === 'string' && v.length <= 120 && /^[a-zA-Z0-9][a-zA-Z0-9._/-]{0,119}(?:\[1m\])?$/.test(v);
const sha = (v) => typeof v === 'string' && /^[a-f0-9]{40}$/.test(v);
const text = (v) => typeof v === 'string' && v.length > 0 && v.length <= 320;
const hash = (v) => createHash('sha256').update(JSON.stringify(v)).digest('hex');
const read = (path) => {
  if (statSync(path).size > 1048576) fail('input_too_large');
  return JSON.parse(readFileSync(path, 'utf8'));
};
function binding(provider, a) {
  if (!object(a)) fail('absent_login');
  // Identity fields are compared as a tuple, never printed. No credential files read.
  if (provider === 'codex') {
    if (a.type !== 'chatgpt' || !text(a.email) || !text(a.planType)) fail('unsupported_auth');
    return hash([provider, a.type, a.email, a.planType, a.workspaceName ?? null]);
  }
  if (a.apiProvider !== 'firstParty' || !text(a.email) || !text(a.subscriptionType) || a.apiKeySource) fail('unsupported_auth');
  return hash([provider, a.apiProvider, a.email, a.organization ?? null, a.subscriptionType, a.tokenSource ?? null]);
}
function checkBinding(c, a, expected = c.accountBinding) {
  if (binding(c.provider, a) !== expected) fail('account_binding_mismatch');
}
function models(provider, rows, c) {
  if (!Array.isArray(rows) || rows.length > 1000) fail('malformed_models');
  const projected = rows.map((r) => {
    if (!object(r)) fail('malformed_models');
    const model = provider === 'codex' ? r.model : r.value;
    const efforts = provider === 'codex' && Array.isArray(r.supportedReasoningEfforts) ? r.supportedReasoningEfforts.map((e) => e?.reasoningEffort) : provider === 'claude' ? r.supportedEffortLevels ?? [] : null;
    if (!modelId(model) || !Array.isArray(efforts) || !efforts.every(id)) fail('malformed_models');
    return { model, efforts };
  });
  if (new Set(projected.map((r) => r.model)).size !== projected.length) fail('malformed_models');
  if (c) {
    const selected = projected.find((r) => r.model === c.model);
    if (!selected) fail('unsupported_model');
    if (!selected.efforts.includes(c.effort)) fail('unsupported_effort');
  }
  return projected;
}
function window(percent, reset, duration, scoped, now) {
  if (percent === undefined || reset === undefined) return { state: 'unknown', reason: 'missing_window', scoped };
  if (duration === undefined) duration = null;
  if (percent === null || reset === null) return { state: 'unknown', reason: 'null_window', scoped };
  if (typeof percent !== 'number' || !Number.isFinite(percent) || percent < 0 || percent > 100) fail('malformed_percent');
  if (!Number.isSafeInteger(reset) || reset <= 0 || reset > now + 366 * 86400) fail('malformed_reset');
  if (duration !== null && (!Number.isSafeInteger(duration) || duration <= 0 || duration > 366 * 1440)) fail('malformed_duration');
  return { state: reset <= now ? 'stale' : percent === 100 ? 'exhausted' : 'reported', usedPercent: percent, resetsAt: reset, windowDurationMins: duration, scoped };
}
function isoEpoch(value) {
  if (typeof value !== 'string') return NaN;
  const m = /^(\d{4})-(\d{2})-(\d{2})T([01]\d|2[0-3]):([0-5]\d):([0-5]\d)(?:\.\d{1,9})?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$/.exec(value);
  if (!m || +m[2] < 1 || +m[2] > 12 || +m[3] < 1 || +m[3] > new Date(Date.UTC(+m[1], +m[2], 0)).getUTCDate()) return NaN;
  return Math.floor(Date.parse(value) / 1000);
}
function quota(provider, raw, now) {
  if (raw === undefined) return { state: 'unknown', reason: 'missing' };
  if (raw === null) return { state: 'unknown', reason: 'null' };
  const windows = [];
  if (provider === 'claude') {
    if (!object(raw)) fail('malformed_quota');
    if (raw.limits === undefined) return { state: 'unknown', reason: 'missing_limits' };
    if (raw.limits === null) return { state: 'unknown', reason: 'null_limits' };
    if (!Array.isArray(raw.limits) || raw.limits.length > 100) fail('malformed_quota');
    for (const r of raw.limits) {
      if (!object(r) || !id(r.kind) || !id(r.group) || typeof r.is_active !== 'boolean' || typeof r.severity !== 'string') fail('malformed_quota');
      const reset = r.resets_at === null ? null : r.resets_at === undefined ? undefined : isoEpoch(r.resets_at);
      windows.push({ kind: r.kind, group: r.group, ...window(r.percent, reset, null, r.scope != null, now) });
    }
  } else {
    if (!object(raw)) fail('malformed_quota');
    const buckets = raw.rateLimitsByLimitId;
    if (buckets !== undefined && buckets !== null && !object(buckets)) fail('malformed_quota');
    const rows = buckets != null ? Object.entries(buckets) : raw.rateLimits === null ? null : raw.rateLimits === undefined ? undefined : [[raw.rateLimits.limitId ?? 'legacy', raw.rateLimits]];
    if (rows == null) return { state: 'unknown', reason: rows === null ? 'null_limits' : 'missing_limits' };
    if (rows.length > 100) fail('malformed_quota');
    for (const [bucket, r] of rows) {
      if (!id(bucket) || !object(r) || (r.limitId != null && r.limitId !== bucket)) fail('malformed_quota');
      if (r.normalModelSlug != null && !id(r.normalModelSlug)) fail('malformed_quota');
      const scoped = r.normalModelSlug != null;
      for (const key of ['primary', 'secondary']) {
        if (r[key] === undefined) continue;
        if (r[key] === null) { windows.push({ state: 'unknown', reason: 'null_window', bucket, scoped }); continue; }
        if (!object(r[key])) fail('malformed_quota');
        windows.push({ bucket, kind: key, ...window(r[key].usedPercent, r[key].resetsAt, r[key].windowDurationMins, scoped, now) });
      }
    }
  }
  return windows.length ? { state: 'reported', windows } : { state: 'unknown', reason: 'empty' };
}
function config(path, discover = false) {
  const c = read(path);
  const keys = ['provider', 'executable', 'sdkModule', 'sdkVersion', 'home', 'cwd', ...(discover ? [] : ['accountBinding', 'model', 'effort'])];
  if (!object(c) || Object.keys(c).some((k) => !keys.includes(k)) || !['claude', 'codex'].includes(c.provider)) fail('invalid_config');
  for (const k of ['executable', 'home', 'cwd']) if (typeof c[k] !== 'string' || !isAbsolute(c[k])) fail('invalid_path');
  if (!discover && (!/^[a-f0-9]{64}$/.test(c.accountBinding) || !modelId(c.model) || !id(c.effort))) fail('invalid_selection');
  if (c.provider === 'claude' && (c.sdkVersion !== pins.sdk || typeof c.sdkModule !== 'string' || !isAbsolute(c.sdkModule))) fail('sdk_version_mismatch');
  if (c.provider === 'claude') {
    const pkg = read(join(dirname(c.sdkModule), 'package.json'));
    if (pkg.name !== '@anthropic-ai/claude-agent-sdk' || pkg.version !== pins.sdk) fail('sdk_version_mismatch');
  }
  return c;
}
function environment(c) {
  return { PATH: process.env.PATH, HOME: c.home, CODEX_HOME: `${c.home}/.codex`, CLAUDE_CONFIG_DIR: `${c.home}/.claude`, DISABLE_AUTOUPDATER: '1' };
}
function version(c) {
  const r = spawnSync(c.executable, ['--version'], { env: environment(c), cwd: c.cwd, timeout: 10000, maxBuffer: 4096, encoding: 'utf8' });
  const expected = c.provider === 'codex' ? `codex-cli ${pins.codex}` : `${pins.claude} (Claude Code)`;
  if (r.status !== 0 || r.stdout.trim() !== expected) fail('cli_version_mismatch');
}
async function codex(c, discover = false) {
  const p = spawn(c.executable, ['app-server'], { env: environment(c), cwd: c.cwd, stdio: ['pipe', 'pipe', 'pipe'] });
  const pending = new Map();
  let seq = 0, total = 0, terminal;
  const stop = () => { p.stdin.end(); p.kill(); };
  const rejectAll = (code) => { terminal ??= code; for (const r of pending.values()) r.reject(new Error(code)); pending.clear(); stop(); };
  p.on('error', () => rejectAll('provider_process_failed'));
  p.stdin.on('error', () => rejectAll('provider_process_failed'));
  p.stdout.on('error', () => rejectAll('provider_process_failed'));
  p.stderr.on('error', () => rejectAll('provider_process_failed'));
  p.on('exit', () => rejectAll('provider_process_exited'));
  // Never forward stderr: it may contain authentication material.
  p.stderr.resume();
  p.stdout.on('data', (chunk) => {
    total += chunk.length;
    if (total > 1048576) rejectAll('provider_output_too_large');
  });
  const lines = createInterface({ input: p.stdout });
  lines.on('line', (line) => {
    let r;
    try { r = JSON.parse(line); } catch { return rejectAll('malformed_protocol'); }
    if (!object(r)) return rejectAll('malformed_protocol');
    if (r.method === 'error') return rejectAll('provider_request_failed');
    if (r.id === undefined) return; // Notifications are not observations.
    const slot = pending.get(r.id);
    if (!slot) return rejectAll('unexpected_response');
    pending.delete(r.id);
    if (r.error || !object(r.result)) slot.reject(new Error('provider_request_failed'));
    else slot.resolve(r.result);
  });
  const send = (method, params) => new Promise((resolve, reject) => {
    if (terminal) return reject(new Error(terminal));
    const n = ++seq;
    pending.set(n, { resolve, reject });
    p.stdin.write(`${JSON.stringify({ id: n, method, params })}\n`);
  });
  const timer = setTimeout(() => rejectAll('provider_timeout'), 20000);
  try {
    await send('initialize', { clientInfo: { name: 'shipyard-capability-probe', version: '1' }, capabilities: {} });
    p.stdin.write('{"method":"initialized"}\n');
    const a = await send('account/read', { refreshToken: false });
    const observed = binding(c.provider, a.account);
    if (!discover) checkBinding(c, a.account);
    const limits = discover ? undefined : await send('account/rateLimits/read', {});
    const catalogue = await send('model/list', { limit: 100, includeHidden: false });
    // No pagination loop: a bounded incomplete catalogue cannot approve selection.
    if (catalogue.nextCursor != null) fail('incomplete_catalogue');
    const selected = models('codex', catalogue.data, discover ? undefined : c);
    checkBinding(c, (await send('account/read', { refreshToken: false })).account, observed);
    if (discover) return { observedAccountBinding: observed, models: selected };
    return { models: selected, quota: quota('codex', limits, Math.floor(Date.now() / 1000)) };
  } finally { clearTimeout(timer); lines.close(); stop(); }
}
async function claude(c, discover = false) {
  const sdk = await import(pathToFileURL(c.sdkModule).href);
  // No prompt is released until identity and builtin command selection pass.
  let release;
  const input = new Promise((resolve) => { release = resolve; });
  async function* prompts() { yield await input; }
  const q = sdk.query({ prompt: prompts(), options: {
    cwd: c.cwd, env: environment(c), pathToClaudeCodeExecutable: c.executable,
    settingSources: [], settings: { disableAllHooks: true }, tools: [],
    mcpServers: {}, strictMcpConfig: true, persistSession: false,
    canUseTool: async () => ({ behavior: 'deny', message: 'Capability preflight has no tools' }),
    stderr: () => {},
  } });
  let timer;
  const deadline = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error('provider_timeout')), 20000);
  });
  try {
    return await Promise.race([deadline, (async () => {
      const init = await q.initializationResult();
      if (init.claude_code_version !== pins.claude) fail('cli_version_mismatch');
      const account = await q.accountInfo();
      const observed = binding(c.provider, account);
      if (!discover) checkBinding(c, account);
      const catalogue = models('claude', await q.supportedModels(), discover ? undefined : c);
      if (discover) {
        checkBinding(c, await q.accountInfo(), observed);
        return { observedAccountBinding: observed, models: catalogue };
      }
      const commands = await q.supportedCommands();
      if (!commands.some((r) => r.name === 'usage' && r.builtin === true)) fail('builtin_usage_unavailable');
      release({ type: 'user', message: { role: 'user', content: '/usage' }, parent_tool_use_id: null, session_id: '' });
      let report, seen = false;
      for await (const m of q) {
        if (m.type === 'assistant') {
          if (m.message?.content?.some((b) => b.type === 'tool_use')) fail('unexpected_tool');
          if (m.usage_report !== undefined) {
            if (seen || !object(m.usage_report)) fail('malformed_usage_report');
            report = m.usage_report.rate_limits; seen = true;
            break;
          }
        }
        if (m.type === 'result' && !seen) break;
      }
      if (!seen) fail('missing_usage_report');
      checkBinding(c, await q.accountInfo());
      return { models: catalogue, quota: quota('claude', report, Math.floor(Date.now() / 1000)) };
    })()]);
  } finally { clearTimeout(timer); q.close(); }
}
function verdict(path, head) {
  if (!sha(head)) fail('invalid_head');
  const v = read(path);
  if (!object(v) || Object.keys(v).sort().join() !== 'findings,sha,summary' || v.sha !== head || typeof v.summary !== 'string' || v.summary.length > 1000 || !Array.isArray(v.findings) || v.findings.length > 25) fail('invalid_verdict');
  const seen = new Set();
  for (const f of v.findings) {
    if (!object(f) || Object.keys(f).sort().join() !== 'body,fingerprint,line,path,severity' || typeof f.fingerprint !== 'string' || !/^[a-z0-9][a-z0-9-]{2,79}$/.test(f.fingerprint) || seen.has(f.fingerprint) || !['blocking', 'nit'].includes(f.severity) || typeof f.path !== 'string' || !f.path.length || f.path.length > 500 || !Number.isInteger(f.line) || f.line < 1 || typeof f.body !== 'string' || !f.body.length || f.body.length > 4000) fail('invalid_verdict');
    seen.add(f.fingerprint);
  }
  // Do not emit free-form summaries/paths/bodies from provider responses.
  return { schema: 1, evidence: 'synthetic-verdict-parser-only', sha: head, findings: v.findings.length, blocking: v.findings.filter((f) => f.severity === 'blocking').length };
}
try {
  const args = process.argv.slice(2);
  let out;
  if (args.length === 4 && args[0] === '--verdict' && args[2] === '--head') out = verdict(args[1], args[3]);
  else if ((args.length === 2 && args[0] === '--config') || (args.length === 3 && args[0] === '--discover' && args[1] === '--config')) {
    const discover = args[0] === '--discover';
    const c = config(args[discover ? 2 : 1], discover);
    version(c);
    const result = await (c.provider === 'codex' ? codex(c, discover) : claude(c, discover));
    out = { schema: 1, provider: c.provider, observedAt: new Date().toISOString(), versions: { cli: pins[c.provider], ...(c.provider === 'claude' ? { sdk: pins.sdk } : {}) }, ...(discover ? { mode: 'discovery', accountBindingMatched: false } : { accountBindingMatched: true, selected: { model: c.model, effort: c.effort } }), ...result, adoption: 'deferred' };
  } else fail('invalid_arguments');
  process.stdout.write(`${JSON.stringify(out)}\n`);
} catch (e) {
  const codes = /^(input_too_large|absent_login|unsupported_auth|account_binding_mismatch|malformed_models|unsupported_model|unsupported_effort|malformed_percent|malformed_reset|malformed_duration|malformed_quota|invalid_config|invalid_path|invalid_selection|sdk_version_mismatch|cli_version_mismatch|provider_process_failed|provider_process_exited|provider_output_too_large|malformed_protocol|unexpected_response|provider_request_failed|provider_timeout|incomplete_catalogue|builtin_usage_unavailable|unexpected_tool|malformed_usage_report|missing_usage_report|invalid_head|invalid_verdict|invalid_arguments)$/;
  process.stdout.write(`${JSON.stringify({ schema: 1, error: codes.test(e?.message) ? e.message : 'invalid_input_or_provider_failure', adoption: 'deferred' })}\n`);
  process.exitCode = 1;
}
