#!/bin/bash
# Build the A50 kernel from nothing but this repository.
#
# Fetches the upstream kernel and the toolchain at the exact commits pinned in
# kernel/source.lock, applies this port's patch series, builds, and reports the
# sha256 of every artifact. Nothing device-specific is baked into the container
# image - the pin is the only thing that decides what comes out.
#
#   ./build/build-kernel.sh [--profile base|full] [--firmware DIR]
#                           [--out DIR] [--jobs N] [--keep-src]
#
# Inside the container image built from build/Dockerfile:
#   docker run --rm -v "$PWD:/src" a50-halium-build ./build/build-kernel.sh
#
# PROFILES. There is one kernel source and one pin; the profile decides which
# patches and Kconfig go on top of it.
#
#   base  kernel/patches/ only - four patches. This is what CI builds and what
#         kernel/expected-artifacts.sha256 gates. Image 074aad86.
#
#   full  base plus five patches from kernel/patches-experimental/ and three
#         Kconfig additions: the ABOX firmware built in, RFKILL, and the anbox
#         binder devices. Needs --firmware DIR. Image 04b2442d.
#
# Which one a port wants:
#
#   Ubuntu Touch  full   - it needs all of it: Bluetooth, the audio DSP
#                          firmware, and Waydroid's own binder domain
#   Droidian      base   - historically. `full` is a superset and everything
#                          it adds is either an improvement there (Bluetooth,
#                          the audio firmware) or inert (the fingerprint mask
#                          layer defaults off, the anbox nodes go unused), so
#                          the split is not deliberate. It has simply never
#                          been boot-tested under Droidian.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$REPO_ROOT/out"
JOBS=""                 # empty until the pin is read; see BUILD_JOBS below
KEEP_SRC=0
PROFILE=base
FW_DIR=""
APPARMOR=""
ABOX_FREEZER_ISOLATION=0
WATCHDOG_FREEZER_FIX=0
USB_OTG_SLEEP_FIX=0
USB_OTG_CORE_REINIT=0
WIFI_SLEEP_FIX=0
USB_CONFIGFS_FIX=0
BLUETOOTH_PROTOCOLS=0
USB_SUPPLY_EVENTS=0
USB_PULLUP_STATE_FIX=0
PIDFD_WAIT=0
RUNTIME_FIRMWARE=0
LLVM_IAS_BUILD=0
SYSTEMPART=0
STANDARD_MTP=0
LLVM_BUILD_FIXES=0
LINKER_FROM=

while [ $# -gt 0 ]; do
    case "$1" in
        --out)      OUT_DIR="$2"; shift 2 ;;
        --jobs)     JOBS="$2"; shift 2 ;;
        --keep-src) KEEP_SRC=1; shift ;;
        --profile)  PROFILE="$2"; shift 2 ;;
        --firmware) FW_DIR="$2"; shift 2 ;;
        --bluetooth-protocols) BLUETOOTH_PROTOCOLS=1; shift ;;
        --usb-supply-events) USB_SUPPLY_EVENTS=1; shift ;;
        --usb-pullup-state-fix) USB_PULLUP_STATE_FIX=1; shift ;;
        --pidfd-wait) PIDFD_WAIT=1; shift ;;
        --runtime-firmware) RUNTIME_FIRMWARE=1; shift ;;
        --llvm-ias) LLVM_IAS_BUILD=1; shift ;;
        --systempart) SYSTEMPART=1; shift ;;
        --standard-mtp) STANDARD_MTP=1; shift ;;
        --llvm-build-fixes) LLVM_BUILD_FIXES=1; shift ;;
        --linker-from) LINKER_FROM="$2"; shift 2 ;;
        --usb-configfs-fix) USB_CONFIGFS_FIX=1; shift ;;
        --wifi-sleep-fix) WIFI_SLEEP_FIX=1; shift ;;
        --usb-otg-core-reinit) USB_OTG_CORE_REINIT=1; shift ;;
        --usb-otg-sleep-fix) USB_OTG_SLEEP_FIX=1; shift ;;
        --watchdog-freezer-fix) WATCHDOG_FREEZER_FIX=1; shift ;;
        --abox-freezer-isolation) ABOX_FREEZER_ISOLATION=1; shift ;;
        --apparmor) APPARMOR="$2"; shift 2 ;;
        *) echo "E: unknown argument: $1" >&2; exit 2 ;;
    esac
