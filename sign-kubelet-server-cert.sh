#!/bin/bash
set -e

# Script to manually create and sign a kubelet server certificate using csr-signer
# This creates a certificate for /var/lib/kubelet/pki/kubelet-server-current.pem
# Usage: ./sign-kubelet-server-cert.sh <node-hostname> <node-ip>

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <node-hostname> <node-ip>"
    echo "Example: $0 2e-4a-56-84-ba-01 10.16.22.72"
    exit 1
fi

NODE_HOSTNAME="$1"
NODE_IP="$2"

echo "=== Manual Kubelet Server Certificate Signing Script ==="
echo "Node: $NODE_HOSTNAME"
echo "IP: $NODE_IP"
echo ""

# Get the current script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="$SCRIPT_DIR/creations"

# Create output directory if it doesn't exist
mkdir -p "$OUTPUT_DIR"

# Create temporary directory
TEMP_DIR=$(mktemp -d)
trap "rm -rf $TEMP_DIR" EXIT

cd "$TEMP_DIR"

# Step 1: Get the csr-signer CA certificate and key
echo "[1/6] Retrieving csr-signer CA..."
CA_NAMESPACE="openshift-kube-controller-manager-operator"
CA_SECRET="csr-signer"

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

# Step 2: Generate new ECDSA private key for kubelet server
echo "[2/6] Generating new kubelet server private key..."
openssl ecparam -name prime256v1 -genkey -noout -out kubelet_key.pem
echo "  ✓ ECDSA P-256 key generated"

# Step 3: Create certificate signing request with SAN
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
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
basicConstraints = critical, CA:FALSE
subjectAltName = @alt_names

[alt_names]
DNS.1 = $NODE_HOSTNAME
IP.1 = $NODE_IP
EOF

openssl req -new -key kubelet_key.pem -out kubelet.csr -config csr_config.cnf
echo "  Subject: CN=$CN, O=$O"
echo "  SAN: DNS:$NODE_HOSTNAME, IP:$NODE_IP"

# Step 4: Sign the certificate
echo "[4/6] Signing server certificate with csr-signer CA..."

# Certificate validity: 365 days
DAYS=365

cat > signing_config.cnf << EOF
[v3_req]
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
basicConstraints = critical, CA:FALSE
subjectAltName = @alt_names

[alt_names]
DNS.1 = $NODE_HOSTNAME
IP.1 = $NODE_IP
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

echo "  ✓ Server certificate signed successfully"

# Step 5: Verify the certificate
echo "[5/6] Verifying certificate..."
CERT_SUBJECT=$(openssl x509 -in kubelet_cert.pem -noout -subject | sed 's/^subject=//')
CERT_ISSUER=$(openssl x509 -in kubelet_cert.pem -noout -issuer | sed 's/^issuer=//')
CERT_DATES=$(openssl x509 -in kubelet_cert.pem -noout -dates)
CERT_SAN=$(openssl x509 -in kubelet_cert.pem -noout -ext subjectAltName)

echo "  Subject: $CERT_SUBJECT"
echo "  Issuer: $CERT_ISSUER"
echo "  $CERT_DATES"
echo "  $CERT_SAN"

# Verify against CA
if openssl verify -CAfile ca_cert.pem kubelet_cert.pem > /dev/null 2>&1; then
    echo "  ✓ Certificate verification successful"
else
    echo "  ✗ Certificate verification failed"
    exit 1
fi

# Step 6: Create combined PEM file (cert + key)
echo "[6/6] Creating combined PEM file..."

TIMESTAMP=$(date +%Y-%m-%d-%H-%M-%S)
OUTPUT_FILE="$OUTPUT_DIR/kubelet-server-${NODE_HOSTNAME}-${TIMESTAMP}.pem"

cat kubelet_cert.pem kubelet_key.pem > "$OUTPUT_FILE"
chmod 600 "$OUTPUT_FILE"

echo "  ✓ Combined PEM file created"
echo ""
echo "=== Success ==="
echo "Output file: $OUTPUT_FILE"
echo ""
echo "To install on the node:"
echo "  1. Copy file to node:"
echo "     scp -i ~/ostest.pem $OUTPUT_FILE core@${NODE_IP}:~"
echo ""
echo "  2. Install on node:"
echo "     ssh -i ~/ostest.pem core@${NODE_IP}"
echo "     sudo mv ~/kubelet-server-${NODE_HOSTNAME}-${TIMESTAMP}.pem /var/lib/kubelet/pki/kubelet-server-${TIMESTAMP}.pem"
echo "     sudo chmod 600 /var/lib/kubelet/pki/kubelet-server-${TIMESTAMP}.pem"
echo "     sudo chown root:root /var/lib/kubelet/pki/kubelet-server-${TIMESTAMP}.pem"
echo "     sudo ln -sf kubelet-server-${TIMESTAMP}.pem /var/lib/kubelet/pki/kubelet-server-current.pem"
echo "     sudo systemctl restart kubelet"
