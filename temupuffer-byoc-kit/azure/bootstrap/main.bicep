// Phase 1: the bootstrap, applied by me (the subscription admin) with az deployment group create.
// Like turbopuffer's bootstrap, it builds the network, the data bucket, the identities "turbopuffer"
// works under, and the jump host. It doesn't build the cluster: the deployer does that in phase 2.
//
//   network         vnet-temupuffer (AKS nodes) + vnet-temupuffer-jump (jump host, second region)
//   data bucket     the storage account; only id-temupuffer-data can read or write it
//   registry        ACR: the images and the Helm chart ("turbopuffer's registry")
//   audit logs      Log Analytics workspace for the cluster's kube-audit-admin logs
//   identities      deployer, installer, ops, upgrader (people) + cluster, kubelet, data (the system)
//   jump host       small VM with the four people identities attached. Entra SSH from my IP only,
//                   or through Azure Bastion (deployBastion: no inbound port, sessions logged)
//
// Every role assignment is made here, by me. The deployer can build with what it's given but
// can't grant anything, which is how "cannot change its own permissions" holds.

targetScope = 'resourceGroup'

// ---- What changes per install (bootstrap.bicepparam) ---------------------------------------------
@description('Region of the cluster, the data bucket and the registry.')
param location string = resourceGroup().location
@description('Region of the jump host. A second region because the trial allows 4 vCPU per region.')
param jumpHostLocation string
@description('Who signs in to the jump host (Entra object ID). Default: whoever applies the bootstrap (az login).')
param adminObjectId string = az.deployer().objectId   // az.: "deployer" is also the identity below
@description('My public IP (no CIDR): the only address that can reach temupuffer\'s console and HTTP API (sanity.sh). The Kubernetes API allows only the jump host.')
param adminIp string
@description('SSH public key for the local user azureuser. Azure requires one; I sign in with Entra. Break-glass only.')
param jumpHostSshPublicKey string

param clusterName string = 'aks-temupuffer'
param storageAccountName string
param registryName string
param dataContainer string = 'temupuffer'
@description('Azure Bastion (Standard, about $0.30 an hour while it exists: it can only be deleted, not stopped). False = no Bastion.')
param deployBastion bool = false
@description('Give the jump host its own static public IP for outbound traffic. False = test Azure\'s default outbound access (Microsoft-owned IP that can change; new VNets may not get it at all).')
param jumpHostPublicIp bool = true
@description('Jump host size. B1ms = 1 vCPU, 2 GiB. If Azure has no capacity for it, try Standard_B2als_v2 (2 vCPU, 4 GiB) or Standard_B2s.')
param jumpHostVmSize string = 'Standard_B1ms'
@description('Log Analytics daily cap in GB, so audit logs can\'t eat my  trial credit.')
param logDailyQuotaGb string = '0.5'

var rg = resourceGroup().id

@description('Open the install window (installer = cluster-admin) when the bootstrap is applied, as turbopuffer does. Set false when re-applying after the window was closed, or the re-apply reopens it.')
param installWindowOpen bool = true

// Built-in role IDs
var roles = {
  managedIdentityOperator: 'f1a07417-d97a-45cb-824c-7a7467783830'
  aksClusterUser: '4abbcc35-e782-43d8-92c5-2d3f1bd2253f'
  aksRbacClusterAdmin: 'b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b'
}

// ---- Identities ---------------------------------------------------------------------------------
// The four people identities: turbopuffer staff "act as" one of these on the jump host.
resource deployer 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-byoc-deployer'
  location: location
}
resource installer 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-byoc-installer'
  location: location
}
resource ops 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-byoc-ops'
  location: location
}
resource upgrader 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-byoc-upgrader'
  location: location
}
// The system identities: AKS's control plane, its nodes (pull images), and the data plane pods.
resource clusterIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-aks-cluster'
  location: location
}
resource kubeletIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-aks-kubelet'
  location: location
}
resource dataIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-temupuffer-data'
  location: location
}

