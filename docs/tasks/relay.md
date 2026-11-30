# relay - passes the VPN on to a Pi behind a closed router

For a Pi whose router cannot take incoming connections: no public IPv4
address of its own (DS-Lite, carrier-grade NAT, many cable and mobile
connections), or a network that blocks incoming ports. The relay runs on
another machine that has a public address, such as a small rented server or
a Pi at another place with an open port, not on the home Pi.

```bash
sudo bash setup.sh relay
```

The home Pi keeps a WireGuard tunnel open to the relay (its `wireguard`
task with `WIREGUARD_RELAY`), going out, which any router allows. Phones and
laptops connect to the relay instead of the home router, and the relay
passes their WireGuard packets through that tunnel on to the Pi. Their own
tunnels still end on the Pi: the relay holds none of their keys and sees
only encrypted packets. Optionally it passes TCP ports, such as 443 for the
`gateway` task, the same way.

The menu's `all` leaves it out; pick it by number or by name. It needs no
Docker and works on Debian and Raspberry Pi OS.

## Settings

| Setting | Default | Meaning |
|---------|---------|---------|
| `RELAY_PORT` | `51820` | UDP port the phones and laptops connect to. |
| `RELAY_TUNNEL_PORT` | `51821` | UDP port the home Pi dials (the port in its `WIREGUARD_RELAY`). |
| `RELAY_PEER_KEY` | required | The home Pi's key for the relay, which its `wireguard` task prints with `WIREGUARD_RELAY` set. |
| `RELAY_PEER_PORT` | `51820` | `WIREGUARD_PORT` of the home Pi. |
| `RELAY_TCP_PORTS` | empty | TCP ports to pass on to the home Pi as well, such as `443` for its gateway, separated by spaces or commas. |

## What it installs and changes

- `wireguard-tools` and `nftables`.
- `/etc/wireguard/` (root only): `rpi-relay.key`, the relay's private key,
  made on the first run and kept after; `rpi-relay.conf`, the tunnel to the
  home Pi; `rpi-relay.nft`, the forwarding rules.
- The interface `rpi-relay` (`10.87.0.1/30`, the home Pi is `10.87.0.2`),
  started at boot by `wg-quick@rpi-relay.service`. It loads the rules (table
  `ip rpi_relay`) when it comes up and removes them when it goes down. With
  Docker on the machine it also lets the tunnel's packets through Docker's
  `DOCKER-USER` chain, as Docker drops forwarded packets otherwise.
- `/etc/sysctl.d/90-rpi-setup-relay.conf`: IPv4 forwarding on.
- With the `firewall` task: `RELAY_TUNNEL_PORT`/udp open to anyone. The
  passed-on ports are forwarded and never reach the input chain, so they need
  no rule there.

## Setting it up

The two machines need each other's public key, so the Pi's task runs twice:

1. On the home Pi, set `WIREGUARD_RELAY` to the relay's name, such as
   `relay.example.org` (with `:port` if `RELAY_TUNNEL_PORT` is not 51821),
   and set `WIREGUARD_ENDPOINT` to the relay too, with `RELAY_PORT`, such
   as `relay.example.org:51820`: that is where the phones and laptops
   connect. Leave `WIREGUARD_RELAY_KEY` empty and run
   `sudo bash setup.sh wireguard`: it makes the Pi's key for the relay,
   prints it and stops there.
2. On the relay, set `RELAY_PEER_KEY` to that key and run
   `sudo bash setup.sh relay`. It prints the relay's public key.
3. On the home Pi, set `WIREGUARD_RELAY_KEY` to it and run
   `sudo bash setup.sh wireguard` again. The Pi now dials the relay and
   keeps the tunnel open.
4. Open UDP `RELAY_PORT` and `RELAY_TUNNEL_PORT` (and the TCP ports) in the
   provider's firewall, if the server has one.

The devices' configurations then name the relay as their `Endpoint`; for an
app that makes them (`WIREGUARD_PEERS_URL`) that happens on its own, as the
Pi sends it `WIREGUARD_ENDPOINT`. Configurations made before still name the
home router: make them again.

## Pitfalls

- With `RELAY_TCP_PORTS`, the Pi sees the relay (`10.87.0.1`) as the sender
  of those connections, not the real client: an app's login limit then
  counts everyone who comes through the relay together.
- For 443 passed on to the gateway, its `GATEWAY_DOMAIN` must point to the
  relay. Let's Encrypt checks the name over 443, so that works through the
  relay too.
- See the state with `sudo wg show rpi-relay` (the Pi's last handshake) and
  `sudo nft list table ip rpi_relay`.
