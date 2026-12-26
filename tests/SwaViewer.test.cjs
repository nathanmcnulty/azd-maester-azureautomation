'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const { spawnSync } = require('node:child_process');
const prototype = require('../viewer/vendor/Azd.MaesterSwaPrototype/prepare.cjs');
const { prepareAutomationSwaViewer } = require('../scripts/Prepare-AutomationSwaViewer.cjs');
const { reviewAutomationSwaLifecycle } = require('../scripts/Review-AutomationSwaLifecycle.cjs');

function fixture(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'automation-swa-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const expectedTarget = {
    tenantId: '11111111-1111-1111-1111-111111111111',
    siteResourceId: '/subscriptions/22222222-2222-2222-2222-222222222222/resourceGroups/fixture/providers/Microsoft.Web/staticSites/fixture',
    environmentName: 'fixture'
  };
  const projectionBytes = prototype.jsonBytes({
    schemaVersion: '1.0', tenantId: expectedTarget.tenantId, environmentId: 'fixture', runId: 'run-1', generation: 1,
    title: 'Synthetic report', sections: [{ heading: 'Results', rows: ['<b>Literal report data</b>'] }]
  });
  const approvalBytes = prototype.jsonBytes({
    schemaVersion: '1.0',
    target: {
      tenantId: expectedTarget.tenantId, siteResourceId: expectedTarget.siteResourceId,
      environment: 'production', solutionEnvironmentId: expectedTarget.environmentName,
      applicationClientId: '44444444-4444-4444-4444-444444444444',
      federatedIdentityClientId: '55555555-5555-5555-5555-555555555555'
    },
    sourceHashes: prototype.sourceHashes(),
    configSha256: prototype.sha256(prototype.jsonBytes(prototype.configFor(expectedTarget.tenantId))),
    policySha256: prototype.sha256(prototype.jsonBytes({
      tenantId: expectedTarget.tenantId, appRole: 'Report.Reader', siteRole: 'report_reader'
    })),
    projection: { byteLength: projectionBytes.length, sha256: prototype.sha256(projectionBytes), runId: 'run-1', generation: 1 },
    previous: { generation: 0, artifactSha256: null }
  });
  return { expectedTarget, approvalBytes, projectionBytes,
    approvalSha256: prototype.sha256(approvalBytes), outputDirectory: path.join(root, 'artifact') };
}

test('runs the SWA tools with the repository Node.js LTS major', () => {
  const major = fs.readFileSync(path.join(__dirname, '../.nvmrc'), 'utf8').trim();
  assert.equal(process.versions.node.split('.')[0], major);
  assert.ok(process.release.lts);
});

test('preparer CLI binds the approval bytes and preserves the frozen API manifest', t => {
  const values = fixture(t);
  const { tenantId, siteResourceId, environmentName } = values.expectedTarget;
  const root = path.dirname(values.outputDirectory);
  const approval = path.join(root, 'approval.json');
  const projection = path.join(root, 'projection.json');
  fs.writeFileSync(approval, values.approvalBytes);
  fs.writeFileSync(projection, values.projectionBytes);
  const run = () => spawnSync(process.execPath, [
    path.join(__dirname, '../scripts/Prepare-AutomationSwaViewer.cjs'),
    tenantId, siteResourceId, environmentName, values.approvalSha256,
    approval, projection, values.outputDirectory
  ], { encoding: 'utf8' });

  fs.appendFileSync(approval, ' ');
  const refused = run();
  assert.notEqual(refused.status, 0);
  assert.match(refused.stderr, /reviewed hash/);
  assert.equal(fs.existsSync(values.outputDirectory), false);

  fs.writeFileSync(approval, values.approvalBytes);
  const prepared = run();
  assert.equal(prepared.status, 0, prepared.stderr);
  const { manifestSha256 } = JSON.parse(prepared.stdout);
  assert.equal(prototype.verifyBundle(values.outputDirectory, manifestSha256).state, 'prepared-not-published');
  assert.deepEqual(
    fs.readFileSync(path.join(values.outputDirectory, 'api/package.json')),
    fs.readFileSync(path.join(__dirname, '../viewer/vendor/Azd.MaesterSwaPrototype/api/package.json'))
  );
});

test('prepares and verifies a fixed-role artifact for the selected Automation target', t => {
  const values = fixture(t);
  const result = prepareAutomationSwaViewer(values);
  const descriptor = prototype.verifyBundle(values.outputDirectory, result.manifestSha256);
  assert.equal(descriptor.state, 'prepared-not-published');
  const html = fs.readFileSync(path.join(values.outputDirectory, 'app/index.html'), 'utf8');
  assert.match(html, /&lt;b&gt;Literal report data&lt;\/b&gt;/);
  assert.doesNotMatch(html, /<b>Literal report data<\/b>/);
  assert.throws(() => prepareAutomationSwaViewer(values), /EEXIST/);
});

