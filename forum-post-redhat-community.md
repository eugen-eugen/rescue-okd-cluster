# Recovering an OKD/OpenShift Cluster After Extended Downtime and Certificate Expiration

## 1. Problem Description

Our 3-node OKD cluster (v1.32.5) had been down for approximately 22 days due to extended maintenance. When attempting to bring it back online, we encountered widespread certificate expiration issues affecting multiple control plane components. The cluster was essentially non-functional with API server authentication failures, operator crashes, and console unavailability.

**Cluster Configuration:**
- 1 control plane node
- 2 worker nodes
- OKD version: 1.32.5
- Downtime: ~22 days

## 2. The Issue

After restarting the cluster, we faced multiple cascading failures:

**Primary Symptoms:**
- API server unable to authenticate to kubelets (`oc logs` commands failed with authentication errors)
- Console operator in continuous restart loop (383+ restarts over the downtime period)
- Console UI completely inaccessible
- Multiple operators reporting "x509: certificate has expired or is not yet valid" errors
- CSR (Certificate Signing Request) approvals failing silently

**Error Examples:**
```
x509: certificate has expired or is not yet valid: current time 2025-12-11T14:20:54Z is after 2025-11-19T13:06:51Z
```

```
tls: failed to verify certificate: x509: certificate has expired
```

## 3. Root Causes

After systematic analysis, we identified three distinct certificate expiration categories:

### A. Expired Client Certificates
The API server's client certificate for authenticating to kubelets had expired during the downtime period. This prevented the API server from:
- Fetching pod logs
- Executing commands in containers
- Retrieving metrics from kubelets

**Certificate:** `openshift-kube-apiserver/kubelet-client`
**Expiration:** Nov 19, 2025 (expired 22 days prior)

### B. Expired Service Network Serving Certificate
The internal Kubernetes API service endpoint certificate (for pod-to-API communication) had expired. This affected:
- Console operator's ability to connect to the API server
- All pods using the internal service network (172.30.0.0/16)
- Internal cluster communication via `kubernetes.default.svc`

**Certificate:** `openshift-kube-apiserver/service-network-serving-certkey`
**Subject:** CN=172.30.0.1
**Expiration:** Nov 19, 2025 (expired 22 days prior)

### C. Worker Node Certificates Signed by Expired CA
Worker node kubelet server certificates were valid but signed by an expired intermediate CA. While the certificates themselves hadn't expired, the signing CA had:

**Expired CA:** `kube-csr-signer_@1758882892` (expired Oct 26, 2025)
**Current CA:** `kube-csr-signer_@1765277838` (valid until Jan 8, 2026)

This caused the API server to reject connections to worker kubelets because the CA trust chain was broken.

## 4. What to Check

When facing similar issues after extended downtime, systematically check these areas:

### 4.1 API Server to Kubelet Client Certificate
```bash
oc get secret -n openshift-kube-apiserver kubelet-client -o jsonpath='{.data.tls\.crt}' | \
  base64 -d | openssl x509 -noout -dates
```
**Look for:** Expired `notAfter` date

### 4.2 Service Network Serving Certificate
```bash
oc get secret -n openshift-kube-apiserver service-network-serving-certkey -o jsonpath='{.data.tls\.crt}' | \
  base64 -d | openssl x509 -noout -dates -subject
```
**Look for:** CN=172.30.0.1 with expired dates

### 4.3 Worker Node Kubelet Certificates
SSH to each worker node:
```bash
ssh core@<worker-ip> "sudo openssl x509 -in /var/lib/kubelet/pki/kubelet-server-current.pem -noout -issuer -dates"
```
**Look for:** Issuer CA that may have expired, compare with current csr-signer CA

### 4.4 Verify Current CSR Signer CA
```bash
oc get secret -n openshift-kube-controller-manager-operator csr-signer -o jsonpath='{.data.tls\.crt}' | \
  base64 -d | openssl x509 -noout -subject -dates -ext subjectKeyIdentifier
```
**Extract:** Subject Key Identifier (SKID) for comparison

### 4.5 Check Console Operator Logs
```bash
oc logs -n openshift-console-operator -l app=console-operator --tail=50 | grep -i "error\|certificate"
```
**Look for:** TLS/certificate verification errors

## 5. How to Repair

### 5.1 Renew API Server Kubelet Client Certificate

**Prerequisites:** Verify the signer CA is valid:
```bash
oc get secret -n openshift-kube-apiserver-operator kube-apiserver-to-kubelet-signer -o jsonpath='{.data.tls\.crt}' | \
  base64 -d | openssl x509 -noout -dates
```

**Download the renewal script:**
```bash
curl -O https://raw.githubusercontent.com/eugen-eugen/rescue-okd-cluster/main/renew-client-cert.sh
chmod +x renew-client-cert.sh
```

