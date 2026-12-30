#!/usr/bin/env bash
# One-command installer core for clean Ubuntu 24.04:
# Xray VLESS REALITY TCP Vision -> Cloudflare WARP Free MASQUE -> Germany REALITY.
# Invoked by install.sh after downloading and verifying the pinned payload.
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
readonly SCRIPT_DIR
# lib/common.sh derives and marks ROOT_DIR readonly; do not predefine it here.
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"
# shellcheck source=../warp/warp-lib.sh
. "$ROOT_DIR/warp/warp-lib.sh"
# shellcheck source=../cascade/cascade-lib.sh
. "$ROOT_DIR/cascade/cascade-lib.sh"

readonly XRAY_PIN_VERSION="v26.12.22"
readonly XRAY_PIN_NUM="26.12.22"
readonly XRAY_ASSET_BASE="https://github.com/XTLS/Xray-core/releases/download/${XRAY_PIN_VERSION}"
readonly XRAY_SHA256_AMD64="70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e"
readonly XRAY_SHA256_ARM64="8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6"
readonly GEO_COMMIT="20ca880fb8adfb883ba4d1e7f77078b8d5c3bf74"
readonly GEOIP_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/${GEO_COMMIT}/geoip.dat"
readonly GEOSITE_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/${GEO_COMMIT}/geosite.dat"
readonly GEOIP_SHA256="f945a388dc8591df663736c797ae35c0942ef13285d8c6ff931feab3d16dfccf"
readonly GEOSITE_SHA256="2a191db8e4db4341c6a37d7af47309350e56e67a8442beeb05617a5e6641f500"
readonly PROJECT_VERSION="${XRAY_INSTALLER_VERSION:-dev}"
INSTALLER_WORK="$(mktemp -d /tmp/xray-install-work.XXXXXX)"
readonly INSTALLER_WORK
UPSTREAM_JSON=""
PARAMS_JSON=""
SSH_PORTS=()
PREFLIGHT_DETECTED_ENDPOINT=""
XRAY_ASSET=""
XRAY_EXPECTED_SHA=""

cleanup_installer() {
  rm -rf -- "$INSTALLER_WORK"
}
trap cleanup_installer EXIT

usage() {
  cat <<'USAGE'
Установщик Xray VLESS REALITY + Cloudflare WARP MASQUE + Germany REALITY.

Интерактивный запуск (основной):
  curl -fsSL https://raw.githubusercontent.com/GM-WEB-140200/XRAY-VLESS-REALITY-TCP-VISION/v1.1.1/install.sh | sudo bash

Необязательные параметры для автоматизации:
  --endpoint ADDR             IP или домен российского VPS для клиентских ссылок
  --target DOMAIN             REALITY target (по умолчанию landvps.ru)
  --sni DOMAIN                REALITY SNI (по умолчанию равен target)
  --fingerprint FP            fingerprint клиента (по умолчанию firefox)
  --germany-link-file PATH    файл (рекомендуется chmod 600) с немецкой VLESS-ссылкой
  --client-name NAME          имя первого клиента (по умолчанию main)
  --no-fallback-limit         не включать limitFallbackUpload/Download
  --non-interactive           без вопросов; нужны --endpoint, --target, --germany-link-file, --accept-tos
  --accept-tos                принять условия Cloudflare WARP (обязательно для --non-interactive)
  --help                      эта справка
USAGE
}

ENDPOINT_ARG=""
TARGET_ARG=""
SNI_ARG=""
FP_ARG=""
LINK_FILE_ARG=""
CLIENT_ARG=""
NONINTERACTIVE=0
ACCEPT_TOS=0
FALLBACK_LIMITED="true"

parse_args() {
  while (($#)); do
    case "$1" in
      --endpoint) shift; ENDPOINT_ARG="${1:-}" ;;
      --target) shift; TARGET_ARG="${1:-}" ;;
      --sni) shift; SNI_ARG="${1:-}" ;;
      --fingerprint) shift; FP_ARG="${1:-}" ;;
      --germany-link-file) shift; LINK_FILE_ARG="${1:-}" ;;
      --client-name) shift; CLIENT_ARG="${1:-}" ;;
      --no-fallback-limit) FALLBACK_LIMITED="false" ;;
      --non-interactive) NONINTERACTIVE=1 ;;
      --accept-tos) ACCEPT_TOS=1 ;;
      -h|--help) usage; exit 0 ;;
      *) die "Неизвестный параметр: $1 (см. --help)" ;;
    esac
    shift || true
  done
  if ((NONINTERACTIVE)); then
    [[ -n "$ENDPOINT_ARG" && -n "$TARGET_ARG" && -n "$LINK_FILE_ARG" ]] \
      || die "Для --non-interactive нужны --endpoint, --target и --germany-link-file."
    ((ACCEPT_TOS)) || die "Для --non-interactive нужен --accept-tos (условия Cloudflare WARP)."
  fi
}

log_preflight() { printf '[preflight] %s\n' "$*"; }

check_private_path() {
  local path="$1" expected="$2" label="$3" actual
  [[ -e "$path" ]] || die "$label отсутствует: $path"
  actual="$(stat -c '%a %U:%G' "$path")"
  [[ "$actual" == "$expected" ]] || die "$label должен иметь права $expected (сейчас: $actual)."
}

