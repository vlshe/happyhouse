// WF-1 window queue tests. The tests run the real jsCode of the Code nodes in
// wf1-monobank-daily.json with stubs for the n8n runtime helpers.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const workflowPath = fileURLToPath(
  new URL('../../../services/apps/n8n/workflows/finance/wf1-monobank-daily.json', import.meta.url),
);

const jq = (filter, args = []) =>
  execFileSync('jq', ['-r', ...args, filter, workflowPath], { encoding: 'utf8' });

const nodeCode = (id) => {
  const code = jq('.nodes[] | select(.id == $id) | .parameters.jsCode', ['--arg', 'id', id]);
  assert.ok(code.trim().length > 0, `Code node ${id} not found`);
  return code.replaceAll('__WORKFLOW_TIMEZONE__', 'UTC');
};

const codeById = {
  init: nodeCode('wf1-init-queue'),
  next: nodeCode('wf1-next-window'),
  normalize: nodeCode('wf1-normalize-statement'),
};

const runCode = (code, { json = {}, items = [], runIndex = 0, nodes = {} } = {}) => {
  const lookup = (name) => {
    const outputs = nodes[name];
    assert.ok(outputs, `Unexpected node reference: ${name}`);
    return {
      first: () => outputs[0],
      all: (_branch, run) => (run === undefined ? outputs : [outputs[run]]),
    };
  };
  const fn = new Function('$', '$runIndex', '$json', '$input', '$items', code);
  const input = { all: () => items, first: () => items[0] };
  const result = fn(lookup, runIndex, json, input, () => items);
  return Array.isArray(result) ? result : [result];
};

const accountRow = (overrides = {}) => ({
  account_id: 1,
  external_id: 'ext-1',
  currency: 'UAH',
  from_unix: 1000,
  to_unix: 2000,
  period_start: '1970-01-01T00:16:40Z',
  period_end: '1970-01-01T00:33:20Z',
  ...overrides,
});

const statementItem = (id, time) => ({
  id: `tx-${id}`,
  time,
  amount: -100,
  currencyCode: 980,
  description: `item ${id}`,
});

const iso = (unix) => new Date(unix * 1000).toISOString().replace('.000Z', 'Z');

/**
 * Runs the workflow loop: Init Window Queue, then Next Window, Fetch, Normalize,
 * the routing IF, and the Wait node. fetchStatement(window) returns the API body.
 */
const runWorkflow = (initItems, fetchStatement) => {
  const initOutputs = runCode(codeById.init, { items: initItems.map((json) => ({ json })) });
  const normalizeOutputs = [];
  const nextOutputs = [];
  const fetched = [];
  const upserts = [];
  const nodes = {
    'Init Window Queue': initOutputs,
    'Normalize Monobank Statement': normalizeOutputs,
    'Next Window': nextOutputs,
  };
  for (let runIndex = 0; runIndex < 10_000; runIndex += 1) {
    const [next] = runCode(codeById.next, { runIndex, nodes });
    nextOutputs[runIndex] = next;
    if (!next.json.has_window) return { fetched, upserts, normalizeOutputs, finished: true };
    const window = next.json;
    fetched.push({ from_unix: window.from_unix, to_unix: window.to_unix });
    const body = fetchStatement(window);
    const [normalized] = runCode(codeById.normalize, { json: { body }, runIndex, nodes });
    normalizeOutputs[runIndex] = normalized;
    if (normalized.json.hit_500_cap === false) upserts.push(normalized.json);
  }
  throw new Error('workflow loop did not finish');
};

test('Init Window Queue builds queue items with numeric bounds', () => {
  const [out] = runCode(codeById.init, {
    items: [{ json: accountRow({ from_unix: '10', to_unix: '20', extra: 'x' }) }],
  });
  assert.deepEqual(out.json.queue, [
    {
      account_id: 1,
      external_id: 'ext-1',
      currency: 'UAH',
      from_unix: 10,
      to_unix: 20,
      period_start: '1970-01-01T00:16:40Z',
      period_end: '1970-01-01T00:33:20Z',
    },
  ]);
});

