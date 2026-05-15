# OpenShift Ingress Certificate Management

Automates issuing and deploying wildcard TLS certificates for OpenShift/OKD ingress controllers using `acme.sh` and ZeroSSL/Let's Encrypt.

## Overview

This script automates the process documented in the [OKD 4.21 docs](https://docs.okd.io/4.21/security/certificates/replacing-default-ingress-certificate.html): replacing the default ingress certificate with a custom wildcard certificate.

**What it does:**
1. Issues a wildcard certificate via `acme.sh` (DNS-01 challenge)
2. Creates a TLS secret in the ingress namespace
3. Patches the Ingress Controller to reference the new certificate
4. Verifies the update was applied correctly

**What happens after:**
- Kubelet automatically propagates the updated secret to router volumes
- The router detects the file change and **hot-reloads** the new certificate
- **No rolling update** of the router deployment is required

## Prerequisites

| Requirement | Details |
|---|---|
| `oc` CLI | Installed and authenticated to your cluster |
| `acme.sh` | Installed and configured with your DNS provider |
| Cluster-admin | You need cluster-admin privileges to patch the Ingress Controller |
| DNS provider | Configured for DNS-01 challenges (EasyDNS, Cloudflare, etc.) |

### Installing acme.sh (if needed)

```bash
curl -s https://get.acme.sh | sh
acme.sh --upgrade --auto-upgrade
```

### Configuring DNS Provider

For EasyDNS (used in this example):
```bash
export EASYDNS_TOKEN="your-token"
export EASYDNS_KEY="your-key"
```

For other providers, see [acme.sh DNS docs](https://github.com/acmesh-official/acme.sh/wiki/dnsapi).

## Usage

```bash
# Basic usage (uses defaults)
./update-ingress-cert.sh

# Custom domain
./update-ingress-cert.sh --domain *.apps.my-cluster.example.com

# Custom namespace and secret name
./update-ingress-cert.sh --domain *.apps.example.com --namespace openshift-ingress --secret my-wildcard-cert

# Dry run (preview without making changes)
./update-ingress-cert.sh --dry-run
```

### Environment Variables

| Variable | Default | Description |
|---|---|---|
| `DOMAIN` | `*.apps.luke.syangsao.net` | Wildcard domain for the certificate |
| `NAMESPACE` | `openshift-ingress` | Namespace of the ingress controller |
| `SECRET_NAME` | `wildcard-ingress-cert` | Name of the TLS secret |
| `ACME_DNS_PROVIDER` | `dns_easydns` | acme.sh DNS provider |
| `ACME_SERVER` | `zerossl` | ACME server (zerossl, letsencrypt) |

## Step-by-Step Process

### Step 0: Pre-flight Checks

The script verifies:
- ✅ `oc` CLI is installed and in PATH
- ✅ You're authenticated to OpenShift (`oc whoami`)
- ✅ `acme.sh` is installed and in PATH

### Step 1: Issue Wildcard Certificate

```bash
acme.sh --issue --dns dns_easydns --domain *.apps.luke.syangsao.net --force
```

- Uses DNS-01 challenge (acme.sh creates the TXT record automatically)
- `--force` reissues even if a valid cert already exists
- Certificates are valid for 90 days
- Stored in `~/.acme.sh/<domain>_ecc/`

**Certificate files produced:**
| File | Description |
|---|---|
| `*.apps.example.com.cer` | The wildcard certificate |
| `*.apps.example.com.key` | The private key (unencrypted) |
| `ca.cer` | Intermediate CA certificate |
| `fullchain.cer` | Full chain (wildcard + intermediates + root) |

### Step 2: Locate Certificate Files

The script finds the certificate files in `~/.acme.sh/<domain>_ecc/`.

**Important notes from OKD docs:**
- The private key **must be unencrypted** (acme.sh does this by default)
- The `subjectAltName` should include the wildcard: `*.apps.<clustername>.<domain>`
- The certificate file must list the wildcard cert first, followed by intermediates

### Step 3: Create the TLS Secret

```bash
oc create secret tls wildcard-ingress-cert \
    --cert=~/.acme.sh/*.apps.luke.syangsao.net_ecc/fullchain.cer \
    --key=~/.acme.sh/*.apps.luke.syangsao.net_ecc/*.apps.luke.syangsao.net.key \
    --namespace=openshift-ingress
```

This creates a TLS secret with two data keys:
- `tls.crt` — the full certificate chain
- `tls.key` — the private key

The script uses `--dry-run=client | oc apply -f -` pattern, which creates the secret if it doesn't exist or updates it if it does (same secret name).

### Step 4: Update the Ingress Controller

```bash
oc patch ingresscontroller default \
    -n openshift-ingress \
    --type='merge' \
    --patch='{"spec":{"defaultCertificate":{"name":"wildcard-ingress-cert"}}}'
```

This patches the `IngressController` custom resource to reference the new secret.

**What happens next (automatically):**
1. The Ingress Controller operator detects the change
2. Kubelet propagates the secret contents to the router pod volume
3. The router detects the file change and hot-reloads
4. **No pod restart or rolling update is needed**

### Step 5: Verify the Update

The script verifies:
- ✅ The TLS secret exists in the correct namespace
- ✅ The Ingress Controller references the correct secret
- ✅ The router is serving the new certificate (via `openssl s_client`)
- ✅ Certificate details (subject, issuer, dates, SANs)

## Certificate Renewal

Certificates expire every 90 days. Set up automatic renewal:

### Option A: Cron Job (recommended)

```bash
# Add to crontab (runs monthly, renews if needed)
0 0 1 * * /path/to/update-ingress-cert.sh 2>&1 | logger -t ingress-cert
```

### Option B: acme.sh Auto-Renew + Script

```bash
# Enable acme.sh auto-renewal (renews 30 days before expiry)
acme.sh --install-cronjob

# Then set up a monthly cron to re-apply the cert to OpenShift
0 0 1 * * acme.sh --renew --domain *.apps.luke.syangsao.net --force && /path/to/update-ingress-cert.sh --skip-issue
```

## Troubleshooting

### DNS-01 Challenge Fails

```
[Fri May 15 01:12:24 PM CDT 2026] Error: authorization failed: {"Type":"dns","Status":"invalid","Error":{"...}}
```

- Check that your DNS provider credentials are correct
- Verify TXT records are being created: `dig -t TXT _acme-challenge.apps.luke.syangsao.net`
- Wait for DNS propagation (can take up to 5 minutes)

### Secret Not Found After Creation

```
error: secret "wildcard-ingress-cert" not found
```

- Verify the namespace: `oc get secret wildcard-ingress-cert -n openshift-ingress`
- Check you have cluster-admin permissions
- Try creating manually: `oc create secret tls ...`

### Router Not Serving New Certificate

```bash
# Check manually
echo | openssl s_client -connect hostname.apps.cluster:443 -servername hostname.apps.cluster 2>/dev/null | openssl x509 -noout -subject -dates

# Check router pod logs
oc logs -n openshift-ingress deployment/router-default
```

- Give it a minute — hot-reload takes a few seconds
- Check that the IngressController spec references the correct secret

### Private Key Is Encrypted

OKD docs state: **The private key must be unencrypted.**

If your key is encrypted, decrypt it:
```bash
openssl rsa -in encrypted.key -out decrypted.key
```

acme.sh generates unencrypted keys by default, so this shouldn't be needed.

## Reference

- [OKD: Replacing the default ingress certificate](https://docs.okd.io/4.21/security/certificates/replacing-default-ingress-certificate.html)
- [acme.sh DNS API docs](https://github.com/acmesh-official/acme.sh/wiki/dnsapi)
- [OpenShift: Ingress controller certificates](https://docs.openshift.com/container-platform/latest/networking/ingress-controller/configuring-ingress-certificates.html)
