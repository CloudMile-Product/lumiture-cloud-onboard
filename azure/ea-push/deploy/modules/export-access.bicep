// Lets the Function read one container of the export storage account.
param storageAccountName string
param containerName string
param principalId string

var storageBlobDataReader = '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1'

resource account 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: storageAccountName
  resource blob 'blobServices' existing = {
    name: 'default'
    resource container 'containers' existing = {
      name: containerName
    }
  }
}

resource reader 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(account::blob::container.id, principalId, storageBlobDataReader)
  scope: account::blob::container
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', storageBlobDataReader)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}

output storageAccountId string = account.id
output storageLocation string = account.location
