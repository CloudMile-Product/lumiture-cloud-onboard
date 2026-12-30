// LumiTure ea-push, complete deployment: identity, Function App (Flex Consumption), code, settings, roles and
// Event Grid. Run it again to update settings or code; delete the Function App and run it again to rebuild.
//
// azuredeploy.json is generated from this file by build.sh. Do not edit it by hand.

targetScope = 'resourceGroup'

// --- Function ---
@description('Globally unique Function App name.')
@minLength(2)
@maxLength(47) // longest derived name: the event subscription, 64
param functionAppName string

@description('Region. With VNet integration it must be the region of the VNet.')
param location string = resourceGroup().location

@description('URL of the ready-to-run package (released-package.zip), without a token: deployment history keeps it readable. Change the version in the URL to update the code.')
param packageUri string = 'https://github.com/CloudMile-Product/lumiture-cloud-onboard/releases/download/ea-push-v1.1.0/released-package.zip'

@description('Extra tags for every resource, for example when your Azure Policy requires them.')
param tags object = {}

// --- Export to read ---
@description('Storage account the Cost Management export writes to.')
param exportStorageAccountName string

@description('Resource group of that storage account.')
param exportStorageResourceGroup string = resourceGroup().name

@description('Container the export writes to.')
param exportContainerName string

@description('Actual cost export: directory + export name, for example cost/daily-actual-cost/.')
param sourcePrefix string

@description('Optional FOCUS export: directory + export name, for example cost/daily-focus-cost/. Empty: not used.')
param focusSourcePrefix string = ''

@description('Name of the storage account\'s existing Event Grid system topic. Empty: create <account>-topic. An account can have only one topic, so deployment fails when it has another one and this is empty.')
param existingSystemTopicName string = ''

// --- What to send, and where ---
@description('Tenant ID exactly as registered in LumiTure.')
param customerTenantId string = tenant().tenantId

@description('Subscription IDs to send, comma-separated, exactly as registered in LumiTure.')
@minLength(36)
param allowedSubscriptionIds string

@description('From LumiTure: storage account that receives the files.')
param lumitureStorageAccount string

@description('From LumiTure: container that receives the files.')
param lumitureContainer string

@description('From LumiTure: LumiTure\'s tenant ID.')
param lumitureTenantId string

// --- Upload identity (your multitenant app) ---
@description('Application (client) ID of your upload app.')
param uploadClientId string

@description('Key Vault holding the upload app\'s client secret. Recommended. Empty: use uploadClientSecret.')
param keyVaultName string = ''

@description('Resource group of the Key Vault.')
param keyVaultResourceGroup string = resourceGroup().name

@description('Name of the secret in the Key Vault.')
param keyVaultSecretName string = 'lumiture-ea-push'

@description('Client secret, only when no Key Vault is used. Stored as an app setting.')
@secure()
param uploadClientSecret string = ''

// --- Private network (optional) ---
@description('Subnet for the Function\'s outbound traffic: delegated to Microsoft.App/environments, /27 or larger, not used by anything else. Empty: no VNet.')
param functionSubnetId string = ''

@description('Subnet for private endpoints, not the Function\'s subnet. Set it when storage accounts must not allow public access. Needs functionSubnetId.')
param privateEndpointSubnetId string = ''

@description('Create a private endpoint for the export storage account. Set it to true only when the account has none and the VNet cannot reach it: a second one replaces the shared DNS record.')
param createExportPrivateEndpoint bool = false

@description('Existing privatelink.blob.core.windows.net zone, already linked to the VNet. Empty: create the zone and link it.')
param blobPrivateDnsZoneId string = ''

func isGuid(id string) bool => join(map(split(id, '-'), part => string(length(part))), ',') == '8,4,4,4,12' && empty(filter(range(0, length(id)), i => !contains('0123456789abcdef-', toLower(substring(id, i, 1)))))

var usePrivate = !empty(privateEndpointSubnetId)
var hostStorageName = 'eapush${uniqueString(resourceGroup().id, toLower(functionAppName))}'
var packageContainer = 'app-package'
var vnetId = usePrivate ? split(privateEndpointSubnetId, '/subnets/')[0] : ''
var secretSetting = !empty(keyVaultName)
  ? '@Microsoft.KeyVault(VaultName=${keyVaultName};SecretName=${keyVaultSecretName})'
  : !empty(uploadClientSecret) ? uploadClientSecret : fail('Set keyVaultName or uploadClientSecret.')

