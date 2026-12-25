#!/usr/bin/env bash
# Reality VPN — установка VPN-сервера VLESS + REALITY (Xray) на Ubuntu/Debian VPS.
#
# Использование:
#   sudo bash install.sh
#   PORT=443 SNI=www.microsoft.com sudo -E bash install.sh
#
# Скрипт ставит Xray, генерирует ключи, пишет конфиг, открывает порт,
# включает BBR и печатает ссылку vless:// для подключения с ПК.
set -euo pipefail

PORT="${PORT:-443}"
SNI="${SNI:-www.microsoft.com}"
CONFIG="${CONFIG:-/usr/local/etc/xray/config.json}"
STATE_DIR="/etc/reality-vpn"
CLIENTS_FILE="${STATE_DIR}/clients.tsv"
LINK_FILE="/root/vless-pc.txt"

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || die "Запустите от root: sudo bash install.sh"
command -v systemctl >/dev/null 2>&1 || die "Нужен Linux с systemd (Ubuntu 22.04/24.04 или Debian 12)"
command -v apt-get >/dev/null 2>&1 || die "Скрипт рассчитан на Ubuntu/Debian (apt-get)"
[[ "${PORT}" =~ ^[0-9]+$ ]] || die "PORT должен быть числом, например PORT=443"

log "Ставлю пакеты: curl, openssl, jq"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl ca-certificates openssl jq >/dev/null

if ! command -v xray >/dev/null 2>&1; then
  log "Устанавливаю Xray (официальный установщик XTLS)..."
  bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install >/dev/null
fi
command -v xray >/dev/null 2>&1 || die "Xray не установился — проверьте, что сервер выходит в интернет"

log "Генерирую UUID и ключи REALITY..."
UUID="$(xray uuid)"
KEYS="$(xray x25519)"
PRIVATE_KEY="$(printf '%s\n' "${KEYS}" | awk -F': ' '/^PrivateKey:|^Private key:/ {print $2; exit}')"
PUBLIC_KEY="$(printf '%s\n' "${KEYS}" | awk -F': ' '/^Password|^Public key:/ {print $2; exit}')"
[[ -n "${PRIVATE_KEY}" && -n "${PUBLIC_KEY}" ]] || die "Не удалось разобрать вывод 'xray x25519'"
SHORT_ID="$(openssl rand -hex 8)"

if [[ -z "${SERVER_IP:-}" ]]; then
  log "Определяю внешний IP сервера..."
  SERVER_IP="$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)"
  if [[ -z "${SERVER_IP}" ]]; then
    SERVER_IP="$(curl -4 -fsS --max-time 10 https://ifconfig.me/ip || true)"
  fi
fi
[[ -n "${SERVER_IP:-}" ]] || die "Не удалось определить IP. Запустите: SERVER_IP=ВАШ_IP sudo -E bash install.sh"
[[ "${SERVER_IP}" =~ ^[0-9.]+$ ]] || die "SERVER_IP выглядит странно: ${SERVER_IP}"

mkdir -p "$(dirname "${CONFIG}")"
if [[ -f "${CONFIG}" ]]; then
  cp -a "${CONFIG}" "${CONFIG}.bak.$(date +%s)"
  warn "Прежний конфиг сохранён рядом как ${CONFIG}.bak.*"
fi

log "Пишу конфиг ${CONFIG} (порт ${PORT}, маскировка под ${SNI})..."
cat > "${CONFIG}" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "vless-reality",
      "listen": "0.0.0.0",
      "port": ${PORT},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "flow": "xtls-rprx-vision",
            "email": "pc"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "${SNI}:443",
          "xver": 0,
          "serverNames": [ "${SNI}" ],
          "privateKey": "${PRIVATE_KEY}",
          "shortIds": [ "${SHORT_ID}" ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [ "http", "tls", "quic" ],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block", "protocol": "blackhole" }
  ],
  "routing": {
    "rules": [
      {
        "type": "field",
        "ip": [
          "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
          "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16",
          "198.18.0.0/15", "224.0.0.0/4", "240.0.0.0/4",
          "::1/128", "fc00::/7", "fe80::/10"
        ],
        "outboundTag": "block"
      }
    ]
  }
}
EOF

if getent group xray >/dev/null 2>&1; then
  chown root:xray "${CONFIG}"
fi
chmod 0640 "${CONFIG}"

xray run -test -config "${CONFIG}" >/dev/null || die "Конфиг не прошёл проверку: xray run -test -config ${CONFIG}"

log "Включаю BBR (ускоряет TCP, особенно на дальних серверах)..."
cat > /etc/sysctl.d/99-reality-vpn.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
sysctl --system >/dev/null 2>&1 || warn "sysctl не применился — не критично, VPN будет работать"

if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  log "Открываю порт ${PORT}/tcp в ufw..."
  ufw allow "${PORT}/tcp" >/dev/null
fi
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  log "Открываю порт ${PORT}/tcp в firewalld..."
  firewall-cmd --permanent --add-port="${PORT}/tcp" >/dev/null
  firewall-cmd --reload >/dev/null
fi

log "Запускаю Xray..."
systemctl enable xray >/dev/null 2>&1 || true
systemctl restart xray
sleep 2
if ! systemctl is-active --quiet xray; then
  journalctl -u xray -n 40 --no-pager >&2 || true
  die "Xray не запустился — лог выше"
fi

install -d -m 0700 "${STATE_DIR}"
{
  printf 'SERVER_IP="%s"\n' "${SERVER_IP}"
  printf 'PORT="%s"\n' "${PORT}"
  printf 'SNI="%s"\n' "${SNI}"
  printf 'PUBLIC_KEY="%s"\n' "${PUBLIC_KEY}"
  printf 'CONFIG="%s"\n' "${CONFIG}"
} > "${STATE_DIR}/meta.env"
chmod 0600 "${STATE_DIR}/meta.env"

{
  printf '# имя\tuuid\tshortId\n'
  printf 'pc\t%s\t%s\n' "${UUID}" "${SHORT_ID}"
} > "${CLIENTS_FILE}"
chmod 0600 "${CLIENTS_FILE}"

LINK="vless://${UUID}@${SERVER_IP}:${PORT}?type=tcp&security=reality&pbk=${PUBLIC_KEY}&fp=chrome&sni=${SNI}&sid=${SHORT_ID}&flow=xtls-rprx-vision&encryption=none#Reality-VPN"
(
  umask 077
  printf '%s\n' "${LINK}" > "${LINK_FILE}"
)

cat <<EOF

================================================================
 Готово! VPN-сервер поднят.
   IP: ${SERVER_IP}   порт: ${PORT}   маскировка: ${SNI}

 Ссылка для подключения (сохранена в ${LINK_FILE}):

${LINK}

 Скопируйте её целиком в буфер обмена и вставьте в клиент на ПК.
 Инструкция для Windows: client/windows/README.md
================================================================
EOF
