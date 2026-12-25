#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# frp-clean-setup v2: Unified Gateway + Worker Installer (EN/RU, SSH, Auto-SNI)
# Run on Worker VPS: sudo ./setup.sh [--lang en|ru]
# ==============================================================================

FRP_VERSION="${FRP_VERSION:-0.72.0}"
BIND_PORT="${BIND_PORT:-2083}"
QUIC_BIND_PORT="${QUIC_BIND_PORT:-443}"
FRPC_CONF="/etc/frp/frpc.toml"
FRPC_SVC="/etc/systemd/system/frpc.service"

LANG_MODE="${FRP_LANG:-}"
if [ "${1:-}" = "--lang" ] && [ -n "${2:-}" ]; then
  LANG_MODE="$2"
fi

# Colors
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

# Language selection (default: English)
if [ -z "$LANG_MODE" ]; then
  echo "Select language / Выберите язык:"
  echo "  1) English [default]"
  echo "  2) Русский"
  read -r -p "Choice / Выбор [1/2]: " LANG_CHOICE
  if [ "$LANG_CHOICE" = "2" ]; then
    LANG_MODE="ru"
  else
    LANG_MODE="en"
  fi
fi

t() {
  if [ "$LANG_MODE" = "ru" ]; then
    printf '%s' "$2"
  else
    printf '%s' "$1"
  fi
}

info() { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()   { echo -e "${GREEN}[OK]${NC}   $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[ERR]${NC}  $*" >&2; }

if [ "$(id -u)" -ne 0 ]; then
  err "$(t "Please run as root: sudo ./setup.sh" "Запустите скрипт от root: sudo ./setup.sh")"
  exit 1
fi

echo ""
echo "=================================================================="
echo "  frp-clean-setup v2 — $(t "Unified Installer (Worker -> SSH -> Gateway)" "Единый установщик (Worker -> SSH -> Gateway)")"
echo "=================================================================="
echo ""

# ------------------------------------------------------------------------------
# Step 1. SSH connection to Gateway (single ControlMaster session)
# ------------------------------------------------------------------------------
info "$(t "[1/6] Configuring SSH connection to Gateway..." "[1/6] Настройка SSH-подключения к входному серверу (Gateway)...")"
read -r -p "$(t "Gateway IP or domain: " "IP или домен Gateway: ")" GW_HOST
read -r -p "$(t "Gateway SSH port [22]: " "SSH-порт Gateway [22]: ")" GW_SSH_PORT
GW_SSH_PORT="${GW_SSH_PORT:-22}"
read -r -p "$(t "Gateway SSH user [root]: " "SSH-пользователь Gateway [root]: ")" GW_USER
GW_USER="${GW_USER:-root}"

if [ -z "$GW_HOST" ]; then
  err "$(t "Gateway IP/domain cannot be empty." "IP/домен Gateway не может быть пустым.")"
  exit 1
fi

SSH_SOCK="/tmp/frp-setup-ssh-$$.sock"
SSH_OPTS=(-p "$GW_SSH_PORT" -o StrictHostKeyChecking=accept-new -o ControlMaster=auto -o ControlPath="$SSH_SOCK" -o ControlPersist=10m -o ConnectTimeout=10)

cleanup() {
  if [ -S "$SSH_SOCK" ]; then
    ssh "${SSH_OPTS[@]}" -O exit "${GW_USER}@${GW_HOST}" >/dev/null 2>&1 || true
  fi
  rm -f "$SSH_SOCK"
}
trap cleanup EXIT

info "$(t "Connecting to ${GW_USER}@${GW_HOST}:${GW_SSH_PORT} (password asked only once)..." "Подключаюсь к ${GW_USER}@${GW_HOST}:${GW_SSH_PORT} (пароль спросится только один раз)...")"
if ! ssh "${SSH_OPTS[@]}" "${GW_USER}@${GW_HOST}" "echo OK" >/dev/null; then
  err "$(t "Failed to connect to Gateway over SSH." "Не удалось подключиться к Gateway по SSH.")"
  exit 1
fi
ok "$(t "SSH connection to Gateway established!" "Соединение с Gateway успешно установлено!")"

gw_exec() {
  ssh "${SSH_OPTS[@]}" "${GW_USER}@${GW_HOST}" "$@"
}

# ------------------------------------------------------------------------------
# Step 2. Inspect Gateway (fresh install vs scaling mode)
# ------------------------------------------------------------------------------
echo ""
info "$(t "[2/6] Inspecting Gateway state..." "[2/6] Проверяю состояние Gateway...")"

GW_HAS_FRPS="$(gw_exec "test -f /etc/frp/frps.toml && echo yes || echo no")"
GW_PUBLIC_IP="$(gw_exec "curl -s4 --max-time 4 https://api.ipify.org || hostname -I | awk '{print \$1}'")"

if [ "$GW_HAS_FRPS" = "yes" ]; then
  ok "$(t "Existing frps detected on Gateway — scaling mode!" "Обнаружен существующий frps на Gateway — режим масштабирования!")"
  AUTH_TOKEN="$(gw_exec "grep -E '^\s*auth\.token\s*=' /etc/frp/frps.toml | sed -E 's/.*=\s*\"([^\"]+)\".*/\1/' | head -n1")"
  BIND_PORT="$(gw_exec "grep -E '^\s*bindPort\s*=' /etc/frp/frps.toml | sed -E 's/.*=\s*([0-9]+).*/\1/' | head -n1")"
  QUIC_BIND_PORT="$(gw_exec "grep -E '^\s*quicBindPort\s*=' /etc/frp/frps.toml | sed -E 's/.*=\s*([0-9]+).*/\1/' | head -n1")"
  BIND_PORT="${BIND_PORT:-2083}"
  QUIC_BIND_PORT="${QUIC_BIND_PORT:-443}"

  info "$(t "Currently bound frps ports on Gateway:" "Занятые порты frps на Gateway:")"
  gw_exec "ss -tulnp 2>/dev/null | grep '\"frps\"' | awk '{print \$1, \$5}' | sort -u" | sed 's/^/       /' || true
else
  info "$(t "No frps found on Gateway — will install clean frps (no Nginx needed unless you add a domain)." "frps на Gateway не найден — поставлю чистый frps (Nginx не нужен, пока не добавите домен).")"
  AUTH_TOKEN="$(openssl rand -hex 16 2>/dev/null || tr -dc 'a-zA-Z0-9' </dev/urandom | head -c 32)"
fi

# ------------------------------------------------------------------------------
# Step 3. Install frps on Gateway (direct mode: proxyBindAddr = "0.0.0.0")
# ------------------------------------------------------------------------------
echo ""
info "$(t "[3/6] Preparing Gateway (${GW_HOST})..." "[3/6] Подготавливаю Gateway (${GW_HOST})...")"

if [ "$GW_HAS_FRPS" = "no" ]; then
  gw_exec "FRP_VERSION='${FRP_VERSION}' BIND_PORT='${BIND_PORT}' QUIC_BIND_PORT='${QUIC_BIND_PORT}' AUTH_TOKEN='${AUTH_TOKEN}' bash -s" <<'EOF_GW'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y -qq curl tar openssl python3 >/dev/null

case "$(uname -m)" in
  x86_64|amd64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) echo "[ERR] Unsupported arch: $(uname -m)" >&2; exit 1 ;;
esac

TMP_DIR="$(mktemp -d)"
curl -fsSL -o "${TMP_DIR}/frp.tar.gz" \
  "https://github.com/fatedier/frp/releases/download/v${FRP_VERSION}/frp_${FRP_VERSION}_linux_${ARCH}.tar.gz"
tar -xzf "${TMP_DIR}/frp.tar.gz" -C "$TMP_DIR"
install -m 0755 "${TMP_DIR}/frp_${FRP_VERSION}_linux_${ARCH}/frps" /usr/local/bin/frps
rm -rf "$TMP_DIR"

