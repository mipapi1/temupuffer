// temupuffer on its own small AKS cluster, built only from Azure Verified Modules.
// A template: every value that changes lives in a .bicepparam file in params/.
//
//   VNet             one node subnet with a Microsoft.Storage service endpoint
//   cluster identity user-assigned, Network Contributor on the VNet
//   AKS              OIDC issuer + workload identity, API server open only to allowedIps
//   ACR              created when deployRegistry is true; the kubelet gets AcrPull either way
//   workload identity federated to the temupuffer service account, Storage Blob Data Contributor
//   storage account  temupuffer's only state; reachable from the node subnet and allowedIps

targetScope = 'resourceGroup'

// General ----------------------------------------------------------------------------------------
param location string = resourceGroup().location
param tags object = {}

@description('Public IPs (no CIDR) allowed to reach the API server and the storage account.')
param allowedIps array

// Network ----------------------------------------------------------------------------------------
param vnetName string
param vnetAddressPrefixes array
param nodeSubnetName string
param nodeSubnetPrefix string

// AKS --------------------------------------------------------------------------------------------
param clusterName string
param clusterIdentityName string
@allowed(['Free', 'Standard', 'Premium'])
param clusterSkuTier string = 'Free'
@description('Empty: the region default version.')
param kubernetesVersion string = ''
param nodeVmSize string
@minValue(1)
param nodeCount int = 1
param nodeOsDiskSizeGB int = 128
param podCidr string
param serviceCidr string
param dnsServiceIP string
@description('Azure Policy add-on (Gatekeeper). Its pods request ~0.5 vCPU, a lot on a 4-vCPU node.')
param azurePolicyEnabled bool = false
@allowed(['none', 'patch', 'stable', 'rapid', 'node-image'])
param upgradeChannel string = 'patch'
@allowed(['None', 'Unmanaged', 'NodeImage', 'SecurityPatch'])
param nodeOsUpgradeChannel string = 'NodeImage'
@description('Weekly window (UTC) for cluster and node-image upgrades, which replace the only node.')
param maintenanceDay string = 'Sunday'
param maintenanceStartTime string = '06:00'
@minValue(4)
param maintenanceDurationHours int = 4

// Container registry -----------------------------------------------------------------------------
@description('true: create the registry. false: use the existing registry registryName in this resource group.')
param deployRegistry bool = true
param registryName string
@allowed(['Basic', 'Standard', 'Premium'])
param registrySku string = 'Basic'

// Workload identity ------------------------------------------------------------------------------
param workloadIdentityName string
param workloadNamespace string
param workloadServiceAccount string

// Storage ----------------------------------------------------------------------------------------
param storageAccountName string
@allowed(['Standard_LRS', 'Standard_ZRS', 'Standard_GRS'])
param storageSku string = 'Standard_LRS'
param storageContainers array
@description('Kept on so the homelab can use a connection string; the AKS pods use workload identity.')
param allowSharedKeyAccess bool = true

// Role definition IDs
var networkContributor = '4d97b98b-1d4f-4787-a291-c67834d212e7'
var blobDataContributor = 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
var acrPull = '7f951dda-4ed3-4680-a7ca-43fe172d538d'

module clusterIdentity 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = {
  name: clusterIdentityName
  params: { name: clusterIdentityName, location: location, tags: tags }
}

module vnet 'br/public:avm/res/network/virtual-network:0.10.2' = {
  name: vnetName
  params: {
    name: vnetName
    location: location
    tags: tags
    addressPrefixes: vnetAddressPrefixes
    subnets: [
      { name: nodeSubnetName, addressPrefix: nodeSubnetPrefix, serviceEndpoints: ['Microsoft.Storage'] }
    ]
    roleAssignments: [
      { principalId: clusterIdentity.outputs.principalId, principalType: 'ServicePrincipal', roleDefinitionIdOrName: networkContributor }
    ]
  }
}

