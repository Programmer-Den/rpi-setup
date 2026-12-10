# gateway - HTTPS gateway to an app in the LAN

The only way in from the internet for one of your apps that runs on another
machine in your network (a VM, a NAS, a second computer). It runs
[Caddy](https://caddyserver.com) in Docker, which answers HTTPS on port 443
with a certificate from Let's Encrypt and passes every request on to the app,
encrypted again, trusting only the app's own (pinned) certificate.
The name sends HSTS (`Strict-Transport-Security: max-age=31536000`, without
`includeSubDomains`), so browsers use HTTPS for it for a year, even when it is
typed without `https://`.

```bash
sudo bash setup.sh gateway
```

Needs Docker (the task runs the `docker` task first when it is missing),
`GATEWAY_DOMAIN` and `GATEWAY_UPSTREAM`. The menu's `all` leaves it out; pick
it by number or by name. If the container does not stay up, its last log lines
are shown and it is taken down again.

## Settings

| Setting | Default | Meaning |
|---------|---------|---------|
| `GATEWAY_DOMAIN` | required | Public name of the Pi, such as `app.example.org` or the dynamic DNS name your router offers. It must point to the router's public address. |
| `GATEWAY_UPSTREAM` | required | Address of the machine the app runs on, such as `192.168.1.30`. |
| `GATEWAY_UPSTREAM_PORT` | `443` | The app's HTTPS port on that machine. |
| `GATEWAY_UPSTREAM_NAME` | empty: `GATEWAY_UPSTREAM` | Name in the app's certificate, when it is not the address itself, such as `app`. Sent to the app as the TLS server name and checked against its certificate. |
| `GATEWAY_UPSTREAM_FINGERPRINT` | empty: the first one seen | SHA-256 fingerprint of the app's certificate, with or without colons. Empty: the certificate the app shows on the first run is pinned and its fingerprint printed, to compare. A new value pins the app's new certificate (see below). |
| `GATEWAY_EMAIL` | empty | Email address Let's Encrypt writes to before a certificate expires (Caddy renews on its own, so this only matters when that fails). No account is made. |
| `GATEWAY_LAN_ADDRESS` | empty: the Pi's own address | The Pi's IPv4 address in the LAN, where the gateway answers too, with a certificate from Caddy's own CA; `no` turns it off. See "At home" below. |
| `GATEWAY_PATH` | empty: the whole name | Serve the app only under this path, such as `/app`. See "Under a path" below. |
| `GATEWAY_ROUTES` | empty: only the app above | More apps under paths of their own, as `PATH=http://HOST:PORT` (or `PATH=https://127.0.0.1:PORT` for an app on this Pi with its own sign-in) separated by spaces, such as `/games=http://127.0.0.1:9002`. See "More apps under paths" below. |
| `GATEWAY_ROUTES_USER` | `guest` | User name for the apps of `GATEWAY_ROUTES`. |
| `GATEWAY_ROUTES_PASSWORD` | empty: the saved one, or a new one | Their password, without spaces. Generated on the first run, printed once and kept in `/var/lib/rpi-setup/secrets/gateway.env`. |
| `GATEWAY_IMAGE` | `caddy:2` | Docker image of Caddy. |

## What it installs and changes

- `/opt/gateway/`: `docker-compose.yml`, `Caddyfile`, `upstream-cert.pem`
  (the app's certificate, which is public), `decoy/` with the sign-in page
  shown outside `GATEWAY_PATH`, and `data/` with the certificate from Let's
  Encrypt and its key.
- The `gateway` container: the host's network (so it sees the clients' real
  addresses and needs no published port), read-only file system, every
  capability dropped except binding port 443, restarts on its own, no admin
  API.
- With the `firewall` task: 443/tcp open to anyone.

## Before the first run

1. The app must answer HTTPS on its machine. A self-signed certificate is
   fine; it is pinned. Let the Pi through that machine's firewall, and give the
   Pi and the machine fixed addresses in the router.
2. In the router: forward TCP 443 to the Pi, and set up the name in
   `GATEWAY_DOMAIN`, such as the router's own dynamic DNS.
3. On the app's machine, print its certificate's fingerprint and put it into
   `GATEWAY_UPSTREAM_FINGERPRINT`:

   ```bash
   openssl x509 -noout -fingerprint -sha256 -in cert.pem
   ```

App-specific values (address, port, certificate name and fingerprint) belong
in your own settings file, not in this repository.

## How it works

- Let's Encrypt checks the name over port 443 itself (TLS-ALPN), so port 80
  stays free for the `web` task or Pi-hole, and nothing redirects from it.
  Until the name points to the router and 443 is forwarded, Caddy keeps
  trying; `docker logs gateway` says why. Caddy renews the certificate on its
  own.
- Requests go to `https://GATEWAY_UPSTREAM:GATEWAY_UPSTREAM_PORT` and are
  accepted only with the pinned certificate, for the name in
  `GATEWAY_UPSTREAM_NAME` (or the address). An app that shows another
  certificate gets no request.
- Caddy sets `X-Forwarded-For` to the client's address and ignores one the
  client sends, so an app that trusts the Pi as its proxy sees the real
  address (for example for a login limit).
- The app gets the name the browser asked for in `Host` (such as
  `app.example.org`), not its own address, so it can check that a request
  comes from its own page (`Origin`) and build its links with the right
  name.
- The task ends by asking the app for `/` through the pinned certificate and
  warns when it does not answer yet.

## Under a path

With `GATEWAY_PATH=/app` the app is at `https://GATEWAY_DOMAIN/app/` (and
`/app` alone redirects there), on the LAN address too. Everything else,
the name alone included, shows a plain sign-in page that names nothing:
whatever is typed into it, it answers "Invalid username or password", and
nothing stands behind it. It loads nothing from elsewhere and runs no script.

- Caddy passes `/app/...` on as `/...` and sets `X-Forwarded-Prefix: /app`,
  so the app can build its links with the path. The app has to support
  that: one that writes links starting with `/` breaks under a path. Without
  `GATEWAY_PATH`, an `X-Forwarded-Prefix` the client sends is dropped.
- The path only keeps the app out of sight of someone who opens the name; it
  is not a password. Pick one that is not easy to guess if that matters.
- Links others were given without the path stop working; send them again.

## More apps under paths

`GATEWAY_ROUTES=/games=http://127.0.0.1:9002` puts a second app at
`https://GATEWAY_DOMAIN/games/` (and `/games` alone redirects there), on the
LAN address too, next to the app above, which keeps the rest of the name (or
`GATEWAY_PATH`). Several entries are separated by spaces.

- These apps are reached over plain HTTP, without a pinned certificate: use it
  for apps on the Pi itself (such as one from the `apps` task) or ones that
  anyone in the LAN may see anyway, never for logins or private data.
- As under `GATEWAY_PATH`, the app is asked without the path and told it in
  `X-Forwarded-Prefix`, so it must work under a path (relative links).
- They sit behind the browser's own sign-in prompt (HTTP basic
  authentication over HTTPS) with `GATEWAY_ROUTES_USER` and
  `GATEWAY_ROUTES_PASSWORD`; one password for all of them, the app behind
  learns nothing of it. Read the generated one with
  `sudo grep GATEWAY_ROUTES_PASSWORD= /var/lib/rpi-setup/secrets/gateway.env`,
  or set your own once on the Pi with
  `sudo GATEWAY_ROUTES_PASSWORD='...' bash setup.sh gateway` (later runs keep
  it). Only its bcrypt hash goes into the `Caddyfile`. Don't put it into a
  settings file kept in git.