mkdir -p /etc/frp
cat <<TOML > /etc/frp/frps.toml
bindAddr = "0.0.0.0"
bindPort = ${BIND_PORT}
quicBindPort = ${QUIC_BIND_PORT}
proxyBindAddr = "0.0.0.0"

auth.method = "token"
auth.token = "${AUTH_TOKEN}"
TOML
chmod 600 /etc/frp/frps.toml

cat <<UNIT > /etc/systemd/system/frps.service
[Unit]
Description=FRP Reverse Tunnel Server (frps)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/frps -c /etc/frp/frps.toml
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now frps.service

if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow "${QUIC_BIND_PORT}/udp" >/dev/null 2>&1 || true
  ufw allow "${BIND_PORT}/tcp" >/dev/null 2>&1 || true
fi
EOF_GW
  ok "$(t "frps v${FRP_VERSION} installed and running on Gateway (direct mode, no Nginx)." "frps v${FRP_VERSION} установлен и запущен на Gateway (прямой режим, без Nginx).")"
else
  ok "$(t "frps is already running on Gateway — skipping reinstall." "frps уже работает на Gateway — переустановка не требуется.")"
fi

# ------------------------------------------------------------------------------
# Step 4. Detect services on Worker & install frpc
# ------------------------------------------------------------------------------
echo ""
info "$(t "[4/6] Checking services and installing frpc on Worker..." "[4/6] Проверяю сервисы и ставлю frpc на этом сервере (Worker)...")"

FOUND_ANY=0
if systemctl list-unit-files 2>/dev/null | grep -q '^x-ui\.service'; then
  ok "$(t "Found 3x-ui panel" "Найдена панель 3x-ui")"
  FOUND_ANY=1
fi
if command -v docker >/dev/null 2>&1; then
  CONTAINERS="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -E '^(amnezia-|signal)' || true)"
  if [ -n "$CONTAINERS" ]; then
    ok "$(t "Found Docker containers:" "Найдены Docker-контейнеры:")"
    echo "$CONTAINERS" | sed 's/^/       - /'
    FOUND_ANY=1
  fi
fi

if [ "$FOUND_ANY" -eq 0 ]; then
  echo ""
  info "$(t "No 3x-ui / Amnezia / Signal services detected on this Worker." "На этом Worker не найдены 3x-ui / Amnezia / Signal.")"
  echo "  1) $(t "Install 3x-ui panel (official MHSanaei/3x-ui script)" "Установить панель 3x-ui (официальный скрипт MHSanaei/3x-ui)")"
  echo "  2) $(t "Skip — forward an existing port manually" "Ничего не ставить — пробросить существующий порт вручную")"
  read -r -p "$(t "Select option [1/2]: " "Выберите вариант [1/2]: ")" SVC_CHOICE
  if [ "$SVC_CHOICE" = "1" ]; then
    bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh)
    ok "$(t "3x-ui installed." "3x-ui установлен.")"
  fi
fi

if [ ! -x /usr/local/bin/frpc ]; then
  case "$(uname -m)" in
    x86_64|amd64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *) err "$(t "Unsupported architecture: $(uname -m)" "Неподдерживаемая архитектура: $(uname -m)")"; exit 1 ;;
  esac
  info "$(t "Downloading frpc v${FRP_VERSION} (linux_${ARCH})..." "Скачиваю frpc v${FRP_VERSION} (linux_${ARCH})...")"
  TMP_DIR="$(mktemp -d)"
  curl -fsSL -o "${TMP_DIR}/frp.tar.gz" \
    "https://github.com/fatedier/frp/releases/download/v${FRP_VERSION}/frp_${FRP_VERSION}_linux_${ARCH}.tar.gz"
  tar -xzf "${TMP_DIR}/frp.tar.gz" -C "$TMP_DIR"
  install -m 0755 "${TMP_DIR}/frp_${FRP_VERSION}_linux_${ARCH}/frpc" /usr/local/bin/frpc
  rm -rf "$TMP_DIR"
  ok "$(t "frpc v${FRP_VERSION} installed." "frpc v${FRP_VERSION} установлен.")"
