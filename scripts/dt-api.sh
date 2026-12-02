#!/usr/bin/env bash
# Small wrapper around the Dependency-Track REST API with login from .secrets/dt-admin-password.
# Examples:
#   scripts/dt-api.sh /api/v1/project | jq -r '.[].name'
#   scripts/dt-api.sh -X DELETE /api/v1/project/<uuid>
source "$(dirname "$0")/lib.sh"
DT_TOKEN=$(dt_token)
args=(); for a in "$@"; do [[ "$a" == /api/* ]] && args+=("$DT$a") || args+=("$a"); done
dt_api "${args[@]}"
