# send-to-myself

A self-hosted "Saved Messages" — paste passwords / configs / text / files on one
device, read them on all your others. Like Telegram Saved Messages, but the data
lives on **your** VPS and the only people who can reach it are devices you've
explicitly enrolled with a client certificate.

- **App**: [Memos](https://usememos.com) (chronological notes feed, Markdown,
  attachments, tags, search; web + PWA) in a Docker container on the Hetzner VPS.
- **Edge**: Cloudflare in front of the VPS — DDoS protection, country geofence,
  and **per-device mutual-TLS** (each device installs a client cert once).
- **Decoupled from the WireGuard VPN** — this shares nothing with the T15 mesh.
  Reachable from anywhere on the public internet, gated by cert + geo.

## Architecture

```
device (w/ installed client cert)
   │  https://save.asdev.sh
   ▼
Cloudflare edge (orange-cloud proxy)
   ├─ DDoS protection (automatic, all plans)
   ├─ WAF rule: block unless  country ∈ {allowed}  AND  client-cert verified
   ├─ mTLS: validates the device's client cert against the CF-managed CA
   └─ Authenticated Origin Pull: CF presents its origin cert to the VPS
   ▼  (HTTPS, scoped to Full via a Configuration Rule — zone default untouched)
VPS nginx :443
   ├─ ssl_verify_client on  → rejects anything not bearing CF's origin-pull cert
   └─ proxy_pass → Memos 127.0.0.1:5230 → SQLite on /var/opt/memos
```

**Two independent gates, both "set once and forget":**
1. The **device cert** at the Cloudflare edge (install the `.p12` once per device).
2. Memos' own login (persistent cookie after first sign-in).

**Verified security properties** (see "Verification" below):
- No client cert → `403` at the edge.
- Wrong country → `403` at the edge.
- Hitting the VPS IP directly (bypassing Cloudflare) → `400` at nginx, because
  the origin only accepts Cloudflare's origin-pull certificate. The device cert
  does **not** work for direct-to-origin — there is no bypass path.

**Trust model**: Memos stores notes in plaintext in SQLite on the VPS. The gates
protect *access + transport*, not *at-rest*. Treat the VPS like a password-manager
server you control. Keep truly high-value secrets in a dedicated password manager;
use this for configs / text / scratch / cross-device handoff.

## Repository layout

```
ops/
  setup-send-service.sh    idempotent: Cloudflare + VPS, full stack
  issue-device-cert.sh     mint / list / revoke per-device client certs
config/
  nginx-send.conf.template vhost (origin-pull enforced, proxies to Memos)
.env.local                 secrets (gitignored) — see .env.local.example
secrets/devices/<name>/    per-device key + cert + .p12 + password (gitignored)
```

## Setup from scratch

Prereqs in `.env.local` (copy from `.env.local.example`):
`CLOUDFLARE_EMAIL`, `CLOUDFLARE_GLOBAL_API_KEY`, `VPS_PUBLIC_IP`, `VPS_SSH_KEY`,
`SEND_DOMAIN`, `GEOFENCE_COUNTRIES`, `MEMOS_PORT`.

> **Cross-dependency**: step 5 (Let's Encrypt via DNS-01) reuses the certbot +
> `/root/.secrets/cloudflare.ini` that the T15 project's
> `setup-status-dashboard.sh` installs on the same VPS. If you run this on a VPS
> that hasn't had that, install `certbot` + `python3-certbot-dns-cloudflare` and
> drop a `cloudflare.ini` first — the script fails with a clear message if absent.

```bash
# 1. Provision everything (Cloudflare DNS/SSL/mTLS/WAF + VPS Docker/Memos/nginx)
bash ops/setup-send-service.sh

# 2. Mint a cert for your first device
bash ops/issue-device-cert.sh macbook

# 3. Install secrets/devices/macbook/macbook.p12 on that device (password printed
#    by the command, also in secrets/devices/macbook/p12-password.txt)

# 4. Open https://save.asdev.sh/ on that device, pick the cert, create the Memos
#    admin account (first visit only).
```

Both scripts are idempotent — safe to re-run anytime (e.g. to change the geofence,
or after a VPS rebuild).

## Enrolling a device

```bash
bash ops/issue-device-cert.sh <name>     # e.g. pixel, work-laptop
```

Produces `secrets/devices/<name>/<name>.p12` + its password. Then install it on
the device per the platform guide below.

## Per-platform install guide (tested recipes)

The client cert is **per-device + per-cert-store**. Two stores exist on desktop:
the **OS keychain** (used by Safari, Chrome/Chromium/Edge) and **Firefox's own
NSS store** (Firefox ignores the OS store). Pick the row for the browser you'll
actually use.

### Linux — Firefox  ✅ tested on the T15 (Firefox 141)

This one has three non-obvious gotchas; do them **before** the first visit.

1. **Import into Firefox's own store** (not the OS):
   `☰ → Settings → Privacy & Security → Certificates → View Certificates… →`
   **Your Certificates** tab → **Import…** → pick `<name>.p12` → enter the
   password (from `secrets/devices/<name>/p12-password.txt`).
   Confirm it appears as `CN=<name>` under *Your Certificates*.
2. **Disable HTTP/3** — Firefox's client-cert handling over HTTP/3 (QUIC) is
   buggy and silently fails to present the cert (you get a Cloudflare **403
   "you have been blocked"** with no cert prompt). In `about:config` set:
   `network.http.http3.enable` → **false**
3. **Auto-select the cert** — `about:config` →
   `security.default_personal_cert` → **`Select Automatically`**. Avoids the
   "User Identification Request" popup entirely. **Strongly recommended** — the
   popup is a one-shot trap, see the warning below. (The old GUI radio for this
   was removed in recent Firefox; it only exists in about:config now.)
4. **Fully quit Firefox** and reopen. A window-close often leaves Firefox running
   in the background, so the about:config changes never take effect. Force it:
   `pkill firefox` in a terminal, confirm with `pgrep firefox` (no output), then
   reopen.
5. Open https://save.asdev.sh/ → it sends the cert silently (or, if you left it
   on *Ask Every Time*, pick `<name>` at the prompt). First visit: create the
   Memos admin account.

