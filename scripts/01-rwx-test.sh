#!/usr/bin/env bash
# RWX functional test: a PVC with ReadWriteMany, two pods on two different nodes.
# Creates the namespace if needed and deletes the test objects afterwards.
source "$(dirname "$0")/lib.sh"

mapfile_nodes() { k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'; }
NODES=($(mapfile_nodes))
(( ${#NODES[@]} >= 2 )) || die "at least 2 nodes required for the test"
export RWX_NODE_1="${RWX_NODE_1:-${NODES[0]}}" RWX_NODE_2="${RWX_NODE_2:-${NODES[1]}}"
log "test on $RWX_NODE_1 and $RWX_NODE_2 with StorageClass $STORAGE_CLASS"

k get ns "$NAMESPACE" >/dev/null 2>&1 || k create namespace "$NAMESPACE"
MANIFEST=$(render "$REPO_DIR/manifests/rwx-test.yaml" NAMESPACE STORAGE_CLASS RWX_NODE_1 RWX_NODE_2)
cleanup() { echo "$MANIFEST" | k delete -f - --ignore-not-found --wait=true >/dev/null; log "test objects deleted"; }
trap cleanup EXIT

echo "$MANIFEST" | k apply -f -
k -n "$NAMESPACE" wait pod rwx-test-1 rwx-test-2 --for=condition=Ready --timeout=180s
for p in rwx-test-1 rwx-test-2; do
  out=$(k -n "$NAMESPACE" exec "$p" -- sh -c 'cat /data/node1.txt /data/node2.txt')
  [[ "$out" == *from-node1*from-node2* ]] || die "$p does not see both files: $out"
  log "$p sees both files: $(echo $out)"
done
log "RWX OK"