- The gateway does not check that they answer; a missing one gives a 502.
- An app on the Pi itself that has a sign-in of its own and answers only
  HTTPS, such as Den-Watcher's status page, goes in as
  `/status=https://127.0.0.1:9443`: reached over HTTPS without checking its
  certificate (it is self-signed, and the connection never leaves the Pi, so
  only `127.0.0.1` is allowed), not behind the sign-in prompt, and told the
  name the browser asked for in `Host`. Den-Watcher's status page then counts
  its limits per visitor (see `docs/tasks/denwatcher.md`).

## At home

Many routers cannot reach their own public address from inside the network
(no NAT loopback), so `https://GATEWAY_DOMAIN` works from outside but not at
home. The gateway therefore also answers on the Pi's LAN address
(`https://192.168.1.20`) and passes those requests on to the same app. That
address gets a certificate from Caddy's own CA, which browsers do not know:
they warn once, and the exception can be saved (the certificate lasts a
year, so the warning comes back about that often). Things bound to the name,
such as passkeys, only work at `GATEWAY_DOMAIN`. A local DNS entry (for
example in Pi-hole) that points `GATEWAY_DOMAIN` to the Pi avoids all of
this.

## Good to know

- New certificate on the app: put its fingerprint into
  `GATEWAY_UPSTREAM_FINGERPRINT` and run the task again. Without the setting,
  the pinned one stays until you delete `/opt/gateway/upstream-cert.pem`.
- Port 443 must be free. Pi-hole's admin page also listens there for HTTPS:
  the task keeps it on plain HTTP (on the host or in its container), and the
  `pihole` task leaves 443 alone from then on. Another program on 443 stops
  the task.
- Only HTTP/1.1 and HTTP/2: HTTP/3 would need UDP 443 open as well.
- One app over pinned HTTPS per Pi: everything on `GATEWAY_DOMAIN` (or under
  `GATEWAY_PATH`) outside `GATEWAY_ROUTES` goes to it.
- A newer Caddy comes with `sudo bash update.sh`; a changed setting with a
  re-run of the task.
- `check.sh` reports the container, port 443 and whether the app answers
  through the pinned certificate.
- Logs: `docker logs gateway`. Stop: `cd /opt/gateway && sudo docker compose down`.
