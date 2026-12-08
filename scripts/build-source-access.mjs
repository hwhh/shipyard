// Only the pinned reusable workflow receives the repository's installation token.
import { readFileSync } from 'node:fs';
import { policyRepo, singleTargetToken, slug } from './review-source-access.mjs';

const issuer = 'https://token.actions.githubusercontent.com';
const audience = 'shipyard:build-source';
// Loaded on first use, so the install-time validator runs where jose is not installed.
let oidc;
async function verifyBearer(bearer) {
  if (!oidc) {
    const { createRemoteJWKSet, jwtVerify } = await import('jose');
    oidc = { jwtVerify, keys: createRemoteJWKSet(new URL(issuer + '/.well-known/jwks'), {
      timeoutDuration: 5000, cooldownDuration: 30_000, cacheMaxAge: 600_000,
    }) };
  }
  return oidc.jwtVerify(bearer, oidc.keys, {
    algorithms: ['RS256'], issuer, audience, maxTokenAge: lifetime, requiredClaims: ['iat', 'exp', 'nbf'],
  });
}
const lifetime = 900;
const producerSet = /^[0-9a-f]{40}(?:\n[0-9a-f]{40}){0,7}\n?$/;
const originKeys = ['id', 'peer', 'peerId', 'checkout', 'dispatchWorkflow'];

// The reviewed producer commits: one to eight lines of 40 lowercase hex. Anything else grants nothing.
function producers(file) {
  const text = readFileSync(file, 'utf8');
  return producerSet.test(text) ? new Set(text.split('\n').filter(Boolean)) : null;
}

// Origins are an allowlist: every key and value is checked, and a bad file stops the broker at startup.
// JSON.parse keeps the last of a repeated member name, so a duplicate anywhere is refused before the value is used.
// The text is already valid JSON; this only tracks the member names of each open object.
function assertNoDuplicateMembers(text) {
  const open = [];
  for (let i = 0; i < text.length; i++) {
    const c = text[i], top = open.at(-1);
    if (c === '"') {
      let end = i + 1;
      while (text[end] !== '"') end += text[end] === '\\' ? 2 : 1;
      if (top?.expectName) {
        const name = JSON.parse(text.slice(i, end + 1));
        if (top.names.has(name)) throw Error('duplicate member');
        top.names.add(name);
        top.expectName = false;
      }
      i = end;
    } else if (c === '{') open.push({ names: new Set(), expectName: true });
    else if (c === '[') open.push(null);
    else if (c === '}' || c === ']') open.pop();
    else if (c === ',' && top) top.expectName = true;
  }
}

export function loadBuildOrigins(file) {
  const text = readFileSync(file, 'utf8');
  const parsed = JSON.parse(text);
  assertNoDuplicateMembers(text);
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed) || !Object.keys(parsed).length) throw Error('not a nonempty object');
  const origins = new Map();
  for (const [repository, o] of Object.entries(parsed)) {
    if (!slug(repository) || !o || typeof o !== 'object' || Array.isArray(o) || !Object.keys(o).every(k => originKeys.includes(k)) ||
        typeof o.id !== 'string' || !/^[1-9]\d*$/.test(o.id) || !slug(o.peer) || !Number.isSafeInteger(o.peerId) || o.peerId <= 0 ||
        (o.checkout !== undefined && typeof o.checkout !== 'boolean') ||
        (o.dispatchWorkflow !== undefined && !(typeof o.dispatchWorkflow === 'string' && /^[\w.-]{1,100}\.ya?ml$/.test(o.dispatchWorkflow)))) {
      throw Error(`invalid origin ${JSON.stringify(repository)}`);
    }
    // Keys are normalized like every other slug, so the signed canonical name finds its entry whatever case the file used.
    const key = slug(repository);
    if (origins.has(key)) throw Error('duplicate origin');
    origins.set(key, { ...o, peer: slug(o.peer) });
  }
  return origins;
}

export async function buildOrigin(producersFile, origins, bearer) {
  if (!bearer || !producersFile) return null;
  let claims;
  try {
    const shas = producers(producersFile);
    if (!shas) return null;  // no producer set: no request reaches GitHub's keys
    ({ payload: claims } = await verifyBearer(bearer));
    if (!shas.has(claims.job_workflow_sha)) return null;
  } catch { return null; }
  const { exp, iat, nbf, repository, repository_id, repository_visibility, event_name, ref, workflow_ref, job_workflow_sha, job_workflow_ref } = claims;
  const origin = origins.get(slug(repository));
  // Only the owner/repo part of the signed ref is case-insensitive; the workflow path and sha match exactly.
  const producer = typeof job_workflow_ref === 'string' && /^([^@]+?)(\/\.github\/workflows\/prepare-build-source\.yml@[0-9a-f]{40})$/.exec(job_workflow_ref);
  if (!origin || repository_id !== origin.id || repository_visibility !== 'private' || claims.aud !== audience ||
      ![exp, iat, nbf].every(Number.isSafeInteger) || exp <= iat || exp - iat > lifetime ||
      !producer || producer[1].toLowerCase() !== policyRepo() || producer[2] !== `/.github/workflows/prepare-build-source.yml@${job_workflow_sha}`) return null;

  if (event_name === 'pull_request' && typeof ref === 'string' && /^refs\/pull\/[1-9]\d*\/merge$/.test(ref) &&
      workflow_ref === repository + '/.github/workflows/pr.yml@' + ref) return origin;
  if (event_name === 'workflow_dispatch' && origin.dispatchWorkflow && ref === 'refs/heads/main' &&
      workflow_ref === `${repository}/.github/workflows/${origin.dispatchWorkflow}@${ref}`) return { ...origin, checkout: true };
  return null;
}

export async function buildToken(appFile, origin, body) {
  const { repository, operation } = body;
  if (Object.keys(body).length !== 2 || slug(repository) !== origin.peer ||
      !['pull-metadata', 'commit-metadata', 'checkout'].includes(operation) ||
      (operation === 'checkout' && !origin.checkout)) return [403, { error: 'bad_build_scope' }];
  const permissions = operation === 'pull-metadata' ? { pull_requests: 'read' } : { contents: 'read' };
  if (operation === 'checkout') permissions.pull_requests = 'read';
  try {
    return [200, await singleTargetToken(appFile, origin.peer, origin.peerId, permissions)];
  } catch { return [403, { error: 'build_denied' }]; }
}
