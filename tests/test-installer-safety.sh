#!/usr/bin/env bash
# Static safety checks for the one-command installer and management modules.
# These checks run in CI without touching the network or a real server.
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_contains() {
  local pattern="$1" file="$2" message="$3"
  grep -Eq -- "$pattern" "$file" || fail "$message ($file)"
}
assert_not_contains() {
  local pattern="$1" file="$2" message="$3"
  if grep -Eq -- "$pattern" "$file"; then
    fail "$message ($file)"
  fi
}

# --- Required project files -------------------------------------------------
required_files=(
  install.sh
  installer/main.sh
  uninstall.sh
  xray-reality-menu.sh
  lib/common.sh
  lib/deployment.py
  warp/warp-lib.sh
  warp/warp-menu.sh
  cascade/cascade-lib.sh
  cascade/cascade-setup.sh
  cascade/renew-geo.sh
  cascade/warp-outbound.jq
  health/check-cascade.sh
  health/safe-report.sh
  systemd/xray.service
  README.md
  LICENSE
)
for file in "${required_files[@]}"; do
  [[ -f "$ROOT/$file" ]] || fail "missing required project file: $file"
done

runtime_files=(
  install.sh
  installer/main.sh
  uninstall.sh
  xray-reality-menu.sh
  lib/common.sh
  lib/deployment.py
  warp/warp-lib.sh
  warp/warp-menu.sh
  cascade/cascade-lib.sh
  cascade/cascade-setup.sh
  cascade/renew-geo.sh
  cascade/warp-outbound.jq
  health/check-cascade.sh
  health/safe-report.sh
  systemd/xray.service
)

# --- Pinned bootstrap, no floating main branch ------------------------------
assert_contains '^readonly RELEASE_TAG="v[0-9]+\.[0-9]+\.[0-9]+"$' "$ROOT/install.sh" "install.sh must pin a release tag"
assert_contains '^readonly PAYLOAD_SHA256="[0-9a-f]{64}"$' "$ROOT/install.sh" "install.sh must pin a 64-hex payload SHA-256"
assert_contains 'releases/download/\$\{RELEASE_TAG\}/\$\{PAYLOAD_ASSET\}' "$ROOT/install.sh" "install.sh must download payload from the pinned release"
if grep -Eq 'raw\.githubusercontent\.com/[^/]+/[^/]+/main/' "$ROOT/install.sh" "$ROOT/installer/main.sh"; then
  fail "installer must not reference floating main branch"
fi
assert_contains 'sha256sum "\$ARCHIVE"' "$ROOT/install.sh" "install.sh must verify payload SHA-256"
assert_contains 'ACTUAL_SHA256.*!=.*PAYLOAD_SHA256' "$ROOT/install.sh" "install.sh must abort on SHA-256 mismatch"
assert_contains '^readonly GEO_COMMIT="[0-9a-f]{40}"$' "$ROOT/installer/main.sh" "installer must pin geo assets to a commit"
assert_contains '^readonly GEOIP_SHA256="[0-9a-f]{64}"$' "$ROOT/installer/main.sh" "installer must pin geoip.dat SHA-256"
assert_contains '^readonly GEOSITE_SHA256="[0-9a-f]{64}"$' "$ROOT/installer/main.sh" "installer must pin geosite.dat SHA-256"
assert_contains 'SHA-256 geoip\.dat не совпал' "$ROOT/installer/main.sh" "installer must abort on geoip.dat hash mismatch"
assert_contains 'SHA-256 geosite\.dat не совпал' "$ROOT/installer/main.sh" "installer must abort on geosite.dat hash mismatch"

# --- Installer modules load and --help works without touching the host ------
if ! bash "$ROOT/installer/main.sh" --help >/dev/null 2>&1; then
  fail "installer/main.sh must load its modules and print --help without errors"
fi

# --- Preflight before modifications -----------------------------------------
main_file="$ROOT/installer/main.sh"
line_of() { grep -n -m1 -E -- "$1" "$2" | cut -d: -f1; }
preflight_line="$(line_of '^  preflight_clean_server$' "$main_file")"
packages_line="$(line_of '^  ensure_packages$' "$main_file")"
inputs_line="$(line_of '^  gather_inputs$' "$main_file")"
install_line="$(line_of '^  install_xray_pinned$' "$main_file")"
[[ -n "$preflight_line" && -n "$packages_line" && -n "$inputs_line" && -n "$install_line" ]] \
  || fail "installer main() must call preflight, ensure_packages, gather_inputs and install_xray_pinned"
((preflight_line < packages_line && packages_line < inputs_line && inputs_line < install_line)) \
  || fail "preflight must run before package installation or any system changes"