done

[ "$USB_OTG_CORE_REINIT" = 0 ] || [ "$USB_OTG_SLEEP_FIX" = 1 ] || {
    echo "E: --usb-otg-core-reinit requires --usb-otg-sleep-fix" >&2; exit 2; }

# The AppArmor ladder (experiment 008's appendix). Each value is one rung and
# changes the Image hash; the manifest records which rung was built. The
# source tree caches the vendor build.sh, so switching rungs requires a clean
# source volume - the checks below refuse rather than silently reuse.
case "$APPARMOR" in
    "") ;;
    step1|step2|step3|ubports)
        [ -f "$REPO_ROOT/build/apply-apparmor-$APPARMOR.py" ] || {
            echo "E: build/apply-apparmor-$APPARMOR.py is missing." >&2; exit 2; } ;;
    *) echo "E: --apparmor must be step1, step2, step3 or ubports, not '$APPARMOR'." >&2
       echo "E: step1 = compiled in, SELinux stays default (a boot probe)." >&2
       echo "E: step2 = step1 + AppArmor as the default LSM (the risky rung)." >&2
       exit 2 ;;
esac

case "$PROFILE" in
    base) ;;
    full) [ -n "$FW_DIR" ] || [ "$RUNTIME_FIRMWARE" = 1 ] || {
              echo "E: --profile full needs --firmware DIR." >&2
              echo "E: eight proprietary Samsung blobs are compiled into this" >&2
              echo "E: kernel; get them with build/extract-vendor-firmware.sh" >&2
              echo "E: run on your own device." >&2
              exit 2; } ;;
    *)    echo "E: --profile must be 'base' or 'full', not '$PROFILE'" >&2; exit 2 ;;
esac

[ "$BLUETOOTH_PROTOCOLS" = 0 ] || [ "$PROFILE" = full ] || {
    echo 'E: --bluetooth-protocols requires the full Bluetooth configuration.' >&2; exit 2; }

# The five extra patches of the full profile, in the order they are applied.
# Order is part of the artifact: changing it changes the Image hash.
EXTRA_PATCHES="misc-open-scope-and-tracing abox-fixup-helper-dai-guard \
bluetooth-linux-stack bluetooth-hci-sock-restore decon-force-mask-layer rt-standard-no-group-helpers \
fimc-is-clear-vctx-on-close fimc-is-sensor-open-race fimc-is-group-stop-semaphore \
security-hook-default"

# The eight blobs CONFIG_EXTRA_FIRMWARE compiles in. The ABOX DSP asks for
# calliope_sram.bin at t=1.43s and this device has no filesystem of any kind
# until t=2.08s, so built-in firmware is the only source available in time.
FIRMWARE="calliope_sram.bin calliope_dram.bin calliope_iva.bin tfadsp.bin \
AP_AUDIO_SLSI.bin APBargeIn_AUDIO_SLSI.bin APBiBF_AUDIO_SLSI.bin Tfa9872.cnt"

# --runtime-firmware: nothing proprietary is built in; ABOX retries loading its
# firmware from the vendor partition (firmware_class.path) once it is mounted.
[ "$RUNTIME_FIRMWARE" = 0 ] || [ "$PROFILE" = full ] || {
    echo "E: --runtime-firmware applies to --profile full" >&2; exit 2; }
[ "$RUNTIME_FIRMWARE" = 0 ] || FIRMWARE=""
if [ "$PROFILE" = full ]; then
    for f in $FIRMWARE; do
        [ -f "$FW_DIR/$f" ] || { echo "E: missing firmware blob: $FW_DIR/$f" >&2; exit 1; }
    done
