#!/usr/bin/env bash
# Put the four images AKS runs into its registry (ACR), one of two ways:
#
#   ./deploy/overlays/aks/images.sh copy  [acr-name]
#       Copy the images the homelab runs (Forgejo, pinned by digest) without rebuilding:
#       `docker buildx imagetools create` keeps the digests, so AKS runs the bytes the homelab
#       tested. Digests come from the homelab overlays (deploy/components/agathla-images,
#       deploy/overlays/agathla-search). Needs Docker logged in to git.agathla.com.
#
#   ./deploy/overlays/aks/images.sh build [acr-name]
#       Build all four from this checkout (docker buildx, linux/amd64) and push them to ACR: for
#       anyone who cloned the repo. Needs Docker and az. Then writes the new digests into
#       deploy/overlays/aks and deploy/overlays/aks-search, so the overlays pin what was built.
#       (Not `az acr build`: ACR Tasks is blocked on some subscriptions, TasksOperationsNotAllowed.)
#
# acr-name defaults to registryName in params/temupuffer.bicepparam.
set -euo pipefail
cd "$(dirname "$0")/../../.."

mode=${1:-}
acr=${2:-$(sed -nE "s/^param registryName = '([^']+)'.*/\1/p" deploy/overlays/aks/params/temupuffer.bicepparam)}
: "${acr:?no registry name}"
overlays=(deploy/overlays/aks/kustomization.yaml deploy/overlays/aks-search/kustomization.yaml)

# pin IMAGE DIGEST: set the digest under "newName: <registry-name>.azurecr.io/IMAGE" in the AKS overlays.
pin() {
  local f
  for f in "${overlays[@]}"; do
    awk -v img="$1" -v d="$2" '
      /newName:/ { hit = ($2 ~ ("/" img "$")) }
      hit && /digest:/ { sub(/sha256:[0-9a-f]+/, d); hit = 0 }
      { print }' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  done
}

case "$mode" in
  copy)
    az acr login -n "$acr" >/dev/null
    # Lines "newName: git.agathla.com/papi/<image>" followed by "digest: sha256:<hex>".
    pins=$(awk '/newName:/ {name=$2} /digest:/ {print name "@" $2}' \
      deploy/components/agathla-images/kustomization.yaml deploy/overlays/agathla-search/kustomization.yaml)
    for src in $pins; do
      image=${src%@*}; image=${image##*/}; digest=${src#*@}
      hex=${digest#sha256:}
      dst="$acr.azurecr.io/$image:sha-${hex:0:12}"
      echo "$src -> $dst"
      docker buildx imagetools create -t "$dst" "$src" >/dev/null
      got=$(docker buildx imagetools inspect "$dst" --format '{{json .Manifest.Digest}}' | tr -d '"')
      [[ $got == "$digest" ]] || { echo "digest changed: $got != $digest" >&2; exit 1; }
      pin "$image" "$digest"
    done
    echo "Copied $(wc -w <<<"$pins" | tr -d ' ') images into $acr.azurecr.io, digests unchanged."
    ;;
  build)
    az acr login -n "$acr" >/dev/null
    tag="src-$(git rev-parse --short HEAD)$(git diff --quiet HEAD -- db demo-app || echo -dirty)"
    for img in temupuffer-db:db temupuffer-console:db/ui temupuffer-search:demo-app temupuffer-search-ui:demo-app/ui; do
      name=${img%%:*}; ctx=${img#*:}
      echo "== $name ($ctx) -> $acr.azurecr.io/$name:$tag"
      docker buildx build --platform linux/amd64 -t "$acr.azurecr.io/$name:$tag" --push "$ctx"
      digest=$(az acr repository show -n "$acr" --image "$name:$tag" --query digest -o tsv)
      echo "   $digest"
      pin "$name" "$digest"
    done
    echo "Built 4 images in $acr.azurecr.io (tag $tag); digests pinned in ${overlays[*]}."
    ;;
  *)
    echo "usage: $0 copy|build [acr-name]" >&2
    exit 1
    ;;
esac
