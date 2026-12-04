// Phase 2: the cluster, deployed from the jump host by the deployer identity.
// Uses only what the bootstrap created and granted: it makes no role assignments and touches no
// data. That's why the deployer can run it without being able to grant anything.
//
//   AKS   Entra sign-in only (no local accounts, no static kubeconfig), Azure RBAC
//         API server open only to the jump host: every cluster action runs there
//         system pool (AKS's own pods) + tainted workload pool (temupuffer only)
//         OIDC issuer + workload identity, Cilium network policy
//         kube-audit-admin logs to the bootstrap's Log Analytics workspace

targetScope = 'resourceGroup'

param clusterName string = 'aks-temupuffer'
@description('The jump host\'s outbound IP (byoc-provision.sh looks it up): the API server lets it in too.')
param jumpHostIp string
@description('Empty: the region\'s default version.')
param kubernetesVersion string = ''
// The trial allows 4 vCPU per region: 2 for AKS's own pods, 2 for temupuffer.
param systemVmSize string = 'Standard_D2as_v5'     // 2 vCPU, 8 GiB
param workloadVmSize string = 'Standard_E2as_v5'   // 2 vCPU, 16 GiB: the query pod's cache lives in memory

// Created by the bootstrap
resource nodesVnet 'Microsoft.Network/virtualNetworks@2024-05-01' existing = { name: 'vnet-temupuffer' }
resource clusterIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = { name: 'id-aks-cluster' }
resource kubeletIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = { name: 'id-aks-kubelet' }
resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = { name: 'log-temupuffer' }

// Same region as the bootstrap's node network (the resource group's own region may differ).
var location = nodesVnet.location
var nodeSubnetId = '${nodesVnet.id}/subnets/snet-nodes'

// Workload pool: no surge node (no spare quota). An upgrade replaces the node in place, so it's a
// short outage. (turbopuffer upgrades query nodes one at a time with spare capacity.)
var workloadUpgradeSettings = { maxSurge: '0', maxUnavailable: '1' }
// System pool: AKS requires maxUnavailable 0, so an upgrade adds one surge node (2 vCPU). The trial
// quota (4 vCPU, all in use) has no room for it: before upgrading, scale the workload pool to 0.
var systemUpgradeSettings = { maxSurge: '1', maxUnavailable: '0' }

module aks 'br/public:avm/res/container-service/managed-cluster:0.14.2' = {
  name: clusterName
  params: {
    name: clusterName
    location: location
    skuTier: 'Free'
    kubernetesVersion: empty(kubernetesVersion) ? null : kubernetesVersion

    // Identities from the bootstrap: the control plane's, and the nodes' (pulls images from ACR).
    managedIdentities: { userAssignedResourceIds: [clusterIdentity.id] }
    identityProfile: {
      kubeletidentity: {
        resourceId: kubeletIdentity.id
        clientId: kubeletIdentity.properties.clientId
        objectId: kubeletIdentity.properties.principalId
      }
    }

    // People sign in with Entra only. Built-in AKS RBAC roles (Azure) do most of the in-cluster
    // authorization; two small Kubernetes roles add what no built-in role covers.
    aadProfile: { managed: true, enableAzureRBAC: true }
    disableLocalAccounts: true

    publicNetworkAccess: 'Enabled'
    // Only the jump host: deployer, installer, ops and upgrader all work from there.
    apiServerAccessProfile: { authorizedIPRanges: ['${jumpHostIp}/32'] }

    enableOidcIssuerProfile: true
    securityProfile: { workloadIdentity: { enabled: true } }

    networkPlugin: 'azure'
    networkPluginMode: 'overlay'
    networkDataplane: 'cilium'
    networkPolicy: 'cilium'
    podCidr: '192.168.0.0/16'
    serviceCidr: '10.60.0.0/16'
    dnsServiceIP: '10.60.0.10'

    // Off to save the nodes' CPU (Gatekeeper alone requests ~0.5 vCPU). The admission policy in
    // policies/ does the one check that matters here.
    azurePolicyEnabled: false
    omsAgentEnabled: false

    // Who did what in the cluster: writes only (kube-audit-admin), to keep the volume small.
    diagnosticSettings: [
      {
        name: 'audit'
        workspaceResourceId: logs.id
        logAnalyticsDestinationType: 'Dedicated'
        logCategoriesAndGroups: [{ category: 'kube-audit-admin' }]
      }
    ]

    autoUpgradeProfile: { upgradeChannel: 'patch', nodeOSUpgradeChannel: 'NodeImage' }
    maintenanceConfigurations: [
      for name in ['aksManagedAutoUpgradeSchedule', 'aksManagedNodeOSUpgradeSchedule']: {
        name: name
        maintenanceWindow: {
          schedule: { weekly: { intervalWeeks: 1, dayOfWeek: 'Sunday' } }
          startTime: '06:00'
          durationHours: 4
          utcOffset: '+00:00'
        }
      }
    ]

    primaryAgentPoolProfiles: [
      {
        name: 'system'
        mode: 'System'
        vmSize: systemVmSize
        count: 1
        availabilityZones: []
        osType: 'Linux'
        osDiskSizeGB: 64                                     // default 128: half the disk bill
        type: 'VirtualMachineScaleSets'
        vnetSubnetResourceId: nodeSubnetId
        nodeTaints: ['CriticalAddonsOnly=true:NoSchedule']   // AKS's pods only
        upgradeSettings: systemUpgradeSettings
      }
    ]
    agentPools: [
      {
        name: 'workload'
        mode: 'User'
        vmSize: workloadVmSize
        count: 1
        availabilityZones: []
        osType: 'Linux'
        osDiskSizeGB: 64                                     // default 128: half the disk bill
        type: 'VirtualMachineScaleSets'
        vnetSubnetResourceId: nodeSubnetId
        nodeLabels: { pool: 'workload' }
        nodeTaints: ['workload=temupuffer:NoSchedule']       // temupuffer's pods only
        upgradeSettings: workloadUpgradeSettings
      }
    ]
  }
}

output clusterName string = aks.outputs.name
output oidcIssuerUrl string = aks.outputs.oidcIssuerUrl!