fi

# --- read the pin -----------------------------------------------------------
LOCK="$REPO_ROOT/kernel/source.lock"
[ -r "$LOCK" ] || { echo "E: $LOCK not readable" >&2; exit 1; }
# Only KEY=VALUE lines; comments and blanks ignored. Values are not quoted in
# the file, so read them rather than sourcing it as shell.
lock_get() {
    local key="$1" val
    val="$(grep -E "^${key}=" "$LOCK" | head -1 | cut -d= -f2-)"
    [ -n "$val" ] || { echo "E: $key missing from $LOCK" >&2; exit 1; }
    printf '%s' "$val"
}

KERNEL_REPO="$(lock_get KERNEL_REPO)"
KERNEL_COMMIT="$(lock_get KERNEL_COMMIT)"
TOOLCHAIN_REPO="$(lock_get TOOLCHAIN_REPO)"
TOOLCHAIN_BRANCH="$(lock_get TOOLCHAIN_BRANCH)"
TOOLCHAIN_COMMIT="$(lock_get TOOLCHAIN_COMMIT)"
BUILD_DEVICE="$(lock_get BUILD_DEVICE)"
BUILD_VARIANT="$(lock_get BUILD_VARIANT)"
BOOT_PARTITION_BYTES="$(lock_get BOOT_PARTITION_BYTES)"
SOURCE_DATE_EPOCH="$(lock_get SOURCE_DATE_EPOCH)"
KBUILD_BUILD_USER="$(lock_get KBUILD_BUILD_USER)"
KBUILD_BUILD_HOST="$(lock_get KBUILD_BUILD_HOST)"
BUILD_JOBS="$(lock_get BUILD_JOBS)"

# Parallelism comes from the pin, not from the build machine, because this
# kernel links with LTO and LLVM's LTO codegen can partition differently at
# different job counts - which changes the emitted code and the artifact hash.
# --jobs still overrides, for a quick local compile, but then the result is not
# comparable with anything else and the script says so.
if [ -n "$JOBS" ] && [ "$JOBS" != "$BUILD_JOBS" ]; then
    echo "W: building with -j$JOBS instead of the pinned -j$BUILD_JOBS."
    echo "W: the resulting Image is NOT comparable to a pinned build's hash."
else
    JOBS="$BUILD_JOBS"
fi

# The pin above does NOT reach the compiler by itself, and this took reading
# the vendor build.sh to find: its BUILD_KERNEL() declares
#   local JOBS; JOBS="$(nproc --all)"
# which shadows this script's exported JOBS unconditionally, for every build,
# regardless of what --jobs or BUILD_JOBS say. The -j actually passed to make
# is always nproc --all on whatever machine is running this container.
#
# 074aad86... has so far reproduced on GitHub Actions' public-repo runners and
# on a local 4-vCPU Docker Desktop only because both happen to report 4 cores
# - the same number as the pin. That is coincidence, not enforcement, so make
# it loud rather than let a differently-sized machine silently drift the hash
# and have nothing catch it.
ACTUAL_NPROC="$(nproc --all)"
if [ "$ACTUAL_NPROC" != "$BUILD_JOBS" ]; then
    echo "E: this machine reports nproc --all=$ACTUAL_NPROC, but the kernel tree's" >&2
    echo "E: own build.sh always builds with -j\$(nproc --all), ignoring the" >&2
    echo "E: BUILD_JOBS=$BUILD_JOBS pin (it shadows JOBS as a local variable - see the" >&2
    echo "E: comment above). Building here would use -j$ACTUAL_NPROC, not -j$BUILD_JOBS," >&2
    echo "E: and per the LTO note above that is not guaranteed to hash-match a" >&2
    echo "E: pinned build. Constrain this machine/container to $BUILD_JOBS CPUs" >&2
    echo "E: (e.g. 'docker run --cpus=$BUILD_JOBS ...') and re-run." >&2
    exit 1
