#!/usr/bin/env bash
#
# issue-device-cert.sh — mint / list / revoke per-device client certificates
# for the send-to-myself mTLS gate (Cloudflare-managed client CA).
#
# Private key is generated locally and bundled with the Cloudflare-signed leaf
# into a password-protected PKCS#12 (.p12) installed once per device. Artifacts
# live under secrets/devices/<name>/ (gitignored). The private key never leaves
# this machine except inside the .p12.
#
# Usage:
#   bash ops/issue-device-cert.sh <device-name>     # issue (macbook, pixel, ...)
#   bash ops/issue-device-cert.sh list              # list issued certs
#   bash ops/issue-device-cert.sh revoke <cert-id>  # revoke one

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="$ROOT_DIR/.env.local"

log()  { printf '==> %s\n' "$*"; }
info() { printf '    %s\n'  "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ -f "$ENV_FILE" ]] || die "$ENV_FILE missing"
set -a; source "$ENV_FILE"; set +a
for v in CLOUDFLARE_EMAIL CLOUDFLARE_GLOBAL_API_KEY SEND_DOMAIN; do
  [[ -n "${!v:-}" ]] || die "$v not set in .env.local"
done
command -v jq >/dev/null      || die "jq required"
command -v openssl >/dev/null || die "openssl required"

ZONE_DOMAIN=$(echo "$SEND_DOMAIN" | awk -F. '{print $(NF-1)"."$NF}')
cf_api() {
  local method="$1" path="$2" data="${3:-}"
  local args=(-sS -X "$method" "https://api.cloudflare.com/client/v4$path"
              -H "X-Auth-Email: $CLOUDFLARE_EMAIL"
              -H "X-Auth-Key: $CLOUDFLARE_GLOBAL_API_KEY"
              -H "Content-Type: application/json")
  [[ -n "$data" ]] && args+=(--data "$data")
  curl "${args[@]}"
}
cf_ok() { echo "$1" | jq -e '.success' >/dev/null 2>&1 || die "CF API failed ($2): $(echo "$1" | jq -c '.errors // .')"; }

ZONE_ID=$(cf_api GET "/zones?name=$ZONE_DOMAIN" | jq -r '.result[0].id // empty')
[[ -n "$ZONE_ID" ]] || die "zone $ZONE_DOMAIN not found"

CMD="${1:-}"

if [[ "$CMD" == "list" ]]; then
  log "Issued client certificates ($ZONE_DOMAIN)"
  cf_api GET "/zones/$ZONE_ID/client_certificates" \
    | jq -r '.result[]? | "  \(.id)  CN=\(.common_name // "?")  status=\(.status)  expires=\(.expires_on // "?")"'
  exit 0
fi

if [[ "$CMD" == "revoke" ]]; then
  CID="${2:-}"; [[ -n "$CID" ]] || die "usage: issue-device-cert.sh revoke <cert-id>"
  log "Revoking $CID"
  cf_ok "$(cf_api DELETE "/zones/$ZONE_ID/client_certificates/$CID")" "revoke"
  info "revoked — device loses access within minutes"
  exit 0
fi

DEVICE="$CMD"
[[ -n "$DEVICE" ]] || die "usage: issue-device-cert.sh <device-name>"
[[ "$DEVICE" =~ ^[a-zA-Z0-9_-]+$ ]] || die "device name must be [a-zA-Z0-9_-]"

OUT="$ROOT_DIR/secrets/devices/$DEVICE"
mkdir -p "$OUT"
chmod 700 "$ROOT_DIR/secrets" "$ROOT_DIR/secrets/devices" "$OUT"

log "Issuing client cert for '$DEVICE'"
( umask 077
  openssl ecparam -name prime256v1 -genkey -noout -out "$OUT/device.key"
  openssl req -new -key "$OUT/device.key" -subj "/CN=$DEVICE" -out "$OUT/device.csr" )
info "generated key + CSR"

CSR_JSON=$(jq -Rs '.' < "$OUT/device.csr")
RESP=$(cf_api POST "/zones/$ZONE_ID/client_certificates" \
  "$(jq -nc --argjson csr "$CSR_JSON" '{csr:$csr, validity_days:3650}')")
cf_ok "$RESP" "client cert issue"
echo "$RESP" | jq -r '.result.certificate' > "$OUT/device.crt"
CERT_ID=$(echo "$RESP" | jq -r '.result.id')
info "Cloudflare signed (cert id: $CERT_ID)"

P12_PASS=$(openssl rand -base64 18 | tr -d '/+=' | head -c 18)
( umask 077
  openssl pkcs12 -export -inkey "$OUT/device.key" -in "$OUT/device.crt" \
    -name "send-to-myself: $DEVICE" -out "$OUT/$DEVICE.p12" -passout "pass:$P12_PASS"
  printf '%s\n' "$P12_PASS" > "$OUT/p12-password.txt" )
chmod 600 "$OUT"/*

echo
log "Done — '$DEVICE'"
info "PKCS#12 :  $OUT/$DEVICE.p12"
info "password:  $P12_PASS   (also in $OUT/p12-password.txt)"
info "cert id :  $CERT_ID    (revoke with: issue-device-cert.sh revoke $CERT_ID)"
echo
info "Install:"
info "  iOS/macOS    — open the .p12, enter password, trust it"
info "  GrapheneOS   — Settings > Security > Encryption & credentials >"
info "                 Install a certificate > VPN & app user certificate"
info "  Desktop      — import .p12 into the OS/browser cert store"
info "Then open https://$SEND_DOMAIN/ and pick this certificate when prompted."
