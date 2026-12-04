#!/usr/bin/env bash
# The "vendor" step, on my Mac: build the two images, push them and the Helm chart to ACR.
# Like turbopuffer shipping a release to its registry. Run from anywhere:
#
#   temupuffer-byoc-kit/scripts/publish.sh <registry-name>     e.g. crtemupufferwus2
#
# Needs Docker, az (signed in as me) and helm. Pins the new image digests in the chart's
# values.yaml, so the chart always names exactly the bytes that were pushed.
set -euo pipefail
acr=${1:?usage: publish.sh <registry-name>}
kit="$(cd "$(dirname "$0")/.." && pwd)"
repo="$(cd "$kit/.." && pwd)"
values="$kit/chart/temupuffer/values.yaml"
version=$(awk '/^version:/ {print $2}' "$kit/chart/temupuffer/Chart.yaml")
app=$(awk -F'"' '/^appVersion:/ {print $2}' "$kit/chart/temupuffer/Chart.yaml")

az acr login -n "$acr" >/dev/null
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
