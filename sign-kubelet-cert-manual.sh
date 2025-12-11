#!/bin/bash
set -e

# Script to manually sign a kubelet client certificate using a specified CSR signer
# This is needed when the certificate signer controller is not functioning
# Usage: ./sign-kubelet-cert-manual.sh <node-hostname> <namespace/secret-name>

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <node-hostname> <namespace/secret-name>"
    echo "Example: $0 2e-4a-56-84-ba-01 openshift-kube-apiserver-operator/kube-apiserver-to-kubelet-signer"
    echo "Example: $0 2e-4a-56-84-ba-01 openshift-kube-controller-manager-operator/kube-csr-signer"
    echo ""
    echo "Available CA secrets:"
    echo "  - openshift-kube-apiserver-operator/kube-apiserver-to-kubelet-signer"
    echo "  - openshift-kube-controller-manager-operator/kube-csr-signer"
    exit 1
fi

NODE_HOSTNAME="$1"
CA_SECRET_FULL="$2"

# Parse namespace/secret format
if [[ "$CA_SECRET_FULL" == *"/"* ]]; then
    CA_NAMESPACE="${CA_SECRET_FULL%%/*}"
    CA_SECRET="${CA_SECRET_FULL##*/}"
else
    echo "Error: Secret name must be in format namespace/secret-name"
    exit 1
fi

echo "=== Manual Kubelet Client Certificate Signing Script ==="
echo "Node: $NODE_HOSTNAME"
echo "CA Secret: $CA_NAMESPACE/$CA_SECRET"
echo ""

# Create temporary directory
TEMP_DIR=$(mktemp -d)
trap "rm -rf $TEMP_DIR" EXIT

cd "$TEMP_DIR"

# Step 1: Get the CA certificate and key
echo "[1/6] Retrieving CA certificate and key..."

if ! oc get secret -n "$CA_NAMESPACE" "$CA_SECRET" > /dev/null 2>&1; then
    echo "Error: CA secret $CA_NAMESPACE/$CA_SECRET not found"
    exit 1
fi

oc get secret -n "$CA_NAMESPACE" "$CA_SECRET" -o jsonpath='{.data.tls\.crt}' | base64 -d > ca_cert.pem
oc get secret -n "$CA_NAMESPACE" "$CA_SECRET" -o jsonpath='{.data.tls\.key}' | base64 -d > ca_key.pem

CA_SUBJECT=$(openssl x509 -in ca_cert.pem -noout -subject | sed 's/^subject=//')
CA_EXPIRY=$(openssl x509 -in ca_cert.pem -noout -enddate | cut -d= -f2)
echo "  CA Subject: $CA_SUBJECT"
echo "  CA Expires: $CA_EXPIRY"

# Step 2: Generate new private key for kubelet
echo "[2/6] Generating new kubelet private key..."
openssl ecparam -name prime256v1 -genkey -noout -out kubelet_key.pem 2>/dev/null
echo "  ✓ EC P-256 key generated"

# Step 3: Create certificate signing request
echo "[3/6] Creating certificate signing request..."

CN="system:node:${NODE_HOSTNAME}"
O="system:nodes"

cat > csr_config.cnf << EOF
[req]
distinguished_name = req_distinguished_name
req_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = $CN
O = $O

[v3_req]
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
basicConstraints = critical, CA:FALSE
EOF

openssl req -new -key kubelet_key.pem -out kubelet.csr -config csr_config.cnf
echo "  Subject: CN=$CN, O=$O"
echo "  Key Usage: Digital Signature only"

# Step 4: Sign the certificate
echo "[4/6] Signing certificate with CSR signer CA..."

# Certificate validity: 365 days
DAYS=365

cat > signing_config.cnf << EOF
[v3_req]
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
basicConstraints = critical, CA:FALSE
EOF

openssl x509 -req -in kubelet.csr \
    -CA ca_cert.pem -CAkey ca_key.pem \
    -CAcreateserial \
    -out kubelet_cert.pem \
    -days $DAYS \
    -sha256 \
    -set_serial "0x$(openssl rand -hex 20)" \
    -extensions v3_req \
    -extfile signing_config.cnf

echo "  ✓ Certificate signed successfully"

# Step 5: Verify the certificate
echo "[5/6] Verifying certificate..."
openssl x509 -in kubelet_cert.pem -noout -subject -issuer -dates

if openssl verify -CAfile ca_cert.pem kubelet_cert.pem > /dev/null 2>&1; then
    echo "  ✓ Certificate verification successful"
else
    echo "  ✗ Certificate verification failed"
    exit 1
fi

# Step 6: Create combined certificate file
echo "[6/6] Creating combined certificate file..."

TIMESTAMP=$(date -u +"%Y-%m-%d-%H-%M-%S")
OUTPUT_FILE="kubelet-client-${NODE_HOSTNAME}-${TIMESTAMP}.pem"

# Combine certificate and key
cat kubelet_cert.pem kubelet_key.pem > "$OUTPUT_FILE"

# Set secure permissions (read/write for owner only)
chmod 600 "$OUTPUT_FILE"

# Save to creations directory
mkdir -p "$OLDPWD/creations"
cp -p "$OUTPUT_FILE" "$OLDPWD/creations/"

echo "  ✓ Combined certificate file created with secure permissions (600)"

echo ""
echo "=== Certificate Signing Complete ==="
echo "Output file: creations/$OUTPUT_FILE"
echo ""
echo "Certificate details:"
openssl x509 -in kubelet_cert.pem -noout -subject -issuer -dates
echo ""
echo "To install on node $NODE_HOSTNAME:"
echo "  1. Copy certificate to node:"
echo "     scp -i ~/ostest.pem creations/$OUTPUT_FILE core@<node-ip>:~"
echo ""
echo "  2. Install on node (as root):"
echo "     sudo mv ~/$OUTPUT_FILE /var/lib/kubelet/pki/kubelet-client-${TIMESTAMP}.pem"
echo "     sudo chmod 600 /var/lib/kubelet/pki/kubelet-client-${TIMESTAMP}.pem"
echo "     sudo chown root:root /var/lib/kubelet/pki/kubelet-client-${TIMESTAMP}.pem"
echo "     sudo ln -sf kubelet-client-${TIMESTAMP}.pem /var/lib/kubelet/pki/kubelet-client-current.pem"
echo ""
echo "  3. Verify kubelet picks up new certificate (should happen automatically)"
echo "     or restart kubelet: sudo systemctl restart kubelet"
