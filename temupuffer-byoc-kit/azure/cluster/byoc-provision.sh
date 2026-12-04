#!/usr/bin/env bash
# Phase 2, run on the jump host from the kit's root. Each step acts as the identity it needs.
#
#   azure/cluster/byoc-provision.sh cluster            deployer:  build AKS (azure/cluster/main.bicep)
#   azure/cluster/byoc-provision.sh install <version>  installer: policies + first helm install (window open:
#                                                      the bootstrap opened it)
#   azure/cluster/byoc-provision.sh check              ops, upgrader: show what each one can and can't do
#   azure/cluster/byoc-provision.sh upgrade <version>  upgrader:  helm upgrade (window closed)
set -euo pipefail
cd "$(dirname "$0")/../.."
# shellcheck disable=SC1091
source /etc/temupuffer-byoc.env
chart="oci://$REGISTRY_NAME.azurecr.io/charts/temupuffer"

helm_login() {
  local token
  token=$(az acr login -n "$REGISTRY_NAME" --expose-token --query accessToken -o tsv 2>/dev/null)
  helm registry login "$REGISTRY_NAME.azurecr.io" -u 00000000-0000-0000-0000-000000000000 --password-stdin <<<"$token" >/dev/null
}

case "${1:-}" in
  cluster)
    source scripts/act-as.sh deployer
    az deployment group create -g "$RESOURCE_GROUP" -n temupuffer-cluster \
      -f azure/cluster/main.bicep -p jumpHostIp="$(curl -fsS https://api.ipify.org)" -o none
    echo
    echo "Cluster built. Next, as the admin: the bootstrap output workload_identity_bind."
    echo "Then: azure/cluster/byoc-provision.sh install <chart-version>  (the install window is open)"
    ;;

  install)
    version=${2:?usage: byoc-provision.sh install <chart-version>}
    source scripts/act-as.sh installer
    # 1. In-cluster objects that need cluster-admin: namespace, the ops and upgrader roles,
    #    the image provenance policy, network policies.
    for f in azure/cluster/policies/*.yaml; do
      sed -e "s/__OPS_PRINCIPAL_ID__/$OPS_PRINCIPAL_ID/g" \
          -e "s/__UPGRADER_PRINCIPAL_ID__/$UPGRADER_PRINCIPAL_ID/g" \
          -e "s/__REGISTRY__/$REGISTRY_NAME/g" "$f" | kubectl apply -f -
    done
    # 2. The first Helm install.
    helm_login
    helm install temupuffer "$chart" --version "$version" -n temupuffer \
      -f azure/cluster/values.secret.yaml \
      --set images.registry="$REGISTRY_NAME.azurecr.io" \
      --set storage.accountUrl="https://$STORAGE_ACCOUNT.blob.core.windows.net" \
      --set workloadIdentity.clientId="$DATA_CLIENT_ID" \
      --set "console.sourceRanges={$ADMIN_IP/32}"
    kubectl -n temupuffer rollout status statefulset/temupuffer-query --timeout=600s
    kubectl -n temupuffer logs temupuffer-query-0 | grep -i selftest || true
    ip=$(kubectl -n temupuffer get svc temupuffer-console -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
    echo
    echo "Installed. Console: http://$ip   API: http://$ip/api"
    echo "Next: scripts/sanity.sh on your Mac, then install_window_close."
    ;;

  check)
    # Each line: what the identity tries, and whether Kubernetes allows it.
    try() { printf '  %-44s %s\n' "$*" "$(kubectl auth can-i "$@" 2>/dev/null || true)"; }
    for who in ops upgrader; do
      source scripts/act-as.sh "$who" >/dev/null
      echo "$who is $(kubectl auth whoami -o jsonpath='{.status.userInfo.username}')"
      try list pods -n temupuffer
      try get secrets -n temupuffer
      try delete pods -n temupuffer
      try get pods --subresource=log -n temupuffer
      try create pods/exec -n temupuffer
      try create pods -n temupuffer
      try patch statefulsets -n temupuffer
      try update validatingadmissionpolicies
      try create clusterrolebindings
    done
    ;;

  upgrade)
    version=${2:?usage: byoc-provision.sh upgrade <chart-version>}
    source scripts/act-as.sh upgrader
    helm_login
    # --reset-then-reuse-values: the new chart's defaults (its pinned image digests), then the
    # install's --set values. (Plain --reuse-values keeps the old chart's defaults, so new digests
    # would be ignored.) -f layers the current secrets file on top: a new API key reaches the cluster.
    helm upgrade temupuffer "$chart" --version "$version" -n temupuffer --reset-then-reuse-values \
      -f azure/cluster/values.secret.yaml
    kubectl -n temupuffer rollout status statefulset/temupuffer-query --timeout=600s
    ;;

  *)
    sed -n '2,8p' "$0"
    exit 1
    ;;
esac