module aks 'br/public:avm/res/container-service/managed-cluster:0.14.2' = {
  name: clusterName
  params: {
    name: clusterName
    location: location
    tags: tags
    skuTier: clusterSkuTier
    kubernetesVersion: empty(kubernetesVersion) ? null : kubernetesVersion
    managedIdentities: { userAssignedResourceIds: [clusterIdentity.outputs.resourceId] }
    publicNetworkAccess: 'Enabled'
    apiServerAccessProfile: { authorizedIPRanges: [for ip in allowedIps: '${ip}/32'] }
    disableLocalAccounts: false
    enableOidcIssuerProfile: true
    securityProfile: { workloadIdentity: { enabled: true } }
    omsAgentEnabled: false
    azurePolicyEnabled: azurePolicyEnabled
    autoUpgradeProfile: { upgradeChannel: upgradeChannel, nodeOSUpgradeChannel: nodeOsUpgradeChannel }
    maintenanceConfigurations: [
      for name in ['aksManagedAutoUpgradeSchedule', 'aksManagedNodeOSUpgradeSchedule']: {
        name: name
        maintenanceWindow: {
          schedule: { weekly: { intervalWeeks: 1, dayOfWeek: maintenanceDay } }
          startTime: maintenanceStartTime
          durationHours: maintenanceDurationHours
          utcOffset: '+00:00'
        }
      }
    ]
    networkPlugin: 'azure'
    networkPluginMode: 'overlay'
    networkDataplane: 'cilium'
    networkPolicy: 'cilium'
    podCidr: podCidr
    serviceCidr: serviceCidr
    dnsServiceIP: dnsServiceIP
    primaryAgentPoolProfiles: [
      {
        name: 'system'
        mode: 'System'
        vmSize: nodeVmSize
        count: nodeCount
        availabilityZones: []
        osDiskSizeGB: nodeOsDiskSizeGB
        osDiskType: 'Managed'
        osType: 'Linux'
        type: 'VirtualMachineScaleSets'
        vnetSubnetResourceId: vnet.outputs.subnetResourceIds[0]
      }
    ]
  }
}

module registry 'br/public:avm/res/container-registry/registry:0.13.3' = if (deployRegistry) {
  name: registryName
  params: {
    name: registryName
    location: location
    tags: tags
    acrSku: registrySku
    zoneRedundancy: 'Disabled'
    retentionPolicyStatus: 'disabled'
    roleAssignments: [
      { principalId: aks.outputs.kubeletIdentityObjectId!, principalType: 'ServicePrincipal', roleDefinitionIdOrName: acrPull }
    ]
  }
}

// An existing registry gets the same AcrPull role, outside the module.
resource existingRegistry 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = if (!deployRegistry) {
  name: registryName
}

resource existingRegistryPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!deployRegistry) {
  name: guid(resourceGroup().id, registryName, clusterName, acrPull)
  scope: existingRegistry
  properties: {
    principalId: aks.outputs.kubeletIdentityObjectId!
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPull)
  }
}

module workloadIdentity 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = {
  name: workloadIdentityName
  params: {
    name: workloadIdentityName
    location: location
    tags: tags
    federatedIdentityCredentials: [
      {
        name: workloadServiceAccount
        issuer: aks.outputs.oidcIssuerUrl!
        subject: 'system:serviceaccount:${workloadNamespace}:${workloadServiceAccount}'
        audiences: ['api://AzureADTokenExchange']
      }
    ]
  }
}

// AVM's storage defaults (GRS, infrastructure encryption, blob soft delete) are set explicitly:
// infrastructure encryption can't be turned on for an existing account, and soft delete would keep
// (and bill) every segment temupuffer's GC deletes.
module storage 'br/public:avm/res/storage/storage-account:0.33.2' = {
  name: storageAccountName
  params: {
    name: storageAccountName
    location: location
    tags: tags
    kind: 'StorageV2'
    skuName: storageSku
    accessTier: 'Hot'
    requireInfrastructureEncryption: false
    allowSharedKeyAccess: allowSharedKeyAccess
    allowBlobPublicAccess: false
    publicNetworkAccess: 'Enabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
      ipRules: [for ip in allowedIps: { value: ip, action: 'Allow' }]
      virtualNetworkRules: [{ id: vnet.outputs.subnetResourceIds[0], action: 'Allow' }]
    }
    blobServices: {
      deleteRetentionPolicyEnabled: false
      containerDeleteRetentionPolicyEnabled: false
      containers: [for c in storageContainers: { name: c }]
    }
    roleAssignments: [
      { principalId: workloadIdentity.outputs.principalId, principalType: 'ServicePrincipal', roleDefinitionIdOrName: blobDataContributor }
    ]
  }
}

output clusterName string = aks.outputs.name
output registryName string = registryName
output registryLoginServer string = '${registryName}.azurecr.io'
output storageAccount string = storage.outputs.name
output clientId string = workloadIdentity.outputs.clientId
