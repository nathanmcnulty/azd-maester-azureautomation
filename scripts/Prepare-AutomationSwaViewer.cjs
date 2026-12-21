'use strict';

const fs = require('node:fs');
const prototype = require('../viewer/vendor/Azd.MaesterSwaPrototype/prepare.cjs');
const source = require('../viewer/vendor/Azd.MaesterSwaPrototype/source.json');

function prepareAutomationSwaViewer({ expectedTarget, approvalBytes, approvalSha256, projectionBytes, outputDirectory }) {
  if (!/^[0-9a-f]{64}$/.test(approvalSha256) || prototype.sha256(approvalBytes) !== approvalSha256) {
    throw new Error('The SWA approval does not match the separately reviewed hash.');
  }

  const actual = prototype.sourceHashes();
  if (Object.keys(source.files).length !== Object.keys(actual).length ||
      Object.entries(source.files).some(([name, sha256]) => actual[name] !== sha256)) {
    throw new Error('The SWA prototype files differ from the reviewed source.');
  }

  const approval = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(approvalBytes));
  const target = approval?.target;
  if (!target || target.tenantId !== expectedTarget.tenantId ||
      target.siteResourceId !== expectedTarget.siteResourceId ||
      target.solutionEnvironmentId !== expectedTarget.environmentName) {
    throw new Error('The SWA approval does not bind the selected Automation target.');
  }

  const bundle = prototype.prepareBundle(projectionBytes, approval);
  prototype.writeBundle(outputDirectory, bundle);
  return { manifestSha256: bundle.manifestSha256 };
}

if (require.main === module) {
  const [, , tenantId, siteResourceId, environmentName, approvalSha256, approval, projection, outputDirectory] = process.argv;
  if (process.argv.length !== 9 || [tenantId, siteResourceId, environmentName, approval, projection, outputDirectory].some(value => !value)) {
    throw new Error('Provide the tenant ID, exact site resource ID, azd environment, approval SHA-256, approval file, projection file and fresh output directory.');
  }
  if (fs.statSync(approval).size > 32768 || fs.statSync(projection).size > 262144) {
    throw new Error('The SWA source inputs exceed their size limit.');
  }
  const artifact = prepareAutomationSwaViewer({
    expectedTarget: { tenantId, siteResourceId, environmentName },
    approvalBytes: fs.readFileSync(approval),
    approvalSha256,
    projectionBytes: fs.readFileSync(projection),
    outputDirectory
  });
  console.log(JSON.stringify(artifact));
}

module.exports = { prepareAutomationSwaViewer };
