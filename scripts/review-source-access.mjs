// Only the broker reads the source App key. The signed guest bearer identifies a repo, never its grants.
import { createHmac, createPrivateKey, sign, timingSafeEqual } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { spawnSync } from 'node:child_process';

const policyQuery = `query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) {
  object(expression:"HEAD:review-groups") {
    ... on Tree { entries { name mode object { ... on Blob { text isTruncated } } } }
  }
} }`;
const maxOwner = 39, maxName = 100;
// A GitHub owner is alphanumeric or hyphen with no leading or trailing hyphen; a repository adds dots and underscores.
const slugPattern = new RegExp(`^([A-Za-z0-9](?:[A-Za-z0-9-]{0,${maxOwner - 2}}[A-Za-z0-9])?)/([A-Za-z0-9._-]{1,${maxName}})$`);
// A guest bearer carries the base64url of the longest slug issuance accepts.
const maxEncodedSlug = Math.ceil((maxOwner + 1 + maxName) * 4 / 3);
const guestPattern = new RegExp(`^v1\\.([1-9]\\d{0,15})\\.([\\w-]{1,${maxEncodedSlug}})\\.([\\w-]{43})$`);
// The policy repository's owner is the only owner the broker serves; set once at startup from the config.
let policy = null;
export function configurePolicy(value) {
  const parts = typeof value === 'string' && slugPattern.exec(value);
  if (!parts || parts.slice(1).some(p => /^\.{1,2}$/.test(p))) throw Error('policyRepo must be an owner/name slug');
  policy = { repo: value.toLowerCase(), owner: parts[1].toLowerCase(), name: parts[2].toLowerCase() };
}
export const policyRepo = () => policy.repo;
// The review groups live in their own private repository, owned by the same owner (one installation serves both).
// policyRepo() stays the build producer's repository.
let reviewPolicy = null;
export function configureReviewPolicy(value) {
  const parts = typeof value === 'string' && slugPattern.exec(value);
  if (!policy || !parts || parts.slice(1).some(p => /^\.{1,2}$/.test(p)) || parts[1].toLowerCase() !== policy.owner) {
    throw Error('reviewPolicyRepo must be an owner/name slug owned by the policy repository owner');
  }
  reviewPolicy = { repo: value.toLowerCase(), owner: parts[1].toLowerCase(), name: parts[2].toLowerCase() };
}
export const reviewPolicyRepo = () => reviewPolicy.repo;
const readPermissions = { contents: 'read', pull_requests: 'read' };
const validId = n => Number.isSafeInteger(n) && n > 0;
export function slug(value) {
  const parts = typeof value === 'string' && slugPattern.exec(value);
  if (!parts || parts[1].toLowerCase() !== policy.owner || /^\.{1,2}$/.test(parts[2])) return null;
  return value.toLowerCase();
}

function identity(key, repo, id) {
  if (!validId(id) || !slug(repo)) throw Error('invalid origin');
  const payload = `v1.${id}.${Buffer.from(slug(repo)).toString('base64url')}`;
  const mac = createHmac('sha256', key).update('shipyard:review-guest\0').update(payload).digest('base64url');
  return `${payload}.${mac}`;
}

export function guestOrigin(key, bearer) {
  const match = typeof bearer === 'string' && guestPattern.exec(bearer);
  if (!match) return null;
  const id = Number(match[1]), repo = slug(Buffer.from(match[2], 'base64url').toString('utf8'));
  if (!validId(id) || !repo) return null;
  const expected = Buffer.from(identity(key, repo, id)), given = Buffer.from(bearer);
  return expected.length === given.length && timingSafeEqual(expected, given) ? { id, repo } : null;
}

class SourceError extends Error {
  constructor(reason, repository) { super(reason); this.repository = repository; }
}
function deny() { throw new SourceError('source_denied'); }

function credentials(file) {
  const app = JSON.parse(readFileSync(file, 'utf8'));
  if (!/^(?:Iv[A-Za-z0-9]{1,80}|[1-9]\d{0,15})$/.test(app.clientId) || !validId(app.installation)) deny();
  const key = createPrivateKey(app.privateKey);
  if (key.asymmetricKeyType !== 'rsa') deny();
  const encode = object => Buffer.from(JSON.stringify(object)).toString('base64url');
  const now = Math.floor(Date.now() / 1000);
  const payload = encode({ alg: 'RS256', typ: 'JWT' }) + '.' + encode({ iss: app.clientId, iat: now - 60, exp: now + 300 });
  return { installation: app.installation, jwt: payload + '.' + sign('RSA-SHA256', Buffer.from(payload), key).toString('base64url') };
}

async function api(path, token, body) {
  return fetch('https://api.github.com' + path, {
    method: body ? 'POST' : 'GET', redirect: 'error', signal: AbortSignal.timeout(12_000),
    headers: { authorization: 'Bearer ' + token, accept: 'application/vnd.github+json', 'user-agent': 'shipyard-review-broker',
      'x-github-api-version': '2022-11-28', ...(body && { 'content-type': 'application/json' }) },
    ...(body && { body: JSON.stringify(body) }),
  });
}
async function get(path, token) {
  const res = await api(path, token);
  if (res.status !== 200) deny();
  return res.json();
}

// GitHub may include its implicit read-only metadata grant.
function exactPermissions(actual, requested) {
  return actual && typeof actual === 'object' && !Array.isArray(actual) &&
    Object.entries(requested).every(([k, v]) => actual[k] === v) &&
    Object.entries(actual).every(([k, v]) => v === 'read' && (Object.hasOwn(requested, k) || k === 'metadata'));
}

