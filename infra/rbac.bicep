param principals array
param uamiPrincipalId string
param insightsName string

var readerRole = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'acdd72a7-3385-48ef-bd42-f606fba81ae7')
var metricsRole = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '3913510d-42f4-4e42-8a64-420c390055eb')

resource insights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: insightsName
}

resource readers 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for principal in principals: {
  name: guid(resourceGroup().id, principal.principalId, readerRole)
  properties: {
    roleDefinitionId: readerRole
    principalId: principal.principalId
    principalType: 'ServicePrincipal'
  }
}]

resource telemetry 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(insights.id, uamiPrincipalId, metricsRole)
  scope: insights
  properties: {
    roleDefinitionId: metricsRole
    principalId: uamiPrincipalId
    principalType: 'ServicePrincipal'
  }
}
