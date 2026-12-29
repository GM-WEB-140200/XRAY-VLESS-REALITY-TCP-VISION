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
readonly WARP_WG_BIN="/usr/local/bin/warp-wg"
readonly WARP_WG_DIR="$STATE_DIR/warp-wg"
readonly WARP_WG_REG_FILE="$WARP_WG_DIR/reg.json"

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

new_temp_config() { mktemp "$(dirname "$CONFIG")/config.warp.XXXXXX.json"; }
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
      .outbounds = (
        (.outbounds // [])
        | map(
            if .tag == $outbound and .protocol == "wireguard" then
              .streamSettings = (.streamSettings // {})
              | .streamSettings.sockopt = (.streamSettings.sockopt // {})
              | .streamSettings.sockopt.domainStrategy = "ForceIPv4"
            else . end
          )
      )
      | .routing = (.routing // {})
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
  local profile_path="${1:-}" profile_json outbound_json reserved_len reserved_input reserved_json
  local candidate_config candidate_state confirm

  if [[ -z "$profile_path" ]]; then
    read -r -p "Путь к WireGuard-профилю WARP (.conf): " profile_path
  fi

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

ensure_warp_wg() {
  local goarch asset release_json asset_json expected_digest download_url actual_sha
  local tmp_dir archive binary release_tag

  if [[ -x "$WARP_WG_BIN" ]] && "$WARP_WG_BIN" version >/dev/null 2>&1; then
    return 0
  fi
  rm -f "$WARP_WG_BIN"

  case "$(uname -m)" in
    x86_64|amd64) goarch="amd64" ;;
    aarch64|arm64) goarch="arm64" ;;
    *) die "Автоматическая регистрация WARP поддерживается на amd64 и arm64. Архитектура: $(uname -m)." ;;
  esac

  asset="warp-wg_linux_${goarch}.tar.gz"
  tmp_dir="$(mktemp -d /tmp/warp-wg-install.XXXXXX)"
  release_json="$tmp_dir/release.json"
  archive="$tmp_dir/$asset"

  info "Получаю метаданные последней версии warp-wg"
  if ! curl --fail --location --show-error --retry 4 --retry-all-errors \
    --connect-timeout 20 --max-time 120 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/osamingo/warp-wg/releases/latest" -o "$release_json"; then
    rm -rf "$tmp_dir"
    die "Не удалось получить релиз warp-wg из GitHub API."
  fi

  release_tag="$(jq -er '.tag_name | strings | select(length > 0)' "$release_json" 2>/dev/null)" || {
    rm -rf "$tmp_dir"
    die "GitHub API не вернул версию warp-wg."
  }
  asset_json="$(jq -ce --arg name "$asset" '.assets[] | select(.name == $name)' "$release_json" 2>/dev/null)" || {
    rm -rf "$tmp_dir"
    die "В релизе $release_tag не найден архив $asset."
  }
  expected_digest="$(jq -r '.digest // empty' <<< "$asset_json")"
  download_url="$(jq -r '.browser_download_url // empty' <<< "$asset_json")"
  [[ "$expected_digest" =~ ^sha256:[0-9a-fA-F]{64}$ && "$download_url" == https://github.com/osamingo/warp-wg/releases/download/* ]] || {
    rm -rf "$tmp_dir"
    die "Релиз warp-wg не содержит корректный SHA-256 или официальный URL. Установка остановлена."
  }

  info "Скачиваю warp-wg $release_tag ($asset)"
  if ! curl --fail --location --show-error --retry 4 --retry-all-errors --retry-delay 2 \
    --connect-timeout 20 --max-time 180 --retry-max-time 120 \
    -H "Cache-Control: no-cache" -o "$archive" "$download_url"; then
    rm -rf "$tmp_dir"
    die "Не удалось скачать архив warp-wg."
  fi

  actual_sha="$(sha256sum "$archive" | awk '{print $1}')"
  if [[ "$actual_sha" != "${expected_digest#sha256:}" ]]; then
    rm -rf "$tmp_dir"
    die "SHA-256 архива warp-wg не совпал с GitHub Release API. Файл удалён."
  fi
  info "SHA-256 архива warp-wg подтверждён."

  if ! tar -tzf "$archive" >/dev/null 2>&1 || tar -tzf "$archive" | grep -Eq '(^/|(^|/)\.\.(/|$))'; then
    rm -rf "$tmp_dir"
    die "Архив warp-wg повреждён или содержит небезопасные пути."
  fi
  if ! tar -xzf "$archive" -C "$tmp_dir"; then
    rm -rf "$tmp_dir"
    die "Не удалось распаковать warp-wg."
  fi

  binary="$(find "$tmp_dir" -type f -name warp-wg -print -quit)"
  if [[ -z "$binary" ]]; then
    rm -rf "$tmp_dir"
    die "В архиве warp-wg не найден исполняемый файл."
  fi
  chmod 0755 "$binary"
  if ! "$binary" version >/dev/null 2>&1; then
    rm -rf "$tmp_dir"
    die "Бинарный файл warp-wg не запускается на этом сервере."
  fi
  install -o root -g root -m 0755 "$binary" "$WARP_WG_BIN"
  rm -rf "$tmp_dir"
  info "Установлен warp-wg: $("$WARP_WG_BIN" version 2>&1 | tail -n 1)"
}

auto_register_warp() {
  local profile_path rc confirm_tos enable_now

  ensure_warp_wg
  install -d -o root -g root -m 0700 "$WARP_WG_DIR"

  if [[ -s "$WARP_WG_REG_FILE" ]]; then
    jq -e '(.registration_id | type == "string" and length > 0)
      and (.api_token | type == "string" and length > 0)
      and (.private_key | type == "string" and length > 0)' "$WARP_WG_REG_FILE" >/dev/null 2>&1 \
      || die "Файл регистрации WARP повреждён: $WARP_WG_REG_FILE. Он не был изменён."
    info "Найдена сохранённая регистрация Cloudflare WARP. Использую её повторно."
  else
    printf '\nБудет создана новая бесплатная регистрация Cloudflare WARP (без WARP+ и оплаты).\n'
    printf 'Используется сторонний warp-wg, неофициальный клиент к undocumented Cloudflare API.\n'
    printf 'Условия Cloudflare: https://www.cloudflare.com/application/terms/\n\n'
    read -r -p "Принимаешь условия Cloudflare и создаёшь регистрацию? [y/N] " confirm_tos
    [[ "$confirm_tos" =~ ^[YyДд]$ ]] || {
      info "Регистрация WARP отменена."
      return 0
    }

    info "Регистрирую бесплатное WARP-устройство в Cloudflare"
    if ! "$WARP_WG_BIN" --config "$WARP_WG_REG_FILE" registration new --accept-tos; then
      die "Cloudflare не завершил регистрацию WARP. Проверь доступ к api.cloudflareclient.com и повтори попытку."
    fi
    chmod 0600 "$WARP_WG_REG_FILE"
    chown root:root "$WARP_WG_REG_FILE"
  fi

  profile_path="$(mktemp "$STATE_DIR/warp-generated.XXXXXX.conf")"
  chmod 0600 "$profile_path"
  info "Получаю WireGuard-профиль и Reserved bytes из регистрации Cloudflare"
  if ! "$WARP_WG_BIN" --config "$WARP_WG_REG_FILE" profile --reserved --mtu 1280 > "$profile_path"; then
    rm -f "$profile_path"
    die "Не удалось получить WARP WireGuard-профиль через Cloudflare API."
  fi
  if ! grep -Eq '^[[:space:]]*Reserved[[:space:]]*=[[:space:]]*[0-9]+,[[:space:]]*[0-9]+,[[:space:]]*[0-9]+' "$profile_path"; then
    rm -f "$profile_path"
    die "warp-wg не вернул три Reserved bytes. Профиль не будет применён."
  fi

  if profile_import "$profile_path"; then
    rc=0
  else
    rc=$?
  fi
  rm -f "$profile_path"

  if [[ "$rc" -eq 0 ]]; then
    read -r -p "Включить прямой WARP для клиента? Если нужен каскад WARP → Германия, ответь Нет. [y/N] " enable_now
    if [[ "$enable_now" =~ ^[YyДд]$ ]]; then
      set_client_warp true || rc=$?
    fi
  fi
  return "$rc"
}

set_client_warp() {
  local enabled="$1" name candidate_config candidate_state
  jq -e --arg tag "$WARP_TAG" '.outbounds[]? | select(.tag == $tag and .protocol == "wireguard")' "$CONFIG" >/dev/null \
    || { warn "Сначала создай WARP-регистрацию автоматически (пункт 1) или импортируй профиль (пункт 2)."; return 1; }

  if [[ "$enabled" == "true" ]] && jq -e '
      .outbounds[]? |
      select(.protocol == "vless"
        and (.tag | startswith("cascade-"))
        and .streamSettings.sockopt.dialerProxy == "warp-out")
    ' "$CONFIG" >/dev/null; then
    warn "Уже включён каскад WARP → Германия. Прямой WARP для клиента обошёл бы немецкий сервер; включение запрещено."
    return 1
  fi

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
1) Автоматически зарегистрировать бесплатный WARP и создать профиль
2) Импортировать существующий WireGuard-профиль (.conf)
3) Включить WARP для клиента
4) Выключить WARP для клиента
5) Показать статус WARP
0) Назад
MENU
    read -r -p "Выбери пункт: " choice
    case "$choice" in
      1) auto_register_warp || true ;;
      2) profile_import || true ;;
      3) set_client_warp true || true ;;
      4) set_client_warp false || true ;;
      5) show_warp_status ;;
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
