import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { test } from 'node:test';

const workflowPath = new URL('../../../services/apps/n8n/workflows/finance/wf5-firefly-sync.json', import.meta.url);

const loadWorkflow = () => {
  assert.ok(existsSync(workflowPath), 'Firefly sync workflow is missing');
  return JSON.parse(readFileSync(workflowPath, 'utf8'));
};

const runCodeNode = (name, items, nodes = {}) => {
  const workflow = loadWorkflow();
  const node = workflow.nodes.find((candidate) => candidate.name === name);
  assert.ok(node?.parameters?.jsCode, `Code node ${name} is missing`);
  const $ = (nodeName) => {
    if (!Object.hasOwn(nodes, nodeName)) {
      throw new Error(`Node ${nodeName} did not run`);
    }
    return { all: () => nodes[nodeName].map((json) => ({ json })) };
  };
  return new Function('$input', '$', node.parameters.jsCode)({ all: () => items.map((json) => ({ json })) }, $);
};

const reservation = (overrides = {}) => ({
  transaction_id: '1',
  target_id: '2',
  token: 'not-a-uuid',
  stable_key: 'stable-1',
  provider: 'firefly',
  instance_id: 'firefly-iii',
  remote_account_id: '42',
  transaction_revision: '1',
  account_revision: '1',
  target_revision: '1',
  ...overrides,
});

