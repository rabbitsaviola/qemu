#!/bin/bash
# Build qemu-system-arm from this tree and bundle a relocatable distribution
# under ./dist.
#
# Only the 32-bit target is built. The SF32LB52x is a Cortex-M33, an ARMv8-M
# part, so qemu-system-aarch64 has nothing to offer this project -- building it
# too would double the build and the download for a binary no one here can use.
#
# What each bundle carries:
#
#   Linux    nothing. The runtime libraries come from the distribution, which
#            also keeps them patched -- bundling would freeze versions, and it
#            would not remove the glibc floor anyway since glibc is never
#            bundled. It would only make the bundle look more portable than it
#            is. Install libglib2.0-0, libpixman-1-0 and libsdl2-2.0-0 to run
#            it; the script prints the list it reads off the binaries.
#   macOS    nothing, but third-party libraries are linked statically
#            (build-static-deps.sh) so only system libraries remain. Without
#            that the binaries would carry absolute Homebrew paths.
#   Windows  the MSYS2 DLLs, copied next to the executables. There is no
#            package manager on a stock Windows machine to get them from.
#
# Usage: bash build-dist.sh
#
# Prerequisites:
#   Debian/Ubuntu: sudo apt install build-essential ninja-build pkg-config \
#                       python3-venv patchelf libglib2.0-dev libpixman-1-dev \
#                       libsdl2-dev
#   macOS:         brew install pkg-config ninja meson sdl2
#                  (libraries are built from source -- see build-static-deps.sh)
#   MSYS2:         pacman -S mingw-w64-x86_64-{gcc,ninja,meson,pkgconf,glib2,pixman,SDL2,python}
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build"
DIST_DIR="${SCRIPT_DIR}/dist"

# Upstream's release stays in ./VERSION; this is the fork's own number, which
# QEMU appends in parentheses in every binary's --version. Bump it to cut a
# release, or override it for one build.
SIFLI_VERSION="${SIFLI_VERSION:-$(cat "${SCRIPT_DIR}/SIFLI_VERSION")}"
# The value ends up in a C string and in CI's expected banner. Strip whitespace
# (a CRLF file would otherwise carry the CR) and reject a blank one.
SIFLI_VERSION="$(printf '%s' "${SIFLI_VERSION}" | tr -d '[:space:]')"
if [ -z "${SIFLI_VERSION}" ]; then
    echo "ERROR: SIFLI_VERSION is empty" >&2
    exit 1
fi

case "$(uname -s)" in
    Linux)                PLATFORM=linux ;;
    Darwin)               PLATFORM=macos ;;
    MINGW*|MSYS*|CYGWIN*) PLATFORM=windows ;;
    *) echo "unsupported host: $(uname -s)" >&2; exit 1 ;;
esac
echo "=== Host: $(uname -s) $(uname -m) -> ${PLATFORM} ==="

# meson 1.5+ is required and most distributions are behind it, so fall back to
# a venv the way build-static-deps.sh does not have to (macOS ships a new
# enough one through Homebrew).
if command -v meson >/dev/null && command -v ninja >/dev/null; then
    PYTHON="$(command -v python3 || command -v python)"
else
    VENV_DIR="${SCRIPT_DIR}/.venv"
    if [ ! -d "${VENV_DIR}" ]; then
        python3 -m venv "${VENV_DIR}"
        "${VENV_DIR}/bin/pip" install --quiet meson ninja distlib tomli
    fi
    export PATH="${VENV_DIR}/bin:$PATH"
    PYTHON="${VENV_DIR}/bin/python3"
fi

