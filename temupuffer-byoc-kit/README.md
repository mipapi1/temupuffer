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
│   ├── cluster                          phase 2, applied from the jump host
│   │   ├── main.bicep                   AKS (deployer)
│   │   ├── byoc-provision.sh            cluster | install | core | check | upgrade
│   │   ├── policies                     applied by the installer during the window
│   │   │   ├── 00-namespace.yaml        Pod Security "restricted"
│   │   │   ├── 10-rbac-ops.yaml         byoc-jumphost-ops: read (no secrets), logs, delete pods, restart
│   │   │   ├── 20-rbac-upgrader.yaml    byoc-helm-upgrader: the chart's kinds in temupuffer
│   │   │   ├── 30-image-provenance.yaml only my registry's images run as the data identity
│   │   │   └── 40-network-policies.yaml default deny + what temupuffer needs
│   │   └── values.secret.yaml           (generated, gitignored)
│   └── cluster-core                     TemuOperation CRD + in-cluster agent (Go): vendor proposes,
│       ├── manifests                    I approve, the agent runs it. See its README
│       ├── agent
│       └── examples
├── chart/temupuffer                     the Helm chart, pushed to oci://<acr>.azurecr.io/charts/temupuffer
└── scripts
    ├── generate-secrets.py              API key printed once; only its hash is written down
    ├── apikey.py                        hash a key, to check it against values.secret.yaml
    ├── publish.sh                       "vendor" step: build + push images, agent and chart (my Mac)
    ├── admin.sh                         run one of the bootstrap's admin commands (my Mac)
    ├── jumphost.sh                      copy the kit to the jump host, or sign in (my Mac)
    ├── act-as.sh                        on the jump host: become deployer / installer / ops / upgrader / me
    ├── op.sh                            on the jump host: propose, approve and list TemuOperations
    └── sanity.sh                        write, query and delete against the running cluster
```

## Deploy, step by step

Every command is complete: copy and paste it. Run it **on my Mac, from the repository root**, unless
the step says **jump host** (then from `~/temupuffer-byoc-kit` there).

**Once, before the first deploy:** install `az`, Docker Desktop, Helm and Python 3, then run
`az login` and `az extension add -n ssh`. Start Docker Desktop.

1. **Make the API key.** Save the key it prints in a password manager: it's shown once.
   ```bash
   python3 temupuffer-byoc-kit/scripts/generate-secrets.py
   ```
2. **Fill in the settings.** Copy the example (the copy is gitignored: it holds my IP and SSH key).
   ```bash
   cp temupuffer-byoc-kit/azure/bootstrap/bootstrap.example.bicepparam temupuffer-byoc-kit/azure/bootstrap/bootstrap.bicepparam
   curl -s https://api.ipify.org        # my IP → adminIp
   cat ~/.ssh/id_ed25519.pub            # the whole line → jumpHostSshPublicKey
   ```
   Open `temupuffer-byoc-kit/azure/bootstrap/bootstrap.bicepparam` and paste those two over their
   `<…>` placeholders, keeping the quotes. Everything else can stay as it is.
3. **Bootstrap** (network, storage, registry, jump host, identities). It also opens the install window.
   ```bash
   az group create -n rg-temupuffer -l westus2
   az deployment group create -g rg-temupuffer -n temupuffer-bootstrap -p temupuffer-byoc-kit/azure/bootstrap/bootstrap.bicepparam
   ```
4. **Publish** the images, the agent and the chart to the registry (as the "vendor").
   ```bash
   temupuffer-byoc-kit/scripts/publish.sh crtemupufferwus2
   ```
5. **Go to the jump host.** Give it about 5 minutes after step 3 to install its tools.
   ```bash
   temupuffer-byoc-kit/scripts/jumphost.sh copy
   temupuffer-byoc-kit/scripts/jumphost.sh ssh
   cd temupuffer-byoc-kit                  # now on the jump host
   ```
6. **Jump host: build the cluster** (as the deployer, about 10 minutes).
   ```bash
   azure/cluster/byoc-provision.sh cluster
   ```
7. **Mac: let the data identity trust the new cluster.**
   ```bash
   temupuffer-byoc-kit/scripts/admin.sh workload_identity_bind
   ```
8. **Jump host: install** temupuffer, the policies and cluster-core (as the installer). The version is
   `version:` in `chart/temupuffer/Chart.yaml`. The first time, it shows a code: open the link on the
   Mac, enter the code and sign in with my own account (that's me, the approver).
   ```bash
   azure/cluster/byoc-provision.sh install 0.1.1
   ```
   It ends with the console's address: `Console: http://<ip>`.
