# temupuffer on AKS

temupuffer on its own small AKS cluster, built from [Azure Verified Modules](https://aka.ms/avm).
The storage account is its only state, the same account my homelab's Azure stack can use.

```
rg-temupuffer
  vnet-temupuffer / snet-nodes (service endpoint Microsoft.Storage)
    aks-temupuffer  1 × Standard_E4as_v4 (4 vCPU / 32 GB), Free tier, API server: allowedIps only
      ns temupuffer
        query-0 (arxiv-a), query-1 (arxiv-b), 2 indexers ── workload identity (id-temupuffer) ──┐
        console (ClusterIP: kubectl port-forward)                                              │
      ns temupuffer-search  api, embedder, ui                                                  │
  crtemupuffer<sfx>  ACR Basic, AcrPull for the kubelet                                        │
  sttemupuffer<sfx>  containers temupuffer, temupuffer-search  ◄── Blob Data Contributor ──────┘
                     network: snet-nodes + allowedIps (homelab and Mac, shared key for the homelab)
```

| File | What |
|---|---|
| `main.bicep` | Template (AVM modules only): VNet, cluster identity, AKS, ACR (optional: `deployRegistry`), workload identity, storage account. No hard-coded values |
| `params/temupuffer.bicepparam` | Every value that changes: names, IPs, node size, CIDRs, Azure Policy (off), upgrade window (Sunday 06:00 UTC). Fill in the `<placeholders>` locally, don't commit them |
| `images.sh` | `copy`: the homelab's images from Forgejo into ACR, same digests. `build`: all four built here (`docker buildx`, amd64) and pushed. Both pin the digests in the AKS overlays |
| `kustomization.yaml`, `azure.yaml`, `serviceaccount.yaml` | `STORE=azure` with only the account URL, ServiceAccount `temupuffer`, the 1M sizing, the `bulk-load` profile, images from ACR |
| `../aks-search/` | temupuffer search on the same cluster: embeddings from `az://`, temupuffer through the console's `/api` |

## AKS vs homelab settings

| | Homelab (`overlays/agathla`) | AKS (this overlay) |
|---|---|---|
| Indexers | 1 | 2 (one per shard) |
| Rows per indexer pass, pause | 3,000, 1 s (demo: you can watch it) | 25,000, none |
| 429 when unindexed exceeds | 20k rows / 64 MiB | 100k rows / 512 MiB |
| Query pod memory | 3Gi / 5Gi | 6Gi / 10Gi, cache 6 GiB |
| Load Job batches in flight | 2 | 4 (`LOAD_CONCURRENCY`) |

The AKS column is `deploy/components/bulk-load` plus `azure.yaml`. The homelab keeps the demo
settings because its CPU is shared with my other apps.

## Measured (27 Nov 2026)

```
E4as_v4 32 GiB, ~27 GiB allocatable
 ├─ query-0  arxiv-a 510k rows   4.2 GiB   (~8.5 KiB/row; limit 10Gi)
 ├─ query-1  arxiv-b 504k rows   4.2 GiB
 ├─ 2 indexers                   ~1.2-1.8 GiB each while loading (limit 3Gi)
 └─ node                         22% memory after the load
```

- CAS self-test on Blob: 5 of 5 ok, with workload identity (no keys).
- Cold start of one 500k shard: 8.2 s. Warm hybrid search on 500k: 277 ms (255 ms in the database).
- Load of 500k papers: 22 min. ~300 rows/s with the demo settings, ~800 rows/s with `bulk-load`.
- Search on 1M: first query 27 s (cold), then hybrid ~1 s, vector ~0.7 s, keyword ~0.5 s
  (from a Mac through `kubectl port-forward`, so including the trip to East US).

CPU is the tight part: 4 vCPU. The scheduler counts *requests*, not use, and the system pods already
request most of it, so the pods here request little (with 250m per indexer, query-1 went Pending).

## Deploy

From the repository root, signed in with `az login`. The cluster gets its own kubeconfig file, so
the homelab stays the default context elsewhere.

### 1. Azure resources (5-10 min)

```bash
az group create -n rg-temupuffer -l eastus
az deployment group create -g rg-temupuffer -n temupuffer-aks \
  -p deploy/overlays/aks/params/temupuffer.bicepparam \
  -p allowedIps='["<homelab-ip>","<mac-ip>"]'

out() { az deployment group show -g rg-temupuffer -n temupuffer-aks --query "properties.outputs.$1.value" -o tsv; }
acr=$(out registryName); st=$(out storageAccount); cid=$(out clientId)
az aks get-credentials -g rg-temupuffer -n "$(out clusterName)" --file ~/.kube/aks-temupuffer
export KUBECONFIG=~/.kube/aks-temupuffer        # this shell only
kubectl get nodes
```

A new shell needs the `out` function, the three variables and `KUBECONFIG` again.

### 2. Images

Pick one. Both pin the digests in `deploy/overlays/aks` and `deploy/overlays/aks-search`.

```bash
./deploy/overlays/aks/images.sh copy "$acr"    # my homelab's images (Docker logged in to git.agathla.com)
./deploy/overlays/aks/images.sh build "$acr"   # build all four from this checkout (Docker), for a clone
```

`build` doesn't use `az acr build`: ACR Tasks can be blocked on a subscription
(`TasksOperationsNotAllowed`), and it was on mine.

### 3. temupuffer

```bash
kubectl create namespace temupuffer
kubectl -n temupuffer create secret generic temupuffer-api --from-literal=API_KEY="$(openssl rand -hex 16)"
kubectl kustomize deploy/overlays/aks \
  | sed -e "s/<registry-name>/$acr/" -e "s/<storage-account>/$st/" -e "s/<temupuffer-client-id>/$cid/" \
  | kubectl apply -f -
kubectl -n temupuffer rollout status statefulset/temupuffer-query --timeout=300s
kubectl -n temupuffer logs temupuffer-query-0 | grep -i selftest     # 5 lines, all ok

key=$(kubectl -n temupuffer get secret temupuffer-api -o jsonpath='{.data.API_KEY}' | base64 -d); echo "$key"
kubectl -n temupuffer port-forward svc/temupuffer-console 3001:80 >/dev/null 2>&1 &
```

Console: <http://localhost:3001>, with the key it printed.

### 4. temupuffer search

```bash
key=$(kubectl -n temupuffer get secret temupuffer-api -o jsonpath='{.data.API_KEY}' | base64 -d)
kubectl create namespace temupuffer-search
kubectl -n temupuffer-search create secret generic search-secrets \
  --from-literal=TEMUPUFFER_API_KEY="$key" \
  --from-literal=AZURE_STORAGE_ACCOUNT_KEY="$(az storage account keys list -g rg-temupuffer -n "$st" --query '[0].value' -o tsv)"
kubectl kustomize deploy/overlays/aks-search \
  | sed -e "s/<registry-name>/$acr/" -e "s/<storage-account>/$st/" | kubectl apply -f -
kubectl -n temupuffer-search port-forward svc/search-ui 3002:80 >/dev/null 2>&1 &
```

Search: <http://localhost:3002>. An empty `$key` here gives `500` and `Illegal header value b'Bearer '`
in the search-api log.

### 5. Load papers (optional)

Blob had papers 500,000-999,999 from the homelab. This loads 0-499,999 to reach 1M:

```bash
img=$(kubectl kustomize deploy/overlays/aks-search | sed "s/<registry-name>/$acr/" | awk '/image: .*temupuffer-search@/ {print $2; exit}')
sed -e 's|__DOCS__|500000|' -e 's|__BACKEND__|temupuffer|' -e 's|__SKIP__|0|' -e "s|image: temupuffer-search\$|image: $img|" \
  demo-app/search/jobs/load.yaml | kubectl -n temupuffer-search apply -f -
kubectl -n temupuffer-search logs -f job/search-load
kubectl top pods -n temupuffer                   # query pods ~4.2 GiB each at 1M
```

## Cost and stopping

Free control plane, one E4as_v4 node, ACR Basic, a few GB of blob. Stop the node when idle; the
data stays in blob:

```bash
az aks stop -g rg-temupuffer -n aks-temupuffer
az aks start -g rg-temupuffer -n aks-temupuffer   # later; then restart the port-forwards
```

After a start, the first search on each shard is cold again (the pods start empty).

## Remove

```bash
az group delete -n rg-temupuffer --yes   # also deletes the storage account and its data
```
