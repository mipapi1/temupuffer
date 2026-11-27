// temupuffer on AKS in East US. Fill in the <placeholders> locally and keep those edits out of Git
// (the repository is mirrored publicly).
using '../main.bicep'

param tags = { workload: 'temupuffer' }

// The homelab's egress IP and the Mac's: `curl -s https://api.ipify.org` from each.
param allowedIps = ['<homelab-ip>', '<mac-ip>']

// Network
param vnetName = 'vnet-temupuffer'
param vnetAddressPrefixes = ['10.50.0.0/16']
param nodeSubnetName = 'snet-nodes'
param nodeSubnetPrefix = '10.50.0.0/22'

// AKS: the subscription has 4 vCPUs in East US, so one 4-vCPU node. E4as_v4 (32 GB) because the
// query pods hold the 1M arXiv papers in memory as 2 shards of 500k (~10 KiB/row parsed, measured in
// the homelab): 2 × 10Gi limit + the indexer's 3Gi, of ~27 GiB allocatable. temupuffer runs alone on it.
param clusterName = 'aks-temupuffer'
param clusterIdentityName = 'id-aks-temupuffer'
param clusterSkuTier = 'Free'
param kubernetesVersion = ''
param nodeVmSize = 'Standard_E4as_v4'
param nodeCount = 1
param nodeOsDiskSizeGB = 128
param podCidr = '192.168.0.0/16'
param serviceCidr = '10.60.0.0/16'
param dnsServiceIP = '10.60.0.10'
// Gatekeeper's requests filled the node's CPU requests (query-1 went Pending on 2026-11-27).
param azurePolicyEnabled = false
// Upgrades replace the only node (it happened once unplanned): only in this weekly window, UTC.
param upgradeChannel = 'patch'
param nodeOsUpgradeChannel = 'NodeImage'
param maintenanceDay = 'Sunday'
param maintenanceStartTime = '06:00'
param maintenanceDurationHours = 4

// Container registry: false + the name of one you already have to reuse it.
param deployRegistry = true
param registryName = 'crtemupuffer1'
param registrySku = 'Basic'

// Workload identity for the query pods and the indexer (deploy/overlays/aks/serviceaccount.yaml)
param workloadIdentityName = 'id-temupuffer'
param workloadNamespace = 'temupuffer'
param workloadServiceAccount = 'temupuffer'

// Storage: the existing account that already holds the data copied from SILO
param storageAccountName = 'sttemupufferps45nf'
param storageSku = 'Standard_LRS'
param storageContainers = ['temupuffer', 'temupuffer-search']
param allowSharedKeyAccess = true
