#!/bin/sh
set -eu

# netfix — runs inside gluetun's shared network namespace and repairs the two
# things gluetun breaks for a *forwarding* Tailscale exit node. Both operations
# are idempotent and re-checked on a loop, because gluetun re-applies its own
# rules on every VPN reconnect.
#
# 1) Exit-node return path.
#    gluetun installs low-priority `ip rule`s that push the tailnet CGNAT range
#    out the VPN tunnel, so replies to tailnet peers never reach tailscale0. We
#    reinstate a higher-priority (lower-numbered) rule pointing the tailnet range
#    at Tailscale's routing table 52, ahead of gluetun's rules. The rule is a
#    no-op when table 52 has no matching route, so it cannot regress behavior.
#
# 2) Forwarded-TCP MSS clamp.
#    Exit-node traffic is forwarded across two stacked WireGuard tunnels
#    (Tailscale, MTU 1280, plus NordVPN). Without clamping the TCP MSS on the
#    FORWARD chain, oversized segments silently stall — the classic "HTTPS sites
#    freeze behind an exit node" symptom that hit the phone. --clamp-mss-to-pmtu
#    adapts the MSS to each outgoing interface's MTU automatically.
#
# IPv6 is intentionally disabled in this netns (NordVPN NordLynx is IPv4-only),
# so only IPv4 is handled here.

PRIO=90
TABLE=52
TAILNET_V4=100.64.0.0/10
INTERVAL="${NETFIX_INTERVAL:-30}"

ensure_route_rule() {
    if ip -4 rule show 2>/dev/null | grep -qE "^${PRIO}:.* to ${TAILNET_V4} lookup ${TABLE}( |\$)"; then
        return
    fi
    if err=$(ip -4 rule add to "$TAILNET_V4" table "$TABLE" priority "$PRIO" 2>&1); then
        echo "netfix: installed return-path rule (${TAILNET_V4} -> table ${TABLE}, priority ${PRIO})" >&2
    else
        echo "netfix: WARNING could not add return-path rule (${TAILNET_V4}); tailnet replies may black-hole: ${err}" >&2
    fi
}

ensure_mss_clamp() {
    # --clamp-mss-to-pmtu is preferred; if a provider/path breaks PMTUD, swap the
    # target for: -j TCPMSS --set-mss 1240  (1280 Tailscale MTU minus 40 bytes).
    if iptables -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; then
        return
    fi
    if err=$(iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>&1); then
        echo "netfix: installed FORWARD MSS clamp (--clamp-mss-to-pmtu)" >&2
    else
        echo "netfix: WARNING could not add MSS clamp; forwarded HTTPS may stall on phones: ${err}" >&2
    fi
}

echo "netfix: maintaining exit-node return path + FORWARD MSS clamp; re-checking every ${INTERVAL}s" >&2
while true; do
    ensure_route_rule
    ensure_mss_clamp
    sleep "$INTERVAL"
done
