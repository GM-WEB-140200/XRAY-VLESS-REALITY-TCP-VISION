#!/usr/bin/env bash
# Configure RU-direct / other-through-VLESS-REALITY routing.
# The upstream link is read via stdin by Python; it is not passed in argv.
set -Eeuo pipefail

readonly CONFIG="/usr/local/etc/xray/config.json"
readonly XRAY_BIN="/usr/local/bin/xray"
readonly GEO_DIR="/usr/local/share/xray"
readonly BACKUP_DIR="/usr/local/etc/xray/backups"
readonly STATE_FILE="/etc/xray-reality-menu/state.json"
readonly INBOUND_TAG="vless-reality-in"
readonly WARP_TAG="warp-out"
readonly WARP_RULE_TAG="xray-reality-menu-warp"
readonly GEOIP_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/geoip.dat"
readonly GEOSITE_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/geosite.dat"

WORK_DIR=""
cleanup() { [[ -z "$WORK_DIR" ]] || rm -rf -- "$WORK_DIR"; }
trap cleanup EXIT

info() { printf '\n[+] %s\n' "$*"; }
warn() { printf '\n[!] %s\n' "$*" >&2; }
die() { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }

[[ "$EUID" -eq 0 ]] || die "Запусти пункт меню через sudo."
[[ -x "$XRAY_BIN" && -s "$CONFIG" ]] || die "Не найдены Xray или его config.json."
command -v jq >/dev/null 2>&1 || die "Не найден jq."
command -v python3 >/dev/null 2>&1 || die "Не найден python3."
command -v curl >/dev/null 2>&1 || die "Не найден curl."
getent group xray >/dev/null 2>&1 || die "Не найдена группа xray."
[[ -s "$STATE_FILE" ]] || die "Не найден файл состояния меню Xray: $STATE_FILE"

WORK_DIR="$(mktemp -d)"
install -d -o root -g xray -m 0755 "$GEO_DIR"
install -d -o root -g xray -m 0700 "$BACKUP_DIR"

printf '\nКаскад: домены/IP РФ — напрямую, остальной трафик — через VLESS + REALITY.\n'
printf 'Поддерживаются ссылки с security=reality и type=tcp (Vision) или type=xhttp.\n'
read -r -s -p "Вставь VLESS + REALITY ссылку исходящего сервера: " link </dev/tty
printf '\n'
[[ "$link" == vless://* ]] || die "Ожидается ссылка, начинающаяся с vless://."

# Parse the URL from stdin, not the process command line; the link contains credentials.
if ! printf '%s' "$link" | python3 -c '
import json, re, sys
from urllib.parse import parse_qs, unquote, urlsplit
raw = sys.stdin.read().strip()
try:
    u = urlsplit(raw)
    if u.scheme != "vless" or not u.username or not u.hostname or not u.port:
        raise ValueError("нужны схема vless, UUID, адрес и порт")
    q = parse_qs(u.query, keep_blank_values=True)
    get = lambda k, d="": q.get(k, [d])[0]
    if get("security") != "reality":
        raise ValueError("поддерживается только security=reality")
    network = get("type", "tcp").lower()
    if network not in ("tcp", "xhttp"):
        raise ValueError("поддерживаются type=tcp и type=xhttp")
    password = get("pbk") or get("password") or get("publicKey")
    sni, fp, sid = get("sni"), get("fp"), get("sid")
    if not all((password, sni, fp)):
        raise ValueError("в ссылке должны быть pbk/password, sni и fp")
    user_id = unquote(u.username)
    if not user_id or len(user_id.encode("utf-8")) > 128:
        raise ValueError("некорректный VLESS ID")
    flow = get("flow")
    if network == "tcp":
        flow = flow or "xtls-rprx-vision"
        if flow != "xtls-rprx-vision":
            raise ValueError("для type=tcp поддерживается flow=xtls-rprx-vision")
    label = unquote(u.fragment).strip()
    safe = re.sub(r"[^A-Za-z0-9._-]+", "-", label).strip("._-")[:24]
    tag = "cascade-" + (safe or "upstream")
    result = {
        "tag": tag, "address": u.hostname, "port": u.port, "id": user_id,
        "network": network, "flow": flow, "serverName": sni,
        "fingerprint": fp, "password": password, "shortId": sid,
        "path": get("path", "/") or "/", "mode": get("mode", "auto") or "auto",
        "host": get("host")
    }
    print(json.dumps(result, ensure_ascii=False))
except Exception as exc:
    print("Ошибка разбора VLESS-ссылки: " + str(exc), file=sys.stderr)
    raise SystemExit(1)
' > "$WORK_DIR/link.json"; then
  die "Не удалось разобрать VLESS-ссылку."
fi
unset link

printf '\nВыбери транспорт до немецкого Reality-сервера:\n'
printf '1) Прямое соединение (старый режим)\n'
printf '2) Через Cloudflare WARP → немецкий Reality (нужен заранее зарегистрированный WARP)\n'
read -r -p "Режим [1]: " cascade_mode </dev/tty
case "${cascade_mode:-1}" in
  1) CASCADE_MODE="direct"; DIALER_PROXY="" ;;
  2) CASCADE_MODE="warp"; DIALER_PROXY="$WARP_TAG" ;;
  *) die "Неизвестный режим каскада." ;;