test('the workflow remains inactive and has no HTTP update or delete request', () => {
  const workflow = loadWorkflow();
  assert.equal(workflow.active, false);
  for (const node of workflow.nodes.filter((candidate) => candidate.type === 'n8n-nodes-base.httpRequest')) {
    assert.ok(['GET', 'POST'].includes(node.parameters.method || 'GET'));
    assert.notEqual(node.retryOnFail, true);
    assert.match(node.parameters.url, /^http:\/\/firefly-iii\.default\.svc\.cluster\.local:8080\/api\/v1\//);
  }
});

test('the workflow searches Firefly with the stable external ID and a small limit', () => {
  const workflow = loadWorkflow();
  const search = workflow.nodes.find((candidate) => candidate.name === 'Search Firefly Transaction');
  const parameters = search.parameters.queryParameters.parameters;
  const query = parameters.find((parameter) => parameter.name === 'query');
  assert.match(query.value, /external_id_is/);
  assert.equal(parameters.find((parameter) => parameter.name === 'limit').value, '2');
  assert.equal(search.retryOnFail, undefined);
  const normalize = workflow.nodes.find((candidate) => candidate.name === 'Normalize Search Result');
  assert.match(normalize.parameters.jsCode, /body\.meta/);
  assert.match(normalize.parameters.jsCode, /Number\.isInteger/);
  assert.match(normalize.parameters.jsCode, /Prepare Firefly Transaction/);
});

test('the workflow reserves, searches, dispatches, and acknowledges in order', () => {
  const workflow = loadWorkflow();
  const names = workflow.nodes.map((node) => node.name);
  assert.ok(names.indexOf('Acquire Delivery Reservation') < names.indexOf('Search Firefly Transaction'));
  assert.ok(names.indexOf('Search Firefly Transaction') < names.indexOf('Dispatch Delivery'));
  assert.ok(names.indexOf('Dispatch Delivery') < names.indexOf('Create Firefly Transaction'));
  assert.ok(names.indexOf('Create Firefly Transaction') < names.indexOf('Acknowledge Delivery'));
  const acquire = workflow.nodes.find((candidate) => candidate.name === 'Acquire Delivery Reservation');
  assert.match(acquire.parameters.query, /delivery_acquire/);
  assert.doesNotMatch(acquire.parameters.query, /JOIN transaction_actual_sync/);
  const read = workflow.nodes.find((candidate) => candidate.name === 'Read Reserved Delivery');
  assert.match(read.parameters.query, /JOIN transaction_actual_sync/);
  assert.match(read.parameters.query, /transaction_date::text/);
  assert.equal(workflow.connections['Acquire Delivery Reservation'].main[0][0].node, 'Read Reserved Delivery');
  assert.equal(workflow.connections['Read Reserved Delivery'].main[0][0].node, 'Prepare Firefly Transaction');
  const dispatch = workflow.nodes.find((candidate) => candidate.name === 'Dispatch Delivery');
  assert.match(dispatch.parameters.query, /delivery_dispatch/);
  const ack = workflow.nodes.find((candidate) => candidate.name === 'Acknowledge Delivery');
  assert.match(ack.parameters.query, /delivery_ack/);
  assert.equal(workflow.nodes.filter((node) => node.type === 'n8n-nodes-base.merge').length, 0);
  assert.ok(!Object.hasOwn(workflow.connections, 'error'));
});

test('the workflow uses one delivery table and the shared callables', () => {
  const workflow = loadWorkflow();
  const sql = workflow.nodes
    .filter((node) => node.type === 'n8n-nodes-base.postgres')
    .map((node) => node.parameters.query)
    .join('\n');
  assert.match(sql, /delivery_acquire/);
  assert.match(sql, /delivery_dispatch/);
  assert.match(sql, /delivery_ack/);
  assert.match(sql, /delivery_release/);
  assert.match(sql, /delivery_review_record/);
  assert.doesNotMatch(sql, /delivery_claim/);
  assert.doesNotMatch(sql, /delivery_review\b(?!_record)/);
  assert.match(sql, /transaction_actual_sync/);
});

test('the workflow releases only reserved rows and never reclaims a dispatched row', () => {
  const workflow = loadWorkflow();
  const stale = workflow.nodes.find((candidate) => candidate.name === 'Release Stale Reservations');
  assert.match(stale.parameters.query, /status = 'reserved'/);
  assert.match(stale.parameters.query, /delivery_release/);
  assert.doesNotMatch(stale.parameters.query, /dispatched/);
  const release = workflow.nodes.find((candidate) => candidate.name === 'Release Reservation');
  assert.match(release.parameters.query, /delivery_release/);
});

test('the workflow records a review for preparation, ambiguity, and failed writes', () => {
  const workflow = loadWorkflow();
  const review = workflow.nodes.find((candidate) => candidate.name === 'Record Delivery Review');
  assert.match(review.parameters.query, /delivery_review_record\(\$1::bigint, \$2::int, \$3::uuid, \$4::text\)/);
  assert.equal(workflow.connections['If Preparation Failed'].main[0][0].node, 'Record Delivery Review');
  assert.equal(workflow.connections['If Search Ambiguous'].main[0][0].node, 'Prepare Ambiguous Review');
  assert.equal(workflow.connections['Prepare Ambiguous Review'].main[0][0].node, 'Record Delivery Review');
  assert.equal(workflow.connections['If Delivery Can Be Acknowledged'].main[1][0].node, 'Record Delivery Review');
  const ambiguous = workflow.nodes.find((candidate) => candidate.name === 'Prepare Ambiguous Review');
  assert.match(ambiguous.parameters.jsCode, /ambiguous_match/);
  const normalize = workflow.nodes.find((candidate) => candidate.name === 'Normalize Search Result');
  assert.match(normalize.parameters.jsCode, /outcome: 'retry'/);
  assert.equal(workflow.connections['If Search Retry'].main[0][0].node, 'Release Reservation');
  assert.equal(workflow.nodes.some((node) => node.type === 'n8n-nodes-base.stop'), false);
});

test('the workflow uses Firefly JSON:API response paths', () => {
  const workflow = loadWorkflow();
  const validate = workflow.nodes.find((candidate) => candidate.name === 'Validate Firefly Response');
  assert.match(validate.parameters.jsCode, /data\.id/);
  assert.match(validate.parameters.jsCode, /attributes/);
  assert.match(validate.parameters.jsCode, /If Transaction Must Be Created/);
  const ack = workflow.nodes.find((candidate) => candidate.name === 'Acknowledge Delivery');
  assert.match(ack.parameters.options.queryReplacement, /\$json\.group_id/);
  const select = workflow.nodes.find((candidate) => candidate.name === 'Select Pending Firefly Transactions');
  assert.doesNotMatch(select.parameters.query, /currency IN/);
  assert.doesNotMatch(select.parameters.query, /description/);
  assert.doesNotMatch(select.parameters.query, /amount_minor/);
  assert.doesNotMatch(select.parameters.query, /pending IS NOT TRUE/);
});

test('a withdrawal uses the mapped asset account and preserves the stable external ID', () => {
  const [result] = runCodeNode('Prepare Firefly Transaction', [reservation({
    transaction_date: '2026-01-15',
    amount_minor: '-4550',
    currency: 'UAH',
    description: 'Groceries',
    payee: 'Market',
    pending: false,
  })]);
  assert.deepEqual(result.json.payload.transactions, [{
    type: 'withdrawal',
    date: '2026-01-15',
    amount: '45.50',
    description: 'Groceries',
    currency_code: 'UAH',
    source_id: '42',
    destination_name: 'Market',
    external_id: 'stable-1',
  }]);
  assert.equal(result.json.payload.apply_rules, true);
});

test('unsupported currency cannot produce a Firefly payload', () => {
  const [result] = runCodeNode('Prepare Firefly Transaction', [reservation({
    transaction_id: '4',
    stable_key: 'stable-3',
    transaction_date: '2026-01-16',
    amount_minor: '1',
    currency: 'XXX',
    description: 'Test',
  })]);
  assert.equal(result.json.outcome, 'failed');
  assert.equal(result.json.reason, 'unsupported_currency');
  assert.equal(result.json.payload, undefined);
});

test('a deposit uses the mapped asset account as its destination', () => {
  const [result] = runCodeNode('Prepare Firefly Transaction', [reservation({
    transaction_id: '3',
    stable_key: 'stable-2',
    transaction_date: '2026-01-16',
    amount_minor: '125',
    currency: 'UAH',
    description: 'Refund',
    payee: 'Market',
    pending: null,
  })]);
  assert.deepEqual(result.json.payload.transactions, [{
    type: 'deposit',
    date: '2026-01-16',
    amount: '1.25',
    description: 'Refund',
    currency_code: 'UAH',
    source_name: 'Market',
    destination_id: '42',
    external_id: 'stable-2',
  }]);
});

test('the workflow selects up to 1000 rows per batch and chains up to 10 batches asynchronously', () => {
  const workflow = loadWorkflow();
  const select = workflow.nodes.find((candidate) => candidate.name === 'Select Pending Firefly Transactions');
  assert.match(select.parameters.query, /LIMIT 1000;/);

  const subTrigger = workflow.nodes.find((candidate) => candidate.name === 'When Executed by Another Workflow');
  assert.equal(subTrigger?.type, 'n8n-nodes-base.executeWorkflowTrigger');
  assert.equal(workflow.connections['When Executed by Another Workflow'].main[0][0].node, 'Release Stale Reservations');

  const nextBatch = workflow.nodes.find((candidate) => candidate.name === 'Continue Next Batch');
  assert.equal(nextBatch?.type, 'n8n-nodes-base.executeWorkflow');
  assert.equal(nextBatch.parameters.workflowId.value, 'finance-wf5-firefly-sync');
  assert.equal(nextBatch.parameters.options.waitForSubWorkflow, false);

  assert.equal(workflow.connections['Acknowledge Delivery'].main[0][0].node, 'Check Next Batch');
  assert.equal(workflow.connections['Check Next Batch'].main[0][0].node, 'Continue Next Batch');

  const fullBatch = Array.from({ length: 1000 }, (_, i) => ({ transaction_id: String(i + 1) }));
  const partialBatch = Array.from({ length: 999 }, (_, i) => ({ transaction_id: String(i + 1) }));

  const firstContinue = runCodeNode('Check Next Batch', [{ acknowledged: true }], {
    'Select Pending Firefly Transactions': fullBatch,
  });
  assert.deepEqual(firstContinue, [{ json: { batch_index: 2 } }]);

  const chainedContinue = runCodeNode('Check Next Batch', [{ acknowledged: true }], {
    'When Executed by Another Workflow': [{ batch_index: 9 }],
    'Select Pending Firefly Transactions': fullBatch,
  });
  assert.deepEqual(chainedContinue, [{ json: { batch_index: 10 } }]);

  const atLimit = runCodeNode('Check Next Batch', [{ acknowledged: true }], {
    'When Executed by Another Workflow': [{ batch_index: 10 }],
    'Select Pending Firefly Transactions': fullBatch,
  });
  assert.deepEqual(atLimit, []);

  const shortBatch = runCodeNode('Check Next Batch', [{ acknowledged: true }], {
    'Select Pending Firefly Transactions': partialBatch,
  });
  assert.deepEqual(shortBatch, []);

  const noProgress = runCodeNode('Check Next Batch', [{ error: 'failed' }], {
    'Select Pending Firefly Transactions': fullBatch,
  });
  assert.deepEqual(noProgress, []);
});
