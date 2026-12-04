# cluster-core: TemuOperation CRD and the in-cluster agent

turbopuffer's [operations](https://turbopuffer.com/docs/byoc/operations) model, rebuilt small. The
vendor proposes a change as a Kubernetes object, the customer approves it by flipping one field, and
an agent inside the cluster carries it out. Every step is a write to the Kubernetes API, so it all
lands in the cluster's audit log (Log Analytics here) with who did it.

```
 ops (jump host)              me (jump host, Entra)            temupuffer-agent (in cluster)
 "the vendor"                 "the customer"                   "customer component"
      │                             │                                   │
      │ kubectl create              │                                   │
      │ TemuOperation               │                                   │
      │ approved: false             │                                   │
      ├────────────────────────────►│ API server                        │
      │                             │  CRD schema + CEL ✓               │
      │                             │  approval policy: not approving ✓ │
      │                             │                                   │ watch: new op
      │                             │                                   │ status = REQUIRES_APPROVAL
      │                             │ kubectl patch approved: true      │
      │                             │  approval policy: user == me ✓    │
      │                             │                                   │ watch: approved
      │                             │                                   │ patch the workload
      │                             │                                   │ status = RUNNING
      │                             │                                   │ ... every 5 s: rolled out?
      │                             │                                   │ status = SUCCESS
```

```
$ kubectl get temuoperations -n temupuffer
NAME       APPROVED   STATE               AGE   DETAILS
op-h8rtp   true       SUCCESS             9s    Scale temupuffer-indexer to 0
op-7xq2k   true       SUCCESS             5m    Restart temupuffer-query
op-p2vwz   false      REQUIRES_APPROVAL   2s    Restart temupuffer-console
```

## Files

```
cluster-core
├── manifests                       applied by the installer, window open (byoc-provision.sh core)
│   ├── 00-crd-temuoperations.yaml  the CRD: schema, CEL rules (spec frozen once approved), columns
│   ├── 10-approval-policy.yaml     ValidatingAdmissionPolicy: only I can set approved: true
│   ├── 20-rbac.yaml                agent: status + 3 named workloads; ops: propose; me: approve
│   └── 30-agent.yaml               namespace temupuffer-system, the agent, its network policies
├── agent                           the agent, Go + controller-runtime
│   ├── main.go                     flags, scheme, manager (namespace-scoped cache), health probes
│   ├── api/v1alpha1/types.go       Go structs for the CRD
│   ├── api/v1alpha1/deepcopy.go    by hand, normally generated (controller-gen)
│   ├── controller/reconciler.go    the reconcile loop: the state table at its top
│   ├── go.mod, go.sum
│   └── Dockerfile                  Go build → distroless, non-root
└── examples                        restart-query, scale-indexer, upgrade-query
```

## Who can do what

Three layers, each checking something the others can't:

| Layer | Checks | Example it stops |
|---|---|---|
| RBAC (20-rbac.yaml) | Which verbs on which objects | ops patching an operation; the agent patching any workload but the three |
| CRD schema + CEL (00) | The object itself, and old vs new | Scale without replicas; an Upgrade by tag; editing an approved spec |
| Admission policy (10) | Who is asking for this change | ops creating an operation already approved; even cluster-admin approving |

| Identity | TemuOperations | Workloads in temupuffer |
|---|---|---|
| ops | get, list, watch, create, delete (propose, withdraw) | its own role (10-rbac-ops.yaml) |
| upgrader | get, list, watch | its own role (20-rbac-upgrader.yaml) |
| me | get, list, watch, patch (approve) | none |
| agent | get, list, watch; status only for writes | get + patch `temupuffer-query`, `temupuffer-indexer`, `temupuffer-console` |

## Run it

Installed by `azure/cluster/byoc-provision.sh install` (step 8 of the kit README), or on its own with
`byoc-provision.sh core` while the install window is open. Then, on the jump host:

```bash
scripts/op.sh restart query          # ops proposes: "Proposed op-7xq2k"
scripts/op.sh approve op-7xq2k       # I approve; prints SUCCESS or FAILED when the agent is done
scripts/op.sh list                   # NAME APPROVED STATE AGE DETAILS
scripts/op.sh show op-7xq2k          # with events: Proposed, Applied, Succeeded
```

Each command acts as the identity that would really do it. The approver is me, signed in with my own
Entra account; for a personal Microsoft account, AKS's username is the account's object ID, and
`core` reads it with `kubectl auth whoami`.

## Tested

**On AKS (4 Dec 2026, Kubernetes 1.36, Cilium), install window closed, through `op.sh`:**
- `check`: ops can create operations but not patch them; the upgrader can do neither
- ops proposes → `REQUIRES_APPROVAL`; ops approving → Forbidden (RBAC); ops creating one already
  approved → denied by the policy
- Restart query → `SUCCESS` (query-0 replaced); editing it afterwards → rejected by the CRD
- Scale indexer to 0, then back to 1 → `SUCCESS` both
- Upgrade from another registry → `FAILED` ("image must come from …"); Upgrade to the digest
  already running → `SUCCESS`
- The agent on the system node reaches the API server through Cilium with the plain NetworkPolicy

**On a throwaway K3s 1.31:** the same, plus cluster-admin approving (denied by the policy) and the
agent's rights checked with `kubectl auth can-i`.

## Things to know

- **Helm still owns the workloads.** A Scale or Upgrade changes them outside Helm. The next
  `byoc-provision.sh upgrade` (`--reset-then-reuse-values`) puts the chart's replicas and image
  digests back. To keep a change, put it in the chart too. A Restart is harmless (only an annotation).
- **Scaling `query` doesn't resize the console's hash ring.** `QUERY_RING` is built from
  `query.replicas` when Helm renders the chart. New query pods serve the Service, but the console
  routes namespaces to the old pods only, until a `helm upgrade` with the same count. turbopuffer's
  routing tracks its nodes; this one doesn't yet.
- **Quota.** The workload pool is one 2-vCPU node. A query pod requests 5 Gi, so a second one may
  stay Pending. Scaling the indexer to 0 and back is the cheapest demo.
- **The agent's egress.** Its NetworkPolicy allows TCP 443 to `0.0.0.0/0` (minus the metadata
  endpoint). On AKS with Cilium that reaches the API server (tested). Elsewhere, if the agent never
  logs `Starting workers`, the API server's IP may need a CiliumNetworkPolicy with
  `toEntities: [kube-apiserver]`.
- **One agent, no leader election.** `replicas: 1` and `Recreate`. Each step is safe to repeat
  (the reconciler explains why), so a restart mid-operation picks up where it left off.
- **Role changes take minutes.** Azure can keep allowing a request for a few minutes after a role
  is removed, so check the window is closed (`byoc-provision.sh check`) 10 minutes after closing it.
- **Not built (turbopuffer has them):** the vendor component (here, ops proposes from the jump
  host), "partially managed" mode (some operations without approval), and its other operations
  (reindex, compaction, gc, warm cache, get/set config, storage stats).
