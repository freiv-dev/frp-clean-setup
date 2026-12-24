#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# frp-clean-setup: Развёртывание Gateway (Nginx stream + frps) на чистом VPS
# Поддержка: Debian / Ubuntu
# ==============================================================================

FRP_VERSION="${FRP_VERSION:-0.72.0}"
BIND_PORT="${BIND_PORT:-2083}"
QUIC_BIND_PORT="${QUIC_BIND_PORT:-443}"
CONF_DIR="/etc/frp"
CONF_FILE="${CONF_DIR}/frps.toml"
SERVICE_FILE="/etc/systemd/system/frps.service"

if [ "$(id -u)" -ne 0 ]; then
  echo "❌ Запустите скрипт от root (sudo ./setup-gateway.sh)"
  exit 1
fi

echo "=================================================================="
echo "🚀 frp-clean-setup: Настройка Gateway (Nginx + frps v${FRP_VERSION})"
echo "=================================================================="

# 1. Установка базовых пакетов и Nginx + stream
apt-get update -qq
apt-get install -y -qq curl tar openssl nginx libnginx-mod-stream ufw
systemctl enable --now nginx

# 2. Автонастройка /etc/nginx/nginx.conf со stream + ssl_preread
if grep -q "stream {" /etc/nginx/nginx.conf; then
  echo "ℹ️  В /etc/nginx/nginx.conf уже есть блок stream { ... } — не трогаю."
else
  BAK="/etc/nginx/nginx.conf.bak.$(date +%F_%H%M%S)"
  cp /etc/nginx/nginx.conf "$BAK"
  cat <<'EOF' >> /etc/nginx/nginx.conf

# --- Added by frp-clean-setup: L4 SNI routing ---
stream {
    map $ssl_preread_server_name $backend_name {
        # Добавляйте сюда домены и upstream'ы из шпаргалки setup-worker.sh:
        # app.example.com    server_app;
        default              127.0.0.1:4443;
    }

    server {
        listen 0.0.0.0:443;
        proxy_pass $backend_name;
        ssl_preread on;
        proxy_timeout 10m;
    }
}
EOF
  if nginx -t; then
    systemctl reload nginx
    echo "✅ Базовый stream-блок добавлен в /etc/nginx/nginx.conf и Nginx перезагружен."
  else
    echo "⚠️  Ошибка nginx -t! Откатываю конфиг из ${BAK}..."
    mv "$BAK" /etc/nginx/nginx.conf
    exit 1
  fi
fi

# 3. Установка бинарника frps
case "$(uname -m)" in
  x86_64|amd64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) echo "❌ Неподдерживаемая архитектура: $(uname -m)"; exit 1 ;;
esac

echo "📦 Скачиваю frps v${FRP_VERSION} (linux_${ARCH})..."
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

curl -fsSL -o "${TMP_DIR}/frp.tar.gz" \
  "https://github.com/fatedier/frp/releases/download/v${FRP_VERSION}/frp_${FRP_VERSION}_linux_${ARCH}.tar.gz"
tar -xzf "${TMP_DIR}/frp.tar.gz" -C "$TMP_DIR"
install -m 0755 "${TMP_DIR}/frp_${FRP_VERSION}_linux_${ARCH}/frps" /usr/local/bin/frps

# 4. Генерация frps.toml
mkdir -p "$CONF_DIR"
OLD_TOKEN=""
if [ -f "$CONF_FILE" ]; then
  OLD_TOKEN="$(grep -E '^\s*auth\.token\s*=' "$CONF_FILE" | sed -E 's/.*=\s*"([^"]+)".*/\1/' || true)"
  cp "$CONF_FILE" "${CONF_FILE}.bak.$(date +%F_%H%M%S)"
fi
AUTH_TOKEN="${AUTH_TOKEN:-${OLD_TOKEN:-$(openssl rand -hex 16)}}"

cat <<EOF > "$CONF_FILE"
bindAddr = "0.0.0.0"
bindPort = ${BIND_PORT}
quicBindPort = ${QUIC_BIND_PORT}
proxyBindAddr = "127.0.0.1"

auth.method = "token"
auth.token = "${AUTH_TOKEN}"
EOF

# 5. systemd-юнит и запуск frps
cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=FRP Server (QUIC ${QUIC_BIND_PORT} / TCP ${BIND_PORT})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/frps -c ${CONF_FILE}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now frps.service

# 6. Фаервол (UFW)
if ufw status | grep -q "Status: active"; then
  ufw allow 443/tcp >/dev/null
  ufw allow "${QUIC_BIND_PORT}/udp" >/dev/null
  ufw allow "${BIND_PORT}/tcp" >/dev/null
fi

echo ""
echo "=================================================================="
echo "✅ Gateway готов!"
echo "=================================================================="
echo "  Версия frps:        $(/usr/local/bin/frps --version)"
echo "  Nginx stream:       0.0.0.0:443/tcp (SNI pass-through)"
echo "  QUIC порт (UDP):    ${QUIC_BIND_PORT}"
echo "  TCP порт (bindPort):${BIND_PORT}"
echo "  proxyBindAddr:      127.0.0.1"
echo "  auth.token:         ${AUTH_TOKEN}"
echo "=================================================================="
echo "Сохраните auth.token — он понадобится для setup-worker.sh."