// RBAC role assignments — managed identities only (no keys in app settings).
//
// Role definition ids (built-in, well-known GUIDs):
//   Storage Blob Data Owner ........ b7e6dc6d-f1e8-4753-8033-0f276bb0955b
//   Storage Queue Data Contributor . 974c5e8b-45b9-4653-ba55-5f855dd0fb88
//   Azure AI User .................. 53ca6127-db72-4b80-b1b0-d745d6d5456d
//   Monitoring Metrics Publisher ... 3913510d-42f4-4e42-8a64-420c390055eb

param storageAccountName string
param appInsightsName string
param foundryAccountName string
param foundryProjectName string
param functionPrincipalId string

var roles = {
  storageBlobDataOwner: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'b7e6dc6d-f1e8-4753-8033-0f276bb0955b')
  storageQueueDataContributor: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '974c5e8b-45b9-4653-ba55-5f855dd0fb88')
  azureAiUser: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '53ca6127-db72-4b80-b1b0-d745d6d5456d')
  monitoringMetricsPublisher: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '3913510d-42f4-4e42-8a64-420c390055eb')
}

resource storage 'Microsoft.Storage/storageAccounts@2025-06-01' existing = {
  name: storageAccountName
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: appInsightsName
}

resource foundryProject 'Microsoft.CognitiveServices/accounts/projects@2025-06-01' existing = {
  name: '${foundryAccountName}/${foundryProjectName}'
}

// Function app identity -> Storage Blob Data Owner (host storage, blob trigger input,
// and the HTTP upload endpoint writing blobs)
resource raFuncStorage 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, functionPrincipalId, roles.storageBlobDataOwner)
  scope: storage
  properties: {
    roleDefinitionId: roles.storageBlobDataOwner
    principalId: functionPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// Function app identity -> Storage Queue Data Contributor (the Event Grid blob
// trigger writes poison messages / lease bookkeeping to host queues; blob roles
// do NOT cover queue data actions)
resource raFuncStorageQueue 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, functionPrincipalId, roles.storageQueueDataContributor)
  scope: storage
  properties: {
    roleDefinitionId: roles.storageQueueDataContributor
    principalId: functionPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// Function app identity -> Azure AI User on the Foundry project (Entra ID inference)
resource raFuncAi 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(foundryProject.id, functionPrincipalId, roles.azureAiUser)
  scope: foundryProject
  properties: {
    roleDefinitionId: roles.azureAiUser
    principalId: functionPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// Function app identity -> Monitoring Metrics Publisher on App Insights (AAD telemetry auth)
resource raFuncAppInsights 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(appInsights.id, functionPrincipalId, roles.monitoringMetricsPublisher)
  scope: appInsights
  properties: {
    roleDefinitionId: roles.monitoringMetricsPublisher
    principalId: functionPrincipalId
    principalType: 'ServicePrincipal'
  }
}