> **⚠ The cert-picker popup is a one-shot trap.** If the *User Identification
> Request* popup appears and closes WITHOUT you picking the cert (you click away,
> it auto-dismisses, or the page navigates), Firefox caches *"send no certificate
> for this site"* — and you then get a **permanent 403 that survives restarts and
> HTTP/3 toggles**. Step 3 (auto-select) avoids this: no popup, nothing to
> mis-dismiss.
>
> **Recovering from the cached "no cert" 403** (increasing severity):
> 1. Set `security.default_personal_cert = Select Automatically` (step 3), then
>    `pkill firefox` and reopen. A normal restart is NOT enough — the decision is
>    cached in the running process.
> 2. On the 403 page: padlock icon → **Clear cookies and site data** /
>    *Forget about this site*, then `pkill firefox`.
> 3. Still stuck: **Settings → Privacy & Security → Clear Data / Clear History →
>    a wide time range → "Cookies and Site Data" + "Active Logins" + "Site
>    Settings"**, then `pkill firefox`. *(This is what it took on the second T15 —
>    the cached client-auth decision is stubborn and only cleared once site
>    settings/logins were wiped.)*
> 4. Last resort: fresh profile (`firefox -P` → Create), import the `.p12`, set
>    the two about:config values, *then* visit the site. A profile that never
>    recorded a "no cert" decision can't replay one.