fi

SRC="$REPO_ROOT/kernel/src"
TOOLCHAIN="$SRC/toolchain"

echo "I: kernel    $KERNEL_REPO @ $KERNEL_COMMIT"
echo "I: toolchain $TOOLCHAIN_REPO @ $TOOLCHAIN_COMMIT"
echo "I: building  -d $BUILD_DEVICE -v $BUILD_VARIANT with -j$JOBS"

# --- kernel source at the pinned commit -------------------------------------
if [ ! -d "$SRC/.git" ]; then
    # A fresh a50-ksrc volume is mounted exactly here and cannot be removed
    # ("Device or resource busy"); the rm is for a stale plain directory.
    rm -rf "$SRC" 2>/dev/null || true
    mkdir -p "$SRC"
    git -C "$SRC" init -q
    git -C "$SRC" remote add origin "$KERNEL_REPO"
    # Fetching one commit by sha keeps this to a single tree instead of the
    # whole history. GitHub allows it; a host that does not will need the
    # branch fetched instead.
    if ! git -C "$SRC" fetch -q --depth 1 origin "$KERNEL_COMMIT" 2>/dev/null; then
        # Upstream can disappear, go private, or rewrite history. KERNEL_MIRROR
        # is our own fork of it and already contains this exact commit, so the
        # build survives that without the pin changing meaning.
        KERNEL_MIRROR="$(grep -E '^KERNEL_MIRROR=' "$LOCK" | head -1 | cut -d= -f2- || true)"
        [ -n "$KERNEL_MIRROR" ] || {
            echo "E: could not fetch $KERNEL_COMMIT from $KERNEL_REPO, and no KERNEL_MIRROR is set." >&2
            exit 1
        }
        echo "W: upstream fetch failed - falling back to the mirror $KERNEL_MIRROR"
        git -C "$SRC" remote set-url origin "$KERNEL_MIRROR"
        git -C "$SRC" fetch -q --depth 1 origin "$KERNEL_COMMIT"
    fi
    git -C "$SRC" checkout -q FETCH_HEAD
fi

ACTUAL="$(git -C "$SRC" rev-parse HEAD)"
if [ "$ACTUAL" != "$KERNEL_COMMIT" ]; then
    echo "E: kernel source is at $ACTUAL, not the pinned $KERNEL_COMMIT" >&2
    echo "E: delete $SRC and re-run." >&2
    exit 1
fi

