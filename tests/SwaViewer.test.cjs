'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const prototype = require('../viewer/vendor/Azd.MaesterSwaPrototype/prepare.cjs');
const { prepareAutomationSwaViewer } = require('../scripts/Prepare-AutomationSwaViewer.cjs');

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
