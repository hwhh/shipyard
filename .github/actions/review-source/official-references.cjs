'use strict';

const catalogPath = '.github/review-references.json';
const maxBytes = 24 * 1024;

function reference(entry) {
  const { url, attribution, paths = [] } = entry;
  const match = typeof url === 'string' && url.length <= 1024 &&
    /^https:\/\/github\.com\/([\w.-]+)\/([\w.-]+)\/blob\/([0-9a-f]{40})\/([\w./-]+\.(?:md|txt))$/.exec(url);
  if (!match || [match[1], match[2], ...match[4].split('/')].some(s => !s || s === '.' || s === '..') ||
      typeof attribution !== 'string' || !attribution.trim() || attribution.length > 512 ||
      !Array.isArray(paths) || paths.length > 16 || !paths.every(p => typeof p === 'string' && p.length > 0 && p.length <= 512)) {
    throw new Error('invalid reference');
  }
  return { url, attribution, paths, raw: `https://raw.githubusercontent.com/${match[1]}/${match[2]}/${match[3]}/${match[4]}` };
}

function officialReferences(command, local, base, head) {
  const git = args => command('git', ['-C', local, ...args], { raw: true });
  let selected;
  try {
    const entry = git(['ls-tree', '-l', base, '--', catalogPath]);
    if (!entry) return [];
    const blob = /^100(?:644|755) blob ([a-f0-9]{40})\s+(\d+)\t/.exec(entry);
    if (!blob || Number(blob[2]) > 8192) throw new Error('invalid catalog blob');
    const catalog = JSON.parse(git(['cat-file', 'blob', blob[1]]));
    if (!Array.isArray(catalog) || catalog.length > 3) throw new Error('invalid catalog');
    const refs = catalog.map(reference);
    const changed = refs.some(r => r.paths.length)
      ? git(['diff', '--name-only', '-z', '--no-renames', '--no-ext-diff', '--no-textconv', `${base}...${head}`, '--']).split('\0')
      : [];
    selected = refs.filter(r => !r.paths.length || r.paths.some(p =>
      changed.some(file => p.endsWith('/') ? file.startsWith(p) : file === p)));
  } catch {
    return [{ status: 'unavailable', reason: 'reference-catalog-unavailable' }];
  }

  return selected.map(({ url, attribution, raw }) => {
    try {
      // No redirects, ambient credentials, config, proxies, or PR-derived request arguments.
      const result = command('curl', ['--disable', '--silent', '--proto', '=https', '--noproxy', '*',
        '--max-time', '8', '--max-filesize', String(maxBytes), '--write-out', '\n%{http_code}', raw],
      { raw: true, env: { PATH: process.env.PATH, LC_ALL: 'C' } });
      const text = result.slice(0, -4);
      if (!result.endsWith('\n200') || !text || Buffer.byteLength(text) > maxBytes || text.includes('\0')) {
        throw new Error('invalid source response');
      }
      // The native reviewer reads by line. Keep each JSON string small, even for one-line documents.
      return { url, attribution, status: 'available', text_chunks: text.match(/.{1,512}/gsu) };
    } catch {
      return { url, attribution, status: 'unavailable', reason: 'reference-fetch-unavailable' };
    }
  });
}

module.exports = { officialReferences };
