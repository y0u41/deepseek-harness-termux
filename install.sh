#!/usr/bin/env bash
# install.sh — Fully automated install of @deepseek-ai/dsh on Android/Termux
# Usage: bash install.sh
#
# This script installs dsh with ALL plugins enabled (HMR, subprocess, bash
# sandbox, permission). It automatically detects and installs the Android NDK
# (ndk-sysroot), C toolchain (clang, binutils), and all build-time dependencies.
#
# Why a two-phase install:
#   The old one-phase flow let npm run node-pty/koffi's install scripts DURING
#   `npm install -g`, at which point the build environment (node headers,
#   GYP_DEFINES, the common.gypi android_ndk_path default, the koffi statx()
#   patch) was NOT yet configured — so fresh devices failed with
#   "gyp: Undefined variable android_ndk_path" or "node.h: No such file or
#   directory". Here we install with --ignore-scripts first, configure
#   everything, apply source patches, and only then build the native addons
#   manually with a fully prepared environment.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"

# Options
#   --force-reinstall   re-extract dsh from npm even if the pinned version is
#                       already installed. Needed when the copy on disk carries
#                       patches from an older release of this repo: those files
#                       no longer match the current patches, so neither the
#                       forward nor the reverse dry-run succeeds.
FORCE_REINSTALL=0
for arg in "$@"; do
    case "$arg" in
        --force-reinstall) FORCE_REINSTALL=1 ;;
        -h|--help)
            sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'
            echo ""
            echo "Usage: bash install.sh [--force-reinstall]"
            echo ""
            echo "  --force-reinstall   re-extract dsh before patching (use this when"
            echo "                      upgrading from an older dsh-termux release)"
            echo ""
            echo "Environment:"
            echo "  DSH_VERSION=<ver>   dsh version to install (default: 0.3.0-rc.4)"
            echo "  DSH_SKIP_PRECHECK=1 skip environment validation (unsupported)"
            exit 0
            ;;
        *) echo "unknown argument: $arg (try --help)" >&2; exit 2 ;;
    esac
done

