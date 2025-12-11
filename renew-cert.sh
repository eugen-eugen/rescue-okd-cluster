#!/bin/bash
set -e

# Script to renew an expired certificate in OpenShift
# Usage: ./renew-cert.sh <namespace/secret-name> <ca-namespace/ca-secret-name>
# Example: ./renew-cert.sh openshift-kube-controller-manager/kube-controller-manager-client-cert-key openshift-kube-apiserver-operator/kube-control-plane-signer

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <namespace/secret-name> <ca-namespace/ca-secret-name>"
    echo "Example: $0 openshift-kube-controller-manager/kube-controller-manager-client-cert-key openshift-kube-apiserver-operator/kube-control-plane-signer"
    exit 1
fi

# Parse arguments
TARGET_SECRET="$1"
CA_SECRET="$2"

TARGET_NAMESPACE=$(echo "$TARGET_SECRET" | cut -d'/' -f1)
TARGET_SECRET_NAME=$(echo "$TARGET_SECRET" | cut -d'/' -f2)

CA_NAMESPACE=$(echo "$CA_SECRET" | cut -d'/' -f1)
CA_SECRET_NAME=$(echo "$CA_SECRET" | cut -d'/' -f2)

echo "=== OpenShift Certificate Renewal Script ==="
echo "Target Secret: $TARGET_NAMESPACE/$TARGET_SECRET_NAME"
echo "CA Secret: $CA_NAMESPACE/$CA_SECRET_NAME"
echo ""

# Create temporary directory
TEMP_DIR=$(mktemp -d)
trap "rm -rf $TEMP_DIR" EXIT

cd "$TEMP_DIR"

# Step 1: Get the old certificate to extract metadata
echo "[1/8] Extracting old certificate metadata..."
oc get secret -n "$TARGET_NAMESPACE" "$TARGET_SECRET_NAME" -o json > old_secret.json

if ! jq -e '.data."tls.crt"' old_secret.json > /dev/null 2>&1; then
    echo "Error: Secret does not contain tls.crt field"
    exit 1
fi

# Extract old certificate
jq -r '.data."tls.crt"' old_secret.json | base64 -d > old_cert.pem

# Get certificate subject
SUBJECT=$(openssl x509 -in old_cert.pem -noout -subject | sed 's/^subject=//')
echo "  Subject: $SUBJECT"

# Extract CN and O from subject
CN=$(echo "$SUBJECT" | grep -o 'CN=[^,]*' | sed 's/CN=//' | head -1)
O=$(echo "$SUBJECT" | grep -o 'O=[^,]*' | sed 's/O=//' | head -1)

echo "  CN: $CN"
echo "  O: $O"

# Get certificate extensions (key usage, etc)
openssl x509 -in old_cert.pem -noout -text > old_cert_details.txt

# Step 2: Get CA certificate and key
echo "[2/8] Retrieving CA certificate and key..."
if ! oc get secret -n "$CA_NAMESPACE" "$CA_SECRET_NAME" > /dev/null 2>&1; then
    echo "Error: CA secret $CA_NAMESPACE/$CA_SECRET_NAME not found"
    exit 1
fi

oc get secret -n "$CA_NAMESPACE" "$CA_SECRET_NAME" -o json > ca_secret.json

# Check for CA cert and key
if jq -e '.data."tls.crt"' ca_secret.json > /dev/null 2>&1; then
    jq -r '.data."tls.crt"' ca_secret.json | base64 -d > ca_cert.pem
    CA_CERT_FIELD="tls.crt"
elif jq -e '.data."ca.crt"' ca_secret.json > /dev/null 2>&1; then
    jq -r '.data."ca.crt"' ca_secret.json | base64 -d > ca_cert.pem
    CA_CERT_FIELD="ca.crt"
else
    echo "Error: CA secret does not contain tls.crt or ca.crt field"
    exit 1
fi

if jq -e '.data."tls.key"' ca_secret.json > /dev/null 2>&1; then
    jq -r '.data."tls.key"' ca_secret.json | base64 -d > ca_key.pem
    CA_KEY_FIELD="tls.key"
