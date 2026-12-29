#!/usr/bin/env bash
# Safe diagnostic report: never prints tokens, UUIDs, private/public keys,
# WARP profiles, VLESS links or config secrets.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

require_root

echo "================ Безопасный диагностический отчёт ================"
printf 'Время (UTC): %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf 'Хост: %s | Ubuntu: %s | Ядро: %s\n' "$(hostname)" \
  "$(. /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-unknown}")" "$(uname -r)"
printf 'Uptime: %s | RAM: %s | Диск /: %s\n' "$(uptime -p 2>/dev/null || true)" \
  "$(free -h 2>/dev/null | awk '/^Mem:/ {print $3 "/" $2}')" \
  "$(df -h / 2>/dev/null | awk 'NR==2 {print $3 "/" $2 " (" $5 ")"}')"
printf 'SSH: %s | UFW: %s\n' \
  "$(systemctl is-active ssh 2>/dev/null || true)" \
  "$(command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | awk 'NR==1 {print}' || echo 'не установлен')"

echo
echo "--- Xray ---"
if [[ -x "$XRAY_BIN" ]]; then
  "$XRAY_BIN" version | awk 'NR==1 {print}'
else
  echo "Xray: не установлен"
fi
printf 'systemd: active=%s enabled=%s\n' \
  "$(systemctl is-active "$XRAY_SERVICE" 2>/dev/null || true)" \
  "$(systemctl is-enabled "$XRAY_SERVICE" 2>/dev/null || true)"
printf 'Процесс: %s\n' "$(pgrep -a -f '/usr/local/bin/xray run' | awk 'NR==1 {print}' || echo 'не запущен')"
printf 'TCP/443 listener:\n'
ss -ltnpH 2>/dev/null | awk '$4 ~ /:443$/ {print "  " $4 " " $6}' || true

echo
echo "--- Конфигурация (без секретов) ---"
if [[ -s "$CONFIG" && -s "$STATE_FILE" ]]; then
  if python3 "$DEPLOYMENT_PY" validate --config "$CONFIG" --state "$STATE_FILE"; then
    echo "Fail-closed проверка: PASS"
  else
    echo "Fail-closed проверка: FAIL"
  fi
  jq -r '
    "  endpoint: \(.endpoint)", "  REALITY target: \(.target)", "  REALITY SNI: \(.server_name)",
    "  fallback_limited: \(.fallback_limited)", "  clients: \([.clients[].name] | join(", "))"
  ' "$STATE_FILE"
  jq -r '
    "  inbound: \(.inbounds[0].tag) \(.inbounds[0].protocol) \(.inbounds[0].streamSettings.network)+\(.inbounds[0].streamSettings.security) port=\(.inbounds[0].port) clients=\((.inbounds[0].settings.clients // []) | length)",
    "  outbounds: \([.outbounds[] | "\(.tag)=\(.protocol)"] | join(", "))",
    "  cascade dialerProxy: \(.outbounds[] | select(.tag == "cascade-admin") | .streamSettings.sockopt.dialerProxy // "none")",
    (.outbounds[] | select(.tag == "warp-out") |
      if .protocol == "masque" then
        "  WARP transport: masque | endpoint \(.settings.address):\(.settings.port) | SNI \(.streamSettings.tlsSettings.serverName // "none") | ALPN \((.streamSettings.tlsSettings.alpn // []) | join(","))"
      else
        "  WARP transport: wireguard (optional manual fallback, noKernelTun=\(.settings.noKernelTun // false))"
      end),
    "  routing rules: \([.routing.rules[] | "\(.outboundTag)"] | join(" -> "))"
  ' "$CONFIG" 2>/dev/null || true
else
  echo "  config.json или state.json отсутствует"
fi

echo
echo "--- WARP MASQUE ---"
# shellcheck source=../warp/warp-lib.sh
. "$SCRIPT_DIR/../warp/warp-lib.sh"
if warp_masque_reg_valid; then
  device_sha="$(printf '%s' "$(jq -r '.device_id' "$WARP_MASQUE_REG_FILE")" | sha256sum | cut -c1-12)"
  printf '  регистрация: есть (device sha12=%s, TLS SNI=%s)\n' "$device_sha" \
    "$(jq -r '.tls_server_name' "$WARP_MASQUE_REG_FILE")"
else
  echo "  регистрация: отсутствует или неполная"
fi
if jq -e --arg tag "$WARP_TAG" -f "$WARP_VALIDATOR_JQ" "$CONFIG" >/dev/null 2>&1; then
  echo "  warp-out валидатор: PASS"
else
  echo "  warp-out валидатор: FAIL"
fi

echo
echo "--- Права на секреты ---"
for path in "$CONFIG" "$STATE_FILE" "$WARP_MASQUE_REG_FILE" "$STATE_DIR" "$WARP_MASQUE_DIR" "$MODULE_DIR"; do
  if [[ -e "$path" ]]; then
    stat -c '  %a %U:%G %n' "$path"
  else
    echo "  отсутствует: $path"
  fi
done
secret_fail=0
check_mode() {
  local path="$1" expected="$2" actual
  [[ -e "$path" ]] || return 0
  actual="$(stat -c '%a %U:%G' "$path")"
  if [[ "$actual" != "$expected" ]]; then
    echo "  [!] $path имеет права $actual вместо $expected"
    secret_fail=1
  fi
}
check_mode "$CONFIG" "640 root:xray"
check_mode "$STATE_FILE" "600 root:root"
check_mode "$WARP_MASQUE_REG_FILE" "600 root:root"
check_mode "$STATE_DIR" "700 root:root"
check_mode "$WARP_MASQUE_DIR" "700 root:root"
check_mode "$MODULE_DIR" "755 root:root"
((secret_fail == 0)) && echo "  проверка прав: PASS" || echo "  проверка прав: FAIL"

echo
echo "--- Ошибки journald (последние 10, без секретов) ---"
journalctl -u "$XRAY_SERVICE" -p warning..err -n 10 --no-pager 2>/dev/null \
  | sed -E 's/[0-9a-fA-F]{8}-[0-9a-fA-F-]{27}/<uuid>/g; s#vless://[^ ]+#vless://<redacted>#g' \
  | tail -n 10 || true

echo
echo "--- Резервные копии (последние 8) ---"
if [[ -d "$BACKUP_DIR" ]]; then
  find "$BACKUP_DIR" -maxdepth 1 -type f -printf '%TY-%Tm-%Td %TH:%TM %f\n' 2>/dev/null | sort | tail -n 8 | sed 's/^/  /'
else
  echo "  каталог отсутствует"
fi
echo "================================================================"