assert_contains 'VERSION_ID.*24\.04' "$main_file" "preflight must require Ubuntu 24.04"
assert_contains 'port_443_in_use' "$main_file" "preflight must check TCP/443"
assert_contains 'x-ui\|marzban\|hiddify\|sing-box\|v2ray' "$main_file" "preflight must detect existing VPN panels"
assert_contains 'sshd -T|SSH_CONNECTION' "$main_file" "preflight must preserve/record SSH port"
assert_contains 'ufw allow "\$\{port\}/tcp"' "$main_file" "UFW setup must preserve SSH ports"
assert_contains '/dev/tcp/162\.159\.198\.2/443' "$main_file" "preflight must test raw TCP reachability of the MASQUE endpoint"
assert_not_contains 'curl[^#]*--resolve[^#]*162\.159\.198\.2' "$main_file" "preflight must not verify HTTPS against the non-public MASQUE endpoint certificate"
assert_contains 'ufw allow 443/tcp' "$main_file" "UFW setup must allow TCP/443"
assert_contains 'ssh.*не закрывай|SSH.*не закрывай|SSH-доступ не закрывай' "$main_file" "installer must warn about provider firewall/SSH"
if grep -Eq 'ufw (delete|reset|disable)|rm -rf /etc/ssh|systemctl (stop|disable) ssh' "$main_file"; then
  fail "installer must never delete firewall/SSH configuration"
fi

# --- Interactive prompts use /dev/tty ---------------------------------------
assert_contains 'read -r .*</dev/tty' "$main_file" "installer prompts must read from /dev/tty"
assert_contains 'IFS= read -r -s -p "Вставь немецкую VLESS' "$main_file" "German VLESS link must be read hidden from /dev/tty"
assert_contains 'tty_read' "$ROOT/lib/common.sh" "management prompts must use /dev/tty helper"
assert_contains 'tty_read' "$ROOT/warp/warp-menu.sh" "WARP menu prompts must use /dev/tty helper"

# --- No insecure TLS / official WARP daemon / kernel TUN default ------------
for file in "${runtime_files[@]}"; do
  if grep -Eq 'curl[^#]*(-k|--insecure)' "$ROOT/$file"; then
    fail "curl TLS verification must not be disabled in $file"
  fi
  if grep -Eq 'curl[^#]*http://' "$ROOT/$file"; then
    fail "installer/runtime must not fetch over plain HTTP in $file"
  fi
done
for file in install.sh uninstall.sh xray-reality-menu.sh lib/common.sh lib/deployment.py \
    warp/warp-lib.sh warp/warp-menu.sh cascade/cascade-lib.sh cascade/cascade-setup.sh \
    cascade/renew-geo.sh cascade/warp-outbound.jq health/check-cascade.sh health/safe-report.sh \
    systemd/xray.service; do
  if grep -Eq 'warp-cli|warp-svc|cloudflare-warp' "$ROOT/$file"; then
    fail "official Cloudflare WARP daemon must not be used in $file"
  fi
done
if grep -Eq 'systemctl[^#]*(enable|start|restart)[^#]*warp-svc|apt-get[^#]*warp' "$ROOT/installer/main.sh"; then
  fail "installer must not install or start the official WARP daemon"
fi
assert_contains 'warp-cli.*warp-svc' "$ROOT/installer/main.sh" "preflight must detect an existing official WARP daemon"
assert_not_contains '"protocol"[[:space:]]*:[[:space:]]*"wireguard"' "$ROOT/installer/main.sh" "installer must not configure WireGuard"
assert_not_contains 'settings\.secretKey|noKernelTun' "$ROOT/installer/main.sh" "installer must not generate a WireGuard fallback"
assert_not_contains 'noKernelTun[^=]*false' "$ROOT/warp/warp-menu.sh" "WireGuard fallback must stay userspace-only"
assert_contains '"tunnel_type": "masque"' "$ROOT/warp/warp-lib.sh" "WARP registration must request MASQUE"
assert_contains 'key_type.*secp256r1|"key_type": "secp256r1"' "$ROOT/warp/warp-lib.sh" "WARP enrollment must use P-256"
assert_contains 'api\.devices\.cloudflare\.com/v0a4471' "$ROOT/lib/common.sh" "WARP registration must use proven API"
assert_contains 'WARP_API_BASE' "$ROOT/warp/warp-lib.sh" "WARP registration library must use the proven API base"
assert_not_contains 'curl.*--resolve.*cloudflare.*-k' "$ROOT/installer/main.sh" "no insecure endpoint probe"
assert_contains 'remoteDNS' "$ROOT/lib/deployment.py" "MASQUE outbound must define remote DNS"
assert_contains '"alpn": \["h2"\]' "$ROOT/lib/deployment.py" "MASQUE outbound must use ALPN h2"
assert_contains 'dialerProxy' "$ROOT/lib/deployment.py" "cascade outbound must use dialerProxy"
assert_contains 'warp-out must use MASQUE' "$ROOT/lib/deployment.py" "deployment must validate MASQUE transport"
assert_contains 'final cascade rule must not be restricted' "$ROOT/lib/deployment.py" "validator must enforce catch-all cascade rule"
assert_contains 'routing rule .* forbidden outboundTag' "$ROOT/lib/deployment.py" "validator must reject direct warp-out routing"