esac

TAG="$(jq -r '.tag' "$WORK_DIR/link.json")"
ADDRESS="$(jq -r '.address' "$WORK_DIR/link.json")"
PORT="$(jq -r '.port' "$WORK_DIR/link.json")"
NETWORK="$(jq -r '.network' "$WORK_DIR/link.json")"
FLOW="$(jq -r '.flow' "$WORK_DIR/link.json")"
SNI="$(jq -r '.serverName' "$WORK_DIR/link.json")"
FP="$(jq -r '.fingerprint' "$WORK_DIR/link.json")"
PASSWORD="$(jq -r '.password' "$WORK_DIR/link.json")"
SID="$(jq -r '.shortId' "$WORK_DIR/link.json")"
PATH_VALUE="$(jq -r '.path' "$WORK_DIR/link.json")"
MODE="$(jq -r '.mode' "$WORK_DIR/link.json")"
HTTP_HOST="$(jq -r '.host' "$WORK_DIR/link.json")"
REMOTE_ID="$(jq -r '.id' "$WORK_DIR/link.json")"
SPIDER_X="/$(python3 -c 'import secrets; print(secrets.token_hex(6))')"
WARP_USERS="$(jq -c '[.clients[]? | select(.warp == true) | .name]' "$STATE_FILE")"

if [[ "$CASCADE_MODE" == "warp" ]]; then
  [[ "$NETWORK" == "tcp" && "$FLOW" == "xtls-rprx-vision" ]] \
    || die "Режим WARP → Германия поддерживает только VLESS + REALITY + TCP + Vision."
  jq -e --arg tag "$WARP_TAG" '
    .outbounds[]? |
    select(.tag == $tag and .protocol == "wireguard"
      and .settings.noKernelTun == true
      and (.settings.secretKey | type == "string" and length > 0)
      and (.settings.peers | type == "array" and length > 0))
  ' "$CONFIG" >/dev/null \
    || die "Не найден проверенный WARP WireGuard outbound '$WARP_TAG'. Сначала открой меню 7 → 1 и зарегистрируй бесплатный WARP."
  [[ "$WARP_USERS" == "[]" ]] \
    || die "Есть клиенты с прямым WARP = ON. Выключи WARP для каждого клиента (меню 7 → 4): иначе они обойдут немецкий каскад."
fi

printf '\n=== Параметры исходящего узла ===\n'
printf '  outbound tag: %s\n  upstream:     %s:%s\n  transport:    %s\n  SNI:          %s\n  path:         %s\n' "$TAG" "$ADDRESS" "$PORT" "$NETWORK" "$SNI" "$CASCADE_MODE"
if [[ "$CASCADE_MODE" == "warp" ]]; then
  printf '  dialerProxy:  %s (WARP WireGuard, без системного TUN)\n' "$DIALER_PROXY"
else
  printf '  dialerProxy:  direct\n'
fi
printf 'UUID, ключ REALITY и shortId не выводятся.\n'

RULE_COUNT="$(jq '(.routing.rules // []) | length' "$CONFIG")"
if ((RULE_COUNT > 0)); then
  warn "В конфигурации есть $RULE_COUNT существующих routing rule(s)."
  printf 'Эта схема заменит их набором правил каскада. Резервная копия будет создана.\n'
  read -r -p "Продолжить и заменить routing.rules? [y/N] " confirm </dev/tty
  [[ "$confirm" =~ ^[YyДд]$ ]] || die "Отменено: маршрутизация не изменена."
else
  read -r -p "Добавить правила каскада? [Y/n] " confirm </dev/tty
  [[ -z "$confirm" || "$confirm" =~ ^[YyДд]$ ]] || die "Отменено."