test('rejects modified approval bytes and a mismatched selected site before creating files', t => {
  const values = fixture(t);
  assert.throws(() => prepareAutomationSwaViewer({
    ...values, approvalBytes: Buffer.concat([values.approvalBytes, Buffer.from(' ')])
  }), /reviewed hash/);
  assert.throws(() => prepareAutomationSwaViewer({
    ...values, expectedTarget: { ...values.expectedTarget, siteResourceId: values.expectedTarget.siteResourceId + 'other' }
  }), /selected Automation target/);
  assert.equal(fs.existsSync(values.outputDirectory), false);
});

test('rejects report-supplied configuration even when the input hash was captured', t => {
  const values = fixture(t);
  const projection = JSON.parse(values.projectionBytes);
  projection.config = { rolesSource: '/other' };
  values.projectionBytes = prototype.jsonBytes(projection);
  const approval = JSON.parse(values.approvalBytes);
  approval.projection.sha256 = prototype.sha256(values.projectionBytes);
  approval.projection.byteLength = values.projectionBytes.length;
  values.approvalBytes = prototype.jsonBytes(approval);
  values.approvalSha256 = prototype.sha256(values.approvalBytes);
  assert.throws(() => prepareAutomationSwaViewer(values), /preparation contract rejected/);
  assert.equal(fs.existsSync(values.outputDirectory), false);
});

const originalRevision = '66666666-6666-6666-6666-666666666666';
const replacementRevision = '77777777-7777-7777-7777-777777777777';
const ownedAssignment = '88888888-8888-8888-8888-888888888888';
const sharedAssignment = '99999999-9999-9999-9999-999999999999';

function lifecycle(t) {
  const values = fixture(t);
  const target = JSON.parse(values.approvalBytes).target;
  const before = {
    schemaVersion: '1.0', target, siteOwnership: 'created', authorizationSha256: 'a'.repeat(64),
    credentialRevision: originalRevision, credentialReadback: null,
    deployment: { id: 'deployment-2', ownership: 'created', artifactSha256: 'b'.repeat(64), generation: 2 },
    readerAssignments: [
      { id: ownedAssignment, principalId: 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', ownership: 'created' },
      { id: sharedAssignment, principalId: 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', ownership: 'adopted' },
    ],
  };
  function inputs(action, after, extra = {}) {
    const beforeBytes = prototype.jsonBytes(before);
    const approvalBytes = prototype.jsonBytes({
      schemaVersion: '1.0', target, beforeSha256: prototype.sha256(beforeBytes), action,
    });
    return { expectedTarget: values.expectedTarget, beforeBytes, approvalBytes,
      approvalSha256: prototype.sha256(approvalBytes),
      afterBytes: after === undefined ? undefined : prototype.jsonBytes(after), ...extra };
  }
  return { before, inputs, values };
}

test('revokes only the reviewed owned reader and preserves unrelated assignments', t => {
  const { before, inputs } = lifecycle(t);
  const action = { type: 'revoke-reader-assignment', assignmentId: ownedAssignment };
  assert.equal(reviewAutomationSwaLifecycle(inputs(action)).state, 'planned-not-executed');
  const after = { ...before, readerAssignments: before.readerAssignments.slice(1) };
  assert.equal(reviewAutomationSwaLifecycle(inputs(action, after)).state, 'supplied-readback-matched');
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, before)), /unrelated state/);
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, { ...after, readerAssignments: [] })), /unrelated state/);
  assert.throws(() => reviewAutomationSwaLifecycle(inputs({ ...action, assignmentId: sharedAssignment })), /exact owned/);
  assert.throws(() => reviewAutomationSwaLifecycle(inputs({ ...action, assignmentId: replacementRevision })), /exact owned/);
});

