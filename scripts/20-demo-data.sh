#!/usr/bin/env bash
# Demo data for Dependency-Track:
#  1. change the admin password on first login (stored in .secrets/dt-admin-password)
#  2. enable OSV (Debian, PyPI, Go), otherwise there are hardly any findings for container images
#  3. create SBOMs of three older public images with syft (CycloneDX 1.6!)
#  4. upload SBOMs, wait for the OSV mirror, re-analyze, print metrics
source "$(dirname "$0")/lib.sh"
mkdir -p "$SECRETS_DIR" && chmod 700 "$SECRETS_DIR"
SBOM_DIR="$REPO_DIR/sboms"; mkdir -p "$SBOM_DIR"
command -v syft >/dev/null || die "syft missing (e.g. brew install syft)"

# Images for the demo: older versions -> many findings
IMAGES=(
  "nginx|1.25.3|docker.io/library/nginx:1.25.3"
  "postgres|14.10|docker.io/library/postgres:14.10"
  "python|3.9-slim-bullseye|docker.io/library/python:3.9-slim-bullseye"
)

# --- 1. Admin password ----------------------------------------------------
if [[ ! -f "$DT_ADMIN_PW_FILE" ]]; then
  (umask 077; openssl rand -base64 18 | tr -d '/+=' > "$DT_ADMIN_PW_FILE")
  NEWPW=$(cat "$DT_ADMIN_PW_FILE")
  log "changing initial admin password (admin/admin)"
  "${DT_CURL[@]}" -o /dev/null -X POST "$DT/api/v1/user/forceChangePassword" \
    --data-urlencode username=admin --data-urlencode password=admin \
    --data-urlencode "newPassword=$NEWPW" --data-urlencode "confirmPassword=$NEWPW" \
    || { rm -f "$DT_ADMIN_PW_FILE"; die "password change failed"; }
  log "new admin password stored in .secrets/dt-admin-password"
fi
DT_TOKEN=$(dt_token)

# --- 2. OSV ----------------------------------------------------------------
# DT 5 configures data sources via the v2 extension API. Only the ecosystems that appear in the SBOMs:
# with npm (> 200,000 OSV entries) the mirror would take more than an hour.
log "enabling OSV (Debian, PyPI, Go)"
dt_api -o /dev/null -H 'Content-Type: application/json' -X PUT \
  "$DT/api/v2/extension-points/vuln-data-source/extensions/osv/config" \
  -d '{"config":{"dataUrl":"https://storage.googleapis.com/osv-vulnerabilities","enabled":true,
       "ecosystems":["Debian","PyPI","Go"],"aliasSyncEnabled":false,"incrementalMirroringEnabled":true}}'
dt_api -o /dev/null -X POST "$DT/api/v2/vuln-data-sources/osv/mirror-runs" 2>/dev/null \
  || log "OSV mirror already running"

# --- 3. SBOMs --------------------------------------------------------------
for entry in "${IMAGES[@]}"; do
  IFS='|' read -r name ver image <<<"$entry"
  out="$SBOM_DIR/$name-$ver.cdx.json"
  if [[ ! -f "$out" ]]; then
    log "syft $image"
    # DT 5.0.4 rejects CycloneDX 1.7 (syft default) -> @1.6. Remove file entries, keep only packages.
    syft -q "registry:$image" -o cyclonedx-json@1.6 | jq '.components |= map(select(.type != "file"))' > "$out"
  fi
done

# --- 4. Upload -------------------------------------------------------------
TOKENS=()
for entry in "${IMAGES[@]}"; do
  IFS='|' read -r name ver image <<<"$entry"
  log "upload $name $ver"
  t=$(dt_api -X POST "$DT/api/v1/bom" -F autoCreate=true --form-string "projectName=$name" \
      --form-string "projectVersion=$ver" -F "bom=@$SBOM_DIR/$name-$ver.cdx.json" | jq -r .token)
  TOKENS+=("$t")
done
for t in "${TOKENS[@]}"; do
  until [[ "$(dt_api "$DT/api/v1/event/token/$t" | jq -r .processing)" == false ]]; do sleep 5; done
done
log "BOMs processed"

log "waiting for OSV mirror (typically 15-20 min)"
until [[ "$(dt_api "$DT/api/v2/vuln-data-sources/osv/mirror-runs/latest" | jq -r .status)" =~ ^(COMPLETED|FAILED)$ ]]; do
  sleep 30; DT_TOKEN=$(dt_token)
done
log "OSV mirror: $(dt_api "$DT/api/v2/vuln-data-sources/osv/mirror-runs/latest" | jq -r .status)"

for uuid in $(dt_api "$DT/api/v1/project" | jq -r '.[].uuid'); do
  t=$(dt_api -X POST "$DT/api/v1/finding/project/$uuid/analyze" | jq -r .token)
  until [[ "$(dt_api "$DT/api/v1/event/token/$t" | jq -r .processing)" == false ]]; do sleep 5; done
  dt_api -o /dev/null "$DT/api/v1/metrics/project/$uuid/refresh" || true
done
sleep 15
dt_api "$DT/api/v1/project" | jq -r '.[] | "\(.name) \(.version)\tcomponents=\(.metrics.components) vulns=\(.metrics.vulnerabilities) critical=\(.metrics.critical) high=\(.metrics.high)"'
log "done. UI: $DT (admin / .secrets/dt-admin-password)"
