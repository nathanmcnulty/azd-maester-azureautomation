'use strict';

const fs = require('node:fs');
const { isDeepStrictEqual } = require('node:util');
const { sha256, verifyBundle } = require('../viewer/vendor/Azd.MaesterSwaPrototype/prepare.cjs');

const GUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const HASH = /^[0-9a-f]{64}$/;
const IDENTIFIER = /^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$/;
const SITE = /^\/subscriptions\/([0-9a-f-]{36})\/resourceGroups\/[a-zA-Z0-9_-]{1,90}\/providers\/Microsoft\.Web\/staticSites\/[a-zA-Z0-9][a-zA-Z0-9-]{0,59}$/;
const MAX_EVIDENCE_BYTES = 65536;
const TARGET_KEYS = ['tenantId', 'siteResourceId', 'environment', 'solutionEnvironmentId',
  'applicationClientId', 'federatedIdentityClientId'];

function requireEvidence(condition, message) {
  if (!condition) throw new Error(message);
}

function matches(pattern, value) {
  return typeof value === 'string' && pattern.test(value);
}

function exactRecord(value, keys) {
  return value && typeof value === 'object' && !Array.isArray(value) &&
    Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value, key));
}

function readEvidence(bytes) {
  requireEvidence(Buffer.isBuffer(bytes) && bytes.length > 0 && bytes.length <= MAX_EVIDENCE_BYTES,
    'SWA lifecycle evidence is missing or too large.');
  try {
    return JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes));
  } catch {
    throw new Error('SWA lifecycle evidence is not valid UTF-8 JSON.');
  }
}

function validateTarget(target, expected) {
  requireEvidence(exactRecord(target, TARGET_KEYS) &&
    [target.tenantId, target.applicationClientId, target.federatedIdentityClientId].every(id => matches(GUID, id)) &&
    target.applicationClientId !== target.federatedIdentityClientId &&
    matches(SITE, target.siteResourceId) && matches(GUID, target.siteResourceId.split('/')[2]) &&
    matches(IDENTIFIER, target.solutionEnvironmentId) && target.environment === 'production' &&
    target.tenantId === expected.tenantId && target.siteResourceId === expected.siteResourceId &&
    target.solutionEnvironmentId === expected.environmentName, 'SWA lifecycle evidence does not bind the selected Automation target.');
}

function ownership(value) {
  return value === 'created' || value === 'adopted';
}

function validateObservation(value, target) {
  requireEvidence(exactRecord(value, ['schemaVersion', 'target', 'siteOwnership', 'authorizationSha256',
    'credentialRevision', 'credentialReadback', 'deployment', 'readerAssignments']) &&
    value.schemaVersion === '1.0' && isDeepStrictEqual(value.target, target), 'Invalid SWA lifecycle observation or target.');
  requireEvidence(Array.isArray(value.readerAssignments) && value.readerAssignments.length <= 200 &&
    value.readerAssignments.every(item => exactRecord(item, ['id', 'principalId', 'ownership']) &&
      matches(GUID, item.id) && matches(GUID, item.principalId) && ownership(item.ownership)) &&
    new Set(value.readerAssignments.map(item => item.id)).size === value.readerAssignments.length,
  'Invalid or ambiguous Report.Reader assignment inventory.');
  const assignments = [...value.readerAssignments].sort((left, right) => left.id.localeCompare(right.id));

  if (value.siteOwnership === 'absent') {
    requireEvidence([value.authorizationSha256, value.credentialRevision, value.credentialReadback, value.deployment]
      .every(entry => entry === null), 'An absent site cannot report deployment, credential, or authorization state.');
    return { ...value, readerAssignments: assignments };
  }

  requireEvidence(ownership(value.siteOwnership) && matches(HASH, value.authorizationSha256) &&
    matches(GUID, value.credentialRevision), 'Invalid SWA site ownership, authorization or credential revision.');
  if (value.credentialReadback !== null) {
    const readback = value.credentialReadback;
    requireEvidence(exactRecord(readback, ['rejectedRevision', 'acceptedRevision']) &&
      matches(GUID, readback.rejectedRevision) && readback.rejectedRevision !== readback.acceptedRevision &&
      readback.acceptedRevision === value.credentialRevision, 'Invalid publisher credential readback.');
  }
  if (value.deployment !== null) {
    const deployment = value.deployment;
    requireEvidence(exactRecord(deployment, ['id', 'ownership', 'artifactSha256', 'generation']) &&
      matches(IDENTIFIER, deployment.id) && ownership(deployment.ownership) && matches(HASH, deployment.artifactSha256) &&
      Number.isSafeInteger(deployment.generation) && deployment.generation > 0, 'Invalid SWA deployment evidence.');
  }
  return { ...value, readerAssignments: assignments };
}

function rollbackState(before, action, currentDirectory, retainedDirectory) {
  requireEvidence(before.deployment?.ownership === 'created', 'Rollback requires an owned current SWA deployment.');
  const current = verifyBundle(currentDirectory, before.deployment.artifactSha256);
  const retained = verifyBundle(retainedDirectory, action.retainedArtifactSha256);
  requireEvidence(isDeepStrictEqual(current.target, before.target) &&
    isDeepStrictEqual(retained.target, before.target) &&
    current.schemaVersion === '1.0' && retained.schemaVersion === '1.0' &&
    current.projection?.generation === before.deployment.generation &&
    current.previous?.artifactSha256 === action.retainedArtifactSha256 &&
    current.previous.generation === retained.projection.generation &&
    retained.projection?.generation === before.deployment.generation - 1,
  'Rollback requires the exact retained predecessor for this owned deployment and target.');
  // Only report bytes may change. Restoring older auth or callback code could
  // undo revocation or widen the audience even if the retained report is valid.
  const fixedFiles = descriptor => descriptor.files.filter(file => file.path !== 'app/index.html');
  requireEvidence(isDeepStrictEqual(fixedFiles(current), fixedFiles(retained)),
    'Rollback cannot change the fixed SWA auth, callback, or application configuration.');
  return { ...before, deployment: { ...before.deployment,
    id: null, artifactSha256: action.retainedArtifactSha256, generation: retained.projection.generation } };
}

