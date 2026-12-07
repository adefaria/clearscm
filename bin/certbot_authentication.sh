#!/bin/bash
################################################################################
#
# File:         certbot_authentication.sh
# Revision:     1.0
# Description:  Perform domain validation by creating a TXT record on the domain
#               from certbot. This script is designed to work with
#               Dreamhost.com's API and certbot running on Ubuntu 20.04. Note
#               that it has not been extended to handle multiple domains.
#
#               Domain validation is the process of validating you have control
#               over a domain. Services like Let's Encrypt can then issue you
#               domain validated TLS certificates for use to secure websites.
#
# See also:     https://developers.dreamhost.com/
#
# Crontab:      0 0 20 Jan,Apr,Jul,Oct * certbot renew
#
# Note:         If you symlink /etc/letsencrypt/renewal-hooks/{pre|post|deploy}
#               to the proper scripts then all you need is certbot renew. Also
#               if certbot doesn't think it's time to renew certs you can force it
#               with --force-renewal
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

# Add a TXT record to domain using DreamHost v1 API
function addTXT {
    log "Adding TXT record ${DH_RECORD_NAME}.${DH_ZONE} = $CERTBOT_VALIDATION"

    local payload
    payload=$(jq -n \
        --arg name "$DH_RECORD_NAME" \
        --arg content "$CERTBOT_VALIDATION" \
        '{records: [{name: $name, type: "TXT", fields: {content: $content}}]}')

    if ! dreamhost_api_request "POST" "/dns/${DH_ZONE}" "$payload"; then
        exit 1
    fi

    log "HTTP $DH_HTTP_CODE Response = $DH_RESPONSE_BODY"

    if [ "$DH_HTTP_CODE" != "200" ] && [ "$DH_HTTP_CODE" != "201" ] && [ "$DH_HTTP_CODE" != "202" ]; then
        log "ERROR: Failed to add TXT record (HTTP $DH_HTTP_CODE)"
        exit 1
    fi
} # addTXT

# Verifies that the TXT record has propagated.
function verifyPropagation {
    log "Enter verifyPropagation"

    # We will try 20 times waiting 1 minute in between
    max_attempts=20
    time_between_attempts=60

    # Obviously it's not propagated immediately so first wait
    attempt=0
    while [ $attempt -lt $max_attempts ]; do
        log "Waiting $time_between_attempts seconds for TXT record $CERTBOT_DOMAIN to propagate..."
        sleep $time_between_attempts

        ((attempt++))
        log "Attempt #$attempt: Validating propagation of TXT record $CERTBOT_DOMAIN"
        TXT=$(nslookup -type=TXT "_acme-challenge.$CERTBOT_DOMAIN" | grep -F "$CERTBOT_VALIDATION")

        if [ -n "$TXT" ]; then
            log "TXT record _acme-challenge.$CERTBOT_DOMAIN propagated"
            return
        else
            log "TXT record _acme-challenge.$CERTBOT_DOMAIN not propagated yet"
        fi
    done

    log "ERROR: Unable to validate propagation"
    exit 1
} # verifyPropagation

addTXT
verifyPropagation
log "Returned from verifyPropagation"


