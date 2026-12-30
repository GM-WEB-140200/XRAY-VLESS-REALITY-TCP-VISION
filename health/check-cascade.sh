#!/usr/bin/env bash
# Real network verification of the fail-closed cascade:
# A) WARP MASQUE only, B) German upstream via WARP, C) main VLESS service loopback.
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

MODE="all"
CLIENT_NAME=""
EXPECT_OVERRIDE=""
while (($#)); do
  case "$1" in
    --all) MODE="all" ;;
    --warp-only) MODE="warp-only" ;;
    --client) shift; CLIENT_NAME="${1:-}" ;;
    --expect-upstream-ip) shift; EXPECT_OVERRIDE="${1:-}" ;;
    -h|--help)
      printf 'Usage: %s [--all|--warp-only] [--client NAME] [--expect-upstream-ip IP]\n' "$0"
      exit 0
      ;;
    *) die "Неизвестный параметр проверки: $1" ;;
  esac
  shift
done

require_root
[[ -x "$XRAY_BIN" && -s "$CONFIG" ]] || die "Не найдены Xray или config.json."
[[ -s "$STATE_FILE" ]] || die "Не найден state.json."
command -v curl >/dev/null 2>&1 || die "Не найден curl."
command -v python3 >/dev/null 2>&1 || die "Не найден python3."
command -v ss >/dev/null 2>&1 || die "Не найден ss (iproute2)."
systemctl is-active --quiet "$XRAY_SERVICE" || die "Сервис xray не активен."

WORK="$(mktemp -d /tmp/xray-health.XXXXXX)"
chmod 0700 "$WORK"
AB_PID=""
C_PID=""
cleanup() {
  if [[ -n "$AB_PID" ]]; then
    kill "$AB_PID" 2>/dev/null || true
    wait "$AB_PID" 2>/dev/null || true
  fi
  if [[ -n "$C_PID" ]]; then
    kill "$C_PID" 2>/dev/null || true
    wait "$C_PID" 2>/dev/null || true
  fi
  rm -rf -- "$WORK"
}
trap cleanup EXIT

