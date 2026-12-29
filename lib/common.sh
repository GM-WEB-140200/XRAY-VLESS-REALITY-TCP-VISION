#!/usr/bin/env bash
# Shared paths and safe config/state helpers for the installed project.
# Run as root from the installed tree (/usr/local/lib/xray-reality) or repo.
# shellcheck disable=SC2034  # shared constants are consumed by scripts that source this file
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly ROOT_DIR
readonly CONFIG="/usr/local/etc/xray/config.json"
readonly XRAY_BIN="/usr/local/bin/xray"
readonly XRAY_SERVICE="xray"
readonly STATE_DIR="/etc/xray-reality-menu"
readonly STATE_FILE="$STATE_DIR/state.json"
readonly BACKUP_DIR="/usr/local/etc/xray/backups"
readonly GEO_DIR="/usr/local/share/xray"
# xray run -test and the installed systemd service must find geoip.dat/geosite.dat.
export XRAY_LOCATION_ASSET="${XRAY_LOCATION_ASSET:-$GEO_DIR}"
readonly MODULE_DIR="/usr/local/lib/xray-reality"
readonly INBOUND_TAG="vless-reality-in"
readonly WARP_TAG="warp-out"
readonly CASCADE_TAG="cascade-admin"
readonly WARP_VALIDATOR_JQ="$ROOT_DIR/cascade/warp-outbound.jq"
readonly WARP_MASQUE_DIR="$STATE_DIR/warp-masque"
readonly WARP_MASQUE_REG_FILE="$WARP_MASQUE_DIR/reg.json"
readonly LEGACY_WARP_WG_DIR="$STATE_DIR/warp-wg"
readonly LEGACY_WARP_WG_REG_FILE="$LEGACY_WARP_WG_DIR/reg.json"
readonly WARP_API_BASE="https://api.devices.cloudflare.com/v0a4471"
readonly WARP_MASQUE_FALLBACK_ENDPOINT="162.159.198.2"
readonly WARP_MASQUE_DEFAULT_SNI="www.cloudflare.com"
readonly DEPLOYMENT_PY="$ROOT_DIR/lib/deployment.py"

info() { printf '\n[+] %s\n' "$*"; }
warn() { printf '\n[!] %s\n' "$*" >&2; }
die() { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }

require_root() {
  [[ "$EUID" -eq 0 ]] || die "Запусти скрипт через sudo/root."
}

# Interactive management prompts must read from the controlling terminal, not
# from a possibly piped stdin. Callers pass variable name and prompt.
tty_read() {
  local __var="$1" __prompt="$2" __reply=""
  [[ -r /dev/tty ]] || die "Нужен интерактивный терминал (/dev/tty)."
  IFS= read -r -p "$__prompt" __reply </dev/tty || die "Ввод отменён."
  printf -v "$__var" '%s' "$__reply"
}

tty_read_secret() {
  local __var="$1" __prompt="$2" __reply=""
  [[ -r /dev/tty ]] || die "Нужен интерактивный терминал (/dev/tty)."
  IFS= read -r -s -p "$__prompt" __reply </dev/tty || die "Ввод отменён."
  printf '\n' >&2
  printf -v "$__var" '%s' "$__reply"
}

valid_client_name() { [[ "$1" =~ ^[A-Za-z0-9._-]{1,32}$ ]]; }

normalize_fingerprint() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

valid_fingerprint() {
  case "$1" in
    chrome|firefox|safari|ios|android|edge|360|qq|random|randomized|randomizednoalpn) return 0 ;;
    hellofirefox_148|hellochrome_131|hellochrome_133|hellochrome_155|hellosafari_26_3) return 0 ;;
    hellogolang|hellorandomized|hellorandomizedalpn|hellorandomizednoalpn) return 0 ;;
    hellofirefox_auto|hellofirefox_55|hellofirefox_56|hellofirefox_63|hellofirefox_65) return 0 ;;
    hellofirefox_99|hellofirefox_102|hellofirefox_105|hellofirefox_120) return 0 ;;
    hellochrome_auto|hellochrome_58|hellochrome_62|hellochrome_70|hellochrome_72) return 0 ;;
    hellochrome_83|hellochrome_87|hellochrome_96|hellochrome_100|hellochrome_102) return 0 ;;
    hellochrome_106_shuffle|hellochrome_120|hellochrome_100_psk|hellochrome_112_psk_shuf) return 0 ;;
    hellochrome_114_padding_psk_shuf|hellochrome_115_pq|hellochrome_115_pq_psk|hellochrome_120_pq) return 0 ;;
    helloios_auto|helloios_11_1|helloios_12_1|helloios_13|helloios_14) return 0 ;;
    helloandroid_11_okhttp|helloedge_85|helloedge_106|helloedge_auto) return 0 ;;
    hellosafari_16_0|hellosafari_auto|hello360_auto|hello360_7_5|hello360_11_0) return 0 ;;
    helloqq_auto|helloqq_11_1) return 0 ;;
    *) return 1 ;;
  esac
}