# ── Preflight: environment validation ───────────────────────────────────────
# Everything here fails LOUD and EARLY. A mis-detected platform previously
# surfaced as an obscure gyp error ten minutes into a native build, which is
# strictly worse than refusing to start.
# Set DSH_SKIP_PRECHECK=1 to bypass (not recommended).
preflight() {
    local fatal=0

    echo "==> [preflight] Validating environment..."

    # 1) Termux / Android -----------------------------------------------------
    if [ "$(uname -o 2>/dev/null)" != "Android" ]; then
        echo "  [ERROR] Not running on Android (uname -o = '$(uname -o 2>/dev/null)')."
        echo "          This installer targets Termux. For a desktop Linux host use"
        echo "          the upstream package instead: npm i -g @deepseek-ai/dsh"
        fatal=1
    else
        echo "  [OK] Android detected"
    fi

    if [ -z "${PREFIX:-}" ]; then
        echo "  [ERROR] \$PREFIX is not set — this does not look like Termux."
        echo "          If sandboxing Termux, make sure the Termux environment is intact."
        fatal=1
    else
        echo "  [OK] Termux PREFIX=$PREFIX"
    fi

    # 2) CPU architecture -----------------------------------------------------
    # The prebuilt natives, the koffi build dir (android_arm64) and the NDK
    # sysroot layout are all arm64-only. Running on x86_64 would silently
    # "succeed" and then fail to load a binding at runtime.
    local arch
    arch="$(uname -m 2>/dev/null)"
    case "$arch" in
        aarch64|arm64)
            echo "  [OK] Architecture $arch"
            ;;
        *)
            echo "  [ERROR] Unsupported architecture '$arch' (need aarch64/arm64)."
            echo "          The Android natives and NDK sysroot here are arm64-only."
            fatal=1
            ;;
    esac

    # 3) Node version ---------------------------------------------------------
    # dsh 0.3's engines field is ^24.22.3 || >=26.13.1. The internal-modules
    # shape and the --expose-internals fallback (patches 09/10) are only
    # validated there, so do not guess: warn when node is absent (step 0
    # installs nodejs-lts) and fail when it is present but too old.
    if ! command -v node >/dev/null 2>&1; then
        echo "  [WARN] node not found — will install nodejs-lts in step 0"
    else
        local nv major minor patch
        nv="$(node -v 2>/dev/null | sed 's/^v//')"
        IFS=. read -r major minor patch _ <<< "$nv"
        major="${major:-0}" minor="${minor:-0}" patch="${patch:-0}"
        if [ "$major" -lt 26 ] 2>/dev/null \
            || { [ "$major" -eq 26 ] && { [ "$minor" -lt 13 ] || { [ "$minor" -eq 13 ] && [ "$patch" -lt 1 ]; }; }; } 2>/dev/null; then
            echo "  [ERROR] Node $nv is too old (dsh 0.3 requires >= 26.13.1)."
            echo "          pkg install -y nodejs-lts   # then re-run this script"
            fatal=1
        else
            echo "  [OK] Node v$nv (ABI $(node -p 'process.versions.modules' 2>/dev/null))"
        fi
    fi

    # 4) Required host commands ----------------------------------------------
    # These are NOT fatal here: a clean Termux does not have most of them yet,
    # and step 0 installs every one of them. Failing at this point made the
    # "fully automated" installer unusable on a fresh device. Re-checked after
    # step 0 instead.
    local tool missing_tools=()
    for tool in bash uname sed grep awk tar curl patch git; do
        command -v "$tool" >/dev/null 2>&1 || missing_tools+=("$tool")
    done
    if [ ${#missing_tools[@]} -gt 0 ]; then
        echo "  [INFO] Not installed yet (step 0 handles them): ${missing_tools[*]}"
    else
        echo "  [OK] Required host commands present"
    fi

    # 5) Disk space ----------------------------------------------------------
    # A full compile-on-device install lands around 750 MB.
    local avail_kb
    avail_kb="$(df -Pk "${HOME:-$PREFIX}" 2>/dev/null | awk 'NR==2{print $4}')"
    if [ -n "$avail_kb" ] && [ "$avail_kb" -lt 1200000 ] 2>/dev/null; then
        echo "  [WARN] Only $((avail_kb / 1024)) MB free under $HOME; a full install needs ~750 MB."
        echo "         It may still work, but npm/native builds can fail with ENOSPC."
    fi

    if [ "$fatal" -ne 0 ]; then
        echo ""
        echo "  Preflight failed. Fix the item(s) above and re-run."
        echo "  To bypass (unsupported): DSH_SKIP_PRECHECK=1 bash install.sh"
        exit 1
    fi
    echo "  [OK] Preflight passed"
    echo ""
}

if [ "${DSH_SKIP_PRECHECK:-0}" != "1" ]; then
    preflight
else
    echo "  [WARN] DSH_SKIP_PRECHECK=1 — environment validation skipped."
    echo "  [WARN] Mismatched platform/arch/Node will fail later with obscure errors."
fi

# ── Helpers ──────────────────────────────────────────────────────────────────

pkg_installed() {
    dpkg -s "$1" > /dev/null 2>&1
}

cmd_exists() {
    command -v "$1" > /dev/null 2>&1
}

apply_patch() {
    # apply_patch <patch-file> <package-dir>
    # Three distinct outcomes — the old version collapsed "already applied" and
    # "inapplicable" into one silent [SKIP], which is how a broken install could
    # still end with "Installation complete!".
    #   0 = applied now
    #   1 = already applied (idempotent re-run)
    #   2 = could not apply (source drifted / package missing / file missing)
    #
    # -F0: never allow context fuzz. A hunk that only matches with fuzzy
    # context is a hunk that may land on the wrong lines.
    local patch="$1" dir="$2"
    if [ ! -f "$patch" ]; then
        echo "  [FAIL] patch file missing: $(basename "$patch")"
        return 2
    fi
    if [ ! -d "$dir" ]; then
        echo "  [FAIL] $(basename "$patch"): target package not found ($dir)"
        return 2
    fi
    if (cd "$dir" && patch -p1 -F0 --dry-run --forward < "$patch" > /dev/null 2>&1); then
        if (cd "$dir" && patch -p1 -F0 --forward < "$patch" > /dev/null 2>&1) \
            && (cd "$dir" && patch -p1 -F0 --dry-run --reverse < "$patch" > /dev/null 2>&1); then
            echo "  [OK] $(basename "$patch") -> $(basename "$dir")"
            return 0
        fi
        echo "  [FAIL] $(basename "$patch") — dry-run succeeded but actual apply/verify failed"
        return 2
    fi
    if (cd "$dir" && patch -p1 -F0 --dry-run --reverse < "$patch" > /dev/null 2>&1); then
        echo "  [SKIP] $(basename "$patch") (already applied)"
        return 1
    fi
    echo "  [FAIL] $(basename "$patch") — inapplicable (upstream source drifted?)"
    return 2
}

# Patches whose absence breaks the install at runtime, not just a feature.
# Without 09 dsh cannot boot (no android build of node-addon-require-builtin);
# without 02 session persistence breaks; without 11 every materializing write
# fails on flock; koffi-statx is required for koffi to build at all on bionic.
apply_critical_patch() {
    local rc=0
    apply_patch "$1" "$2" || rc=$?
    if [ "$rc" -eq 2 ]; then
        echo ""
        echo "  [ERROR] A critical patch could not be applied: $(basename "$1")"
        echo "          Two causes, in order of likelihood:"
        echo "            1. dsh on disk carries patches from an OLDER dsh-termux release."
        echo "               Fix: bash install.sh --force-reinstall"
        echo "            2. dsh is not the version these patches were generated against"
        echo "               (pinned: ${DSH_VERSION})."
        echo "          Refusing to continue: the result would crash at startup."
        echo "          See troubleshooting.md > problem 1."
        exit 1
    fi
}

# ── Step 0: Install system dependencies ─────────────────────────────────────
echo "==> [0/10] Checking & installing system dependencies..."

# Refresh package lists first. Stale lists are a common cause of "package not
# found" / broken dependency resolution on older setups; if the refresh fails
# we still continue with whatever lists exist (offline-friendly).
echo "  -> Refreshing package lists (pkg update)..."
if pkg update -y; then
    echo "  [OK] package lists refreshed."
else
    echo "  [WARN] pkg update failed — continuing with existing lists"
fi

# Core packages required by the installer and the native builds. If any of
# these fails, install.sh aborts below with a clear message.
SYSTEM_PKGS=(
    ndk-sysroot    # Android platform headers/libs (bionic sysroot: stdio.h etc.)
    clang          # C/C++ compiler (LLVM/Clang for Termux)
    binutils       # ar, strip, etc. (needed by node-gyp)
    cmake          # Native addon build system (koffi)
    make           # Build tool
    python         # node-gyp/gyp configure scripts (Termux ships Python 3 as
                   # `python`; there is no `python3` package and asking for one
                   # makes `pkg install` fail the whole step)
    pkg-config     # Library discovery
    patch          # Apply source patches
    git            # Version check / metadata / git-hosted plugins
    proot          # User-space chroot for bash sandbox (Android fallback)
    ripgrep        # System rg — the glob/grep tools resolve it via patch 08
    gawk           # `awk` is not a package name in Termux; gawk provides it
    curl           # Header tarball downloads
    which          # command -v fallback / diagnostics
)
# NOTE: deliberately NOT `nodejs`. Termux's `nodejs` package Conflicts with
# `nodejs-lts` (which the README tells users to install), so listing it here
# silently removed the user's Node and swapped majors under a running install.
# Node is handled separately below: install nodejs-lts only when node is absent.

PKGS_TO_INSTALL=()
for pkg in "${SYSTEM_PKGS[@]}"; do
    if pkg_installed "$pkg"; then
        echo "  [OK] $pkg"
    else
        echo "  [MISS] $pkg"
        PKGS_TO_INSTALL+=("$pkg")
    fi
done

if [ ${#PKGS_TO_INSTALL[@]} -gt 0 ]; then
    echo "  -> Installing: ${PKGS_TO_INSTALL[*]}"
    if ! pkg install -y "${PKGS_TO_INSTALL[@]}"; then
        echo ""
        echo "  [ERROR] pkg install failed. Common fixes:"
        echo "  - Run 'pkg upgrade -y' once (stale/broken packages block installs)"
        echo "  - Run 'pkg install -y ${PKGS_TO_INSTALL[*]}' manually to see the real error"
        echo "  - Check your network / Termux mirrors (termux-change-repo)"
        exit 1
    fi
    echo "  [OK] System dependencies installed."
else
    echo "  [OK] All system dependencies satisfied."
fi

# Node: install only when missing. Never install `nodejs` — it Conflicts with
# `nodejs-lts` and would replace the user's (working) toolchain.
if ! cmd_exists node; then
    echo "  -> Installing nodejs-lts (node not found)..."
    if pkg install -y nodejs-lts; then
        echo "  [OK] nodejs-lts installed"
    else
        echo "  [ERROR] could not install nodejs-lts"
        exit 1
    fi
fi

# Re-check the host tools we actually depend on. Preflight could not fail on
# these (a clean Termux has none of them), so verify now that step 0 ran.
TOOLS_REQUIRED=(bash sed grep tar curl patch git node npm)
MISSING_AFTER=()
for tool in "${TOOLS_REQUIRED[@]}"; do
    cmd_exists "$tool" || MISSING_AFTER+=("$tool")
done
# `awk` is provided by the gawk package on Termux.
cmd_exists awk || MISSING_AFTER+=("awk")
if [ ${#MISSING_AFTER[@]} -gt 0 ]; then
    echo "  [ERROR] Still missing after install: ${MISSING_AFTER[*]}"
    echo "          Try: pkg install -y ${MISSING_AFTER[*]}"
    exit 1
fi
echo "  [OK] Required tools present"

# Optional-but-recommended packages: not present in every Termux repo, so a
# failure here is non-fatal.
#   ndk-multilib:    multi-ABI NDK toolchain at $PREFIX/opt/ndk-multilib.
#                    Provides the sysroot/headers/libs some devices need for
#                    native compilation (verified on low-Android setups).
#   libandroid-spawn: posix_spawn() shim for old Android bionic; lets builds
#                    link with -landroid-spawn when present.
if ! pkg_installed ndk-multilib; then
    echo "  -> Installing ndk-multilib (multi-ABI NDK toolchain)..."
    pkg install -y ndk-multilib > /dev/null 2>&1 \
        && echo "  [OK] ndk-multilib installed" \
        || echo "  [WARN] ndk-multilib unavailable — continuing without it"
fi
if ! pkg_installed libandroid-spawn; then
    echo "  -> Installing libandroid-spawn (posix_spawn shim)..."
    pkg install -y libandroid-spawn > /dev/null 2>&1 \
        && echo "  [OK] libandroid-spawn installed" \
        || echo "  [WARN] libandroid-spawn unavailable — continuing without it"
fi

TOOLS=(clang clang++ ar cmake make pkg-config patch git python node npm curl which)
TOOLS_MISSING=false
for tool in "${TOOLS[@]}"; do
    if cmd_exists "$tool"; then
        echo "  [OK] $tool ($(command -v "$tool"))"
    else
        echo "  [WARN] $tool not found on PATH — may cause build failures"
        TOOLS_MISSING=true
    fi
done

if $TOOLS_MISSING; then
    echo "  [INFO] Some tools are missing; continuing anyway (they may be installed by pkg hooks)"
fi

# ── Step 1: Configure the native build environment (BEFORE anything compiles) ─
echo "==> [1/10] Configuring native addon build environment..."

# node-pty/koffi build via gyp: on Termux, gyp sees OS=android (python3 reports
# sys.platform='android') and node's stock common.gypi has an android branch
# that references <(android_ndk_path) with NO default value ->
# "gyp: Undefined variable android_ndk_path". Termux has no standalone Google
# NDK metadata; the Bionic sysroot comes from the ndk-sysroot package. We
# therefore always pin android_ndk_path via GYP_DEFINES (gyp's official -D
# channel, read via ShlexEnv — inherited by every node-gyp/gyp child):
#   - when ndk-multilib is installed we point it at
#     $PREFIX/opt/ndk-multilib (community-tested on low-Android devices),
#   - otherwise we pin it to empty, which is equally fine (the referenced
#     -I<path>/sources/... directory does not exist either way).
# A default value is ALSO patched into node's cached common.gypi (Step 2) to
# cover manual rebuilds where GYP_DEFINES may be unset.
NDK_MULTILIB="${PREFIX:-/data/data/com.termux/files/usr}/opt/ndk-multilib"
if [ -d "$NDK_MULTILIB" ]; then
    export ANDROID_NDK_HOME="$NDK_MULTILIB"
    export ANDROID_NDK_ROOT="$NDK_MULTILIB"
    export GYP_DEFINES="${GYP_DEFINES:+$GYP_DEFINES }android_ndk_path=$NDK_MULTILIB"
    echo "  [OK] ndk-multilib NDK detected: $NDK_MULTILIB"
    echo "  [OK] ANDROID_NDK_HOME/ROOT + android_ndk_path -> $NDK_MULTILIB"
else
    # A stale/foreign NDK env var would make gyp/node-gyp attempt cross-
    # compilation — unset when we have no NDK to point them at.
    unset ANDROID_NDK_HOME
    unset ANDROID_NDK_ROOT
    export GYP_DEFINES="${GYP_DEFINES:+$GYP_DEFINES }android_ndk_path="
fi
echo "  [OK] GYP_DEFINES='$GYP_DEFINES'"

# NOTE: do NOT export -D defines in CFLAGS/CXXFLAGS here. A global
# "-D__ANDROID_API__=30" (or any -D) leaks into cmake-based builds (koffi) via
# the CFLAGS env var and breaks them: Termux's bionic/libc++ headers use clang
# availability checks against the target (android24), so strtof_l()/
# pthread_cond_clockwait() etc. error out. Termux clang's default target
# already works for node-pty and koffi, and the native builds below scrub
# CFLAGS/CXXFLAGS/CPPFLAGS from their own environment.
#
# We DO export LDFLAGS=-landroid-spawn when libandroid-spawn is installed:
# that shim provides posix_spawn() on old Android bionic and is consumed by
# cmake (koffi) during linking. Harmless when the library is absent — we only
# set it when the .so exists.
if [ -f "${PREFIX:-/data/data/com.termux/files/usr}/lib/libandroid-spawn.so" ]; then
    export LDFLAGS="${LDFLAGS:+$LDFLAGS }-landroid-spawn"
    echo "  [OK] LDFLAGS='$LDFLAGS' (libandroid-spawn)"
fi

# node-gyp python discovery: export a deterministic interpreter.
export PYTHON="${PYTHON:-$(command -v python3 || command -v python || echo python3)}"
echo "  [OK] PYTHON=$PYTHON"

export CC="${CC:-clang}"
export CXX="${CXX:-clang++}"
echo "  [OK] CC = $(command -v "$CC" 2>/dev/null || echo "$CC (not on PATH yet)")"
echo "  [OK] CXX = $(command -v "$CXX" 2>/dev/null || echo "$CXX (not on PATH yet)")"

NODE_VER="$(node -v 2>/dev/null | sed 's/^v//' || true)"
if [ -z "$NODE_VER" ]; then
    echo "  [ERROR] node not found after package install — aborting"
    exit 1
fi
NODE_GYP_CACHE="$HOME/.cache/node-gyp/$NODE_VER"
# Note: we deliberately do NOT export npm_config_nodedir. The pre-seeded cache
# below is found by node-gyp on its own, and exporting npm_config_nodedir makes
# every later npm invocation print "npm warn Unknown env config nodedir".

# ── Step 2: Pre-seed node headers + patch common.gypi ───────────────────────
echo "==> [2/10] Ensuring node-gyp headers & patching common.gypi..."

# node-gyp needs the node development headers under ~/.cache/node-gyp/<ver>.
# On a fresh device this cache is empty and node-gyp would download them from
# nodejs.org DURING the npm install — a frequent failure point (slow/blocked
# network in some regions -> "node.h: No such file or directory"). We download
# them up front with a China mirror fallback (npmmirror mirrors nodejs.org).
if [ -d "$NODE_GYP_CACHE/include/node" ]; then
    echo "  [OK] node-gyp headers cache present ($NODE_VER)"
else
    echo "  -> Downloading node headers v$NODE_VER (mirror fallback)..."
    _headers_ok=false
    _tmp="$(mktemp -d)"
    _tar="$_tmp/node-v$NODE_VER-headers.tar.gz"
    for _base in "https://nodejs.org/download/release/v$NODE_VER" \
                 "https://npmmirror.com/mirrors/node/v$NODE_VER"; do
        _url="$_base/node-v$NODE_VER-headers.tar.gz"
        echo "  [INFO] trying $_url"
        if curl -fsSL --connect-timeout 15 --max-time 600 -o "$_tar" "$_url"; then
            mkdir -p "$NODE_GYP_CACHE"
            tar -xzf "$_tar" -C "$_tmp"
            cp -R "$_tmp/node-v$NODE_VER/include" "$NODE_GYP_CACHE/"
            # node-gyp only trusts a cache dir marked complete via installVersion
            _iv="$(node -p "require('$(npm root -g 2>/dev/null)/npm/node_modules/node-gyp/package.json').installVersion" 2>/dev/null || echo 9)"
            echo "$_iv" > "$NODE_GYP_CACHE/installVersion"
            rm -rf "$_tmp"
            echo "  [OK] node headers installed to $NODE_GYP_CACHE"
            _headers_ok=true
            break
        fi
        echo "  [WARN] download failed: $_url"
    done
    rm -rf "$_tmp"
    if ! $_headers_ok; then
        echo "  [ERROR] Could not download node headers for v$NODE_VER"
        echo "  [ERROR] Fix your network, then re-run install.sh (or set"
        echo "  [ERROR] npm_config_nodedir to a local node dev dir)."
        exit 1
    fi
fi

# Belt-and-suspenders: patch node's cached common.gypi so android_ndk_path has
# a default empty value. The stock file references <(android_ndk_path) in its
# OS=="android" branch but declares no default, which makes ANY plain
# `node-gyp rebuild` (GYP_DEFINES unset) fail with
# "gyp: Undefined variable android_ndk_path".
# NOTE: the awk pattern must match the QUOTED key line "  'variables': {".
_common_gypi="$NODE_GYP_CACHE/include/node/common.gypi"
if [ -f "$_common_gypi" ] && grep -q 'android_ndk_path' "$_common_gypi" \
    && ! grep -q "'android_ndk_path%'" "$_common_gypi"; then
    awk '
        /^[[:space:]]*'"'"'?variables'"'"'?[[:space:]]*:[[:space:]]*\{/ && !_done {
            print
            print "    '"'"'android_ndk_path%'"'"': '"'"''"'"',        # Termux: default empty (no NDK metadata)"
            _done=1
            next
        }
        { print }
    ' "$_common_gypi" > "$_common_gypi.tmp" && mv "$_common_gypi.tmp" "$_common_gypi"
    if grep -q "'android_ndk_path%'" "$_common_gypi"; then
        echo "  [OK] patched android_ndk_path default into $_common_gypi"
    else
        echo "  [WARN] common.gypi patch did not apply (awk regex mismatch?) —"
        echo "  [WARN] builds still work via GYP_DEFINES, but manual rebuilds may fail"
    fi
elif [ -f "$_common_gypi" ]; then
    echo "  [OK] common.gypi already patched (android_ndk_path default present)"
fi

# ── Step 3: npm install (download only, no compile yet) ─────────────────────
echo "==> [3/10] Installing @deepseek-ai/dsh globally (no scripts)..."

# Multi-source download: official npm registry first, npmmirror (China) as
# fallback. --ignore-scripts defers ALL native compilation to Step 5, where
# the environment and source patches are ready. --foreground-scripts +
# --loglevel verbose keep progress visible. A stall watchdog kills npm if it
# produces no output for NPM_INSTALL_TIMEOUT seconds and tries the next source.

# Pinned dsh version. The patches in patches/ are generated against this exact
# upstream release; installing `@latest` (as this script used to) meant that the
# day upstream published a new version, every patch would fail to apply and the
# user got an install that crashed at boot with a success exit code.
# Override deliberately: DSH_VERSION=0.2.3 bash install.sh
: "${DSH_VERSION:=0.3.0-rc.4}"
export DSH_VERSION
case "$DSH_VERSION" in
    *[!0-9A-Za-z.+-]*)
        echo "  [ERROR] refusing suspicious DSH_VERSION: $DSH_VERSION"
        exit 1
        ;;
esac

NPM_INSTALL_TIMEOUT="${NPM_INSTALL_TIMEOUT:-600}"   # seconds without output
NPM_MIRRORS=(
    "https://registry.npmjs.org"
    "https://registry.npmmirror.com"
)

DSH_DIR="$(npm root -g)/@deepseek-ai/dsh"

# Fast path: if the pinned version is already installed, skip the npm install.
# Re-running `npm install -g` re-extracts all 500+ packages (wiping our patches
# and native builds, which then all get redone), so this check is what makes
# re-runs of install.sh truly fast and idempotent. Compares against the PINNED
# version, not against the registry: `npm view` used to make a clean re-run fail
# with an obscure error whenever the network was down.
DSH_INSTALL_OK=false
if [ "$FORCE_REINSTALL" -eq 1 ]; then
    echo "  [INFO] --force-reinstall: re-extracting @deepseek-ai/dsh@$DSH_VERSION"
elif [ -f "$DSH_DIR/package.json" ]; then
    _installed_ver="$(node -p "require('$DSH_DIR/package.json').version" 2>/dev/null || true)"
    if [ "$_installed_ver" = "$DSH_VERSION" ]; then
        echo "  [SKIP] @deepseek-ai/dsh@$_installed_ver already installed (pinned) — skipping npm install"
        DSH_INSTALL_OK=true
    else
        echo "  [INFO] installed=${_installed_ver:-none} pinned=$DSH_VERSION — installing"
    fi
fi

if ! $DSH_INSTALL_OK; then
NPM_LOG_FILE="$(mktemp "${TMPDIR:-${PREFIX:-/data/data/com.termux/files/usr}/tmp}/dsh-npm-install.XXXXXX")"
trap 'rm -f "$NPM_LOG_FILE"' EXIT
for _registry in "${NPM_MIRRORS[@]}"; do
    : > "$NPM_LOG_FILE"
    # No `{ ...; }` group around the command: that made $! the PID of a bash
    # subshell, so the watchdog killed the subshell and left npm running as an
    # orphan, writing into the same global prefix while the next mirror's npm
    # started. $! must be npm itself.
    npm install -g --ignore-scripts "@deepseek-ai/dsh@$DSH_VERSION" \
        --registry="$_registry" \
        --foreground-scripts \
        --loglevel verbose \
        > >(tee "$NPM_LOG_FILE") 2>&1 &
    _npm_pid=$!

    # Watchdog: no output for NPM_INSTALL_TIMEOUT seconds => kill, next mirror
    _last_size=0 _stable_count=0
    while kill -0 "$_npm_pid" 2>/dev/null; do
        sleep 10
        _cur_size=$(stat -c %s "$NPM_LOG_FILE" 2>/dev/null || echo 0)
        if [ "$_cur_size" -eq "$_last_size" ]; then
            _stable_count=$((_stable_count + 1))
            _elapsed=$((_stable_count * 10))
            echo "  [INFO] No output for ${_elapsed}s (download stalled?)..."
            if [ "$_elapsed" -ge "$NPM_INSTALL_TIMEOUT" ]; then
                echo "  [ERROR] npm install produced no output for ${NPM_INSTALL_TIMEOUT}s — killing"
                echo "  [DIAG] Network check:"
                curl -sS --connect-timeout 5 -o /dev/null -w "    HTTP %{http_code} (%{time_total}s)" "$_registry" 2>&1 || echo "    UNREACHABLE"
                echo ""
                # Kill the children too: npm spawns worker processes that would
                # otherwise survive the parent and keep writing to the prefix.
                pkill -TERM -P "$_npm_pid" 2>/dev/null || true
                kill -TERM "$_npm_pid" 2>/dev/null || true
                sleep 2
                pkill -KILL -P "$_npm_pid" 2>/dev/null || true
                kill -KILL "$_npm_pid" 2>/dev/null || true
                wait "$_npm_pid" 2>/dev/null || true
                continue 2
            fi
        else
            _stable_count=0
        fi
        _last_size="$_cur_size"
    done

    if wait "$_npm_pid"; then
        DSH_INSTALL_OK=true
        break
    fi
done
fi

if ! $DSH_INSTALL_OK; then
    echo "  [ERROR] All registries failed. Last resort: default npm settings"
    npm install -g --ignore-scripts "@deepseek-ai/dsh@$DSH_VERSION" && DSH_INSTALL_OK=true
fi

if ! $DSH_INSTALL_OK; then
    echo "  [ERROR] npm install failed from all sources"
    echo "  Try manually: npm install -g --ignore-scripts @deepseek-ai/dsh@$DSH_VERSION"
    echo "  Or with mirror: npm install -g --ignore-scripts @deepseek-ai/dsh@$DSH_VERSION \\"
    echo "                    --registry=https://registry.npmmirror.com"
    exit 1
fi

DSH_PKGS="$DSH_DIR/node_modules/@deepseek-ai"
echo "  [OK] Package installed at: $DSH_DIR"

# ── Step 4: sharp WebAssembly fallback ──────────────────────────────────────
echo "==> [4/10] Installing sharp WebAssembly fallback..."
# MUST run before any shim is created. `npm install` inside the dsh directory
# runs reify(), which deletes every top-level package that is not part of dsh's
# dependency tree — including the hand-made platform shims created in the next
# steps. Running this last (as this script used to) silently removed the flock
# and ripgrep shims, so the following verify step failed and every re-run
# repeated the same cycle.
#   --no-save             do not write @img/* into dsh's package.json
#   --package-lock=false  do not create a package-lock.json inside the package
#   --ignore-scripts      sharp's own install scripts are pointless here
SHARP_OK=false
for _registry in "${NPM_MIRRORS[@]}"; do
    if (cd "$DSH_DIR" && npm install @img/sharp-wasm32 \
            --no-save --package-lock=false --ignore-scripts \
            --registry="$_registry" > /dev/null 2>&1); then
        SHARP_OK=true
        break
    fi
done
if $SHARP_OK; then
    echo "  [OK] @img/sharp-wasm32 installed."
else
    echo "  [WARN] Could not install @img/sharp-wasm32 — attachments/preview will not work."
    echo "         Retry later: pkg install -y nodejs-lts && bash install.sh"
fi

# ── Step 5: Apply Android source patches ────────────────────────────────────
echo "==> [5/10] Applying Android platform patches..."

# Critical patches abort on failure (see apply_critical_patch); the rest only
# degrade a feature and are reported as [FAIL] without stopping the install.
apply_patch "$REPO_DIR/patches/01-terminal-bash-android-shell.patch"         "$DSH_PKGS/dsh-terminal-bash" || true
apply_critical_patch "$REPO_DIR/patches/02-session-persistence-link-rename.patch" "$DSH_PKGS/dsh-session-persistence-jsonl"
apply_patch "$REPO_DIR/patches/03-subprocess-local-android.patch"             "$DSH_PKGS/dsh-subprocess-local" || true
apply_patch "$REPO_DIR/patches/04-native-command-termux-open.patch"           "$DSH_PKGS/dsh-native-command" || true
apply_patch "$REPO_DIR/patches/05-host-directory-picker-native-android.patch" "$DSH_PKGS/dsh-host-directory-picker-native" || true
apply_patch "$REPO_DIR/patches/06-workspace-archive-skip-session-known-check.patch" "$DSH_PKGS/dsh-workspace" || true
apply_patch "$REPO_DIR/patches/07-sandbox-local-proot-runner.patch"           "$DSH_PKGS/dsh-sandbox-local" || true
apply_patch "$REPO_DIR/patches/08-dsh-tool-fs-search-android-rg.patch"         "$DSH_PKGS/dsh-util-ripgrep" || true
apply_critical_patch "$REPO_DIR/patches/09-app-boot-expose-internals.patch"    "$DSH_PKGS/dsh-app-boot"
apply_patch "$REPO_DIR/patches/10-inspector-worker-expose-internals.patch"     "$DSH_PKGS/dsh-experimental-inspector" || true
apply_critical_patch "$REPO_DIR/patches/11-node-addon-system-flock-android.patch" "$DSH_PKGS/node-addon-system"

# ripgrep platform-package shim: @vscode/ripgrep resolves
# @vscode/ripgrep-${platform}-${arch}, which for Termux is
# @vscode/ripgrep-android-arm64 — a package that does not exist. Without it,
# the glob/grep tools fail with "ripgrep launch failed" in every fresh
# process. Create the shim (bin/rg -> system rg) so require.resolve() (the
# patched resolveRgPath in 08-*.patch) finds a binary. Idempotent.
RG_SHIM="$DSH_PKGS/../@vscode/ripgrep-android-arm64"
RG_SYSTEM="${RG_SYSTEM:-${PREFIX:-/data/data/com.termux/files/usr}/bin/rg}"
if [ -x "$RG_SYSTEM" ]; then
    if [ ! -f "$RG_SHIM/package.json" ]; then
        mkdir -p "$RG_SHIM/bin"
        cat > "$RG_SHIM/package.json" <<EOF
{
  "name": "@vscode/ripgrep-android-arm64",
  "version": "1.18.0",
  "description": "Termux shim: resolves rgPath to the system ripgrep ($RG_SYSTEM); @vscode/ripgrep has no android platform package.",
  "license": "MIT",
  "bin": { "rg": "bin/rg" }
}
EOF
        ln -sf "$RG_SYSTEM" "$RG_SHIM/bin/rg"
        echo "  [OK] ripgrep android shim -> $RG_SYSTEM"
    else
        echo "  [SKIP] ripgrep android shim already present"
    fi
else
    echo "  [WARN] system rg not found at $RG_SYSTEM — glob/grep tools need it (pkg install ripgrep)"
fi

# ── Step 6: Build native addons (koffi first — its statx() patch must be     ─
#            baked into the binary) ───────────────────────────────────────────
echo "==> [6/10] Building native addons..."

# node-gyp wrapper shipped with npm, for manual rebuilds
NODE_GYP_BIN="$(dirname "$(dirname "$(command -v npm)")")/lib/node_modules/npm/bin/node-gyp-bin"
if [ -d "$NODE_GYP_BIN" ]; then
    export PATH="$NODE_GYP_BIN:$PATH"
fi

# 5a. koffi — apply the statx() Android patch BEFORE compiling, then build.
KOFFI_DIR="$DSH_DIR/node_modules/koffi"
KOFFI_OUT="$KOFFI_DIR/build/koffi/android_arm64/koffi.node"
KOFFI_BUILD=false
KOFFI_RC=0
apply_patch "$REPO_DIR/patches/koffi-statx.patch" "$KOFFI_DIR" || KOFFI_RC=$?
if [ "$KOFFI_RC" -eq 2 ]; then
    echo "  [ERROR] Critical patch koffi-statx.patch could not be applied."
    echo "          Refusing to build an unpatched koffi; re-run with --force-reinstall."
    exit 1
elif [ "$KOFFI_RC" -eq 0 ]; then
    KOFFI_BUILD=true
elif [ ! -f "$KOFFI_OUT" ]; then
    KOFFI_BUILD=true
fi
if $KOFFI_BUILD; then
    echo "  -> Building koffi native lib (this takes a while)..."
    # Scrub CFLAGS/CXXFLAGS/CPPFLAGS: a user-level -D__ANDROID_API__ or other
    # define would leak into cmake via the env and break the build (bionic
    # availability checks vs. the android24 target).
    if (cd "$KOFFI_DIR" && env -u CFLAGS -u CXXFLAGS -u CPPFLAGS \
            node ./cnoke.cjs -P . -D src/koffi --prebuild --release); then
        echo "  [OK] koffi native lib built."
    else
        echo "  [ERROR] koffi build failed!"
        echo "  Common causes: missing cmake (pkg install cmake), missing"
        echo "  ndk-sysroot (pkg install ndk-sysroot), a CFLAGS/CXXFLAGS"
        echo "  override in your environment, or no network for the koffi"
        echo "  prebuild download."
        exit 1
    fi
else
    echo "  [SKIP] koffi already built with patched sources."
fi

# 5b. node-pty — compile against the Termux bionic sysroot.
PTY_DIR="$DSH_DIR/node_modules/node-pty"
if [ -f "$PTY_DIR/build/Release/pty.node" ]; then
    echo "  [SKIP] pty.node already built."
else
    echo "  -> Building node-pty (Termux bionic target)..."
    if (cd "$PTY_DIR" && env -u CFLAGS -u CXXFLAGS -u CPPFLAGS node scripts/prebuild.js); then
        echo "  [OK] node-pty prebuilt binary available."
    elif (cd "$PTY_DIR" && env -u CFLAGS -u CXXFLAGS -u CPPFLAGS node-gyp rebuild --nodedir="$NODE_GYP_CACHE"); then
        echo "  [OK] node-pty compiled."
    else
        echo "  [ERROR] node-pty build failed!"
        echo ""
        echo "  Common causes and fixes:"
        echo "  - Missing ndk-sysroot:  pkg install ndk-sysroot"
        echo "  - Missing binutils:     pkg install binutils"
        echo "  - Missing clang:        pkg install clang"
        echo "  - Missing node headers: rm -rf $NODE_GYP_CACHE && re-run install.sh"
        echo "  - android_ndk_path:     export GYP_DEFINES='android_ndk_path=' && retry"
        echo ""
        echo "  Last 20 lines of the build log:"
        # shellcheck disable=SC2086
        tail -20 "$PTY_DIR"/build/Release/obj.target/*.log 2>/dev/null || true
        exit 1
    fi
fi

# 5c. Restore the executable bit of node-pty's spawn helper (npm strips it).
SUB_DIR="$DSH_PKGS/dsh-subprocess-local"
if [ -f "$SUB_DIR/scripts/ensure-spawn-helper.mjs" ]; then
    (cd "$SUB_DIR" && node scripts/ensure-spawn-helper.mjs) && \
        echo "  [OK] subprocess spawn-helper restored (chmod 755)"
fi

# 5d. flock — compile the pure N-API flock addon for android-arm64 and drop it
#     into an android platform-package shim. The patched flock.js (patch 11)
#     require.resolve()s `@deepseek-ai/node-addon-system-android-arm64`; upstream
#     ships no such package, and Android bionic is neither glibc nor musl, so
#     the existing linux binaries cannot load. The source is self-contained
#     N-API (ABI-stable) and bionic implements flock(2), so a direct clang
#     compile against the cached node headers is sufficient.
FLOCK_SRC="$DSH_PKGS/node-addon-system/src/flock.c"
FLOCK_SHIM="$DSH_DIR/node_modules/@deepseek-ai/node-addon-system-android-arm64"
FLOCK_NODE="$FLOCK_SHIM/bin/system.node"
if [ -f "$FLOCK_NODE" ] && [ -f "$FLOCK_SHIM/package.json" ]; then
    echo "  [SKIP] flock system.node already built."
else
    echo "  -> Building flock native addon (android-arm64, pure N-API)..."
    if [ ! -f "$FLOCK_SRC" ]; then
        echo "  [ERROR] flock source missing: $FLOCK_SRC"
        exit 1
    fi
    mkdir -p "$FLOCK_SHIM/bin"
    if clang -shared -fPIC -O2 -o "$FLOCK_NODE" "$FLOCK_SRC" -I"$NODE_GYP_CACHE/include/node"; then
        chmod 755 "$FLOCK_NODE"
        cat > "$FLOCK_SHIM/package.json" <<EOF
{
  "name": "@deepseek-ai/node-addon-system-android-arm64",
  "version": "0.1.2",
  "description": "Termux shim: prebuilt N-API flock addon for android-arm64 (bionic); upstream @deepseek-ai/node-addon-system has no android platform package.",
  "license": "BSD-3-Clause",
  "os": ["android"],
  "cpu": ["arm64"]
}
EOF
        echo "  [OK] flock system.node -> $FLOCK_NODE"
    else
        echo "  [ERROR] flock build failed!"
        echo "  Common causes: missing clang (pkg install clang), missing node headers"
        echo "  (rm -rf $NODE_GYP_CACHE && re-run install.sh)."
        exit 1
    fi
fi

# ── Step 7: Install mobile-adaptive UI plugin ────────────────────────────────
echo "==> [7/10] Installing dsh-web-mobile (mobile-adaptive UI plugin)..."
# dsh-web-mobile by @mexiaosqwq: on narrow screens (<1024px) hides the sidebar
# rail and turns the directory into an overlay drawer, giving the conversation
# full width. Pure client plugin — no effect on desktop (>=1024px).
# https://github.com/mexiaosqwq/dsh-web-mobile
#
# `dsh plugin --profile web add ...` initializes the profile on first use, so
# there is no need to run `dsh web` beforehand. It forwards to pnpm, which must
# be on PATH — install it if missing.

DSH_HOME_DIR="${DSH_HOME:-$HOME/.dsh}"
WEB_PROFILE_DIR="$DSH_HOME_DIR/profiles/web"
PLUGIN_CMD="node --expose-internals $DSH_DIR/lib/bin.js plugin --profile web add github:mexiaosqwq/dsh-web-mobile"

if ! cmd_exists pnpm; then
    echo "  -> Installing pnpm (required by the dsh plugin manager)..."
    if npm install -g pnpm; then
        echo "  [OK] pnpm installed ($(command -v pnpm))"
    else
        echo "  [WARN] pnpm install failed — the plugin step will fail without it"
    fi
fi

if [ -f "$WEB_PROFILE_DIR/package.json" ] && grep -q "dsh-web-mobile" "$WEB_PROFILE_DIR/package.json" 2>/dev/null; then
    echo "  [SKIP] dsh-web-mobile already installed"
elif node --expose-internals "$DSH_DIR/lib/bin.js" plugin --profile web add github:mexiaosqwq/dsh-web-mobile 2>&1; then
    echo "  [OK] dsh-web-mobile installed"
else
    echo "  [WARN] dsh plugin add failed. Install it manually later with:"
    echo "    $PLUGIN_CMD"
fi

# dsh 0.3.0 起对 profile 插件做 exact-version 校验：有 engines.dsh 时只看它，
# 否则只检查 @deepseek-ai/dsh / @deepseek-ai/dsh-* 的 peer（忽略 cordis peer）。
# 按同一规则实际评估 dsh-web-mobile；只有确实不满足时才告警并给出显式豁免方法，
# 不再无条件授予精确版本豁免。
MOBILE_PKG="$WEB_PROFILE_DIR/node_modules/dsh-web-mobile/package.json"
if [ -f "$MOBILE_PKG" ]; then
    MOBILE_COMPAT="$(node -e '
const fs = require("node:fs");
const [pkgFile, runtime, dshDir] = process.argv.slice(1);
const semver = require(require.resolve("semver", { paths: [dshDir] }));
const pkg = JSON.parse(fs.readFileSync(pkgFile, "utf8"));
const engines = pkg.engines || {};
const unmet = {};
if (Object.hasOwn(engines, "dsh")) {
  if (typeof engines.dsh !== "string" || !engines.dsh.trim() || !semver.satisfies(runtime, engines.dsh, { includePrerelease: true })) unmet["engines.dsh"] = engines.dsh;
} else {
  for (const [name, range] of Object.entries(pkg.peerDependencies || {})) {
    if (name !== "@deepseek-ai/dsh" && !name.startsWith("@deepseek-ai/dsh-")) continue;
    const r = ["workspace:^", "workspace:~", "workspace:*"].includes(range) ? runtime : range;
    if (typeof range !== "string" || !range.trim() || !semver.satisfies(runtime, r, { includePrerelease: true })) unmet[name] = range;
  }
}
if (Object.keys(unmet).length) console.log("UNMET " + pkg.version + " " + JSON.stringify(unmet));
else console.log("OK " + pkg.version);
' "$MOBILE_PKG" "$DSH_VERSION" "$DSH_DIR" 2>/dev/null || true)"
    MOBILE_VER="${MOBILE_COMPAT#* }"
    MOBILE_VER="${MOBILE_VER%% *}"
    MOBILE_DETAIL="${MOBILE_COMPAT#* * }"
    case "$MOBILE_COMPAT" in
        OK\ *)
            echo "  [OK] dsh-web-mobile@$MOBILE_VER 的 dsh requirements 满足 $DSH_VERSION（无需豁免）"
            ;;
        UNMET\ *)
            echo "  [WARN] dsh-web-mobile@$MOBILE_VER 的 dsh requirements 不满足 $DSH_VERSION：${MOBILE_DETAIL:-$MOBILE_COMPAT}"
            echo "         若移动端布局异常，请更新插件，或显式接受风险："
            echo "         node --expose-internals \"$DSH_DIR/lib/bin.js\" plugin --profile web allow-version \"dsh-web-mobile@$MOBILE_VER\" --dsh-version \"$DSH_VERSION\" --accept-risk"
            ;;
        *)
            echo "  [WARN] 无法评估 dsh-web-mobile 与 $DSH_VERSION 的兼容性（semver 或 package.json 不可读）"
            ;;
    esac
fi

# ── Step 8: Verify environment ───────────────────────────────────────────────
echo "==> [8/10] Verifying environment..."
NODE_VER_CUR=$(node -v 2>/dev/null || echo "not found")
echo "  Node.js: $NODE_VER_CUR"
echo "  dsh dir: $DSH_DIR"

echo "  Native modules:"
_NATIVE_MISSING=false
if [ -f "$PTY_DIR/build/Release/pty.node" ]; then
    echo "    [OK] node-pty pty.node"
else
    echo "    [MISS] node-pty pty.node"
    _NATIVE_MISSING=true
fi
if [ -f "$KOFFI_OUT" ]; then
    echo "    [OK] koffi android_arm64 koffi.node"
else
    echo "    [MISS] koffi android_arm64 koffi.node"
    _NATIVE_MISSING=true
fi
if [ -f "$FLOCK_NODE" ]; then
    echo "    [OK] flock android-arm64 system.node"
else
    echo "    [MISS] flock android-arm64 system.node"
    _NATIVE_MISSING=true
fi
if [ -f "$RG_SHIM/package.json" ]; then
    echo "    [OK] ripgrep android shim"
else
    echo "    [WARN] ripgrep android shim missing (patch 08 falls back to system rg)"
fi
if $_NATIVE_MISSING; then
    echo ""
    echo "  [ERROR] Native modules are missing — the install is incomplete."
    echo "  Re-run install.sh; if it persists, capture the output above and"
    echo "  open an issue at https://github.com/y0u41/deepseek-harness-termux"
    exit 1
fi

echo "  Patches:"
for patch_file in "$REPO_DIR"/patches/*.patch; do
    name="$(basename "$patch_file")"
    # Strip the numeric prefix and extension, then map to the target package
    pkg_name="$(echo "$name" | sed -E 's/^[0-9]+-//; s/\.patch$//')"
    case "$pkg_name" in
        terminal-bash-android-shell)                dir="$DSH_PKGS/dsh-terminal-bash" ;;
        session-persistence-link-rename)            dir="$DSH_PKGS/dsh-session-persistence-jsonl" ;;
        subprocess-local-android)                   dir="$DSH_PKGS/dsh-subprocess-local" ;;
        native-command-termux-open)                 dir="$DSH_PKGS/dsh-native-command" ;;
        host-directory-picker-native-android)       dir="$DSH_PKGS/dsh-host-directory-picker-native" ;;
        workspace-archive-skip-session-known-check) dir="$DSH_PKGS/dsh-workspace" ;;
        sandbox-local-proot-runner)                 dir="$DSH_PKGS/dsh-sandbox-local" ;;
        dsh-tool-fs-search-android-rg)              dir="$DSH_PKGS/dsh-util-ripgrep" ;;
        app-boot-expose-internals)                  dir="$DSH_PKGS/dsh-app-boot" ;;
        inspector-worker-expose-internals)          dir="$DSH_PKGS/dsh-experimental-inspector" ;;
        koffi-statx)                                dir="$DSH_DIR/node_modules/koffi" ;;
        node-addon-system-flock-android)            dir="$DSH_PKGS/node-addon-system" ;;
        *) dir="" ;;
    esac
    if [ -n "$dir" ] && [ -d "$dir" ]; then
        if (cd "$dir" && patch -p1 --dry-run --reverse < "$patch_file" > /dev/null 2>&1); then
            echo "    [APPLIED] $name"
        else
            echo "    [NOT APPLIED] $name"
        fi
    else
        echo "    [SKIP] $name (package not found)"
    fi
done

# ── Step 9: Runtime smoke test ───────────────────────────────────────────────
echo "==> [9/10] Runtime smoke test..."
if (cd "$DSH_DIR" && node -e "require('node-pty'); process.exit(0)" 2>/dev/null); then
    echo "  node-pty: OK"
else
    echo "  node-pty: LOAD FAILED (trying with --expose-internals)"
    if (cd "$DSH_DIR" && node --expose-internals -e "require('node-pty'); process.exit(0)" 2>/dev/null); then
        echo "  node-pty: OK (with --expose-internals)"
    else
        echo "  [WARN] node-pty fails to load even with --expose-internals"
        echo "  This may affect the terminal plugin, but other features may work."
    fi
fi

# koffi loads?
if (cd "$DSH_DIR" && node -e "require('koffi'); process.exit(0)" 2>/dev/null); then
    echo "  koffi: OK"
else
    echo "  [WARN] koffi fails to load — FFI features (file dialogs, etc.) may not work"
fi

# flock (session write lease) — android-arm64 N-API addon via the platform shim
_FLOCK_SMOKE="$(mktemp "${TMPDIR:-${PREFIX:-/data/data/com.termux/files/usr}/tmp}/dsh-flock.XXXXXX")"
_FLOCK_OUT="$(cd "$DSH_DIR" && node --input-type=module -e "import { tryLockExclusive } from '@deepseek-ai/node-addon-system/flock'; import { openSync, closeSync } from 'node:fs'; const fd = openSync('$_FLOCK_SMOKE', 'w'); await tryLockExclusive(fd); closeSync(fd); console.log('ok')" 2>/dev/null || true)"
if grep -q ok <<<"$_FLOCK_OUT"; then
    echo "  flock: OK"
else
    echo "  [WARN] flock android-arm64 addon failed — session writes may fail"
fi
rm -f "$_FLOCK_SMOKE"

# Sandbox smoke test: verify proot runner is active for Android
echo "  bash sandbox:"
if [ "$(uname -o)" = "Android" ] && command -v proot >/dev/null 2>&1; then
    SANDBOX_TEST=$(node --expose-internals -e "
const { LocalSandboxProvider } = require('$DSH_DIR/node_modules/@deepseek-ai/dsh-sandbox-local');
console.log('loaded');
" 2>&1)
    if grep -q "loaded" <<<"$SANDBOX_TEST"; then
        echo "    proot runner: registered"
    else
        echo "    proot runner: module load issue"
    fi
else
    echo "    (non-Android or proot missing — skipped)"
fi

# ── Make `dsh` usable directly (no manual alias needed) ─────────────────────
# 1) Patch the installed bin.js shebang so npm's own `dsh` bin always runs
#    with --expose-internals (required by HMR) — works in ANY shell, even
#    inside scripts. Same trick the prebuilt (Plan B) packages use.
DSH_BIN_JS="$DSH_DIR/lib/bin.js"
if [ -f "$DSH_BIN_JS" ] && ! grep -q -- "--expose-internals" <<<"$(head -1 "$DSH_BIN_JS")"; then
    NODE_BIN="$(command -v node)"
    { printf '#!%s --expose-internals\n' "$NODE_BIN"; tail -n +2 "$DSH_BIN_JS"; } > "$DSH_BIN_JS.new"
    mv "$DSH_BIN_JS.new" "$DSH_BIN_JS"
    chmod +x "$DSH_BIN_JS"   # the .new rewrite drops +x under umask — restore it
    echo "  [OK] patched $DSH_BIN_JS shebang (--expose-internals)"
else
    echo "  [OK] dsh bin.js shebang already has --expose-internals"
fi

# 2) Belt-and-suspenders: append a `dsh` alias to the user's shell rc
#    WITHOUT overwriting it (the shebang patch covers re-extracted bin.js
#    cases; the alias covers every interactive shell). Creates the rc file
#    if it does not exist yet, so the alias is always persisted.
_DSH_ALIAS="alias dsh='node --expose-internals \$(npm root -g)/@deepseek-ai/dsh/lib/bin.js'"
_RC_FILE=""
if [ -f "$HOME/.bashrc" ]; then
    _RC_FILE="$HOME/.bashrc"
elif [ -n "${SHELL:-}" ] && [ "${SHELL##*/}" = "zsh" ] && [ -f "$HOME/.zshrc" ]; then
    _RC_FILE="$HOME/.zshrc"
else
    _RC_FILE="$HOME/.bashrc"
    touch "$_RC_FILE"   # ensure the alias is actually persisted
fi
if grep -q "alias dsh=" "$_RC_FILE" 2>/dev/null; then
    echo "  [SKIP] dsh alias already present in $_RC_FILE"
else
    echo "$_DSH_ALIAS" >> "$_RC_FILE"
    echo "  [OK] Appended to $_RC_FILE:"
    echo "    $_DSH_ALIAS"
    echo "  [INFO] Run 'source $_RC_FILE' once (or open a new session) to activate,"
    echo "  [INFO] then you can just type: dsh web"
fi
echo ""
echo "  (Your existing shell config was never overwritten.)"
echo ""

# ── Final gate: prove that dsh actually starts ──────────────────────────────
# Everything above can pass while the install is still unusable (a missing
# boot patch only shows up when dsh loads its plugin host). This is the one
# check that matches reality, so it is the last thing before "complete".
echo "==> Verifying dsh starts..."
if (cd "$DSH_DIR" && node --expose-internals ./lib/bin.js --version > /dev/null 2>&1); then
    echo "  [OK] dsh --version"
else
    echo ""
    echo "  [ERROR] dsh does not start. The install is NOT usable."
    echo "          Re-run install.sh and read the patch section above; if it"
    echo "          reports [FAIL] patches, the pinned dsh version has drifted."
    echo "          See troubleshooting.md > problem 1."
    exit 1
fi

echo ""
echo "==> Installation complete!"
echo ""
echo "Now run:  dsh web"