# --- this port's patch series ------------------------------------------------
# Applied to the working tree, not committed, so the checked-out commit stays
# verifiable against the pin above.
#
# The list is built here rather than by globbing a directory that the build
# mutates. An earlier version of the full profile COPIED the experimental
# patches into kernel/patches/ and relied on the glob picking them up. That
# left the repository dirty mid-build and hid a real bug, where the series was
# applied after the step that needed it and only worked because a previous run
# had left the tree patched.
PATCH_LIST=""
for p in "$REPO_ROOT"/kernel/patches/*.patch; do
    [ -e "$p" ] || continue
    PATCH_LIST="$PATCH_LIST $p"
done
if [ "$PROFILE" = full ]; then
    for name in $EXTRA_PATCHES; do
        p="$REPO_ROOT/kernel/patches-experimental/$name.patch"
        [ -f "$p" ] || { echo "E: missing patch: $p" >&2; exit 1; }
        PATCH_LIST="$PATCH_LIST $p"
    done
fi

# The sentinel records the profile. Without that, a source tree already
# patched for `base` would be silently reused for a `full` build and produce a
# kernel that is neither.
if [ "$APPARMOR" = ubports ]; then
    for name in apparmor-socket-mediation apparmor-unix-mediation socket-security-lsm-pointer; do
        p="$REPO_ROOT/kernel/patches-experimental/$name.patch"
        [ -f "$p" ] || { echo "E: missing patch: $p" >&2; exit 1; }
        PATCH_LIST="$PATCH_LIST $p"
    done
fi
if [ "$ABOX_FREEZER_ISOLATION" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/abox-freezer-isolation.patch"
fi
if [ "$WATCHDOG_FREEZER_FIX" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/watchdog-freezer-preserve-state.patch"
fi
if [ "$USB_OTG_SLEEP_FIX" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/usb-otg-system-sleep.patch"
fi
if [ "$USB_OTG_CORE_REINIT" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/usb-otg-core-reinit.patch"
fi
if [ "$WIFI_SLEEP_FIX" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/wifi-system-sleep.patch"
fi
if [ "$USB_CONFIGFS_FIX" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/usb-configfs-standard-linking.patch"
fi
if [ "$BLUETOOTH_PROTOCOLS" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/bluetooth-standard-protocols.patch"
fi
if [ "$USB_SUPPLY_EVENTS" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/usb-supply-cable-events.patch"
fi
if [ "$USB_PULLUP_STATE_FIX" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/dwc3-pullup-state-before-pm.patch"
fi
if [ "$RUNTIME_FIRMWARE" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/abox-firmware-retry.patch"
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/tfa98xx-firmware-retry.patch"
fi
# --llvm-ias: assemble .S with clang's integrated assembler (as the UBports
# tools do) instead of GNU as; the vendor build.sh inherits LLVM_IAS.
if [ "$LLVM_IAS_BUILD" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/arm64-lib-weak-mem-ias.patch"
    export LLVM_IAS=1
fi
# --llvm-build-fixes: the old kernel branch's LLVM=1 build commits (Makefile,
# vdso32, tzdev, firmware asm include, thread_info, setlocalversion, tfa9872),
# isolated to test whether they cause the conventional-build hang.
if [ "$LLVM_BUILD_FIXES" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/llvm-build-fixes.patch"
fi
if [ "$PIDFD_WAIT" = 1 ]; then
    PATCH_LIST="$PATCH_LIST $REPO_ROOT/kernel/patches-experimental/waitid-pidfd.patch"
fi
SENTINEL="$SRC/.a50-patched"
PATCH_PROFILE="$PROFILE"
[ "$PROFILE" != full ] || PATCH_PROFILE=full-native-realtime-helpers
[ "$APPARMOR" != ubports ] || PATCH_PROFILE="$PATCH_PROFILE-apparmor-ubports"
[ "$ABOX_FREEZER_ISOLATION" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-abox-freezer-isolation"
[ "$WATCHDOG_FREEZER_FIX" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-watchdog-freezer-fix"
[ "$USB_OTG_SLEEP_FIX" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-usb-otg-sleep-fix"
[ "$USB_OTG_CORE_REINIT" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-usb-otg-core-reinit"
[ "$WIFI_SLEEP_FIX" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-wifi-sleep-fix"
[ "$USB_CONFIGFS_FIX" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-usb-configfs-fix"
[ "$BLUETOOTH_PROTOCOLS" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-bluetooth-protocols"
[ "$USB_SUPPLY_EVENTS" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-usb-supply-events"
[ "$USB_PULLUP_STATE_FIX" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-usb-pullup-state-fix"
[ "$PIDFD_WAIT" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-pidfd-wait"
[ "$RUNTIME_FIRMWARE" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-runtime-firmware"
[ "$LLVM_IAS_BUILD" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-llvm-ias"
[ "$SYSTEMPART" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-systempart"
[ "$STANDARD_MTP" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-standard-mtp"
[ "$LLVM_BUILD_FIXES" = 0 ] || PATCH_PROFILE="$PATCH_PROFILE-llvm-build-fixes"
if [ -e "$SENTINEL" ]; then
    was="$(cat "$SENTINEL" 2>/dev/null || echo unknown)"
    if [ "$was" != "$PATCH_PROFILE" ]; then
        echo "E: $SRC is already patched for profile '$was', not '$PATCH_PROFILE'." >&2
        echo "E: delete it and re-run - patches cannot be un-applied reliably." >&2
        exit 1
    fi
    echo "I: source already patched for profile '$PATCH_PROFILE'"
else
    for p in $PATCH_LIST; do
        echo "I: applying $(basename "$p")"
        if [ "$(basename "$p")" = apparmor-socket-mediation.patch ]; then
            # The Samsung tree omits this upstream build-artifact ignore file.
            # Keep the upstream patch intact; exclude only that metadata hunk.
            git -C "$SRC" apply --whitespace=nowarn --exclude=security/apparmor/.gitignore "$p"
        else
            git -C "$SRC" apply --whitespace=nowarn "$p"
        fi
    done
    printf '%s' "$PATCH_PROFILE" > "$SENTINEL"
fi

# --- full profile: firmware and the extra Kconfig ---------------------------
if [ "$PROFILE" = full ]; then
    # CONFIG_EXTRA_FIRMWARE_DIR is hardcoded to "firmware" by firmware/Makefile,
    # i.e. relative to the kernel source root.
    mkdir -p "$SRC/firmware"
    for f in $FIRMWARE; do cp "$FW_DIR/$f" "$SRC/firmware/"; done
    echo "I: installed $(echo $FIRMWARE | wc -w) firmware blobs into the kernel tree"

    # Appended to the same generated config set kernel/patches/0002 writes.
    # That anchor only exists once 0002 has been applied, which is why this
    # runs after the patch loop and not before it.
    python3 "$REPO_ROOT/build/apply-full-kconfig.py" "$SRC/build.sh" "$FIRMWARE"
fi

# --- AppArmor ladder rung (optional, experiment 008's appendix) ---------------
# Same injection point as the full-profile Kconfig: the vendor build.sh's
# generated config block. Each rung is a distinct kernel - recorded in the
# manifest - and switching rungs on a reused source volume is refused above.
if [ -n "$APPARMOR" ]; then
    if grep -q "CONFIG_SECURITY_APPARMOR=y" "$SRC/build.sh" 2>/dev/null; then
        echo "E: $SRC/build.sh already carries AppArmor options from an earlier run." >&2
        echo "E: remove the source volume (docker volume rm a50-ksrc) to switch rungs." >&2
        exit 1
    fi
    python3 "$REPO_ROOT/build/apply-apparmor-$APPARMOR.py" "$SRC/build.sh"
fi

# --- systempart (optional) ---------------------------------------------------
# S-Boot ignores the boot image header command line, so the Halium "partition"
# layout's systempart= has to be compiled in. Only for the system-partition
# layout: with it, the initramfs prefers the partition over /data/ubuntu.img.
if [ "$SYSTEMPART" = 1 ]; then
    python3 - "$SRC/build.sh" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "systemd.unified_cgroup_hierarchy=0\"'"
new = "systemd.unified_cgroup_hierarchy=0 systempart=/dev/disk/by-partlabel/system\"'"
if new not in s:
    assert s.count(old) == 1, "CONFIG_CMDLINE line not found exactly once"
    open(p, 'w').write(s.replace(old, new))
print("I: CONFIG_CMDLINE carries systempart=/dev/disk/by-partlabel/system")
PY
fi

# --- standard MTP driver (optional) ------------------------------------------
# Samsung's f_mtp_samsung.c creates /dev/usb_mtp_gadget with private ioctls.
# Ubuntu Touch's mtp-server needs the standard f_mtp.c (/dev/mtp_usb), which
# the Makefile builds when this option is off.
if [ "$STANDARD_MTP" = 1 ]; then
    python3 - "$SRC/build.sh" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
anchor = '} >> "$BUILD_CONFIG_DIR/$BUILD_DEVICE_TMP_CONFIG"'
line = '    echo "# CONFIG_USB_ANDROID_SAMSUNG_MTP is not set"\n'
if line not in s:
    assert s.count(anchor) == 1, "config block not found exactly once"
    open(p, 'w').write(s.replace(anchor, line + anchor))
print("I: standard MTP gadget driver selected")
PY
fi

# --- toolchain at the pinned commit ------------------------------------------
# build.sh runs `git pull` on this directory when it already exists. Leaving it
# on a DETACHED HEAD makes that pull fail harmlessly ("You are not currently on
# a branch") instead of quietly advancing the toolchain mid-build.
if [ ! -d "$TOOLCHAIN/.git" ]; then
    rm -rf "$TOOLCHAIN"
    git clone -q --single-branch -b "$TOOLCHAIN_BRANCH" "$TOOLCHAIN_REPO" "$TOOLCHAIN"
    git -C "$TOOLCHAIN" checkout -q --detach "$TOOLCHAIN_COMMIT"
fi

TC_ACTUAL="$(git -C "$TOOLCHAIN" rev-parse HEAD)"
if [ "$TC_ACTUAL" != "$TOOLCHAIN_COMMIT" ]; then
    echo "E: toolchain is at $TC_ACTUAL, not the pinned $TOOLCHAIN_COMMIT" >&2
    exit 1
fi

# --- linker override (bisect only) -------------------------------------------
# --linker-from DIR: link with DIR/bin/ld.lld (e.g. Google's prebuilt clang that
# the UBports tools use) while compiling with the pinned Proton clang. Separates
# compiler from linker in the conventional-kernel hang. Never for releases.
if [ -n "$LINKER_FROM" ]; then
    [ -x "$LINKER_FROM/bin/ld.lld" ] || { echo "E: no $LINKER_FROM/bin/ld.lld" >&2; exit 1; }
    ln -sfn "$LINKER_FROM/bin/ld.lld" "$TOOLCHAIN/bin/ld.lld"
    echo "I: linker overridden: $("$TOOLCHAIN/bin/ld.lld" --version | head -1)"
fi

# --- make the build deterministic --------------------------------------------
# Without this section two builds of the same pin differ, and the sha256 sums
# below would record noise rather than mean anything. Each export closes one
# measured source of drift:
#
#   SOURCE_DATE_EPOCH / KBUILD_BUILD_TIMESTAMP
#       the kernel compiles its build date into the banner in compile.h.
#   KBUILD_BUILD_USER / KBUILD_BUILD_HOST
#       otherwise the builder's own username and hostname are compiled in.
#       upstream build.sh only sets these when BUILD_KERNEL_CI is true, which
#       is not the path this script uses.
#   GITHUB_RUN_NUMBER
#       upstream's SET_LOCALVERSION interpolates it into LOCALVERSION for the
#       default branch, so the string lands in the kernel version. Docker does
#       not pass host environment through, but pin it rather than rely on that.
export SOURCE_DATE_EPOCH
export KBUILD_BUILD_USER KBUILD_BUILD_HOST
export KBUILD_BUILD_TIMESTAMP="$(date -u -d "@$SOURCE_DATE_EPOCH" '+%a %b %e %H:%M:%S UTC %Y')"
export GITHUB_RUN_NUMBER=0

# Harmless side effect worth knowing about: upstream build.sh reports its own
# elapsed time as now minus BUILD_DATE, and patch 0004 pins BUILD_DATE to
# SOURCE_DATE_EPOCH. So a successful build ends by announcing something like
# "Kernel build took 6963h:02m:06s" - that is the age of the pin, not a hang.
# Measured 2026-09-01: 6963h02m is exactly 2025-11-14T20:09Z to the build time.

# The ramdisk is an uncompressed newc cpio built straight from a directory in
# the source tree, so every file's mtime is baked into it and would otherwise
# be whenever the checkout happened. Ordering and inode numbering are handled
# by kernel/patches/0003.
find "$SRC/tools/make/ramdisk" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +

# --- build -------------------------------------------------------------------
cd "$SRC"
export JOBS
./build.sh -d "$BUILD_DEVICE" -v "$BUILD_VARIANT"

if [ "$PROFILE" = full ]; then
    grep -qx '# CONFIG_RT_GROUP_SCHED is not set' "$SRC/.config" || {
        echo 'E: full profile must disable realtime cgroup scheduling for systemd/Halium.' >&2; exit 1;
    }
fi

if [ "$STANDARD_MTP" = 1 ] && ! grep -qx "# CONFIG_USB_ANDROID_SAMSUNG_MTP is not set" "$SRC/.config"; then
    echo "E: --standard-mtp did not reach the kernel config." >&2; exit 1
fi

# --- collect and check --------------------------------------------------------
# `build.sh -v recovery` produces out/Image and nothing else. Assembling a
# bootable image from it needs an initramfs, which is distro-specific and
# therefore lives downstream (a50-droidian's scripts/build/02-build-boot-image.sh).
# What this repository is responsible for is the kernel, reproducibly.
mkdir -p "$OUT_DIR"
[ -e "$SRC/out/Image" ] || { echo "E: build produced no out/Image" >&2; exit 1; }
cp "$SRC/out/Image" "$OUT_DIR/Image"
# Not a `[ ... ] && cp` one-liner: under `set -e` that exits the script when the
# file is absent, because the whole list is the command being tested.
if [ -e "$SRC/System.map" ]; then
    cp "$SRC/System.map" "$OUT_DIR/System.map"
fi

# The Image is the bulk of the eventual boot image, so an oversized one is
# worth catching here rather than after a silent dd truncation on the device.
IMAGE_SIZE="$(stat -c%s "$OUT_DIR/Image")"
echo "I: Image is $IMAGE_SIZE bytes (the boot partition holds $BOOT_PARTITION_BYTES in total,"
echo "I: and the packaged boot image must also fit a ramdisk inside that)"
if [ "$IMAGE_SIZE" -gt "$BOOT_PARTITION_BYTES" ]; then
    echo "E: the kernel Image alone exceeds the boot partition; no ramdisk could fit." >&2
    exit 1
fi

( cd "$OUT_DIR" && sha256sum Image | tee sha256sums.txt )

cat > "$OUT_DIR/build-manifest.txt" <<MANIFEST
kernel_repo=$KERNEL_REPO
kernel_commit=$KERNEL_COMMIT
toolchain_repo=$TOOLCHAIN_REPO
toolchain_commit=$TOOLCHAIN_COMMIT
build_device=$BUILD_DEVICE
build_variant=$BUILD_VARIANT
profile=$PROFILE
apparmor=${APPARMOR:-no}
abox_freezer_isolation=$ABOX_FREEZER_ISOLATION
watchdog_freezer_fix=$WATCHDOG_FREEZER_FIX
usb_otg_sleep_fix=$USB_OTG_SLEEP_FIX
usb_otg_core_reinit=$USB_OTG_CORE_REINIT
wifi_sleep_fix=$WIFI_SLEEP_FIX
usb_configfs_fix=$USB_CONFIGFS_FIX
bluetooth_protocols=$BLUETOOTH_PROTOCOLS
usb_supply_events=$USB_SUPPLY_EVENTS
usb_pullup_state_fix=$USB_PULLUP_STATE_FIX
pidfd_wait=$PIDFD_WAIT
runtime_firmware=$RUNTIME_FIRMWARE
llvm_ias=$LLVM_IAS_BUILD
systempart=$SYSTEMPART
standard_mtp=$STANDARD_MTP
llvm_build_fixes=$LLVM_BUILD_FIXES
linker_from=$LINKER_FROM
rt_group_sched=$(if grep -q "^CONFIG_RT_GROUP_SCHED=y$" "$SRC/.config"; then echo y; else echo n; fi)
patches=$(for p in $PATCH_LIST; do basename "$p"; done | tr "
" " ")
image_bytes=$IMAGE_SIZE
built_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
MANIFEST

echo "I: artifacts in $OUT_DIR"
[ "$KEEP_SRC" = 1 ] || echo "I: source kept at $SRC (delete it to force a clean re-fetch)"
