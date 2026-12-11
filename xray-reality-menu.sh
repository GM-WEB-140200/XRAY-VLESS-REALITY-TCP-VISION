#!/usr/bin/env bash
# Xray VLESS + REALITY + TCP + Vision installer and client manager.
# Designed for Ubuntu 22.04/24.04. Existing Xray config is preserved and extended.
set -Eeuo pipefail

readonly CONFIG="/usr/local/etc/xray/config.json"
readonly XRAY_BIN="/usr/local/bin/xray"
readonly XRAY_SERVICE="xray"
readonly STATE_DIR="/etc/xray-reality-menu"
readonly STATE_FILE="$STATE_DIR/state.json"
readonly BACKUP_DIR="/usr/local/etc/xray/backups"
readonly MENU_BIN="/usr/local/bin/xray-reality-menu"
readonly MODULE_DIR="/usr/local/lib/xray-reality-menu"
readonly CASCADE_SETUP="$MODULE_DIR/cascade-setup.sh"
readonly GEO_UPDATE="$MODULE_DIR/renew-geo.sh"
readonly WARP_MENU="$MODULE_DIR/warp-menu.sh"
readonly INBOUND_TAG="vless-reality-in"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH
SCRIPT_DIR="$(cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
readonly SCRIPT_DIR

info() { printf '\n[+] %s\n' "$*"; }
warn() { printf '\n[!] %s\n' "$*" >&2; }
die() { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }

require_root() {
  if [[ "$EUID" -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 || die "Запусти скрипт от root (sudo не найден)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
  fi
}

check_ubuntu() {
  [[ -r /etc/os-release ]] || die "Не найден /etc/os-release."
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "${ID:-}" == "ubuntu" ]] || die "Поддерживается Ubuntu 22.04/24.04. Обнаружено: ${PRETTY_NAME:-unknown}."
  [[ "${VERSION_ID:-}" == "22.04" || "${VERSION_ID:-}" == "24.04" ]] \
    || warn "Версия Ubuntu ${VERSION_ID:-unknown} не входит в проверенный диапазон 22.04/24.04."
}

