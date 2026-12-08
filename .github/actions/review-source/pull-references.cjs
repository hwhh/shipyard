'use strict';

const { repository } = require('./access.cjs');

const repoName = String.raw`([\w.-]{1,100}/[\w.-]{1,100})`;
const pullNumber = String.raw`([1-9]\d{0,8})`;
const url = String.raw`https://github\.com/${repoName}/pull/${pullNumber}(?:/(?:files|commits|checks|changes))?/?(?:[?#][^\s<>()\[\]{}"'\x60]*)?`;
const shorthand = `${repoName}#${pullNumber}`;
const declaration = new RegExp(`^(?:${url}|${shorthand}|#${pullNumber})$`, 'i');
// Consume other URI tokens so links embedded in their paths or query strings aren't treated as citations.
const otherUri = String.raw`(?:[a-z][a-z0-9+.-]*:)?//[^\s<>"'\x60]+`;
const start = String.raw`(?:^|(?<=[\s([<{"'\x60*]))`;
const end = String.raw`(?=[.,:;!?]*(?:$|[\s)\]}>"'\x60*]))`;
const citation = new RegExp(`${start}(?:(?:${url}|${shorthand})${end}|${otherUri})`, 'gi');
const maxPulls = 4;
const maxBodyBytes = 256 * 1024;

function pullReferences(pr, discussion, own, peers, omissions) {
  const found = new Map();
  let selected = 0;
  let declined = 0;

  function add(match, explicit) {
    const repo = repository(match && (match[1] || match[3] || own));
    if (!repo) {
      if (explicit) omissions.add('invalid-dependency-link');
      return;
    }
    const number = Number(match[2] || match[4] || match[5]);
    const tree = `pull/${repo}/${number}`;
    if (found.has(tree) || (repo === own && number === pr.number)) return;
    const allowed = repo === own || peers.has(repo);
    if (!allowed && !explicit) return;
    if ((allowed ? selected : declined) === maxPulls) {
      omissions.add(explicit ? 'dependency-link-limit' : 'pull-link-limit');
      return;
    }
    if (allowed) selected++;
    else declined++;
    found.set(tree, { tree, repo, number, allowed });
  }

  const body = pr.body ?? '';
  const prose = [];
  if (typeof body === 'string' && Buffer.byteLength(body) <= maxBodyBytes) {
    for (const line of body.split('\n')) {
      if (/^Depends-On:/i.test(line)) add(declaration.exec(line.slice('Depends-On:'.length).trim()), true);
      else prose.push(line);
    }
  } else {
    omissions.add('dependency-body-unavailable');
  }

  const title = typeof pr.title === 'string' && Buffer.byteLength(pr.title) <= maxBodyBytes ? pr.title : '';
  const qualified = [];
  for (const text of [title, prose.join('\n'), ...discussion]) {
    for (const match of text.matchAll(citation)) {
      if (match[1]) add(match, false);
      else if (match[3]) qualified.push(match);
    }
  }
  for (const match of qualified) add(match, false);
  return found.values();
}

module.exports = { pullReferences };
