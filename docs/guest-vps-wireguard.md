# Exposing Guest GPU Chat Behind a €3–4/mo EU VPS (WireGuard + Caddy)

This keeps your home IP hidden, avoids opening any router ports, leaves Tailscale
Funnel **off** (preserving your private `:8085` Remote Dashboard), and works over
standard HTTPS `:443` — so both local friends and friends in China behind a
GFW proxy (Shadowrocket/Clash/VLESS/VPN) can open it in any browser or OpenAI
client without VPN conflicts.

## Security boundary

- `guest-proxy.exe` (`godbrain_core\guest_proxy`) forwards **only**
  `/v1/models`, `/v1/chat/completions`, `/api/guest/status`, its embedded dark
  Web UI (`/`), and (only for keys with `allow_switch: true`)
  `GET /api/guest/models` + `POST /api/guest/switch` bounded to cataloged EXL3
  models and safe 16 GB context/KV/MTP presets.
- Separate per-friend revocable keys live in `logs\guest-keys.json` (gitignored).
- Zero access to `:8083` kernel, `GODBRAIN_API_TOKEN`, MongoDB shared memory,
  `tools`, SSH, or RustDesk.
- Respects `logs\cs2-pause.json` (`503`: *"autismo is busy playing CS - message
  him because it's impossible to say when you'll be able to use his GPU"*).

---

## 1. Windows PC setup (one-time)

```powershell
# Build + run unit tests
.\scripts\Manage-GuestProxy.ps1 Build

# Create separate revocable keys per friend (opt-in -AllowSwitch for trusted friends)
.\scripts\Manage-GuestProxy.ps1 AddKey -Name brother
.\scripts\Manage-GuestProxy.ps1 AddKey -Name bee -MaxTokens 16384 -AllowSwitch

# Update / list / revoke any time (takes effect immediately, no restart)
.\scripts\Manage-GuestProxy.ps1 SetKey -Name bee -AllowSwitch
.\scripts\Manage-GuestProxy.ps1 ListKeys
.\scripts\Manage-GuestProxy.ps1 RevokeKey -Name brother
```

---

## 2. Point-to-point WireGuard tunnel (VPS `10.99.0.1` ↔ PC `10.99.0.2`)

Use any cheap EU VPS (e.g. Hetzner / Vultr running **FreeBSD**, **OpenBSD**, or
Devuan/Debian — no systemd required).

### VPS `/etc/wireguard/wg0.conf` (or OpenBSD `hostname.wg0`)

```ini
[Interface]
Address = 10.99.0.1/24
ListenPort = 51820
PrivateKey = <VPS_PRIVATE_KEY>

[Peer]
PublicKey = <PC_PUBLIC_KEY>
AllowedIPs = 10.99.0.2/32
```

### Windows PC WireGuard tunnel (`wg-guest`)

```ini
[Interface]
PrivateKey = <PC_PRIVATE_KEY>
Address = 10.99.0.2/24

[Peer]
PublicKey = <VPS_PUBLIC_KEY>
Endpoint = <VPS_PUBLIC_IP>:51820
AllowedIPs = 10.99.0.1/32
PersistentKeepalive = 25
```

> `AllowedIPs = 10.99.0.1/32` routes **only** the VPS endpoint across `wg-guest`;
> your normal internet, CS2, and Tailscale traffic are untouched.

### Lock Windows Firewall to allow ONLY the VPS into `:8890`

```powershell
New-NetFirewallRule -DisplayName "GodBrain Guest Proxy (VPS WG only)" `
    -Direction Inbound -Action Allow -Protocol TCP -LocalPort 8890 `
    -RemoteAddress 10.99.0.1 -LocalAddress 10.99.0.2
```

Start `guest-proxy.exe` bound strictly to your WireGuard interface IP:

```powershell
.\scripts\Manage-GuestProxy.ps1 Start -Listen 10.99.0.2:8890
```

---

## 3. VPS Caddy reverse proxy (auto Let's Encrypt TLS + SSE streaming)

Point a DNS `A` record (e.g. `chat.yourdomain.tld`) at `<VPS_PUBLIC_IP>`, open
only TCP `80`, `443`, and UDP `51820` on the VPS firewall, and use this
`Caddyfile`:

```caddyfile
chat.yourdomain.tld {
    reverse_proxy 10.99.0.2:8890 {
        flush_interval -1
        transport http {
            dial_timeout 5s
            response_header_timeout 120s
        }
    }
}
```

`flush_interval -1` disables proxy buffering so token-by-token SSE streams
arrive immediately on Safari/Chrome and OpenAI clients.

---

## 4. What you send your friends

- **Browser (zero install — brother / phone / PC):**
  `https://chat.yourdomain.tld/` + their personal `gbguest_...` key.
- **OpenAI-compatible clients / iOS Shortcuts:**
  - Base URL: `https://chat.yourdomain.tld/v1`
  - API Key: their `gbguest_...` key
  - Model: `default` (automatically resolves to whichever EXL3 model is loaded on `:8888`).
