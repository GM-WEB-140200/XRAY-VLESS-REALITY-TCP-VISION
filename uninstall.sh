#!/usr/bin/env bash
# Removes only files created by this project. Does not touch SSH, UFW or other
# services. Requires explicit confirmation unless --yes is passed.
set -Eeuo pipefail
umask 077

CONFIG_DIR="/usr/local/etc/xray"
XRAY_BIN="/usr/local/bin/xray"
GEO_DIR="/usr/local/share/xray"
STATE_DIR="/etc/xray-reality-menu"
MODULE_DIR="/usr/local/lib/xray-reality"
LAUNCHER="/usr/local/bin/xray-reality"
SERVICE_FILE="/etc/systemd/system/xray.service"
SERVICE_NAME="xray"

die() { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }
info() { printf '\n[+] %s\n' "$*"; }

YES=0
case "${1:-}" in
  --yes) YES=1 ;;
  "" ) ;;
  -h|--help)
    printf 'Usage: %s [--yes]\n' "$0"
    exit 0
    ;;
  *) die "Неизвестный параметр: $1" ;;
esac

[[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Запусти uninstall.sh через sudo."
[[ -e "$CONFIG_DIR" || -e "$XRAY_BIN" || -e "$MODULE_DIR" || -e "$STATE_DIR" ]] \
  || die "Установка xray-reality не найдена."

if ((YES == 0)); then
  [[ -r /dev/tty ]] || die "Для подтверждения нужен терминал (/dev/tty) или параметр --yes."
  printf '\nБудут удалены:\n'
  printf '  - systemd-сервис %s (остановлен и отключён)\n' "$SERVICE_NAME"
  printf '  - %s, %s, %s\n' "$CONFIG_DIR" "$GEO_DIR" "$XRAY_BIN"
  printf '  - %s (состояние, WARP-регистрация, резервные копии)\n' "$STATE_DIR"
  printf '  - %s, %s, %s\n' "$MODULE_DIR" "$LAUNCHER" "$SERVICE_FILE"
  printf 'SSH, UFW и чужие сервисы не затрагиваются. Правило UFW для 443/tcp при необходимости удали вручную.\n'
  read -r -p "Удалить установленный xray-reality? [y/N] " answer </dev/tty || die "Ввод отменён."
  case "$answer" in
    Y|y|Д|д) ;;
    *) info "Удаление отменено."; exit 0 ;;
  esac
fi

if command -v systemctl >/dev/null 2>&1; then
  systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
fi

rm -f -- "$SERVICE_FILE" "$XRAY_BIN" "$LAUNCHER"
rm -rf -- "$CONFIG_DIR" "$GEO_DIR" "$STATE_DIR" "$MODULE_DIR"

if command -v systemctl >/dev/null 2>&1; then
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl reset-failed "$SERVICE_NAME" >/dev/null 2>&1 || true
fi

info "xray-reality удалён. SSH, UFW и системные пакеты не изменялись."
printf 'Системный пользователь/группа xray (если создавались) оставлены для безопасности; при желании удали вручную.\n'
