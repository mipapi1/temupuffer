// A role on this resource group, for one principal. Same pattern as the Dept of State
// ring2/role-assignments/imageBuilderRgRoleAssignments.bicep: the name includes the principal ID,
// so a recreated identity (new principal ID) gets a new assignment instead of colliding with the
// old one (RoleAssignmentUpdateNotPermitted).
targetScope = 'resourceGroup'

@description('Object (principal) ID of the identity.')
param principalId string

@description('Built-in role GUID, or a custom role\'s full resource ID.')
param roleDefinitionId string

var roleId = contains(roleDefinitionId, '/') ? roleDefinitionId : subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleDefinitionId)

resource roleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(resourceGroup().id, principalId, roleId)
  properties: {
    principalId: principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: roleId
  }
}