Or view the script here: [renew-client-cert.sh](https://github.com/eugen-eugen/rescue-okd-cluster/blob/main/renew-client-cert.sh)

**Execute:**
```bash
chmod +x renew-client-cert.sh
./renew-client-cert.sh \
  openshift-kube-apiserver-operator/kube-apiserver-to-kubelet-signer \
  openshift-kube-apiserver/kubelet-client \
  'system:kube-apiserver' \
  'kube-master'
```

**Wait 2-5 minutes** for cert-syncer to propagate the certificate to static pods.

### 5.2 Renew Service Network Serving Certificate

**Prerequisites:** Verify the signer CA is valid:
```bash
oc get secret -n openshift-kube-apiserver-operator service-network-serving-signer -o jsonpath='{.data.tls\.crt}' | \
  base64 -d | openssl x509 -noout -dates
```

**Create a renewal script** (`renew-cert.sh`):
```bash
#!/bin/bash
TARGET_NS_SECRET="$1"  # e.g., openshift-kube-apiserver/service-network-serving-certkey
SIGNER_NS_SECRET="$2"  # e.g., openshift-kube-apiserver-operator/service-network-serving-signer

# Extract old certificate metadata
oc get secret -n ${TARGET_NS_SECRET%/*} ${TARGET_NS_SECRET#*/} -o json > old_secret.json
jq -r '.data."tls.crt"' old_secret.json | base64 -d > old_cert.pem
CN=$(openssl x509 -in old_cert.pem -noout -subject | sed 's/.*CN = //')

# Extract SANs from old certificate
SANS=$(openssl x509 -in old_cert.pem -noout -text | grep -A1 "Subject Alternative Name" | tail -1 | sed 's/^ *//' | sed 's/IP Address:/IP:/g')

# Get signer CA
oc get secret -n ${SIGNER_NS_SECRET%/*} ${SIGNER_NS_SECRET#*/} -o json > signer.json
jq -r '.data."tls.crt"' signer.json | base64 -d > ca.crt
jq -r '.data."tls.key"' signer.json | base64 -d > ca.key

# Generate new key
openssl genrsa -out new.key 2048

# Create CSR with SANs
cat > cert.conf << EOF
[req]
distinguished_name = req_distinguished_name
req_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = ${CN}

[v3_req]
keyUsage = critical, digitalSignature, keyEncipherment
### 5.2 Renew Service Network Serving Certificate

**Prerequisites:** Verify the signer CA is valid:
```bash
oc get secret -n openshift-kube-apiserver-operator service-network-serving-signer -o jsonpath='{.data.tls\.crt}' | \
  base64 -d | openssl x509 -noout -dates
```

**Download the renewal script:**
```bash
curl -O https://raw.githubusercontent.com/eugen-eugen/rescue-okd-cluster/main/renew-cert.sh
chmod +x renew-cert.sh
```

Or view the script here: [renew-cert.sh](https://github.com/eugen-eugen/rescue-okd-cluster/blob/main/renew-cert.sh)

**Execute:**

**Expected output:** Certificate signed by current csr-signer CA with valid dates.

### 5.4 Verification Steps

**After all renewals:**

1. **Verify console operator is stable:**
```bash
oc get pod -n openshift-console-operator
```
Should show: `1/1 Running` with low restart count

2. **Verify console pod is healthy:**
```bash
oc get pod -n openshift-console
```
Should show: `1/1 Running`

3. **Test oc logs command:**
```bash
oc logs -n openshift-console-operator -l app=console-operator --tail=10
```
Should work without authentication errors

4. **Access console UI:**
```bash
oc get route -n openshift-console console -o jsonpath='{.spec.host}'
```
Access the URL in a browser to verify console functionality

## Key Takeaways

1. **Certificate expiration cascades:** One expired certificate can cause multiple operators to fail, creating a complex failure scenario
2. **Service network certificates are critical:** The internal service endpoint certificate (CN=172.30.0.1) is essential for pod-to-API communication
3. **CA trust chains matter:** Even valid certificates become useless if signed by an expired CA
4. **Cert-syncer delay:** After updating secrets, wait 2-5 minutes for OpenShift's cert-syncer to propagate certificates to static pods
5. **Systematic approach:** Check and fix certificates in order: API server client certs → service network certs → node certs

## Prevention

To avoid similar issues during extended downtime:

1. **Document certificate expiration dates** before planned downtime
2. **Set up certificate expiration monitoring** (e.g., Prometheus alerts)
3. **Consider extending certificate validity** for test/development clusters
4. **Test certificate renewal procedures** in a non-production environment
5. **Keep detailed runbooks** for certificate recovery procedures

---

This recovery took approximately 4-5 hours to diagnose and repair systematically. Having proper tools and understanding the certificate dependency chain was crucial for successful recovery.
