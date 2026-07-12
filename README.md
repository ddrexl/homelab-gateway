# Tailnet Gateway

## Route

tailscale (container) -> tailnet-gateway node in tailnet

other client in same tailnet (phone, tablet, laptop) --> `other domain` --> tailscale (exit node) --> gluetun vpn
v 
`*.<mydomain>` -> tailnet-gateway node ip
v
tailnet-gateway node
v
reverse-proxy (nginx-proxy-manager)
v
home lan server:port (mostly docker)

## Thanks

- <https://github.com/pkarpovich/vpn-exit-node>
- <https://github.com/miaachan/tailscale-exitnode-vpn>
