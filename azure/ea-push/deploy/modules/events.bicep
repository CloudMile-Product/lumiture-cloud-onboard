// Event Grid: BlobCreated in the export container starts the Function.
param storageAccountName string
@description('Region of the storage account: a system topic must be in the same one.')
param storageLocation string
param containerName string
param existingSystemTopicName string
param subscriptionName string
param functionId string

resource account 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: storageAccountName
}

resource newTopic 'Microsoft.EventGrid/systemTopics@2022-06-15' = if (empty(existingSystemTopicName)) {
  name: '${storageAccountName}-topic'
  location: storageLocation
  properties: {
    source: account.id
    topicType: 'Microsoft.Storage.StorageAccounts'
  }
}

resource topic 'Microsoft.EventGrid/systemTopics@2022-06-15' existing = {
  name: empty(existingSystemTopicName) ? '${storageAccountName}-topic' : existingSystemTopicName
}

resource subscription 'Microsoft.EventGrid/systemTopics/eventSubscriptions@2022-06-15' = {
  parent: topic
  name: take(subscriptionName, 64)
  properties: {
    destination: {
      endpointType: 'AzureFunction'
      properties: { resourceId: functionId }
    }
    filter: {
      includedEventTypes: [ 'Microsoft.Storage.BlobCreated' ]
      subjectBeginsWith: '/blobServices/default/containers/${containerName}/blobs/'
    }
  }
  dependsOn: [ newTopic ]
}