mapfile -t EXPECTED_IPS < <(
  if [[ -n "$EXPECT_OVERRIDE" ]]; then
    python3 - "$EXPECT_OVERRIDE" <<'PY'
import ipaddress, sys
print(ipaddress.ip_address(sys.argv[1]))
PY
  else
    upstream="$(jq -r '.outbounds[]? | select(.tag == "cascade-admin") | .settings.address // empty' "$CONFIG")"
    [[ -n "$upstream" ]] || exit 1
    python3 - "$upstream" <<'PY'
import ipaddress, socket, sys
value = sys.argv[1]
try:
    addrs = [str(ipaddress.ip_address(value))]
except ValueError:
    infos = socket.getaddrinfo(value, None, socket.AF_INET, socket.SOCK_STREAM)
    addrs = sorted({info[4][0] for info in infos})
for addr in addrs:
    print(addr)
PY
  fi
)
((${#EXPECTED_IPS[@]} > 0)) || die "Не удалось определить ожидаемый IPv4 немецкого upstream."

CLIENT_NAME="${CLIENT_NAME:-$(jq -r '.clients[0].name' "$STATE_FILE")}"
jq -e --arg n "$CLIENT_NAME" '.clients[] | select(.name == $n)' "$STATE_FILE" >/dev/null \
  || die "Клиент '$CLIENT_NAME' не найден."

python3 - "$WORK" "$CONFIG" "$STATE_FILE" "$CLIENT_NAME" <<'PY'
import json
import socket
import sys
from pathlib import Path

work = Path(sys.argv[1])
config_path, state_path, client_name = sys.argv[2], sys.argv[3], sys.argv[4]
main = json.loads(Path(config_path).read_text(encoding="utf-8"))
state = json.loads(Path(state_path).read_text(encoding="utf-8"))
client = next((c for c in state.get("clients", []) if c.get("name") == client_name), None)
if not client:
    raise SystemExit("client not found")

def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port

ports = []
while len(ports) < 3:
    port = free_port()
    if port not in ports:
        ports.append(port)
pa, pb, pc = ports
(work / "ports").write_text(f"{pa} {pb} {pc}\n", encoding="utf-8")
ab = {
    "log": {"loglevel": "info"},
    "inbounds": [
        {"tag": "health-warp", "listen": "127.0.0.1", "port": pa, "protocol": "socks",
         "settings": {"auth": "noauth", "udp": False}},
        {"tag": "health-chain", "listen": "127.0.0.1", "port": pb, "protocol": "socks",
         "settings": {"auth": "noauth", "udp": False}},
    ],
    "outbounds": main["outbounds"],
    "routing": {"rules": [
        {"type": "field", "inboundTag": ["health-warp"], "outboundTag": "warp-out"},
        {"type": "field", "inboundTag": ["health-chain"], "outboundTag": "cascade-admin"},
    ]},
}
(work / "ab.json").write_text(json.dumps(ab, indent=1), encoding="utf-8")
count = sum(1 for c in state.get("clients", []) if c.get("name") == client_name)
if count != 1:
    raise SystemExit("ambiguous client name")
fingerprint = (client.get("fingerprint") or "firefox").lower()
c = {
    "log": {"loglevel": "info"},
    "inbounds": [{"listen": "127.0.0.1", "port": pc, "protocol": "socks",
                  "settings": {"auth": "noauth", "udp": False}}],
    "outbounds": [{
        "protocol": "vless",
        "settings": {"address": "127.0.0.1", "port": 443, "id": client["uuid"],
                     "encryption": "none", "flow": "xtls-rprx-vision"},
        "streamSettings": {
            "network": "tcp", "security": "reality",
            "realitySettings": {
                "serverName": state["server_name"], "fingerprint": fingerprint,
                "password": state["public_key"], "shortId": client["short_id"],
                "spiderX": client["spider_x"],
            },
        },
    }],
}
(work / "c.json").write_text(json.dumps(c, indent=1), encoding="utf-8")
PY
read -r PA PB PC < "$WORK/ports"

"$XRAY_BIN" run -test -config "$WORK/ab.json" >/dev/null || die "Xray отклонил временный A/B конфиг."
"$XRAY_BIN" run -test -config "$WORK/c.json" >/dev/null || die "Xray отклонил временный клиентский конфиг."

"$XRAY_BIN" run -config "$WORK/ab.json" >"$WORK/ab.log" 2>&1 &
AB_PID=$!
"$XRAY_BIN" run -config "$WORK/c.json" >"$WORK/c.log" 2>&1 &
C_PID=$!

wait_listener() {
  local port="$1" expected_pid="$2" listener=""
  for _ in $(seq 1 60); do
    kill -0 "$expected_pid" 2>/dev/null || return 1
    listener="$(ss -ltnpH "sport = :$port" 2>/dev/null | grep -o 'pid=[0-9][0-9]*' | head -n 1 | cut -d= -f2 || true)"
    [[ "$listener" == "$expected_pid" ]] && return 0
    sleep 0.2
  done
  return 1
}
if ! { wait_listener "$PA" "$AB_PID" && wait_listener "$PB" "$AB_PID" && wait_listener "$PC" "$C_PID"; }; then
  grep -E 'failed|error|invalid|rejected' "$WORK/ab.log" "$WORK/c.log" 2>/dev/null \
    | sed -E 's/[0-9a-fA-F]{8}-[0-9a-fA-F-]{27}/<uuid>/g; s#vless://[^ ]+#vless://<redacted>#g' \
    | tail -n 8 >&2 || true
  die "Временные Xray listener'ы не заняли ожидаемые порты."
fi

PROBE_RC=1; PROBE_HTTP=""; PROBE_IP=""; PROBE_WARP=""; PROBE_LOC=""; PROBE_COLO=""; PROBE_TRACE_RC=1
probe_socks() {
  local port="$1" attempt
  local ip_file="$WORK/probe.ip" trace_file="$WORK/probe.trace" http rc
  # One quick retry only for transient network failures; a persistent
  # failure still fails the check. This avoids flaky diagnostics when WARP
  # or the upstream briefly resets a single connection.
  for attempt in 1 2; do
    rc=0
    : > "$ip_file"; : > "$trace_file"
    http="$(curl -4 -sS --socks5-hostname "127.0.0.1:$port" --connect-timeout 10 --max-time 40 \
      -o "$ip_file" -w '%{http_code}' https://api.ipify.org 2>/dev/null)" || rc=$?
    PROBE_RC="$rc"; PROBE_HTTP="$http"
    PROBE_IP="$(tr -d '[:space:]' < "$ip_file" 2>/dev/null || true)"
    rc=0
    curl -4 -sS --socks5-hostname "127.0.0.1:$port" --connect-timeout 10 --max-time 40 \
      -o "$trace_file" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || rc=$?
    PROBE_WARP="$(grep -m1 '^warp=' "$trace_file" 2>/dev/null | cut -d= -f2- || true)"
    PROBE_LOC="$(grep -m1 '^loc=' "$trace_file" 2>/dev/null | cut -d= -f2- || true)"
    PROBE_COLO="$(grep -m1 '^colo=' "$trace_file" 2>/dev/null | cut -d= -f2- || true)"
    PROBE_TRACE_RC="$rc"
    if [[ "$PROBE_RC" == 0 && "$PROBE_HTTP" == 200 && "$PROBE_TRACE_RC" == 0 ]] && is_ipv4 "$PROBE_IP"; then
      return 0
    fi
    (( attempt == 1 )) || break
    sleep 2
  done
}

is_ipv4() { python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$1" 2>/dev/null; }
is_expected_ip() {
  local ip="$1" expected
  for expected in "${EXPECTED_IPS[@]}"; do
    [[ "$ip" == "$expected" ]] && return 0
  done
  return 1
}

FAILS=0
print_failure_logs() {
  local label="$1" log="$2"
  printf '  [%s] безопасный фрагмент ошибок Xray:\n' "$label"
  grep -E 'failed|error|rejected|timeout|refused' "$log" 2>/dev/null \
    | sed -E 's/[0-9a-fA-F]{8}-[0-9a-fA-F-]{27}/<uuid>/g; s#vless://[^ ]+#vless://<redacted>#g; s#-----BEGIN [A-Z ]+-----#<pem>#g' \
    | tail -n 5 | sed 's/^/    /' || true
}

printf '\n=== Проверка каскада ===\n'
printf 'Ожидаемый выход немецкого upstream (IPv4): %s\n' "${EXPECTED_IPS[*]}"

# --- A: WARP only ---
probe_socks "$PA"
A_OK=1
{ [[ "$PROBE_RC" == 0 && "$PROBE_HTTP" == 200 && "$PROBE_TRACE_RC" == 0 ]] && is_ipv4 "$PROBE_IP" && [[ "$PROBE_WARP" == "on" ]]; } || A_OK=0
if [[ "$A_OK" == 1 ]]; then
  printf 'A) WARP MASQUE only: PASS | HTTP=%s exitIP=%s warp=%s loc=%s colo=%s\n' \
    "$PROBE_HTTP" "$PROBE_IP" "$PROBE_WARP" "${PROBE_LOC:-?}" "${PROBE_COLO:-?}"
else
  printf 'A) WARP MASQUE only: FAIL | curl_rc=%s HTTP=%s exitIP=%s warp=%s\n' \
    "$PROBE_RC" "${PROBE_HTTP:-?}" "${PROBE_IP:-?}" "${PROBE_WARP:-?}"
  print_failure_logs A "$WORK/ab.log"
  FAILS=$((FAILS + 1))
fi

if [[ "$MODE" == "all" ]]; then
  # --- B: German upstream via WARP ---
  probe_socks "$PB"
  B_OK=1
  { [[ "$PROBE_RC" == 0 && "$PROBE_HTTP" == 200 ]] && is_expected_ip "$PROBE_IP"; } || B_OK=0
  if [[ "$B_OK" == 1 ]]; then
    printf 'B) German upstream via WARP: PASS | HTTP=%s exitIP=%s loc=%s colo=%s\n' \
      "$PROBE_HTTP" "$PROBE_IP" "${PROBE_LOC:-?}" "${PROBE_COLO:-?}"
  else
    printf 'B) German upstream via WARP: FAIL | curl_rc=%s HTTP=%s exitIP=%s expected=%s\n' \
      "$PROBE_RC" "${PROBE_HTTP:-?}" "${PROBE_IP:-?}" "${EXPECTED_IPS[*]}"
    print_failure_logs B "$WORK/ab.log"
    FAILS=$((FAILS + 1))
  fi

  # --- C: real main service via loopback VLESS REALITY client ---
  probe_socks "$PC"
  C_OK=1
  { [[ "$PROBE_RC" == 0 && "$PROBE_HTTP" == 200 ]] && is_expected_ip "$PROBE_IP"; } || C_OK=0
  if [[ "$C_OK" == 1 ]]; then
    printf 'C) Main VLESS REALITY loopback -> Internet: PASS | HTTP=%s exitIP=%s loc=%s colo=%s\n' \
      "$PROBE_HTTP" "$PROBE_IP" "${PROBE_LOC:-?}" "${PROBE_COLO:-?}"
  else
    printf 'C) Main VLESS REALITY loopback -> Internet: FAIL | curl_rc=%s HTTP=%s exitIP=%s expected=%s\n' \
      "$PROBE_RC" "${PROBE_HTTP:-?}" "${PROBE_IP:-?}" "${EXPECTED_IPS[*]}"
    print_failure_logs C "$WORK/c.log"
    FAILS=$((FAILS + 1))
  fi
fi

if ((FAILS > 0)); then
  printf '\nИТОГ: проверка каскада НЕ ПРОЙДЕНА (ошибок: %d). Прямого fallback нет: трафик заблокирован.\n' "$FAILS"
  exit 1
fi
printf '\nИТОГ: проверка каскада пройдена. Внешний IP подтверждён через WARP и немецкий upstream.\n'
