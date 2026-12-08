'use strict';

const fs = require('node:fs');
const { isUtf8 } = require('node:buffer');
const path = require('node:path');
const { spawn, spawnSync } = require('node:child_process');
const { once } = require('node:events');
const { createInterface } = require('node:readline');

const tool = {
  name: 'source',
  description: 'Query one pinned Git tree. List files beneath a path (empty for all), search literal text across files, or read a file. Follow nextOffset for more output.',
  annotations: { readOnlyHint: true, openWorldHint: false },
  inputSchema: { type: 'object', properties: {
    tree: { type: 'string', description: 'Tree ID from the review manifest.' },
    operation: { type: 'string', enum: ['list', 'search', 'read'] },
    value: { type: 'string', description: 'Directory, literal search text, or file path, respectively.' },
    offset: { type: 'integer', minimum: 0, description: 'Byte offset returned as nextOffset, initially zero.' },
  }, required: ['tree', 'operation', 'value'], additionalProperties: false },
};

const gitEnv = { PATH: '/usr/bin:/bin', LC_ALL: 'C', GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: '/dev/null',
  GIT_NO_LAZY_FETCH: '1', GIT_ALLOW_PROTOCOL: '', GIT_TERMINAL_PROMPT: '0' };
const gitOptions = { env: gitEnv, timeout: 15_000, killSignal: 'SIGKILL', stdio: ['ignore', 'pipe', 'pipe'] };
const gitError = /^(?:error|fatal):/m;

async function source(index, args) {
  const { tree, operation, value, offset = 0 } = args || {};
  if (!index.has(tree)) throw new Error('Unknown or unavailable tree.');
  if (Object.keys(args).some(key => !Object.hasOwn(tool.inputSchema.properties, key)) || typeof value !== 'string' || Buffer.byteLength(value) > 4096 || /[\x00-\x1f\x7f]/.test(value) ||
      !Number.isSafeInteger(offset) || offset < 0) throw new Error('Invalid source arguments.');

  const { dir, sha } = index.get(tree);
  const git = ['--no-replace-objects', '--literal-pathspecs', '-c', 'core.quotePath=false', '-C', dir];
  let command;
  if (operation === 'search' && value) {
    command = ['grep', '--no-textconv', '--color=never', '-I', '-n', '-F', '-e', value, sha, '--'];
  } else {
    if (value && value.split('/').some(p => !p || p === '.' || p === '..' || p.toLowerCase() === '.git')) {
      throw new Error('Use a repository-relative path.');
    }
    if (operation === 'list') {
      command = ['ls-tree', '-r', '--name-only', sha, '--', ...(value ? [value] : [])];
    } else if (operation === 'read' && value) {
      // Only regular files can be read. ls-tree resolves the literal path without following links.
      const entry = spawnSync('git', [...git, 'ls-tree', sha, '--', value], { ...gitOptions, encoding: 'utf8' });
      const blob = /^100(?:644|755) blob ([0-9a-f]{40})\t/.exec(entry.stdout);
      if (entry.status !== 0 || gitError.test(entry.stderr) || !blob) throw new Error('Regular file unavailable at this commit.');
      command = ['cat-file', 'blob', blob[1]];
    } else {
      throw new Error('Invalid operation or empty value.');
    }
  }

  const pageSize = 16 * 1024;
  const child = spawn('git', [...git, ...command], gitOptions);
  const completed = once(child, 'close');
  // Git grep reports missing objects on stderr even when its match-based exit status is 0 or 1.
  let reportedError = false;
  createInterface({ input: child.stderr }).on('line', line => {
    if (gitError.test(line)) reportedError = true;
  });
  const chunks = [];
  let skip = offset;
  let length = 0;
  for await (const chunk of child.stdout) {
    if (length > pageSize) continue; // Let grep finish so later object errors also invalidate the page.
    const start = Math.min(skip, chunk.length);
    skip -= start;
    const piece = chunk.subarray(start, start + pageSize + 1 - length);
    if (piece.length) { chunks.push(piece); length += piece.length; }
    if (length > pageSize && operation !== 'search') {
      child.kill();
      break;
    }
  }
  const [status] = await completed;
  const more = length > pageSize;
  const expectedExit = status === 0 || (operation === 'search' ? status === 1 : more);
  if (reportedError || !expectedExit) throw new Error('Git query failed.');
  const bytes = Buffer.concat(chunks).subarray(0, pageSize);
  const decoder = new TextDecoder('utf-8', { ignoreBOM: true });
  const text = decoder.decode(bytes, { stream: more });
  // A nonempty flush means the decoder held a partial final character. Resume at its lead byte.
  const consumed = more && decoder.decode() ? bytes.findLastIndex(byte => (byte & 0xc0) !== 0x80) : bytes.length;
  if (operation === 'read') {
    if (bytes.includes(0)) throw new Error('Binary source is unavailable as text.');
    if (!isUtf8(bytes.subarray(0, consumed))) throw new Error('Source is not UTF-8 or the offset splits a character.');
  }
  return { tree, sha, text, nextOffset: more ? offset + consumed : null };
}

async function serve(file) {
  const index = new Map();
  for (const entry of JSON.parse(fs.readFileSync(file, 'utf8'))) {
    if (typeof entry.tree !== 'string' || !/^[0-9a-f]{40}$/.test(entry.sha) ||
        !path.isAbsolute(entry.dir) || path.dirname(entry.dir) !== path.dirname(file)) throw new Error('Invalid index');
    index.set(entry.tree, entry);
  }
  const versions = ['2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05'];
  const send = response => process.stdout.write(JSON.stringify({ jsonrpc: '2.0', ...response }) + '\n');
  for await (const line of createInterface({ input: process.stdin, crlfDelay: Infinity })) {
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      send({ id: null, error: { code: -32700, message: 'Parse error' } });
      continue;
    }
    const { id, method, params } = message || {};
    if (message?.jsonrpc !== '2.0' || typeof method !== 'string') {
      send({ id: id ?? null, error: { code: -32600, message: 'Invalid request' } });
      continue;
    }
    if (id === undefined) continue; // MCP notifications, including notifications/initialized.
    if (method === 'initialize') {
      const version = params?.protocolVersion;
      send({ id, result: { protocolVersion: versions.includes(version) ? version : versions[0],
        capabilities: { tools: {} }, serverInfo: { name: 'shipyard', version: '1' } } });
    } else if (method === 'ping') {
      send({ id, result: {} });
    } else if (method === 'tools/list') {
      send({ id, result: { tools: [tool] } });
    } else if (method === 'tools/call' && params?.name === 'source') {
      try {
        const output = await source(index, params.arguments);
        send({ id, result: { content: [{ type: 'text', text: JSON.stringify(output) }] } });
      } catch (error) {
        send({ id, result: { isError: true, content: [{ type: 'text', text: error.message }] } });
      }
    } else {
      send({ id, error: { code: method === 'tools/call' ? -32602 : -32601, message: 'Unknown tool or method' } });
    }
  }
}

if (process.argv.length !== 4 || process.argv[2] !== 'serve') process.exitCode = 1;
else serve(process.argv[3]).catch(() => { process.stderr.write('Review source server failed.\n'); process.exitCode = 1; });
