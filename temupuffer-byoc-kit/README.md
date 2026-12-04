# temupuffer BYOC kit (Azure, Bicep)

temupuffer deployed the way turbopuffer documents its
[Managed BYOC](https://turbopuffer.com/docs/byoc/managed) setup: a small bootstrap I apply as the
subscription admin, then a cluster built "as turbopuffer" from a jump host, by four narrow identities,
with an install window only I can open and close.

It's as close to turbopuffer's design as Azure and a free-trial subscription allow. Every difference
is in [Differences from turbopuffer](#differences-from-turbopuffer), with the reason. turbopuffer's
kit is Terraform; this one is Bicep, with [Azure Verified Modules](https://aka.ms/avm) where a module
helps.

> The repository is mirrored publicly. Parameter files hold `<placeholders>`: put real values in
> `bootstrap.bicepparam`, copied from `bootstrap.example.bicepparam` and gitignored, like `values.secret.yaml`.

## Kit contents

```
temupuffer-byoc-kit
├── README.md
├── azure
│   ├── bootstrap                        phase 1, applied by me
│   │   ├── main.bicep                   network, data bucket, registry, audit logs, 7 identities,
│   │   │                                roles (built-in + 1 custom), jump host; outputs = the admin's commands
│   │   ├── bootstrap.example.bicepparam copy to bootstrap.bicepparam (gitignored): my IP, SSH key
│   │   ├── jumphost-cloud-init.yaml     the jump host's tools + names and client IDs
│   │   └── modules/rg-role-assignment.bicep  a role on the resource group (Dept of State pattern)
│   └── cluster                          phase 2, applied from the jump host
│       ├── main.bicep                   AKS (deployer)
│       ├── byoc-provision.sh            cluster | install | check | upgrade
│       ├── policies                     applied by the installer during the window
│       │   ├── 00-namespace.yaml        Pod Security "restricted"
│       │   ├── 10-rbac-ops.yaml         byoc-jumphost-ops: read (no secrets), logs, delete pods, restart
│       │   ├── 20-rbac-upgrader.yaml    byoc-helm-upgrader: the chart's kinds in temupuffer
│       │   ├── 30-image-provenance.yaml only my registry's images run as the data identity
│       │   └── 40-network-policies.yaml default deny + what temupuffer needs
│       └── values.secret.yaml           (generated, gitignored)
├── chart/temupuffer                     the Helm chart, pushed to oci://<acr>.azurecr.io/charts/temupuffer
└── scripts
    ├── generate-secrets.py              API key printed once; only its hash is written down
    ├── apikey.py                        hash a key, to check it against values.secret.yaml
    ├── publish.sh                       "vendor" step: build + push images and chart (my Mac)
    ├── act-as.sh                        on the jump host: become deployer / installer / ops / upgrader
    └── sanity.sh                        write, query and delete against the running cluster
```

## Runlist

Run from the repository root on my Mac unless it says "jump host". `RG=rg-temupuffer`.

| # | Step | Who | turbopuffer equivalent |
|---|---|---|---|
| 0 | Prerequisites: `az` (Bicep), Docker, Helm, Python 3 | me | Fresh subscription |
| 1 | `python3 temupuffer-byoc-kit/scripts/generate-secrets.py` → save the API key it prints in a password manager: it's shown once and stored nowhere | me | Same |
| 2 | Apply the bootstrap (below). It also creates ACR if missing and opens the install window. Save the outputs | me | `terraform apply` of `bootstrap` |
| 3 | `temupuffer-byoc-kit/scripts/publish.sh crtemupufferwus2` → images + chart in ACR | me as "vendor" | turbopuffer publishes `tpuf` |
| 4 | Copy the kit to the jump host and sign in with Entra (below) | me | Teleport |
| 5 | Jump host: `azure/cluster/byoc-provision.sh cluster` | deployer | Jump host builds the cluster |
| 6 | Output `workload_identity_bind` | me | Not documented |
| 7 | Jump host: `azure/cluster/byoc-provision.sh install <chart version>` (`Chart.yaml`, now 0.1.1) | installer | First Helm install |
| 8 | `TEMUPUFFER_URL=http://<ip>/api TEMUPUFFER_API_KEY=<key> temupuffer-byoc-kit/scripts/sanity.sh` | me | Same |
| 9 | Output `install_window_close` | me | Same |
| 10 | Jump host: `azure/cluster/byoc-provision.sh check` (what ops and upgrader can and can't do) | ops, upgrader | Day 2 |

**Step 2, the bootstrap:**

```bash
cp temupuffer-byoc-kit/azure/bootstrap/bootstrap.example.bicepparam temupuffer-byoc-kit/azure/bootstrap/bootstrap.bicepparam
# fill in the <placeholders>, then:
az group create -n rg-temupuffer -l westus2       # only if it doesn't exist
az deployment group create -g rg-temupuffer -n temupuffer-bootstrap \
  -p temupuffer-byoc-kit/azure/bootstrap/bootstrap.bicepparam

out() { az deployment group show -g rg-temupuffer -n temupuffer-bootstrap --query "properties.outputs.$1.value" -o tsv; }
out install_window_close     # every admin command is an output: jumphost_ssh, workload_identity_bind,
                             # install_window_open/close, upgrader_revoke/restore, jumpHostIp
```

**Regions:** the trial subscription had no capacity (`SkuNotAvailable`) for any size tried in East US
or East US 2, so `bootstrap.bicepparam` sets `location = 'westus2'` (cluster, data, registry) and
`jumpHostLocation = 'northcentralus'` (4 vCPU per region: the cluster uses all of West US 2's). Check
a size before deploying with `az deployment group validate` (same arguments as `create`): it reports
`SkuNotAvailable` without creating anything.

**Step 4, the jump host:** cloud-init installs `az`, `kubectl`, `kubelogin` and `helm` in a few
minutes after the VM starts (`cloud-init status --wait` says `done`). The NSG lets SSH in from my IP
only (`adminIp`), and I sign in with my Entra user, so every session is in Entra's sign-in logs.

```bash
az extension add -n ssh                                     # once
$(out jumphost_scp_config)        # Entra SSH certificate (valid ~1 hour) + ~/.ssh/temupuffer-jump
grep "^Host" ~/.ssh/temupuffer-jump                         # the host name for scp
scp -F ~/.ssh/temupuffer-jump -r temupuffer-byoc-kit rg-temupuffer-vm-temupuffer-jump:
$(out jumphost_ssh)                                         # az ssh vm: then cd temupuffer-byoc-kit
```

Mind the `:` at the end of the `scp` line: without it, `scp` copies to a local folder with that name.
If `scp` says "permission denied", the certificate expired: rerun `$(out jumphost_scp_config)`.

The `azureuser` SSH key is break-glass. Once Entra sign-in works, turn it off so Entra is the only
way in: `sudo truncate -s 0 /home/azureuser/.ssh/authorized_keys`. To put it back without signing in:
`az vm user update -g rg-temupuffer -n vm-temupuffer-jump -u azureuser --ssh-key-value "$(cat ~/.ssh/id_ed25519.pub)"`.

Optional, Azure Bastion instead of an SSH port (`deployBastion = true`): no inbound port open,
sessions in `BastionAuditLogs`, about $7 a day while it exists (it can't be stopped). Then copy
through a tunnel (`$(out jumphost_tunnel)` in one terminal, `scp -F ~/.ssh/temupuffer-jump -r
temupuffer-byoc-kit 127.0.0.1:` in another) and remove it with `$(out bastion_delete)`.

**Day 2: upgrade or rotate the API key.** `byoc-provision.sh upgrade <version>` runs as the upgrader.
It takes the new chart's defaults (`--reset-then-reuse-values`) and the current `values.secret.yaml`,
and the pods restart by themselves when the key hash or config changes (a checksum annotation). To
rotate the key: `generate-secrets.py --force` (save the new key), copy `values.secret.yaml` to the
jump host, `byoc-provision.sh upgrade <version>`.

**Teardown**

```bash
# Pause (keeps everything; the disks, storage and registry still bill a little):
az aks stop -g rg-temupuffer -n aks-temupuffer
az vm deallocate -g rg-temupuffer -n vm-temupuffer-jump
# Back: az vm start ..., az aks start ... (the console's IP can change)

# Everything gone, data and images included (irreversible):
az group delete -n rg-temupuffer --yes
```

From "everything gone", the runlist from step 1. If you re-apply the bootstrap with the window
closed, pass `-p installWindowOpen=false`.

## Identities

| Identity | Job | Available | Azure | Kubernetes |
|---|---|---|---|---|
| Deployer | Builds and operates the cluster through the Azure API | Always | Custom role on the resource group: everything except permissions, identities, storage, registry, VMs, and the cluster's credentials or run-command | None: it can't get a kubeconfig |
| Installer | Cluster-admin inside the cluster | Only while the install window is open | *AKS Cluster User*, AcrPull. Window = *AKS RBAC Cluster Admin* on the resource group, opened by the bootstrap, closed by me | Whatever the window gives |
| Ops | Operational kubectl access | Always | *AKS Cluster User* + custom *node pool operator* (node pool count and size) | All of it from `byoc-jumphost-ops` |
| Upgrader | `helm upgrade` of the chart | Always | *AKS Cluster User*, AcrPull | All of it from `byoc-helm-upgrader` |

Like turbopuffer: the Azure roles only let each identity work through the Azure API and fetch a
kubeconfig; all in-cluster authorization for ops and the upgrader comes from the two Kubernetes roles
in `azure/cluster/policies`, written row by row from turbopuffer's tables. Azure roles are built in
wherever one fits. Two are custom because none does: the deployer's (the built-in *Azure Kubernetes
Service Contributor Role* has `managedClusters/*`, so it could turn local accounts back on and
download the admin kubeconfig) and the node pool one (no built-in role allows only node pools).
Assignments outside AVM resource modules come from two lists: roles on the resource group
(`modules/rg-role-assignment.bicep`, named from the principal ID so a recreated identity doesn't
collide with its old assignment) and roles on single resources (the AVM module
`avm/ptn/authorization/resource-role-assignment`).

If you re-apply the bootstrap after closing the window, pass `-p installWindowOpen=false`, or the
re-apply opens it again.

System identities: `id-aks-cluster` (AKS control plane, Network Contributor on the VNet),
`id-aks-kubelet` (nodes, AcrPull), `id-temupuffer-data` (the only one that can touch data: *Storage
Blob Data Contributor* on the `temupuffer` container, reachable only from ServiceAccount
`temupuffer/temupuffer`).

## Differences from turbopuffer

| turbopuffer | This kit | Why |
|---|---|---|
| Terraform, state in a state bucket | Bicep, `az deployment group create`. No state bucket: Azure Resource Manager holds the state | My choice of tool |
| Roles and policies "defined in the bootstrap module" | Same | |
| Bootstrap opens the install window | Same, scoped to the resource group | The cluster doesn't exist yet; it's the only cluster in the group |
| How the data identity is bound to the cluster: not documented | I run `workload_identity_bind` after the cluster is built | A deployer that could add federated credentials could point the data identity at any cluster it controls |
| Jump host reached over outbound-only SSH through Teleport | VM in a second region, SSH from my IP only, Entra sign-in. Bastion optional (`deployBastion`) | No Teleport. Bastion (no open port) costs ~$7/day, too much for the trial. Second region: 4 vCPU per region |
| Upgrader revoked by bootstrap output | `upgrader_revoke` detaches its identity from the jump host and removes its kubeconfig role | Tokens already issued stay valid until they expire (up to about a day for managed identities) |
| Query and index node pools, local NVMe, one pod per node, Karpenter | One 2-vCPU system pool + one tainted 2-vCPU workload pool, fixed size | Trial quota: 4 vCPU per region, no increases |
| Rolling upgrades with spare capacity | Workload pool `maxSurge 0`, `maxUnavailable 1`: a short outage. System pool must have `maxUnavailable 0` (AKS rule), so its surge node needs 2 free vCPU: scale `workload` to 0 before upgrading it | No quota for a surge node |
| `cosign.pub` in the kit, signed images | Digest pinning + registry check in the admission policy, no signatures | Kept simple; a CEL policy can't verify signatures (that needs Ratify or similar) |
| TLS ingress | Load balancer, plain HTTP, open to my IP only | Lab only |
| Control plane agent, `TurbopufferOperation` CRD, Datadog | Not yet. Audit logs go to Log Analytics | Next: a `TemuOperation` CRD and a small controller in `azure/cluster-core` |
