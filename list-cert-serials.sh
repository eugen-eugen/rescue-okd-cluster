#!/bin/bash

# Script to list all kubernetes.io/tls secrets with their certificate serial numbers
# Output: namespace/secret-name | Serial (Hex) | Serial (Dec)

set -e

echo "Retrieving all kubernetes.io/tls secrets..."
echo ""
printf "%-80s | %-35s | %s\n" "NAMESPACE/SECRET" "SERIAL (HEX)" "SERIAL (DEC)"
printf "%s\n" "$(printf '=%.0s' {1..150})"

oc get secret -A -o json | jq -r '.items[] | select(.type=="kubernetes.io/tls") | "\(.metadata.namespace)/\(.metadata.name)"' | while read secret; do
    NS=$(echo "$secret" | cut -d'/' -f1)
    NAME=$(echo "$secret" | cut -d'/' -f2)
    
    # Extract certificate
    CERT=$(oc get secret -n "$NS" "$NAME" -o json 2>/dev/null | jq -r '.data["tls.crt"]' 2>/dev/null | base64 -d 2>/dev/null)
    
    if [ ! -z "$CERT" ] && echo "$CERT" | openssl x509 -noout 2>/dev/null; then
        # Get serial in hex
        HEX_SN=$(echo "$CERT" | openssl x509 -noout -serial 2>/dev/null | cut -d'=' -f2)
        
        if [ ! -z "$HEX_SN" ]; then
            # Convert to decimal
            DEC_SN=$(echo "ibase=16; $HEX_SN" | bc 2>/dev/null)
            
            printf "%-80s | %-35s | %s\n" "$secret" "$HEX_SN" "$DEC_SN"
        fi
    fi
done

echo ""
echo "Done."
