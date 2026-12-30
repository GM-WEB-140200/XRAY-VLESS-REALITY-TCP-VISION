#!/usr/bin/env bash
# Cloudflare WARP Free MASQUE registration library.
# Requires lib/common.sh to be sourced first (paths/logging).
set -Eeuo pipefail

warp_masque_reg_valid() {
  local file="${1:-$WARP_MASQUE_REG_FILE}"
  jq -e '
    (.device_id | type == "string" and length > 0)
    and (.token | type == "string" and length > 0)
    and (.private_key_pem | type == "string" and contains("BEGIN PRIVATE KEY"))
    and (.public_key_pem | type == "string" and contains("BEGIN PUBLIC KEY"))
    and (.addresses | type == "array" and length > 0)
    and (.endpoint_host | type == "string" and length > 0)
    and ((.endpoint_port // 443) | type == "number")
    and (.tls_server_name | type == "string" and length > 0)
  ' "$file" >/dev/null 2>&1
}

legacy_warp_reg_valid() {
  local file="${1:-$LEGACY_WARP_WG_REG_FILE}"
  jq -e '
    (.registration_id | type == "string" and length > 0)
    and (.api_token | type == "string" and length > 0)
  ' "$file" >/dev/null 2>&1
}

# Registers a new WARP Free device (or migrates a legacy warp-wg device when
# present) and writes the MASQUE registration JSON root-only (0600).
register_warp_masque_device() {
  local tmp_dir public_b64 initial_pub mode legacy_arg="${1:-}"

  command -v openssl >/dev/null 2>&1 || die "Не найден openssl для генерации ключа WARP MASQUE."
  install -d -o root -g root -m 0700 "$WARP_MASQUE_DIR"
  tmp_dir="$(mktemp -d "$WARP_MASQUE_DIR/registration.XXXXXX")"
  chmod 0700 "$tmp_dir"

  if ! openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 \
      -out "$tmp_dir/private.pem" >/dev/null 2>&1 \
    || ! openssl pkey -in "$tmp_dir/private.pem" -pubout -outform DER \
      -out "$tmp_dir/public.der" >/dev/null 2>&1; then
    rm -rf "$tmp_dir"
    die "Не удалось сгенерировать P-256 ключ для WARP MASQUE."
  fi
  public_b64="$(openssl base64 -A -in "$tmp_dir/public.der")"

  if [[ -z "$legacy_arg" ]] && legacy_warp_reg_valid "$LEGACY_WARP_WG_REG_FILE"; then
    mode="enroll"
    legacy_arg="$LEGACY_WARP_WG_REG_FILE"
    info "Найдена старая регистрация warp-wg: перевожу тот же WARP-девайс на MASQUE без создания нового."
  else
    mode="new"
    if ! openssl genpkey -algorithm X25519 -out "$tmp_dir/initial.pem" >/dev/null 2>&1 \
      || ! openssl pkey -in "$tmp_dir/initial.pem" -pubout -outform DER \
        -out "$tmp_dir/initial.der" >/dev/null 2>&1; then
      rm -rf "$tmp_dir"
      die "Не удалось сгенерировать начальный ключ регистрации WARP."
    fi
    initial_pub="$(tail -c 32 "$tmp_dir/initial.der" | openssl base64 -A)"
    printf '%s' "$initial_pub" > "$tmp_dir/initial-pub.b64"
  fi

  if ! python3 - "$mode" "$tmp_dir" "$public_b64" "$WARP_MASQUE_REG_FILE" \
    "$legacy_arg" "$WARP_API_BASE" "$WARP_MASQUE_FALLBACK_ENDPOINT" "$WARP_MASQUE_DEFAULT_SNI" <<'PY'
import datetime
import hashlib
import ipaddress
import json
import os
import socket
import ssl
import sys
import urllib.error
import urllib.request
from pathlib import Path

mode, tmp_dir, public_b64, out_path, legacy_path, api_base, fallback_endpoint, default_sni = sys.argv[1:9]
tmp = Path(tmp_dir)
out = Path(out_path)
api_base = api_base.rstrip("/")
headers = {
    "User-Agent": "WARP for Android",
    "CF-Client-Version": "a-6.35-4471",
    "Content-Type": "application/json; charset=UTF-8",
}
ctx = ssl.create_default_context()
ctx.minimum_version = ssl.TLSVersion.TLSv1_2
ctx.maximum_version = ssl.TLSVersion.TLSv1_2


def api(method, path, token=None, payload=None):
    data = None if payload is None else json.dumps(payload).encode("utf-8")
    request_headers = dict(headers)
    if token:
        request_headers["Authorization"] = "Bearer " + token
    request = urllib.request.Request(api_base + path, data=data, headers=request_headers, method=method)
    try:
        with urllib.request.urlopen(request, context=ctx, timeout=25) as response:
            raw = response.read()
    except urllib.error.HTTPError as exc:
        raise SystemExit("Cloudflare API %s returned HTTP %s" % (method, exc.code))
    except Exception as exc:
        raise SystemExit("Cloudflare API %s failed: %s" % (method, type(exc).__name__))
    try:
        return json.loads(raw)
    except Exception:
        raise SystemExit("Cloudflare API %s returned non-JSON response" % method)


if mode == "new":
    initial_pub = (tmp / "initial-pub.b64").read_text(encoding="utf-8").strip()
    tos = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
    created = api("POST", "/reg", payload={
        "key": initial_pub,
        "install_id": "",
        "fcm_token": "",
        "tos": tos,
        "model": "PC",
        "serial_number": os.urandom(8).hex(),
        "os_version": "",
        "key_type": "curve25519",
        "tunnel_type": "wireguard",
        "locale": "en_US",
    })
    device_id = created.get("id", "")
    token = created.get("token", "")
elif mode == "enroll":
    legacy = json.loads(Path(legacy_path).read_text(encoding="utf-8"))
    device_id = legacy.get("registration_id", "")
    token = legacy.get("api_token", "")
else:
    raise SystemExit("Unknown registration mode")

if not device_id or not token:
    raise SystemExit("Cloudflare API response did not include device id or token")

api("PATCH", "/reg/" + device_id, token=token, payload={
    "key": public_b64,
    "key_type": "secp256r1",
    "tunnel_type": "masque",
    "name": socket.gethostname()[:64],
})
current = api("GET", "/reg/" + device_id, token=token)
if current.get("warp_enabled") is not True:
    api("PATCH", "/reg/" + device_id, token=token, payload={"warp_enabled": True})
    current = api("GET", "/reg/" + device_id, token=token)

config = current.get("config") or {}
peer = (config.get("peers") or [{}])[0]
peer_public_key = peer.get("public_key", "")
address_data = (config.get("interface") or {}).get("addresses") or {}
addresses = [value for value in (address_data.get("v4"), address_data.get("v6")) if value]
endpoint = peer.get("endpoint") or {}
endpoint_host = (endpoint.get("v4") or "").rsplit(":", 1)[0] if endpoint.get("v4") else fallback_endpoint
try:
    ipaddress.IPv4Address(endpoint_host)
except ValueError:
    endpoint_host = fallback_endpoint

if (current.get("warp_enabled") is not True
        or current.get("tunnel_type") != "masque"
        or "BEGIN PUBLIC KEY" not in peer_public_key
        or not addresses):
    raise SystemExit("Cloudflare API did not confirm an enabled MASQUE registration")

registration = {
    "device_id": device_id,
    "token": token,
    "private_key_pem": (tmp / "private.pem").read_text(encoding="utf-8"),
    "public_key_pem": peer_public_key,
    "addresses": addresses,
    "endpoint_host": endpoint_host,
    "endpoint_port": 443,
    "tls_server_name": default_sni,
    "created": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "api_host": "api.devices.cloudflare.com",
    "api_version": "v0a4471",
}
temp_out = out.with_name(out.name + ".tmp.%d" % os.getpid())
fd = os.open(temp_out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as handle:
    json.dump(registration, handle, indent=2)
    handle.write("\n")
os.replace(temp_out, out)
print("WARP MASQUE зарегистрирован: device sha12=%s, warp_enabled=true, адресов=%d, endpoint=%s:%d" % (
    hashlib.sha256(device_id.encode()).hexdigest()[:12], len(addresses), endpoint_host, 443))
PY
  then
    rm -rf "$tmp_dir"
    die "Cloudflare не завершил регистрацию WARP MASQUE. Текущая конфигурация не изменена."
  fi
  rm -rf "$tmp_dir"
}
