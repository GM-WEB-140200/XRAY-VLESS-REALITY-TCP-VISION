#!/usr/bin/env bash
# WARP MASQUE registration and maintenance menu.
# The cascade uses WARP only as dialerProxy for cascade-admin; per-client direct
# WARP routing is intentionally not provided (clients must not bypass Germany).
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"
# shellcheck source=warp-lib.sh
. "$SCRIPT_DIR/warp-lib.sh"

ensure_files() {
  [[ -x "$XRAY_BIN" ]] || die "Не найден Xray: $XRAY_BIN"
  [[ -s "$CONFIG" ]] || die "Не найден config.json: $CONFIG"
  [[ -r "$WARP_VALIDATOR_JQ" ]] || die "Не найден валидатор WARP: $WARP_VALIDATOR_JQ"
  [[ -s "$STATE_FILE" ]] || die "Не найден файл состояния: $STATE_FILE"
  command -v jq >/dev/null 2>&1 || die "Не найден jq."
  command -v python3 >/dev/null 2>&1 || die "Не найден python3."
  getent group xray >/dev/null 2>&1 || die "Не найдена системная группа xray."
  install -d -o root -g root -m 0700 "$STATE_DIR"
  install -d -o root -g xray -m 0700 "$BACKUP_DIR"
}