async function mint(app, repos, permissions, identity, byId = false) {
  // This function is the only token POST. Every call names a nonempty repository set and explicit permissions.
  if (!repos.length || !Object.keys(permissions).length) deny();
  const scope = byId ? { repository_ids: [identity.id] } : { repositories: repos.map(r => r.slice(policy.owner.length + 1)) };
  const res = await api(`/app/installations/${app.installation}/access_tokens`, app.jwt, { ...scope, permissions });
  if (res.status !== 201) {
    if (res.status === 404 || res.status === 422) {
      for (const repo of repos) {
        const check = await api(`/repos/${repo}/installation`, app.jwt);
        // This exact lookup establishes unavailability to the App; it cannot distinguish deletion from removal.
        const actual = check.status === 200 ? (await check.json()).id : null;
        if (check.status === 404 || (validId(actual) && actual !== app.installation)) {
          throw new SourceError('installation_unavailable', repo);
        }
      }
    }
    deny();
  }
  const grant = await res.json();
  // GitHub supplies both timestamps. Local clock skew must not reject a full one-hour grant.
  const ttl = Date.parse(grant.expires_at) - Date.parse(res.headers.get('date'));
  if (!(ttl > 0 && ttl <= 3_600_000) || typeof grant.token !== 'string' || !/^[!-~]{1,8192}$/.test(grant.token) ||
      !exactPermissions(grant.permissions, permissions) || !Array.isArray(grant.repositories) ||
      grant.repositories.length !== repos.length) deny();
  const remaining = new Set(repos);
  for (const r of grant.repositories) {
    const name = slug(r.full_name);
    if (r.private !== true || !validId(r.id) || !remaining.delete(name) || (identity?.repo === name && identity.id !== r.id)) deny();
  }
  return { token: grant.token, expires_at: grant.expires_at };
}

async function currentPeers(token, origin) {
  const res = await api('/graphql', token, { query: policyQuery, variables: { owner: reviewPolicy.owner, name: reviewPolicy.name } });
  if (res.status !== 200) deny();
  const data = await res.json(), entries = data.data?.repository?.object?.entries;
  if (data.errors || !Array.isArray(entries) || !entries.length) deny();
  const files = entries.map(e => {
    if (![0o100644, 0o100755].includes(e.mode) || typeof e.name !== 'string' || !/^[^/]+\.ya?ml$/.test(e.name) ||
        typeof e.object?.text !== 'string' || e.object.isTruncated !== false) deny();
    return e.object.text;
  });
  const helper = fileURLToPath(new URL('./review-group-peers.rb', import.meta.url));
  const parsed = spawnSync('ruby', [helper, origin], { input: JSON.stringify(files), encoding: 'utf8', timeout: 3000 });
  if (parsed.status !== 0) deny();
  return new Set(JSON.parse(parsed.stdout));
}

async function selectedInstallation(file) {
  const app = credentials(file);
  const installed = await get(`/app/installations/${app.installation}`, app.jwt);
  if (installed.id !== app.installation || installed.account?.login?.toLowerCase() !== policy.owner ||
      installed.repository_selection !== 'selected' || installed.suspended_at !== null ||
      !exactPermissions(installed.permissions, readPermissions)) deny();
  return app;
}

export async function singleTargetToken(file, repository, id, permissions) {
  const repo = slug(repository);
  if (!repo || !validId(id)) deny();
  return mint(await selectedInstallation(file), [repo], permissions, { repo, id }, true);
}

export async function sourceToken(file, origin, body) {
  const requested = body.repositories;
  if (Object.keys(body).length !== 1 || !Array.isArray(requested) || !requested.length || requested.length > 500) {
    return [400, { error: 'bad_scope' }];
  }
  const repos = requested.map(slug);
  if (repos.includes(null) || new Set(repos).size !== repos.length) return [400, { error: 'bad_scope' }];
  try {
    const app = await selectedInstallation(file);
    // GitHub attests the origin ID and private name in the scope of this broker-only grant.
    const grant = await mint(app, [...new Set([reviewPolicy.repo, origin.repo])], { contents: 'read' }, origin);
    const peers = await currentPeers(grant.token, origin.repo);
    if (!repos.every(r => peers.has(r))) throw new SourceError('outside_group');
    return [200, await mint(app, repos, readPermissions)];
  } catch (err) {
    if (err instanceof SourceError) return [403, { error: err.message, ...(err.repository && { repository: err.repository }) }];
    return [403, { error: 'source_denied' }];
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const [op, file, repo, id] = process.argv.slice(2);
    if (op === 'check-config') credentials(file);
    else if (op === 'identity' && !process.stdout.isTTY && /^[1-9]\d*$/.test(id)) {
      // file is the broker config: it names the slot key and the policy repository whose owner may be enrolled.
      const config = JSON.parse(readFileSync(file, 'utf8'));
      configurePolicy(config.policyRepo);
      const key = readFileSync(config.slotKeyFile, 'utf8').trim();
      if (!/^[0-9a-fA-F]{32,}$/.test(key)) throw Error();
      process.stdout.write(identity(key, repo, Number(id)) + '\n');
    } else throw Error();
  } catch { process.stderr.write('review-source: invalid configuration or origin\n'); process.exitCode = 1; }
}
