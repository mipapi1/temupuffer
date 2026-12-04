#!/usr/bin/env bash
# The "vendor" step, on my Mac: build the images, push them and the Helm chart to ACR.
# Like turbopuffer shipping a release to its registry. Run from anywhere:
#
#   temupuffer-byoc-kit/scripts/publish.sh <registry-name>        e.g. crtemupufferwus2: everything
#   temupuffer-byoc-kit/scripts/publish.sh <registry-name> agent  only the cluster-core agent
#
# Needs Docker, az (signed in as me) and helm. Pins the new image digests in the chart's
# values.yaml and in cluster-core's 30-agent.yaml, so both always name exactly the bytes that
# were pushed.
set -euo pipefail
acr=${1:?usage: publish.sh <registry-name> [agent]}
only=${2:-}
kit="$(cd "$(dirname "$0")/.." && pwd)"
repo="$(cd "$kit/.." && pwd)"
values="$kit/chart/temupuffer/values.yaml"
version=$(awk '/^version:/ {print $2}' "$kit/chart/temupuffer/Chart.yaml")
app=$(awk -F'"' '/^appVersion:/ {print $2}' "$kit/chart/temupuffer/Chart.yaml")

az acr login -n "$acr" >/dev/null

# The cluster-core agent (Go). Tagged with the last commit that touched it; the digest is what
# 30-agent.yaml pins.
agent_dir="$kit/azure/cluster-core/agent"
agent_yaml="$kit/azure/cluster-core/manifests/30-agent.yaml"
agent_tag=$(git -C "$kit" log -1 --format=%h -- azure/cluster-core/agent 2>/dev/null || true)
agent_tag=${agent_tag:-dev}
echo "== temupuffer-agent $agent_tag"
docker buildx build --platform linux/amd64 -t "$acr.azurecr.io/temupuffer-agent:$agent_tag" --push "$agent_dir"
digest=$(az acr repository show -n "$acr" --image "temupuffer-agent:$agent_tag" --query digest -o tsv)
sed -i.bak -E "s|(temupuffer-agent@)sha256:[0-9a-f]+|\1$digest|" "$agent_yaml" && rm -f "$agent_yaml.bak"
echo "   $digest"
if [ "$only" = agent ]; then
  echo "Published the agent. On the jump host, with the window open: byoc-provision.sh core"
  exit 0
fi

for img in db:db console:db/ui; do
  key=${img%%:*}; ctx=$repo/${img#*:}; name=temupuffer-$key
  echo "== $name $app"
  docker buildx build --platform linux/amd64 -t "$acr.azurecr.io/$name:$app" --push "$ctx"
  digest=$(az acr repository show -n "$acr" --image "$name:$app" --query digest -o tsv)
  # Replace the digest on the line after "repository: <name>".
  awk -v n="$name" -v d="$digest" '
    $1 == "repository:" && $2 == n { hit = 1 }
    hit && $1 == "digest:" { sub(/sha256:[0-9a-f]+/, d); hit = 0 }
    { print }' "$values" > "$values.tmp" && mv "$values.tmp" "$values"
  echo "   $digest"
done

tmp=$(mktemp -d)
helm package "$kit/chart/temupuffer" -d "$tmp" >/dev/null
az acr login -n "$acr" --expose-token --query accessToken -o tsv 2>/dev/null \
  | helm registry login "$acr.azurecr.io" -u 00000000-0000-0000-0000-000000000000 --password-stdin >/dev/null
helm push "$tmp/temupuffer-$version.tgz" "oci://$acr.azurecr.io/charts"
rm -rf "$tmp"
echo "Published chart temupuffer $version (app $app) to oci://$acr.azurecr.io/charts/temupuffer"
