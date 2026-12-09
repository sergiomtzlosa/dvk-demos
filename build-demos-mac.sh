#!/usr/bin/env bash
#
# build-demos-mac.sh
#
# Build a native macOS PDP-11 emulator with DVK support and prepare a
# ready-to-boot Soviet DEMOS 3.0 system.
#
# DEMOS (Диалоговая Единая Мобильная Операционная Система) was a Soviet
# UNIX clone for DVK machines (PDP-11 compatible).  The OS is distributed
# as a pre-installed binary hard-disk image, so this script assembles the
# complete runnable system: emulator + OS image + configuration.
#
# Tested on macOS 26/27 on Apple Silicon with Xcode Command Line Tools.
# No Homebrew packages are required.
#
# Usage:
#   ./build-demos-mac.sh [options]
#
# Options:
#   -b, --build        build the emulator and prepare the DEMOS VM
#   --run              build, then launch DEMOS in the current terminal
#   --telnet           use the telnet console (port 4000) with --run
#   --rebuild          force a clean rebuild of the emulator
#   --refresh-os       re-extract harddisk.img (erases changes made in DEMOS)
#   --force-download   download dvk-demos.zip even if ./dvk-demos.zip exists
#   -c, --clean        remove generated build/VM files and exit
#   -h, --help         show this help
#
# Run without arguments to show the help text.
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Paths and constants
# ---------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_ROOT="$SCRIPT_DIR/.demos-build"
SIMH_SRC="$BUILD_ROOT/simh-dvk"
SIMH_BIN="$SIMH_SRC/BIN/pdp11"
SIMH_URL="https://github.com/shattered/simh.git"
SIMH_BRANCH="simh-dvk"
VM_DIR="$SCRIPT_DIR/demos-vm"
ZIP_LOCAL="$SCRIPT_DIR/dvk-demos.zip"
ZIP_URL="https://storage.googleapis.com/google-code-archive-downloads/v2/code.google.com/vak-opensource/dvk-demos.zip"
ZIP_SHA256="bc68822c7a3ae187163edfa665dbc6c8b3f361d9dd7471eebcd6cd16a58fb445"
BUILD_LOG="$BUILD_ROOT/build.log"

# Credentials in the pristine image from the archive.
DEMOS_USER="root"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

say()  { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
build-demos-mac.sh - build the DEMOS 3.0 emulator and VM on macOS

DEMOS was a Soviet UNIX clone for DVK machines (PDP-11 compatible).
The OS ships as a pre-installed disk image, so this script assembles a
complete runnable system: emulator + OS image + configuration.

Usage:
  ./build-demos-mac.sh [options]

Options:
  -b, --build        build the emulator and prepare the DEMOS VM
  --run              build, then launch DEMOS in the current terminal
  --telnet           use the telnet console (port 4000) with --run
  --rebuild          force a clean rebuild of the emulator
  --refresh-os       re-extract harddisk.img (erases changes made in DEMOS)
  --force-download   download dvk-demos.zip even if ./dvk-demos.zip exists
  -c, --clean        delete .demos-build/, demos-vm/ and run-demos.sh, then exit
  -h, --help         show this help

Run with no arguments to show this help.

Examples:
  ./build-demos-mac.sh --build      build (or reuse) the emulator and VM
  ./build-demos-mac.sh --run        build, then boot DEMOS locally
  ./build-demos-mac.sh --clean      wipe all generated files

After building:
  ./run-demos.sh              start on the local terminal
  ./run-demos.sh --telnet     start a telnet console on port 4000
EOF
}

need_command() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

sha256_of() {
    shasum -a 256 "$1" | awk '{print $1}'
}

