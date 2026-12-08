'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const MiB = 1024 * 1024;
const { gitCredential, AccessError, isSha, repository, sourceToken, defaultHead, pullHead } = require('./access.cjs');
const { officialReferences } = require('./official-references.cjs');
const { pullReferences } = require('./pull-references.cjs');

function readDiscussion(file, temp, pr) {
  const real = fs.realpathSync(file);
  if (!real.startsWith(temp + path.sep)) throw new Error('unsafe history path');
  const stats = fs.statSync(real);
  if (!stats.isFile() || stats.size > 256 * 1024) throw new Error('invalid history file');
  const history = JSON.parse(fs.readFileSync(real, 'utf8'));
  if (history?.base_sha !== pr.base.sha || history.head_sha !== pr.head.sha ||
      !Array.isArray(history.comments) || history.comments.length > 500 ||
      !history.comments.every(comment => ['timeline', 'inline', 'submission'].includes(comment?.kind) &&
        (typeof comment.body === 'string' || (comment.kind === 'submission' && comment.body === null)))) {
    throw new Error('invalid comparison history');
  }
  return history.comments.map(comment => comment.body ?? '');
}

function prepare() {
  const setting = key => process.env[`INPUT_${key.toUpperCase()}`] || '';
  const own = repository(process.env.GITHUB_REPOSITORY);
  const pr = JSON.parse(fs.readFileSync(process.env.GITHUB_EVENT_PATH, 'utf8')).pull_request;
  if (!own || repository(pr?.base?.repo?.full_name) !== own || !isSha(pr.base.sha) || !isSha(pr.head?.sha) ||
      !Number.isSafeInteger(pr.number) || pr.number < 1) {
    throw new Error('invalid pull request event');
  }

  const temp = fs.realpathSync(process.env.RUNNER_TEMP);
  const workspace = fs.realpathSync(process.env.GITHUB_WORKSPACE);
  if (temp === workspace || temp.startsWith(workspace + path.sep)) throw new Error('unsafe runner temp');
  const discussion = readDiscussion(setting('history-path'), temp, pr);
  const privateDir = path.join(temp, 'review-source');
  fs.mkdirSync(privateDir, { mode: 0o700 });
  const publicDir = path.join(temp, 'review-context');
  fs.mkdirSync(publicDir, { recursive: true, mode: 0o700 });
  if (fs.realpathSync(publicDir) !== publicDir) throw new Error('unsafe context directory');

  const safeEnv = { PATH: process.env.PATH, LC_ALL: 'C', GIT_CONFIG_NOSYSTEM: '1',
    GIT_CONFIG_GLOBAL: '/dev/null', GIT_TERMINAL_PROMPT: '0' };
  function command(file, args, { env = safeEnv, input, timeout = 15_000, raw = false } = {}) {
    const run = spawnSync(file, args, { env, cwd: privateDir, input, encoding: 'utf8',
      stdio: ['pipe', 'pipe', 'ignore'], maxBuffer: MiB, timeout, killSignal: 'SIGKILL' });
    if (run.status !== 0) throw new Error('source command failed');
    return raw ? run.stdout : run.stdout.trimEnd();
  }

  function bareRepository(name) {
    const dir = fs.mkdtempSync(path.join(privateDir, name));
    command('git', ['init', '--bare', '--template=', dir]);
    return dir;
  }

  function fetchCommit(repo, ref, sha, token) {
    const dir = bareRepository('remote-');
    const env = { ...safeEnv, ...gitCredential(token) };
    try {
      // Limit the incoming pack on disk. The shell program is constant; all Git arguments are separate.
      command('bash', ['-c', 'ulimit -f 131072 && exec git "$@"', 'review-source',
        '-C', dir, '-c', 'fetch.unpackLimit=1', '-c', 'http.followRedirects=false', '-c', 'transfer.fsckObjects=true',
        'fetch', '--depth=1', '--no-tags', '--no-recurse-submodules', `https://github.com/${repo}.git`, ref],
      { env, timeout: 25_000 });
      if (command('git', ['-C', dir, 'rev-parse', '--verify', 'FETCH_HEAD^{commit}']) !== sha) {
        throw new AccessError('git-ref-mismatch');
      }
      return dir;
    } catch (error) {
      fs.rmSync(dir, { recursive: true, force: true });
      throw error;
    }
  }

  const policy = repository(setting('policy-repo'));
  function sharedRepositories() {
    const token = setting('policy-token');
    if (!policy || !token) throw new Error('missing policy repository or credential');
    // Fetch the commit the API reported as the default head by its SHA, so a push in between cannot fail the
    // fetch, and require the server to return that same commit.
    const sha = defaultHead(policy, token);
    const dir = fetchCommit(policy, sha, sha, token);
    try {
      const entries = command('git', ['-C', dir, 'ls-tree', '-z', `${sha}:review-groups`]);
      if (!entries) throw new Error('empty group policy');
      const blobs = entries.split('\0').slice(0, -1).map(entry => {
        const match = /^100(?:644|755) blob ([0-9a-f]{40})\t/.exec(entry);
        if (!match || !/\.ya?ml$/.test(entry)) throw new Error('invalid group file');
        return command('git', ['-C', dir, 'cat-file', 'blob', match[1]], { raw: true });
      });
      const parser = path.resolve(__dirname, '../../../scripts/review-group-peers.rb');
      const peers = JSON.parse(command('ruby', [parser, own], { input: JSON.stringify(blobs) }));
      if (peers.length > 500) throw new Error('group exceeds token limit');
      return new Set(peers);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }

  const trees = [];
  const index = [];
  const omissions = new Set();
  function record(tree, repo, kind, resolveSha, open) {
    const entry = { tree, repository: repo, kind, sha: null, status: 'unavailable' };
    trees.push(entry);
    if (!resolveSha) {
      entry.reason = 'outside-allowlist';
      return;
    }
    try {
      const sha = resolveSha();
      if (!isSha(sha)) throw new Error('invalid commit');
      entry.sha = sha;
      const dir = open(sha);
      index.push({ tree, dir, sha });
      entry.status = 'available';
    } catch (error) {
      entry.reason = error instanceof AccessError ? error.message : 'source-unavailable';
    }
  }

  // Share only immutable Git objects with the checkout, never its local config or credentials.
  const local = bareRepository('local-');
  const objects = command('git', ['-C', workspace, 'rev-parse', '--path-format=absolute', '--git-path', 'objects']);
  if (!path.isAbsolute(objects) || /[\r\n]/.test(objects)) throw new Error('invalid objects directory');
  fs.writeFileSync(path.join(local, 'objects/info/alternates'), objects + '\n');
  for (const kind of ['head', 'base']) {
    record(kind, own, kind, () => pr[kind].sha, sha => {
      if (command('git', ['-C', local, 'cat-file', '-t', sha]) !== 'commit') throw new Error('invalid local commit');
      return local;
    });
  }

  const jobToken = setting('github-token');
  const context = repository(setting('context-repo'));
  const peers = sharedRepositories();
  let peerToken;
  if (peers.size) {
    try { peerToken = sourceToken(own, process.env.GITHUB_REPOSITORY_ID, [...peers], setting('broker-token'), false, policy); }
    catch (error) {
      const grantError = error instanceof AccessError ? error : new AccessError('source-grant-unavailable');
      receipt({ kind: 'grant', code: grantError.message, repository: grantError.repository || own });
    }
  }
  function peerCredential() {
    if (!peerToken) throw new AccessError('source-grant-unavailable');
    return peerToken;
  }
  if (context && !peers.has(context)) record('repo', context, 'default');
  if (!context && setting('context-repo')) omissions.add('invalid-context-repo');
  for (const repo of peers) {
    record(repo === context ? 'repo' : `related/${repo}`, repo, 'default',
      () => defaultHead(repo, peerCredential()), sha => fetchCommit(repo, sha, sha, peerToken));
  }

  for (const { tree, repo, number, allowed } of pullReferences(pr, discussion, own, peers, omissions)) {
    if (!allowed) { record(tree, repo, 'pull'); continue; }
    const token = repo === own ? jobToken : peerToken;
    record(tree, repo, 'pull', () => pullHead(repo, number, repo === own ? token : peerCredential()),
      sha => fetchCommit(repo, `refs/pull/${number}/head`, sha, token));
  }

  // The Actions log survives runner teardown. Only validated identifiers and verified commit SHAs cross here.
  function receipt(data) { process.stdout.write('review-source ' + JSON.stringify(data) + '\n'); }
  for (const entry of trees) {
    const { repository, kind, status, reason, sha, tree } = entry;
    receipt({ repository, kind, ...(kind === 'pull' && { number: Number(tree.split('/').pop()) }),
      code: reason || status, ...(status === 'available' && { sha }) });
  }

  const references = officialReferences(command, local, pr.base.sha, pr.head.sha);
  const manifest = path.join(publicDir, 'manifest.json');
  const privateIndex = path.join(privateDir, 'index.json');
  const helper = path.join(__dirname, 'mcp.cjs');
  const server = { command: '/usr/bin/env', args: ['-i', 'PATH=/usr/bin:/bin', process.execPath, helper, 'serve', privateIndex] };
  for (const [file, data, indent] of [
    [privateIndex, index],
    [manifest, { trees, omissions: [...omissions], official_references: references }, 2],
    [path.join(publicDir, 'mcp.json'), { mcpServers: { shipyard: server } }],
  ]) {
    fs.writeFileSync(file, JSON.stringify(data, null, indent) + '\n', { flag: 'wx', mode: 0o400 });
  }
  const outputs = { 'manifest-path': manifest, 'node-path': process.execPath, 'helper-path': helper };
  if (Object.values(outputs).some(value => /[\r\n]/.test(value))) throw new Error('invalid output path');
  fs.appendFileSync(process.env.GITHUB_OUTPUT, Object.entries(outputs).map(([key, value]) => `${key}=${value}\n`).join(''));
}

try {
  prepare();
} catch {
  // Subprocess diagnostics and untrusted inputs do not belong in the Actions log.
  process.stderr.write('Review source preparation failed.\n');
  process.exitCode = 1;
}