# --- Secret permissions and systemd unit ------------------------------------
assert_contains 'install -o root -g xray -m 0640 "\$tmp_config" "\$CONFIG"' "$main_file" "config.json must be installed 0640 root:xray"
assert_contains 'install -o root -g root -m 0600 "\$tmp_state" "\$STATE_FILE"' "$main_file" "state.json must be installed 0600 root:root"
assert_contains 'install -d -o root -g root -m 0700 "\$STATE_DIR"' "$main_file" "STATE_DIR must be 0700 root:root"
assert_contains 'check_private_path "\$CONFIG" "640 root:xray"' "$main_file" "installer must verify config permissions"
assert_contains 'check_private_path "\$STATE_FILE" "600 root:root"' "$main_file" "installer must verify state permissions"
assert_contains 'check_private_path "\$WARP_MASQUE_REG_FILE" "600 root:root"' "$main_file" "installer must verify WARP registration permissions"
assert_contains 'install -d -o root -g root -m 0700 "\$WARP_MASQUE_DIR"' "$ROOT/warp/warp-lib.sh" "WARP registration dir must be 0700"
assert_contains 'os\.open\(temp_out.*0o600' "$ROOT/warp/warp-lib.sh" "WARP registration must be written 0600"
assert_contains 'verify_deployment' "$main_file" "installer must verify deployment before success"
assert_contains 'verify_network' "$main_file" "installer must verify real network before success"

unit="$ROOT/systemd/xray.service"
assert_contains '^User=xray$' "$unit" "systemd unit must run as xray user"
assert_contains '^Group=xray$' "$unit" "systemd unit must run as xray group"
assert_contains '^ExecStart=/usr/local/bin/xray run -config /usr/local/etc/xray/config\.json$' "$unit" "systemd ExecStart mismatch"
assert_contains '^Restart=on-failure$' "$unit" "systemd unit must restart on failure"
assert_contains '^NoNewPrivileges=yes$' "$unit" "systemd unit must set NoNewPrivileges"
assert_contains '^UMask=0077$' "$unit" "systemd unit must set restrictive umask"
assert_contains '^Environment="XRAY_LOCATION_ASSET=/usr/local/share/xray"$' "$unit" "systemd unit must point Xray at installed geo assets"
assert_contains 'XRAY_LOCATION_ASSET' "$ROOT/lib/common.sh" "shared library must export XRAY_LOCATION_ASSET for run -test"
assert_contains '^AmbientCapabilities=.*CAP_NET_BIND_SERVICE' "$unit" "systemd unit must bind port 443 as non-root"
assert_contains 'install -o root -g root -m 0644 "\$ROOT_DIR/systemd/xray\.service" /etc/systemd/system/xray\.service' "$main_file" "installer must install systemd unit"
assert_contains 'systemctl enable "\$XRAY_SERVICE"' "$main_file" "installer must enable xray service"
assert_contains 'systemctl is-active --quiet "\$XRAY_SERVICE"' "$main_file" "installer must verify xray service active"

# --- Management menu capabilities -------------------------------------------
menu="$ROOT/xray-reality-menu.sh"
for pattern in \
  'Показать статус сервера' \
  'Показать состояние MASQUE' \
  'Проверить каскад' \
  'Добавить клиента' \
  'Удалить клиента' \
  'Показать VLESS-ссылку и QR одного клиента' \
  'Перезапустить Xray' \
  'Безопасный диагностический отчёт'; do
  assert_contains "$pattern" "$menu" "management menu is missing item: $pattern"
done
assert_contains 'list_client_names' "$ROOT/lib/common.sh" "client listing helper missing"
assert_not_contains '\.uuid.*printf|printf.*\.uuid' "$ROOT/lib/common.sh" "client listing must not print UUIDs"
assert_contains 'show_client' "$menu" "menu must show one client link/QR on request"

# --- Health check and report must cover A/B/C and fail-closed routing -------
check="$ROOT/health/check-cascade.sh"
assert_contains 'WARP MASQUE only' "$check" "cascade check must verify WARP-only exit"
assert_contains 'German upstream via WARP' "$check" "cascade check must verify Germany via WARP exit"
assert_contains 'Main VLESS REALITY loopback' "$check" "cascade check must verify main VLESS loopback"
assert_contains 'EXPECTED_IPS' "$check" "cascade check must compare exit IP to German upstream"
report="$ROOT/health/safe-report.sh"
assert_contains 'Fail-closed проверка' "$report" "safe report must include fail-closed validation"
assert_contains 'Права на секреты' "$report" "safe report must check secret permissions"
assert_not_contains 'jq .*\.uuid|privateKey|public_key|"token"' "$report" "safe report must not print secrets"

# --- No embedded private keys or VLESS links in tracked project files -------
if grep -R -n -E -- '-----BEGIN [A-Z ]*PRIVATE KEY-----|vless://[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-' \
    "$ROOT" --exclude-dir=.git --exclude='test-installer-safety.sh' --exclude='test_deployment.py' >/dev/null 2>&1; then
  fail "repository contains an embedded private key or concrete vless:// link"
fi

printf 'PASS: installer safety, pinned bootstrap, fail-closed config, secret permissions, systemd and menu checks\n'