test('checks role absence and rejects overage, malformed claims and header-only roles in the packaged callback', async t => {
  const values = fixture(t);
  prepareAutomationSwaViewer(values);
  const callback = require(path.join(values.outputDirectory, 'api/GetRoles/index.cjs'));
  const claims = [
    { typ: 'tid', val: values.expectedTarget.tenantId },
    { typ: 'oid', val: ownedAssignment },
  ];
  async function roles(claims, request = {}) {
    const context = {};
    await callback(context, {
      method: 'POST', body: { identityProvider: 'aad', userId: 'fixture-user', claims },
      headers: { 'x-ms-client-principal': 'fixture-ignored-header' }, ...request,
    });
    assert.equal(context.res.headers['Cache-Control'], 'no-store');
    return context.res.body.roles;
  }
  const reader = { typ: 'roles', val: 'Report.Reader' };
  assert.deepEqual(await roles([...claims, reader]), ['report_reader']);
  assert.deepEqual(await roles(claims), []);
  assert.deepEqual(await roles([...claims, reader, { typ: 'hasgroups', val: 'true' }]), []);
  assert.deepEqual(await roles([...claims, reader, { typ: 'tid', val: values.expectedTarget.tenantId }]), []);
  assert.deepEqual(await roles([{ typ: 'tid', val: replacementRevision }, claims[1], reader]), []);
  assert.deepEqual(await roles([...claims, reader], { method: 'GET' }), []);
  assert.deepEqual(await roles([], { body: { userRoles: ['Report.Reader'] } }), []);
});

test('fails closed for stale, unreviewed, malformed and foreign lifecycle evidence', t => {
  const { before, inputs } = lifecycle(t);
  const action = { type: 'revoke-reader-assignment', assignmentId: ownedAssignment };
  const approved = inputs(action);
  assert.throws(() => reviewAutomationSwaLifecycle({ ...approved, approvalSha256: '0'.repeat(64) }), /reviewed hash/);
  assert.throws(() => reviewAutomationSwaLifecycle({ ...approved, beforeBytes: prototype.jsonBytes({
    ...before, deployment: { ...before.deployment, id: 'changed-deployment' },
  }) }), /changed after approval/);
  assert.throws(() => reviewAutomationSwaLifecycle({ ...approved, expectedTarget: {
    ...approved.expectedTarget, environmentName: 'another-environment',
  } }), /selected Automation target/);
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, { ...before, target: {
    ...before.target, tenantId: originalRevision,
  } })), /observation or target/);
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, { ...before, deploymentToken: 'untrusted-field' })),
    /observation or target/);
  before.readerAssignments.push({ ...before.readerAssignments[0] });
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action)), /ambiguous Report.Reader/);
});

test('requires an owned site and both credential readbacks without changing deployment or access', t => {
  const { before, inputs } = lifecycle(t);
  const action = { type: 'reset-publisher-credential', replacementRevision };
  const after = { ...before, credentialRevision: replacementRevision,
    credentialReadback: { acceptedRevision: replacementRevision, rejectedRevision: originalRevision } };
  assert.equal(reviewAutomationSwaLifecycle(inputs(action)).state, 'planned-not-executed');
  assert.equal(reviewAutomationSwaLifecycle(inputs(action, after)).state, 'supplied-readback-matched');
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, { ...after, credentialReadback: null })),
    /unrelated state/);
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, { ...after, authorizationSha256: 'd'.repeat(64) })),
    /unrelated state/);
  assert.throws(() => reviewAutomationSwaLifecycle(inputs({ ...action, replacementRevision: originalRevision })),
    /distinct reviewed/);
  before.siteOwnership = 'adopted';
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action)), /requires an owned site/);
});

