#!/bin/bash
set -e

# Script to renew kubelet client certificate on an OpenShift node
# This script must be run on the node itself (via SSH)
# Usage: ./renew-kubelet-cert.sh

KUBELET_PKI_DIR="/var/lib/kubelet/pki"
TIMESTAMP=$(date -u +"%Y-%m-%d-%H-%M-%S")
NEW_CERT_FILE="${KUBELET_PKI_DIR}/kubelet-client-${TIMESTAMP}.pem"
CURRENT_LINK="${KUBELET_PKI_DIR}/kubelet-client-current.pem"

echo "=== Kubelet Certificate Renewal Script ==="
echo "Timestamp: $TIMESTAMP"
echo ""

# Check if running as root
if [ "$(id -u)" -ne 0 ]; then
    echo "Error: This script must be run as root"
    exit 1
fi

# Step 1: Get the current certificate to extract metadata
echo "[1/7] Extracting current certificate metadata..."
if [ ! -L "$CURRENT_LINK" ]; then
    echo "Error: $CURRENT_LINK is not a symlink"
    exit 1
fi

CURRENT_CERT=$(readlink -f "$CURRENT_LINK")
echo "  Current certificate: $CURRENT_CERT"

# Extract subject from current certificate
SUBJECT=$(openssl x509 -in "$CURRENT_LINK" -noout -subject | sed 's/^subject=//')
CN=$(echo "$SUBJECT" | grep -o 'CN=[^,]*' | sed 's/CN=//' | head -1)
O=$(echo "$SUBJECT" | grep -o 'O=[^,]*' | sed 's/O=//' | head -1)

echo "  Subject: $SUBJECT"
echo "  CN: $CN"
echo "  O: $O"

# Step 2: Get hostname for the certificate
HOSTNAME=$(hostname)
echo "[2/7] Getting node hostname..."
echo "  Hostname: $HOSTNAME"

# Step 3: Generate new private key
echo "[3/7] Generating new private key..."
TEMP_DIR=$(mktemp -d)
trap "rm -rf $TEMP_DIR" EXIT

cd "$TEMP_DIR"

# Detect key type from current certificate
KEY_TYPE=$(openssl x509 -in "$CURRENT_LINK" -noout -text | grep "Public Key Algorithm" | awk '{print $NF}')

if echo "$KEY_TYPE" | grep -q "rsaEncryption"; then
    KEY_SIZE=$(openssl x509 -in "$CURRENT_LINK" -noout -text | grep "Public-Key:" | grep -o '[0-9]*' | head -1)
    echo "  Generating RSA key (${KEY_SIZE:-2048} bits)..."
    openssl genrsa -out new_key.pem ${KEY_SIZE:-2048} 2>/dev/null
else
    echo "  Generating RSA key (2048 bits - default)..."
    openssl genrsa -out new_key.pem 2048 2>/dev/null
fi

# Step 4: Create certificate signing request
echo "[4/7] Creating certificate signing request..."

# Build OpenSSL config
cat > csr_config.cnf << EOF
[req]
distinguished_name = req_distinguished_name
req_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = $CN
$([ -n "$O" ] && echo "O = $O")

[v3_req]
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = clientAuth
basicConstraints = critical, CA:FALSE
EOF

openssl req -new -key new_key.pem -out kubelet.csr -config csr_config.cnf

# Step 5: Create Kubernetes CSR resource
echo "[5/7] Submitting CSR to Kubernetes API..."

# Generate a unique CSR name
CSR_NAME="kubelet-client-${HOSTNAME}-${TIMESTAMP}"

# Get the base64-encoded CSR
CSR_B64=$(base64 < kubelet.csr | tr -d '\n')

# Create CSR YAML
cat > csr.yaml << EOF
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  name: ${CSR_NAME}
spec:
  request: ${CSR_B64}
  signerName: kubernetes.io/kube-apiserver-client-kubelet
  expirationSeconds: 31536000
  usages:
  - client auth
  - key encipherment
  - digital signature
EOF

# Submit CSR using kubectl/oc (must be available on the node or run via API)
if command -v oc &> /dev/null; then
    oc create -f csr.yaml
    CSR_CREATED=true
    echo "  CSR submitted: $CSR_NAME"
elif command -v kubectl &> /dev/null; then
    kubectl create -f csr.yaml
    CSR_CREATED=true
    echo "  CSR submitted: $CSR_NAME"
