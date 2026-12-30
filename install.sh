#!/usr/bin/env bash
# One-line installer bootstrap for clean Ubuntu 24.04.
# Xray VLESS REALITY TCP Vision -> Cloudflare WARP Free MASQUE -> Germany REALITY.
#
# Downloads the pinned release payload over HTTPS, verifies its SHA-256 and
# runs the interactive installer (prompts read from /dev/tty, so piping this
# script through `bash` is safe).
set -Eeuo pipefail
umask 077

readonly RELEASE_TAG="v1.1.1"
readonly PAYLOAD_ASSET="xray-reality-installer-${RELEASE_TAG}.tar.gz"
readonly PAYLOAD_URL="https://github.com/GM-WEB-140200/XRAY-VLESS-REALITY-TCP-VISION/releases/download/${RELEASE_TAG}/${PAYLOAD_ASSET}"
readonly PAYLOAD_SHA256="763fa6904f571f10320f2b1614923921d13b55a78c0469e983da7a1a12d19a49"

die() { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }

[[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Запусти установщик через sudo: curl -fsSL ... | sudo bash"
[[ "$PAYLOAD_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "В загрузчике не закреплён SHA-256 payload. Используй опубликованный install.sh из релиза ${RELEASE_TAG}."

for cmd in curl sha256sum tar mktemp awk; do
  command -v "$cmd" >/dev/null 2>&1 || die "Не найдена обязательная утилита: $cmd."
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/xray-installer.XXXXXX")"
cleanup() { rm -rf -- "$WORK"; }
trap cleanup EXIT

ARCHIVE="$WORK/$PAYLOAD_ASSET"
printf '[+] Скачиваю проверенный payload %s (%s)\n' "$RELEASE_TAG" "$PAYLOAD_ASSET"
if ! curl --fail --location --silent --show-error --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 4 --retry-delay 2 --connect-timeout 20 --max-time 300 \
    -o "$ARCHIVE" "$PAYLOAD_URL"; then
  die "Не удалось скачать payload установщика: $PAYLOAD_URL"
fi

ACTUAL_SHA256="$(sha256sum "$ARCHIVE" | awk '{print $1}')"
if [[ "$ACTUAL_SHA256" != "$PAYLOAD_SHA256" ]]; then
  die "SHA-256 payload не совпал с закреплённым в install.sh. Установка остановлена."
fi
printf '[+] SHA-256 payload подтверждён\n'

mkdir -p "$WORK/payload"
if ! tar -xzf "$ARCHIVE" -C "$WORK/payload" --no-same-owner --no-same-permissions; then
  die "Не удалось распаковать payload установщика."
fi
PAYLOAD_ROOT="$WORK/payload/xray-reality-installer"
[[ -f "$PAYLOAD_ROOT/installer/main.sh" && -f "$PAYLOAD_ROOT/lib/deployment.py" ]] \
  || die "Payload установщика повреждён: отсутствуют основные файлы."

export XRAY_INSTALLER_VERSION="$RELEASE_TAG"
bash "$PAYLOAD_ROOT/installer/main.sh" "$@"
