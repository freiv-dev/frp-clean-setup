# frp-clean-setup

English | [Русский](README.ru.md)

**Clean from-scratch deployment of a Gateway (`Nginx stream` + `frps`) and Worker (service auto-detection + `frpc`) on two fresh Debian / Ubuntu servers.**

Unlike `frp-easy` (which targets existing infrastructure), this toolset is designed to bootstrap everything from scratch on two clean VPS instances:
1. On the entry server (**Gateway**), `setup-gateway.sh` installs `nginx` + `libnginx-mod-stream`, creates a basic L4 SNI routing block (`stream` + `ssl_preread`), and sets up `frps`.
2. On the exit server (**Worker**), `setup-worker.sh` checks for existing services (`3x-ui`, `amnezia-*` / `signal*` Docker containers), offers to install **3x-ui** if nothing is found, configures `frpc`, and prints a ready-to-paste snippet for `nginx.conf` on the Gateway.

## Prerequisites

* Two fresh **Debian / Ubuntu** VPS instances with root access:
  * **Gateway** — entry server accepting client connections.
  * **Worker** — exit server hosting your services (or a clean one — the script can install `3x-ui`).
* Open inbound ports on **Gateway**: `443/tcp` (Nginx SNI), `443/udp` (QUIC from Worker), `2083/tcp` (TCP fallback from Worker).

## Step 1. Set up the Gateway

SSH into your **Gateway** server and run:

    curl -fsSL https://raw.githubusercontent.com/freiv-dev/frp-clean-setup/main/setup-gateway.sh -o setup-gateway.sh
    chmod +x setup-gateway.sh
    sudo ./setup-gateway.sh

What the script does:
* Installs `nginx`, `libnginx-mod-stream`, `curl`, `tar`, `openssl`, and `ufw`.
* Appends a base `stream` block with `ssl_preread on` on `0.0.0.0:443` to `/etc/nginx/nginx.conf` (creates a `.bak` backup and automatically rolls back if `nginx -t` fails).
* Downloads and installs **`frps v0.72.0`** with `/etc/frp/frps.toml` (`bindPort = 2083`, `quicBindPort = 443`, `proxyBindAddr = "127.0.0.1"`).
* Enables and starts `frps.service` and opens required ports in `ufw` (if active).

Save the generated **`auth.token`** printed at the end — you will need it for Step 2.

## Step 2. Set up the Worker

SSH into your **Worker** server and run:

    curl -fsSL https://raw.githubusercontent.com/freiv-dev/frp-clean-setup/main/setup-worker.sh -o setup-worker.sh
    chmod +x setup-worker.sh
    sudo ./setup-worker.sh

What the script does:
1. Scans for installed services (`x-ui.service`, Docker containers `amnezia-*` and `signal*`).
2. If nothing is detected, offers to install **3x-ui** (`MHSanaei/3x-ui`) or skip and forward a port manually.
3. Installs **`frpc v0.72.0`**, prompts for Gateway IP/domain, `auth.token`, and transport (`QUIC 443/udp` or `TCP 2083/tcp`).
4. Appends the `[[proxies]]` block to `/etc/frp/frpc.toml`, runs `frpc verify`, and starts `frpc.service`.
5. Prints a ready-to-paste snippet for `/etc/nginx/nginx.conf` on the **Gateway**.

To add another proxy on the same Worker, simply run `sudo ./setup-worker.sh` again.

## Step 3. Add the route to Nginx on the Gateway

Paste the snippet printed by `setup-worker.sh` into the `stream { ... }` section of `/etc/nginx/nginx.conf` on the **Gateway**, then run:

    sudo nginx -t && sudo systemctl reload nginx

## Useful commands

    # Status and logs on Gateway
    systemctl status frps nginx
    journalctl -u frps -n 30 --no-pager

    # Status and logs on Worker
    systemctl status frpc
    journalctl -u frpc -n 30 --no-pager

## Environment variables (optional)

* `FRP_VERSION` — frp version (default: `0.72.0`).
* `BIND_PORT` — `frps` TCP port (default: `2083`).
* `QUIC_BIND_PORT` — `frps` QUIC UDP port (default: `443`).
* `AUTH_TOKEN` — custom auth token instead of auto-generation on Gateway.

## Support

If these scripts saved you an evening of debugging, you can support the project:

* **TON / USDT (TON network):** `UQCSeJuuv2aB3n6MWZhC9USzPZbLnbyqAfcpXCulJegTFqCB`
* **USDT (TRC20):** `TDdCBzxCBJFmnPZuTbLb5CJ3TVop6edtco`