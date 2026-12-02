#!/usr/bin/env bash
# In-place restore of the demo namespace from the newest EXPORTED restore point, with timing.
# Usage: scripts/restore.sh [restorepoint-name]
#
# ALWAYS from the export, never from the local restore point: the blueprint's restorePrehook and the
# in-place restore delete the PVCs, and deleting a volume also deletes all of its snapshots. A restore
# from the local RP therefore hangs. Only the export is independent of the volumes.
source "$(dirname "$0")/lib.sh"

RP=${1:-$(newest_restorepoint export)}
[[ -n "$RP" ]] || die "no exported restore point in $NAMESPACE"
log "restore point: $RP"
START=$(date +%s)
RA=$(k create -o name -f - <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RestoreAction
metadata:
  generateName: restore-${NAMESPACE}-
  namespace: ${NAMESPACE}
spec:
  subject:
    apiVersion: apps.kio.kasten.io/v1alpha1
    kind: RestorePoint
    name: ${RP}
    namespace: ${NAMESPACE}
  targetNamespace: ${NAMESPACE}
  # Without this, Kasten restores the CNPG cluster CR only after waiting for the deployments,
  # which never become ready without a DB. In the UI: "Don't wait for workloads to be ready".
  skipWaitForWorkloadReady: true
EOF
)
log "created $RA"

ui_up=""
while true; do
  st=$(k -n "$NAMESPACE" get "$RA" -o jsonpath='{.status.state}' 2>/dev/null || true)
  if [[ -z "$ui_up" ]] && (( $(date +%s) - START > 60 )) \
     && "${DT_CURL[@]}" -m 3 -o /dev/null "$DT/api/version" 2>/dev/null; then
    log "DT API reachable again after $(( $(date +%s) - START ))s"; ui_up=1
  fi
  case "$st" in Complete|Failed) break;; esac
  sleep 5
done
log "$RA $st after $(( $(date +%s) - START ))s"
[[ "$st" == Complete ]] || { k -n "$NAMESPACE" get "$RA" -o jsonpath='{.status.error.message}'; echo; exit 1; }

k -n "$NAMESPACE" get "$CNPG",pods,pvc -L cnpg.io/instanceRole
PRIMARY=$(k -n "$NAMESPACE" get pods -l "cnpg.io/cluster=$DB_CLUSTER,cnpg.io/instanceRole=primary" -o jsonpath='{.items[0].metadata.name}')
echo "--- replication from $PRIMARY:"
k -n "$NAMESPACE" exec "$PRIMARY" -c postgres -- psql -U postgres -At -c "select application_name, state from pg_stat_replication;"
