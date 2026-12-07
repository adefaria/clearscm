#!/bin/bash
################################################################################
#
# File:         certbot_cleanup.sh
# Revision:     1.0
# Description:  Perform cleanup after domain validation by removing the TXT
#               record on the domain created by certbot_authentication.sh
#
#               Domain validation is the process of validating you have control
#               over a domain. Services like Let's Encrypt can then issue you
#               domain validated TLS certificates for use to secure websites.
#
# See also:     https://developers.dreamhost.com/
#
# Crontab:      0 0 20 Jan,Apr,Jul,Oct * certbot renew
#
# Author:       Andrew@DeFaria.com
# Created:      Fri 04 Jun 2021 11:20:16 PDT
# Modified:     Mon Dec 07 2026
# Language:     Bash
#
# (c) Copyright 2021-2026, ClearSCM, Inc., all rights reserved
#
################################################################################
script_dir=$(dirname "$(readlink -f "$0")")
source "$script_dir/certbot_dreamhost.sh"

init_certbot_hook
load_dreamhost_key
resolve_dns_zone

# Remove a TXT record using DreamHost v1 API.
# Queries GET /v1/dns/{domain} first to obtain the exact canonical `value`
# required by DELETE /v1/dns/{domain}.
function removeTXT {
    log "Removing TXT record ${DH_RECORD_NAME}.${DH_ZONE} = $CERTBOT_VALIDATION"

    if ! dreamhost_api_request "GET" "/dns/${DH_ZONE}?name=${DH_RECORD_NAME}&type=TXT"; then
        exit 1
    fi

    if [ "$DH_HTTP_CODE" != "200" ]; then
        log "ERROR: Failed to list DNS records (HTTP $DH_HTTP_CODE): $DH_RESPONSE_BODY"
        exit 1
    fi

    local canonical_value
    canonical_value=$(echo "$DH_RESPONSE_BODY" | jq -r \
        --arg name "$DH_RECORD_NAME" \
        --arg content "$CERTBOT_VALIDATION" \
        '.data[] | select(.type == "TXT" and .name == $name and (.fields.content == $content or .value == $content)) | .value' \
        | head -n 1)

    if [ -z "$canonical_value" ]; then
        log "WARNING: No matching TXT record found for ${DH_RECORD_NAME}.${DH_ZONE} with content=$CERTBOT_VALIDATION"
        return 0
    fi

    local payload
    payload=$(jq -n \
        --arg name "$DH_RECORD_NAME" \
        --arg value "$canonical_value" \
        '{record: {name: $name, type: "TXT", value: $value}}')

    if ! dreamhost_api_request "DELETE" "/dns/${DH_ZONE}" "$payload"; then
        exit 1
    fi

    log "HTTP $DH_HTTP_CODE Response = $DH_RESPONSE_BODY"

    if [ "$DH_HTTP_CODE" != "200" ] && [ "$DH_HTTP_CODE" != "202" ]; then
        log "ERROR: Failed to delete TXT record (HTTP $DH_HTTP_CODE)"
        exit 1
    fi
} # removeTXT

removeTXT

# Removal is asynchronous, no need to wait around though...