clean_build() {
    local path
    local removed=0

    say "Cleaning generated build files..."
    for path in "$BUILD_ROOT" "$VM_DIR" "$SCRIPT_DIR/run-demos.sh"; do
        case "$path" in
            "$SCRIPT_DIR"/*) ;;
            *) die "refusing to remove unexpected path: $path" ;;
        esac
        if [ -e "$path" ]; then
            rm -rf "$path"
            echo "    removed $path"
            removed=1
        fi
    done

    if [ "$removed" -eq 0 ]; then
        echo "    nothing to remove"
    fi
    say "Clean complete."
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------

RUN_AFTER=0
USE_TELNET=0
REBUILD=0
REFRESH_OS=0
FORCE_DOWNLOAD=0
CLEAN=0

if [ $# -eq 0 ]; then
    usage
    exit 0
fi

while [ $# -gt 0 ]; do
    case "$1" in
        -b|--build)       ;; # build is the default action
        --run)            RUN_AFTER=1 ;;
        --telnet)         USE_TELNET=1 ;;
        --rebuild)        REBUILD=1 ;;
        --refresh-os)     REFRESH_OS=1 ;;
        --force-download) FORCE_DOWNLOAD=1 ;;
        -c|--clean)       CLEAN=1 ;;
        -h|--help)        usage; exit 0 ;;
        *)                die "unknown option: $1 (try --help)" ;;
    esac
    shift
done

if [ "$CLEAN" -eq 1 ]; then
    clean_build
    exit 0
fi

# ---------------------------------------------------------------------------
# Preflight checks
# ---------------------------------------------------------------------------

[ "$(uname -s)" = "Darwin" ] || die "this script is for macOS (Darwin only)"

if ! xcode-select -p >/dev/null 2>&1; then
    die "Xcode Command Line Tools are required. Install them with:
       xcode-select --install"
fi

need_command git
need_command make
need_command curl
need_command unzip
need_command shasum
need_command clang

# ---------------------------------------------------------------------------
# DEMOS distribution (disk image)
# ---------------------------------------------------------------------------

ZIP_PATH=""

resolve_zip() {
    if [ "$FORCE_DOWNLOAD" -eq 0 ] && [ -f "$ZIP_LOCAL" ]; then
        say "Using local archive: $ZIP_LOCAL"
        ZIP_PATH="$ZIP_LOCAL"
        local sum
        sum="$(sha256_of "$ZIP_PATH")"
        if [ "$sum" = "$ZIP_SHA256" ]; then
            echo "    checksum OK"
        else
            warn "checksum differs from the known dvk-demos.zip"
            warn "expected $ZIP_SHA256"
            warn "got      $sum"
            warn "continuing with the local archive"
        fi
        return 0
    fi

    mkdir -p "$BUILD_ROOT"
    local cache="$BUILD_ROOT/dvk-demos.zip"

    if [ "$FORCE_DOWNLOAD" -eq 1 ] || [ ! -f "$cache" ]; then
        say "Downloading dvk-demos.zip (DEMOS 3.0, about 2 MB)..."
        curl -fL --retry 3 --retry-delay 2 -o "$cache.part" "$ZIP_URL"
        mv "$cache.part" "$cache"
    else
        say "Using cached archive: $cache"
    fi

    local sum
    sum="$(sha256_of "$cache")"
    [ "$sum" = "$ZIP_SHA256" ] || \
        die "checksum mismatch for $cache
       expected $ZIP_SHA256
       got      $sum"
    ZIP_PATH="$cache"
}

prepare_os() {
    mkdir -p "$VM_DIR"

    if [ "$REFRESH_OS" -eq 1 ] || [ ! -f "$VM_DIR/harddisk.img" ]; then
        resolve_zip

        say "Extracting the DEMOS 3.0 hard-disk image..."
        rm -f "$VM_DIR/harddisk.img"
        unzip -j -o "$ZIP_PATH" "dvk-demos/harddisk.img" -d "$VM_DIR" >/dev/null || \
            die "failed to extract harddisk.img from $ZIP_PATH"
        unzip -j -o "$ZIP_PATH" "dvk-demos/README.txt" -d "$VM_DIR" >/dev/null 2>&1 || true
        [ -f "$VM_DIR/harddisk.img" ] || die "harddisk.img was not extracted"
    else
        say "Keeping existing DEMOS disk: $VM_DIR/harddisk.img"
    fi

    # The DVK floppy is optional.  If this repository ships one, make it
    # available inside the VM for moving files in and out of DEMOS.
    if [ -f "$SCRIPT_DIR/floppy.img" ] && [ ! -f "$VM_DIR/floppy.img" ]; then
        cp "$SCRIPT_DIR/floppy.img" "$VM_DIR/floppy.img"
        say "Added floppy.img to the VM"
    fi
}

# ---------------------------------------------------------------------------
# Emulator
# ---------------------------------------------------------------------------

build_emulator() {
    mkdir -p "$BUILD_ROOT"

    if [ ! -d "$SIMH_SRC/.git" ]; then
        rm -rf "$SIMH_SRC"
        say "Cloning SIMH with DVK support ($SIMH_BRANCH branch)..."
        git clone --depth 1 --branch "$SIMH_BRANCH" "$SIMH_URL" "$SIMH_SRC"
    fi

    if [ "$REBUILD" -eq 0 ] && [ -x "$SIMH_BIN" ]; then
        say "Emulator already built: $SIMH_BIN"
        return 0
    fi

    say "Building the PDP-11 emulator (this takes about a minute)..."
    make -C "$SIMH_SRC" clean >/dev/null 2>&1 || true

    # NETWORK_USEFUL= disables the optional libpcap/Ethernet code.  DEMOS
    # does not need networking, and this avoids libpcap link problems on
    # modern macOS.  If a future tree ignores it, fall back to -lpcap.
    if ! make -C "$SIMH_SRC" pdp11 NETWORK_USEFUL= 2>&1 | tee "$BUILD_LOG"; then
        warn "plain build failed; retrying with the SDK's libpcap"
        make -C "$SIMH_SRC" clean >/dev/null 2>&1 || true
        if ! make -C "$SIMH_SRC" pdp11 NETWORK_LDFLAGS="-lpcap" 2>&1 | tee "$BUILD_LOG"; then
            die "emulator build failed (see $BUILD_LOG)"
        fi
    fi

    [ -x "$SIMH_BIN" ] || die "emulator build failed (see $BUILD_LOG)"
    say "Emulator built: $SIMH_BIN"
}

# ---------------------------------------------------------------------------
# Configuration and launcher
# ---------------------------------------------------------------------------

write_ini() {
    local file="$1"
    local console="$2"

    {
        echo "set LPT disable"
        echo "set DZ disable"
        echo "set cpu 11/23 256k cis idle"
        if [ -f "$VM_DIR/floppy.img" ]; then
            echo "attach kmd0 floppy.img"
        fi
        echo "attach kgd0 harddisk.img"
        if [ -n "$console" ]; then
            echo "$console"
        fi
        echo "boot kgd0"
    } > "$file"
}

write_configs() {
    write_ini "$VM_DIR/demos.ini" ""
    write_ini "$VM_DIR/demos-telnet.ini" "set console telnet=4000"
    say "Wrote emulator configuration in $VM_DIR"
}

write_launcher() {
    local runner="$SCRIPT_DIR/run-demos.sh"

    cat > "$runner" <<'RUNNER'
#!/usr/bin/env bash
#
# Launcher generated by build-demos-mac.sh
#
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PDP11="$HERE/.demos-build/simh-dvk/BIN/pdp11"
VM="$HERE/demos-vm"

if [ ! -x "$PDP11" ] || [ ! -f "$VM/harddisk.img" ]; then
    echo "DEMOS is not built yet. Run ./build-demos-mac.sh first." >&2
    exit 1
fi

usage() {
    cat <<'EOF'
Usage: ./run-demos.sh [--telnet]

  (no option)  start DEMOS on the local terminal
  --telnet     start a telnet console on localhost:4000
  -h, --help   show this help

DEMOS boot tips:
  BOOT:        press Return
  Date/time:   press Return to accept, or enter YYMMDDHHMM
  Filesystems: press Return (answer DA = yes)
  Login:       root (no password in the pristine image)
  Shutdown:    reboot -h
EOF
}

boot_tips() {
    cat <<'EOF'

DEMOS 3.0 boot tips
  BOOT:        press Return
  Date/time:   press Return to accept, or enter YYMMDDHHMM
  Filesystems: press Return (answer DA = yes)
  Login:       root (no password in the pristine image)
  Shutdown:    reboot -h

EOF
}

case "${1:-}" in
    "")
        cd "$VM"
        boot_tips
        exec "$PDP11" demos.ini
        ;;
    --telnet)
        cd "$VM"
        echo "DEMOS is waiting for a telnet client on localhost:4000"
        echo "Connect with:  telnet localhost 4000"
        echo "If telnet is missing:  brew install telnet"
        echo
        boot_tips
        exec "$PDP11" demos-telnet.ini
        ;;
    -h|--help)
        usage
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac
RUNNER

    chmod +x "$runner"
    say "Launcher written: $runner"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

build_emulator
prepare_os
write_configs
write_launcher

cat <<EOF

Done.  DEMOS 3.0 is ready.

  Emulator : $SIMH_BIN
  Disk     : $VM_DIR/harddisk.img
  Launcher : $SCRIPT_DIR/run-demos.sh

Start the system:

  ./run-demos.sh              # local terminal console
  ./run-demos.sh --telnet     # telnet console on port 4000

Log in as "$DEMOS_USER" (the pristine image has no password).

Notes:
  * The hard disk is persistent. Changes made inside DEMOS are kept in
    demos-vm/harddisk.img. Use --refresh-os to restore the pristine image.
  * For Cyrillic text, set your terminal encoding to KOI8-R (Terminal ->
    Show Inspector -> Text -> Encoding), or use a KOI8-R capable telnet
    client.
  * To shut down cleanly from the SUPER> prompt, run: reboot -h
EOF

if [ "$RUN_AFTER" -eq 1 ]; then
    if [ "$USE_TELNET" -eq 1 ]; then
        exec "$SCRIPT_DIR/run-demos.sh" --telnet
    else
        exec "$SCRIPT_DIR/run-demos.sh"
    fi
elif [ "$USE_TELNET" -eq 1 ]; then
    echo
    echo "--telnet only takes effect together with --run."
fi