function reviewAutomationSwaLifecycle({ expectedTarget, approvalBytes, approvalSha256, beforeBytes,
  afterBytes, currentDirectory, retainedDirectory }) {
  requireEvidence(matches(HASH, approvalSha256) && Buffer.isBuffer(approvalBytes) &&
    approvalBytes.length <= MAX_EVIDENCE_BYTES && sha256(approvalBytes) === approvalSha256,
  'The SWA lifecycle approval does not match the separately reviewed hash.');
  const approval = readEvidence(approvalBytes);
  requireEvidence(exactRecord(approval, ['schemaVersion', 'target', 'beforeSha256', 'action']) &&
    approval.schemaVersion === '1.0', 'Invalid SWA lifecycle approval.');
  validateTarget(approval.target, expectedTarget);
  const before = validateObservation(readEvidence(beforeBytes), approval.target);
  requireEvidence(matches(HASH, approval.beforeSha256) && sha256(beforeBytes) === approval.beforeSha256,
    'SWA lifecycle state changed after approval. Reconcile before preparing a replacement plan.');
  requireEvidence(before.siteOwnership !== 'absent', 'The selected SWA site is absent.');

  const action = approval.action;
  let expectedAfter;
  switch (action?.type) {
    case 'revoke-reader-assignment':
      requireEvidence(exactRecord(action, ['type', 'assignmentId']) &&
        before.readerAssignments.some(item => item.id === action.assignmentId && item.ownership === 'created'),
      'Revocation requires one exact owned Report.Reader assignment.');
      expectedAfter = { ...before, readerAssignments: before.readerAssignments.filter(item => item.id !== action.assignmentId) };
      break;
    case 'reset-publisher-credential':
      requireEvidence(exactRecord(action, ['type', 'replacementRevision']) && before.siteOwnership === 'created' &&
        matches(GUID, action.replacementRevision) && action.replacementRevision !== before.credentialRevision,
      'Credential reset requires an owned site and a distinct reviewed publisher revision.');
      expectedAfter = { ...before, credentialRevision: action.replacementRevision,
        credentialReadback: { rejectedRevision: before.credentialRevision, acceptedRevision: action.replacementRevision } };
      break;
    case 'restore-owned-deployment':
      requireEvidence(exactRecord(action, ['type', 'retainedArtifactSha256']) &&
        matches(HASH, action.retainedArtifactSha256), 'Rollback requires one reviewed retained artifact digest.');
      expectedAfter = rollbackState(before, action, currentDirectory, retainedDirectory);
      break;
    case 'remove-owned-disposable-site':
      requireEvidence(exactRecord(action, ['type']) && before.siteOwnership === 'created' &&
        (before.deployment === null || before.deployment.ownership === 'created'),
      'Cleanup requires an owned site with no adopted deployment.');
      expectedAfter = { ...before, siteOwnership: 'absent', authorizationSha256: null,
        credentialRevision: null, credentialReadback: null, deployment: null };
      break;
    default:
      throw new Error('Unknown SWA lifecycle action.');
  }

  let state = 'planned-not-executed';
  let afterSha256 = null;
  if (afterBytes !== undefined) {
    const after = validateObservation(readEvidence(afterBytes), approval.target);
    if (action.type === 'restore-owned-deployment') {
      requireEvidence(after.deployment && after.deployment.id !== before.deployment.id,
        'Rollback readback requires a newly acknowledged deployment.');
      expectedAfter.deployment.id = after.deployment.id;
    }
    requireEvidence(isDeepStrictEqual(after, expectedAfter),
      'SWA lifecycle readback did not match the reviewed action or changed unrelated state.');
    state = 'supplied-readback-matched';
    afterSha256 = sha256(afterBytes);
  }
  return { state, action: action.type, approvalSha256, beforeSha256: approval.beforeSha256, afterSha256 };
}

if (require.main === module) {
  const [, , tenantId, siteResourceId, environmentName, approvalSha256, approval, before,
    after, currentDirectory, retainedDirectory] = process.argv;
  if (process.argv.length < 8 || process.argv.length > 11 ||
      [tenantId, siteResourceId, environmentName, approvalSha256, approval, before].some(value => !value)) {
    throw new Error('Provide the selected tenant, site ARM ID, azd environment, approval SHA-256, approval file and before file. Optionally supply an after file (or -), current artifact directory and retained artifact directory.');
  }
  function readFile(filename) {
    requireEvidence(fs.statSync(filename).size <= MAX_EVIDENCE_BYTES, 'SWA lifecycle evidence is too large.');
    return fs.readFileSync(filename);
  }
  console.log(JSON.stringify(reviewAutomationSwaLifecycle({
    expectedTarget: { tenantId, siteResourceId, environmentName },
    approvalBytes: readFile(approval),
    approvalSha256,
    beforeBytes: readFile(before),
    afterBytes: after && after !== '-' ? readFile(after) : undefined,
    currentDirectory,
    retainedDirectory,
  })));
}

module.exports = { reviewAutomationSwaLifecycle };