ensure_packages() {
  local missing=()
  command -v curl >/dev/null 2>&1 || missing+=(curl)
  command -v jq >/dev/null 2>&1 || missing+=(jq)
  command -v openssl >/dev/null 2>&1 || missing+=(openssl)
  command -v ss >/dev/null 2>&1 || missing+=(iproute2)
  command -v qrencode >/dev/null 2>&1 || missing+=(qrencode)
  command -v python3 >/dev/null 2>&1 || missing+=(python3)
  command -v timeout >/dev/null 2>&1 || missing+=(coreutils)
  command -v sha256sum >/dev/null 2>&1 || missing+=(coreutils)
  command -v tar >/dev/null 2>&1 || missing+=(tar)
  if ((${#missing[@]})); then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates "${missing[@]}"
  fi
}

port_in_use() {
  ss -ltnH 2>/dev/null | awk -v p="$1" '$4 ~ (":" p "$") { found=1 } END { exit !found }'
}

install_xray_if_needed() {
  local config_existed="no" default_backup installer release_json archive machine asset release_tag asset_json expected_digest download_url actual_sha attempt installed="no"
  [[ ! -s "$CONFIG" ]] || config_existed="yes"
  if [[ -x "$XRAY_BIN" ]] && systemctl list-unit-files "${XRAY_SERVICE}.service" --no-legend 2>/dev/null | grep -q "^${XRAY_SERVICE}.service"; then
    info "Найдена существующая установка Xray: $("$XRAY_BIN" version 2>/dev/null | head -n 1)"
    return 0
  fi

  case "$(uname -m)" in
    i386|i686) machine="32" ;;
    amd64|x86_64) machine="64" ;;
    armv5tel|armv5tejl) machine="arm32-v5" ;;
    armv6l) machine="arm32-v6" ;;
    armv7|armv7l|armv8l) machine="arm32-v7a" ;;
    armv8|aarch64) machine="arm64-v8a" ;;
    loongarch64) machine="loong64" ;;
    mips) machine="mips32" ;;
    mipsle) machine="mips32le" ;;
    mips64)
      if lscpu | grep -q "Little Endian"; then machine="mips64le"; else machine="mips64"; fi
      ;;
    mips64le) machine="mips64le" ;;
    ppc64) machine="ppc64" ;;
    ppc64le) machine="ppc64le" ;;
    riscv64) machine="riscv64" ;;
    s390x) machine="s390x" ;;
    *) die "Архитектура не поддерживается официальным установщиком Xray: $(uname -m)." ;;
  esac

  info "Получаю официальный SHA-256 из GitHub Release API"
  release_json="$(mktemp /tmp/xray-release.XXXXXX.json)"
  archive="$(mktemp /tmp/xray-archive.XXXXXX.zip)"
  installer="$(mktemp /tmp/xray-install.XXXXXX.sh)"

  curl --fail --location --show-error --retry 4 --retry-all-errors \
    --connect-timeout 20 --max-time 120 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/XTLS/Xray-core/releases/latest" -o "$release_json" \
    || { rm -f "$release_json" "$archive" "$installer"; die "Не удалось получить метаданные официального релиза Xray из GitHub API."; }

  release_tag="$(jq -er '.tag_name | strings | select(length > 0)' "$release_json" 2>/dev/null)" \
    || { rm -f "$release_json" "$archive" "$installer"; die "GitHub API не вернул тег последнего релиза Xray."; }
  asset="Xray-linux-${machine}.zip"
  asset_json="$(jq -ce --arg name "$asset" '.assets[] | select(.name == $name)' "$release_json" 2>/dev/null)" \
    || { rm -f "$release_json" "$archive" "$installer"; die "В релизе $release_tag не найден архив $asset."; }
  expected_digest="$(jq -r '.digest // empty' <<< "$asset_json")"
  download_url="$(jq -r '.browser_download_url // empty' <<< "$asset_json")"
  [[ "$expected_digest" =~ ^sha256:[0-9a-fA-F]{64}$ && "$download_url" == https://github.com/XTLS/Xray-core/releases/download/* ]] \
    || { rm -f "$release_json" "$archive" "$installer"; die "GitHub API не предоставил корректный SHA-256 или официальный URL для $asset. Установка остановлена."; }

  info "Загружаю Xray $release_tag ($asset)"
  local download_ok="no"
  for attempt in 1 2 3; do
    rm -f "$archive"
    if curl --fail --location --show-error --retry 2 --retry-all-errors --retry-delay 2 \
      --connect-timeout 20 --max-time 180 --retry-max-time 120 \
      -H "Cache-Control: no-cache" -o "$archive" "$download_url"; then
      actual_sha="$(sha256sum "$archive" | awk '{print $1}')"
      if [[ "$actual_sha" == "${expected_digest#sha256:}" ]]; then
        download_ok="yes"
        break
      fi
      warn "SHA-256 архива не совпал с GitHub API (попытка $attempt/3). Файл удалён."
    else
      warn "Не удалось скачать архив Xray (попытка $attempt/3)."
    fi
    sleep "$((attempt * 3))"
  done

  if [[ "$download_ok" != "yes" ]]; then
    rm -f "$release_json" "$archive" "$installer"
    die "Не удалось получить и проверить официальный архив Xray. Проверка целостности не отключалась."
  fi
  info "SHA-256 архива подтверждён через GitHub Release API."

  info "Скачиваю официальный установщик Xray"
  curl --fail --location --show-error --retry 4 --retry-all-errors \
    --connect-timeout 20 --max-time 120 \
    "https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
    -o "$installer" || { rm -f "$release_json" "$archive" "$installer"; die "Не удалось скачать официальный установщик Xray."; }

  if bash "$installer" install --local "$archive"; then
    installed="yes"
  fi
  rm -f "$release_json" "$archive" "$installer"
  [[ "$installed" == "yes" ]] || die "Официальный установщик Xray не смог установить проверенный локальный архив."
  [[ -x "$XRAY_BIN" ]] || die "Xray не найден после установки."
  if [[ "$config_existed" == "no" && -s "$CONFIG" ]]; then
    install -d -o root -g root -m 0700 "$BACKUP_DIR"
    default_backup="$BACKUP_DIR/config.json.generated-by-xray-install.$(date -u +%Y%m%dT%H%M%SZ).$"
    cp -a "$CONFIG" "$default_backup"
    rm -f "$CONFIG"
    info "Стандартный пример конфига Xray сохранён отдельно: $default_backup"
  fi
  systemctl list-unit-files "${XRAY_SERVICE}.service" --no-legend 2>/dev/null | grep -q "^${XRAY_SERVICE}.service" \
    || die "Не найден systemd-сервис xray.service."
}

ensure_layout() {
  getent group xray >/dev/null 2>&1 || die "Не найдена системная группа xray после установки Xray."
  install -d -o root -g xray -m 0750 "$(dirname "$CONFIG")"
  install -d -o root -g root -m 0700 "$STATE_DIR"
  install -d -o root -g xray -m 0700 "$BACKUP_DIR"

  if [[ ! -e "$CONFIG" ]]; then
    cat > "$CONFIG" <<'JSON'
{
  "log": {"loglevel": "warning"},
  "inbounds": [],
  "outbounds": [{"protocol": "freedom", "tag": "direct"}]
}
JSON
    chown root:xray "$CONFIG"
    chmod 0640 "$CONFIG"
  fi

  jq -e 'type == "object" and (.inbounds == null or (.inbounds | type == "array")) and (.outbounds == null or (.outbounds | type == "array"))' "$CONFIG" >/dev/null 2>&1 \
    || die "Существующий config.json повреждён или имеет неожиданный формат. Он не изменён."
}

valid_dns_name() {
  [[ "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

normalize_endpoint() {
  python3 - "$1" <<'PY'
import ipaddress
import re
import sys
value = sys.argv[1].strip()
if value.startswith("[") and value.endswith("]"):
    value = value[1:-1]
try:
    ip = ipaddress.ip_address(value)
    print(ip.compressed)
    raise SystemExit(0)
except ValueError:
    pass
parts = value.rstrip(".").split(".")
if len(value) > 253 or len(parts) < 2 or not value or any(not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", p) for p in parts):
    raise SystemExit(1)
print(value.rstrip(".").lower())
PY
}

# --- REALITY camouflage helpers ---

valid_fingerprint() {
  case "$1" in
    chrome|firefox|safari|ios|android|edge|360|qq|random|randomized) return 0 ;;
    Hello[A-Za-z0-9_]*) return 0 ;;
    *) return 1 ;;
  esac
}

normalize_fingerprint() {
  # uTLS variable names (HelloChrome_120 etc.) are case-sensitive; known aliases are not.
  if [[ "$1" == Hello* ]]; then
    printf '%s' "$1"
  else
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
  fi
}

prompt_fingerprint() {
  local fp_input fp
  printf 'Fingerprint клиента — профиль TLS ClientHello в клиентской ссылке.\n' >&2
  printf 'firefox — значение по умолчанию (проверено в реальной связке), chrome/safari/ios/android/edge — отдельные варианты под устройство клиента, random — случайный браузерный профиль при каждом запуске клиента.\n' >&2
  read -r -p "Fingerprint [firefox]: " fp_input
  fp="$(normalize_fingerprint "${fp_input:-firefox}")"
  if ! valid_fingerprint "$fp"; then
    warn "Неподдерживаемый fingerprint: ${fp_input:-firefox} (firefox, chrome, safari, ios, android, edge, 360, qq, random, randomized или Hello* из uTLS)."
    return 1
  fi
  printf '%s' "$fp"
}

random_between() {
  local min="$1" max="$2" span value
  span=$((max - min + 1))
  value="$(openssl rand -hex 4)"
  printf '%s' $((min + (16#$value % span)))
}

leaf_cert_fingerprint() {
  # $1 = host:port, $2 = servername. Prints SHA256 fingerprint of the leaf cert, or empty.
  local connect_host="$1" server_name="$2" fp
  fp="$(printf '' | timeout 15 openssl s_client -connect "$connect_host" -servername "$server_name" -showcerts 2>/dev/null \
        | openssl x509 -noout -fingerprint -sha256 2>/dev/null || true)"
  printf '%s' "${fp##*=}"
}

check_target() {
  # $1 = target host, $2 = SNI. Prints a report and sets TARGET_HARD_FAIL / TARGET_CDN_HINT.
  local target="$1" sni="$2"
  TARGET_HARD_FAIL="no"
  TARGET_CDN_HINT="no"
  local probe cert_file protocol alpn sans sans_flat issuer enddate covered days_left
  local ip_list rtt_ms server_header hints_text random_note
  local end_raw end_epoch now_epoch san_entry san_name san_suffix san_head
  local -a san_entries=()
  probe="$(mktemp)"
  cert_file="$(mktemp)"

  info "Проверка REALITY target: $target (SNI: $sni)"

  if ! timeout 20 openssl s_client -connect "${target}:443" -servername "$sni" -alpn h2 -showcerts \
      </dev/null >"$probe" 2>/dev/null || [[ ! -s "$probe" ]]; then
    warn "Не удалось выполнить TLS-рукопожатие с target (тайм-аут или отказ соединения)."
    TARGET_HARD_FAIL="yes"
    rm -f "$probe" "$cert_file"
    return 0
  fi

  awk '/-----BEGIN CERTIFICATE-----/{flag=1} flag {print} flag && /-----END CERTIFICATE-----/{exit}' \
    "$probe" > "$cert_file"
  if [[ ! -s "$cert_file" ]]; then
    warn "target не отдал сертификат."
    TARGET_HARD_FAIL="yes"
    rm -f "$probe" "$cert_file"
    return 0
  fi

  protocol="$(grep -m1 -E '^[[:space:]]*Protocol[[:space:]]*:' "$probe" | awk -F: '{print $2}' | tr -d ' \r' || true)"
  alpn="$(grep -m1 'ALPN protocol:' "$probe" | awk -F: '{print $2}' | tr -d ' \r' || true)"
  sans="$(openssl x509 -in "$cert_file" -noout -ext subjectAltName 2>/dev/null || true)"
  if [[ -z "$sans" ]]; then
    sans="$(openssl x509 -in "$cert_file" -noout -text 2>/dev/null \
      | awk '/Subject Alternative Name/{getline; print; exit}' || true)"
  fi
  sans_flat="$(printf '%s' "$sans" | tr '\n\r' '  ' | sed 's/[[:space:]][[:space:]]*/ /g')"
  issuer="$(openssl x509 -in "$cert_file" -noout -issuer 2>/dev/null || true)"
  enddate="$(openssl x509 -in "$cert_file" -noout -enddate 2>/dev/null || true)"

  covered="no"
  local IFS=','
  read -ra san_entries <<< "$sans_flat"
  unset IFS
  for san_entry in "${san_entries[@]}"; do
    # Entries look like "DNS:example.com", "DNS:*.example.com" or "IP Address:1.2.3.4".
    [[ "$san_entry" == *:* ]] || continue
    san_name="$(printf '%s' "${san_entry##*:}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')"
    if [[ "$san_name" == "$sni" ]]; then
      covered="yes"
      break
    fi
    if [[ "$san_name" == \*\.* ]]; then
      san_suffix="${san_name#\*.}"
      if [[ "$sni" == *".$san_suffix" ]]; then
        san_head="${sni%".$san_suffix"}"
        if [[ -n "$san_head" && "$san_head" != *.* ]]; then
          covered="yes"
          break
        fi
      fi
    fi
  done

  days_left="unknown"
  end_raw="${enddate#notAfter=}"
  end_epoch="$(date -d "$end_raw" +%s 2>/dev/null || true)"
  if [[ "$end_epoch" =~ ^[0-9]+$ ]]; then
    now_epoch="$(date +%s)"
    if ((end_epoch < now_epoch)); then
      days_left=-1
    else
      days_left=$(((end_epoch - now_epoch) / 86400))
    fi
  fi

  ip_list="$(getent ahosts "$target" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd ',' - || true)"
  rtt_ms="$(curl -o /dev/null -s --max-time 10 -w '%{time_connect}\n' "https://${target}/" 2>/dev/null || true)"
  if [[ -n "$rtt_ms" ]]; then
    rtt_ms="$(awk -v t="$rtt_ms" 'BEGIN{printf "%d", t*1000}')"
  fi
  server_header="$(curl -sI --max-time 10 "https://${target}/" 2>/dev/null | tr -d '\r' | grep -i -m1 '^server:' || true)"

  hints_text="$(printf '%s %s' "$issuer" "$server_header" | tr '[:upper:]' '[:lower:]')"
  case "$hints_text" in
    *cloudflare*|*akamai*|*fastly*|*cloudfront*|*imperva*|*incapsula*) TARGET_CDN_HINT="yes" ;;
  esac

  printf '  DNS/IP:  %s\n' "${ip_list:-не разрешился}"
  printf '  TLS:     %s (нужен TLSv1.3)\n' "${protocol:-не определён}"
  printf '  ALPN:    %s (желателен h2)\n' "${alpn:-нет}"
  printf '  SAN:     %s\n' "${sans_flat:-не найден}"
  printf '  SAN покрывает SNI: %s; срок сертификата истекает через %s дн.\n' "$covered" "$days_left"
  printf '  Issuer:  %s\n' "${issuer#issuer=}"
  [[ -n "$rtt_ms" ]] && printf '  TCP connect: %s мс\n' "$rtt_ms"
  [[ -n "$server_header" ]] && printf '  %s\n' "$server_header"

  if [[ "$protocol" != "TLSv1.3" ]]; then
    warn "target не договорился по TLS 1.3 (получено: ${protocol:-пусто}). REALITY требует TLS 1.3."
    TARGET_HARD_FAIL="yes"
  fi
  if [[ "$covered" != "yes" ]]; then
    warn "Сертификат target не покрывает SNI '$sni' — клиент увидит чужой сертификат. SNI должен входить в SAN сертификата target."
    TARGET_HARD_FAIL="yes"
  fi
  if [[ "$days_left" =~ ^-?[0-9]+$ ]]; then
    if ((days_left < 0)); then
      warn "Сертификат target уже истёк."
      TARGET_HARD_FAIL="yes"
    elif ((days_left < 30)); then
      warn "Срок сертификата target истекает через $days_left дн. — скоро понадобится замена target/SNI."
    fi
  fi
  if [[ "$alpn" != "h2" ]]; then
    warn "target не выбрал ALPN h2 (получено: ${alpn:-нет}). Трафик будет выглядеть менее похоже на обычный браузерный HTTPS."
  fi
  if [[ "$rtt_ms" =~ ^[0-9]+$ ]] && ((rtt_ms > 150)); then
    warn "TCP connect до target занимает $rtt_ms мс — target далеко от VPS. Предпочтителен сайт в том же регионе/ASN."
  fi
  if [[ "$TARGET_CDN_HINT" == "yes" ]]; then
    random_note="target похож на CDN (issuer/Server заголовок). Сайт за CDN обычно обслуживает много клиентов — риск открытого форвардера выше, а его IP anycast."
    warn "$random_note"
    printf 'Если всё же используешь его — можно включить рандомизированное ограничение fallback-трафика на следующем шаге.\n'
  fi

  rm -f "$probe" "$cert_file"
  return 0
}

make_fallback_limit() {
  # $1 = optional homepage size when known. Prints a randomized limitFallback* JSON object.
  local size="$1" mib=$((1024 * 1024)) after_min after_max after bytes burst cap
  if [[ "$size" =~ ^[0-9]+$ ]] && ((size > 0)); then
    after_min="$size"
    # A redirect/empty homepage must not shrink the threshold to a conspicuous few hundred bytes.
    if ((after_min < mib)); then after_min="$mib"; fi
    cap=$((32 * mib))
    if ((after_min > cap)); then after_min="$cap"; fi
    after_max=$((size * 3))
    if ((after_max < after_min)); then after_max=$((after_min * 3)); fi
    if ((after_max > cap)); then after_max="$cap"; fi
    if ((after_max < after_min)); then after_max="$after_min"; fi
  else
    after_min=$((5 * mib))
    after_max=$((15 * mib))
  fi
  after="$(random_between "$after_min" "$after_max")"
  bytes="$(random_between $((256 * 1024)) $((2 * mib)))"
  burst="$(random_between "$bytes" $((5 * mib)))"
  jq -cn --argjson after "$after" --argjson bytes "$bytes" --argjson burst "$burst" \
    '{afterBytes:$after,bytesPerSec:$bytes,burstBytesPerSec:$burst}'
}

generate_fallback_limits() {
  # $1 = target host. Sets FALLBACK_UPLOAD_JSON / FALLBACK_DOWNLOAD_JSON to randomized values.
  local target="$1" size
  size="$(curl -sI --max-time 10 "https://${target}/" 2>/dev/null | tr -d '\r' \
    | tr '[:upper:]' '[:lower:]' | awk -F: '$1 == "content-length:" {v=$2; gsub(/[[:space:]]/, "", v); print v; exit}' || true)"
  FALLBACK_UPLOAD_JSON="$(make_fallback_limit "$size")"
  FALLBACK_DOWNLOAD_JSON="$(make_fallback_limit "$size")"
}

check_camouflage() {
  local target_full target_host sni direct_fp local_fp probe protocol alpn fallback_status direct_status
  local fails=0 warns=0
  target_full="$(jq -r '.target' "$STATE_FILE")"
  target_host="${target_full%:443}"
  sni="$(jq -r '.server_name' "$STATE_FILE")"
  info "Проверка маскировки REALITY: локальная проба на 127.0.0.1:443 (SNI: $sni, target: $target_host)"
  printf 'Подключение без REALITY-авторизации должно получить сертификат и сайт target.\n'

  direct_fp="$(leaf_cert_fingerprint "${target_host}:443" "$sni")"
  local_fp="$(leaf_cert_fingerprint "127.0.0.1:443" "$sni")"
  printf '  Сертификат напрямую у target: %s\n' "${direct_fp:-не получен}"
  printf '  Сертификат через VPS:443:     %s\n' "${local_fp:-не получен}"
  if [[ -n "$direct_fp" && "$direct_fp" == "$local_fp" ]]; then
    printf '  [OK] Сертификат совпадает с target.\n'
  else
    warn "Сертификат через VPS не совпадает с сертификатом target — маскировка REALITY не работает."
    fails=$((fails + 1))
  fi

  probe="$(mktemp)"
  if timeout 15 openssl s_client -connect "127.0.0.1:443" -servername "$sni" -alpn h2 -showcerts \
      </dev/null >"$probe" 2>/dev/null; then
    protocol="$(grep -m1 -E '^[[:space:]]*Protocol[[:space:]]*:' "$probe" | awk -F: '{print $2}' | tr -d ' \r' || true)"
    alpn="$(grep -m1 'ALPN protocol:' "$probe" | awk -F: '{print $2}' | tr -d ' \r' || true)"
    printf '  Через VPS: TLS %s, ALPN %s\n' "${protocol:-не определён}" "${alpn:-нет}"
    if [[ "$protocol" != "TLSv1.3" ]]; then
      warn "Через VPS не negotiated TLS 1.3."
      fails=$((fails + 1))
    fi
    if [[ "$alpn" != "h2" ]]; then
      warn "Через VPS не выбран ALPN h2."
      warns=$((warns + 1))
    fi
  else
    warn "Не удалось выполнить TLS-рукопожатие с собственным 127.0.0.1:443."
    fails=$((fails + 1))
  fi
  rm -f "$probe"

  fallback_status="$(curl -k -s -o /dev/null -w '%{http_code}' --max-time 10 \
    --resolve "${sni}:443:127.0.0.1" "https://${sni}/" 2>/dev/null || true)"
  direct_status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "https://${target_host}/" 2>/dev/null || true)"
  printf '  Fallback (без авторизации): HTTP %s через VPS, HTTP %s напрямую у target\n' \
    "${fallback_status:-ошибка}" "${direct_status:-ошибка}"
  if [[ -z "$fallback_status" || "$fallback_status" == "000" ]]; then
    warn "Fallback через VPS не ответил — внешний наблюдатель увидит ошибку вместо сайта target."
    fails=$((fails + 1))
  fi

  if jq -e '.fallback_limited == true' "$STATE_FILE" >/dev/null 2>&1; then
    printf '  Ограничение fallback-трафика (limitFallback*): включено.\n'
  else
    printf '  Ограничение fallback-трафика (limitFallback*): выключено.\n'
  fi

  printf '\nИтог проверки: ошибок %s, предупреждений %s.\n' "$fails" "$warns"
  if ((fails > 0)); then
    return 1
  fi
  info "Маскировка REALITY работает: снаружи виден сертификат и сайт target."
  return 0
}

generate_reality_keys() {
  local output derived
  output="$("$XRAY_BIN" x25519 2>&1)" || die "Команда xray x25519 завершилась ошибкой."
  REALITY_PRIVATE_KEY="$(awk -F': ' '/^Private[[:space:]]*[Kk]ey:/ {print $NF; exit}' <<< "$output" | tr -d '\r')"
  REALITY_PASSWORD="$(awk -F': ' '/^Public[[:space:]]*[Kk]ey:/ || /^Password/ {print $NF; exit}' <<< "$output" | tr -d '\r')"

  # Xray releases have used several labels for the client-side public key.
  if [[ -z "$REALITY_PASSWORD" && -n "$REALITY_PRIVATE_KEY" ]]; then
    derived="$("$XRAY_BIN" x25519 -i "$REALITY_PRIVATE_KEY" 2>&1 || true)"
    REALITY_PASSWORD="$(awk -F': ' '/^Public[[:space:]]*[Kk]ey:/ || /^Password/ {print $NF; exit}' <<< "$derived" | tr -d '\r')"
  fi

  [[ -n "$REALITY_PRIVATE_KEY" && -n "$REALITY_PASSWORD" ]] \
    || die "Не удалось распознать вывод xray x25519. Обнови Xray и повтори установку."
}

new_temp_config() { mktemp "$(dirname "$CONFIG")/config.tmp.XXXXXX.json"; }
new_temp_state() { mktemp "$STATE_DIR/state.json.tmp.XXXXXX"; }

validate_xray_config() {
  "$XRAY_BIN" run -test -config "$1"
}

apply_config_and_state() {
  local candidate_config="$1" candidate_state="$2"
  local stamp backup_config backup_state had_state="no" config_stage state_stage

  validate_xray_config "$candidate_config" \
    || { rm -f "$candidate_config" "$candidate_state"; die "Xray отклонил новую конфигурацию. Текущие файлы не изменены."; }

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
    die "Не удалось применить новый config.json. Действующая конфигурация не изменена."
  fi
  if ! mv -f "$state_stage" "$STATE_FILE"; then
    cp -a "$backup_config" "$CONFIG"
    rm -f "$config_stage" "$state_stage" "$candidate_config" "$candidate_state"
    die "Не удалось применить файл состояния. config.json восстановлен из резервной копии."
  fi
  rm -f "$candidate_config" "$candidate_state"

  if ! systemctl restart "$XRAY_SERVICE" || ! systemctl is-active --quiet "$XRAY_SERVICE"; then
    warn "Xray не запустился с новой конфигурацией. Восстанавливаю предыдущие файлы."
    cp -a "$backup_config" "$CONFIG"
    if [[ "$had_state" == "yes" ]]; then
      cp -a "$backup_state" "$STATE_FILE"
    else
      rm -f "$STATE_FILE"
    fi
    systemctl restart "$XRAY_SERVICE" || true
    die "Предыдущая конфигурация восстановлена. Диагностика: journalctl -u xray -n 100 --no-pager"
  fi

  if [[ "$had_state" == "yes" ]]; then
    info "Изменения применены. Резервные копии: $backup_config и $backup_state"
  else
    info "Изменения применены. Резервная копия: $backup_config"
  fi
}

install_menu_modules() {
  install -d -o root -g root -m 0755 "$MODULE_DIR"
  if [[ -f "$SCRIPT_DIR/cascade/cascade-setup.sh" ]]; then
    install -o root -g root -m 0750 "$SCRIPT_DIR/cascade/cascade-setup.sh" "$CASCADE_SETUP"
  fi
  if [[ -f "$SCRIPT_DIR/cascade/renew-geo.sh" ]]; then
    install -o root -g root -m 0750 "$SCRIPT_DIR/cascade/renew-geo.sh" "$GEO_UPDATE"
  fi
  if [[ -f "$SCRIPT_DIR/warp/warp-menu.sh" ]]; then
    install -o root -g root -m 0750 "$SCRIPT_DIR/warp/warp-menu.sh" "$WARP_MENU"
  fi
}

install_menu_binary() {
  local source_file
  source_file="$(readlink -f "$SCRIPT_PATH")"
  if [[ "$source_file" != "$MENU_BIN" ]]; then
    install -o root -g root -m 0750 "$source_file" "$MENU_BIN"
  fi
}

build_vless_link() {
  local name="$1" endpoint uuid sid spider_x fingerprint state
  state="$(cat "$STATE_FILE")"
  endpoint="$(jq -r '.endpoint' <<< "$state")"
  uuid="$(jq -er --arg n "$name" '.clients[] | select(.name == $n) | .uuid' <<< "$state")"
  sid="$(jq -er --arg n "$name" '.clients[] | select(.name == $n) | .short_id' <<< "$state")"
  spider_x="$(jq -er --arg n "$name" '.clients[] | select(.name == $n) | .spider_x' <<< "$state")"
  # Clients created before per-client fingerprints existed have no field: keep their old links unchanged.
  fingerprint="$(jq -r --arg n "$name" '.clients[] | select(.name == $n) | .fingerprint // "firefox"' <<< "$state")"
  valid_fingerprint "$fingerprint" || fingerprint="firefox"
  [[ "$endpoint" == *:* ]] && endpoint="[$endpoint]"
  spider_x="${spider_x#/}"
  printf 'vless://%s@%s:443?encryption=none&security=reality&sni=%s&fp=%s&alpn=h2,http/1.1&pbk=%s&sid=%s&spx=%%2F%s&type=tcp&flow=xtls-rprx-vision#%s\n' \
    "$uuid" "$endpoint" "$(jq -r '.server_name' <<< "$state")" "$fingerprint" \
    "$(jq -r '.public_key' <<< "$state")" "$sid" "$spider_x" "$name"
}

list_clients() {
  jq -r '.clients[] | "\(.name)\t\(.uuid)\t\(.fingerprint // "firefox")"' "$STATE_FILE" |
    while IFS=$'\t' read -r name uuid fingerprint; do
      printf '%-24s %-38s %s\n' "$name" "$uuid" "$fingerprint"
    done
}

show_client() {
  local name="$1" link
  if ! jq -e --arg n "$name" '.clients[] | select(.name == $n)' "$STATE_FILE" >/dev/null; then
    warn "Клиент '$name' не найден."
    return 1
  fi
  link="$(build_vless_link "$name")"
  printf '\nКлиент: %s\nСсылка VLESS + REALITY:\n%s\n' "$name" "$link"
  printf '\nQR-код:\n'
  qrencode -t UTF8 "$link"
}

valid_client_name() { [[ "$1" =~ ^[A-Za-z0-9._-]{1,32}$ ]]; }

add_client() {
  local name uuid sid spider_x fingerprint candidate_config candidate_state
  read -r -p "Имя клиента (латиница, цифры, . _ -): " name
  valid_client_name "$name" || { warn "Недопустимое имя клиента."; return 1; }
  jq -e --arg n "$name" '.clients[] | select(.name == $n)' "$STATE_FILE" >/dev/null && {
    warn "Клиент с таким именем уже существует."
    return 1
  }
  fingerprint="$(prompt_fingerprint)" || return 1
  uuid="$("$XRAY_BIN" uuid)"
  sid="$(openssl rand -hex 8)"
  spider_x="/$(openssl rand -hex 6)"
  candidate_config="$(new_temp_config)"
  candidate_state="$(new_temp_state)"

  jq --arg tag "$INBOUND_TAG" --arg uuid "$uuid" --arg name "$name" --arg sid "$sid" '
    (.inbounds[] | select(.tag == $tag) | .settings.clients) += [{id:$uuid,email:$name,flow:"xtls-rprx-vision"}]
    | (.inbounds[] | select(.tag == $tag) | .streamSettings.realitySettings.shortIds) += [$sid]
  ' "$CONFIG" > "$candidate_config"
  jq --arg name "$name" --arg uuid "$uuid" --arg sid "$sid" --arg spider_x "$spider_x" --arg fingerprint "$fingerprint" \
    '.clients += [{name:$name,uuid:$uuid,short_id:$sid,spider_x:$spider_x,fingerprint:$fingerprint}]' "$STATE_FILE" > "$candidate_state"

  apply_config_and_state "$candidate_config" "$candidate_state"
  show_client "$name"
}

delete_client() {
  local name count candidate_config candidate_state
  list_clients
  read -r -p "Имя клиента для удаления (0 — отмена): " name
  [[ "$name" == "0" ]] && return 0
  valid_client_name "$name" || { warn "Недопустимое имя клиента."; return 1; }
  jq -e --arg n "$name" '.clients[] | select(.name == $n)' "$STATE_FILE" >/dev/null \
    || { warn "Клиент '$name' не найден."; return 1; }
  count="$(jq '.clients | length' "$STATE_FILE")"
  ((count > 1)) || { warn "Нельзя удалить последнего клиента. Сначала добавь другого."; return 1; }

  candidate_config="$(new_temp_config)"
  candidate_state="$(new_temp_state)"
  jq --arg n "$name" '.clients |= map(select(.name != $n))' "$STATE_FILE" > "$candidate_state"
  jq --arg tag "$INBOUND_TAG" --arg n "$name" --slurpfile st "$candidate_state" '
    (.inbounds[] | select(.tag == $tag) | .settings.clients) |= map(select(.email != $n))
    | (.inbounds[] | select(.tag == $tag) | .streamSettings.realitySettings.shortIds) = ($st[0].clients | map(.short_id))
  ' "$CONFIG" > "$candidate_config"
  apply_config_and_state "$candidate_config" "$candidate_state"
  sync_warp_after_client_change
  info "Клиент '$name' удалён."
}

show_status() {
  printf '\nВерсия Xray: %s\n' "$("$XRAY_BIN" version 2>/dev/null | head -n 1)"
  systemctl --no-pager --full status "$XRAY_SERVICE" || true
  printf '\nПрослушивание TCP/443:\n'
  ss -lntp 2>/dev/null | awk 'NR == 1 || $4 ~ /:443$/'
  printf '\nREALITY target: %s\nSNI: %s\n' \
    "$(jq -r '.target' "$STATE_FILE")" "$(jq -r '.server_name' "$STATE_FILE")"
  if jq -e '.fallback_limited == true' "$STATE_FILE" >/dev/null 2>&1; then
    printf 'Ограничение fallback-трафика: включено (limitFallbackUpload/Download)\n'
  else
    printf 'Ограничение fallback-трафика: выключено\n'
  fi
}

run_cascade_setup() {
  [[ -x "$CASCADE_SETUP" ]] || { warn "Модуль каскада не найден. Запусти установщик из полного каталога проекта."; return 1; }
  bash "$CASCADE_SETUP" || warn "Настройка каскада завершилась с ошибкой."
}

run_geo_update() {
  [[ -x "$GEO_UPDATE" ]] || { warn "Модуль обновления geo-файлов не найден."; return 1; }
  bash "$GEO_UPDATE" || warn "Обновление geo-файлов завершилось с ошибкой."
}

run_warp_menu() {
  [[ -x "$WARP_MENU" ]] || { warn "Модуль WARP не найден. Запусти обновлённый установщик из полного каталога проекта."; return 1; }
  bash "$WARP_MENU" || warn "Управление WARP завершилось с ошибкой."
}

sync_warp_after_client_change() {
  if [[ -x "$WARP_MENU" ]] && jq -e '.routing.rules[]? | select(.ruleTag == "xray-reality-menu-warp")' "$CONFIG" >/dev/null; then
    bash "$WARP_MENU" --sync-only || warn "Не удалось синхронизировать WARP-правила после изменения списка клиентов."
  fi
}

menu_loop() {
  local choice name
  while true; do
    printf '\n========== Xray VLESS + REALITY ==========\n'
    printf 'Endpoint: %s | TCP/443 | SNI: %s\n' \
      "$(jq -r '.endpoint' "$STATE_FILE")" "$(jq -r '.server_name' "$STATE_FILE")"
    cat <<'MENU'
1) Добавить клиента
2) Показать клиентов
3) Удалить клиента
4) Показать ссылку и QR клиента
5) Перезапустить Xray
6) Статус Xray и параметры REALITY
7) WARP для отдельных клиентов
8) Настроить каскад через VLESS + REALITY
9) Обновить RU geo-файлы
10) Проверка маскировки REALITY
0) Выход
MENU
    read -r -p "Выбери пункт: " choice
    case "$choice" in
      1) add_client || true ;;
      2) list_clients ;;
      3) delete_client || true ;;
      4)
        list_clients
        read -r -p "Имя клиента: " name
        show_client "$name" || true
        ;;
      5) systemctl restart "$XRAY_SERVICE" && info "Xray перезапущен." ;;
      6) show_status ;;
      7) run_warp_menu || true ;;
      8) run_cascade_setup || true ;;
      9) run_geo_update || true ;;
      10) check_camouflage || true ;;
      0) exit 0 ;;
      *) warn "Неизвестный пункт меню." ;;
    esac
  done
}

