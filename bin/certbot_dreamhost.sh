#!/bin/bash
################################################################################
#
# File:         certbot_dreamhost.sh
# Revision:     1.0
# Description:  Shared helper functions for certbot DNS-01 hooks using the
#               DreamHost v1 API (https://developers.dreamhost.com/).
#
# Language:     Bash
#
# (c) Copyright 2021-2026, ClearSCM, Inc., all rights reserved
#
################################################################################

DREAMHOST_API_BASE="https://api.dreamhost.com/v1"
CERTDIR="${CERTDIR:-/System/Certificates}"

mkdir -p "$CERTDIR/logs"

function init_certbot_hook {
    local script_name
    script_name=$(basename "$0")
    logfile="$CERTDIR/logs/${script_name}.log"
    rm -f "$logfile"

    log "Starting $0"

    if [ -z "$CERTBOT_DOMAIN" ]; then
        log "CERTBOT_DOMAIN not passed in!"
        exit 1
    fi
    log "CERTBOT_DOMAIN = $CERTBOT_DOMAIN"

    if [ -z "$CERTBOT_VALIDATION" ]; then
        log "CERTBOT_VALIDATION not passed in!"
        exit 1
    fi
    log "CERTBOT_VALIDATION = $CERTBOT_VALIDATION"
}

function log {
    echo "$1" >> "$logfile"
}

# Load DreamHost API key (requires dns:read and dns:write permissions).
# Checks DREAMHOST_API_KEY env var, then /etc/letsencrypt/dreamhost.key,
# then $CERTDIR/dreamhost.key.
function load_dreamhost_key {
    if [ -n "$DREAMHOST_API_KEY" ]; then
        return 0
    fi

    local key_file
    for key_file in /etc/letsencrypt/dreamhost.key "$CERTDIR/dreamhost.key"; do
        if [ -r "$key_file" ]; then
            DREAMHOST_API_KEY=$(tr -d '[:space:]' < "$key_file")
            if [ -n "$DREAMHOST_API_KEY" ]; then
                return 0
            fi
        fi
    done

    log "ERROR: DreamHost API key not configured."
    log "Create a v1 API key with dns:read and dns:write permissions in the DreamHost panel"
    log "and save it to /etc/letsencrypt/dreamhost.key (chmod 600) or set DREAMHOST_API_KEY."
    exit 1
}

# Perform an HTTP request against the DreamHost v1 API.
# Sets DH_HTTP_CODE and DH_RESPONSE_BODY.
function dreamhost_api_request {
    local method="$1"
    local path="$2"
    local body="$3"
    local tmp_body
    tmp_body=$(mktemp)

    local -a curl_args=(
        -sS
        -o "$tmp_body"
        -w "%{http_code}"
        -X "$method"
        -H "Authorization: Bearer $DREAMHOST_API_KEY"
        -H "Accept: application/json"
    )

    if [ -n "$body" ]; then
        curl_args+=(
            -H "Content-Type: application/json"
            -H "Idempotency-Key: $(uuidgen)"
            -d "$body"
        )
    fi

    DH_HTTP_CODE=$(curl "${curl_args[@]}" "${DREAMHOST_API_BASE}${path}")
    local curl_rc=$?
    DH_RESPONSE_BODY=$(cat "$tmp_body")
    rm -f "$tmp_body"

    if [ $curl_rc -ne 0 ]; then
        log "ERROR: curl failed with exit code $curl_rc for $method $path"
        return 1
    fi
    return 0
}

# Resolve CERTBOT_DOMAIN into DreamHost DNS zone (DH_ZONE) and relative
# challenge record name (DH_RECORD_NAME).
function resolve_dns_zone {
    local candidate="$CERTBOT_DOMAIN"
    local prefix=""

    while [[ "$candidate" == *.* ]]; do
        if ! dreamhost_api_request "GET" "/dns/${candidate}?type=TXT"; then
            exit 1
        fi

        if [ "$DH_HTTP_CODE" = "200" ]; then
            DH_ZONE="$candidate"
            if [ -z "$prefix" ]; then
                DH_RECORD_NAME="_acme-challenge"
            else
                DH_RECORD_NAME="_acme-challenge.${prefix}"
            fi
            log "Resolved zone=$DH_ZONE, record_name=$DH_RECORD_NAME"
            return 0
        elif [ "$DH_HTTP_CODE" = "401" ] || [ "$DH_HTTP_CODE" = "403" ]; then
            log "ERROR: Authentication/authorization failed (HTTP $DH_HTTP_CODE): $DH_RESPONSE_BODY"
            exit 1
        fi

        local first_label="${candidate%%.*}"
        candidate="${candidate#*.}"
        if [ -z "$prefix" ]; then
            prefix="$first_label"
        else
            prefix="${prefix}.${first_label}"
        fi
    done

    log "ERROR: Could not find DreamHost DNS zone for $CERTBOT_DOMAIN (last HTTP $DH_HTTP_CODE: $DH_RESPONSE_BODY)"
    exit 1
}