replace_warp_outbound() {
  local outbound_json="$1" candidate_config candidate_state
  candidate_config="$(new_temp_config)"
  candidate_state="$(new_temp_state)"
  jq --slurpfile out "$outbound_json" '
    .outbounds = (((.outbounds // []) | map(select(.tag != "warp-out"))) + [$out[0]])
  ' "$CONFIG" > "$candidate_config"
  jq 'del(.clients[]?.warp)' "$STATE_FILE" > "$candidate_state"
  apply_config_and_state "$candidate_config" "$candidate_state"
}

write_masque_outbound() {
  local outbound_json="$1"
  python3 "$DEPLOYMENT_PY" masque-outbound --warp-reg "$WARP_MASQUE_REG_FILE" --out "$outbound_json" \
    || die "Не удалось собрать MASQUE outbound из регистрации WARP."
  jq -e '.tag == "warp-out" and .protocol == "masque"' "$outbound_json" >/dev/null \
    || die "Сформированный MASQUE outbound не прошёл проверку."
}

auto_register_warp() {
  local outbound_json confirm_tos confirm_replace
  if warp_outbound_valid; then
    warn "WARP outbound уже настроен. Новый девайс заменит текущий только после подтверждения."
    tty_read confirm_replace "Продолжить регистрацию нового WARP-девайса? [y/N] "
    [[ "$confirm_replace" =~ ^[YyДд]$ ]] || { info "Отменено."; return 0; }
  fi
  printf '\nБудет создана новая бесплатная регистрация Cloudflare WARP (MASQUE, без WARP+ и оплаты).\n'
  printf 'Используется новый API Cloudflare api.devices.cloudflare.com и TLS 1.2.\n'
  printf 'Условия Cloudflare: https://www.cloudflare.com/application/terms/\n\n'
  tty_read confirm_tos "Принимаешь условия Cloudflare и создаёшь регистрацию? [y/N] "
  [[ "$confirm_tos" =~ ^[YyДд]$ ]] || { info "Регистрация WARP отменена."; return 0; }

  info "Регистрирую бесплатное WARP-устройство (MASQUE) в Cloudflare"
  register_warp_masque_device

  outbound_json="$(mktemp "$STATE_DIR/warp-outbound.XXXXXX")"
  chmod 0600 "$outbound_json"
  write_masque_outbound "$outbound_json"
  replace_warp_outbound "$outbound_json"
  rm -f "$outbound_json"
  info "WARP MASQUE outbound обновлён. Каскад остаётся fail-closed: только dialerProxy → warp-out."
}

warp_outbound_valid() {
  [[ -r "$WARP_VALIDATOR_JQ" ]] || return 1
  jq -e --arg tag "$WARP_TAG" -f "$WARP_VALIDATOR_JQ" "$CONFIG" >/dev/null
}

parse_warp_profile() {
  local profile_path="$1" output_json="$2"
  python3 - "$profile_path" > "$output_json" <<'PY'
import base64
import ipaddress
import json
import re
import sys
from pathlib import Path

sections = {}
section = None
peer_count = 0

for raw in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    line = raw.strip()
    if not line:
        continue
    comment = re.match(r"#\s*(Reserved|ClientID)\s*=\s*(.*?)\s*$", line, re.I)
    if comment and section:
        sections.setdefault(section, {}).setdefault(comment.group(1).lower(), []).append(comment.group(2))
        continue
    if line.startswith("#") or line.startswith(";"):
        continue
    header = re.fullmatch(r"\[([^\]]+)\]", line)
    if header:
        section = header.group(1).strip().lower()
        if section == "peer":
            peer_count += 1
        sections.setdefault(section, {})
        continue
    if "=" in line and section:
        key, value = line.split("=", 1)
        sections.setdefault(section, {}).setdefault(key.strip().lower(), []).append(value.strip())

def first(sec, key, default=""):
    values = sections.get(sec, {}).get(key.lower(), [])
    return values[0] if values else default

def multi(sec, key):
    result = []
    for value in sections.get(sec, {}).get(key.lower(), []):
        result.extend(part.strip() for part in value.split(",") if part.strip())
    return result

try:
    if not sections.get("interface") or not sections.get("peer") or peer_count != 1:
        raise ValueError("нужны секции [Interface] и ровно одна [Peer]")

    private_key = first("interface", "privatekey")
    public_key = first("peer", "publickey")
    for label, key in (("PrivateKey", private_key), ("PublicKey", public_key)):
        decoded = base64.b64decode(key + "=" * ((4 - len(key) % 4) % 4), validate=True)
        if len(decoded) != 32:
            raise ValueError(label + " должен декодироваться в 32 байта")

    addresses = multi("interface", "address")
    if not addresses:
        raise ValueError("отсутствует Address")
    for address in addresses:
        ipaddress.ip_interface(address)

    endpoint = first("peer", "endpoint")
    if not re.fullmatch(r"(?:\[[0-9A-Fa-f:]+\]|[A-Za-z0-9.-]+):[0-9]{1,5}", endpoint):
        raise ValueError("некорректный Peer Endpoint")
    port = int(endpoint.rsplit(":", 1)[1])
    if not 1 <= port <= 65535:
        raise ValueError("порт Endpoint вне диапазона")

    allowed_ips = multi("peer", "allowedips") or ["0.0.0.0/0", "::/0"]
    parsed_allowed = [ipaddress.ip_network(network, strict=False) for network in allowed_ips]
    if not any(item.version == 4 and item.prefixlen == 0 for item in parsed_allowed):
        raise ValueError("AllowedIPs должен включать 0.0.0.0/0 для полного IPv4-маршрута")
    if not any(item.version == 6 and item.prefixlen == 0 for item in parsed_allowed):
        raise ValueError("AllowedIPs должен включать ::/0 для полного IPv6-маршрута; иначе возможна утечка IPv6")

    dns = []
    for value in multi("interface", "dns"):
        try:
            dns.append(str(ipaddress.ip_address(value)))
        except ValueError:
            pass
    if not dns:
        dns = ["1.1.1.1", "1.0.0.1"]

    mtu = int(first("interface", "mtu", "1280"))
    if not 576 <= mtu <= 9000:
        raise ValueError("MTU вне диапазона 576..9000")

    reserved_raw = first("interface", "reserved") or first("peer", "reserved")
    client_id = first("interface", "clientid") or first("peer", "clientid")
    reserved = []
    if reserved_raw:
        reserved = [int(value.strip()) for value in reserved_raw.strip().strip("[]").split(",") if value.strip()]
    elif client_id:
        decoded_id = base64.b64decode(client_id + "=" * ((4 - len(client_id) % 4) % 4), validate=True)
        reserved = list(decoded_id[:3])
    if reserved and (len(reserved) != 3 or any(value < 0 or value > 255 for value in reserved)):
        raise ValueError("Reserved должен содержать ровно три числа от 0 до 255")

    keepalive = int(first("peer", "persistentkeepalive", "0"))
    if not 0 <= keepalive <= 65535:
        raise ValueError("неверный PersistentKeepalive")

    print(json.dumps({
        "private_key": private_key,
        "public_key": public_key,
        "addresses": addresses,
        "endpoint": endpoint,
        "allowed_ips": allowed_ips,
        "dns": dns,
        "mtu": mtu,
        "keepalive": keepalive,
        "reserved": reserved
    }))
except Exception as exc:
    print("Ошибка профиля WARP: " + str(exc), file=sys.stderr)
    raise SystemExit(1)
PY
}

profile_import() {
  local profile_path profile_json outbound_json reserved_len reserved_input reserved_json confirm
  printf '\nЭкспериментальный импорт WireGuard-профиля WARP для сетей без фильтрации UDP.\n'
  printf 'На российских VPS с блокировкой WireGuard/UDP этот транспорт не поднимется.\n'
  tty_read profile_path "Путь к WireGuard-профилю WARP (.conf): "

  profile_json="$(mktemp "$STATE_DIR/warp-profile.XXXXXX")"
  chmod 0600 "$profile_json"
  [[ -f "$profile_path" && -r "$profile_path" ]] || {
    rm -f "$profile_json"
    warn "Файл профиля не найден или недоступен."
    return 1
  }
  if ! parse_warp_profile "$profile_path" "$profile_json"; then
    rm -f "$profile_json"
    warn "Не удалось прочитать профиль WARP."
    return 1
  fi

  reserved_len="$(jq '.reserved | length' "$profile_json")"
  if [[ "$reserved_len" != "3" ]]; then
    printf '\nВ профиле не найдены WARP Reserved bytes.\n'
    printf 'Нужны три байта из Cloudflare client_id; не подставляй случайные значения.\n'
    tty_read reserved_input "Введи client_id (Base64) либо три числа через запятую: "
    if ! reserved_json="$(python3 - "$reserved_input" <<'PY'
import base64
import json
import re
import sys

raw = sys.argv[1].strip()
try:
    if re.fullmatch(r"\s*\d{1,3}\s*,\s*\d{1,3}\s*,\s*\d{1,3}\s*", raw):
        values = [int(x.strip()) for x in raw.split(",")]
    else:
        decoded = base64.b64decode(raw + "=" * ((4 - len(raw) % 4) % 4), validate=True)
        values = list(decoded[:3])
    if len(values) != 3 or any(x < 0 or x > 255 for x in values):
        raise ValueError("нужны ровно три байта")
    print(json.dumps(values))
except Exception as exc:
    print("Некорректный client_id/Reserved: " + str(exc), file=sys.stderr)
    raise SystemExit(1)
PY
    )"; then
      rm -f "$profile_json"
      warn "Не удалось получить три Reserved bytes."
      return 1
    fi
    jq --argjson reserved "$reserved_json" '.reserved = $reserved' "$profile_json" > "$profile_json.tmp"
    chmod 0600 "$profile_json.tmp"
    mv -f "$profile_json.tmp" "$profile_json"
  fi

  outbound_json="$(mktemp "$STATE_DIR/warp-outbound.XXXXXX")"
  chmod 0600 "$outbound_json"
  jq -n --slurpfile p "$profile_json" '
    $p[0] as $p
    | {tag:"warp-out",protocol:"wireguard",settings:{
        secretKey:$p.private_key,
        address:$p.addresses,
        peers:[{
          publicKey:$p.public_key,
          endpoint:$p.endpoint,
          allowedIPs:$p.allowed_ips,
          keepAlive:$p.keepalive
        }],
        mtu:$p.mtu,
        reserved:$p.reserved,
        remoteDNS:$p.dns,
        noKernelTun:true
      },
      streamSettings:{sockopt:{domainStrategy:"ForceIPv4"}}}
  ' > "$outbound_json"
  rm -f "$profile_json"

  if jq -e --arg tag "$WARP_TAG" '.outbounds[]? | select(.tag == $tag)' "$CONFIG" >/dev/null; then
    tty_read confirm "Outbound WARP уже существует. Заменить профиль? [y/N] "
    [[ "$confirm" =~ ^[YyДд]$ ]] || {
      rm -f "$outbound_json"
      info "Профиль WARP не изменён."
      return 0
    }
  fi
  jq -e --arg tag "$WARP_TAG" -f "$WARP_VALIDATOR_JQ" <(jq --slurpfile o "$outbound_json" '{outbounds:[$o[0]]}' -n) >/dev/null \
    || { rm -f "$outbound_json"; warn "WireGuard outbound не прошёл валидатор."; return 1; }
  replace_warp_outbound "$outbound_json"
  rm -f "$outbound_json"
  info "WARP WireGuard outbound установлен как экспериментальный (без системного TUN)."
}

show_warp_status() {
  local protocol="" device_sha="none" reg_state="нет"
  protocol="$(jq -r --arg tag "$WARP_TAG" '.outbounds[]? | select(.tag == $tag) | .protocol' "$CONFIG" 2>/dev/null | awk 'NR==1 {print}' || true)"
  if warp_masque_reg_valid; then
    reg_state="да"
    device_sha="$(printf '%s' "$(jq -r '.device_id' "$WARP_MASQUE_REG_FILE")" | sha256sum | cut -c1-12)"
  fi
  if warp_outbound_valid; then
    printf '\nWARP outbound: настроен (%s, %s)\n' "$WARP_TAG" "${protocol:-unknown}"
  else
    printf '\nWARP outbound: не настроен или не прошёл валидатор\n'
  fi
  printf 'Регистрация MASQUE: %s (device sha12=%s)\n' "$reg_state" "$device_sha"
  printf 'Каскад: German upstream использует dialerProxy=warp-out; прямого WARP для клиентов нет.\n'
}

menu_loop() {
  local choice
  while true; do
    printf '\n========== Cloudflare WARP MASQUE ==========\n'
    cat <<'MENU'
1) Зарегистрировать новый бесплатный WARP MASQUE (заменит текущий warp-out)
2) Импортировать WireGuard-профиль (.conf) — экспериментально, только без фильтрации UDP
3) Показать статус WARP
0) Назад
MENU
    IFS= read -r -p "Выбери пункт: " choice </dev/tty || { printf '\n'; return 0; }
    case "$choice" in
      1) auto_register_warp || true ;;
      2) profile_import || true ;;
      3) show_warp_status ;;
      0) return 0 ;;
      *) warn "Неизвестный пункт меню." ;;
    esac
  done
}

main() {
  require_root
  ensure_files
  if [[ "${1:-}" == "--status" ]]; then
    show_warp_status
    exit 0
  fi
  menu_loop
}

main "$@"
