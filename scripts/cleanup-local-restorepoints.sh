#!/usr/bin/env bash
# Deletes the LOCAL restore points of the demo namespace (RestorePointContents without an export label).
# Exports stay. Background: the policy runs @onDemand, where Kasten allows no retention, and local
# snapshots are worthless after an in-place restore anyway (deleted together with the volumes).
# Usage: scripts/cleanup-local-restorepoints.sh [--yes]
source "$(dirname "$0")/lib.sh"

SEL="k10.kasten.io/appNamespace=${NAMESPACE},!k10.kasten.io/exportProfile"
LIST=$(k get "$KRPC" -l "$SEL" -o name)
[[ -n "$LIST" ]] || { log "no local restore points"; exit 0; }
echo "Will be deleted (including their VolumeSnapshots):"; echo "$LIST" | sed 's/^/  /'
if [[ "${1:-}" != --yes ]]; then
  read -r -p "Delete? [y/N] " a; [[ "$a" =~ ^[yY]$ ]] || { echo "Aborted."; exit 1; }
fi
k delete $LIST
log "deleted. Remaining restore points:"
k get "$KRP" -n "$NAMESPACE" -L k10.kasten.io/exportProfile