// The Function rejects these on every run, so stop them before anything is created.
var subscriptionIds = filter(split(replace(allowedSubscriptionIds, ' ', ''), ','), id => !empty(id))
var allowedSetting = empty(subscriptionIds) || contains(map(subscriptionIds, id => isGuid(id)), false)
  ? fail('allowedSubscriptionIds must be subscription IDs separated by commas.')
  : length(union(map(subscriptionIds, id => toLower(id)), [])) == length(subscriptionIds)
    ? join(subscriptionIds, ',')
    : fail('allowedSubscriptionIds lists a subscription more than once.')
var actualPath = startsWith(trim(sourcePrefix), '/') ? substring(trim(sourcePrefix), 1) : trim(sourcePrefix)
var focusPath = startsWith(trim(focusSourcePrefix), '/') ? substring(trim(focusSourcePrefix), 1) : trim(focusSourcePrefix)
var actualFolder = empty(actualPath) ? fail('sourcePrefix must name the folder of the export.') : endsWith(actualPath, '/') ? actualPath : '${actualPath}/'
var focusFolder = empty(focusPath) || endsWith(focusPath, '/') ? focusPath : '${focusPath}/'
// Blob paths are case-sensitive; startsWith() is not.
var focusSetting = empty(focusFolder) && !empty(trim(focusSourcePrefix)) ? fail('focusSourcePrefix must name the folder of the export, or be empty.') : empty(focusFolder) || !(take(actualFolder, length(focusFolder)) == focusFolder || take(focusFolder, length(actualFolder)) == actualFolder)
  ? focusFolder
  : fail('sourcePrefix and focusSourcePrefix must be separate folders.')
var tenantSetting = isGuid(customerTenantId) ? customerTenantId : fail('customerTenantId must be a tenant ID.')
var outboundSubnetId = usePrivate && (empty(functionSubnetId) || toLower(functionSubnetId) == toLower(privateEndpointSubnetId))
  ? fail('privateEndpointSubnetId needs functionSubnetId, and they must be two different subnets.')
  : functionSubnetId
var allTags = union({ app: 'lumiture-ea-push' }, tags)

// A user-assigned identity keeps its ID and roles when the Function App is deleted and rebuilt.
resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: '${functionAppName}-id'
  location: location
  tags: allTags
}

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: '${functionAppName}-logs'
  location: location
  tags: allTags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

resource insights 'Microsoft.Insights/components@2020-02-02' = {
  name: functionAppName
  location: location
  tags: allTags
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logs.id
  }
}

// The Function's own storage: host state and the code package. No keys, no public blobs.
resource hostStorage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: hostStorageName
  location: location
  tags: allTags
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    publicNetworkAccess: usePrivate ? 'Disabled' : 'Enabled'
    networkAcls: {
      defaultAction: usePrivate ? 'Deny' : 'Allow'
      bypass: 'AzureServices'
    }
  }
  resource blob 'blobServices' = {
    name: 'default'
    resource package 'containers' = {
      name: packageContainer
    }
  }
}

module hostAccess 'modules/host-access.bicep' = {
  name: '${take(functionAppName, 40)}-host-access'
  params: {
    storageAccountName: hostStorage.name
    principalId: identity.properties.principalId
  }
}

module exportAccess 'modules/export-access.bicep' = {
  name: '${take(functionAppName, 40)}-export-access'
  scope: resourceGroup(exportStorageResourceGroup)
  params: {
    storageAccountName: exportStorageAccountName
    containerName: exportContainerName
    principalId: identity.properties.principalId
  }
}

module secretAccess 'modules/secret-access.bicep' = if (!empty(keyVaultName)) {
  name: '${take(functionAppName, 40)}-secret-access'
  scope: resourceGroup(keyVaultResourceGroup)
  params: {
    keyVaultName: keyVaultName
    secretName: keyVaultSecretName
    principalId: identity.properties.principalId
  }
}

module dns 'modules/dns-zone.bicep' = if (usePrivate && empty(blobPrivateDnsZoneId)) {
  name: '${take(functionAppName, 40)}-dns'
  params: {
    vnetId: vnetId
    tags: allTags
  }
}

module hostEndpoint 'modules/blob-endpoint.bicep' = if (usePrivate) {
  name: '${take(functionAppName, 40)}-host-pe'
  params: {
    name: '${functionAppName}-host-blob'
    location: location
    tags: allTags
    storageAccountId: hostStorage.id
    subnetId: privateEndpointSubnetId
    dnsZoneId: empty(blobPrivateDnsZoneId) ? dns!.outputs.zoneId : blobPrivateDnsZoneId
  }
}

