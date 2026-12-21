targetScope = 'resourceGroup'

param appResourceId string
param environmentName string
param tenantId string
param clientId string
param approvedGroupId string

var expectedAppId = resourceId('Microsoft.App/containerApps', 'capp-maester-viewer-${substring(uniqueString(resourceGroup().id, environmentName), 0, 12)}')

module auth '../../viewer/vendor/Azd.MaesterCaddyViewer/infra/modules/maester-viewer-auth.bicep' = {
  name: 'maester-caddy-auth'
  params: {
    appResourceId: toLower(appResourceId) == toLower(expectedAppId)
      ? expectedAppId
      : fail('The auth stage must target the Automation Caddy viewer in the selected environment.')
    tenantId: tenantId
    clientId: clientId
    approvedGroupId: approvedGroupId
  }
}

output authConfigResourceId string = auth.outputs.authConfigResourceId
