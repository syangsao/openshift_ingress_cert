#!/bin/bash
#
# update-ingress-cert.sh
#
# Updates the OpenShift/OKD default ingress controller certificate using
# a wildcard certificate issued by acme.sh (ZeroSSL/Let's Encrypt).
#
# Reference: https://docs.okd.io/4.21/security/certificates/replacing-default-ingress-certificate.html
#
# Usage:
#   ./update-ingress-cert.sh [--domain <domain>] [--namespace <ns>] [--secret <name>] [--dry-run]
#
# Prerequisites:
#   - oc CLI authenticated to the cluster (oc whoami should work)
#   - acme.sh installed and configured with DNS provider
#   - Running as a user with cluster-admin privileges
#
# Certificate Behaviors (from OKD docs):
#   - When certificates are renewed/rotated, only the secret contents are
#     updated. The secret name stays the same.
#   - Kubelet automatically propagates secret updates to mounted volumes.
#   - The router detects file changes and hot-reloads the new cert/key.
#   - No rolling update of the router deployment is triggered or required.

set -euo pipefail

# ─── Defaults ───────────────────────────────────────────────────────────
DOMAIN="${DOMAIN:-*.apps.luke.syangsao.net}"
NAMESPACE="${NAMESPACE:-openshift-ingress}"
SECRET_NAME="${SECRET_NAME:-wildcard-ingress-cert}"
ACME_DNS_PROVIDER="${ACME_DNS_PROVIDER:-dns_easydns}"
ACME_SERVER="${ACME_SERVER:-zerossl}"
DRY_RUN=false

# ─── Color helpers ──────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; }
step()  { echo -e "\n${GREEN}━━━ Step $1: $2 ${NC}"; }

# ─── Parse arguments ────────────────────────────────────────────────────
usage() {
    echo "Usage: $0 [--domain <domain>] [--namespace <ns>] [--secret <name>] [--dry-run]"
    echo ""
    echo "Options:"
    echo "  --domain    Wildcard domain (default: *.apps.luke.syangsao.net)"
    echo "  --namespace Namespace of ingress controller (default: openshift-ingress)"
    echo "  --secret    Secret name for the cert (default: wildcard-ingress-cert)"
    echo "  --dry-run   Show what would be done without making changes"
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --domain)   DOMAIN="$2";      shift 2 ;;
        --namespace) NAMESPACE="$2";  shift 2 ;;
        --secret)   SECRET_NAME="$2"; shift 2 ;;
        --dry-run)  DRY_RUN=true;     shift   ;;
        --help|-h)  usage             ;;
        *)          echo "Unknown option: $1"; usage ;;
    esac
done

# ─── Pre-flight checks ─────────────────────────────────────────────────

step "0" "Pre-flight checks"

info "Configuration:"
echo "  Domain:       $DOMAIN"
echo "  Namespace:    $NAMESPACE"
echo "  Secret Name:  $SECRET_NAME"
echo "  DNS Provider: $ACME_DNS_PROVIDER"
echo "  ACME Server:  $ACME_SERVER"
echo "  Dry Run:      $DRY_RUN"
echo ""

# Check oc CLI
if ! command -v oc &>/dev/null; then
    error "'oc' CLI not found. Install it or add it to PATH."
    exit 1
fi
ok "oc CLI found"

# Check authentication
if ! oc whoami &>/dev/null; then
    error "Not authenticated to OpenShift. Run 'oc login' first."
    exit 1
fi
ok "Authenticated as: $(oc whoami)"

# Check acme.sh
if ! command -v acme.sh &>/dev/null; then
    error "'acme.sh' not found. Install it from https://github.com/acmesh-official/acme.sh"
    exit 1
fi
ok "acme.sh found"

# ─── Step 1: Issue certificate with acme.sh ────────────────────────────

step "1" "Issue wildcard certificate with acme.sh"

info "Running: acme.sh --issue --dns ${ACME_DNS_PROVIDER} --domain ${DOMAIN} --force"
info "This creates a new wildcard certificate via DNS-01 challenge."

if [ "$DRY_RUN" = false ]; then
    # --force reissues even if cert exists (valid for 90 days)
    if acme.sh --issue --dns "$ACME_DNS_PROVIDER" --domain "$DOMAIN" --force; then
        ok "Certificate issued successfully"
    else
        error "Failed to issue certificate. Check DNS provider configuration."
        exit 1
    fi
else
    warn "[DRY-RUN] Would issue certificate with acme.sh"
fi

# ─── Step 2: Locate the certificate files ──────────────────────────────

step "2" "Locate certificate files"

# acme.sh stores certs in ~/.acme.sh/<domain>/
ACME_DIR="$HOME/.acme.sh/${DOMAIN}_ecc"
CERT_FILE="${ACME_DIR}/${DOMAIN}.cer"
KEY_FILE="${ACME_DIR}/${DOMAIN}.key"
CA_FILE="${ACME_DIR}/ca.cer"
CHAIN_FILE="${ACME_DIR}/fullchain.cer"

info "Looking for certificates in: ${ACME_DIR}"

# Verify files exist
for f in "$CERT_FILE" "$KEY_FILE" "$CHAIN_FILE"; do
    if [ ! -f "$f" ]; then
        error "Certificate file not found: $f"
        error "Check acme.sh output for the correct path."
        exit 1
    fi
    ok "Found: $f"
done

# ─── Step 3: Create the TLS secret in OpenShift ─────────────────────────

step "3" "Create TLS secret in OpenShift"

info "Creating secret '${SECRET_NAME}' in namespace '${NAMESPACE}'"
info "This secret contains the full certificate chain and private key."
info ""
info "OKD docs note:"
info "  - The private key must be unencrypted (acme.sh does this by default)"
info "  - The cert file lists the wildcard cert first, then intermediates"
info "  - The fullchain.cer file contains the complete chain"

