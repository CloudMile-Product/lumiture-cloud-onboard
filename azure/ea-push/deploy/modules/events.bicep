// Event Grid: BlobCreated in the export container starts the Function.
param storageAccountName string
param storageAccountId string
@description('Region of the storage account: a system topic must be in the same one.')
param storageLocation string
param tags object
param containerName string
param existingSystemTopicName string
param subscriptionName string
param functionId string

resource newTopic 'Microsoft.EventGrid/systemTopics@2022-06-15' = if (empty(existingSystemTopicName)) {
  name: '${storageAccountName}-topic'
  location: storageLocation
  tags: tags
  properties: {
    source: storageAccountId
    topicType: 'Microsoft.Storage.StorageAccounts'
  }
}

resource topic 'Microsoft.EventGrid/systemTopics@2022-06-15' existing = {
  name: empty(existingSystemTopicName) ? '${storageAccountName}-topic' : existingSystemTopicName
}

resource subscription 'Microsoft.EventGrid/systemTopics/eventSubscriptions@2022-06-15' = {
  parent: topic
  name: subscriptionName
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