9. **Mac: check it works**, with that IP and the key from step 1.
   ```bash
   TEMUPUFFER_URL=http://<ip>/api TEMUPUFFER_API_KEY=<key> temupuffer-byoc-kit/scripts/sanity.sh
   ```
10. **Mac: close the install window.** Azure takes a few minutes to apply it.
    ```bash
    temupuffer-byoc-kit/scripts/admin.sh install_window_close
    ```
11. **Jump host, 10 minutes later: check** what ops and the upgrader can and can't do.
    ```bash
    azure/cluster/byoc-provision.sh check
    ```
12. **Jump host: run an operation.** Ops proposes, I approve, the agent does it.
    ```bash
    scripts/op.sh restart query             # prints the operation's name, e.g. op-7xq2k
    scripts/op.sh approve op-7xq2k          # waits, then prints SUCCESS or FAILED
    scripts/op.sh list
    ```

## After it's running

**Operations** (jump host). `<target>` is `query`, `indexer` or `console`. Every one needs `approve`.

| Command | What it does |
|---|---|
| `scripts/op.sh restart <target>` | Roll the pods |
| `scripts/op.sh scale <target> <n>` | Set the replica count (`scale indexer 0` pauses indexing) |
| `scripts/op.sh upgrade <target> <image>` | Run another image, `<acr>.azurecr.io/<name>@sha256:...` |
| `scripts/op.sh approve <name>` | Approve, then wait for the result |
| `scripts/op.sh list` / `show <name>` | All operations / one, with its events |

**Admin commands** (Mac): `temupuffer-byoc-kit/scripts/admin.sh` with no argument lists them:
`install_window_open`, `install_window_close`, `upgrader_revoke`, `upgrader_restore`,
`workload_identity_bind`. Each prints the command it runs.

**Upgrade the chart** (jump host, as the upgrader): `azure/cluster/byoc-provision.sh upgrade <version>`.

**New API key:** `python3 temupuffer-byoc-kit/scripts/generate-secrets.py --force` (save the new key),
`temupuffer-byoc-kit/scripts/jumphost.sh copy`, then on the jump host
`azure/cluster/byoc-provision.sh upgrade <version>`.

**New agent build:** `temupuffer-byoc-kit/scripts/publish.sh crtemupufferwus2 agent`,
`admin.sh install_window_open`, `jumphost.sh copy`, then on the jump host
`azure/cluster/byoc-provision.sh core`, then `admin.sh install_window_close`.

## Pause and teardown

```bash
# Pause: keeps everything (disks, storage and registry still bill a little)
az aks stop -g rg-temupuffer -n aks-temupuffer
az vm deallocate -g rg-temupuffer -n vm-temupuffer-jump

# Resume (the console's IP can change)
az vm start -g rg-temupuffer -n vm-temupuffer-jump
az aks start -g rg-temupuffer -n aks-temupuffer

# Delete everything, data and images included (can't be undone)
az group delete -n rg-temupuffer --yes
```

After deleting, start again from step 1.

## Notes

**Regions.** The trial subscription had no capacity (`SkuNotAvailable`) in East US or East US 2, so
the settings use `westus2` for the cluster, data and registry, and `northcentralus` for the jump host
(4 vCPU per region, and the cluster uses all of West US 2's). To check a size without creating
anything, run step 3 with `validate` instead of `create`.

**Jump host.** SSH is open only to my IP (`adminIp`), and I sign in with my Entra user, so every
session is in Entra's sign-in logs. If `jumphost.sh` hangs, my IP changed: update `adminIp` and
rerun step 3. The `azureuser` SSH key is break-glass; once Entra sign-in works, turn it off with
`sudo truncate -s 0 /home/azureuser/.ssh/authorized_keys`.

**Bastion** (optional, `deployBastion = true`): no open SSH port and sessions in `BastionAuditLogs`,
for about $7 a day. `jumphost.sh` doesn't support it; see the `jumphost_tunnel` and `bastion_delete`
outputs.

**Re-applying the bootstrap** after closing the window opens it again, unless you add
`-p installWindowOpen=false` to step 3.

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
| Control plane agent + `TurbopufferOperation` CRD | `TemuOperation` CRD + agent in `azure/cluster-core`: Restart, Scale, Upgrade; every operation needs my approval | No vendor component: ops proposes from the jump host. Fewer operations; no "partially managed" mode |
| Datadog | Audit logs go to Log Analytics | Lab only |
