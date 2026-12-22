targetScope = 'resourceGroup'

param managedEnvironmentResourceId string
param location string
param environmentName string
param tenantId string
param expectedPublisherPrincipalId string
param storageAccountResourceId string
param workerImage string
param caddyImage string

var storageAccountName = 'stmaester${toLower(uniqueString(resourceGroup().id, environmentName))}'
var expectedStorageId = resourceId('Microsoft.Storage/storageAccounts', storageAccountName)
var storageName = toLower(storageAccountResourceId) == toLower(expectedStorageId)
  ? storageAccountName
  : fail('The projection must use the selected Automation storage account.')

resource publisher 'Microsoft.Automation/automationAccounts@2024-10-23' existing = {
  name: 'aa-${toLower(environmentName)}'
}
resource publisherStorage 'Microsoft.Automation/automationAccounts/variables@2023-11-01' existing = {
  parent: publisher
  name: 'StorageAccountName'
}

var hasSystemIdentity = publisher.identity.?type == 'SystemAssigned' || publisher.identity.?type == 'SystemAssigned, UserAssigned'
var publisherTenantMatches = publisher.identity.?tenantId == tenantId
var publisherPrincipalMatches = !empty(expectedPublisherPrincipalId) && publisher.identity.?principalId == expectedPublisherPrincipalId
var publisherMatches = hasSystemIdentity && publisherTenantMatches && publisherPrincipalMatches
var publisherStorageMatches = publisherStorage.properties.isEncrypted == false && json(publisherStorage.properties.value) == storageName

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: storageName
}
resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' existing = {
  name: 'default'
  parent: storage
}
resource projection 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  name: 'viewer-projection'
  parent: blobService
  properties: {
    publicAccess: storage.properties.allowBlobPublicAccess == false && storage.properties.allowSharedKeyAccess == false && tenantId == subscription().tenantId && publisherMatches && publisherStorageMatches
      ? 'None'
      : fail('The projection requires the approved Automation publisher identity, literal storage binding and private keyless account.')
  }
}

module viewer '../../viewer/vendor/Azd.MaesterCaddyViewer/infra/modules/maester-viewer-private.bicep' = {
  name: 'maester-caddy-foundation'
  params: {
    managedEnvironmentResourceId: managedEnvironmentResourceId
    location: location
    environmentName: environmentName
    tenantId: tenantId
    storageAccountName: storageName
    storageAccountResourceId: expectedStorageId
    projectionContainerName: projection.name
    workerImage: workerImage
    caddyImage: caddyImage
    replicaFloor: 1
  }
}

output viewerAppResourceId string = viewer.outputs.viewerAppResourceId
output viewerIdentityResourceId string = viewer.outputs.viewerIdentityResourceId
output projectionContainerResourceId string = projection.id