> If you get a 403 with **no** cert popup at all: HTTP/3 is still on (step 2), the
> cert landed in the wrong tab (must be *Your Certificates*, not
> *Authorities*/*People*), or you've hit the cached-decision trap above.
>
> **Verify the cert + edge are fine before blaming Firefox** — bypass the browser
> from a terminal:
> ```bash
> openssl pkcs12 -in <name>.p12 -clcerts -nokeys -nodes -out /tmp/c.pem
> openssl pkcs12 -in <name>.p12 -nocerts        -nodes -out /tmp/k.pem
> curl --cert /tmp/c.pem --key /tmp/k.pem -o /dev/null -w '%{http_code}\n' https://save.asdev.sh/
> rm -f /tmp/c.pem /tmp/k.pem
> ```
> `200` here means the cert + Cloudflare edge are perfect and the problem is
> purely Firefox state on that machine.

### Linux — Chrome / Chromium

Uses the OS NSS store, not Firefox's. Import once:
```bash
# install certutil if missing:  sudo apt install libnss3-tools
P=secrets/devices/<name>
pk12util -d sql:$HOME/.pki/nssdb -i $P/<name>.p12   # prompts for the .p12 password
```
Restart Chrome, open https://save.asdev.sh/, pick the cert when prompted.

### macOS — Safari / Chrome  ✅ tested (login keychain)

Safari and Chrome both use the macOS login keychain (Firefox on macOS does NOT —
it needs the Firefox recipe above).

1. AirDrop or copy `<name>.p12` to the Mac.
2. Double-click it → Keychain Access opens → add to the **login** keychain →
   enter the **.p12 password** (from `secrets/devices/<name>/p12-password.txt`).
3. Confirm it imported with its key: Keychain Access → **login** keychain →
   **My Certificates** → `<name>` should appear with a ▸ that expands to a
   private key. (A "certificate is not trusted" warning here is **expected and
   harmless** — the cert chains to Cloudflare's Managed CA, which isn't a macOS
   root. For client-cert auth *Cloudflare* validates it, not your Mac. Do **not**
   set "Always Trust"; leave trust at default.)
4. **Disable QUIC in Chrome** — like Firefox/Vanadium, Chrome fails to present
   the client cert over HTTP/3, giving a Cloudflare **403 "you have been
   blocked"** with no cert prompt. `chrome://flags` → search **`quic`** →
   **"Experimental QUIC protocol" → Disabled** → **Relaunch**.
   (Safari has no equivalent toggle and works without this — but if Safari ever
   misbehaves, Chrome-with-QUIC-off is the reliable path.)
5. **⌘Q to fully quit** Chrome (not just the window) and reopen.
6. Open https://save.asdev.sh/ → **Select a certificate** → pick `<name>` → OK.
7. macOS then prompts *"Chrome wants to access key 'privateKey' in your
   keychain"* → enter your **macOS login password** (NOT the .p12 password) →
   **Always Allow** to avoid re-prompts.

### iOS / iPadOS — Safari  (two-step Apple flow)

1. Get `<name>.p12` onto the device (AirDrop is simplest).
2. **Settings → General → VPN & Device Management → Profile Downloaded** →
   install it (enter the `.p12` password).
3. **Settings → General → About → Certificate Trust Settings** → enable full
   trust for the cert if prompted.
4. Open https://save.asdev.sh/ in Safari → confirm the cert when asked.

### GrapheneOS / Android — Vanadium / Chrome  ✅ tested on the Pixel

1. Copy `<name>.p12` to the phone (USB, or send it to yourself once enrolled
   on another device).
2. **Settings → Security & privacy → More security settings →
   Encryption & credentials → Install a certificate → VPN & app user
   certificate** → pick the `.p12` → enter the password.
3. **Disable QUIC in Vanadium** — like Firefox, Chromium-based browsers fail to
   present client certs over HTTP/3 (QUIC), giving a Cloudflare **403 "you have
   been blocked"** page with **no cert prompt**. In the address bar open
   `vanadium://flags` (or `chrome://flags`), search **`quic`**, set
   **"Experimental QUIC protocol" → Disabled**, then tap **Relaunch** and swipe
   the browser out of recents.
4. Open https://save.asdev.sh/ in Vanadium/Chrome → pick the cert when prompted.

> The user cert installed in step 2 is offered to Vanadium/Chrome system-wide
> (no per-app store quirk like Firefox-desktop). The blocker on Android is HTTP/3,
> not the cert store — step 3 is mandatory.

### Windows — Edge / Chrome

Double-click `<name>.p12` → Certificate Import Wizard → **Current User** store →
enter the password. Edge/Chrome use this automatically; Firefox-on-Windows still
needs the Firefox recipe above.

---

After install, open **https://save.asdev.sh/**, select the cert when prompted,
and (first visit only) create the Memos admin account.

## Revoking a device (lost / decommissioned)

```bash
bash ops/issue-device-cert.sh list                 # find the cert id
bash ops/issue-device-cert.sh revoke <cert-id>     # kills edge access in minutes
```

Also delete `secrets/devices/<name>/` locally. Revocation is independent per
device — other devices keep working.

## Changing the geofence (e.g. travelling somewhere new)

Edit `GEOFENCE_COUNTRIES` in `.env.local` (comma-separated ISO-3166 alpha-2),
then re-run `bash ops/setup-send-service.sh` — it updates the existing WAF rule
in place. Currently allowed: **REDACTED**.

> Lockout note: if you travel to a country not in the list, you'll get `403` until
> you add it. The cert is the real gate; the geofence is defence-in-depth. If you
> expect frequent travel, consider widening the list.

## Verification (reproduce anytime)

```bash
set -a; source .env.local; set +a
D=secrets/devices/macbook

# Authorized: through Cloudflare with the device cert → 200
curl -s -o /dev/null -w '%{http_code}\n' --cert $D/device.crt --key $D/device.key https://save.asdev.sh/

# Blocked: through Cloudflare without a cert → 403
curl -s -o /dev/null -w '%{http_code}\n' https://save.asdev.sh/

# No bypass: straight to the VPS IP → 400 (origin demands Cloudflare's cert)
curl -sk -o /dev/null -w '%{http_code}\n' --resolve save.asdev.sh:443:$VPS_PUBLIC_IP https://save.asdev.sh/
```

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `403` even with cert installed | Cert not selected by browser, or not yet propagated (~60 s after issuance) | Re-pick the cert; wait a minute; confirm with the `curl --cert` check |
| `403` and you're traveling | Country not in geofence | Add it to `GEOFENCE_COUNTRIES`, re-run setup |
| `400` from a browser | You hit the VPS IP directly / DNS not through Cloudflare | Use `https://save.asdev.sh` (must resolve to Cloudflare IPs) |
| `52x` errors | Memos container down, or nginx down on VPS | `ssh root@VPS 'docker ps; systemctl status nginx'` |
| Cert prompt never appears | mTLS hostname association missing | Re-run setup (step 8 re-associates) |
| Apex `asdev.sh` or email broke | Only if zone-wide SSL was changed — this project scopes SSL via a Configuration Rule and must NOT touch the zone default | Check Cloudflare → Rules → Configuration Rules; SSL=Full should be scoped to `save.asdev.sh` only |

## What this deliberately is NOT

- **Not end-to-end encrypted.** The VPS sees plaintext. (Chosen trade-off — see
  Trust model.)
- **Not coupled to the WireGuard VPN.** Separate hostname, separate auth, separate
  trust boundary. The VPN going down does not affect this, and vice-versa.