fi

mkdir -p /etc/frp
if [ ! -f "$FRPC_CONF" ]; then
  echo ""
  echo "$(t "Select tunnel transport to Gateway:" "Выберите транспорт до Gateway:")"
  echo "  1) QUIC (UDP ${QUIC_BIND_PORT}) [$(t "recommended" "рекомендуется")]"
  echo "  2) TCP (${BIND_PORT})"
  read -r -p "$(t "Option [1/2]: " "Вариант [1/2]: ")" TR_CHOICE
  if [ "$TR_CHOICE" = "2" ]; then
    cat <<EOF > "$FRPC_CONF"
serverAddr = "${GW_HOST}"
serverPort = ${BIND_PORT}

auth.method = "token"
auth.token = "${AUTH_TOKEN}"
EOF
  else
    cat <<EOF > "$FRPC_CONF"
serverAddr = "${GW_HOST}"
serverPort = ${QUIC_BIND_PORT}
transport.protocol = "quic"

auth.method = "token"
auth.token = "${AUTH_TOKEN}"
EOF
  fi
  chmod 600 "$FRPC_CONF"
  ok "$(t "Created base ${FRPC_CONF}" "Создан базовый ${FRPC_CONF}")"
fi

# ------------------------------------------------------------------------------
# Step 5. Configure proxy (Direct UDP/TCP or Domain on port 443)
# ------------------------------------------------------------------------------
echo ""
info "$(t "[5/6] Configuring new reverse tunnel..." "[5/6] Настройка нового обратного туннеля...")"

DEFAULT_NAME="$(hostname -s)-svc"
read -r -p "$(t "Name for this tunnel [${DEFAULT_NAME}]: " "Имя для этого туннеля [${DEFAULT_NAME}]: ")" PROXY_NAME
PROXY_NAME="${PROXY_NAME:-$DEFAULT_NAME}"
PROXY_NAME="$(echo "$PROXY_NAME" | tr -c 'a-zA-Z0-9_-' '_')"

echo ""
echo "$(t "What type of traffic does your service use?" "Какой тип трафика использует ваш сервис?")"
echo "  1) TCP — $(t "3x-ui, Xray, Signal, websites (default)" "3x-ui, Xray, Signal, сайты (по умолчанию)")"
echo "  2) UDP — $(t "AmneziaWG, WireGuard, game servers" "AmneziaWG, WireGuard, игровые серверы")"
read -r -p "$(t "Choice [1/2]: " "Выбор [1/2]: ")" PROTO_CHOICE
if [ "$PROTO_CHOICE" = "2" ]; then
  PROTO="udp"
else
  PROTO="tcp"
fi

read -r -p "$(t "Which local port is your service running on? (localPort): " "На каком локальном порту работает сервис на этом сервере? (localPort): ")" LOCAL_PORT

DOMAIN=""
if [ "$PROTO" = "tcp" ]; then
  echo ""
  echo "$(t "Do you want to access this service via a domain name on port 443?" "Нужен ли доступ к этому сервису по домену через порт 443?")"
  echo "$(t "(Useful if you plan to run several services/domains on one Gateway IP)" "(Удобно, если хотите повесить несколько сервисов/доменов на один IP)")"
  read -r -p "$(t "Enter domain (e.g. app.example.com) or press Enter to skip: " "Введите домен (например, app.example.com) или нажмите Enter, чтобы пропустить: ")" DOMAIN
fi