elif jq -e '.data."ca.key"' ca_secret.json > /dev/null 2>&1; then
    jq -r '.data."ca.key"' ca_secret.json | base64 -d > ca_key.pem
    CA_KEY_FIELD="ca.key"
else
    echo "Error: CA secret does not contain tls.key or ca.key field"
    exit 1
fi

echo "  CA certificate retrieved"

# Verify CA certificate validity
CA_EXPIRY=$(openssl x509 -in ca_cert.pem -noout -enddate | cut -d= -f2)
echo "  CA expires: $CA_EXPIRY"

# Step 3: Generate new private key
echo "[3/8] Generating new private key..."

# Detect key type from old certificate
KEY_TYPE=$(openssl x509 -in old_cert.pem -noout -text | grep "Public Key Algorithm" | awk '{print $NF}')

if echo "$KEY_TYPE" | grep -q "rsaEncryption"; then
    KEY_SIZE=$(openssl x509 -in old_cert.pem -noout -text | grep "Public-Key:" | grep -o '[0-9]*' | head -1)
    echo "  Generating RSA key (${KEY_SIZE:-2048} bits)..."
    openssl genrsa -out new_key.pem ${KEY_SIZE:-2048}
elif echo "$KEY_TYPE" | grep -q "id-ecPublicKey"; then
    CURVE=$(openssl x509 -in old_cert.pem -noout -text | grep "ASN1 OID:" | awk '{print $NF}')
    echo "  Generating EC key (curve: ${CURVE:-prime256v1})..."
    openssl ecparam -genkey -name ${CURVE:-prime256v1} -out new_key.pem
else
    echo "  Unknown key type, defaulting to RSA 2048..."
    openssl genrsa -out new_key.pem 2048
fi

# Step 4: Create certificate signing request
echo "[4/8] Creating certificate signing request..."

# Build subject string
SUBJECT_STRING="/CN=$CN"
if [ -n "$O" ]; then
    SUBJECT_STRING="$SUBJECT_STRING/O=$O"
fi

# Create OpenSSL config for extensions
# Determine if this is a client or server certificate based on certificate purpose
# Check if cert has SANs (Subject Alternative Names) - typically indicates server cert
# Or check the secret/cert name patterns
if grep -q "Subject Alternative Name" old_cert_details.txt; then
    # Has SANs - likely a server certificate
    EKU="serverAuth"
    echo "  Detected server certificate (has SANs)"
elif echo "$TARGET_SECRET_NAME" | grep -qE "serving|server|loadbalancer"; then
    # Name indicates server certificate
    EKU="serverAuth"
    echo "  Detected server certificate (name pattern)"
elif echo "$TARGET_SECRET_NAME" | grep -qE "client"; then
    # Name indicates client certificate
    EKU="clientAuth"
    echo "  Detected client certificate (name pattern)"
elif echo "$CN" | grep -qE "^system:|manager|controller|scheduler"; then
    # CN indicates a client certificate (system components)
    EKU="clientAuth"
    echo "  Detected client certificate (CN pattern)"
else
    # Default to clientAuth for OpenShift control plane certs
    EKU="clientAuth"
    echo "  Defaulting to client certificate"
fi

echo "  Extended Key Usage: $EKU"

cat > cert_config.cnf << EOF
[req]
distinguished_name = req_distinguished_name
req_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = $CN
$([ -n "$O" ] && echo "O = $O")

[v3_req]
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = $EKU
basicConstraints = critical, CA:FALSE
EOF

# Check if there are SANs in the old certificate
if grep -q "Subject Alternative Name" old_cert_details.txt; then
    echo "  Certificate has SANs, extracting..."
    SANS=$(openssl x509 -in old_cert.pem -noout -text | grep -A1 "Subject Alternative Name" | tail -1 | sed 's/^ *//' | sed 's/IP Address:/IP:/g')
    echo "subjectAltName = $SANS" >> cert_config.cnf
fi

openssl req -new -key new_key.pem -out new_csr.pem -config cert_config.cnf

# Step 5: Sign the certificate
echo "[5/8] Signing new certificate with CA..."

