# wireguard - VPN into the Pi with one UDP port

A [WireGuard](https://www.wireguard.com) server on the Pi. Phones and
laptops with the WireGuard app connect to it through an encrypted tunnel and
then reach the Pi, and the web pages it serves, at the same addresses as at
home. The router forwards only one UDP port to the Pi, and WireGuard does not
answer anyone without a known key, so a port scan finds nothing there.

```bash
sudo bash setup.sh wireguard
```

The menu's `all` leaves it out; pick it by number or by name. It needs no
Docker: WireGuard is part of the kernel, and the task installs
`wireguard-tools`.

## Settings

| Setting | Default | Meaning |
|---------|---------|---------|
| `WIREGUARD_PORT` | `51820` | UDP port of WireGuard on the Pi. Forward it on the router. |
| `WIREGUARD_ADDRESS` | `10.86.0.1/24` | The Pi's address in the tunnel with the network's size (`/16` to `/29`). The phones and laptops get the other addresses of that network. Pick a network that neither your LAN nor the networks you travel to use. |
| `WIREGUARD_ENDPOINT` | empty | Name or IPv4 address the phones and laptops dial, with an optional `:port` (default `WIREGUARD_PORT`), such as `home.example.org` or the router's own dynamic DNS name. Needed with `WIREGUARD_PEERS_URL`. |
| `WIREGUARD_ROUTES` | empty: the tunnel network and the Pi's LAN address | Networks the phones and laptops send through the tunnel, such as `10.86.0.0/24 192.168.1.20/32`. Everything else goes on as without the tunnel. |
| `WIREGUARD_PEERS` | empty | Peers added by hand, as `address=public-key` entries separated by spaces, such as `10.86.0.2=<the output of wg pubkey on the laptop>`. |
| `WIREGUARD_PEERS_URL` | empty | An app in the LAN that manages the peers, such as `https://192.168.1.30:8443/api/peers`. The Pi fetches its list every minute (see below). |
| `WIREGUARD_PEERS_TOKEN` | empty: generated | Token the Pi sends to that app. Generated on the first run with `WIREGUARD_PEERS_URL`, printed and kept in `/var/lib/rpi-setup/secrets/wireguard.env`. |
| `WIREGUARD_RELAY` | empty | A [relay](relay.md) to dial when the router cannot take incoming connections: its name or IPv4 address with an optional `:port` (its `RELAY_TUNNEL_PORT`, default `51821`). Set `WIREGUARD_ENDPOINT` to the relay then. |
| `WIREGUARD_RELAY_KEY` | empty | The relay's public key, which the relay task prints. Empty with `WIREGUARD_RELAY` set: the task prints the Pi's key for the relay and stops. |
| `WIREGUARD_PEERS_FINGERPRINT` | empty: the first one seen | SHA-256 fingerprint of that app's certificate, with or without colons. Empty: the certificate the app shows on the first run is pinned and its fingerprint printed, to compare. A new value pins the app's new certificate. |

## What it installs and changes

- `wireguard-tools`, and `curl` and `openssl` with `WIREGUARD_PEERS_URL`.
- `/etc/wireguard/` (root only): `rpi-wg.key`, the Pi's private key, made on
  the first run and kept after; `rpi-wg.conf`, the configuration with the
  peers; `rpi-wg.peers`, the app's last list; `rpi-wg-peers.pem`, the app's
  pinned certificate (which is public).
- The interface `rpi-wg`, started at boot by `wg-quick@rpi-wg.service`.
- With `WIREGUARD_RELAY`: `rpi-wg-relay.key` and `rpi-wg-relay.conf`, and
  the interface `rpi-wg-relay` (`10.87.0.2/30`, started by
  `wg-quick@rpi-wg-relay.service`), the tunnel to the relay.
- `/usr/local/sbin/rpi-setup-wireguard-sync`, which writes the configuration
  and hands new peers to the running interface (`wg syncconf`, so connected
  phones stay connected), and with `WIREGUARD_PEERS_URL` the timer
  `rpi-setup-wireguard-sync.timer` that runs it every minute.
- With the `firewall` task: `WIREGUARD_PORT`/udp open to anyone.
- With the `backup` task: `/etc/wireguard` is in the nightly archive.

## Before the first run

1. In the router: forward UDP `WIREGUARD_PORT` to the Pi, and give the Pi a
   fixed address. The name in `WIREGUARD_ENDPOINT` must point to the router's
   public address, as for the `gateway` task.
2. Make a key pair on each phone or laptop in its WireGuard app (or with
   `wg genkey | tee private.key | wg pubkey`), and list its public key in
   `WIREGUARD_PEERS` with an address of its own. Or let an app manage them
   (below).

## A phone or laptop

The task ends with the Pi's public key. The device's configuration:

```ini
[Interface]
PrivateKey = <the device's private key>
Address = 10.86.0.2/32
MTU = 1280

[Peer]
PublicKey = <the Pi's public key>
Endpoint = home.example.org:51820
AllowedIPs = 10.86.0.0/24, 192.168.1.20/32
PersistentKeepalive = 25
```

`AllowedIPs` is `WIREGUARD_ROUTES` (as the task prints it). By default the
Pi's own LAN address goes through the tunnel, so the Pi's pages answer at
the same address as at home: the gateway task's `https://<LAN address>`, the
web task's start page and the others. The Pi does not forward to the rest of
the LAN; only the Pi is reachable.

Switch the tunnel off at home: with the Pi's LAN address routed into the
tunnel, the phone would look for the Pi outside, and many routers cannot
reach their own public address from inside.

## Peers from an app

With `WIREGUARD_PEERS_URL`, the Pi asks that app for its peers every minute,
over HTTPS, trusting only the app's pinned certificate, and with the header
`Authorization: Bearer <WIREGUARD_PEERS_TOKEN>`. Give the app the token
(printed on the first run). The Pi also tells the app what it needs to make
the devices' configurations, in these headers:

| Header | Value |
|--------|-------|
| `X-WireGuard-Public-Key` | The Pi's public key |
| `X-WireGuard-Endpoint` | `WIREGUARD_ENDPOINT`, as `host:port` |
| `X-WireGuard-Address` | `WIREGUARD_ADDRESS` |
| `X-WireGuard-Routes` | `WIREGUARD_ROUTES` (comma separated) |

The app answers with one peer per line, its public key and its address in
the tunnel network, separated by a space; empty lines and lines starting with
`#` are skipped:

```text
# public-key address
<key of the phone> 10.86.0.2
<key of the laptop> 10.86.0.3
```

A list with one line that is not a peer of this tunnel (another network, the
Pi's address, a key or address twice) is refused as a whole. When the app
does not answer or answers wrongly, the Pi keeps the last list it got, so
the devices stay connected. Peers from `WIREGUARD_PEERS` win over the app's
with the same key or address. A device removed in the app is shut out within
a minute.

## Behind a closed router

Some connections have no public IPv4 address of their own (DS-Lite,
carrier-grade NAT), or the network blocks incoming ports; then no port can
be forwarded to the Pi. Set up the [relay](relay.md) task on a machine with
a public address instead, and point `WIREGUARD_RELAY` and
`WIREGUARD_ENDPOINT` at it. The Pi keeps a tunnel open to the relay, which
passes the devices' packets on; their tunnels still end on the Pi.

## Pitfalls

- An address the device already uses at the place it travels to, such as a
  hotel network in `10.86.0.0/24`, collides with the tunnel. Choose another
  `WIREGUARD_ADDRESS` then.
- If the app's certificate changes, the Pi stops taking its list (and keeps
  the last one): put the new fingerprint into `WIREGUARD_PEERS_FINGERPRINT`
  and run the task again.
- See the state with `sudo wg show rpi-wg` (the last handshake of each peer)
  and `journalctl -u rpi-setup-wireguard-sync`.