port_443_in_use() {
  awk 'NR > 1 && $4 == "0A" { split($2, a, ":"); if (toupper(a[2]) == "01BB") found = 1 } END { exit !found }' \
    /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

collect_ssh_ports() {
  local port
  local -a found=()
  if command -v sshd >/dev/null 2>&1; then
    while IFS= read -r port; do
      [[ "$port" =~ ^[0-9]+$ ]] && found+=("$port")
    done < <(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}' || true)
  fi
  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    port="$(awk '{print $4}' <<< "$SSH_CONNECTION")"
    [[ "$port" =~ ^[0-9]+$ ]] && found+=("$port")
  fi
  if ((${#found[@]} == 0)); then
    return 0
  fi
  mapfile -t SSH_PORTS < <(printf '%s\n' "${found[@]}" | sort -n -u)
}

preflight_clean_server() {
  log_preflight "Проверка ОС, ресурсов, портов, SSH и отсутствия чужих VPN/Xray установок"

  local required_cmd
  for required_cmd in apt-get curl sha256sum tar gzip awk sed grep getent ss df stat mktemp uname timeout systemctl; do
    command -v "$required_cmd" >/dev/null 2>&1 \
      || die "Не найдена обязательная системная утилита: $required_cmd."
  done

  [[ -r /etc/os-release ]] || die "Не найден /etc/os-release."
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "${ID:-}" == "ubuntu" ]] || die "Поддерживается только Ubuntu 24.04 (обнаружено: ${PRETTY_NAME:-unknown})."
  [[ "${VERSION_ID:-}" == "24.04" ]] || die "Поддерживается только Ubuntu 24.04 LTS (обнаружено: ${VERSION_ID:-unknown})."

  case "$(uname -m)" in
    x86_64|amd64)
      XRAY_ASSET="Xray-linux-64.zip"
      XRAY_EXPECTED_SHA="$XRAY_SHA256_AMD64"
      ;;
    aarch64|arm64)
      XRAY_ASSET="Xray-linux-arm64-v8a.zip"
      XRAY_EXPECTED_SHA="$XRAY_SHA256_ARM64"
      ;;
    *) die "Поддерживаются только x86_64/amd64 и aarch64/arm64." ;;
  esac
  local mem_total_kb mem_avail_kb disk_avail_kb
  mem_total_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
  mem_avail_kb="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)"
  disk_avail_kb="$(df -Pk / | awk 'NR == 2 {print $4}')"
  ((mem_total_kb >= 512 * 1024)) || die "Мало RAM: нужно не менее 512 MiB (сейчас $((mem_total_kb / 1024)) MiB)."
  ((mem_avail_kb >= 128 * 1024)) || die "Мало свободной RAM: нужно не менее 128 MiB (сейчас $((mem_avail_kb / 1024)) MiB)."
  ((disk_avail_kb >= 1024 * 1024)) || die "Мало свободного места на /: нужно не менее 1 GiB (сейчас $((disk_avail_kb / 1024)) MiB)."
  log_preflight "RAM: всего $((mem_total_kb / 1024)) MiB, доступно $((mem_avail_kb / 1024)) MiB; диск /: свободно $((disk_avail_kb / 1024)) MiB"

  if port_443_in_use; then
    die "TCP/443 уже занят. Установщик не останавливает чужие сервисы и не меняет firewall; освободи порт 443 и повтори."
  fi

  local path
  for path in /usr/local/bin/xray /usr/local/etc/xray /usr/local/share/xray /etc/xray-reality-menu \
      /usr/local/lib/xray-reality /usr/local/bin/xray-reality /etc/systemd/system/xray.service; do
    [[ ! -e "$path" ]] || die "Обнаружена существующая установка ($path). Установщик предназначен только для чистого сервера."
  done
  if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files xray.service --no-legend 2>/dev/null | grep '^xray\.service' >/dev/null; then
    die "Обнаружен существующий systemd-сервис xray.service. Нужен чистый сервер."
  fi
  if command -v pgrep >/dev/null 2>&1 && pgrep -x xray >/dev/null 2>&1; then
    die "Обнаружен уже запущенный процесс xray. Нужен чистый сервер."
  fi
  if command -v ip >/dev/null 2>&1 && ip -o link show type wireguard 2>/dev/null | grep . >/dev/null; then
    die "Обнаружен активный WireGuard-интерфейс. Установщик не меняет существующие VPN-интерфейсы."
  fi

  local panel_cmd
  for panel_cmd in x-ui 3x-ui marzban hiddify sing-box v2ray xray wg-quick warp-cli warp-svc; do
    if command -v "$panel_cmd" >/dev/null 2>&1; then
      die "Обнаружена несовместимая VPN/панель/клиент: команда $panel_cmd. Установщик ничего не удаляет и останавливается."
    fi
  done
  for path in /usr/local/x-ui /opt/3x-ui /opt/marzban /opt/hiddify-config /etc/wireguard /etc/sing-box /etc/v2ray /usr/local/etc/v2ray; do
    [[ ! -e "$path" ]] || die "Обнаружена существующая VPN/панель/конфигурация ($path). Установщик ничего не удаляет и останавливается."
  done
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl list-units --type=service --state=running --no-legend 2>/dev/null \
        | grep -E '(x-ui|3x-ui|marzban|hiddify|sing-box|v2ray|warp-svc|wg-quick)' >/dev/null; then
      die "Обнаружен запущенный несовместимый VPN/панель сервис. Останови его вручную и повтори."
    fi
  fi

  if command -v sshd >/dev/null 2>&1; then
    collect_ssh_ports
    log_preflight "SSH: sshd найден, активен=$(systemctl is-active ssh 2>/dev/null || echo unknown), порты: ${SSH_PORTS[*]:-не определены}"
  else
    log_preflight "SSH: sshd не найден (установка не затрагивает SSH)"
  fi

  local dns_name
  for dns_name in api.devices.cloudflare.com www.cloudflare.com api.ipify.org raw.githubusercontent.com github.com; do
    getent ahosts "$dns_name" >/dev/null 2>&1 || die "DNS не разрешает $dns_name. Проверь сеть/DNS сервера."
  done
  local http_code
  http_code="$(curl -sS --connect-timeout 10 --max-time 25 -o /dev/null -w '%{http_code}' https://api.devices.cloudflare.com/ 2>/dev/null || true)"
  [[ "$http_code" =~ ^[234][0-9][0-9]$ ]] || die "Cloudflare API api.devices.cloudflare.com недоступен по HTTPS (HTTP ${http_code:-000})."
  # Cloudflare's MASQUE/WARP endpoint on 162.159.198.2:443 presents a
  # Cloudflare-client certificate that is not chained to the public web PKI,
  # so probing it with verified HTTPS would fail even when MASQUE works.
  # Check public Cloudflare HTTPS with normal verification and the MASQUE
  # endpoint's TCP reachability separately. MASQUE itself keeps TLS
  # verification enabled (no insecure flags) and is proven by the live A/B/C test.
  http_code="$(curl -sS --connect-timeout 10 --max-time 25 -o /dev/null -w '%{http_code}' https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
  [[ "$http_code" == "200" ]] || die "Cloudflare HTTPS (www.cloudflare.com) недоступен (HTTP ${http_code:-000}). Проверь сеть/DNS сервера."
  if ! timeout 8 bash -c 'exec 3<>/dev/tcp/162.159.198.2/443' 2>/dev/null; then
    die "WARP MASQUE endpoint 162.159.198.2:443 недоступен по TCP. WireGuard не используется как основной транспорт."
  fi
  http_code="$(curl -sS --connect-timeout 10 --max-time 25 -o /dev/null -w '%{http_code}' https://api.ipify.org 2>/dev/null || true)"
  [[ "$http_code" == "200" ]] || die "api.ipify.org недоступен (HTTP ${http_code:-000}); проверка внешнего IP невозможна."
  log_preflight "Сеть: DNS, HTTPS Cloudflare и TCP-доступность MASQUE endpoint проверены"
}