# A lean emulator needs almost nothing: no networking, no block layer, no
# accelerators but TCG. Every dependency switched off here is one fewer library
# to bundle below.
#
# SDL is the one display backend kept: it is what puts the emulated panel on
# the host's screen, which is the whole point of the LCDC model. It is also the
# only reason these bundles have a runtime dependency beyond glib and pixman,
# so the Linux branch below prints what it actually pulls in.
CONFIGURE_ARGS=(
    --target-list=arm-softmmu
    --with-pkgversion="sifli-qemu-${SIFLI_VERSION}"
    --python="${PYTHON}"
    --disable-docs
    --disable-tools
    --disable-guest-agent
    --disable-werror
    # display
    --disable-gtk
    --enable-sdl
    --disable-vnc
    --disable-curses
    --disable-opengl
    --disable-dbus-display
    --disable-spice
    --disable-vte
    # networking
    --disable-slirp
    --disable-libssh
    --disable-curl
    # block
    --disable-glusterfs
    --disable-libiscsi
    --disable-libnfs
    --disable-rbd
    --disable-blkio
    --disable-bzip2
    --disable-lzo
    --disable-snappy
    --disable-zstd
    # accelerators other than TCG
    --disable-kvm
    --disable-hvf
    --disable-whpx
    --disable-xen
    # misc
    --disable-capstone
    --disable-gio
    --disable-libdw
    --disable-modules
    --disable-numa
    --disable-plugins
    --disable-seccomp
    --disable-tpm
    --disable-install-blobs

    # crypto. Pinning PKG_CONFIG_LIBDIR hides Homebrew's pkg-config tree but
    # not the config-tool lookup meson also tries for libgcrypt, so on macOS
    # the link picked up /opt/homebrew/opt/libgcrypt/lib/libgcrypt.20.dylib --
    # a library build-static-deps.sh does not build. QEMU's built-in crypto
    # covers what an emulator needs.
    --disable-gcrypt
)

# Linux-only options; passing them elsewhere would be rejected outright.
if [ "${PLATFORM}" = linux ]; then
    CONFIGURE_ARGS+=(--disable-linux-aio --disable-linux-io-uring)
fi

if [ "${PLATFORM}" = macos ]; then
    # Link third-party libraries statically from a pinned staging prefix so the
    # shipped binaries depend only on macOS system libraries. PKG_CONFIG_LIBDIR
    # (not _PATH) hides every other pkg-config tree -- Homebrew included.
    DEPS_PREFIX="${BUILD_DIR}/static-deps"
    bash "${SCRIPT_DIR}/build-static-deps.sh" --prefix "${DEPS_PREFIX}"
    export PKG_CONFIG_LIBDIR="${DEPS_PREFIX}/lib/pkgconfig"
    # PKG_CONFIG_PATH is searched *before* LIBDIR, so an inherited value would
    # shadow the staging prefix.
    unset PKG_CONFIG_PATH

    # pkg-config must be queried with --static so that Libs.private (system
    # frameworks, -lintl, ...) reaches the link line. QEMU's own --static
    # cannot be used: it puts -static in LDFLAGS, which macOS does not support
    # since there is no static libSystem. meson honours a $PKG_CONFIG wrapper.
    mkdir -p "${BUILD_DIR}"
    cat > "${BUILD_DIR}/pkg-config-static" <<'EOF'
#!/bin/sh
exec pkg-config --static "$@"
EOF
    chmod +x "${BUILD_DIR}/pkg-config-static"
    export PKG_CONFIG="${BUILD_DIR}/pkg-config-static"
fi

mkdir -p "${BUILD_DIR}"
cd "${BUILD_DIR}"
"${SCRIPT_DIR}/configure" "${CONFIGURE_ARGS[@]}"

# $JOBS overrides the core count, so that a CI runner and a workstation can
# pick different numbers. CPUs alone are the wrong answer on a machine whose
# memory is the real limit: twelve parallel compiles plus the final link do not
# fit in a small WSL VM, and nproc has no way to know that. (Set it on the
# command line: JOBS=6 bash build-dist.sh.)
JOBS="${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)}"

# Meson names a ninja target after the file it produces, so on Windows the
# target carries the .exe suffix and the plain name is unknown to ninja.
EXE=""
[ "${PLATFORM}" = windows ] && EXE=".exe"

ninja -j"${JOBS}" "qemu-system-arm${EXE}"

echo
echo "=== Bundling distributable ==="
rm -rf "${DIST_DIR}"
mkdir -p "${DIST_DIR}/bin" "${DIST_DIR}/lib"

cp "${BUILD_DIR}/qemu-system-arm${EXE}" "${DIST_DIR}/bin/"
strip "${DIST_DIR}/bin/qemu-system-arm${EXE}" 2>/dev/null || true
BINARIES=("${DIST_DIR}/bin/qemu-system-arm${EXE}")

