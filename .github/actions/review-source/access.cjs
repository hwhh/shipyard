'use strict';

const { spawnSync } = require('node:child_process');
// http(s)://host[:port] only: no path, query, userinfo or whitespace.
const brokerOrigin = /^(https?):\/\/(?:[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:]+\])(?::([1-9]\d{0,4}))?$/;
// [user@]host or a bare IPv6 address, never an ssh option: the same rule as scripts/rollout-consumers.sh.
const reviewHost = /^([A-Za-z0-9_][A-Za-z0-9_.-]*@)?([A-Za-z0-9][A-Za-z0-9.-]*|[0-9A-Fa-f]*:[0-9A-Fa-f:]*)$/;
const isSha = value => typeof value === 'string' && /^[0-9a-f]{40}$/.test(value);

class AccessError extends Error {
  constructor(code, repository) { super(code); this.repository = repository; }
}

function repository(value) {
  if (typeof value !== 'string' || !/^[\w.-]{1,100}\/[\w.-]{1,100}$/.test(value)) return null;
  return value.split('/').some(part => part === '.' || part === '..') ? null : value.toLowerCase();
}

function request(url, token, options, viaHost = false, brokerCall = false) {
  const scheme = url.slice(0, url.indexOf(':'));
  if (typeof token !== 'string' || !/^[!-~]{1,8192}$/.test(token)) throw new AccessError('credential-unavailable');
  // The broker origin is operator configuration and may be cleartext on a private network. Ignore proxy/redirect config.
  const args = ['--disable', '--silent', '--proto', '=' + scheme, '--noproxy', '*',
    '--max-filesize', '1048576', '--max-time', brokerCall ? '90' : '15', '--write-out', '\n%{http_code}',
    '--header', '@-', '--user-agent', 'shipyard-review-source', ...options, url];
  const host = process.env.SHIPYARD_REVIEW_HOST;
  if (viaHost && !reviewHost.test(host || '')) throw new AccessError('review-host-unavailable');
  // ssh takes one remote shell command. Only nonsecret arguments cross that shell.
  const cmd = viaHost ? ['ssh', '-T', '-o', 'BatchMode=yes', host, 'curl ' + args.map(a => "'" + a.replaceAll("'", "'\\''") + "'").join(' ')] :
    ['curl', ...args];
  const run = spawnSync(cmd[0], cmd.slice(1), {
    env: viaHost ? process.env : { PATH: process.env.PATH, LC_ALL: 'C' },
    input: 'Authorization: Bearer ' + token + '\n', encoding: 'utf8', stdio: ['pipe', 'pipe', 'ignore'],
    timeout: brokerCall ? 95_000 : 20_000, maxBuffer: 1024 * 1024 + 16,
  });
  if (run.status !== 0) throw new AccessError('request-unavailable');
  const match = /\n(\d{3})$/.exec(run.stdout);
  if (!match) throw new AccessError('request-unavailable');
  return { status: Number(match[1]), body: run.stdout.slice(0, match.index) };
}

function verifyOrigin(own, id, bearer) {
  if (!bearer) throw new AccessError('credential-unavailable');
  if (!bearer.startsWith('v1.')) throw new AccessError('source-identity-required');
  // Match the stored identity to the trusted caller before asking the broker to verify its MAC.
  const expected = `v1.${id}.${Buffer.from(own).toString('base64url')}.`;
  if (repository(own) !== own || !/^[1-9]\d{0,15}$/.test(id) || !Number.isSafeInteger(Number(id)) ||
      !bearer.startsWith(expected) || !/^[\w-]{43}$/.test(bearer.slice(expected.length))) {
    throw new AccessError('invalid-origin-identity');
  }
}

function brokerUrl() {
  const origin = brokerOrigin.exec(process.env.SHIPYARD_REVIEW_BROKER_URL || '');
  if (!origin || Number(origin[2] || 0) > 65535) throw new AccessError('review-broker-unavailable');
  return origin[0];
}

function verifyClaude(own, id, bearer, viaHost = false) {
  verifyOrigin(own, id, bearer);
  const { status } = request(brokerUrl() + '/claude/token', bearer, ['--head', '--output', '/dev/null'], viaHost, true);
  if (status !== 204) throw new AccessError('claude-auth-unavailable');
}

// The broker's grant also covers the policy repository, so its installation can be the one that is missing.
function sourceToken(own, id, peers, bearer, viaHost = false, policy = null) {
  verifyOrigin(own, id, bearer);
  if (!peers.length || peers.length > 500) throw new AccessError('invalid-scope');
  const { status, body } = request(brokerUrl() + '/source/token', bearer, ['--header', 'Content-Type: application/json',
    '--data-binary', JSON.stringify({ repositories: peers })], viaHost, true);
  let data;
  try { data = JSON.parse(body); } catch { throw new AccessError('broker-unavailable'); }
  if (status === 200 && typeof data?.token === 'string' && /^[!-~]{1,8192}$/.test(data.token)) return data.token;
  const repo = repository(data?.repository);
  if (status === 403 && data?.error === 'installation_unavailable' && [own, policy, ...peers].includes(repo)) {
    throw new AccessError('installation-unavailable', repo);
  }
  if (status === 403 && data?.error === 'source_identity_required') throw new AccessError('source-identity-required');
  if (status === 403 && data?.error === 'outside_group') throw new AccessError('outside-current-group');
  throw new AccessError('source-grant-unavailable');
}

function api(repo, resource, token, media = 'application/vnd.github+json') {
  return request('https://api.github.com/repos/' + repo + resource, token, ['--header', 'Accept: ' + media]);
}

function defaultHead(repo, token) {
  const info = api(repo, '', token);
  const metadata = info.status === 200 && JSON.parse(info.body);
  if (metadata?.private !== true || repository(metadata.full_name) !== repo) throw new AccessError('repository-unavailable');
  const result = api(repo, '/commits/HEAD', token, 'application/vnd.github.sha');
  const sha = result.body.trimEnd();
  if (result.status !== 200 || !isSha(sha)) throw new AccessError('default-head-unavailable');
  return sha;
}

function listPulls(repo, token) {
  // Only the HTTP status is needed. A large PR body must never enter logs or receipts.
  return api(repo, '/pulls?state=all&per_page=1', token);
}

function pullHead(repo, number, token) {
  const result = api(repo, '/pulls/' + number, token);
  if (result.status !== 200) {
    const list = listPulls(repo, token);
    if (list.status === 403 || list.status === 404) throw new AccessError('pull-list-access-unavailable');
    if (list.status === 200 && result.status === 404) throw new AccessError('pull-not-found');
    throw new AccessError('pull-unavailable');
  }
  const pull = JSON.parse(result.body);
  if (pull.number !== number || repository(pull.base?.repo?.full_name) !== repo || !isSha(pull.head?.sha)) {
    throw new AccessError('pull-head-unavailable');
  }
  return pull.head.sha;
}

function gitCredential(token) {
  return { GIT_CONFIG_COUNT: '1', GIT_CONFIG_KEY_0: 'http.https://github.com/.extraheader',
    GIT_CONFIG_VALUE_0: 'Authorization: Basic ' + Buffer.from('x-access-token:' + token).toString('base64') };
}

module.exports = { gitCredential, AccessError, isSha, repository, verifyClaude, sourceToken, defaultHead, pullHead, listPulls };
