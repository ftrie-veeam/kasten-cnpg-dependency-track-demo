#!/usr/bin/env bash
# Read-only checks before the installation. Changes nothing in the cluster.
source "$(dirname "$0")/lib.sh"

ok()   { echo "  [ok]   $*"; }
warn() { echo "  [warn] $*"; }
fail() { echo "  [FAIL] $*"; FAILED=1; }
FAILED=0

echo "== Cluster"
k get nodes -o wide | sed 's/^/  /'
echo "  Context: $KUBE_CONTEXT. Is this the right cluster? (all scripts use this context)"

echo "== Tools"
for t in kubectl helm jq curl envsubst openssl; do
  command -v "$t" >/dev/null && ok "$t" || fail "$t missing"
done
command -v syft >/dev/null && ok "syft $(syft version 2>/dev/null | awk '/^Version/{print $2}')" \
  || warn "syft missing (needed for 20-demo-data.sh, e.g. brew install syft)"

echo "== Kasten"
KVER=$(hlm ls -n "$KASTEN_NAMESPACE" -o json | jq -r '.[] | select(.chart|startswith("k10-")) | .app_version')
[[ -n "$KVER" ]] && ok "Kasten $KVER in $KASTEN_NAMESPACE" || fail "no Kasten release (k10) in $KASTEN_NAMESPACE"
TAG=$(kasten_tools_tag)
if ghcr_tags | grep -qx "$TAG"; then ok "kasten-tools:$TAG exists in ghcr"
else
  fail "kasten-tools:$TAG not in ghcr. Set KASTEN_TOOLS_TAG in config.env, available 9.0.x tags: $(ghcr_tags | grep '^9\.0\.' | sort -V | tr '\n' ' ')"
fi
if [[ "$KVER" =~ ^9\.0\.([0-9]+)$ ]] && (( BASH_REMATCH[1] < 10 )); then
  warn "Kasten < 9.0.10: the blueprint's restorePrehook is ignored. Delete the CNPG cluster CR manually before every restore."
fi
k -n "$KASTEN_NAMESPACE" get profiles.config.kio.kasten.io "$EXPORT_PROFILE" >/dev/null 2>&1 \
  && ok "location profile $EXPORT_PROFILE: $(k -n "$KASTEN_NAMESPACE" get profiles.config.kio.kasten.io "$EXPORT_PROFILE" -o jsonpath='{.status.validation}')" \
  || fail "location profile $EXPORT_PROFILE not found (kubectl -n $KASTEN_NAMESPACE get profiles)"

echo "== Storage"
PROV=$(k get sc "$STORAGE_CLASS" -o jsonpath='{.provisioner}' 2>/dev/null || true)
[[ -n "$PROV" ]] && ok "StorageClass $STORAGE_CLASS ($PROV)" || fail "StorageClass $STORAGE_CLASS missing"
VSC=$(k get volumesnapshotclass -o json | jq -r --arg d "$PROV" \
  '.items[] | select(.driver==$d and .metadata.annotations["k10.kasten.io/is-snapshot-class"]=="true") | .metadata.name' | head -1)
if [[ -n "$VSC" ]]; then
  ok "VolumeSnapshotClass $VSC (Kasten-annotated)"
  if [[ "$PROV" == driver.longhorn.io && "$(k get volumesnapshotclass "$VSC" -o jsonpath='{.parameters.type}')" == snap ]]; then
    warn "Longhorn VSC type=snap: the snapshot lives INSIDE the volume and disappears with it."
    warn "  The in-place restore deletes the PVCs -> ALWAYS restore from the EXPORTED restore point."
  fi
else
  fail "no VolumeSnapshotClass with k10.kasten.io/is-snapshot-class=true for $PROV"
fi
if [[ "$PROV" == driver.longhorn.io ]]; then
  k -n longhorn-system get nodes.longhorn.io -o json | jq -r '.items[] | .metadata.name as $n
    | .status.conditions[] | select(.type=="NFSClientInstalled") | "\($n) NFSClientInstalled=\(.status)"' \
    | sed 's/^/  [info] /'
  echo "  [info] RWX functional test: scripts/01-rwx-test.sh"
fi

echo "== Ingress"
k get ingressclass "$INGRESS_CLASS" >/dev/null 2>&1 && ok "IngressClass $INGRESS_CLASS" \
  || fail "IngressClass $INGRESS_CLASS missing (kubectl get ingressclass)"
if [[ -z "${DT_INGRESS_IP:-}" ]]; then
  if host "$DT_HOSTNAME" >/dev/null 2>&1 || dig +short "$DT_HOSTNAME" | grep -q .; then ok "DNS $DT_HOSTNAME resolves"
  else warn "DNS $DT_HOSTNAME does not resolve. Create a DNS entry or set DT_INGRESS_IP"; fi
fi

echo "== CNPG"
REL=$(k get crd clusters.postgresql.cnpg.io -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}' 2>/dev/null || true)
RNS=$(k get crd clusters.postgresql.cnpg.io -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-namespace}' 2>/dev/null || true)
OP=$(k get deploy -A -l app.kubernetes.io/name=cloudnative-pg -o name 2>/dev/null | head -1)
if [[ -z "$REL" ]]; then ok "no CNPG CRDs yet, the operator will be installed fresh"
elif [[ -n "$OP" && "$REL" == "$CNPG_OPERATOR_RELEASE" ]]; then ok "CNPG operator already running (release $REL/$RNS). 10-install.sh updates it via helm upgrade"
elif [[ -n "$OP" ]]; then ok "CNPG operator already running ($OP, release $REL/$RNS). 10-install.sh skips the operator install"
else
  warn "CNPG CRDs exist without an operator (release $REL in $RNS)."
  [[ "$REL" != "$CNPG_OPERATOR_RELEASE" || "$RNS" != "$CNPG_OPERATOR_NAMESPACE" ]] \
    && fail "set CNPG_OPERATOR_RELEASE=$REL and CNPG_OPERATOR_NAMESPACE=$RNS, otherwise helm aborts with 'invalid ownership metadata'"
fi

echo "== Namespace"
k get ns "$NAMESPACE" >/dev/null 2>&1 && warn "namespace $NAMESPACE already exists" || ok "namespace $NAMESPACE does not exist yet"

(( FAILED == 0 )) && echo "Preflight OK." || { echo "Preflight has errors."; exit 1; }
