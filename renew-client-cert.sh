#!/bin/bash
set -e

# Script to renew a client certificate in a Kubernetes secret
# This script generates a new certificate using a specified CA signer and updates the target secret
# Usage: ./renew-client-cert.sh <signer-namespace/signer-secret> <target-namespace/target-secret> <subject-cn> <subject-o>

if [ "$#" -ne 4 ]; then
    echo "Usage: $0 <signer-namespace/signer-secret> <target-namespace/target-secret> <subject-cn> <subject-o>"
    echo ""
    echo "Example: $0 openshift-kube-apiserver-operator/kube-apiserver-to-kubelet-signer \\"
    echo "            openshift-kube-apiserver/kubelet-client \\"
    echo "            'system:kube-apiserver' 'kube-master'"
    echo ""
    echo "Arguments:"
    echo "  signer-namespace/signer-secret: The CA secret to use for signing (e.g., openshift-kube-apiserver-operator/kube-apiserver-to-kubelet-signer)"
    echo "  target-namespace/target-secret: The secret to update with the new certificate"
    echo "  subject-cn: Certificate Common Name (CN)"
    echo "  subject-o: Certificate Organization (O)"
    exit 1
fi

SIGNER_SECRET_FULL="$1"
TARGET_SECRET_FULL="$2"
SUBJECT_CN="$3"
SUBJECT_O="$4"

# Parse namespace/secret format for signer
if [[ "$SIGNER_SECRET_FULL" == *"/"* ]]; then
    SIGNER_NAMESPACE="${SIGNER_SECRET_FULL%%/*}"
    SIGNER_SECRET="${SIGNER_SECRET_FULL##*/}"
else
    echo "Error: Signer secret must be in format namespace/secret-name"
    exit 1
fi

# Parse namespace/secret format for target
if [[ "$TARGET_SECRET_FULL" == *"/"* ]]; then
    TARGET_NAMESPACE="${TARGET_SECRET_FULL%%/*}"
    TARGET_SECRET="${TARGET_SECRET_FULL##*/}"
else
    echo "Error: Target secret must be in format namespace/secret-name"
    exit 1
fi

echo "=== Client Certificate Renewal Script ==="
echo "Signer CA: $SIGNER_NAMESPACE/$SIGNER_SECRET"
echo "Target Secret: $TARGET_NAMESPACE/$TARGET_SECRET"
echo "Subject: CN=$SUBJECT_CN, O=$SUBJECT_O"
echo ""

# Create temporary directory
TEMP_DIR=$(mktemp -d)
trap "rm -rf $TEMP_DIR" EXIT

cd "$TEMP_DIR"

# Step 1: Check prerequisites
echo "[1/8] Checking prerequisites..."

# Check if oc is available
if ! command -v oc &> /dev/null; then
    echo "Error: oc command not found. Please install OpenShift CLI."
    exit 1
fi

# Check if openssl is available
if ! command -v openssl &> /dev/null; then
    echo "Error: openssl command not found."
    exit 1
fi

# Check if logged in to cluster
if ! oc whoami &> /dev/null; then
    echo "Error: Not logged in to OpenShift cluster. Run 'oc login' first."
    exit 1
fi

echo "  ✓ Prerequisites checked"

# Step 2: Verify signer secret exists
echo "[2/8] Verifying signer CA secret..."
if ! oc get secret -n "$SIGNER_NAMESPACE" "$SIGNER_SECRET" > /dev/null 2>&1; then
    echo "Error: Signer secret $SIGNER_NAMESPACE/$SIGNER_SECRET not found"
    exit 1
fi

# Extract CA certificate and key
oc get secret -n "$SIGNER_NAMESPACE" "$SIGNER_SECRET" -o jsonpath='{.data.tls\.crt}' | base64 -d > ca_cert.pem
oc get secret -n "$SIGNER_NAMESPACE" "$SIGNER_SECRET" -o jsonpath='{.data.tls\.key}' | base64 -d > ca_key.pem

CA_SUBJECT=$(openssl x509 -in ca_cert.pem -noout -subject | sed 's/^subject=//')
CA_EXPIRY=$(openssl x509 -in ca_cert.pem -noout -enddate | cut -d= -f2)
echo "  CA Subject: $CA_SUBJECT"
echo "  CA Expires: $CA_EXPIRY"

