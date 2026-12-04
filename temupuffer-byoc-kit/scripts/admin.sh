#!/usr/bin/env bash
# On my Mac: run one of the admin commands the bootstrap left as outputs.
#
#   temupuffer-byoc-kit/scripts/admin.sh                         list them
#   temupuffer-byoc-kit/scripts/admin.sh install_window_open     run one
#
# It prints the command before running it, so you see exactly what happens.
set -euo pipefail
rg=${RESOURCE_GROUP:-rg-temupuffer}
show() { az deployment group show -g "$rg" -n temupuffer-bootstrap --query "properties.outputs$1" -o tsv; }

name=${1:-}
if [ -z "$name" ]; then
  echo "Usage: admin.sh <name>. Outputs:"
  az deployment group show -g "$rg" -n temupuffer-bootstrap --query "keys(properties.outputs)" -o tsv | sed 's/^/  /'
  exit 1
fi
cmd=$(show ".$name.value")
[ -n "$cmd" ] || { echo "No output named $name. Run admin.sh with no argument to list them."; exit 1; }
echo "+ $cmd"
# eval, not $cmd: the commands quote arguments with spaces ("... RBAC Cluster Admin").
eval "$cmd"
