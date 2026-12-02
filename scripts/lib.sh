# Shared helpers for all scripts. Sourced, not executed.
# shellcheck shell=bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRETS_DIR="$REPO_DIR/.secrets"
CONFIG_FILE="${CONFIG_FILE:-$REPO_DIR/config.env}"

if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "Missing $CONFIG_FILE. Start with: cp config.env.example config.env" >&2
  exit 1
fi
set -a
# shellcheck disable=SC1090
source "$CONFIG_FILE"
set +a

# Always pass the context explicitly, never depend on the current context.
k()    { kubectl --context "$KUBE_CONTEXT" "$@"; }
hlm()  { helm --kube-context "$KUBE_CONTEXT" "$@"; }
ts()   { date +%T; }
log()  { echo "$(ts) $*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }

# Full Kasten resource names: short names like "backupaction" may resolve to other APIs.
KRA=restoreactions.actions.kio.kasten.io
KBA=backupactions.actions.kio.kasten.io
KRUN=runactions.actions.kio.kasten.io
KRP=restorepoints.apps.kio.kasten.io
KRPC=restorepointcontents.apps.kio.kasten.io
KPOL=policies.config.kio.kasten.io
CNPG=clusters.postgresql.cnpg.io

# Render a template with an EXPLICIT variable list (the blueprint contains its own ${VAR} shell variables).
render() {
  local file="$1"; shift
  local vars=""; for v in "$@"; do vars+="\${$v} "; done
  envsubst "$vars" < "$file"
}

# Determine the kasten-tools tag: config value, otherwise Kasten app version from helm.
kasten_tools_tag() {
  if [[ -n "${KASTEN_TOOLS_TAG:-}" ]]; then echo "$KASTEN_TOOLS_TAG"; return; fi
  hlm ls -n "$KASTEN_NAMESPACE" -o json | jq -r '.[] | select(.chart|startswith("k10-")) | .app_version'
}

ghcr_tags() {
  local token
  token=$(curl -fsSL "https://ghcr.io/token?scope=repository:kastenhq/blueprint-ai/kasten-tools:pull" | jq -r .token)
  curl -fsSL -H "Authorization: Bearer $token" https://ghcr.io/v2/kastenhq/blueprint-ai/kasten-tools/tags/list | jq -r '.tags[]'
}

# --- Dependency-Track API -------------------------------------------------
DT="http://${DT_HOSTNAME}"
DT_CURL=(curl -fsS)
if [[ -n "${DT_INGRESS_IP:-}" ]]; then DT_CURL+=(--resolve "${DT_HOSTNAME}:80:${DT_INGRESS_IP}"); fi
DT_ADMIN_PW_FILE="$SECRETS_DIR/dt-admin-password"

dt_token() {
  [[ -f "$DT_ADMIN_PW_FILE" ]] || die "No $DT_ADMIN_PW_FILE. Run scripts/20-demo-data.sh first."
  "${DT_CURL[@]}" -X POST "$DT/api/v1/user/login" \
    --data-urlencode username=admin --data-urlencode "password=$(cat "$DT_ADMIN_PW_FILE")"
}
dt_api() { "${DT_CURL[@]}" -H "Authorization: Bearer $DT_TOKEN" "$@"; }

# Newest restore point of the app namespace. Argument: export|local
newest_restorepoint() {
  local sel='k10.kasten.io/exportProfile'
  [[ "$1" == local ]] && sel='!k10.kasten.io/exportProfile'
  k get "$KRP" -n "$NAMESPACE" -l "$sel" --sort-by=.metadata.creationTimestamp \
    -o jsonpath='{.items[-1:].metadata.name}'
}
