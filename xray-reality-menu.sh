#!/usr/bin/env bash
# Post-install management menu for the RU VLESS REALITY -> WARP MASQUE -> Germany chain.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

ensure_ready() {
  require_root
  [[ -x "$XRAY_BIN" && -s "$CONFIG" && -s "$STATE_FILE" ]] \
    || die "Установка не найдена. Запусти install.sh на чистом Ubuntu 24.04."
  command -v jq >/dev/null 2>&1 || die "Не найден jq."
  command -v python3 >/dev/null 2>&1 || die "Не найден python3."
  getent group xray >/dev/null 2>&1 || die "Не найдена группа xray."
}

show_status() {
  printf '\nВерсия Xray: %s\n' "$("$XRAY_BIN" version 2>/dev/null | awk 'NR==1 {print}')"
  printf 'systemd xray: active=%s enabled=%s\n' \
    "$(systemctl is-active "$XRAY_SERVICE" 2>/dev/null || true)" \
    "$(systemctl is-enabled "$XRAY_SERVICE" 2>/dev/null || true)"
  printf '\nTCP/443:\n'
  ss -ltnpH 2>/dev/null | awk '$4 ~ /:443$/ {print "  " $4 " " $6}' || true
  if python3 "$DEPLOYMENT_PY" validate --config "$CONFIG" --state "$STATE_FILE" >/dev/null 2>&1; then
    printf '\nFail-closed конфигурация: PASS\n'
  else
    printf '\nFail-closed конфигурация: FAIL (запусти безопасный диагностический отчёт)\n'
  fi
  jq -r '
    "Endpoint: \(.endpoint)",
    "REALITY target: \(.target), SNI: \(.server_name)",
    "Fallback limit: \(.fallback_limited)",
    "Клиенты (\(.clients | length)): \([.clients[].name] | join(", "))"
  ' "$STATE_FILE"
}

add_client() {
  local name fp uuid sid spider_x candidate_config candidate_state
  list_client_names
  tty_read name "Имя нового клиента (латиница, цифры, . _ -): "
  valid_client_name "$name" || { warn "Недопустимое имя клиента."; return 1; }
  if jq -e --arg n "$name" '.clients[] | select(.name == $n)' "$STATE_FILE" >/dev/null; then
    warn "Клиент с таким именем уже существует."
    return 1
  fi
  fp="$(prompt_fingerprint)" || return 1
  uuid="$("$XRAY_BIN" uuid)"
  sid="$(openssl rand -hex 8)"
  spider_x="/$(openssl rand -hex 6)"

  candidate_config="$(new_temp_config)"
  candidate_state="$(new_temp_state)"
  jq --arg tag "$INBOUND_TAG" --arg name "$name" --arg uuid "$uuid" --arg sid "$sid" '
    (.inbounds[] | select(.tag == $tag) | .settings.clients) += [{id:$uuid,email:$name,flow:"xtls-rprx-vision"}]
    | (.inbounds[] | select(.tag == $tag) | .streamSettings.realitySettings.shortIds) += [$sid]
  ' "$CONFIG" > "$candidate_config"
  jq --arg name "$name" --arg uuid "$uuid" --arg sid "$sid" --arg spider_x "$spider_x" --arg fingerprint "$fp" \
    '.clients += [{name:$name,uuid:$uuid,short_id:$sid,spider_x:$spider_x,fingerprint:$fingerprint}]' \
    "$STATE_FILE" > "$candidate_state"

  apply_config_and_state "$candidate_config" "$candidate_state"
  info "Клиент '$name' добавлен. Ссылку и QR смотри в пункте 6."
}

delete_client() {
  local name count candidate_config candidate_state
  list_client_names
  tty_read name "Имя клиента для удаления (0 — отмена): "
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
  info "Клиент '$name' удалён."
}

show_one_client() {
  local name
  list_client_names
  tty_read name "Имя клиента: "
  show_client "$name" || true
}

run_warp_status() {
  bash "$SCRIPT_DIR/warp/warp-menu.sh" --status
}

run_warp_menu() {
  bash "$SCRIPT_DIR/warp/warp-menu.sh" || warn "Меню WARP завершилось с ошибкой."
}

run_check_cascade() {
  bash "$SCRIPT_DIR/health/check-cascade.sh" --all || warn "Проверка каскада не пройдена. Смотри безопасный отчёт."
}

run_diagnostics() {
  bash "$SCRIPT_DIR/health/safe-report.sh"
}

run_cascade_setup() {
  bash "$SCRIPT_DIR/cascade/cascade-setup.sh" || warn "Замена upstream не применена."
}

run_geo_update() {
  bash "$SCRIPT_DIR/cascade/renew-geo.sh" || warn "Обновление geo-файлов завершилось с ошибкой."
}

restart_xray() {
  systemctl restart "$XRAY_SERVICE" && systemctl is-active --quiet "$XRAY_SERVICE" \
    && info "Xray перезапущен." || { warn "Xray не запустился."; return 1; }
}

menu_loop() {
  local choice
  while true; do
    printf '\n========== Xray VLESS REALITY + WARP MASQUE + Germany ==========\n'
    printf 'Endpoint: %s | REALITY SNI: %s | клиентов: %s\n' \
      "$(jq -r '.endpoint' "$STATE_FILE")" "$(jq -r '.server_name' "$STATE_FILE")" \
      "$(jq '.clients | length' "$STATE_FILE")"
    cat <<'MENU'
1) Показать статус сервера
2) Показать состояние MASQUE
3) Проверить каскад (WARP / Германия / основной VLESS)
4) Добавить клиента
5) Удалить клиента
6) Показать VLESS-ссылку и QR одного клиента
7) Перезапустить Xray
8) Безопасный диагностический отчёт
9) Заменить немецкий upstream (через текущий WARP)
10) Управление WARP MASQUE (статус / перерегистрация)
11) Обновить RU geo-файлы
0) Выход
MENU
    IFS= read -r -p "Выбери пункт: " choice </dev/tty || { printf '\n'; exit 0; }
    case "$choice" in
      1) show_status ;;
      2) run_warp_status ;;
      3) run_check_cascade ;;
      4) add_client || true ;;
      5) delete_client || true ;;
      6) show_one_client || true ;;
      7) restart_xray || true ;;
      8) run_diagnostics ;;
      9) run_cascade_setup ;;
      10) run_warp_menu ;;
      11) run_geo_update ;;
      0) exit 0 ;;
      *) warn "Неизвестный пункт меню." ;;
    esac
  done
}

main() {
  ensure_ready
  menu_loop
}

main "$@"