prompt_fingerprint() {
  local fp_input fp
  tty_read fp_input "Fingerprint клиента (например firefox, hellofirefox_148, hellochrome_131) [firefox]: "
  fp="$(normalize_fingerprint "${fp_input:-firefox}")"
  if ! valid_fingerprint "$fp"; then
    warn "Неподдерживаемый fingerprint: ${fp_input:-firefox}."
    return 1
  fi
  printf '%s' "$fp"
}

new_temp_config() { mktemp "$(dirname "$CONFIG")/config.tmp.XXXXXX.json"; }
new_temp_state() { mktemp "$STATE_DIR/state.tmp.XXXXXX"; }

validate_config_file() { "$XRAY_BIN" run -test -config "$1" >/dev/null; }

apply_config_and_state() {
  local candidate_config="$1" candidate_state="$2"
  local stamp backup_config backup_state had_state="no" config_stage state_stage

  if ! python3 "$DEPLOYMENT_PY" validate --config "$candidate_config" --state "$candidate_state" >/dev/null; then
    rm -f "$candidate_config" "$candidate_state"
    die "Конфигурация не прошла проверку fail-closed. Текущие файлы не изменены."
  fi
  validate_config_file "$candidate_config" || {
    rm -f "$candidate_config" "$candidate_state"
    die "Xray отклонил новую конфигурацию. Текущие файлы не изменены."
  }

  install -d -o root -g xray -m 0700 "$BACKUP_DIR"
  stamp="$(date -u +%Y%m%dT%H%M%SZ).$$"
  backup_config="$BACKUP_DIR/config.json.$stamp"
  backup_state="$BACKUP_DIR/state.json.$stamp"
  cp -a "$CONFIG" "$backup_config"
  if [[ -s "$STATE_FILE" ]]; then
    cp -a "$STATE_FILE" "$backup_state"
    had_state="yes"
  fi

  config_stage="$CONFIG.stage.$$"
  state_stage="$STATE_FILE.stage.$$"
  install -o root -g xray -m 0640 "$candidate_config" "$config_stage"
  install -o root -g root -m 0600 "$candidate_state" "$state_stage"
  if ! mv -f "$config_stage" "$CONFIG"; then
    rm -f "$config_stage" "$state_stage" "$candidate_config" "$candidate_state"
    die "Не удалось применить config.json. Действующая конфигурация не изменена."
  fi
  if ! mv -f "$state_stage" "$STATE_FILE"; then
    cp -a "$backup_config" "$CONFIG"
    rm -f "$config_stage" "$state_stage" "$candidate_config" "$candidate_state"
    die "Не удалось применить state.json; config.json восстановлен."
  fi
  rm -f "$candidate_config" "$candidate_state"

  if ! systemctl restart "$XRAY_SERVICE" || ! systemctl is-active --quiet "$XRAY_SERVICE"; then
    warn "Xray не запустился. Восстанавливаю предыдущие config.json и state.json."
    cp -a "$backup_config" "$CONFIG"
    if [[ "$had_state" == "yes" ]]; then
      cp -a "$backup_state" "$STATE_FILE"
    else
      rm -f "$STATE_FILE"
    fi
    systemctl restart "$XRAY_SERVICE" || true
    die "Предыдущие файлы восстановлены. Диагностика: journalctl -u xray -n 100 --no-pager"
  fi
  info "Изменения применены. Резервные копии: $BACKUP_DIR"
}

