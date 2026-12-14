// research-group: one curator per batch, one synthesizer per run.
import { readFileSync, writeFileSync, renameSync, mkdirSync, rmSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { randomUUID } from 'node:crypto';

function lines(path) {
  const text = readFileSync(path, 'utf8');
  return text ? text.replace(/\r?\n$/, '').split(/\r?\n/) : [];
}
function rows(path) {
  return lines(path).map((line, i) => {
    let row;
    try { row = JSON.parse(line); } catch { throw Error(`${path}:${i + 1}: invalid JSON`); }
    for (const k of ['item_id', 'source', 'published_at', 'url']) {
      if (typeof row?.[k] !== 'string' || !row[k].trim()) throw Error(`${path}:${i + 1}: missing ${k}`);
    }
    return row;
  });
}
function save(path, data) {
  const tmp = `${path}.${randomUUID()}.tmp`;
  mkdirSync(dirname(path), { recursive: true });
  try {
    writeFileSync(tmp, data.map(row => JSON.stringify(row) + '\n').join(''), { flag: 'wx', mode: 0o600 });
    renameSync(tmp, path);
  } finally { rmSync(tmp, { force: true }); }
}

try {
  const [action, input, arg, output] = process.argv.slice(2);
  if (!output || !['filter', 'merge'].includes(action) || resolve(input) === resolve(output)) {
    throw Error('usage: filter items.ndjson drop.tsv kept.ndjson | merge kept.ndjson S<n> ledger.ndjson');
  }
  const items = rows(input);
  if (items.length > 150) throw Error(`${input}: split into batches of at most 150`);
  const ids = new Set(), urls = new Set();
  for (const [i, item] of items.entries()) {
    if (ids.has(item.item_id) || urls.has(item.url)) throw Error(`${input}:${i + 1}: duplicate item_id or url`);
    ids.add(item.item_id);
    urls.add(item.url);
  }
  if (action === 'filter') {
    if (resolve(arg) === resolve(output)) throw Error('drop.tsv must not be the output');
    const drop = new Set(), counts = {};
    for (const [i, line] of lines(arg).entries()) {
      const [id, reason, extra] = line.split('\t');
      if (!ids.has(id) || drop.has(id) || extra !== undefined || !['dup', 'spam', 'offtopic', 'empty', 'broken'].includes(reason)) {
        throw Error(`${arg}:${i + 1}: expected a unique input ID, tab, and dup/spam/offtopic/empty/broken`);
      }
      drop.add(id);
      counts[reason] = (counts[reason] ?? 0) + 1;
    }
    const kept = items.filter(x => !drop.has(x.item_id));
    save(output, kept);
    console.log(JSON.stringify({ total: items.length, kept: kept.length, dropped: drop.size, counts, output: resolve(output) }));
  } else {
    if (!/^S[1-9]\d*$/.test(arg)) throw Error('expected the upstream curator slice S<n>');
    let ledger;
    try { ledger = rows(output); } catch (e) { if (e.code !== 'ENOENT') throw e; ledger = []; }
    const next = ledger.filter(x => x.batch !== arg).concat(items.map(x => ({ ...x, batch: arg })));
    save(output, next);
    console.log(JSON.stringify({ batch: arg, kept: items.length, total: next.length }));
  }
} catch (e) { console.error(e.message); process.exitCode = 1; }
