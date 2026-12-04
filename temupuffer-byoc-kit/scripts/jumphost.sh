#!/usr/bin/env bash
# On my Mac: reach the jump host with my Entra user.
#
#   temupuffer-byoc-kit/scripts/jumphost.sh copy    copy the kit to the jump host (~/temupuffer-byoc-kit)
#   temupuffer-byoc-kit/scripts/jumphost.sh ssh     sign in, then: cd temupuffer-byoc-kit
#
# Needs: az extension add -n ssh (once). Each run gets a fresh Entra SSH certificate (~1 hour).
set -euo pipefail
kit="$(cd "$(dirname "$0")/.." && pwd)"
admin="$kit/scripts/admin.sh"

# az ssh writes a fresh key + Entra certificate here each time. Remove the old one first, or
# ssh-keygen stops to ask "Overwrite (y/n)?". (az also says to delete it after use.)
fresh_key() { rm -rf "$HOME/.ssh/az_ssh_config/${RESOURCE_GROUP:-rg-temupuffer}-vm-temupuffer-jump"; }

case "${1:-}" in
  copy)
    fresh_key
    "$admin" jumphost_scp_config >/dev/null
    host=$(awk '/^Host /{print $2; exit}' ~/.ssh/temupuffer-jump)
    # The trailing ":" matters: without it scp copies to a local folder named like the host.
    scp -q -F ~/.ssh/temupuffer-jump -r "$kit" "$host:"
    echo "Copied the kit to the jump host. Next: temupuffer-byoc-kit/scripts/jumphost.sh ssh"
    ;;
  ssh)
    fresh_key
    "$admin" jumphost_ssh
    ;;
  *)
    sed -n '2,7p' "$0"
    exit 1
    ;;
esac
