# Tailnet Gateway

A single homelab node that is at once:

1. a **reverse proxy** for home-LAN services, reachable from the tailnet over
   Let's Encrypt TLS (e.g. `https://home.drexl.dedyn.io` → Home Assistant), and
2. a **Tailscale exit node** whose internet egress goes out a **commercial VPN**
   (any WireGuard provider — Mega VPN, NordVPN, Mullvad, … — via gluetun), so
   tailnet clients browse without exposing the real home IP.

## Architecture

```
   ┌────────────┐         Tailscale mesh (WireGuard, 100.64.0.0/10)
   │   phone    │─────────────────────────┐
   │ (tailnet)  │                          │
   └────────────┘                          ▼
        │  A. home.drexl.dedyn.io   ┌───────────────────────────────────────────────┐
        │     → gateway :443        │            GATEWAY NODE (this repo)            │
        │                           │                                                │
        │                           │   ┌───────── gluetun netns (shared) ────────┐  │
        └──────── B. exit node ────▶│   │                                          │  │
                  (all internet     │   │  tailscale0 ──┬── :443 npm (NPM/TLS) ────┼──┼──▶ 192.168.1.x:8123
                   traffic)         │   │  (exit node)  │                          │  │   Home Assistant
                                    │   │   kernel mode │   netfix: MSS clamp +    │  │   (LAN bypass, no VPN)
                                    │   │               │   return-path ip rule    │  │
                                    │   │               └── FORWARD ──▶ wg0 ───────┼──┼──▶ internet
                                    │   │                            (gluetun VPN) │  │   via VPN — real IP hidden
                                    │   │  killswitch ON; LAN subnet bypasses VPN  │  │
                                    │   └──────────────────────────────────────────┘  │
                                    └───────────────────────────────────────────────┘
   *.drexl.dedyn.io  ──public DNS──▶ gateway's tailnet IP (100.x, reachable only on the tailnet)
```

**Description.** `gluetun` owns one network namespace and enforces the VPN
killswitch; `npm`, `tailscale`, and `netfix` all join it with
`network_mode: service:gluetun`, so they share one IP stack. gluetun publishes
NPM's ports 80/443/81 to the host. Two independent traffic paths share the box:

- **Path A — reverse proxy.** `*.drexl.dedyn.io` is a public wildcard A record
  pointing at the gateway's **tailnet** IP, so it only resolves to something
  reachable once the phone is on the tailnet. The phone hits `:443`, NPM
  terminates the Let's Encrypt cert and proxies to a LAN service
  (`192.168.1.x:8123`). That LAN hop **bypasses** the VPN via
  `FIREWALL_OUTBOUND_SUBNETS`, so it isn't swallowed by the killswitch. This path
  does **not** require the exit node.
- **Path B — exit node.** Turned on per-client. Only the client's *internet*
  traffic is forwarded: it enters on `tailscale0`, crosses the FORWARD chain, and
  leaves through gluetun's `wg0` WireGuard tunnel — so the public sees the VPN's
  IP, never the home IP. Traffic to tailnet peers (including this gateway's own
  `:443`) is untouched, so Path A keeps working with the exit node on.