test('Init Window Queue ignores items without account_id', () => {
  const [empty] = runCode(codeById.init, { items: [{ json: {} }] });
  assert.deepEqual(empty.json.queue, []);
  const [mixed] = runCode(codeById.init, {
    items: [{ json: {} }, { json: accountRow() }, { json: { account_id: null } }],
  });
  assert.equal(mixed.json.queue.length, 1);
  assert.equal(mixed.json.queue[0].account_id, 1);
});

test('Next Window returns no window for an empty queue', () => {
  const nodes = { 'Init Window Queue': [{ json: { queue: [] } }] };
  const [out] = runCode(codeById.next, { nodes });
  assert.equal(out.json.has_window, false);
  assert.deepEqual(out.json.queue, []);
});

test('Capped window splits into [from, mid] and [mid, to] after the existing queue', () => {
  const parent = accountRow({ from_unix: 1000, to_unix: 2001 });
  const other = accountRow({ account_id: 2, external_id: 'ext-2', from_unix: 5, to_unix: 9 });
  const items = Array.from({ length: 500 }, (_, i) => statementItem(i, 1500));
  const nodes = {
    'Next Window': [{ json: { ...parent, has_window: true, queue: [other] } }],
  };
  const [out] = runCode(codeById.normalize, { json: { body: items }, runIndex: 0, nodes });
  assert.equal(out.json.hit_500_cap, true);
  const mid = Math.floor((1000 + 2001) / 2);
  const queue = out.json.queue;
  assert.equal(queue.length, 3);
  assert.deepEqual(queue[0], other);
  assert.equal(queue[1].from_unix, 1000);
  assert.equal(queue[1].to_unix, mid);
  assert.equal(queue[1].period_start, iso(1000));
  assert.equal(queue[1].period_end, iso(mid));
  assert.equal(queue[2].from_unix, mid);
  assert.equal(queue[2].to_unix, 2001);
  assert.equal(queue[2].period_start, iso(mid));
  assert.equal(queue[2].period_end, iso(2001));
  assert.equal(queue[1].account_id, 1);
  assert.equal(queue[2].external_id, 'ext-1');
});

test('Capped window of one second or less throws', () => {
  const items = Array.from({ length: 500 }, (_, i) => statementItem(i, 1000));
  for (const to_unix of [1001, 1000]) {
    const nodes = {
      'Next Window': [{ json: { ...accountRow({ from_unix: 1000, to_unix }), has_window: true, queue: [] } }],
    };
    assert.throws(
      () => runCode(codeById.normalize, { json: { body: items }, runIndex: 0, nodes }),
      /one-second window/,
    );
  }
});

test('A response below the cap does not split and keeps the queue', () => {
  const items = Array.from({ length: 499 }, (_, i) => statementItem(i, 1500));
  const queued = accountRow({ account_id: 2 });
  const nodes = {
    'Next Window': [{ json: { ...accountRow(), has_window: true, queue: [queued] } }],
  };
  const [out] = runCode(codeById.normalize, { json: { body: items }, runIndex: 0, nodes });
  assert.equal(out.json.hit_500_cap, false);
  assert.equal(out.json.row_count, 499);
  assert.deepEqual(out.json.queue, [queued]);
});

test('Normalize rejects a non-array body', () => {
  const nodes = { 'Next Window': [{ json: { ...accountRow(), has_window: true, queue: [] } }] };
  assert.throws(
    () => runCode(codeById.normalize, { json: { body: { error: 'x' } }, runIndex: 0, nodes }),
    /Expected a Monobank statement array/,
  );
});

test('Routing IF sends capped windows away from the upsert and empty complete windows to it', () => {
  const conditions = JSON.parse(
    jq('.nodes[] | select(.id == "wf1-has-rows") | .parameters.conditions.conditions'),
  );
  assert.equal(conditions.length, 1);
  assert.equal(conditions[0].leftValue, '={{ $json.hit_500_cap }}');
  assert.equal(conditions[0].operator.type, 'boolean');
  assert.equal(conditions[0].operator.operation, 'false');

  const connections = JSON.parse(jq('.connections'));
  const ifName = jq('.nodes[] | select(.id == "wf1-has-rows") | .name').trim();
  const [onTrue, onFalse] = connections[ifName].main;
  assert.deepEqual(onTrue.map((c) => c.node), ['Atomic Upsert']);
  assert.deepEqual(onFalse.map((c) => c.node), ['Wait 61 Seconds']);
});

