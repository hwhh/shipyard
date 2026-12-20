// Operator preflight. gh discovers an existing pull independently of the App's permissions.
// The same candidate that passes this check is piped to the protected secret by setup.
'use strict';

const fs = require('node:fs');
const { execFileSync } = require('node:child_process');
const { gitCredential, AccessError, repository, verifyClaude, sourceToken, defaultHead, pullHead, listPulls } = require('../.github/actions/review-source/access.cjs');

function verifyRef(repo, token, ref, sha) {
  const actual = execFileSync('git', ['-c', 'http.followRedirects=false', 'ls-remote', '--exit-code',
    'https://github.com/' + repo + '.git', ref], { cwd: '/', encoding: 'utf8', timeout: 25_000,
    env: { PATH: process.env.PATH, GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: '/dev/null',
      GIT_TERMINAL_PROMPT: '0', ...gitCredential(token) }, stdio: ['ignore', 'pipe', 'ignore'] });
  if (actual.trimEnd() !== sha + '\t' + ref) throw new AccessError('git-ref-mismatch');
}

const [origin, id, ...peers] = process.argv.slice(2);
let checking = origin;
try {
  // Remove only the LF added by setup's printf; verify the same identity it will store.
  const candidate = fs.readFileSync(0, 'utf8').replace(/\n$/, '');
  verifyClaude(origin.toLowerCase(), id, candidate, true);
  if (!peers.length) process.exit(0);
  const token = sourceToken(origin.toLowerCase(), id, peers, candidate, true, repository(process.env.SHIPYARD_REVIEW_POLICY_REPO));
  for (const repo of peers) {
    checking = repo;
    const sha = defaultHead(repo, token);
    verifyRef(repo, token, 'HEAD', sha);
    // Confirm the App can list PRs even when this private repository has never had one.
    if (listPulls(repo, token).status !== 200) throw new AccessError('pull-list-access-unavailable');
    const found = execFileSync('gh', ['api', '--hostname', 'github.com', 'repos/' + repo + '/pulls?state=all&per_page=1',
      '--jq', '.[0].number // empty'], { encoding: 'utf8', timeout: 20_000, stdio: ['ignore', 'pipe', 'ignore'] }).trimEnd();
    let pull;
    if (found) {
      if (!/^[1-9]\d{0,8}$/.test(found)) throw new AccessError('pull-number-unavailable');
      pull = { number: Number(found), sha: pullHead(repo, Number(found), token) };
      verifyRef(repo, token, 'refs/pull/' + found + '/head', pull.sha);
    }
    console.log('review-enrollment ' + JSON.stringify({ repository: repo, sha, pull: pull || null }));
  }
} catch (error) {
  const code = error instanceof AccessError ? error.message : 'preflight-unavailable';
  const repo = repository(error.repository || checking);
  console.error('Review broker enrollment failed (' + code + ') for ' + repo + '.');
  if (code === 'installation-unavailable') {
    console.error('Open https://github.com/settings/installations and configure the review source App. Check the name and select ' + repo + '.');
  }
  process.exitCode = 1;
}
