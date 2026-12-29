#!/usr/bin/env bash
# Regression tests for the RU WARP -> Germany cascade transport.
# The old WireGuard-only validator rejected a MASQUE WARP outbound even though
# Xray 26.12 supports MASQUE and WireGuard/UDP is filtered on the target VPS.
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
XRAY_BIN="${XRAY_BIN:-/usr/local/bin/xray}"
VALIDATOR="$ROOT/cascade/warp-outbound.jq"
FIXTURE="$ROOT/tests/warp-cascade-config.json"
MENU="$ROOT/warp/warp-menu.sh"
WARP_LIB="$ROOT/warp/warp-lib.sh"
COMMON_LIB="$ROOT/lib/common.sh"
INSTALLER="$ROOT/installer/main.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

[[ -x "$XRAY_BIN" ]] || fail "Xray binary is not executable: $XRAY_BIN"
[[ -r "$VALIDATOR" ]] || fail "Missing WARP validator: $VALIDATOR"

jq -e '.outbounds[] | select(.tag == "warp-out" and .protocol == "masque")' "$FIXTURE" >/dev/null \
  || fail "CI fixture must use the MASQUE WARP outbound"

# Generate synthetic P-256 keys at test runtime (no private key material is
# stored in the repository) and inject them into a temporary MASQUE fixture.
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$TMP/private.pem" >/dev/null 2>&1 \
  || fail "openssl failed to generate a synthetic P-256 key"
openssl pkey -in "$TMP/private.pem" -pubout -out "$TMP/public.pem" >/dev/null 2>&1 \
  || fail "openssl failed to derive a synthetic P-256 public key"
jq --rawfile private "$TMP/private.pem" --rawfile public "$TMP/public.pem" '
  (.outbounds[] | select(.tag == "warp-out") | .streamSettings.masqueSettings.warp) |=
    (.privateKey = $private | .publicKey = $public)
' "$FIXTURE" > "$TMP/masque.json"

jq -e --arg tag warp-out -f "$VALIDATOR" "$TMP/masque.json" >/dev/null \
  || fail "validator rejected valid MASQUE WARP outbound"

jq '
  .outbounds |= map(
    if .tag == "warp-out" then
      {
        tag: "warp-out",
        protocol: "wireguard",
        settings: {
          secretKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
          address: ["172.16.0.2/32"],
          peers: [{
            publicKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            endpoint: "engage.cloudflareclient.com:2408",
            allowedIPs: ["0.0.0.0/0", "::/0"],
            keepAlive: 25
          }],
          mtu: 1280,
          reserved: [0, 0, 0],
          remoteDNS: ["1.1.1.1"],
          noKernelTun: true
        },
        streamSettings: {sockopt: {domainStrategy: "ForceIPv4"}}
      }
    else . end
  )
' "$FIXTURE" > "$TMP/wireguard.json"
jq -e --arg tag warp-out -f "$VALIDATOR" "$TMP/wireguard.json" >/dev/null \
  || fail "validator rejected valid legacy WireGuard outbound"

jq '(.outbounds[] | select(.tag == "warp-out") | .streamSettings.masqueSettings.warp) |= del(.privateKey)' \
  "$TMP/masque.json" > "$TMP/invalid-masque.json"
if jq -e --arg tag warp-out -f "$VALIDATOR" "$TMP/invalid-masque.json" >/dev/null; then
  fail "validator accepted MASQUE outbound without a private key"
fi

jq '(.outbounds[] | select(.tag == "warp-out") | .streamSettings.tlsSettings.allowInsecure) = true' \
  "$TMP/masque.json" > "$TMP/insecure-masque.json"
if jq -e --arg tag warp-out -f "$VALIDATOR" "$TMP/insecure-masque.json" >/dev/null; then
  fail "validator accepted MASQUE outbound with disabled TLS verification"
fi

jq '(.outbounds[] | select(.tag == "warp-out") | .settings.noKernelTun) = false' \
  "$TMP/wireguard.json" > "$TMP/invalid-wireguard.json"
if jq -e --arg tag warp-out -f "$VALIDATOR" "$TMP/invalid-wireguard.json" >/dev/null; then
  fail "validator accepted WireGuard outbound with a kernel TUN"
fi

"$XRAY_BIN" run -test -config "$TMP/masque.json" >/dev/null \
  || fail "xray run -test rejected MASQUE fixture"
"$XRAY_BIN" run -test -config "$TMP/wireguard.json" >/dev/null \
  || fail "xray run -test rejected legacy WireGuard fixture"

grep -q 'api\.devices\.cloudflare\.com/v0a4471' "$COMMON_LIB" \
  || fail "common lib must define the reachable Cloudflare API host/version"
grep -q 'WARP_API_BASE' "$WARP_LIB" \
  || fail "warp-lib must use the shared Cloudflare API base"
grep -q 'secp256r1' "$WARP_LIB" || fail "warp-lib must enroll a secp256r1 MASQUE key"
grep -q '"tunnel_type": "masque"' "$WARP_LIB" \
  || fail "warp-lib must request tunnel_type=masque"
if grep -Eq 'WARP_WG_BIN|warp-cli|warp-svc' "$WARP_LIB" "$MENU"; then
  fail "WARP implementation must not depend on official WARP daemon or legacy warp-wg binary"
fi
grep -q 'register_warp_masque_device' "$MENU" \
  || fail "warp-menu must use the shared MASQUE registration library"
if grep -Eq '"protocol"[[:space:]]*:[[:space:]]*"wireguard"' "$INSTALLER"; then
  fail "installer must not default to WireGuard"
fi

printf 'PASS: WARP MASQUE and legacy WireGuard validation/config regression checks\n'
