#!/usr/bin/env bash
# Управление устройствами Reality VPN на сервере.
#
# Команды:
#   list          — показать список устройств
#   add <имя>     — добавить устройство и напечатать ссылку для него
#   link <имя>    — напечатать ссылку устройства
#   qr <имя>      — показать QR-код ссылки устройства (для телефона)
#   remove <имя>  — удалить устройство
set -euo pipefail

STATE_DIR="/etc/reality-vpn"
META="${STATE_DIR}/meta.env"
CLIENTS="${STATE_DIR}/clients.tsv"

die()  { printf '[x] %s\n' "$*" >&2; exit 1; }
warn() { printf '[!] %s\n' "$*" >&2; }

[[ "${EUID}" -eq 0 ]] || die "Запустите от root: sudo bash manage.sh $*"
[[ -f "${META}" ]] || die "Сервер ещё не настроен: сначала запустите install.sh"
# shellcheck disable=SC1090
source "${META}"
[[ -f "${CLIENTS}" ]] || die "Не найден список устройств ${CLIENTS}"

build_link() {
  local uuid="$1" sid="$2" name="$3" label
  label="$(printf '%s' "${name}" | tr -c 'A-Za-z0-9._-' '_')"
  printf 'vless://%s@%s:%s?type=tcp&security=reality&pbk=%s&fp=chrome&sni=%s&sid=%s&flow=xtls-rprx-vision&encryption=none#%s\n' \
    "${uuid}" "${SERVER_IP}" "${PORT}" "${PUBLIC_KEY}" "${SNI}" "${sid}" "${label}"
}

find_row() {
  awk -F'\t' -v n="$1" 'NR > 1 && $1 == n { print $0; found = 1 } END { exit (found ? 0 : 1) }' "${CLIENTS}"
}

cmd_list() {
  printf '%-16s %s\n' "УСТРОЙСТВО" "ID"
  awk -F'\t' 'NR > 1 { printf "%-16s %s\n", $1, $2 }' "${CLIENTS}"
}

cmd_link() {
  local name="${1:-}" row uuid sid
  [[ -n "${name}" ]] || die "Укажите имя устройства: sudo bash manage.sh link <имя>"
  row="$(find_row "${name}")" || die "Устройство '${name}' не найдено"
  uuid="$(printf '%s\n' "${row}" | cut -f2)"
  sid="$(printf '%s\n' "${row}" | cut -f3)"
  build_link "${uuid}" "${sid}" "${name}"
}

cmd_qr() {
  local name="${1:-}" link
  [[ -n "${name}" ]] || die "Укажите имя устройства: sudo bash manage.sh qr <имя>"
  link="$(cmd_link "${name}")"

  if ! command -v qrencode >/dev/null 2>&1; then
    echo "Ставлю qrencode (программа, которая рисует QR-коды)..."
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update -qq >/dev/null 2>&1 || true
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qrencode >/dev/null 2>&1 || true
    fi
  fi

  echo
  echo "Ссылка для устройства '${name}':"
  echo "${link}"
  echo
  if command -v qrencode >/dev/null 2>&1; then
    echo "QR-код — отсканируйте его камерой телефона:"
    echo
    qrencode -t ANSIUTF8 -m 2 "${link}" || qrencode -t UTF8 -m 2 "${link}" || true
    echo
  else
    warn "qrencode не установился — QR-кода не будет. Скопируйте ссылку выше в телефон."
  fi
}

cmd_add() {
  local name="${1:-}" uuid sid tmp
  [[ -n "${name}" ]] || die "Укажите имя устройства: sudo bash manage.sh add <имя>"
  [[ "${name}" != *$'\t'* && "${name}" != *' '* ]] || die "Имя должно быть без пробелов и табуляции"
  if find_row "${name}" >/dev/null 2>&1; then
    echo "Устройство '${name}' уже есть. Ссылка:"
    cmd_link "${name}"
    return 0
  fi

  uuid="$(xray uuid)"
  sid="$(openssl rand -hex 8)"
  tmp="$(mktemp)"
  jq --arg id "${uuid}" --arg name "${name}" --arg sid "${sid}" '
    .inbounds[0].settings.clients += [{ "id": $id, "flow": "xtls-rprx-vision", "email": $name }]
    | .inbounds[0].streamSettings.realitySettings.shortIds += [ $sid ]
  ' "${CONFIG}" > "${tmp}"
  if ! xray run -test -config "${tmp}" >/dev/null; then
    rm -f "${tmp}"
    die "Новый конфиг не прошёл проверку, изменения отменены"
  fi
  chmod 0640 "${tmp}"
  if getent group xray >/dev/null 2>&1; then
    chown root:xray "${tmp}"
  fi
  mv "${tmp}" "${CONFIG}"

  printf '%s\t%s\t%s\n' "${name}" "${uuid}" "${sid}" >> "${CLIENTS}"

  systemctl restart xray
  sleep 1
  systemctl is-active --quiet xray || die "Xray не запустился — смотрите: journalctl -u xray -n 50"

  echo "Устройство '${name}' добавлено. Ссылка:"
  build_link "${uuid}" "${sid}" "${name}"
}

cmd_remove() {
  local name="${1:-}" row uuid sid tmp
  [[ -n "${name}" ]] || die "Укажите имя устройства: sudo bash manage.sh remove <имя>"
  row="$(find_row "${name}")" || die "Устройство '${name}' не найдено"
  [[ "$(awk -F'\t' 'NR > 1' "${CLIENTS}" | wc -l)" -gt 1 ]] || die "Это последнее устройство — удалять его нельзя"

  uuid="$(printf '%s\n' "${row}" | cut -f2)"
  sid="$(printf '%s\n' "${row}" | cut -f3)"
  tmp="$(mktemp)"
  jq --arg id "${uuid}" --arg sid "${sid}" '
    .inbounds[0].settings.clients |= map(select(.id != $id))
    | .inbounds[0].streamSettings.realitySettings.shortIds |= map(select(. != $sid))
  ' "${CONFIG}" > "${tmp}"
  if ! xray run -test -config "${tmp}" >/dev/null; then
    rm -f "${tmp}"
    die "Новый конфиг не прошёл проверку, изменения отменены"
  fi
  chmod 0640 "${tmp}"
  if getent group xray >/dev/null 2>&1; then
    chown root:xray "${tmp}"
  fi
  mv "${tmp}" "${CONFIG}"

  tmp="$(mktemp)"
  awk -F'\t' -v n="${name}" 'NR == 1 || $1 != n' "${CLIENTS}" > "${tmp}"
  chmod 0600 "${tmp}"
  mv "${tmp}" "${CLIENTS}"

  systemctl restart xray
  sleep 1
  systemctl is-active --quiet xray || die "Xray не запустился — смотрите: journalctl -u xray -n 50"

  echo "Устройство '${name}' удалено."
}

case "${1:-}" in
  list)   shift; cmd_list "$@" ;;
  add)    shift; cmd_add "$@" ;;
  link)   shift; cmd_link "$@" ;;
  qr)     shift; cmd_qr "$@" ;;
  remove) shift; cmd_remove "$@" ;;
  *)      sed -n '2,9p' "$0"; exit 1 ;;
esac