# Step 3: Verify target secret exists
echo "[3/8] Verifying target secret..."
if ! oc get secret -n "$TARGET_NAMESPACE" "$TARGET_SECRET" > /dev/null 2>&1; then
    echo "Error: Target secret $TARGET_NAMESPACE/$TARGET_SECRET not found"
    exit 1
fi

# Get current certificate info
oc get secret -n "$TARGET_NAMESPACE" "$TARGET_SECRET" -o jsonpath='{.data.tls\.crt}' | base64 -d > old_cert.pem
OLD_SUBJECT=$(openssl x509 -in old_cert.pem -noout -subject | sed 's/^subject=//')
OLD_EXPIRY=$(openssl x509 -in old_cert.pem -noout -enddate | cut -d= -f2)
echo "  Current Subject: $OLD_SUBJECT"
echo "  Current Expiry: $OLD_EXPIRY"

# Step 4: Create backup
echo "[4/8] Creating backup..."
TIMESTAMP=$(date -u +"%Y%m%d-%H%M%S")
BACKUP_FILE="${TARGET_SECRET}-backup-${TIMESTAMP}.yaml"
oc get secret -n "$TARGET_NAMESPACE" "$TARGET_SECRET" -o yaml > "$OLDPWD/$BACKUP_FILE"
echo "  ✓ Backup created: $BACKUP_FILE"

# Step 5: Generate new private key
echo "[5/8] Generating new private key..."
openssl ecparam -name prime256v1 -genkey -noout -out client_key.pem 2>/dev/null
echo "  ✓ EC P-256 key generated"

# Step 6: Create certificate signing request
echo "[6/8] Creating certificate signing request..."

cat > csr_config.cnf << EOF
[req]
distinguished_name = req_distinguished_name
req_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = $SUBJECT_CN
O = $SUBJECT_O

[v3_req]
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = clientAuth
basicConstraints = critical, CA:FALSE
EOF

openssl req -new -key client_key.pem -out client.csr -config csr_config.cnf
echo "  Subject: CN=$SUBJECT_CN, O=$SUBJECT_O"

# Step 7: Sign the certificate
echo "[7/8] Signing certificate with CA..."

# Certificate validity: 365 days
DAYS=365

cat > signing_config.cnf << EOF
[v3_req]
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = clientAuth
basicConstraints = critical, CA:FALSE
EOF

openssl x509 -req -in client.csr \
    -CA ca_cert.pem -CAkey ca_key.pem \
    -CAcreateserial \
    -out client_cert.pem \
    -days $DAYS \
    -sha256 \
    -set_serial "0x$(openssl rand -hex 20)" \
    -extensions v3_req \
    -extfile signing_config.cnf 2>&1 | grep -v "Certificate request self-signature ok"

echo "  ✓ Certificate signed successfully"

# Verify the certificate
NEW_SUBJECT=$(openssl x509 -in client_cert.pem -noout -subject | sed 's/^subject=//')
NEW_EXPIRY=$(openssl x509 -in client_cert.pem -noout -enddate | cut -d= -f2)
echo "  New Subject: $NEW_SUBJECT"
echo "  New Expiry: $NEW_EXPIRY"

if openssl verify -CAfile ca_cert.pem client_cert.pem > /dev/null 2>&1; then
    echo "  ✓ Certificate verification successful"
else
    echo "  ✗ Certificate verification failed"
    exit 1
fi

# Step 8: Update the secret
echo "[8/8] Updating secret..."

# Encode certificate and key to base64
CERT_BASE64=$(base64 < client_cert.pem | tr -d '\n')
KEY_BASE64=$(base64 < client_key.pem | tr -d '\n')

# Update the secret
oc patch secret -n "$TARGET_NAMESPACE" "$TARGET_SECRET" \
    --type='json' \
    -p="[{\"op\":\"replace\",\"path\":\"/data/tls.crt\",\"value\":\"$CERT_BASE64\"},{\"op\":\"replace\",\"path\":\"/data/tls.key\",\"value\":\"$KEY_BASE64\"}]"

echo "  ✓ Secret updated successfully"

echo ""
echo "=== Certificate Renewal Complete ==="
echo "✓ Secret: $TARGET_NAMESPACE/$TARGET_SECRET"
echo "✓ New certificate valid until: $NEW_EXPIRY"
echo "✓ Backup saved to: $BACKUP_FILE"
echo ""
echo "NOTE: You may need to restart relevant pods for the change to take effect."
echo "      For kube-apiserver, the cert-syncer should pick up the change automatically."
