// An Entra administrator of a PostgreSQL flexible server (plan 6b.6). Its own
// module because the administrator's resource name is the principal's object
// id, which the calling template learns only once the identity exists; a
// module parameter may carry such a runtime value.

@description('The PostgreSQL flexible server.')
param serverName string

@description('Object (principal) id of the managed identity that becomes a database principal.')
param principalId string

@description('Name of that identity: the database role it signs in as.')
param principalName string

@description('Entra tenant of the identity.')
param tenantId string

resource pg 'Microsoft.DBforPostgreSQL/flexibleServers@2025-08-01' existing = {
  name: serverName
}

resource admin 'Microsoft.DBforPostgreSQL/flexibleServers/administrators@2025-08-01' = {
  parent: pg
  name: principalId
  properties: {
    principalType: 'ServicePrincipal'
    principalName: principalName
    tenantId: tenantId
  }
}
