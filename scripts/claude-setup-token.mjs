// Shared validator for the private operator input and the broker's inference-only store.
import { constants, openSync, fstatSync, readFileSync, closeSync, realpathSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const MAX_BYTES = 'sk-ant-oat01-'.length + 4096 + 1; // optional final LF
const SETUP_TOKEN = /^sk-ant-oat01-[A-Za-z0-9_-]{24,4096}$/;

export function readClaudeSetupToken(file, ownerOnly = false) {
  const fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const info = fstatSync(fd);
    if (!info.isFile() || info.size > MAX_BYTES) throw Error();
    if (ownerOnly && (info.uid !== process.getuid() || (info.mode & 0o7777) !== 0o600)) throw Error();
    const text = readFileSync(fd, 'latin1');
    const token = text.endsWith('\n') ? text.slice(0, -1) : text;
    // JS's $ also matches before a final line terminator; require the entire token to match.
    if (SETUP_TOKEN.exec(token)?.[0] !== token) throw Error();
    return token;
  } finally { closeSync(fd); }
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  try {
    if (process.argv.length !== 3 || process.stdout.isTTY) throw Error();
    process.stdout.write(readClaudeSetupToken(process.argv[2], true));
  } catch {
    process.stderr.write('review-broker: claude-setup-token must be a valid setup token in an owner-owned regular file with mode 0600\n');
    process.exitCode = 1;
  }
}
