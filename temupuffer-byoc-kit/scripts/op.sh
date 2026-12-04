#!/usr/bin/env bash
# On the jump host, from the kit's root: TemuOperations without long kubectl commands.
#
#   scripts/op.sh restart <target>              ops proposes a restart
#   scripts/op.sh scale <target> <replicas>     ops proposes a new replica count
#   scripts/op.sh upgrade <target> <image>      ops proposes an image (<acr>.azurecr.io/...@sha256:...)
#   scripts/op.sh approve <name>                I approve, then it waits for the result
#   scripts/op.sh list                          every operation and its state
#   scripts/op.sh show <name>                   one operation, with its events
#
# <target> is query, indexer or console. Each command acts as the identity that would really do
# it: ops proposes, I approve (my own Entra sign-in, a device code the first time).
set -euo pipefail
cd "$(dirname "$0")/.."
# Sign in as an identity quietly; show what az said only if it fails. For me, keep az's messages:
# a device code to enter (first time, or after the sign-in expires) must be seen.
as() {
  if [ "$1" = me ]; then source scripts/act-as.sh me >/dev/null; return; fi
  local log; log=$(mktemp)
  source scripts/act-as.sh "$1" >"$log" 2>&1 || { cat "$log"; rm -f "$log"; exit 1; }
  rm -f "$log"
}

propose() {   # propose <operation> <target> [extra spec fields]
  as ops
  local name
  name=$(kubectl create -o jsonpath='{.metadata.name}' -f - <<EOF
apiVersion: temupuffer.dev/v1alpha1
kind: TemuOperation
metadata: {generateName: op-, namespace: temupuffer}
spec: {operation: $1, target: $2${3:+, $3}}
EOF
)
  echo "Proposed $name ($1 $2). To approve it: scripts/op.sh approve $name"
}

case "${1:-}" in
  restart) propose Restart "${2:?target: query, indexer or console}" ;;
  scale)   propose Scale "${2:?target}" "replicas: ${3:?replicas}" ;;
  upgrade) propose Upgrade "${2:?target}" "image: \"${3:?image}\"" ;;
  approve)
    name=${2:?usage: op.sh approve <name>}
    as me
    kubectl -n temupuffer patch temuoperation "$name" --type=merge -p '{"spec":{"approved":true}}' >/dev/null
    echo "Approved $name. Waiting for the agent..."
    for _ in $(seq 1 180); do
      state=$(kubectl -n temupuffer get temuoperation "$name" -o jsonpath='{.status.state}')
      [ "$state" = SUCCESS ] || [ "$state" = FAILED ] && break
      sleep 5
    done
    kubectl -n temupuffer get temuoperation "$name" -o jsonpath='{.status.state}: {.status.message}{"\n"}'
    ;;
  list) as ops; kubectl -n temupuffer get temuoperations ;;
  show) as ops; kubectl -n temupuffer describe temuoperation "${2:?usage: op.sh show <name>}" ;;
  *) sed -n '2,12p' "$0"; exit 1 ;;
esac