// ---- Network ------------------------------------------------------------------------------------
module vnet 'br/public:avm/res/network/virtual-network:0.10.2' = {
  name: 'vnet-temupuffer'
  params: {
    name: 'vnet-temupuffer'
    location: location
    addressPrefixes: ['10.50.0.0/16']
    subnets: [
      // Service endpoint: the nodes reach the data bucket over Azure's backbone, and the bucket's
      // firewall can allow this subnet by name.
      { name: 'snet-nodes', addressPrefix: '10.50.0.0/22', serviceEndpoints: ['Microsoft.Storage'] }
    ]
    // AKS's control plane identity manages the nodes' network (load balancer, NICs).
    roleAssignments: [
      { principalId: clusterIdentity.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionIdOrName: 'Network Contributor' }
    ]
  }
}

module jumpNsg 'br/public:avm/res/network/network-security-group:0.5.4' = {
  name: 'nsg-temupuffer-jump'
  params: {
    name: 'nsg-temupuffer-jump'
    location: jumpHostLocation
    // SSH only from Bastion's subnet, or (no Bastion) only from my IP.
    securityRules: [
      {
        name: deployBastion ? 'ssh-from-bastion' : 'ssh-from-admin'
        properties: {
          access: 'Allow'
          direction: 'Inbound'
          priority: 100
          protocol: 'Tcp'
          sourceAddressPrefix: deployBastion ? '10.51.0.64/26' : '${adminIp}/32'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '22'
        }
      }
    ]
  }
}

module jumpVnet 'br/public:avm/res/network/virtual-network:0.10.2' = {
  name: 'vnet-temupuffer-jump'
  params: {
    name: 'vnet-temupuffer-jump'
    location: jumpHostLocation
    addressPrefixes: ['10.51.0.0/24']
    subnets: [
      { name: 'snet-jump', addressPrefix: '10.51.0.0/27', networkSecurityGroupResourceId: jumpNsg.outputs.resourceId }
      { name: 'AzureBastionSubnet', addressPrefix: '10.51.0.64/26' }   // Bastion requires this name, /26 or larger
    ]
  }
}

// ---- Data bucket --------------------------------------------------------------------------------
// The existing account keeps its data. Only the data identity has a role on it, scoped to one
// container. No keys: shared key access is off, so a leaked key can't exist.
module storage 'br/public:avm/res/storage/storage-account:0.33.3' = {
  name: storageAccountName
  params: {
    name: storageAccountName
    location: location
    kind: 'StorageV2'
    skuName: 'Standard_LRS'
    accessTier: 'Hot'
    requireInfrastructureEncryption: false   // can't be changed on an existing account
    allowSharedKeyAccess: false
    allowBlobPublicAccess: false
    publicNetworkAccess: 'Enabled'           // reachable only through the firewall rules below
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'None'
      virtualNetworkRules: [{ id: vnet.outputs.subnetResourceIds[0], action: 'Allow' }]
    }
    blobServices: {
      // temupuffer's GC deletes old segments; soft delete would keep (and bill) them.
      deleteRetentionPolicyEnabled: false
      containerDeleteRetentionPolicyEnabled: false
      containers: [
        {
          name: dataContainer
          roleAssignments: [
            { principalId: dataIdentity.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionIdOrName: 'Storage Blob Data Contributor' }
          ]
        }
      ]
    }
  }
}

// ---- Registry -----------------------------------------------------------------------------------
module registry 'br/public:avm/res/container-registry/registry:0.13.3' = {
  name: registryName
  params: {
    name: registryName
    location: location
    acrSku: 'Basic'
    zoneRedundancy: 'Disabled'
    retentionPolicyStatus: 'disabled'
    roleAssignments: [
      // The nodes pull images; the installer and upgrader pull the Helm chart.
      { principalId: kubeletIdentity.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionIdOrName: 'AcrPull' }
      { principalId: installer.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionIdOrName: 'AcrPull' }
      { principalId: upgrader.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionIdOrName: 'AcrPull' }
      // `az acr login` looks the registry up in Azure first, which needs read on the resource.
      { principalId: installer.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionIdOrName: 'Reader' }
      { principalId: upgrader.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionIdOrName: 'Reader' }
    ]
  }
}

// ---- Audit logs ---------------------------------------------------------------------------------
module logs 'br/public:avm/res/operational-insights/workspace:0.16.2' = {
  name: 'log-temupuffer'
  params: {
    name: 'log-temupuffer'
    location: location
    dataRetention: 30
    dailyQuotaGb: logDailyQuotaGb
  }
}