fi

if jq -e --arg tag "$TAG" '.outbounds[]? | select(.tag == $tag)' "$CONFIG" >/dev/null; then
  read -r -p "Outbound '$TAG' уже существует. Заменить его? [y/N] " confirm </dev/tty
  [[ "$confirm" =~ ^[YyДд]$ ]] || die "Отменено: outbound не изменён."
fi

for file in geoip.dat geosite.dat; do
  case "$file" in
    geoip.dat) url="$GEOIP_URL" ;;
    geosite.dat) url="$GEOSITE_URL" ;;
  esac
  info "Скачиваю $file"
  curl --fail --location --show-error --retry 3 --retry-all-errors \
    --connect-timeout 20 --max-time 300 --output "$WORK_DIR/$file" "$url" \
    || die "Не удалось скачать $file."
  [[ -s "$WORK_DIR/$file" ]] || die "Скачан пустой файл $file."
done

if [[ "$NETWORK" == "tcp" ]]; then
  jq -n --arg tag "$TAG" --arg address "$ADDRESS" --argjson port "$PORT" \
    --arg id "$REMOTE_ID" --arg flow "$FLOW" --arg sni "$SNI" \
    --arg fp "$FP" --arg password "$PASSWORD" --arg sid "$SID" --arg spider_x "$SPIDER_X" \
    --arg dialer_proxy "$DIALER_PROXY" \
    '{tag:$tag,protocol:"vless",
      settings:{vnext:[{address:$address,port:$port,users:[{id:$id,encryption:"none",flow:$flow}]}]},
      streamSettings:{network:"tcp",security:"reality",
        realitySettings:{serverName:$sni,fingerprint:$fp,password:$password,shortId:$sid,spiderX:$spider_x}}}
     | if $dialer_proxy != "" then
         .streamSettings.sockopt = {dialerProxy:$dialer_proxy,domainStrategy:"ForceIPv4"}
       else . end' \
    > "$WORK_DIR/outbound.json"
else
  jq -n --arg tag "$TAG" --arg address "$ADDRESS" --argjson port "$PORT" \
    --arg id "$REMOTE_ID" --arg sni "$SNI" --arg fp "$FP" \
    --arg password "$PASSWORD" --arg sid "$SID" --arg path "$PATH_VALUE" \
    --arg mode "$MODE" --arg host "$HTTP_HOST" --arg spider_x "$SPIDER_X" \
    '{tag:$tag,protocol:"vless",
      settings:{vnext:[{address:$address,port:$port,users:[{id:$id,encryption:"none"}]}]},
      streamSettings:{network:"xhttp",security:"reality",
        realitySettings:{serverName:$sni,fingerprint:$fp,password:$password,shortId:$sid,spiderX:$spider_x},
        xhttpSettings:{path:$path,host:$host,mode:$mode}}}' \
    > "$WORK_DIR/outbound.json"
fi

