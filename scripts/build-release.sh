#!/usr/bin/env bash
# Builds the deterministic release payload archive embedded/verified by install.sh.
# Usage: scripts/build-release.sh [version-without-v] [output-dir]
# The archive intentionally does NOT contain install.sh (avoiding a hash cycle):
# install.sh carries the pinned SHA-256 of this archive.
#
# Python's tarfile/gzip is used instead of GNU tar so member order, modes,
# timestamps and gzip headers are explicit and the same on Linux and Git Bash.
set -Eeuo pipefail
umask 022
export LC_ALL=C

ROOT="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
VERSION="${1:-1.1.0}"
OUT_DIR="${2:-$ROOT/dist}"
NAME="xray-reality-installer"
ASSET="xray-reality-installer-v${VERSION}.tar.gz"
PYTHON_BIN="${PYTHON_BIN:-python3}"

command -v "$PYTHON_BIN" >/dev/null 2>&1 || { echo "missing required tool: $PYTHON_BIN" >&2; exit 1; }
command -v sha256sum >/dev/null 2>&1 || { echo "missing required tool: sha256sum" >&2; exit 1; }

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd -- "$OUT_DIR" && pwd)"
OUT_FILE="$OUT_DIR/$ASSET"

"$PYTHON_BIN" - "$ROOT" "$OUT_FILE" "$NAME" <<'PY'
import gzip
import io
import os
import sys
import tarfile
from pathlib import Path

root = Path(sys.argv[1])
out_file = Path(sys.argv[2])
name = sys.argv[3]
mtime = 1767225600  # 2026-01-01T00:00:00Z

# Explicit order and modes; install.sh is intentionally absent from the payload.
files = [
    ("LICENSE", 0o644),
    ("README.md", 0o644),
    ("cascade/cascade-lib.sh", 0o644),
    ("cascade/cascade-setup.sh", 0o755),
    ("cascade/renew-geo.sh", 0o755),
    ("cascade/warp-outbound.jq", 0o644),
    ("health/check-cascade.sh", 0o755),
    ("health/safe-report.sh", 0o755),
    ("installer/main.sh", 0o755),
    ("lib/common.sh", 0o644),
    ("lib/deployment.py", 0o644),
    ("systemd/xray.service", 0o644),
    ("uninstall.sh", 0o755),
    ("warp/warp-lib.sh", 0o644),
    ("warp/warp-menu.sh", 0o755),
    ("xray-reality-menu.sh", 0o755),
]

def info_for(rel, mode, is_dir=False):
    info = tarfile.TarInfo(name + ("/" + rel if rel else ""))
    info.type = tarfile.DIRTYPE if is_dir else tarfile.REGTYPE
    info.mode = mode
    info.mtime = mtime
    info.uid = 0
    info.gid = 0
    info.uname = ""
    info.gname = ""
    return info

buffer = io.BytesIO()
with tarfile.open(fileobj=buffer, mode="w", format=tarfile.GNU_FORMAT) as archive:
    archive.addfile(info_for("", 0o755, is_dir=True))
    dirs = set()
    for rel, mode in files:
        source = root / rel
        if source.is_symlink() or not source.is_file():
            raise SystemExit(f"missing or non-regular payload file: {rel}")
        parent = Path(rel).parent
        parts = parent.parts
        for index in range(len(parts)):
            directory = "/".join(parts[: index + 1])
            if directory and directory != "." and directory not in dirs:
                archive.addfile(info_for(directory, 0o755, is_dir=True))
                dirs.add(directory)
        data = source.read_bytes()
        info = info_for(rel, mode)
        info.size = len(data)
        archive.addfile(info, io.BytesIO(data))

out_file.parent.mkdir(parents=True, exist_ok=True)
tmp_file = out_file.with_name(out_file.name + f".tmp.{os.getpid()}")
with open(tmp_file, "wb") as raw:
    with gzip.GzipFile(filename="", mode="wb", compresslevel=9, fileobj=raw, mtime=0) as gz:
        gz.write(buffer.getvalue())
os.replace(tmp_file, out_file)
PY

sha="$(sha256sum "$OUT_FILE" | awk '{print $1}')"
printf 'asset: %s\n' "$OUT_FILE"
printf 'sha256: %s\n' "$sha"
printf 'install.sh PAYLOAD_SHA256=%s\n' "$sha"