else
    echo "  Warning: Neither 'oc' nor 'kubectl' found on this node"
    echo "  CSR YAML created at: $TEMP_DIR/csr.yaml"
    echo "  Please submit this CSR manually from a machine with cluster access:"
    echo "    oc create -f csr.yaml"
    echo "    oc certificate approve $CSR_NAME"
    echo "    oc get csr $CSR_NAME -o jsonpath='{.status.certificate}' | base64 -d > new_cert.pem"
    CSR_CREATED=false
fi

if [ "$CSR_CREATED" = true ]; then
    # Step 6: Wait for CSR approval and get certificate
    echo "[6/7] Waiting for CSR approval (this may require manual approval)..."
    echo "  To approve manually, run: oc certificate approve $CSR_NAME"
    
    # Wait for CSR to be approved (timeout after 60 seconds)
    TIMEOUT=60
    ELAPSED=0
    APPROVED=false
    
    while [ $ELAPSED -lt $TIMEOUT ]; do
        if command -v oc &> /dev/null; then
            STATUS=$(oc get csr "$CSR_NAME" -o jsonpath='{.status.conditions[0].type}' 2>/dev/null || echo "")
        else
            STATUS=$(kubectl get csr "$CSR_NAME" -o jsonpath='{.status.conditions[0].type}' 2>/dev/null || echo "")
        fi
        
        if [ "$STATUS" = "Approved" ]; then
            APPROVED=true
            break
        fi
        
        sleep 2
        ELAPSED=$((ELAPSED + 2))
        echo -n "."
    done
    echo ""
    
    if [ "$APPROVED" = false ]; then
        echo "  CSR not approved within timeout period"
        echo "  Please approve manually: oc certificate approve $CSR_NAME"
        echo "  Then re-run this script or manually extract the certificate"
        exit 1
    fi
    
    echo "  ✓ CSR approved"
    
    # Get the signed certificate
    if command -v oc &> /dev/null; then
        oc get csr "$CSR_NAME" -o jsonpath='{.status.certificate}' | base64 -d > new_cert.pem
    else
        kubectl get csr "$CSR_NAME" -o jsonpath='{.status.certificate}' | base64 -d > new_cert.pem
    fi
    
    # Step 7: Install the new certificate
    echo "[7/7] Installing new certificate..."
    
    # Combine certificate and key into single file (PEM format)
    cat new_cert.pem new_key.pem > combined.pem
    
    # Copy to kubelet directory with timestamp
    cp combined.pem "$NEW_CERT_FILE"
    chmod 600 "$NEW_CERT_FILE"
    chown root:root "$NEW_CERT_FILE"
    
    echo "  New certificate created: $NEW_CERT_FILE"
    
    # Update symlink
    OLD_LINK_TARGET=$(readlink "$CURRENT_LINK")
    ln -sf "$(basename "$NEW_CERT_FILE")" "$CURRENT_LINK"
    
    echo "  Updated symlink: $CURRENT_LINK -> $(basename "$NEW_CERT_FILE")"
    echo "  Previous target: $OLD_LINK_TARGET"
    
    # Verify the new certificate
    echo ""
    echo "=== New Certificate Details ==="
    openssl x509 -in "$NEW_CERT_FILE" -noout -subject -issuer -dates
    
    echo ""
    echo "=== Certificate Renewal Complete ==="
    echo "New certificate file: $NEW_CERT_FILE"
    echo "Symlink updated: $CURRENT_LINK"
    echo ""
    echo "The kubelet service will automatically detect the new certificate."
    echo "If issues persist, restart kubelet: systemctl restart kubelet"
    
    # Cleanup CSR
    if command -v oc &> /dev/null; then
        oc delete csr "$CSR_NAME" 2>/dev/null || true
    else
        kubectl delete csr "$CSR_NAME" 2>/dev/null || true
    fi
else
    echo ""
    echo "=== Manual Steps Required ==="
    echo "1. Copy $TEMP_DIR/csr.yaml to a machine with cluster access"
    echo "2. Submit CSR: oc create -f csr.yaml"
    echo "3. Approve CSR: oc certificate approve $CSR_NAME"
    echo "4. Get certificate: oc get csr $CSR_NAME -o jsonpath='{.status.certificate}' | base64 -d > new_cert.pem"
    echo "5. Combine with key: cat new_cert.pem $TEMP_DIR/new_key.pem > $NEW_CERT_FILE"
    echo "6. Update symlink: ln -sf $(basename "$NEW_CERT_FILE") $CURRENT_LINK"
    echo "7. Set permissions: chmod 600 $NEW_CERT_FILE && chown root:root $NEW_CERT_FILE"
fi
