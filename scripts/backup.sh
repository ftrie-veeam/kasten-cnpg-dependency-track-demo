#!/usr/bin/env bash
# Runs the policy once (like "Run Once" in the UI) and reports times, snapshots and blueprint hooks.
source "$(dirname "$0")/lib.sh"

START=$(date +%s)
RUN=$(k create -o jsonpath='{.metadata.name}' -f - <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata:
  generateName: run-${POLICY_NAME}-
  namespace: ${KASTEN_NAMESPACE}
spec:
  subject:
    kind: Policy
    name: ${POLICY_NAME}
    namespace: ${KASTEN_NAMESPACE}
EOF
)
log "RunAction $RUN"
bk_done=""
while true; do
  if [[ -z "$bk_done" ]]; then
    bst=$(k -n "$NAMESPACE" get "$KBA" -l "k10.kasten.io/runActionName=$RUN" \
      -o jsonpath='{.items[0].status.state}' 2>/dev/null || true)
    case "$bst" in Complete|Failed) log "local backup $bst after $(( $(date +%s)-START ))s"; bk_done=1;; esac
  fi
  rst=$(k -n "$KASTEN_NAMESPACE" get "$KRUN" "$RUN" -o jsonpath='{.status.state}')
  case "$rst" in Complete|Failed) break;; esac
  sleep 5
done
log "RunAction (backup + export) $rst after $(( $(date +%s)-START ))s"

echo "--- restore points of this run:"
k get "$KRP" -n "$NAMESPACE" -l "k10.kasten.io/runActionName=$RUN" -L k10.kasten.io/exportProfile
echo "--- VolumeSnapshots (expected: replica PVC + file storage, NO primary PVC):"
k get volumesnapshot -n "$NAMESPACE" --sort-by=.metadata.creationTimestamp \
  -o custom-columns=NAME:.metadata.name,READY:.status.readyToUse,SOURCEPVC:.spec.source.persistentVolumeClaimName | tail -n 2
echo "--- blueprint hooks:"
k logs -n "$KASTEN_NAMESPACE" -l component=kanister --tail=5000 | grep -oE '"Pod_Out":"[^"]*WAL replay[^"]*"' | uniq | tail -n 4
[[ "$rst" == Complete ]]