test('Split windows lose no transaction across the shared mid second', () => {
  const total = 1200;
  const from = 10_000;
  const to = 10_000 + 1000;
  const mid = Math.floor((from + to) / 2);
  const transactions = Array.from({ length: total }, (_, i) => statementItem(i, from + Math.floor((i * (to - from)) / total)));
  transactions[500].time = mid;
  transactions[501].time = mid;
  transactions[502].time = mid;
  const api = ({ from_unix, to_unix }) =>
    transactions.filter((t) => t.time >= from_unix && t.time <= to_unix).slice(-500);

  const result = runWorkflow([accountRow({ from_unix: from, to_unix: to })], api);
  assert.equal(result.finished, true);
  assert.deepEqual(result.fetched[0], { from_unix: from, to_unix: to });
  assert.deepEqual(result.fetched[1], { from_unix: from, to_unix: mid });
  const seen = new Set();
  for (const upsert of result.upserts) {
    for (const row of JSON.parse(upsert.rows_json)) seen.add(row.external_id);
  }
  assert.equal(seen.size, total);
  for (const upsert of result.upserts) {
    assert.ok(upsert.hit_500_cap === false);
  }
});

test('Nested splits cover every transaction', () => {
  const total = 2300;
  const from = 0;
  const to = 4000;
  const transactions = Array.from({ length: total }, (_, i) => statementItem(i, Math.floor((i * to) / total)));
  const api = ({ from_unix, to_unix }) =>
    transactions.filter((t) => t.time >= from_unix && t.time <= to_unix).slice(-500);
  const result = runWorkflow([accountRow({ from_unix: from, to_unix: to })], api);
  const seen = new Set();
  for (const upsert of result.upserts) {
    for (const row of JSON.parse(upsert.rows_json)) seen.add(row.external_id);
  }
  assert.equal(seen.size, total);
  const covered = result.upserts.map((u) => [u.period_start, u.period_end]);
  assert.ok(covered.length >= 5);
});

test('A capped one-second window fails the whole run and records no upsert', () => {
  const api = () => Array.from({ length: 500 }, (_, i) => statementItem(i, 100));
  assert.throws(() => runWorkflow([accountRow({ from_unix: 100, to_unix: 103 })], api), /one-second window/);
});

test('The queue continues after more than four empty windows and reaches older data', () => {
  const windows = Array.from({ length: 12 }, (_, i) =>
    accountRow({ from_unix: 100_000 - (i + 1) * 1000, to_unix: 100_000 - i * 1000 }),
  );
  const oldest = windows[windows.length - 1];
  const api = ({ from_unix }) => (from_unix === oldest.from_unix ? [statementItem('old', from_unix + 5)] : []);
  const result = runWorkflow(windows, api);
  assert.equal(result.fetched.length, 12);
  assert.equal(result.upserts.length, 12);
  assert.equal(result.upserts.filter((u) => u.row_count === 0).length, 11);
  assert.equal(result.upserts[11].row_count, 1);
});

test('Empty complete windows are routed to the upsert with an empty row list', () => {
  const result = runWorkflow([accountRow()], () => []);
  assert.equal(result.upserts.length, 1);
  assert.equal(result.upserts[0].rows_json, '[]');
  assert.equal(result.upserts[0].period_start, '1970-01-01T00:16:40Z');
  assert.equal(result.upserts[0].period_end, '1970-01-01T00:33:20Z');
});

test('Zero-amount items are dropped from the rows', () => {
  const body = [statementItem(1, 1500), { ...statementItem(2, 1500), amount: 0 }];
  const nodes = { 'Next Window': [{ json: { ...accountRow(), has_window: true, queue: [] } }] };
  const [out] = runCode(codeById.normalize, { json: { body }, runIndex: 0, nodes });
  assert.equal(out.json.row_count, 1);
  assert.equal(out.json.dropped_zero, 1);
});