case "${PLATFORM}" in
linux)
    # Nothing bundled, deliberately.
    #
    # Copying the shared objects in would freeze their versions and take them
    # out of the distribution's security updates -- pcre2 and zlib have both
    # had CVEs -- and it would not remove the glibc floor, because glibc is
    # never bundled. All it buys is not having to install two packages, at the
    # cost of a bundle that looks more portable than it is.
    #
    # The floor is still worth reporting, since it is the thing that actually
    # decides where this runs and nothing in the bundle makes it visible.
    floor=""
    for bin in "${BINARIES[@]}"; do
        v="$(objdump -T "${bin}" 2>/dev/null \
             | grep -oE 'GLIBC_[0-9]+\.[0-9]+' | sort -V | tail -1)"
        [ -n "${v}" ] || continue
        if [ -z "${floor}" ] || [ "$(printf '%s\n%s\n' "${floor}" "${v}" \
                                     | sort -V | tail -1)" = "${v}" ]; then
            floor="${v}"
        fi
    done
    # Read the list off the binaries rather than naming packages here: a hand
    # written list drifts the moment a configure flag changes.
    deps=""
    for bin in "${BINARIES[@]}"; do
        deps="${deps}$(readelf -d "${bin}" 2>/dev/null \
            | awk '/NEEDED/ {gsub(/[\[\]]/,"",$NF); print $NF}')"$'\n'
    done
    deps="$(echo "${deps}" | sort -u \
            | grep -vE '^(libc|libm|libpthread|libdl|librt|libgcc_s|ld-linux)' \
            | tr '\n' ' ')"

    rmdir "${DIST_DIR}/lib"
    echo "  no libraries bundled; the distribution provides these:"
    echo "    ${deps}"
    echo "  and it needs ${floor:-glibc} or newer. That number is read off the"
    echo "  binary, not taken from the build host: building on a newer system can"
    echo "  only raise it, and an older glibc cannot run a newer one's binary."
    ;;
macos)
    # Nothing to bundle: build-static-deps.sh linked everything statically.
    # Anything outside the system trees means a dependency leaked in
    # dynamically and the bundle would not run on a machine without it.
    for bin in "${BINARIES[@]}"; do
        chmod u+w "${bin}"
        leftover="$(otool -L "${bin}" | tail -n +2 | awk '{print $1}' \
            | grep -Ev '^(/usr/lib/|/System/)' || true)"
        if [ -n "${leftover}" ]; then
            echo "ERROR: ${bin} references non-system libraries:" >&2
            echo "${leftover}" >&2
            exit 1
        fi
        codesign --force --sign - "${bin}"
    done
    rmdir "${DIST_DIR}/lib"
    echo "  statically linked; re-signed"
    ;;
windows)
    for bin in "${BINARIES[@]}"; do
        while read -r dll; do
            [ -n "${dll}" ] || continue
            cp -L "${dll}" "${DIST_DIR}/bin/"
        done < <(ldd "${bin}" 2>/dev/null | awk '/=>/ {print $3}' \
                     | grep -i '^/mingw64' | sort -u)
    done

    # Same reasoning as the Linux branch: MSYS2 is on the runner's PATH, so a
    # binary started here finds its DLLs whether or not they were copied.
    # What says the bundle is self-contained is that every DLL it names from
    # /mingw64 is sitting next to it.
    missing=""
    for bin in "${BINARIES[@]}"; do
        while read -r name path; do
            case "${path}" in
                /mingw64/*)
                    [ -e "${DIST_DIR}/bin/${name}" ] || missing="${missing} ${name}" ;;
            esac
        done < <(ldd "${bin}" 2>/dev/null | awk '/=>/ {print $1, $3}')
    done
    if [ -n "${missing}" ]; then
        echo "ERROR: bundle is missing DLLs:${missing}" >&2
        exit 1
    fi
    rmdir "${DIST_DIR}/lib"
    echo "  bundled $(ls -1 "${DIST_DIR}"/bin/*.dll 2>/dev/null | wc -l) DLLs, closure complete"
    ;;
esac

# pc-bios keymaps are read by the display backend -- SDL, here: it maps host
# keys through them. The binaries locate data relative to themselves, so the
# layout matters.
mkdir -p "${DIST_DIR}/share/qemu"
cp -r "${SCRIPT_DIR}/pc-bios/keymaps" "${DIST_DIR}/share/qemu/" 2>/dev/null || true

echo
echo "=== Distributable ready: ${DIST_DIR} ==="
find "${DIST_DIR}" -type f | sed "s|${SCRIPT_DIR}/||"