ensure_packages() {
  export DEBIAN_FRONTEND=noninteractive
  info "Устанавливаю системные зависимости (jq, openssl, python3, qrencode, unzip, iproute2)"
  apt-get update -qq
  apt-get install -y --no-install-recommends -qq \
    ca-certificates curl jq openssl python3 qrencode unzip iproute2 coreutils tar gzip
  local c
  for c in curl jq openssl python3 qrencode unzip ss sha256sum tar gzip mktemp getent; do
    command -v "$c" >/dev/null 2>&1 || die "Не удалось установить зависимость: $c"
  done
}

read_tty_line() {
  local prompt="$1" default="$2" value=""
  if [[ -n "$default" ]]; then
    read -r -p "$prompt [$default]: " value </dev/tty || die "Ввод отменён."
    printf '%s' "${value:-$default}"
  else
    read -r -p "$prompt: " value </dev/tty || die "Ввод отменён."
    printf '%s' "$value"
  fi
}

valid_dns_shell() {
  local name="$1" label
  local -a labels
  [[ -n "$name" && ${#name} -le 253 && "$name" != *. && "$name" == *.* ]] || return 1
  IFS=. read -r -a labels <<< "$name"
  ((${#labels[@]} >= 2)) || return 1
  for label in "${labels[@]}"; do
    [[ "$label" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || return 1
  done
  return 0
}

normalize_dns_shell() {
  local name
  name="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/\.$//')"
  valid_dns_shell "$name" || return 1
  printf '%s' "$name"
}

normalize_endpoint_shell() {
  python3 - "$1" <<'PY'
import ipaddress, re, sys
v = sys.argv[1].strip()
if v.startswith("[") and v.endswith("]"):
    v = v[1:-1]
try:
    print(ipaddress.ip_address(v))
    raise SystemExit(0)
except ValueError:
    pass
v = v.rstrip(".").lower()
parts = v.split(".")
if not v or len(v) > 253 or len(parts) < 2 or any(not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", p) for p in parts):
    raise SystemExit(1)
print(v)
PY
}

check_reality_target() {
  local target="$1" sni="$2" file cert chain verify protocol alpn
  file="$INSTALLER_WORK/target.tls"
  cert="$INSTALLER_WORK/target.cert"
  chain="$INSTALLER_WORK/target.chain"
  verify="$INSTALLER_WORK/target.verify"

  getent ahosts "$target" >/dev/null 2>&1 || die "REALITY target не разрешается в DNS: $target"
  if ! timeout 20 openssl s_client -connect "${target}:443" -servername "$sni" -alpn h2 -showcerts \
      </dev/null >"$file" 2>/dev/null || [[ ! -s "$file" ]]; then
    die "Не удалось выполнить TLS-рукопожатие с REALITY target ${target}:443 (SNI $sni)."
  fi
  : > "$cert"
  : > "$chain"
  awk -v cert="$cert" -v chain="$chain" '
    /-----BEGIN CERTIFICATE-----/ { n++; inside=1 }
    inside && n==1 { print > cert }
    inside && n>1 { print > chain }
    /-----END CERTIFICATE-----/ { inside=0 }
  ' "$file"
  [[ -s "$cert" ]] || die "REALITY target не вернул сертификат."
  protocol="$(grep -m1 -E '^[[:space:]]*Protocol[[:space:]]*:' "$file" | awk -F: '{print $2}' | tr -d ' \r' || true)"
  if [[ -z "$protocol" ]]; then
    protocol="$(grep -m1 -oE 'New, TLSv[0-9.]+' "$file" | awk '{print $2}' | tr -d ',' || true)"
  fi
  alpn="$(grep -m1 'ALPN protocol:' "$file" | awk -F: '{print $2}' | tr -d ' \r' || true)"
  local -a verify_cmd=(openssl verify -verify_hostname "$sni")
  [[ -s "$chain" ]] && verify_cmd+=(-untrusted "$chain")
  verify_cmd+=("$cert")
  if ! "${verify_cmd[@]}" >"$verify" 2>&1; then
    openssl x509 -in "$cert" -noout -subject -issuer 2>/dev/null || true
    die "Сертификат REALITY target не прошёл проверку цепочки/имени для SNI $sni. Подробности: $(tr '\n' ' ' < "$verify")"
  fi
  [[ "$protocol" == "TLSv1.3" ]] || die "REALITY target не согласовал TLS 1.3 (получено: ${protocol:-пусто})."
  [[ "$alpn" == "h2" ]] || die "REALITY target не согласовал ALPN h2 (получено: ${alpn:-пусто})."
  printf '  REALITY target %s: TLS 1.3, ALPN h2, сертификат и SNI %s подтверждены\n' "$target" "$sni"
}

gather_inputs() {
  local endpoint_input target_input sni_input fp_input link="" client_input tos_answer
  local detected_endpoint=""

  if ((NONINTERACTIVE == 0)); then
    [[ -r /dev/tty ]] || die "Интерактивный режим требует /dev/tty. Для автоматизации используй --non-interactive и параметры (см. --help)."
  fi

  if [[ -n "$ENDPOINT_ARG" ]]; then
    PREFLIGHT_DETECTED_ENDPOINT="$(normalize_endpoint_shell "$ENDPOINT_ARG")" \
      || die "Некорректный адрес VPS: $ENDPOINT_ARG"
  else
    detected_endpoint="$(curl -4 -fsS --connect-timeout 10 --max-time 20 https://api.ipify.org 2>/dev/null || true)"
    while true; do
      endpoint_input="$(read_tty_line "Адрес российского VPS для клиентских ссылок (IP или домен)" "$detected_endpoint")" || exit 1
      if PREFLIGHT_DETECTED_ENDPOINT="$(normalize_endpoint_shell "$endpoint_input")"; then
        break
      fi
      warn "Некорректный адрес VPS: $endpoint_input"
    done
  fi
  ENDPOINT="$PREFLIGHT_DETECTED_ENDPOINT"

  if [[ -n "$TARGET_ARG" ]]; then
    TARGET="$(normalize_dns_shell "$TARGET_ARG")" || die "Некорректный домен REALITY target: $TARGET_ARG"
  else
    while true; do
      target_input="$(read_tty_line "REALITY target российского сервера (домен с TLS 1.3 и HTTP/2)" "landvps.ru")" || exit 1
      if TARGET="$(normalize_dns_shell "$target_input")"; then
        break
      fi
      warn "Некорректный домен REALITY target: $target_input"
    done
  fi

  if [[ -n "$SNI_ARG" ]]; then
    SNI="$(normalize_dns_shell "$SNI_ARG")" || die "Некорректный REALITY SNI: $SNI_ARG"
  elif ((NONINTERACTIVE)); then
    SNI="$TARGET"
  else
    while true; do
      sni_input="$(read_tty_line "REALITY SNI для клиентов" "$TARGET")" || exit 1
      if SNI="$(normalize_dns_shell "$sni_input")"; then
        break
      fi
      warn "Некорректный REALITY SNI: $sni_input"
    done
  fi

  if [[ -n "$FP_ARG" ]]; then
    CLIENT_FP="$(normalize_fingerprint "$FP_ARG")"
    valid_fingerprint "$CLIENT_FP" || die "Неподдерживаемый fingerprint: $FP_ARG"
  elif ((NONINTERACTIVE)); then
    CLIENT_FP="firefox"
  else
    while true; do
      fp_input="$(read_tty_line "Fingerprint клиента (firefox, hellofirefox_148, hellochrome_131 и т.п.)" "firefox")" || exit 1
      CLIENT_FP="$(normalize_fingerprint "$fp_input")"
      if valid_fingerprint "$CLIENT_FP"; then
        break
      fi
      warn "Неподдерживаемый fingerprint: $fp_input"
    done
  fi

  if [[ -n "$CLIENT_ARG" ]]; then
    valid_client_name "$CLIENT_ARG" || die "Недопустимое имя клиента: $CLIENT_ARG"
    CLIENT_NAME="$CLIENT_ARG"
  elif ((NONINTERACTIVE)); then
    CLIENT_NAME="main"
  else
    while true; do
      client_input="$(read_tty_line "Имя первого клиента (латиница, цифры, . _ -)" "main")" || exit 1
      if valid_client_name "$client_input"; then
        CLIENT_NAME="$client_input"
        break
      fi
      warn "Недопустимое имя клиента: $client_input"
    done
  fi

  info "Проверка REALITY target (TLS 1.3, ALPN h2, валидный сертификат для SNI)"
  check_reality_target "$TARGET" "$SNI"

  info "Немецкая VLESS + REALITY + TCP + Vision ссылка"
  UPSTREAM_JSON="$INSTALLER_WORK/upstream.json"
  if [[ -n "$LINK_FILE_ARG" ]]; then
    [[ -f "$LINK_FILE_ARG" && -r "$LINK_FILE_ARG" ]] || die "Файл ссылки недоступен: $LINK_FILE_ARG"
    link="$(< "$LINK_FILE_ARG")"
    [[ "$link" == vless://* ]] || die "Ожидается ссылка vless://."
    if ! printf '%s' "$link" | cascade_parse_upstream_file "$UPSTREAM_JSON"; then
      unset link
      die "Не удалось разобрать немецкую VLESS-ссылку."
    fi
    unset link
  else
    while true; do
      printf 'Ввод ссылки скрыт (UUID, publicKey и shortId не будут показаны).\n'
      link=""
      if ! IFS= read -r -s -p "Вставь немецкую VLESS + REALITY ссылку: " link </dev/tty; then
        printf '\n'
        die "Ввод отменён."
      fi
      printf '\n'
      if [[ "$link" != vless://* ]]; then
        warn "Ожидается ссылка vless://."
        continue
      fi
      if printf '%s' "$link" | cascade_parse_upstream_file "$UPSTREAM_JSON"; then
        break
      fi
      unset link
      warn "Не удалось разобрать ссылку. Нужны security=reality, type=tcp, flow=xtls-rprx-vision, pbk, sni, fp, sid и корректный UUID."
    done
    unset link
  fi
  printf '  upstream: %s:%s | SNI: %s | fingerprint: %s | TCP + REALITY + Vision\n' \
    "$(jq -r '.address' "$UPSTREAM_JSON")" "$(jq -r '.port' "$UPSTREAM_JSON")" \
    "$(jq -r '.serverName' "$UPSTREAM_JSON")" "$(jq -r '.fingerprint' "$UPSTREAM_JSON")"

  if ((ACCEPT_TOS == 0)); then
    if ((NONINTERACTIVE)); then
      die "Нужно подтвердить условия Cloudflare WARP (--accept-tos)."
    fi
    printf '\nCloudflare WARP Free: https://www.cloudflare.com/application/terms/\n'
    while true; do
      read -r -p "Принимаешь условия Cloudflare и разрешаешь регистрацию бесплатного WARP-устройства? [y/N] " tos_answer </dev/tty \
        || die "Ввод отменён."
      case "$tos_answer" in
        Y|y|Д|д) break ;;
        ""|N|n|Н|н) die "Установка отменена: условия Cloudflare WARP не приняты." ;;
        *) warn "Введи y или n." ;;
      esac
    done
  fi

  printf '\nИтоговые параметры (без секретов):\n'
  printf '  endpoint: %s\n  REALITY target/SNI: %s / %s\n  fingerprint: %s\n  upstream: %s:%s (%s)\n  первый клиент: %s\n' \
    "$ENDPOINT" "$TARGET" "$SNI" "$CLIENT_FP" \
    "$(jq -r '.address' "$UPSTREAM_JSON")" "$(jq -r '.port' "$UPSTREAM_JSON")" \
    "$(jq -r '.serverName' "$UPSTREAM_JSON")" "$CLIENT_NAME"
}

install_xray_pinned() {
  local work="$INSTALLER_WORK/xray" archive url actual bin version_text version_first
  mkdir -p "$work"
  url="${XRAY_ASSET_BASE}/${XRAY_ASSET}"
  archive="$work/$XRAY_ASSET"
  info "Скачиваю Xray ${XRAY_PIN_VERSION} (${XRAY_ASSET}) с проверкой SHA-256"
  curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 4 --retry-delay 2 --connect-timeout 20 --max-time 300 \
    -o "$archive" "$url" || die "Не удалось скачать Xray ${XRAY_PIN_VERSION}."
  actual="$(sha256sum "$archive" | awk '{print $1}')"
  [[ "$actual" == "$XRAY_EXPECTED_SHA" ]] || die "SHA-256 архива Xray не совпал с закреплённым значением. Установка остановлена."
  unzip -q "$archive" -d "$work/unpacked" || die "Не удалось распаковать архив Xray."
  bin="$(find "$work/unpacked" -type f -name xray -print -quit)"
  [[ -n "$bin" ]] || die "В архиве Xray не найден бинарник."
  chmod 0755 "$bin"
  version_text="$("$bin" version 2>&1)" || die "Не удалось получить версию Xray."
  version_first="${version_text%%$'\n'*}"
  printf '%s\n' "$version_first"
  [[ "$version_text" == *"Xray ${XRAY_PIN_NUM} "* ]] || die "Версия Xray не совпадает с закреплённой ${XRAY_PIN_VERSION}."

  info "Скачиваю geoip.dat и geosite.dat для маршрутизации РФ/рекламы"
  curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 300 \
    -o "$work/geoip.dat" "$GEOIP_URL" || die "Не удалось скачать geoip.dat."
  curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 300 \
    -o "$work/geosite.dat" "$GEOSITE_URL" || die "Не удалось скачать geosite.dat."
  [[ "$(stat -c %s "$work/geoip.dat")" -gt 1048576 && "$(stat -c %s "$work/geosite.dat")" -gt 1048576 ]] \
    || die "Скачанные geo-файлы выглядят повреждёнными (слишком маленькие)."
  [[ "$(sha256sum "$work/geoip.dat" | awk '{print $1}')" == "$GEOIP_SHA256" ]] \
    || die "SHA-256 geoip.dat не совпал с закреплённым значением. Установка остановлена."
  [[ "$(sha256sum "$work/geosite.dat" | awk '{print $1}')" == "$GEOSITE_SHA256" ]] \
    || die "SHA-256 geosite.dat не совпал с закреплённым значением. Установка остановлена."
  [[ -r "$ROOT_DIR/systemd/xray.service" ]] || die "В payload отсутствует systemd/xray.service."

  # Все артефакты скачаны и проверены — только теперь меняем систему.
  getent group xray >/dev/null 2>&1 || groupadd --system xray
  id -u xray >/dev/null 2>&1 || useradd --system --gid xray --no-create-home --shell /usr/sbin/nologin xray
  install -d -o root -g xray -m 0750 /usr/local/etc/xray
  install -d -o root -g xray -m 0755 /usr/local/share/xray
  install -d -o root -g xray -m 0700 /usr/local/etc/xray/backups
  install -d -o root -g root -m 0700 "$STATE_DIR"
  install -o root -g root -m 0755 "$bin" "$XRAY_BIN"
  install -o root -g root -m 0644 "$ROOT_DIR/systemd/xray.service" /etc/systemd/system/xray.service
  install -o root -g xray -m 0644 "$work/geoip.dat" "$GEO_DIR/geoip.dat"
  install -o root -g xray -m 0644 "$work/geosite.dat" "$GEO_DIR/geosite.dat"
  systemctl daemon-reload
}

install_modules() {
  local dir
  info "Устанавливаю модули управления в $MODULE_DIR"
  install -d -o root -g root -m 0755 "$MODULE_DIR"
  for dir in lib warp cascade health; do
    install -d -o root -g root -m 0755 "$MODULE_DIR/$dir"
  done
  install -o root -g root -m 0644 "$ROOT_DIR/lib/common.sh" "$MODULE_DIR/lib/common.sh"
  install -o root -g root -m 0644 "$ROOT_DIR/lib/deployment.py" "$MODULE_DIR/lib/deployment.py"
  install -o root -g root -m 0755 "$ROOT_DIR/warp/warp-menu.sh" "$MODULE_DIR/warp/warp-menu.sh"
  install -o root -g root -m 0644 "$ROOT_DIR/warp/warp-lib.sh" "$MODULE_DIR/warp/warp-lib.sh"
  install -o root -g root -m 0755 "$ROOT_DIR/cascade/cascade-setup.sh" "$MODULE_DIR/cascade/cascade-setup.sh"
  install -o root -g root -m 0644 "$ROOT_DIR/cascade/cascade-lib.sh" "$MODULE_DIR/cascade/cascade-lib.sh"
  install -o root -g root -m 0644 "$ROOT_DIR/cascade/warp-outbound.jq" "$MODULE_DIR/cascade/warp-outbound.jq"
  install -o root -g root -m 0755 "$ROOT_DIR/cascade/renew-geo.sh" "$MODULE_DIR/cascade/renew-geo.sh"
  install -o root -g root -m 0755 "$ROOT_DIR/health/check-cascade.sh" "$MODULE_DIR/health/check-cascade.sh"
  install -o root -g root -m 0755 "$ROOT_DIR/health/safe-report.sh" "$MODULE_DIR/health/safe-report.sh"
  install -o root -g root -m 0755 "$ROOT_DIR/xray-reality-menu.sh" "$MODULE_DIR/xray-reality-menu.sh"
  install -o root -g root -m 0755 "$ROOT_DIR/uninstall.sh" "$MODULE_DIR/uninstall.sh"
  install -o root -g root -m 0644 "$ROOT_DIR/README.md" "$MODULE_DIR/README.md"
  install -o root -g root -m 0644 "$ROOT_DIR/LICENSE" "$MODULE_DIR/LICENSE"

  cat > /usr/local/bin/xray-reality <<'LAUNCHER'
#!/usr/bin/env bash
exec bash /usr/local/lib/xray-reality/xray-reality-menu.sh "$@"
LAUNCHER
  chmod 0755 /usr/local/bin/xray-reality
}

generate_keys_and_params() {
  local out private public uuid sid spider limits_json=""
  out="$("$XRAY_BIN" x25519 2>&1)" || die "Команда xray x25519 завершилась ошибкой."
  private="$(awk -F': ' '/^Private[[:space:]]*[Kk]ey:/ {print $NF; exit}' <<< "$out" | tr -d '\r')"
  public="$(awk -F': ' '/^Public[[:space:]]*[Kk]ey:/ || /^Password/ {print $NF; exit}' <<< "$out" | tr -d '\r')"
  if [[ -z "$public" && -n "$private" ]]; then
    out="$("$XRAY_BIN" x25519 -i "$private" 2>&1 || true)"
    public="$(awk -F': ' '/^Public[[:space:]]*[Kk]ey:/ || /^Password/ {print $NF; exit}' <<< "$out" | tr -d '\r')"
  fi
  [[ -n "$private" && -n "$public" ]] || die "Не удалось распознать вывод xray x25519."
  uuid="$("$XRAY_BIN" uuid)"
  sid="$(openssl rand -hex 8)"
  spider="/$(openssl rand -hex 6)"
  if [[ "$FALLBACK_LIMITED" == "true" ]]; then
    limits_json="$(generate_fallback_limits "$TARGET" "$SNI")"
  fi
  PARAMS_JSON="$INSTALLER_WORK/params.json"
  jq -n \
    --arg endpoint "$ENDPOINT" --arg target "${TARGET}:443" --arg sni "$SNI" \
    --arg private_key "$private" --arg public_key "$public" \
    --arg name "$CLIENT_NAME" --arg uuid "$uuid" --arg sid "$sid" \
    --arg spider_x "$spider" --arg fingerprint "$CLIENT_FP" \
    --argjson fallback_limited "$FALLBACK_LIMITED" \
    --argjson fallback_limits "${limits_json:-null}" '
      {endpoint:$endpoint,target:$target,server_name:$sni,
       private_key:$private_key,public_key:$public_key,
       clients:[{name:$name,uuid:$uuid,short_id:$sid,spider_x:$spider_x,fingerprint:$fingerprint}],
       fallback_limited:$fallback_limited}
      | if $fallback_limited then . + {fallback_limits:$fallback_limits} else . end
    ' > "$PARAMS_JSON"
  chmod 0600 "$PARAMS_JSON"
}

register_warp() {
  info "Регистрирую бесплатное WARP-устройство Cloudflare (MASQUE, API v0a4471)"
  register_warp_masque_device
}

build_and_install_config() {
  local tmp_config tmp_state stamp
  tmp_config="$INSTALLER_WORK/config.json"
  tmp_state="$INSTALLER_WORK/state.json"
  info "Собираю fail-closed конфигурацию Xray (RU direct, ads block, остальное только через WARP → Германия)"
  python3 "$DEPLOYMENT_PY" build \
    --params "$PARAMS_JSON" --warp-reg "$WARP_MASQUE_REG_FILE" \
    --upstream "$UPSTREAM_JSON" --config-out "$tmp_config" --state-out "$tmp_state" \
    || die "Сборка конфигурации не пройдена."
  chmod 0600 "$tmp_config" "$tmp_state"
  python3 "$DEPLOYMENT_PY" validate --config "$tmp_config" --state "$tmp_state" >/dev/null \
    || die "Конфигурация не прошла fail-closed проверку."
  "$XRAY_BIN" run -test -config "$tmp_config" >/dev/null \
    || die "Xray отклонил итоговую конфигурацию (xray run -test)."

  install -o root -g xray -m 0640 "$tmp_config" "$CONFIG"
  install -o root -g root -m 0600 "$tmp_state" "$STATE_FILE"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  install -o root -g root -m 0600 "$tmp_config" "$BACKUP_DIR/config.json.initial.$stamp"
  install -o root -g root -m 0600 "$tmp_state" "$BACKUP_DIR/state.json.initial.$stamp"
}

configure_firewall() {
  if ! command -v ufw >/dev/null 2>&1; then
    info "UFW не установлен. Настрой внешний firewall провайдера: входящий TCP/443 обязателен, SSH не закрывай."
    return 0
  fi
  if ! ufw status 2>/dev/null | grep '^Status: active' >/dev/null; then
    ufw allow 443/tcp comment 'Xray REALITY (installer)' >/dev/null 2>&1 \
      || warn "Не удалось добавить правило UFW 443/tcp (UFW не активен; будет применено после включения)."
    info "UFW не активен: установщик не включал UFW. Правило TCP/443 добавлено; при включении UFW проверь SSH и внешний firewall провайдера."
    return 0
  fi
  local port
  local -a ssh_ports=("${SSH_PORTS[@]}")
  # If sshd could not be queried, keep the default port open rather than
  # enabling a UFW rule set that could lock the operator out.
  ((${#ssh_ports[@]} > 0)) || ssh_ports=(22)
  for port in "${ssh_ports[@]}"; do
    ufw allow "${port}/tcp" comment 'SSH safeguard (installer)' >/dev/null \
      || die "Не удалось сохранить правило UFW для SSH-порта $port. Изменения firewall остановлены."
  done
  ufw allow 443/tcp comment 'Xray REALITY (installer)' >/dev/null \
    || die "Не удалось добавить правило UFW для TCP/443."
  ufw reload >/dev/null 2>&1 || true
  info "UFW: SSH-порты (${ssh_ports[*]}) и TCP/443 разрешены. Внешний firewall провайдера настраивается отдельно."
}

start_service() {
  local active="no"
  systemctl daemon-reload
  systemctl enable "$XRAY_SERVICE" >/dev/null
  systemctl restart "$XRAY_SERVICE" || true
  for _ in {1..30}; do
    if systemctl is-active --quiet "$XRAY_SERVICE"; then active="yes"; break; fi
    sleep 0.5
  done
  if [[ "$active" != "yes" ]]; then
    journalctl -u "$XRAY_SERVICE" -n 50 --no-pager >&2 || true
    die "Сервис xray не запустился. Конфигурация и логи сохранены для диагностики."
  fi
  systemctl is-enabled --quiet "$XRAY_SERVICE" || die "Сервис xray не включён в автозапуск."
  info "Сервис xray активен и включён в автозапуск."
}

verify_deployment() {
  info "Проверяю права на секреты, fail-closed конфигурацию и systemd"
  check_private_path "$CONFIG" "640 root:xray" "config.json"
  check_private_path "$STATE_FILE" "600 root:root" "state.json"
  check_private_path "$WARP_MASQUE_REG_FILE" "600 root:root" "WARP MASQUE registration"
  check_private_path "$STATE_DIR" "700 root:root" "STATE_DIR"
  check_private_path "$WARP_MASQUE_DIR" "700 root:root" "WARP_MASQUE_DIR"
  check_private_path "$BACKUP_DIR" "700 root:xray" "BACKUP_DIR"
  [[ ! -e "$LEGACY_WARP_WG_REG_FILE" ]] || die "Неожиданный legacy-файл WARP WireGuard обнаружен на чистом сервере."
  python3 "$DEPLOYMENT_PY" validate --config "$CONFIG" --state "$STATE_FILE" >/dev/null \
    || die "Fail-closed проверка конфигурации не пройдена."
  "$XRAY_BIN" run -test -config "$CONFIG" >/dev/null \
    || die "Xray run -test не пройден."
  systemctl is-active --quiet "$XRAY_SERVICE" || die "systemd: xray не активен."
  systemctl is-enabled --quiet "$XRAY_SERVICE" || die "systemd: xray не включён."
  jq -e '[.routing.rules[]? | select(.outboundTag == "warp-out")] | length == 0' "$CONFIG" >/dev/null \
    || die "Обнаружен прямой маршрут клиентов в warp-out (запрещено)."
  jq -e '.outbounds[] | select(.tag == "warp-out") | .protocol == "masque"' "$CONFIG" >/dev/null \
    || die "warp-out должен использовать MASQUE (WireGuard не является основным транспортом)."
  info "Проверки конфигурации, прав и systemd пройдены."
}

verify_network() {
  info "Проверяю реальный внешний IP: A) WARP MASQUE, B) Германия через WARP, C) основной VLESS"
  if ! bash "$MODULE_DIR/health/check-cascade.sh" --all; then
    die "Установка применена, но реальная проверка каскада не пройдена. Прямого fallback нет. Запусти: xray-reality → безопасный отчёт."
  fi
}

print_summary() {
  printf '\n================ Установка завершена ================\n'
  printf 'Проект: Xray VLESS REALITY + WARP MASQUE + Germany (%s)\n' "$PROJECT_VERSION"
  printf 'Xray: %s\n' "$("$XRAY_BIN" version 2>/dev/null | awk 'NR==1 {print}')"
  printf 'Сервис: active=%s, enabled=%s\n' \
    "$(systemctl is-active "$XRAY_SERVICE" 2>/dev/null || true)" \
    "$(systemctl is-enabled "$XRAY_SERVICE" 2>/dev/null || true)"
  printf 'Цепочка: клиент → RU VLESS REALITY :443 → WARP MASQUE (%s) → %s:%s (Германия) → интернет\n' \
    "$(jq -r '.outbounds[] | select(.tag == "warp-out") | "\(.settings.address):\(.settings.port)"' "$CONFIG")" \
    "$(jq -r '.outbounds[] | select(.tag == "cascade-admin") | .settings.address' "$CONFIG")" \
    "$(jq -r '.outbounds[] | select(.tag == "cascade-admin") | .settings.port' "$CONFIG")"
  printf 'Управление: xray-reality\n'
  printf 'Первый клиент: %s\n' "$CLIENT_NAME"
  show_client "$CLIENT_NAME"
  printf '\nНапоминание: открой входящий TCP/443 во внешнем firewall VPS-провайдера; SSH-доступ не закрывай.\n'
  printf '======================================================\n'
}

main() {
  parse_args "$@"
  require_root
  [[ -d "$ROOT_DIR/lib" && -f "$ROOT_DIR/installer/main.sh" ]] || die "Повреждён payload установщика."
  preflight_clean_server
  ensure_packages
  gather_inputs
  install_xray_pinned
  install_modules
  generate_keys_and_params
  register_warp
  build_and_install_config
  configure_firewall
  start_service
  verify_deployment
  verify_network
  print_summary
}

main "$@"
