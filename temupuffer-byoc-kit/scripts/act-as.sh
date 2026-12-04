# On the jump host: become one of the four identities. Source it, don't run it:
#
#   source scripts/act-as.sh deployer|installer|ops|upgrader|me
#
# Signs the Azure CLI in as that managed identity. For everyone but the deployer (who has no way
# into the Kubernetes API) it also writes ~/.kube/<identity> and points KUBECONFIG at it, with
# kubelogin set to get Entra tokens for the same identity.
#
# `me` is my own Entra user, the approver of TemuOperations. It signs in with a device code, in a
# separate Azure CLI profile (~/.azure-me), so switching to a managed identity and back doesn't
# sign me out. It prints my Kubernetes username: that's APPROVER_USERNAME.

act_as() {
  local who=${1:?usage: source scripts/act-as.sh deployer|installer|ops|upgrader|me}
  # shellcheck disable=SC1091
  source /etc/temupuffer-byoc.env

  if [ "$who" = me ]; then
    export AZURE_CONFIG_DIR="$HOME/.azure-me"
    # --tenant: a personal Microsoft account (hotmail, outlook) can only sign in to a named tenant.
    az account show -o none 2>/dev/null || az login --use-device-code ${TENANT_ID:+--tenant "$TENANT_ID"} -o none || return 1
    az account set -s "$SUBSCRIPTION_ID" || return 1
    export KUBECONFIG="$HOME/.kube/me"
    az aks get-credentials -g "$RESOURCE_GROUP" -n "$CLUSTER_NAME" --file "$KUBECONFIG" --overwrite-existing -o none || return 1
    kubelogin convert-kubeconfig -l azurecli --kubeconfig "$KUBECONFIG" || return 1
    echo "Acting as me: $(kubectl auth whoami -o jsonpath='{.status.userInfo.username}')"
    return
  fi
  unset AZURE_CONFIG_DIR   # back to the default profile, where the managed identities sign in
  local var
  var="$(echo "$who" | tr '[:lower:]' '[:upper:]')_CLIENT_ID"
  local client_id=${!var:?unknown identity: $who}

  command -v az >/dev/null || { echo "az is not installed (see cloud-init)."; return 1; }
  az login --identity --client-id "$client_id" -o none || return 1
  az account set -s "$SUBSCRIPTION_ID" || return 1

  if [ "$who" = deployer ]; then
    unset KUBECONFIG
  else
    export KUBECONFIG="$HOME/.kube/$who"
    az aks get-credentials -g "$RESOURCE_GROUP" -n "$CLUSTER_NAME" --file "$KUBECONFIG" --overwrite-existing -o none || return 1
    kubelogin convert-kubeconfig -l msi --client-id "$client_id" --kubeconfig "$KUBECONFIG" || return 1
  fi
  echo "Acting as $who."
}

act_as "$@"