initial_install() {
  local endpoint_input endpoint target sni uuid sid local_spider_x candidate_config candidate_state inbound
  local fingerprint fallback_enabled="no" fallback_limited_json="false" answer fb_answer
  [[ ! -e "$STATE_FILE" ]] || die "Файл состояния уже существует, но не распознан. Ничего не меняю: $STATE_FILE"
  if jq -e --arg tag "$INBOUND_TAG" '.inbounds[]? | select(.tag == $tag)' "$CONFIG" >/dev/null; then
    die "В конфигурации уже есть inbound с tag=$INBOUND_TAG, но нет файла состояния. Разбери его вручную перед установкой."
  fi
  if jq -e '.inbounds[]? | select(.port == 443 or .port == "443")' "$CONFIG" >/dev/null; then
    die "Порт 443 уже используется существующим inbound Xray. Существующая конфигурация не изменена."
  fi
  port_in_use 443 && die "TCP/443 уже занят другим процессом. Освободи порт или выбери другой порт вручную."

  read -r -p "Адрес VPS для клиентских ссылок (IP или домен): " endpoint_input
  endpoint="$(normalize_endpoint "$endpoint_input")" || die "Некорректный адрес VPS."

  read -r -p "REALITY target (домен сайта с TLS 1.3 и HTTP/2, без :443): " target
  target="$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]')"
  valid_dns_name "$target" || die "Укажи корректное доменное имя target."
  getent ahosts "$target" >/dev/null 2>&1 || die "Target не разрешается в DNS: $target"

  read -r -p "SNI для клиентов [$target]: " sni
  sni="${sni:-$target}"
  sni="$(printf '%s' "$sni" | tr '[:upper:]' '[:lower:]')"
  valid_dns_name "$sni" || die "Некорректное SNI."

  check_target "$target" "$sni"
  if [[ "$TARGET_HARD_FAIL" == "yes" ]]; then
    warn "Проверка target показала жёсткие ошибки (см. выше). С таким target маскировка REALITY почти наверняка не будет работать."
    read -r -p "Всё равно продолжить установку с этим target? [y/N] " answer
    [[ "$answer" =~ ^[YyДд]$ ]] || die "Установка остановлена без изменения Xray."
  fi

  fingerprint="$(prompt_fingerprint)" || die "Некорректный fingerprint."

  if [[ "$TARGET_CDN_HINT" == "yes" ]]; then
    warn "target похож на CDN: без ограничения fallback-трафика VPS может стать бесплатным прокси/форвардером для чужих соединений на target."
  fi
  printf 'Ограничение fallback-трафика замедляет только не прошедшие REALITY-авторизацию соединения после заданного объёма.\n'
  printf 'Значения генерируются случайно под размер главной страницы target; учти, что само по себе наличие лимита — слабая особенность, поэтому по умолчанию оно выключено.\n'
  read -r -p "Включить рандомизированное ограничение fallback-трафика (limitFallbackUpload/Download)? [y/N] " fb_answer
  if [[ "$fb_answer" =~ ^[YyДд]$ ]]; then
    fallback_enabled="yes"
    fallback_limited_json="true"
    generate_fallback_limits "$target"
    info "Случайные значения limitFallback сгенерированы (upload: $FALLBACK_UPLOAD_JSON; download: $FALLBACK_DOWNLOAD_JSON)."
  fi

  printf '\nВАЖНО: REALITY перенаправляет не прошедшие аутентификацию подключения на target.\n'
  printf 'Не выбирай общий CDN/Cloudflare или чужой крупный shared-хостинг: это может превратить VPS в открытый TCP-форвардер.\n'
  printf 'Предпочтителен HTTPS-сайт в том же ASN, что и VPS, с TLS 1.3 и HTTP/2.\n\n'
  read -r -p "Подтверждаешь, что проверил target и осознаёшь риск fallback? [y/N] " answer
  [[ "$answer" =~ ^[YyДд]$ ]] || die "Установка остановлена без изменения Xray."

  generate_reality_keys
  uuid="$("$XRAY_BIN" uuid)"
  sid="$(openssl rand -hex 8)"
  local_spider_x="/$(openssl rand -hex 6)"

  inbound="$(jq -n \
    --arg tag "$INBOUND_TAG" --arg uuid "$uuid" --arg name "main" \
    --arg target "$target:443" --arg sni "$sni" \
    --arg private "$REALITY_PRIVATE_KEY" --arg sid "$sid" \
    '{tag:$tag,listen:"0.0.0.0",port:443,protocol:"vless",
      settings:{clients:[{id:$uuid,email:$name,flow:"xtls-rprx-vision"}],decryption:"none"},
      streamSettings:{network:"tcp",security:"reality",
        realitySettings:{show:false,target:$target,serverNames:[$sni],privateKey:$private,shortIds:[$sid]}},sniffing:{enabled:true,destOverride:["http","tls","quic"],routeOnly:true}}')"

  if [[ "$fallback_enabled" == "yes" ]]; then
    inbound="$(jq --argjson up "$FALLBACK_UPLOAD_JSON" --argjson down "$FALLBACK_DOWNLOAD_JSON" \
      '.streamSettings.realitySettings.limitFallbackUpload = $up
       | .streamSettings.realitySettings.limitFallbackDownload = $down' <<< "$inbound")"
  fi

  candidate_config="$(new_temp_config)"
  candidate_state="$(new_temp_state)"
  jq --argjson inbound "$inbound" '
    .inbounds = ((.inbounds // []) + [$inbound])
    | .outbounds = (if ((.outbounds // []) | length) == 0 then [{protocol:"freedom",tag:"direct"}] else .outbounds end)
  ' "$CONFIG" > "$candidate_config"
  jq -n --arg endpoint "$endpoint" --arg target "$target:443" \
    --arg server_name "$sni" --arg public_key "$REALITY_PASSWORD" \
    --arg uuid "$uuid" --arg sid "$sid" --arg spider_x "$local_spider_x" \
    --arg fingerprint "$fingerprint" --argjson fallback_limited "$fallback_limited_json" \
    '{version:1,endpoint:$endpoint,target:$target,server_name:$server_name,
      public_key:$public_key,fallback_limited:$fallback_limited,
      clients:[{name:"main",uuid:$uuid,short_id:$sid,spider_x:$spider_x,fingerprint:$fingerprint}]}' > "$candidate_state"

  systemctl enable "$XRAY_SERVICE"
  apply_config_and_state "$candidate_config" "$candidate_state"
  install_menu_modules
  install_menu_binary
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 443/tcp
  else
    info "UFW не активен или не установлен. Проверь внешний firewall VPS-провайдера: нужен TCP/443."
  fi

  info "Установка завершена. Первые данные подключения:"
  show_client main
  menu_loop
}

main() {
  require_root "$@"
  check_ubuntu
  ensure_packages
  install_xray_if_needed
  ensure_layout

  if [[ -s "$STATE_FILE" ]]; then
    jq -e --arg tag "$INBOUND_TAG" '.version == 1 and (.clients | type == "array" and length > 0) and (.endpoint | type == "string") and any($config[0].inbounds[]?; .tag == $tag)' --slurpfile config "$CONFIG" "$STATE_FILE" >/dev/null 2>&1 \
      || die "Файл состояния или соответствующий Xray inbound повреждён: $STATE_FILE"
    install_menu_modules
    install_menu_binary
    menu_loop
  else
    initial_install
  fi
}

main "$@"