module exportEndpoint 'modules/blob-endpoint.bicep' = if (usePrivate && createExportPrivateEndpoint) {
  name: '${take(functionAppName, 40)}-export-pe'
  params: {
    name: '${functionAppName}-export-blob'
    location: location
    tags: allTags
    storageAccountId: exportAccess.outputs.storageAccountId
    subnetId: privateEndpointSubnetId
    dnsZoneId: empty(blobPrivateDnsZoneId) ? dns!.outputs.zoneId : blobPrivateDnsZoneId
  }
}

resource plan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: '${functionAppName}-plan'
  location: location
  tags: allTags
  kind: 'functionapp'
  sku: {
    tier: 'FlexConsumption'
    name: 'FC1'
  }
  properties: {
    reserved: true
  }
}

resource app 'Microsoft.Web/sites@2024-04-01' = {
  name: functionAppName
  location: location
  tags: allTags
  kind: 'functionapp,linux'
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${identity.id}': {} }
  }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    keyVaultReferenceIdentity: identity.id
    virtualNetworkSubnetId: empty(outboundSubnetId) ? null : outboundSubnetId // null keeps an existing VNet: detaching breaks later code installs
    functionAppConfig: {
      deployment: {
        storage: {
          type: 'blobContainer'
          value: '${hostStorage.properties.primaryEndpoints.blob}${packageContainer}'
          authentication: {
            type: 'UserAssignedIdentity'
            userAssignedIdentityResourceId: identity.id
          }
        }
      }
      runtime: {
        name: 'python'
        version: '3.12'
      }
      scaleAndConcurrency: {
        instanceMemoryMB: 2048
        maximumInstanceCount: 40
      }
    }
    siteConfig: {
      minTlsVersion: '1.2'
      appSettings: [
        { name: 'AzureWebJobsStorage__accountName', value: hostStorage.name }
        { name: 'AzureWebJobsStorage__credential', value: 'managedidentity' }
        { name: 'AzureWebJobsStorage__clientId', value: identity.properties.clientId }
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: insights.properties.ConnectionString }
        { name: 'AZURE_CLIENT_ID', value: identity.properties.clientId }
        { name: 'SOURCE_ACCOUNT', value: exportStorageAccountName }
        { name: 'SOURCE_CONTAINER', value: exportContainerName }
        { name: 'SOURCE_PREFIX', value: actualFolder }
        { name: 'FOCUS_SOURCE_PREFIX', value: focusSetting }
        { name: 'CUSTOMER_TENANT_ID', value: tenantSetting }
        { name: 'ALLOWED_SUBSCRIPTION_IDS', value: allowedSetting }
        { name: 'LUMITURE_STORAGE_ACCOUNT', value: lumitureStorageAccount }
        { name: 'LUMITURE_CONTAINER', value: lumitureContainer }
        { name: 'LUMITURE_AUTH_TENANT_ID', value: lumitureTenantId }
        { name: 'LUMITURE_AUTH_CLIENT_ID', value: uploadClientId }
        { name: 'LUMITURE_AUTH_CLIENT_SECRET', value: secretSetting }
      ]
    }
  }
  dependsOn: [
    hostStorage::blob::package
    hostAccess
    hostEndpoint
    exportEndpoint
    secretAccess
  ]
}

resource code 'Microsoft.Web/sites/extensions@2022-09-01' = {
  parent: app
  name: 'onedeploy'
  #disable-next-line BCP187 // documented for Flex Consumption, missing from the type definition
  properties: {
    packageUri: packageUri
    remoteBuild: false
  }
}

module events 'modules/events.bicep' = {
  name: '${take(functionAppName, 40)}-events'
  scope: resourceGroup(exportStorageResourceGroup)
  params: {
    storageAccountName: exportStorageAccountName
    storageAccountId: exportAccess.outputs.storageAccountId
    storageLocation: exportAccess.outputs.storageLocation
    tags: allTags
    containerName: exportContainerName
    existingSystemTopicName: existingSystemTopicName
    subscriptionName: 'lumiture-ea-push-${functionAppName}'
    functionId: '${app.id}/functions/on_export_blob'
  }
  dependsOn: [ code ]
}

output functionAppName string = app.name
output hostStorageName string = hostStorage.name
output identityPrincipalId string = identity.properties.principalId
output logsQuery string = 'traces | where message startswith "Run summary" | order by timestamp desc'