CANDIDATE="$(mktemp "$(dirname "$CONFIG")/config.cascade.XXXXXX")"
jq --arg tag "$TAG" --arg inbound "$INBOUND_TAG" --arg warp_tag "$WARP_TAG" \
  --arg warp_rule "$WARP_RULE_TAG" --argjson warp_users "$WARP_USERS" \
  --slurpfile cascade "$WORK_DIR/outbound.json" '
  .outbounds as $old
  | ([$old[]? | select(.tag == "direct")] | first // {tag:"direct",protocol:"freedom"}) as $direct
  | ([$old[]? | select(.tag == "block")] | first // {tag:"block",protocol:"blackhole"}) as $block
  | .outbounds = ([$old[]? | select(.tag != "direct" and .tag != "block" and .tag != $tag)] + [$direct,$block,$cascade[0]])
  | .routing = ((.routing // {}) + {domainStrategy:"IPIfNonMatch",rules:[
      (if ($warp_users | length) > 0 then
        {type:"field",inboundTag:[$inbound],user:$warp_users,outboundTag:$warp_tag,ruleTag:$warp_rule}
       else empty end),
      {type:"field",outboundTag:"direct",domain:["ext:geosite.dat:ru-available-only-inside","regexp:.*\\.ru$","regexp:.*\\.su$","regexp:.*\\.xn--p1ai$"]},
      {type:"field",outboundTag:"direct",ip:["ext:geoip.dat:ru"]},
      {type:"field",outboundTag:"block",domain:["geosite:category-ads-all"]},
      {type:"field",outboundTag:$tag,network:"tcp,udp"}
    ]})
' "$CONFIG" > "$CANDIDATE"
chown root:xray "$CANDIDATE"
chmod 0640 "$CANDIDATE"

STAMP="$(date -u +%Y%m%dT%H%M%SZ).$$"
BACKUP_CONFIG="$BACKUP_DIR/config.json.cascade.$STAMP"
BACKUP_GEOIP="$BACKUP_DIR/geoip.dat.cascade.$STAMP"
BACKUP_GEOSITE="$BACKUP_DIR/geosite.dat.cascade.$STAMP"
cp -a "$CONFIG" "$BACKUP_CONFIG"
[[ ! -s "$GEO_DIR/geoip.dat" ]] || cp -a "$GEO_DIR/geoip.dat" "$BACKUP_GEOIP"
[[ ! -s "$GEO_DIR/geosite.dat" ]] || cp -a "$GEO_DIR/geosite.dat" "$BACKUP_GEOSITE"

restore_geo() {
  local name="$1" backup="$2"
  if [[ -s "$backup" ]]; then
    install -o root -g xray -m 0644 "$backup" "$GEO_DIR/$name"
  else
    rm -f "$GEO_DIR/$name"
  fi
}

install -o root -g xray -m 0644 "$WORK_DIR/geoip.dat" "$GEO_DIR/geoip.dat.new"
install -o root -g xray -m 0644 "$WORK_DIR/geosite.dat" "$GEO_DIR/geosite.dat.new"
if ! mv -f "$GEO_DIR/geoip.dat.new" "$GEO_DIR/geoip.dat"; then
  rm -f "$GEO_DIR/geoip.dat.new" "$GEO_DIR/geosite.dat.new" "$CANDIDATE"
  die "Не удалось применить geoip.dat; конфигурация не изменена."
fi
if ! mv -f "$GEO_DIR/geosite.dat.new" "$GEO_DIR/geosite.dat"; then
  restore_geo geoip.dat "$BACKUP_GEOIP"
  restore_geo geosite.dat "$BACKUP_GEOSITE"
  rm -f "$GEO_DIR/geosite.dat.new" "$CANDIDATE"
  die "Не удалось применить geosite.dat; прежние geo-файлы восстановлены."
fi

if ! "$XRAY_BIN" run -test -config "$CANDIDATE"; then
  rm -f "$CANDIDATE"
  restore_geo geoip.dat "$BACKUP_GEOIP"
  restore_geo geosite.dat "$BACKUP_GEOSITE"
  die "Xray отклонил конфигурацию. Исходная маршрутизация сохранена."
fi

if ! mv -f "$CANDIDATE" "$CONFIG"; then
  restore_geo geoip.dat "$BACKUP_GEOIP"
  restore_geo geosite.dat "$BACKUP_GEOSITE"
  rm -f "$CANDIDATE"
  die "Не удалось применить config.json; прежние geo-файлы восстановлены."
fi
if ! chown root:xray "$CONFIG" || ! chmod 0640 "$CONFIG"; then
  cp -a "$BACKUP_CONFIG" "$CONFIG"
  restore_geo geoip.dat "$BACKUP_GEOIP"
  restore_geo geosite.dat "$BACKUP_GEOSITE"
  die "Не удалось задать права на config.json; исходные файлы восстановлены."
fi
if ! systemctl restart xray || ! systemctl is-active --quiet xray; then
  warn "Xray не запустился. Восстанавливаю предыдущую конфигурацию и geo-файлы."
  cp -a "$BACKUP_CONFIG" "$CONFIG"
  restore_geo geoip.dat "$BACKUP_GEOIP"
  restore_geo geosite.dat "$BACKUP_GEOSITE"
  systemctl restart xray || true
  die "Откат выполнен. Проверь journalctl -u xray."
fi

printf '\nКаскад настроен.\n'
printf 'Upstream: %s\n' "$TAG"
if [[ "$CASCADE_MODE" == "warp" ]]; then
  printf 'Transport: Cloudflare WARP → Germany (dialerProxy=%s)\n' "$DIALER_PROXY"
  printf 'WARP failure: closed (direct-to-Germany fallback is not configured)\n'
else
  printf 'Transport: direct → Germany\n'
fi
printf 'RU domains/IP: direct\nAds domains: block\nOther TCP/UDP: %s\nBackup: %s\n' "$TAG" "$BACKUP_CONFIG"
