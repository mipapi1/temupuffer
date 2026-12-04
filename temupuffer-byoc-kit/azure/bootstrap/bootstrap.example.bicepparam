// Phase 1 values, example. Copy to bootstrap.bicepparam (gitignored) and fill in the
// <placeholders>: the repository is mirrored publicly.
using 'main.bicep'

// The trial had no capacity in East US / East US 2. Check a region first with
// az deployment group validate (same arguments as create).
param location = 'westus2'               // cluster, data, registry
param jumpHostLocation = 'northcentralus' // a second region: 4 vCPU per region on the trial
param adminIp = '<curl -s https://api.ipify.org>'
param jumpHostSshPublicKey = '<contents of ~/.ssh/id_ed25519.pub>'

// Globally unique names
param storageAccountName = 'sttemupufferwus2'
param registryName = 'crtemupufferwus2'

param jumpHostVmSize = 'Standard_D2as_v5' // the default B1ms had no capacity

// Optional (defaults shown):
// param adminObjectId = '<object ID>'  // default: whoever applies the bootstrap (deployer())
// param jumpHostPublicIp = true     // false = try Azure's default outbound access
// param deployBastion = false       // true = Azure Bastion (~$7/day), no SSH port open
// param installWindowOpen = true    // false when re-applying after closing the window