list_client_names() {
  jq -r '.clients[] | "\(.name)\t\(.fingerprint // "firefox")"' "$STATE_FILE" |
    while IFS=$'\t' read -r name fingerprint; do
      printf '%-24s %s\n' "$name" "$fingerprint"
    done
}

build_vless_link() {
  local name="$1" endpoint uuid sid spider_x fingerprint
  endpoint="$(jq -r '.endpoint' "$STATE_FILE")"
  uuid="$(jq -er --arg n "$name" '.clients[] | select(.name == $n) | .uuid' "$STATE_FILE")"
  sid="$(jq -er --arg n "$name" '.clients[] | select(.name == $n) | .short_id' "$STATE_FILE")"
  spider_x="$(jq -er --arg n "$name" '.clients[] | select(.name == $n) | .spider_x' "$STATE_FILE")"
  fingerprint="$(jq -r --arg n "$name" '.clients[] | select(.name == $n) | .fingerprint // "firefox"' "$STATE_FILE")"
  fingerprint="$(normalize_fingerprint "$fingerprint")"
  valid_fingerprint "$fingerprint" || fingerprint="firefox"
  [[ "$endpoint" != *:* ]] || endpoint="[$endpoint]"
  spider_x="${spider_x#/}"
  printf 'vless://%s@%s:443?encryption=none&security=reality&sni=%s&fp=%s&alpn=h2,http/1.1&pbk=%s&sid=%s&spx=%%2F%s&type=tcp&flow=xtls-rprx-vision#%s\n' \
    "$uuid" "$endpoint" "$(jq -r '.server_name' "$STATE_FILE")" "$fingerprint" \
    "$(jq -r '.public_key' "$STATE_FILE")" "$sid" "$spider_x" "$name"
}

show_client() {
  local name="$1" link
  if ! jq -e --arg n "$name" '.clients[] | select(.name == $n)' "$STATE_FILE" >/dev/null; then
    warn "Клиент '$name' не найден."
    return 1
  fi
  link="$(build_vless_link "$name")"
  printf '\nКлиент: %s\nСсылка VLESS + REALITY:\n%s\n' "$name" "$link"
  if command -v qrencode >/dev/null 2>&1; then
    printf '\nQR-код:\n'
    qrencode -t UTF8 "$link"
  else
    warn "qrencode не установлен — QR-код пропущен."
  fi
}

random_between() {
  local min="$1" max="$2" span value
  span=$((max - min + 1))
  value="$(openssl rand -hex 4)"
  printf '%s' $((min + (16#$value % span)))
}

make_fallback_limit() {
  local size="$1" mib=$((1024 * 1024)) after_min after_max after bytes burst
  if [[ "$size" =~ ^[0-9]+$ ]] && ((${#size} <= 15 && size > 0)); then
    after_min="$size"
    ((after_min < mib)) && after_min="$mib"
    ((after_min > 16 * mib)) && after_min=$((16 * mib))
    after_max=$((after_min * 2))
  else
    after_min=$((5 * mib))
    after_max=$((15 * mib))
  fi
  after="$(random_between "$after_min" "$after_max")"
  bytes="$(random_between $((256 * 1024)) $((2 * mib)))"
  burst="$(random_between $((bytes + 1)) $((5 * mib)))"
  jq -cn --argjson after "$after" --argjson bytes "$bytes" --argjson burst "$burst" \
    '{afterBytes:$after,bytesPerSec:$bytes,burstBytesPerSec:$burst}'
}

# $1 = target host, $2 = SNI. Prints {"upload":{...},"download":{...}}.
generate_fallback_limits() {
  local target="$1" sni="$2" size=""
  if command -v curl >/dev/null 2>&1; then
    size="$(curl -fsSI --max-time 10 --connect-to "${sni}:443:${target}:443" "https://${sni}/" 2>/dev/null \
      | tr -d '\r' | tr '[:upper:]' '[:lower:]' \
      | awk -F: '$1 == "content-length:" {v=$2; gsub(/[[:space:]]/, "", v); print v; exit}' || true)"
  fi
  jq -cn --argjson up "$(make_fallback_limit "$size")" --argjson down "$(make_fallback_limit "$size")" \
    '{upload:$up,download:$down}'
}