// ---- Roles --------------------------------------------------------------------------------------
// As in turbopuffer's kit: the cloud roles only let each identity do its job through the Azure API
// and fetch a kubeconfig. Everything ops and the upgrader can do inside the cluster comes from the
// Kubernetes roles byoc-jumphost-ops and byoc-helm-upgrader (azure/cluster/policies).
// Built-in roles wherever one fits; two custom roles where none does.

// Deployer: builds and operates the cluster through the Azure API, nothing else.
// Custom because the built-in "Azure Kubernetes Service Contributor Role" has managedClusters/*:
// it could turn local accounts back on and download the admin kubeconfig.
//  - everything in this resource group, minus:
//  - permissions (Authorization) and identities: it can't grant itself or anyone anything
//  - storage: no access to the data bucket at all
//  - registry and VMs: it can't change images or the jump host
//  - the cluster's credentials and run-command: no way into the Kubernetes API
resource deployerRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(rg, 'byoc-deployer')
  properties: {
    roleName: 'temupuffer byoc deployer (${resourceGroup().name})'
    description: 'Builds and operates the AKS cluster through the Azure API. No data, no permissions, no Kubernetes API.'
    type: 'CustomRole'
    assignableScopes: [rg]
    permissions: [
      {
        actions: ['*']
        notActions: [
          'Microsoft.Authorization/*/write'
          'Microsoft.Authorization/*/delete'
          'Microsoft.Authorization/elevateAccess/action'
          'Microsoft.ManagedIdentity/userAssignedIdentities/write'
          'Microsoft.ManagedIdentity/userAssignedIdentities/delete'
          'Microsoft.ManagedIdentity/userAssignedIdentities/assign/action'
          'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/*'
          'Microsoft.Storage/*'
          'Microsoft.ContainerRegistry/*'
          'Microsoft.Compute/*'
          'Microsoft.ContainerService/managedClusters/listClusterAdminCredential/action'
          'Microsoft.ContainerService/managedClusters/listClusterUserCredential/action'
          'Microsoft.ContainerService/managedClusters/listClusterMonitoringUserCredential/action'
          'Microsoft.ContainerService/managedClusters/accessProfiles/listCredential/action'
          'Microsoft.ContainerService/managedClusters/runCommand/action'
        ]
      }
    ]
  }
}

// Ops: "patch and update node pools" at incident time. In Azure node pools are ARM resources, and
// no built-in role allows only that (the AKS Contributor Role allows everything on the cluster).
resource nodePoolRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(rg, 'byoc-node-pools')
  properties: {
    roleName: 'temupuffer byoc node pool operator (${resourceGroup().name})'
    description: 'Reads the cluster and changes its node pools (count, size). Nothing else.'
    type: 'CustomRole'
    assignableScopes: [rg]
    permissions: [
      {
        actions: [
          'Microsoft.Resources/subscriptions/resourceGroups/read'
          'Microsoft.ContainerService/managedClusters/read'
          'Microsoft.ContainerService/managedClusters/agentPools/read'
          'Microsoft.ContainerService/managedClusters/agentPools/write'
        ]
      }
    ]
  }
}

// ---- Role assignments ---------------------------------------------------------------------------
// The ones not made inside an AVM resource module above (VNet, storage container, registry, VM).
// Two lists, like the Dept of State ring2/role-assignments modules: one on the resource group
// (modules/rg-role-assignment.bicep), one on individual resources. (The AVM resource-role-assignment module only takes a resource
// ID as scope: a resource group ID fails with InvalidResourceNamespace.)
// Lists hold identity names: principal IDs aren't known until the identities exist.

// On the resource group.
var rgAssignments = concat([
  { who: deployer.name, role: deployerRole.id }
  // Installer, ops, upgrader: "can fetch a kubeconfig for this cluster".
  { who: installer.name, role: roles.aksClusterUser }
  { who: ops.name, role: roles.aksClusterUser }
  { who: upgrader.name, role: roles.aksClusterUser }
  { who: ops.name, role: nodePoolRole.id }
], installWindowOpen ? [
  // The install window: cluster-admin for the installer. On the resource group because the cluster
  // doesn't exist yet; it's the only cluster in the group. install_window_close removes it.
  { who: installer.name, role: roles.aksRbacClusterAdmin }
] : [])