if [ "$DRY_RUN" = false ]; then
    # Create or update the TLS secret
    # --from-file=key=  and --from-file=cert= map to the standard TLS secret keys
    oc create secret tls "${SECRET_NAME}" \
        --cert="${CHAIN_FILE}" \
        --key="${KEY_FILE}" \
        --namespace="${NAMESPACE}" \
        --dry-run=client -o yaml | oc apply -f -

    ok "Secret '${SECRET_NAME}' created/updated in '${NAMESPACE}'"
else
    warn "[DRY-RUN] Would create/update secret '${SECRET_NAME}' in '${NAMESPACE}'"
fi

# ─── Step 4: Update the Ingress Controller ─────────────────────────────

step "4" "Update Ingress Controller to use the new certificate"

info "Updating the default Ingress Controller to reference the new secret."
info ""
info "OKD docs note:"
info "  After updating, kubelet propagates the secret to the router volume."
info "  The router detects the change and hot-reloads the new certificate."
info "  No rolling update of the router deployment is required."

# Get the default IngressController name
DEFAULT_IC=$(oc get ingresscontroller -n "${NAMESPACE}" -o jsonpath='{.items[?(@.spec.domain=="~D")].metadata.name}' "~D" 2>/dev/null || true)

# If the query didn't work, try the common default name
if [ -z "$DEFAULT_IC" ] || [ "$DEFAULT_IC" = "~D" ]; then
    DEFAULT_IC=$(oc get ingresscontroller -n "${NAMESPACE}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "default")
fi

info "Using Ingress Controller: ${DEFAULT_IC}"

if [ "$DRY_RUN" = false ]; then
    # Patch the IngressController to use the new default certificate
    oc patch ingresscontroller "${DEFAULT_IC}" \
        -n "${NAMESPACE}" \
        --type='merge' \
        --patch="{\"spec\":{\"defaultCertificate\":{\"name\":\"${SECRET_NAME}\"}}}"

    ok "Ingress Controller '${DEFAULT_IC}' updated to use '${SECRET_NAME}'"
else
    warn "[DRY-RUN] Would patch IngressController '${DEFAULT_IC}'"
fi

# ─── Step 5: Verify the update ──────────────────────────────────────────

step "5" "Verify the certificate update"

info "Checking the Ingress Controller configuration..."

if [ "$DRY_RUN" = false ]; then
    # Wait a moment for the update to propagate
    sleep 3

    # Verify the secret exists
    SECRET_STATUS=$(oc get secret "${SECRET_NAME}" -n "${NAMESPACE}" -o jsonpath='{.metadata.name}' 2>/dev/null || echo "NOT_FOUND")
    if [ "$SECRET_STATUS" = "$SECRET_NAME" ]; then
        ok "Secret '${SECRET_NAME}' exists in '${NAMESPACE}'"
    else
        error "Secret '${SECRET_NAME}' not found!"
        exit 1
    fi

    # Verify the IngressController references the secret
    IC_CERT=$(oc get ingresscontroller "${DEFAULT_IC}" -n "${NAMESPACE}" \
        -o jsonpath='{.spec.defaultCertificate.name}' 2>/dev/null || echo "NOT_SET")

    if [ "$IC_CERT" = "$SECRET_NAME" ]; then
        ok "Ingress Controller '${DEFAULT_IC}' references secret '${SECRET_NAME}'"
    else
        warn "Ingress Controller references '${IC_CERT}' (expected '${SECRET_NAME}')"
    fi

    # Verify the router is serving the new certificate
    info "Testing the wildcard certificate on the router..."
    ROUTER_HOSTNAME=$(oc get ingresscontroller "${DEFAULT_IC}" -n "${NAMESPACE}" \
        -o jsonpath='{.spec.domain}' 2>/dev/null || echo "")

    if [ -n "$ROUTER_HOSTNAME" ] && [ "$ROUTER_HOSTNAME" != "<none>" ]; then
        # Remove the leading dot from domain for openssl s_client
        TEST_DOMAIN="${ROUTER_HOSTNAME#\.}"
        CERT_INFO=$(echo | openssl s_client -connect "console-openshift-console.apps.${TEST_DOMAIN}:443" -servername "console-openshift-console.apps.${TEST_DOMAIN}" 2>/dev/null | openssl x509 -noout -subject -dates 2>/dev/null || echo "FAILED")

        info "Router certificate info:"
        echo "  $CERT_INFO"
    fi

    # Show the certificate details from the secret
    info "Certificate details from the secret:"
    oc get secret "${SECRET_NAME}" -n "${NAMESPACE}" -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -subject -issuer -dates -ext subjectAltName 2>/dev/null | while read -r line; do
        echo "  $line"
    done

    ok "Certificate update complete!"
else
    warn "[DRY-RUN] Would verify certificate update"
fi

# ─── Summary ────────────────────────────────────────────────────────────

echo ""
echo -e "${GREEN}═══════════════════════════════════════════════════${NC}"
ok "Ingress certificate update complete!"
echo -e "${GREEN}═══════════════════════════════════════════════════${NC}"
echo ""
echo "Summary:"
echo "  Domain:       ${DOMAIN}"
echo "  Namespace:    ${NAMESPACE}"
echo "  Secret:       ${SECRET_NAME}"
echo "  Router:       ${DEFAULT_IC:-default}"
echo ""
echo "Post-deployment notes:"
echo "  - Router hot-reloads automatically (no restart needed)"
echo "  - Certificate expires in 90 days (re-run this script before expiry)"
echo "  - Auto-renewal: acme.sh --upgrade --auto-upgrade"
echo "    Then re-run this script or set up a cron job"
echo ""