# Certificate validity: 365 days (1 year)
DAYS=365

# Get current time for notBefore
CURRENT_TIME=$(date -u +"%y%m%d%H%M%SZ")

openssl x509 -req -in new_csr.pem \
    -CA ca_cert.pem -CAkey ca_key.pem \
    -CAcreateserial \
    -out new_cert.pem \
    -days $DAYS \
    -sha256 \
    -set_serial "0x$(openssl rand -hex 8)" \
    -extensions v3_req \
    -extfile cert_config.cnf

echo "  Certificate signed successfully"

# Step 6: Verify the new certificate
echo "[6/8] Verifying new certificate..."
openssl x509 -in new_cert.pem -noout -subject -issuer -dates

# Verify certificate chain
if openssl verify -CAfile ca_cert.pem new_cert.pem > /dev/null 2>&1; then
    echo "  ✓ Certificate verification successful"
else
    echo "  ✗ Certificate verification failed"
    exit 1
fi

# Step 7: Backup old secret
echo "[7/8] Backing up old secret..."
BACKUP_NAME="${TARGET_SECRET_NAME}-backup-$(date +%Y%m%d-%H%M%S)"

# Save backup to local file
BACKUP_FILE="$OLDPWD/${BACKUP_NAME}.yaml"
oc get secret -n "$TARGET_NAMESPACE" "$TARGET_SECRET_NAME" -o yaml > "$BACKUP_FILE"
echo "  Local backup saved: ${BACKUP_NAME}.yaml"

# Create backup in cluster
oc get secret -n "$TARGET_NAMESPACE" "$TARGET_SECRET_NAME" -o yaml | \
    sed "s/name: $TARGET_SECRET_NAME/name: $BACKUP_NAME/" | \
    oc apply -f - > /dev/null 2>&1
echo "  Cluster backup created: $TARGET_NAMESPACE/$BACKUP_NAME"

# Step 8: Update the secret
echo "[8/8] Updating secret with new certificate..."

# Get annotations from old secret
ANNOTATIONS=$(jq -r '.metadata.annotations // {}' old_secret.json)

# Update certificate validity annotations
NEW_NOT_BEFORE=$(openssl x509 -in new_cert.pem -noout -startdate | cut -d= -f2)
NEW_NOT_AFTER=$(openssl x509 -in new_cert.pem -noout -enddate | cut -d= -f2)

# Convert to ISO8601 format
NEW_NOT_BEFORE_ISO=$(date -j -f "%b %d %T %Y %Z" "$NEW_NOT_BEFORE" "+%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "$NEW_NOT_BEFORE")
NEW_NOT_AFTER_ISO=$(date -j -f "%b %d %T %Y %Z" "$NEW_NOT_AFTER" "+%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "$NEW_NOT_AFTER")

# Encode new certificate and key
NEW_CERT_B64=$(base64 < new_cert.pem | tr -d '\n')
NEW_KEY_B64=$(base64 < new_key.pem | tr -d '\n')

# Create updated secret JSON
jq --arg cert "$NEW_CERT_B64" \
   --arg key "$NEW_KEY_B64" \
   --arg notbefore "$NEW_NOT_BEFORE_ISO" \
   --arg notafter "$NEW_NOT_AFTER_ISO" \
   '.data."tls.crt" = $cert | 
    .data."tls.key" = $key | 
    .metadata.annotations."auth.openshift.io/certificate-not-before" = $notbefore |
    .metadata.annotations."auth.openshift.io/certificate-not-after" = $notafter' \
   old_secret.json > new_secret.json

# Apply the updated secret
oc apply -f new_secret.json > /dev/null

echo ""
echo "=== Certificate Renewal Complete ==="
echo "Secret: $TARGET_NAMESPACE/$TARGET_SECRET_NAME"
echo "Valid from: $NEW_NOT_BEFORE"
echo "Valid until: $NEW_NOT_AFTER"
echo "Backup: $TARGET_NAMESPACE/$BACKUP_NAME"
echo ""
echo "You may need to restart the affected pods for the new certificate to take effect."