test('restores only an exact verified predecessor and requires a new acknowledged deployment', t => {
  const { before, inputs, values } = lifecycle(t);
  const retained = prepareAutomationSwaViewer(values);
  const currentDirectory = values.outputDirectory + '-current';
  const approval = JSON.parse(values.approvalBytes);
  const projection = { ...JSON.parse(values.projectionBytes), generation: 2, runId: 'run-2' };
  const projectionBytes = prototype.jsonBytes(projection);
  approval.previous = { generation: 1, artifactSha256: retained.manifestSha256 };
  approval.projection = { generation: 2, runId: 'run-2', byteLength: projectionBytes.length,
    sha256: prototype.sha256(projectionBytes) };
  const approvalBytes = prototype.jsonBytes(approval);
  const current = prepareAutomationSwaViewer({ ...values, projectionBytes, approvalBytes,
    approvalSha256: prototype.sha256(approvalBytes), outputDirectory: currentDirectory });
  before.deployment.artifactSha256 = current.manifestSha256;
  const extra = { currentDirectory, retainedDirectory: values.outputDirectory };
  const action = { type: 'restore-owned-deployment', retainedArtifactSha256: retained.manifestSha256 };
  const after = { ...before, deployment: { ...before.deployment,
    id: 'deployment-3', artifactSha256: retained.manifestSha256, generation: 1 } };
  assert.equal(reviewAutomationSwaLifecycle(inputs(action, after, extra)).state, 'supplied-readback-matched');
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, { ...after, deployment: {
    ...after.deployment, id: before.deployment.id,
  } }, extra)), /newly acknowledged/);
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, { ...after, deployment: {
    ...after.deployment, artifactSha256: 'e'.repeat(64),
  } }, extra)), /unrelated state/);
  before.deployment.ownership = 'adopted';
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, undefined, extra)), /owned current/);
  before.deployment.ownership = 'created';
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, undefined, { ...extra,
    retainedDirectory: currentDirectory,
  })), /preparation contract rejected/);
  const changedDirectory = values.outputDirectory + '-changed-auth';
  const changed = prototype.prepareBundle(values.projectionBytes, JSON.parse(values.approvalBytes));
  const descriptor = JSON.parse(changed.manifestBytes);
  const changedConfig = Buffer.from('{"routes":[]}\n');
  const configPath = 'app/staticwebapp.config.json';
  changed.files[configPath] = changedConfig;
  Object.assign(descriptor.files.find(file => file.path === configPath), {
    byteLength: changedConfig.length, sha256: prototype.sha256(changedConfig),
  });
  changed.manifestBytes = prototype.jsonBytes(descriptor);
  changed.manifestSha256 = prototype.sha256(changed.manifestBytes);
  prototype.writeBundle(changedDirectory, changed);
  approval.previous.artifactSha256 = changed.manifestSha256;
  const changedCurrentDirectory = currentDirectory + '-with-changed-predecessor';
  const changedApproval = prototype.jsonBytes(approval);
  const changedCurrent = prepareAutomationSwaViewer({ ...values, projectionBytes, approvalBytes: changedApproval,
    approvalSha256: prototype.sha256(changedApproval), outputDirectory: changedCurrentDirectory });
  before.deployment.artifactSha256 = changedCurrent.manifestSha256;
  assert.throws(() => reviewAutomationSwaLifecycle(inputs({
    ...action, retainedArtifactSha256: changed.manifestSha256,
  }, undefined, { currentDirectory: changedCurrentDirectory, retainedDirectory: changedDirectory })),
  /cannot change the fixed SWA auth/);
  before.deployment.artifactSha256 = current.manifestSha256;

  fs.appendFileSync(path.join(values.outputDirectory, 'app/index.html'), 'tampered');
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, undefined, extra)), /preparation contract rejected/);
});

test('cleanup requires an owned disposable site and verifies absence while preserving reader assignments', t => {
  const { before, inputs } = lifecycle(t);
  const action = { type: 'remove-owned-disposable-site' };
  const after = { ...before, siteOwnership: 'absent', authorizationSha256: null,
    deployment: null, credentialRevision: null, credentialReadback: null };
  assert.equal(reviewAutomationSwaLifecycle(inputs(action, after)).state, 'supplied-readback-matched');
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action, { ...after, readerAssignments: [] })), /unrelated state/);
  before.deployment.ownership = 'adopted';
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action)), /no adopted deployment/);
  before.deployment.ownership = 'created';
  before.siteOwnership = 'adopted';
  assert.throws(() => reviewAutomationSwaLifecycle(inputs(action)), /owned site/);
});

test('the actual lifecycle CLI verifies exact source inputs and produces only an offline receipt', t => {
  const { before, inputs, values } = lifecycle(t);
  const action = { type: 'revoke-reader-assignment', assignmentId: ownedAssignment };
  const args = inputs(action, { ...before, readerAssignments: before.readerAssignments.slice(1) });
  const root = path.dirname(values.outputDirectory);
  function write(name, bytes) {
    const filename = path.join(root, name);
    fs.writeFileSync(filename, bytes);
    return filename;
  }
  const approval = write('approval.json', args.approvalBytes);
  const prior = write('before.json', args.beforeBytes);
  const after = write('after.json', args.afterBytes);
  const { tenantId, siteResourceId, environmentName } = args.expectedTarget;
  const entrypoint = path.join(__dirname, '../scripts/Review-AutomationSwaLifecycle.cjs');
  const params = [entrypoint, tenantId, siteResourceId, environmentName, args.approvalSha256, approval, prior, after];
  const success = spawnSync(process.execPath, params, { encoding: 'utf8' });
  assert.equal(success.status, 0, success.stderr);
  assert.deepEqual(JSON.parse(success.stdout), {
    state: 'supplied-readback-matched', action: action.type, approvalSha256: args.approvalSha256,
    beforeSha256: prototype.sha256(args.beforeBytes), afterSha256: prototype.sha256(args.afterBytes),
  });
  fs.appendFileSync(prior, ' ');
  const stale = spawnSync(process.execPath, params, { encoding: 'utf8' });
  assert.notEqual(stale.status, 0);
  assert.match(stale.stderr, /changed after approval/);
  assert.equal(stale.stdout, '');
  assert.deepEqual(fs.readdirSync(root).sort(), ['after.json', 'approval.json', 'before.json']);
});
