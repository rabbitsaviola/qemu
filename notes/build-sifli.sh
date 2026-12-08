#!/bin/bash
# Build sifli-qemu. Safe to run repeatedly.
#
# Only works on the WSL Linux checkout — it has LF and real symlinks, so no
# crlf / symlink conversion steps are needed (the Windows tree cannot build;
# reasons in build-and-verify.md).
#
# Usage:
#   bash notes/build-sifli.sh
#
# Environment overrides:
#   SIFLI_QEMU_SRC    defaults to the parent of this script's directory
#   SIFLI_QEMU_BUILD  defaults to $HOME/build-sifli
#   SIFLI_VERSION     fork version in --version (defaults to the SIFLI_VERSION
#                     file at the repository root)
set -e

export EMSDK_QUIET=1
export PATH="$HOME/.venvs/qemu/bin:$PATH"

SRC=${SIFLI_QEMU_SRC:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
BUILD=${SIFLI_QEMU_BUILD:-$HOME/build-sifli}
SIFLI_VERSION=${SIFLI_VERSION:-$(cat "$SRC/SIFLI_VERSION")}
# Matches build-dist.sh: the value is embedded in a C string, so strip
# whitespace and reject a blank.
SIFLI_VERSION="$(printf '%s' "$SIFLI_VERSION" | tr -d '[:space:]')"
if [ -z "$SIFLI_VERSION" ]; then
    echo "ERROR: SIFLI_VERSION is empty" >&2
    exit 1
fi

echo "=== source: $SRC"
echo "=== build:  $BUILD"

echo "=== 1. prepare wrap subprojects ==="
# meson downloading wraps itself is unreliable in this environment (an
# incomplete directory left behind makes it keep reporting "Subproject exists
# but has no meson.build file"), so clone by hand at the revision pinned in the
# .wrap and overlay packagefiles (that is where berkeley-softfloat-3's
# meson.build comes from).
cd "$SRC"
for wrap in "$SRC"/subprojects/*.wrap; do
    name=$(basename "$wrap" .wrap)
    url=$(grep -m1 '^url' "$wrap" 2>/dev/null | tr -d '\r' \
          | sed 's/.*=[[:space:]]*//; s/[[:space:]]*$//')
    rev=$(grep -m1 '^revision' "$wrap" 2>/dev/null | tr -d '\r' \
          | sed 's/.*=[[:space:]]*//; s/[[:space:]]*$//')
    [ -n "$url" ] || continue

    dest="$SRC/subprojects/$name"
    if [ -f "$dest/meson.build" ] || [ -f "$dest/setup.py" ]; then
        continue
    fi
    rm -rf "$dest"
    if ! git clone --quiet "$url" "$dest" 2>/dev/null; then
        echo "  $name: clone failed, skipping"
        continue
    fi
    [ -n "$rev" ] && git -C "$dest" checkout --quiet "$rev" 2>/dev/null || true
    pf="$SRC/subprojects/packagefiles/$name"
    if [ -d "$pf" ]; then
        cp -a "$pf"/. "$dest"/
        echo "  $name @ ${rev:0:12} (+packagefiles)"
    else
        echo "  $name @ ${rev:0:12}"
    fi
done

# Do not reconfigure once configured — configure is slow, and day-to-day code
# changes only need ninja. To start over completely, rm -rf "$BUILD". A changed
# SIFLI_VERSION is not picked up by ninja; the build directory must be
# recreated so configure runs with the new value.
if [ -f "$BUILD/build.ninja" ]; then
    echo "=== 2. configure already exists, skipping ==="
else
    echo "=== 2. configure ==="
    mkdir -p "$BUILD"
    cd "$BUILD"
    # aarch64-softmmu must be built too: the machine must appear in both the arm
    # and aarch64 binaries.
    "$SRC/configure" \
      --target-list=arm-softmmu,aarch64-softmmu \
      --with-pkgversion="sifli-qemu-${SIFLI_VERSION}" \
      --disable-docs \
      --disable-tools \
      --disable-guest-agent \
      --disable-werror \
      --disable-gtk \
      --enable-sdl \
      --disable-vnc \
      --disable-curses \
      --disable-opengl \
      --disable-libssh \
      --disable-tpm \
      --disable-install-blobs
fi

echo "=== 3. ninja ==="
cd "$BUILD"
# WSL gets only ~11GiB, and the default one job per core (12) is killed by the
# OOM reaper; cap it at 6.
ninja -j6 qemu-system-arm qemu-system-aarch64

echo "=== build complete ==="
ls -la qemu-system-arm qemu-system-aarch64
