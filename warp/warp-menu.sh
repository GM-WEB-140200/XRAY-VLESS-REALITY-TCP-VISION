#!/usr/bin/env bash
# Per-client Cloudflare WARP routing for Xray VLESS users.
# This configures an Xray WireGuard outbound; it does not install warp-cli or
# change the VPS default route.
set -Eeuo pipefail
umask 077

readonly CONFIG="/usr/local/etc/xray/config.json"
readonly XRAY_BIN="/usr/local/bin/xray"
readonly STATE_DIR="/etc/xray-reality-menu"
readonly STATE_FILE="$STATE_DIR/state.json"
readonly BACKUP_DIR="/usr/local/etc/xray/backups"
readonly XRAY_SERVICE="xray"
readonly INBOUND_TAG="vless-reality-in"
readonly WARP_TAG="warp-out"
readonly WARP_RULE_TAG="xray-reality-menu-warp"

info() { printf '\n[+] %s\n' "$*"; }
warn() { printf '\n[!] %s\n' "$*" >&2; }
die() { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }

require_root() {
  [[ "$EUID" -eq 0 ]] || die "Запусти WARP-меню через sudo."
}

ensure_files() {
  [[ -x "$XRAY_BIN" ]] || die "Не найден Xray: $XRAY_BIN"
  [[ -s "$CONFIG" ]] || die "Не найден config.json: $CONFIG"
  [[ -s "$STATE_FILE" ]] || die "Не найден файл состояния: $STATE_FILE"
  command -v jq >/dev/null 2>&1 || die "Не найден jq."
  command -v python3 >/dev/null 2>&1 || die "Не найден python3."
  getent group xray >/dev/null 2>&1 || die "Не найдена системная группа xray."
  install -d -o root -g root -m 0700 "$STATE_DIR"
  install -d -o root -g xray -m 0700 "$BACKUP_DIR"
}

new_temp_config() { mktemp "$(dirname "$CONFIG")/config.json.warp.XXXXXX"; }
new_temp_state() { mktemp "$STATE_DIR/state.json.warp.XXXXXX"; }
validate_config() { "$XRAY_BIN" run -test -config "$1"; }

apply_config_and_state() {
  local candidate_config="$1" candidate_state="$2"
  local stamp backup_config backup_state config_stage state_stage

  validate_config "$candidate_config" || {
    rm -f "$candidate_config" "$candidate_state"
    die "Xray отклонил конфигурацию WARP. Текущие файлы не изменены."
  }

  stamp="$(date -u +%Y%m%dT%H%M%SZ).$$"
  backup_config="$BACKUP_DIR/config.json.warp.$stamp"
  backup_state="$BACKUP_DIR/state.json.warp.$stamp"
  cp -a "$CONFIG" "$backup_config"
  cp -a "$STATE_FILE" "$backup_state"

  config_stage="$CONFIG.warp-stage.$$"
  state_stage="$STATE_FILE.warp-stage.$$"
  install -o root -g xray -m 0640 "$candidate_config" "$config_stage"
  install -o root -g root -m 0600 "$candidate_state" "$state_stage"

  if ! mv -f "$config_stage" "$CONFIG"; then
    rm -f "$config_stage" "$state_stage" "$candidate_config" "$candidate_state"
    die "Не удалось применить config.json."
  fi
  if ! mv -f "$state_stage" "$STATE_FILE"; then
    cp -a "$backup_config" "$CONFIG"
    rm -f "$config_stage" "$state_stage" "$candidate_config" "$candidate_state"
    die "Не удалось применить state.json; Xray-конфиг восстановлен."
  fi
  rm -f "$candidate_config" "$candidate_state"

  if ! systemctl restart "$XRAY_SERVICE" || ! systemctl is-active --quiet "$XRAY_SERVICE"; then
    warn "Xray не запустился с новым WARP-маршрутом. Выполняю откат."
    cp -a "$backup_config" "$CONFIG"
    cp -a "$backup_state" "$STATE_FILE"
    systemctl restart "$XRAY_SERVICE" || true
    die "Предыдущие файлы восстановлены. Проверь journalctl -u xray -n 100 --no-pager"
  fi
  info "Изменения WARP применены. Резервные копии сохранены в $BACKUP_DIR."
}

warp_users_json() {
  jq -c '[.clients[]? | select(.warp == true) | .name]' "$1"
}

