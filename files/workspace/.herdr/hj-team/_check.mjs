// Run a project's own check once. Keep the full transcript outside the checkout.
import { spawnSync } from 'node:child_process';
import { closeSync, fstatSync, mkdtempSync, openSync, readSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const [exe, ...args] = process.argv.slice(2);
if (!exe) {
  console.error('usage: node _check.mjs <check executable> [args...]');
  process.exit(2);
}
const log = join(mkdtempSync(join(tmpdir(), 'hc-check-')), 'result.log');
const fd = openSync(log, 'wx+', 0o600);
try {
  const { status, signal, error } = spawnSync(exe, args, { stdio: ['ignore', fd, fd] });
  const ok = !error && status === 0;
  const { size } = fstatSync(fd);
  const tail = Buffer.alloc(Math.min(size, ok ? 480 : 2048));
  const count = readSync(fd, tail, 0, tail.length, size - tail.length);
  const lines = tail.toString('utf8', 0, count).trim().split(/\r?\n/);
  if (count) console.log(lines.slice(ok ? -2 : -12).join('\n'));
  console.log(`${ok ? 'PASS' : 'FAIL'} ${exe} (${error?.code ?? signal ?? status}) | ${log}`);
  process.exitCode = ok ? 0 : status || 1;
} finally {
  closeSync(fd);
}