`tailscale` runs in **kernel networking mode** (fast path). `netfix` repairs the
two things a *forwarding* exit node needs but gluetun breaks: the tailnet
return-path routing rule, and the forwarded-TCP MSS (clamped so the stacked
Tailscale + VPN WireGuard tunnels don't stall HTTPS on phones).

## Why this design (the fixes)

Earlier iterations were slow and failed on phones. Root causes and fixes:

| Symptom | Cause | Fix |
| --- | --- | --- |
| Slow throughput | Tailscale ran in **userspace** networking | `TS_USERSPACE=false` + `/dev/net/tun` (kernel/fast path) |
| HTTPS stalls on phone (worked on laptop) | **Double-WireGuard MTU**: forwarded TCP exceeds the stacked Tailscale (1280) + VPN tunnels; PMTUD blackholes on cellular | **MSS clamp on FORWARD** (`netfix`) + `WIREGUARD_MTU=1320` |
| Occasional IPv6 stalls | most commercial WireGuard VPNs are **IPv4-only**; IPv6 egress black-holes | `net.ipv6.conf.all.disable_ipv6=1` → clean IPv4 fallback |
| Tailnet replies dropped through VPN | gluetun's `ip rule`s outrank Tailscale's table 52 | `netfix` priority-90 rule → table 52 |
| NPM can't reach Home Assistant | killswitch sends LAN traffic out the VPN | `FIREWALL_OUTBOUND_SUBNETS=<LAN>` bypass |

## Setup

### 1. Environment
```sh
cp .env.example .env
# then fill in TS_AUTHKEY, the WIREGUARD_* values, LAN_SUBNET, TZ
```

- **`TS_AUTHKEY`** — from <https://login.tailscale.com/admin/settings/keys>.
- **VPN provider (the `WIREGUARD_*` values)** — gluetun runs in provider-agnostic
  `custom` WireGuard mode, so this works with **any WireGuard VPN** (Mega VPN,
  NordVPN, Mullvad, Proton, …). Get a WireGuard config from your provider and map
  it to `.env`:

  | WireGuard config line | `.env` variable |
  | --- | --- |
  | `[Interface] PrivateKey` | `WIREGUARD_PRIVATE_KEY` |
  | `[Interface] Address` | `WIREGUARD_ADDRESSES` |
  | `[Peer] PublicKey` | `WIREGUARD_PUBLIC_KEY` |
  | `[Peer] PresharedKey` (if any) | `WIREGUARD_PRESHARED_KEY` |
  | `[Peer] Endpoint` host | `WIREGUARD_ENDPOINT_IP` (**IP, not hostname** — resolve it once) |
  | `[Peer] Endpoint` port | `WIREGUARD_ENDPOINT_PORT` |

  Provider notes: **Mega VPN** — export/download a WireGuard config from its app or
  dashboard. **NordVPN** — get the NordLynx key (`wg show nordlynx private-key` on a
  running client) and a server's WireGuard endpoint/pubkey. **Mullvad/Proton** —
  download a WireGuard config directly.

  *Alternative:* drop a full `wg0.conf` at `./gluetun_config/wireguard/wg0.conf` and
  comment out the `WIREGUARD_*` lines in `docker-compose.yml`.
- **`LAN_SUBNET`** — your home LAN CIDR (`192.168.1.0/24`). Never the tailnet range.

### 2. Bring it up
```sh
docker compose up -d
docker compose ps        # all services healthy
```
Then approve the exit node in the Tailscale admin console (Machines → this node →
enable "exit node").

### 3. Wildcard TLS for `*.drexl.dedyn.io` (deSEC DNS-01)
In NPM (`http://<gateway>:81`, default `admin@example.com` / `changeme`):
SSL Certificates → Add → request `*.drexl.dedyn.io`, use **DNS Challenge →
deSEC**, and paste a deSEC API token. DNS-01 is required for a wildcard cert.

### 4. Proxy host → Home Assistant
NPM → Hosts → Proxy Hosts → Add:
- Domain: `home.drexl.dedyn.io`
- Forward to: `192.168.1.x` port **8123** (Home Assistant's default; `8096` is
  Jellyfin — use your service's real port)
- Scheme `http`, enable Websockets, attach the wildcard cert, force SSL.

### 5. Home Assistant behind a proxy (important)
HA rejects proxied requests unless it trusts the proxy. In HA `configuration.yaml`:
```yaml
http:
  use_x_forwarded_for: true
  trusted_proxies:
    - 192.168.1.0/24   # or the exact npm/gluetun container source IP
```
Restart HA. Without this you get "400: Bad Request".

## Verify

```sh
# egress goes out the VPN, not the home IP:
docker exec ${TS_HOSTNAME:-tailnet-gateway}-gluetun wget -qO- https://ipinfo.io/ip

# tailscale up and advertising exit node:
docker exec ${TS_HOSTNAME:-tailnet-gateway} tailscale status

# netfix rules present:
docker exec ${TS_HOSTNAME:-tailnet-gateway}-netfix ip -4 rule show        # prio 90 -> table 52
docker exec ${TS_HOSTNAME:-tailnet-gateway}-netfix iptables -t mangle -S FORWARD  # TCPMSS clamp
```
Then on the **phone**: enable this node as exit node → load a large HTTPS page and
run a speed test (no stalls); and open `https://home.drexl.dedyn.io` (valid cert,
HA loads).

## Troubleshooting

- **Still slow / uploads stall:** set `WIREGUARD_MTU=1280` and switch the netfix
  clamp to `--set-mss 1240` (see `scripts/netfix.sh`).
- **MSS clamp fails to install:** the tailscale image may use a different iptables
  backend than gluetun; check `docker logs ${TS_HOSTNAME}-netfix` for the WARNING.
- **NPM can't reach a LAN service:** confirm `LAN_SUBNET` covers it and never
  includes `100.64.0.0/10`.
- **Exit-node clients can't reach the internet:** confirm the node is approved as
  an exit node in the admin console and gluetun is `healthy`.

## Thanks

- <https://github.com/pkarpovich/vpn-exit-node>
- <https://github.com/miaachan/tailscale-exitnode-vpn>
