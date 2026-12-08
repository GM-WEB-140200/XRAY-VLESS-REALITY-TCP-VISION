#!/usr/bin/env bash
# Safely refresh geoip.dat/geosite.dat used by cascade routing.
set -Eeuo pipefail

readonly CONFIG="/usr/local/etc/xray/config.json"
readonly XRAY_BIN="/usr/local/bin/xray"
readonly GEO_DIR="/usr/local/share/xray"
readonly BACKUP_DIR="/usr/local/etc/xray/backups"
readonly GEOIP_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/geoip.dat"
readonly GEOSITE_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/geosite.dat"

die() { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }
info() { printf '\n[+] %s\n' "$*"; }
[[ "$EUID" -eq 0 ]] || die "Запусти пункт меню через sudo."
[[ -x "$XRAY_BIN" && -s "$CONFIG" ]] || die "Не найдены Xray или config.json."
command -v curl >/dev/null 2>&1 || die "Не найден curl."
getent group xray >/dev/null 2>&1 || die "Не найдена группа xray."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
install -d -o root -g xray -m 0755 "$GEO_DIR"
install -d -o root -g xray -m 0700 "$BACKUP_DIR"

for file in geoip.dat geosite.dat; do
  case "$file" in
    geoip.dat) url="$GEOIP_URL" ;;
    geosite.dat) url="$GEOSITE_URL" ;;
  esac
  info "Скачиваю $file"
  curl --fail --location --show-error --retry 3 --retry-all-errors \
    --connect-timeout 20 --max-time 300 --output "$work/$file" "$url" \
    || die "Не удалось скачать $file."
  [[ -s "$work/$file" ]] || die "Скачан пустой файл $file."
done

stamp="$(date -u +%Y%m%dT%H%M%SZ).$$"
backup_geoip="$BACKUP_DIR/geoip.dat.update.$stamp"
backup_geosite="$BACKUP_DIR/geosite.dat.update.$stamp"
[[ ! -s "$GEO_DIR/geoip.dat" ]] || cp -a "$GEO_DIR/geoip.dat" "$backup_geoip"
[[ ! -s "$GEO_DIR/geosite.dat" ]] || cp -a "$GEO_DIR/geosite.dat" "$backup_geosite"

restore_file() {
  local name="$1" backup="$2"
  if [[ -s "$backup" ]]; then
    install -o root -g xray -m 0644 "$backup" "$GEO_DIR/$name"
  else
    rm -f "$GEO_DIR/$name"
  fi
}

install -o root -g xray -m 0644 "$work/geoip.dat" "$GEO_DIR/geoip.dat.new"
install -o root -g xray -m 0644 "$work/geosite.dat" "$GEO_DIR/geosite.dat.new"
if ! mv -f "$GEO_DIR/geoip.dat.new" "$GEO_DIR/geoip.dat"; then
  rm -f "$GEO_DIR/geoip.dat.new" "$GEO_DIR/geosite.dat.new"
  die "Не удалось применить geoip.dat; действующие файлы не изменены."
fi
if ! mv -f "$GEO_DIR/geosite.dat.new" "$GEO_DIR/geosite.dat"; then
  restore_file geoip.dat "$backup_geoip"
  restore_file geosite.dat "$backup_geosite"
  rm -f "$GEO_DIR/geosite.dat.new"
  die "Не удалось применить geosite.dat; прежние файлы восстановлены."
fi

if ! "$XRAY_BIN" run -test -config "$CONFIG"; then
  restore_file geoip.dat "$backup_geoip"
  restore_file geosite.dat "$backup_geosite"
  die "Проверка конфига не пройдена. Прежние geo-файлы восстановлены."
fi
if ! systemctl restart xray || ! systemctl is-active --quiet xray; then
  restore_file geoip.dat "$backup_geoip"
  restore_file geosite.dat "$backup_geosite"
  systemctl restart xray || true
  die "Xray не запустился. Прежние geo-файлы восстановлены."
fi

printf '\nGeo-файлы обновлены.\nРезервные копии:\n  %s\n  %s\n' "$backup_geoip" "$backup_geosite"
