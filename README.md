# frp-clean-setup

**English** | [Русский](README.ru.md)

A **single interactive Bash script** (`setup.sh`) for people who want to run a **private VPN cascade for themselves, family, or a small group** on **low-power VPS servers** (Debian/Ubuntu) — with zero Docker bloat and no manual config editing.

Run it on your **Worker VPS**: it connects to your **Gateway VPS over SSH**, configures both sides automatically, scales to multiple workers, and supports **English & Russian** (`--lang en|ru`).

---

## How It Works

    [ Clients ] ---> [ Gateway VPS: frps (0.0.0.0) ] ---(QUIC/TCP)---> [ Worker VPS: frpc + VPN ]
                          (optional Nginx on 443 only
                           when you add a domain)

* **No unnecessary Nginx:** AmneziaWG (UDP) and single services without a domain work directly through `frps` (`proxyBindAddr = "0.0.0.0"`).
* **On-demand domain routing:** Nginx (`stream`) is installed and configured automatically **only** when you add a domain to share port `443/tcp`.
* **Built-in scaling:** Running `setup.sh` on a 2nd or 3rd Worker detects the existing `frps` on the Gateway, picks a free port, and adds only the new tunnel.

---

## Quick Start

> **Note:** Intended for **fresh Debian/Ubuntu VPS servers** (though it can also detect existing `3x-ui`, `amnezia-*`, and `signal*` services on a Worker).

On your **Worker VPS**:

    curl -fsSL https://raw.githubusercontent.com/freiv-dev/frp-clean-setup/main/setup.sh -o setup.sh
    chmod +x setup.sh
    sudo ./setup.sh

*(You can pass `--lang en` or `--lang ru` to skip the language prompt.)*

---

## After Setup (Important)

1. **Update client configs / keys:** In your AmneziaWG config or VPN keys, replace the **Worker's IP/port** with the **Gateway's IP and assigned `remotePort`** shown at the end of the script.
2. **If you used a domain:** Point your domain's **DNS A-record** to the **Gateway IP** before connecting.

---

## Monitoring & Self-Healing

Once your tunnels are running, add lightweight monitoring and Telegram alerts (with inside + outside checks and Cloudflare WARP failover) using **[vps-sentry (TunnelGuard)](https://github.com/freiv-dev/vps-sentry)**.

## License

MIT