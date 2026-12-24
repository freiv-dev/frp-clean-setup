#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# frp-clean-setup: Настройка Worker (автопроверка сервисов + frpc)
# ==============================================================================

FRP_VERSION="${FRP_VERSION:-0.72.0}"
CONF_DIR="/etc/frp"
CONF_FILE="${CONF_DIR}/frpc.toml"
SERVICE_FILE="/etc/systemd/system/frpc.service"

if [ "$(id -u)" -ne 0 ]; then
  echo "❌ Запустите скрипт от root (sudo ./setup-worker.sh)"
  exit 1
fi

detect_or_install_services() {
  local FOUND_ANY=0
  echo "🔍 Проверяю установленные сервисы на этом сервере..."

  if systemctl list-unit-files 2>/dev/null | grep -q '^x-ui\.service'; then
    echo "  ✅ Найдена панель 3x-ui"
    FOUND_ANY=1
  fi

  if command -v docker >/dev/null 2>&1; then
    local CONTAINERS
    CONTAINERS="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -E '^(amnezia-|signal)' || true)"
    if [ -n "$CONTAINERS" ]; then
      echo "  ✅ Найдены контейнеры:"
      echo "$CONTAINERS" | sed 's/^/     - /'
      FOUND_ANY=1
    fi
  fi

  if [ "$FOUND_ANY" -eq 0 ]; then
    echo ""
    echo "ℹ️  На этом сервере не обнаружены ни 3x-ui, ни контейнеры Amnezia/Signal."
    echo "Хотите установить базовый сервис прямо сейчас?"
    echo "  1) Установить панель 3x-ui (официальный скрипт MHSanaei/3x-ui)"
    echo "  2) Ничего не ставить — просто пробросить порт вручную"
    read -r -p "Выберите вариант [1/2]: " SVC_CHOICE

    if [ "$SVC_CHOICE" = "1" ]; then
      echo "📦 Запускаю официальный установщик 3x-ui..."
      bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh)
      echo "✅ 3x-ui установлен! Ниже добавьте его порт(ы) в frpc.toml."
    else
      echo "⏭  Пропускаю установку сервисов."
    fi
  fi
}

echo "=================================================================="
echo "🚀 frp-clean-setup: Настройка Worker (frpc v${FRP_VERSION})"
echo "=================================================================="

detect_or_install_services

# 1. Установка бинарника frpc
if [ ! -x /usr/local/bin/frpc ]; then
  case "$(uname -m)" in
    x86_64|amd64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *) echo "❌ Неподдерживаемая архитектура: $(uname -m)"; exit 1 ;;
  esac

  echo "📦 Скачиваю frpc v${FRP_VERSION} (linux_${ARCH})..."
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT

  curl -fsSL -o "${TMP_DIR}/frp.tar.gz" \
    "https://github.com/fatedier/frp/releases/download/v${FRP_VERSION}/frp_${FRP_VERSION}_linux_${ARCH}.tar.gz"
  tar -xzf "${TMP_DIR}/frp.tar.gz" -C "$TMP_DIR"
  install -m 0755 "${TMP_DIR}/frp_${FRP_VERSION}_linux_${ARCH}/frpc" /usr/local/bin/frpc
fi

# 2. Первичное создание /etc/frp/frpc.toml
mkdir -p "$CONF_DIR"
if [ ! -f "$CONF_FILE" ]; then
  read -r -p "Введите IP или домен Gateway (serverAddr): " SERVER_ADDR
  read -r -p "Введите auth.token с Gateway: " AUTH_TOKEN
  echo "Выберите транспорт до Gateway:"
  echo "  1) QUIC (UDP 443) [рекомендуется]"
  echo "  2) TCP (2083)"
  read -r -p "Вариант [1/2]: " TR_CHOICE

  if [ "$TR_CHOICE" = "2" ]; then
    cat <<EOF > "$CONF_FILE"
serverAddr = "${SERVER_ADDR}"
serverPort = 2083

auth.method = "token"
auth.token = "${AUTH_TOKEN}"
EOF
  else
    cat <<EOF > "$CONF_FILE"
serverAddr = "${SERVER_ADDR}"
serverPort = 443
transport.protocol = "quic"

auth.method = "token"
auth.token = "${AUTH_TOKEN}"
EOF
  fi
fi

# 3. Добавление нового прокси
echo ""
echo "Добавление обратного туннеля в ${CONF_FILE}:"
read -r -p "Имя прокси (например, $(hostname -s)-3xui): " PROXY_NAME
read -r -p "Протокол [tcp/udp] (по умолчанию tcp): " PROTO
PROTO="${PROTO:-tcp}"
PROTO="$(echo "$PROTO" | tr '[:upper:]' '[:lower:]')"
read -r -p "Локальный порт на этом сервере (localPort): " LOCAL_PORT
read -r -p "Удалённый порт на Gateway (remotePort): " REMOTE_PORT

cp "$CONF_FILE" "${CONF_FILE}.bak.$(date +%F_%H%M%S)"
cat <<EOF >> "$CONF_FILE"

[[proxies]]
name = "${PROXY_NAME}"
type = "${PROTO}"
localIP = "127.0.0.1"
localPort = ${LOCAL_PORT}
remotePort = ${REMOTE_PORT}
EOF

# 4. systemd-юнит и запуск
cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=FRP Reverse Tunnel Client
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/frpc -c ${CONF_FILE}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

/usr/local/bin/frpc verify -c "$CONF_FILE"
systemctl daemon-reload
systemctl enable --now frpc.service
systemctl restart frpc.service

echo ""
echo "=================================================================="
echo "✅ Прокси [${PROXY_NAME}] запущен (${PROTO}: 127.0.0.1:${LOCAL_PORT} -> Gateway:${REMOTE_PORT})"
echo "=================================================================="
echo "📋 Добавьте в блок stream { ... } файла /etc/nginx/nginx.conf на Gateway:"
if [ "$PROTO" = "udp" ]; then
  cat <<EOF

    server {
        listen <GATEWAY_IP>:${REMOTE_PORT} udp;
        proxy_pass 127.0.0.1:${REMOTE_PORT};
        proxy_timeout 10m;
    }

Затем выполните:
    sudo nginx -t && sudo systemctl reload nginx && sudo ufw allow ${REMOTE_PORT}/udp
EOF
else
  cat <<EOF

    # 1. Внутри map \$ssl_preread_server_name \$backend_name { ... }:
        app.example.com    server_${PROXY_NAME};

    # 2. Описание upstream:
    upstream server_${PROXY_NAME} {
        server 127.0.0.1:${REMOTE_PORT};
    }

Затем выполните:
    sudo nginx -t && sudo systemctl reload nginx
EOF
fi
echo "=================================================================="