module rgRoleAssignments 'modules/rg-role-assignment.bicep' = [
  for (a, i) in rgAssignments: {
    name: 'rg-ra-${i}-${a.who}'
    params: {
      principalId: reference(resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', a.who), '2023-01-31').principalId
      roleDefinitionId: a.role
    }
  }
]

// On single resources (AVM resource-role-assignment: a role on any resource ID).
var resourceAssignments = [
  // Deployer attaches exactly the cluster's two identities and no others (assign/action on the
  // whole group would let it put the data identity on something it controls).
  { who: deployer.name, role: roles.managedIdentityOperator, scope: clusterIdentity.id }
  { who: deployer.name, role: roles.managedIdentityOperator, scope: kubeletIdentity.id }
  // AKS requires its control plane identity to manage the kubelet identity it hands to the nodes.
  { who: clusterIdentity.name, role: roles.managedIdentityOperator, scope: kubeletIdentity.id }
]

module resourceRoleAssignments 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = [
  for (a, i) in resourceAssignments: {
    name: 'ra-${i}-${a.who}'
    params: {
      principalId: reference(resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', a.who), '2023-01-31').principalId
      principalType: 'ServicePrincipal'
      roleDefinitionId: a.role
      resourceId: a.scope
      enableTelemetry: false
    }
  }
]

// ---- Jump host ----------------------------------------------------------------------------------
// Optional Azure Bastion: closest to turbopuffer's Teleport (no open port on the VM). Standard
// SKU for the CLI (az network bastion ssh / tunnel). Every session goes to the audit workspace.
module bastion 'br/public:avm/res/network/bastion-host:0.8.2' = if (deployBastion) {
  name: 'bas-temupuffer-jump'
  params: {
    name: 'bas-temupuffer-jump'
    location: jumpHostLocation
    skuName: 'Standard'                           // creates its own public IP; tunneling on
    virtualNetworkResourceId: jumpVnet.outputs.resourceId
    diagnosticSettings: [{ workspaceResourceId: logs.outputs.resourceId, logCategoriesAndGroups: [{ category: 'BastionAuditLogs' }] }]
    enableTelemetry: false
  }
}

// The VM's own public IP is for outbound only (tools, Azure APIs, and the address the AKS API server
// allows). The NSG lets nothing in from the internet. jumpHostPublicIp=false tries without it.
resource jumpIp 'Microsoft.Network/publicIPAddresses@2024-05-01' = if (jumpHostPublicIp) {
  name: 'pip-temupuffer-jump'
  location: jumpHostLocation
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}

module jumpHost 'br/public:avm/res/compute/virtual-machine:0.23.0' = {
  name: 'vm-temupuffer-jump'
  params: {
    name: 'vm-temupuffer-jump'
    location: jumpHostLocation
    vmSize: jumpHostVmSize
    availabilityZone: -1
    osType: 'Linux'
    imageReference: { publisher: 'Canonical', offer: 'ubuntu-24_04-lts', sku: 'server', version: 'latest' }
    osDisk: { diskSizeGB: 30, caching: 'ReadWrite', managedDisk: { storageAccountType: 'Standard_LRS' } }
    adminUsername: 'azureuser'
    disablePasswordAuthentication: true
    publicKeys: [{ keyData: jumpHostSshPublicKey, path: '/home/azureuser/.ssh/authorized_keys' }]
    // The jump host holds no permissions itself: it only carries the four people identities.
    managedIdentities: {
      userAssignedResourceIds: [deployer.id, installer.id, ops.id, upgrader.id]
    }
    // Entra sign-in: every sign-in is in Entra's logs (and Bastion's, if deployed).
    // Administrator Login = sudo on the VM.
    extensionAadJoinConfig: { enabled: true }
    roleAssignments: [
      { principalId: adminObjectId, principalType: 'User', roleDefinitionIdOrName: 'Virtual Machine Administrator Login' }
    ]
    nicConfigurations: [
      {
        nicSuffix: '-nic'
        ipConfigurations: [
          {
            name: 'ipconfig1'
            subnetResourceId: jumpVnet.outputs.subnetResourceIds[0]
            pipConfiguration: jumpHostPublicIp ? { publicIPAddressResourceId: jumpIp.id } : null
          }
        ]
      }
    ]
    customData: format(
      loadTextContent('jumphost-cloud-init.yaml'),
      subscription().subscriptionId,
      resourceGroup().name,
      clusterName,
      registryName,
      storageAccountName,
      dataIdentity.properties.clientId,
      deployer.properties.clientId,
      installer.properties.clientId,
      ops.properties.clientId,
      upgrader.properties.clientId,
      ops.properties.principalId,
      upgrader.properties.principalId,
      adminIp,
      tenant().tenantId
    )
  }
}

// ---- Outputs: the commands only I (the admin) can run --------------------------------------------
output jumpHostIp string = jumpHostPublicIp ? jumpIp!.properties.ipAddress : 'none (default outbound)'
// Sign in with my Entra user: through Bastion, or straight to the VM's public IP without it.
output jumphost_ssh string = deployBastion ? 'az network bastion ssh -g ${resourceGroup().name} -n bas-temupuffer-jump --target-resource-id ${resourceId('Microsoft.Compute/virtualMachines', 'vm-temupuffer-jump')} --auth-type AAD' : 'az ssh vm -g ${resourceGroup().name} -n vm-temupuffer-jump'
// For scp: leave the tunnel running; az ssh config writes an Entra certificate for 127.0.0.1:2222.
output jumphost_tunnel string = 'az network bastion tunnel -g ${resourceGroup().name} -n bas-temupuffer-jump --target-resource-id ${resourceId('Microsoft.Compute/virtualMachines', 'vm-temupuffer-jump')} --resource-port 22 --port 2222'
// Bastion costs about $7 a day while it exists. Delete it when done; re-applying the bootstrap
// (with installWindowOpen=false) brings it back.
// Then: scp -F ~/.ssh/temupuffer-jump -r temupuffer-byoc-kit <Host from that file>:
output jumphost_scp_config string = deployBastion ? 'az ssh config --ip 127.0.0.1 --port 2222 --file ~/.ssh/temupuffer-jump --overwrite' : 'az ssh config -g ${resourceGroup().name} -n vm-temupuffer-jump --file ~/.ssh/temupuffer-jump --overwrite'
output bastion_delete string = 'az network bastion delete -g ${resourceGroup().name} -n bas-temupuffer-jump && az network public-ip delete -g ${resourceGroup().name} -n bas-temupuffer-jump-pip'

// After the deployer has built the cluster: let the data plane pods use the data identity.
output workload_identity_bind string = 'az identity federated-credential create -g ${resourceGroup().name} --identity-name ${dataIdentity.name} -n temupuffer --issuer "$(az aks show -g ${resourceGroup().name} -n ${clusterName} --query oidcIssuerProfile.issuerUrl -o tsv)" --subject system:serviceaccount:temupuffer:temupuffer --audiences api://AzureADTokenExchange'

// The install window (opened by the bootstrap). After closing it, re-apply the bootstrap only with
// installWindowOpen=false, or the re-apply opens it again.
output install_window_close string = 'az role assignment delete --assignee ${installer.properties.principalId} --role "Azure Kubernetes Service RBAC Cluster Admin" --scope ${rg}'
output install_window_open string = 'az role assignment create --assignee-object-id ${installer.properties.principalId} --assignee-principal-type ServicePrincipal --role "Azure Kubernetes Service RBAC Cluster Admin" --scope ${rg}'

// Take the upgrader off the jump host (no one can get its tokens) and remove its kubeconfig access.
output upgrader_revoke string = 'az vm identity remove -g ${resourceGroup().name} -n vm-temupuffer-jump --identities ${upgrader.id} && az role assignment delete --assignee ${upgrader.properties.principalId} --role "Azure Kubernetes Service Cluster User Role" --scope ${rg}'
output upgrader_restore string = 'az vm identity assign -g ${resourceGroup().name} -n vm-temupuffer-jump --identities ${upgrader.id} && az role assignment create --assignee-object-id ${upgrader.properties.principalId} --assignee-principal-type ServicePrincipal --role "Azure Kubernetes Service Cluster User Role" --scope ${rg}'
