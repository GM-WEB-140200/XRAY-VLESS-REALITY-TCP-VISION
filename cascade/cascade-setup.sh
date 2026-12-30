#!/usr/bin/env bash
# Replace the German VLESS REALITY upstream through the existing WARP outbound.
# The link is read hidden from /dev/tty or stdin is not used; fail-closed routing
# is enforced (cascade-admin always has dialerProxy=warp-out).
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"
# shellcheck source=cascade-lib.sh
. "$SCRIPT_DIR/cascade-lib.sh"

main() {
  require_root
  [[ -x "$XRAY_BIN" && -s "$CONFIG" ]] || die "Не найдены Xray или config.json."
  [[ -r "$WARP_VALIDATOR_JQ" ]] || die "Не найден валидатор WARP: $WARP_VALIDATOR_JQ"
  [[ -s "$STATE_FILE" ]] || die "Не найден state.json."
  command -v jq >/dev/null 2>&1 || die "Не найден jq."
  command -v python3 >/dev/null 2>&1 || die "Не найден python3."
  getent group xray >/dev/null 2>&1 || die "Не найдена группа xray."

  jq -e --arg tag "$WARP_TAG" -f "$WARP_VALIDATOR_JQ" "$CONFIG" >/dev/null \
    || die "WARP outbound '$WARP_TAG' не настроен или не прошёл проверку."

  local link="" confirm="" upstream_json
  CASCADE_WORK="$(mktemp -d)"
  trap 'rm -rf -- "$CASCADE_WORK"' EXIT
  upstream_json="$CASCADE_WORK/upstream.json"

  printf '\nЗамена немецкого upstream. Прямой RU → Германия fallback запрещён: трафик пойдёт только через WARP → Германия.\n'
  tty_read_secret link "Вставь немецкую VLESS + REALITY + TCP + Vision ссылку (ввод скрыт): "
  [[ "$link" == vless://* ]] || die "Ожидается ссылка vless://."
  if ! printf '%s' "$link" | cascade_parse_upstream_file "$upstream_json"; then
    unset link
    die "Не удалось разобрать VLESS-ссылку."
  fi
  unset link

  printf '\nПараметры upstream (без секретов):\n'
  jq -r '"  address: \(.address):\(.port)\n  transport: tcp + reality + vision\n  SNI: \(.serverName)\n  fingerprint: \(.fingerprint)"' "$upstream_json"
  tty_read confirm "Применить новый upstream? [y/N] "
  [[ "$confirm" =~ ^[YyДд]$ ]] || { info "Отменено."; return 0; }

  cascade_apply_upstream_file "$upstream_json"
  printf '\nUpstream обновлён: cascade-admin → dialerProxy warp-out → %s.\n' \
    "$(jq -r '"\(.address):\(.port)"' "$upstream_json")"
  printf 'RU direct, ads block, остальной TCP/UDP → cascade-admin; fallback отсутствует.\n'
}

main "$@"
