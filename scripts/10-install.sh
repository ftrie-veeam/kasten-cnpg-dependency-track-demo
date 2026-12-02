#!/usr/bin/env bash
# Installs CNPG operator, CNPG cluster, Dependency-Track, Kasten blueprint/binding and the policy.
# Idempotent: existing resources are updated (apply / helm upgrade --install).
source "$(dirname "$0")/lib.sh"
mkdir -p "$SECRETS_DIR" && chmod 700 "$SECRETS_DIR"

log "context $KUBE_CONTEXT, namespace $NAMESPACE"

# --- 1. CNPG operator -----------------------------------------------------
helm repo add cloudnative-pg https://cloudnative-pg.github.io/charts >/dev/null 2>&1 || true
helm repo add dependency-track https://dependencytrack.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update cloudnative-pg dependency-track >/dev/null
if k get deploy -A -l app.kubernetes.io/name=cloudnative-pg -o name | grep -q . \
   && ! hlm status "$CNPG_OPERATOR_RELEASE" -n "$CNPG_OPERATOR_NAMESPACE" >/dev/null 2>&1; then
  log "a CNPG operator outside release $CNPG_OPERATOR_RELEASE is already running, skipping"
else
  log "CNPG operator: chart $CNPG_CHART_VERSION, release $CNPG_OPERATOR_RELEASE"
  hlm upgrade --install "$CNPG_OPERATOR_RELEASE" cloudnative-pg/cloudnative-pg \
    -n "$CNPG_OPERATOR_NAMESPACE" --create-namespace --version "$CNPG_CHART_VERSION" --wait --timeout 5m
fi

# --- 2. Namespace and secrets ---------------------------------------------
k get ns "$NAMESPACE" >/dev/null 2>&1 || k create namespace "$NAMESPACE"

if [[ -z "${DB_PASSWORD:-}" ]]; then
  [[ -f "$SECRETS_DIR/db-password" ]] || openssl rand -base64 24 | tr -d '/+=' > "$SECRETS_DIR/db-password"
  DB_PASSWORD=$(cat "$SECRETS_DIR/db-password")
fi
k -n "$NAMESPACE" create secret generic "$DB_CLUSTER" --type=kubernetes.io/basic-auth \
  --from-literal=username="$DB_USER" --from-literal=password="$DB_PASSWORD" \
  --dry-run=client -o yaml | k apply -f -

# Create the KEK only once: DT encrypts secrets in the DB with it. A new KEK makes them unreadable.
if ! k -n "$NAMESPACE" get secret dependency-track-secret-management >/dev/null 2>&1; then
  log "creating KEK secret dependency-track-secret-management"
  k -n "$NAMESPACE" create secret generic dependency-track-secret-management \
    --from-literal=kek="$(openssl rand -base64 32)"
fi

# --- 3. CNPG cluster ------------------------------------------------------
render "$REPO_DIR/manifests/cnpg-cluster.yaml" \
  NAMESPACE DB_CLUSTER PG_IMAGE DB_STORAGE_SIZE STORAGE_CLASS DB_NAME DB_USER | k apply -f -
log "waiting for CNPG cluster $DB_CLUSTER"
k -n "$NAMESPACE" wait "$CNPG/$DB_CLUSTER" --for=condition=Ready --timeout=10m

# --- 4. Dependency-Track --------------------------------------------------
VALUES=$(mktemp); trap 'rm -f "$VALUES"' EXIT
render "$REPO_DIR/manifests/dt-values.yaml" \
  DB_CLUSTER DB_NAME DT_STORAGE_SIZE STORAGE_CLASS DT_HOSTNAME INGRESS_CLASS > "$VALUES"
log "Dependency-Track: chart $DT_CHART_VERSION"
hlm upgrade --install "$DT_RELEASE" dependency-track/dependency-track --version "$DT_CHART_VERSION" \
  -n "$NAMESPACE" -f "$VALUES" --wait --timeout 15m

# --- 5. Kasten blueprint, binding, policy ---------------------------------
export KASTEN_TOOLS_TAG; KASTEN_TOOLS_TAG=$(kasten_tools_tag)
ghcr_tags | grep -qx "$KASTEN_TOOLS_TAG" || die "kasten-tools:$KASTEN_TOOLS_TAG does not exist in ghcr (see 00-preflight.sh)"
log "blueprint with kasten-tools:$KASTEN_TOOLS_TAG"
render "$REPO_DIR/kasten/blueprint.yaml" KASTEN_TOOLS_TAG | k apply -f -
k apply -f "$REPO_DIR/kasten/blueprintbinding.yaml"
# Create the policy only once: Kasten adds a migrationToken/receiveString to the export action.
# A repeated apply replaces the action list and discards it (relevant for imports on other clusters).
if k -n "$KASTEN_NAMESPACE" get "$KPOL" "$POLICY_NAME" >/dev/null 2>&1; then
  log "policy $POLICY_NAME already exists, unchanged (to change it: edit in the UI or delete + re-create)"
else
  render "$REPO_DIR/manifests/policy.yaml" \
    POLICY_NAME KASTEN_NAMESPACE EXPORT_PROFILE NAMESPACE | k create -f -
fi
sleep 5
log "policy validation: $(k -n "$KASTEN_NAMESPACE" get "$KPOL" "$POLICY_NAME" -o jsonpath='{.status.validation}')"

k -n "$NAMESPACE" get "$CNPG",deploy,pvc,ingress
log "done. Next: scripts/20-demo-data.sh"