find_free_port() {
  local start="$1"
  local proto="$2"
  gw_exec "python3 -c '
import socket
p = ${start}
kind = socket.SOCK_DGRAM if \"${proto}\" == \"udp\" else socket.SOCK_STREAM
while p < 65535:
    s = socket.socket(socket.AF_INET, kind)
    try:
        s.bind((\"0.0.0.0\", p))
        s.close()
        print(p)
        break
    except OSError:
        s.close()
        p += 1
'"
}

SUGGESTED_PORT="11443"
[ "$PROTO" = "udp" ] && SUGGESTED_PORT="1075"
FREE_PORT="$(find_free_port "$SUGGESTED_PORT" "$PROTO")"

read -r -p "$(t "Port on Gateway (remotePort) [${FREE_PORT}]: " "Порт на Gateway (remotePort) [${FREE_PORT}]: ")" REMOTE_PORT
REMOTE_PORT="${REMOTE_PORT:-$FREE_PORT}"

cp "$FRPC_CONF" "${FRPC_CONF}.bak.$(date +%F_%H%M%S)"
cat <<EOF >> "$FRPC_CONF"

[[proxies]]
name = "${PROXY_NAME}"
type = "${PROTO}"
localIP = "127.0.0.1"
localPort = ${LOCAL_PORT}
remotePort = ${REMOTE_PORT}
EOF

if ! /usr/local/bin/frpc verify -c "$FRPC_CONF" >/dev/null; then
  err "$(t "frpc.toml verification failed! Rolling back..." "Ошибка проверки frpc.toml! Откатываю конфиг...")"
  mv "$(ls -t "${FRPC_CONF}".bak.* | head -n1)" "$FRPC_CONF"
  exit 1
fi

cat <<EOF > "$FRPC_SVC"
[Unit]
Description=FRP Reverse Tunnel Client
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/frpc -c ${FRPC_CONF}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now frpc.service
systemctl restart frpc.service
sleep 2
ok "$(t "Tunnel [${PROXY_NAME}] (${PROTO}: 127.0.0.1:${LOCAL_PORT} -> Gateway:${REMOTE_PORT}) is up!" "Туннель [${PROXY_NAME}] (${PROTO}: 127.0.0.1:${LOCAL_PORT} -> Gateway:${REMOTE_PORT}) запущен!")"

# ------------------------------------------------------------------------------
# Step 6. Finalize Gateway: Direct UFW open OR On-demand Nginx (domain routing)
# ------------------------------------------------------------------------------
echo ""
if [ "$PROTO" = "tcp" ] && [ -n "$DOMAIN" ]; then
  info "$(t "[6/6] Domain requested — configuring Nginx on Gateway (will install automatically if missing)..." "[6/6] Указан домен — настраиваю Nginx на Gateway (поставлю автоматически, если нет)...")"

  # Check if 443/tcp is occupied by something other than nginx
  PORT443_OWNER="$(gw_exec "ss -tlnp 2>/dev/null | grep ':443 ' | awk '{print \$NF}' | head -n1 || true")"
  if [ -n "$PORT443_OWNER" ] && ! echo "$PORT443_OWNER" | grep -q 'nginx'; then
    warn "$(t "Port 443 on Gateway is currently used by another service: ${PORT443_OWNER}" "Порт 443 на Gateway сейчас занят другим сервисом: ${PORT443_OWNER}")"
    warn "$(t "To host multiple domains on port 443, Nginx needs to own port 443. Please move that service to a different port (e.g., 11443) and run this script again." "Чтобы несколько доменов работали через порт 443, его должен занять Nginx. Перенесите тот сервис на другой порт (например, 11443) и запустите скрипт снова.")"
    exit 1
  fi

  gw_exec "PROXY_NAME='${PROXY_NAME}' REMOTE_PORT='${REMOTE_PORT}' DOMAIN='${DOMAIN}' bash -s" <<'EOF_NGX'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

if ! command -v nginx >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq nginx libnginx-mod-stream >/dev/null
  systemctl enable --now nginx
fi

if ! grep -q "stream {" /etc/nginx/nginx.conf; then
  cp /etc/nginx/nginx.conf "/etc/nginx/nginx.conf.bak.$(date +%F_%H%M%S)"
  cat <<'NGX' >> /etc/nginx/nginx.conf

# --- Added by frp-clean-setup: L4 domain routing ---
stream {
    map $ssl_preread_server_name $backend_name {
        # AUTO-ROUTES-HERE
        default              127.0.0.1:4443;
    }

    server {
        listen 0.0.0.0:443;
        proxy_pass $backend_name;
        ssl_preread on;
        proxy_timeout 10m;
    }
}
NGX
fi

python3 - <<'PY'
import os, re, shutil, subprocess, sys, time

conf_path = '/etc/nginx/nginx.conf'
backup_path = f'{conf_path}.bak.{time.strftime("%Y-%m-%d_%H%M%S")}'
shutil.copy2(conf_path, backup_path)

with open(conf_path, 'r', encoding='utf-8') as f:
    txt = f.read()

proxy_name = os.environ['PROXY_NAME']
remote_port = os.environ['REMOTE_PORT']
domain = os.environ['DOMAIN'].strip()
upstream_name = f'server_{proxy_name}'

map_line = f'        {domain}    {upstream_name};\n'
if domain not in txt:
    if '# AUTO-ROUTES-HERE' in txt:
        txt = txt.replace('# AUTO-ROUTES-HERE', f'# AUTO-ROUTES-HERE\n{map_line}', 1)
    else:
        txt = re.sub(r'(map\s+\$ssl_preread_server_name\s+\$[a-zA-Z0-9_]+\s*\{)', r'\1\n' + map_line, txt, count=1)

if f'upstream {upstream_name}' not in txt:
    block = f'\n    upstream {upstream_name} {{\n        server 127.0.0.1:{remote_port};\n    }}\n'
    idx = txt.rfind('}')
    txt = txt[:idx] + block + txt[idx:]

with open(conf_path, 'w', encoding='utf-8') as f:
    f.write(txt)

res = subprocess.run(['nginx', '-t'], capture_output=True, text=True)
if res.returncode != 0:
    shutil.copy2(backup_path, conf_path)
    print(res.stderr, file=sys.stderr)
    sys.exit(1)

subprocess.run(['systemctl', 'reload', 'nginx'], check=True)
PY

if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow 443/tcp >/dev/null 2>&1 || true
fi
EOF_NGX
  ok "$(t "Nginx on Gateway installed/updated, verified (nginx -t), and reloaded!" "Nginx на Gateway установлен/обновлён, проверен (nginx -t) и перезагружен!")"
else
  info "$(t "[6/6] Direct mode — opening ${REMOTE_PORT}/${PROTO} in UFW on Gateway (no Nginx needed)..." "[6/6] Прямой режим — открываю ${REMOTE_PORT}/${PROTO} в UFW на Gateway (Nginx не требуется)...")"
  gw_exec "command -v ufw >/dev/null 2>&1 && ufw status | grep -q 'Status: active' && ufw allow ${REMOTE_PORT}/${PROTO} >/dev/null || true"
  ok "$(t "Direct port ${GW_PUBLIC_IP}:${REMOTE_PORT}/${PROTO} is ready!" "Прямой порт ${GW_PUBLIC_IP}:${REMOTE_PORT}/${PROTO} готов!")"
fi

echo ""
echo "=================================================================="
echo "  $(t "DONE! Tunnel is fully configured on both ends." "ГОТОВО! Туннель полностью настроен с обеих сторон.")"
echo "=================================================================="
echo "  $(t "Proxy:" "Прокси:")         ${PROXY_NAME} (${PROTO})"
echo "  Worker:         127.0.0.1:${LOCAL_PORT}"
echo "  Gateway:        ${GW_PUBLIC_IP}:${REMOTE_PORT}"
if [ -n "$DOMAIN" ]; then
  echo "  $(t "Domain:" "Домен:")         ${DOMAIN} -> https://${DOMAIN}:443"
else
  echo "  $(t "Direct access:" "Прямой доступ:")  ${GW_PUBLIC_IP}:${REMOTE_PORT}/${PROTO}"
fi
echo ""
echo "  $(t "To add another service or connect a 2nd Worker," "Чтобы добавить ещё один сервис или подключить 2-й Worker —")"
echo "  $(t "just run sudo ./setup.sh on that Worker." "просто запустите sudo ./setup.sh на нужном Worker.")"
echo "=================================================================="