sync_warp_rules() {
  local target_config="$1" target_state="$2" users temp
  users="$(warp_users_json "$target_state")"
  temp="$(new_temp_config)"
  jq --arg inbound "$INBOUND_TAG" --arg outbound "$WARP_TAG" \
    --arg rule "$WARP_RULE_TAG" --argjson users "$users" '
      .routing = (.routing // {})
      | .routing.rules = (
          (if ($users | length) > 0 then
            [{type:"field",inboundTag:[$inbound],user:$users,outboundTag:$outbound,ruleTag:$rule}]
           else [] end)
          + ((.routing.rules // []) | map(select(.ruleTag != $rule)))
        )
    ' "$target_config" > "$temp"
  chown root:xray "$temp"
  chmod 0640 "$temp"
  mv -f "$temp" "$target_config"
}

list_clients() {
  jq -r '.clients[] | "\(.name)\t\(.uuid)\t\((if .warp == true then "ON" else "OFF" end))"' "$STATE_FILE" |
    while IFS=$'\t' read -r name uuid warp_status; do
      printf '%-24s %-38s WARP: %s\n' "$name" "$uuid" "$warp_status"
    done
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
  local profile_path profile_json outbound_json reserved_len reserved_input reserved_json
  local candidate_config candidate_state confirm

  profile_json="$(mktemp "$STATE_DIR/warp-profile.XXXXXX")"
  chmod 0600 "$profile_json"
  read -r -p "Путь к WireGuard-профилю WARP (.conf): " profile_path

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
    read -r -p "Введи client_id (Base64) либо три числа через запятую: " reserved_input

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
      }}
  ' > "$outbound_json"
  rm -f "$profile_json"

  if jq -e --arg tag "$WARP_TAG" '.outbounds[]? | select(.tag == $tag)' "$CONFIG" >/dev/null; then
    read -r -p "Outbound WARP уже существует. Заменить профиль? [y/N] " confirm
    [[ "$confirm" =~ ^[YyДд]$ ]] || {
      rm -f "$outbound_json"
      info "Профиль WARP не изменён."
      return 0
    }
  fi

  candidate_config="$(new_temp_config)"
  candidate_state="$(new_temp_state)"
  jq --slurpfile out "$outbound_json" '
    .outbounds = (((.outbounds // []) | map(select(.tag != "warp-out")))+[$out[0]])
  ' "$CONFIG" > "$candidate_config"
  jq '.clients |= map(. + {warp:(.warp // false)})' "$STATE_FILE" > "$candidate_state"
  rm -f "$outbound_json"

  sync_warp_rules "$candidate_config" "$candidate_state"
  apply_config_and_state "$candidate_config" "$candidate_state"
  info "WARP outbound добавлен. Пока он не включён ни для одного клиента."
}

set_client_warp() {
  local enabled="$1" name candidate_config candidate_state
  jq -e --arg tag "$WARP_TAG" '.outbounds[]? | select(.tag == $tag and .protocol == "wireguard")' "$CONFIG" >/dev/null \
    || { warn "Сначала импортируй WARP WireGuard-профиль."; return 1; }

  list_clients
  read -r -p "Имя клиента: " name
  jq -e --arg n "$name" '.clients[] | select(.name == $n)' "$STATE_FILE" >/dev/null \
    || { warn "Клиент '$name' не найден."; return 1; }

  candidate_config="$(new_temp_config)"
  candidate_state="$(new_temp_state)"
  cp -a "$CONFIG" "$candidate_config"
  jq --arg n "$name" --argjson enabled "$enabled" '
    .clients |= map(if .name == $n then .warp = $enabled else . + {warp:(.warp // false)} end)
  ' "$STATE_FILE" > "$candidate_state"

  sync_warp_rules "$candidate_config" "$candidate_state"
  apply_config_and_state "$candidate_config" "$candidate_state"
  if [[ "$enabled" == "true" ]]; then
    info "WARP включён для '$name'."
  else
    info "WARP выключен для '$name'."
  fi
}

show_warp_status() {
  if jq -e --arg tag "$WARP_TAG" '.outbounds[]? | select(.tag == $tag and .protocol == "wireguard")' "$CONFIG" >/dev/null; then
    printf '\nПрофиль WARP: настроен (%s)\n' "$WARP_TAG"
  else
    printf '\nПрофиль WARP: не настроен\n'
  fi
  printf '\nКлиенты:\n'
  list_clients
  printf '\nВключено для клиентов: %s\n' "$(jq '[.clients[] | select(.warp == true)] | length' "$STATE_FILE")"
}

sync_only() {
  local candidate_config candidate_state
  candidate_config="$(new_temp_config)"
  candidate_state="$(new_temp_state)"
  cp -a "$CONFIG" "$candidate_config"
  jq '.clients |= map(. + {warp:(.warp // false)})' "$STATE_FILE" > "$candidate_state"
  sync_warp_rules "$candidate_config" "$candidate_state"
  apply_config_and_state "$candidate_config" "$candidate_state"
}

menu_loop() {
  local choice
  while true; do
    printf '\n========== WARP для отдельных клиентов ==========\n'
    cat <<'MENU'
1) Импортировать / заменить WARP WireGuard-профиль
2) Включить WARP для клиента
3) Выключить WARP для клиента
4) Показать статус WARP
0) Назад
MENU
    read -r -p "Выбери пункт: " choice
    case "$choice" in
      1) profile_import || true ;;
      2) set_client_warp true || true ;;
      3) set_client_warp false || true ;;
      4) show_warp_status ;;
      0) return 0 ;;
      *) warn "Неизвестный пункт меню." ;;
    esac
  done
}

main() {
  require_root
  ensure_files
  if [[ "$#" -gt 0 && "$1" == "--sync-only" ]]; then
    sync_only
    exit 0
  fi
  menu_loop
}

main "$@"
