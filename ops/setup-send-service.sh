#!/usr/bin/env bash
#
# setup-send-service.sh — idempotent setup of the self-hosted "send to myself"
# service (Memos) behind Cloudflare with per-device mTLS + geofencing.
#
#   device (w/ client cert) → Cloudflare edge (DDoS + geofence WAF + mTLS)
#     → [Authenticated Origin Pull] → VPS nginx :443 → Memos 127.0.0.1:MEMOS_PORT
#
# Fully decoupled from the WireGuard VPN. Re-runnable: every step checks state
# before mutating.
#
# Inputs (.env.local): CLOUDFLARE_EMAIL CLOUDFLARE_GLOBAL_API_KEY VPS_PUBLIC_IP
#   VPS_SSH_KEY SEND_DOMAIN GEOFENCE_COUNTRIES MEMOS_PORT
#
# Usage:  bash ops/setup-send-service.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="$ROOT_DIR/.env.local"
NGINX_TEMPLATE="$ROOT_DIR/config/nginx-send.conf.template"

log()  { printf '==> %s\n' "$*"; }
info() { printf '    %s\n'  "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ -f "$ENV_FILE" ]] || die "$ENV_FILE missing"
set -a; source "$ENV_FILE"; set +a
for v in CLOUDFLARE_EMAIL CLOUDFLARE_GLOBAL_API_KEY VPS_PUBLIC_IP VPS_SSH_KEY \
         SEND_DOMAIN GEOFENCE_COUNTRIES MEMOS_PORT; do
  [[ -n "${!v:-}" ]] || die "$v not set in .env.local"
done
[[ -f "$VPS_SSH_KEY" ]]      || die "SSH key not found: $VPS_SSH_KEY"
[[ -f "$NGINX_TEMPLATE" ]]   || die "nginx template missing: $NGINX_TEMPLATE"
command -v jq >/dev/null     || die "jq required locally"
command -v curl >/dev/null   || die "curl required locally"

ZONE_DOMAIN=$(echo "$SEND_DOMAIN" | awk -F. '{print $(NF-1)"."$NF}')
SSH_OPTS=(-i "$VPS_SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
ssh_vps() { ssh "${SSH_OPTS[@]}" "root@$VPS_PUBLIC_IP" "$@"; }

cf_api() {
  local method="$1" path="$2" data="${3:-}"
  local args=(-sS -X "$method" "https://api.cloudflare.com/client/v4$path"
              -H "X-Auth-Email: $CLOUDFLARE_EMAIL"
              -H "X-Auth-Key: $CLOUDFLARE_GLOBAL_API_KEY"
              -H "Content-Type: application/json")
  [[ -n "$data" ]] && args+=(--data "$data")
  curl "${args[@]}"
}
cf_ok() { echo "$1" | jq -e '.success' >/dev/null 2>&1 \
  || die "Cloudflare API failed ($2): $(echo "$1" | jq -c '.errors // .')"; }

ZONE_ID=$(cf_api GET "/zones?name=$ZONE_DOMAIN" | jq -r '.result[0].id // empty')
[[ -n "$ZONE_ID" ]] || die "zone $ZONE_DOMAIN not found"

# ── Step 1: proxied DNS A record (orange cloud) ──────────────────────────────
log "[1/9] DNS A $SEND_DOMAIN -> $VPS_PUBLIC_IP (proxied)"
REC=$(cf_api GET "/zones/$ZONE_ID/dns_records?type=A&name=$SEND_DOMAIN")
REC_ID=$(echo "$REC" | jq -r '.result[0].id // empty')
BODY=$(jq -nc --arg n "$SEND_DOMAIN" --arg c "$VPS_PUBLIC_IP" \
  '{type:"A",name:$n,content:$c,ttl:1,proxied:true}')
if [[ -z "$REC_ID" ]]; then
  cf_ok "$(cf_api POST "/zones/$ZONE_ID/dns_records" "$BODY")" "A create"; info "created (proxied)"
else
  cf_ok "$(cf_api PUT "/zones/$ZONE_ID/dns_records/$REC_ID" "$BODY")" "A update"; info "ensured (proxied)"
fi

# ── Step 2: per-hostname SSL=Full via Configuration Rule ─────────────────────
# Zone SSL mode is GLOBAL on the Free plan and is "flexible" (for the parked
# apex). We must NOT change it zone-wide (would force CF->apex over HTTPS and
# could break the registrar parking page). Instead scope Full to send.asdev.sh
# only: CF<->our origin then uses HTTPS, which the 80->443 redirect and
# Authenticated Origin Pull both require.
log "[2/9] CF: Configuration Rule SSL=full for $SEND_DOMAIN (zone default untouched)"
CFG_EXPR="(http.host eq \"$SEND_DOMAIN\")"
CFG_DESC="send-to-myself: SSL full for $SEND_DOMAIN"
CFG_BODY=$(jq -nc --arg e "$CFG_EXPR" --arg d "$CFG_DESC" \
  '{action:"set_config",action_parameters:{ssl:"full"},expression:$e,description:$d,enabled:true}')
CFG_ENTRY=$(cf_api GET "/zones/$ZONE_ID/rulesets/phases/http_config_settings/entrypoint")
CFG_RSID=$(echo "$CFG_ENTRY" | jq -r '.result.id // empty')
if [[ -z "$CFG_RSID" ]]; then
  cf_ok "$(cf_api POST "/zones/$ZONE_ID/rulesets" "$(jq -nc --argjson r "$CFG_BODY" \
    '{name:"default",kind:"zone",phase:"http_config_settings",rules:[$r]}')")" "cfg ruleset create"
  info "created config ruleset + rule"
else
  CFG_RID=$(echo "$CFG_ENTRY" | jq -r --arg d "$CFG_DESC" '.result.rules[]? | select(.description==$d) | .id' | head -1)
  if [[ -n "$CFG_RID" ]]; then
    cf_ok "$(cf_api PATCH "/zones/$ZONE_ID/rulesets/$CFG_RSID/rules/$CFG_RID" "$CFG_BODY")" "cfg rule update"; info "updated config rule"
  else
    cf_ok "$(cf_api POST "/zones/$ZONE_ID/rulesets/$CFG_RSID/rules" "$CFG_BODY")" "cfg rule add"; info "added config rule"
  fi
fi

# ── Step 3: VPS Docker ───────────────────────────────────────────────────────
log "[3/9] VPS: docker"
if ssh_vps 'command -v docker >/dev/null'; then info "present"
else
  ssh_vps 'DEBIAN_FRONTEND=noninteractive apt-get update -qq && \
           DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io >/dev/null && \
           systemctl enable --now docker'
  info "installed"
fi

# ── Step 4: VPS Memos container ──────────────────────────────────────────────
log "[4/9] VPS: Memos container 127.0.0.1:$MEMOS_PORT"
ssh_vps "mkdir -p /var/opt/memos
         docker pull neosmemo/memos:stable >/dev/null 2>&1 || true
         docker inspect memos >/dev/null 2>&1 && docker rm -f memos >/dev/null
         docker run -d --name memos --restart unless-stopped \
           -p 127.0.0.1:${MEMOS_PORT}:5230 \
           -v /var/opt/memos:/var/opt/memos \
           neosmemo/memos:stable >/dev/null
         sleep 2
         docker ps --filter name=memos --format '    memos: {{.Status}}'"

# ── Step 5: VPS Let's Encrypt cert (DNS-01, reuses dashboard certbot) ────────
log "[5/9] VPS: LE cert for $SEND_DOMAIN (DNS-01)"
if ssh_vps "test -f /etc/letsencrypt/live/$SEND_DOMAIN/fullchain.pem"; then info "present"
else
  ssh_vps "test -f /root/.secrets/cloudflare.ini" \
    || die "VPS /root/.secrets/cloudflare.ini missing — run the T15 dashboard setup first (installs certbot+creds)"
  ssh_vps "certbot certonly --non-interactive --agree-tos --email '$CLOUDFLARE_EMAIL' \
    --dns-cloudflare --dns-cloudflare-credentials /root/.secrets/cloudflare.ini \
    --dns-cloudflare-propagation-seconds 30 -d '$SEND_DOMAIN'"
fi

# ── Step 6: VPS origin-pull CA + nginx vhost ─────────────────────────────────
log "[6/9] VPS: nginx vhost + origin-pull CA"
ssh_vps "test -s /etc/nginx/cloudflare-origin-pull-ca.pem || \
  curl -fsSL https://developers.cloudflare.com/ssl/static/authenticated_origin_pull_ca.pem \
    -o /etc/nginx/cloudflare-origin-pull-ca.pem"
sed -e "s|{{SEND_DOMAIN}}|$SEND_DOMAIN|g" -e "s|{{MEMOS_PORT}}|$MEMOS_PORT|g" "$NGINX_TEMPLATE" \
  | ssh_vps "cat > /etc/nginx/sites-available/send"
ssh_vps "ln -sf /etc/nginx/sites-available/send /etc/nginx/sites-enabled/send
         nginx -t 2>&1 | sed 's/^/    /'
         systemctl reload nginx"

# ── Step 7: Authenticated Origin Pulls (zone) ────────────────────────────────
log "[7/9] CF: Authenticated Origin Pulls (zone)"
AOP=$(cf_api GET "/zones/$ZONE_ID/settings/tls_client_auth" | jq -r '.result.value // "unknown"')
if [[ "$AOP" == "on" ]]; then info "already on"
else cf_ok "$(cf_api PATCH "/zones/$ZONE_ID/settings/tls_client_auth" '{"value":"on"}')" "AOP"; info "enabled"; fi

# ── Step 8: mTLS hostname association ─────────────────────────────────────────
log "[8/9] CF: enable mTLS on $SEND_DOMAIN"
ASSOC=$(cf_api GET "/zones/$ZONE_ID/certificate_authorities/hostname_associations")
if echo "$ASSOC" | jq -e --arg h "$SEND_DOMAIN" '.result.hostnames[]? | select(.==$h)' >/dev/null 2>&1; then
  info "already associated"
else
  EXISTING=$(echo "$ASSOC" | jq -c '[.result.hostnames[]?]')
  NEWLIST=$(echo "$EXISTING" | jq -c --arg h "$SEND_DOMAIN" '. + [$h] | unique')
  cf_ok "$(cf_api PUT "/zones/$ZONE_ID/certificate_authorities/hostname_associations" \
    "$(jq -nc --argjson h "$NEWLIST" '{hostnames:$h}')")" "mTLS assoc"
  info "associated"
fi

# ── Step 9: WAF rule (geofence + require client cert) ────────────────────────
log "[9/9] CF: WAF block rule (geofence + require mTLS)"
COUNTRY_SET=$(echo "$GEOFENCE_COUNTRIES" | tr ',' '\n' | sed 's/^/"/; s/$/"/' | paste -sd' ')
EXPR="(http.host eq \"$SEND_DOMAIN\" and (not ip.geoip.country in {$COUNTRY_SET} or not cf.tls_client_auth.cert_verified))"
RULE_DESC="send-to-myself: require allowed-country + valid client cert"
ENTRY=$(cf_api GET "/zones/$ZONE_ID/rulesets/phases/http_request_firewall_custom/entrypoint")
RULESET_ID=$(echo "$ENTRY" | jq -r '.result.id // empty')
if [[ -z "$RULESET_ID" ]]; then
  cf_ok "$(cf_api POST "/zones/$ZONE_ID/rulesets" "$(jq -nc --arg e "$EXPR" --arg d "$RULE_DESC" \
    '{name:"default",kind:"zone",phase:"http_request_firewall_custom",
      rules:[{action:"block",expression:$e,description:$d,enabled:true}]}')")" "ruleset create"
  info "created ruleset + rule"
else
  RULE_ID=$(echo "$ENTRY" | jq -r --arg d "$RULE_DESC" '.result.rules[]? | select(.description==$d) | .id' | head -1)
  if [[ -n "$RULE_ID" ]]; then
    cf_ok "$(cf_api PATCH "/zones/$ZONE_ID/rulesets/$RULESET_ID/rules/$RULE_ID" \
      "$(jq -nc --arg e "$EXPR" --arg d "$RULE_DESC" '{action:"block",expression:$e,description:$d,enabled:true}')")" "rule update"
    info "updated rule"
  else
    cf_ok "$(cf_api POST "/zones/$ZONE_ID/rulesets/$RULESET_ID/rules" \
      "$(jq -nc --arg e "$EXPR" --arg d "$RULE_DESC" '{action:"block",expression:$e,description:$d,enabled:true}')")" "rule create"
    info "added rule"
  fi
fi

echo
log "Setup complete."
info "Next: bash ops/issue-device-cert.sh <device-name>  (e.g. macbook)"
info "Install the .p12 on the device, open https://$SEND_DOMAIN/"
info "Geofence allows: $GEOFENCE_COUNTRIES"
