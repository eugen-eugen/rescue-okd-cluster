#!/bin/bash

set -e

# Script to add a CA certificate from a secret to a client-ca ConfigMap
# Usage: ./add-ca-to-client-ca-bundle.sh <namespace/secret-name> <namespace/configmap-name>
# Example: ./add-ca-to-client-ca-bundle.sh openshift-kube-apiserver-operator/kube-control-plane-signer openshift-kube-apiserver/client-ca

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <namespace/secret-name> <namespace/configmap-name>"
    echo "Example: $0 openshift-kube-apiserver-operator/kube-control-plane-signer openshift-kube-apiserver/client-ca"
    exit 1
fi

SECRET_PARAM=$1
CM_PARAM=$2

# Parse secret namespace and name
SECRET_NAMESPACE=$(echo "$SECRET_PARAM" | cut -d'/' -f1)
SECRET_NAME=$(echo "$SECRET_PARAM" | cut -d'/' -f2)

# Parse configmap namespace and name
CM_NAMESPACE=$(echo "$CM_PARAM" | cut -d'/' -f1)
CM_NAME=$(echo "$CM_PARAM" | cut -d'/' -f2)

echo "=== Adding CA from secret to client-ca bundle ==="
echo "Source Secret: $SECRET_NAMESPACE/$SECRET_NAME"
echo "Target ConfigMap: $CM_NAMESPACE/$CM_NAME"
echo ""

# Extract CA certificate from secret
echo "Extracting CA certificate from secret..."
CA_CERT=$(oc get secret -n "$SECRET_NAMESPACE" "$SECRET_NAME" -o json | jq -r '.data["tls.crt"]' | base64 -d)

if [ -z "$CA_CERT" ]; then
    echo "ERROR: Could not extract CA certificate from secret $SECRET_NAMESPACE/$SECRET_NAME"
    exit 1
fi

# Verify it's a valid certificate
if ! echo "$CA_CERT" | openssl x509 -noout -text >/dev/null 2>&1; then
    echo "ERROR: Extracted data is not a valid certificate"
    exit 1
fi

echo "✓ CA certificate extracted successfully"
CA_SUBJECT=$(echo "$CA_CERT" | openssl x509 -noout -subject | sed 's/subject=//')
CA_DATES=$(echo "$CA_CERT" | openssl x509 -noout -dates)
echo "  Subject: $CA_SUBJECT"
echo "  $CA_DATES"
echo ""

# Get current configmap
echo "Retrieving current ConfigMap..."
if ! oc get cm -n "$CM_NAMESPACE" "$CM_NAME" >/dev/null 2>&1; then
    echo "ERROR: ConfigMap $CM_NAMESPACE/$CM_NAME not found"
    exit 1
fi

# Create backup
BACKUP_FILE="${CM_NAME}-backup-$(date +%Y%m%d-%H%M%S).yaml"
echo "Creating backup: $BACKUP_FILE"
oc get cm -n "$CM_NAMESPACE" "$CM_NAME" -o yaml > "$BACKUP_FILE"
echo "✓ Backup created: $BACKUP_FILE"
echo ""

# Get current ca-bundle.crt content
CURRENT_BUNDLE=$(oc get cm -n "$CM_NAMESPACE" "$CM_NAME" -o json | jq -r '.data["ca-bundle.crt"]')

if [ -z "$CURRENT_BUNDLE" ]; then
    echo "ERROR: ConfigMap does not contain 'ca-bundle.crt' key"
    exit 1
fi

# Check if this CA is already in the bundle (by comparing certificate fingerprints)
CA_FINGERPRINT=$(echo "$CA_CERT" | openssl x509 -noout -fingerprint -sha256)
echo "Checking if CA is already in bundle..."
echo "  CA Fingerprint: $CA_FINGERPRINT"

# Check each certificate in the bundle
ALREADY_EXISTS=false
CERT_COUNT=0
while IFS= read -r line; do
    if [[ "$line" == "-----BEGIN CERTIFICATE-----" ]]; then
        CERT_COUNT=$((CERT_COUNT + 1))
        CURRENT_CERT=""
        IN_CERT=true
    fi
    
    if [ "$IN_CERT" = true ]; then
        CURRENT_CERT="${CURRENT_CERT}${line}"$'\n'
    fi
    
    if [[ "$line" == "-----END CERTIFICATE-----" ]]; then
        IN_CERT=false
        BUNDLE_FINGERPRINT=$(echo "$CURRENT_CERT" | openssl x509 -noout -fingerprint -sha256 2>/dev/null || echo "")
        if [ "$CA_FINGERPRINT" = "$BUNDLE_FINGERPRINT" ]; then
            ALREADY_EXISTS=true
            echo "  ✓ CA certificate already exists in bundle (certificate #$CERT_COUNT)"
            break
        fi
    fi
done <<< "$CURRENT_BUNDLE"

echo "  Current bundle contains $CERT_COUNT certificates"
echo ""

if [ "$ALREADY_EXISTS" = true ]; then
    echo "=== CA certificate is already in the bundle, no update needed ==="
    exit 0
fi

# Add the new CA to the bundle (prepend it to ensure it's checked first)
echo "Adding CA certificate to bundle..."
NEW_BUNDLE="${CA_CERT}"$'\n'"${CURRENT_BUNDLE}"

# Create a temporary file for the patch
TEMP_FILE=$(mktemp)
cat > "$TEMP_FILE" << EOF
data:
  ca-bundle.crt: |
$(echo "$NEW_BUNDLE" | sed 's/^/    /')
EOF

# Apply the patch
echo "Updating ConfigMap..."
oc patch cm -n "$CM_NAMESPACE" "$CM_NAME" --type merge --patch-file "$TEMP_FILE"

# Clean up
rm -f "$TEMP_FILE"

echo ""
echo "=== Successfully added CA to client-ca bundle ==="
echo "✓ ConfigMap $CM_NAMESPACE/$CM_NAME updated"
echo "✓ New bundle contains $((CERT_COUNT + 1)) certificates"
echo "✓ Backup saved to: $BACKUP_FILE"
echo ""
echo "NOTE: You may need to restart relevant pods for the change to take effect."
