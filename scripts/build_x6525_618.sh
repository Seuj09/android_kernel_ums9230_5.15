#!/usr/bin/env bash
set -euo pipefail

# Infinix Smart 8 / Hot 40i / FreeYond M5A (UMS9230 / T606) - Linux 6.18.68 GKI M2+M3 Builder
# Expected workspace layout:
#   $ROOT_DIR/common   -> Seuj09/android_kernel_ums9230_5.15 (branch x6525-6.18)
#   $ROOT_DIR/modules  -> symlink or copy of companion repo's bsp/modules (branch x6525-6.18)
#   $CLANG_DIR         -> AOSP android17-release clang-r596125 directory

ROOT_DIR="${ROOT_DIR:-$(cd "$(dirname "$0")/../.." && pwd)}"
KERNEL_DIR="${KERNEL_DIR:-$ROOT_DIR/common}"
MODULES_DIR="${MODULES_DIR:-$ROOT_DIR/modules}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/out}"
DIST_DIR="${DIST_DIR:-$ROOT_DIR/dist}"
CLANG_DIR="${CLANG_DIR:-$ROOT_DIR/clang}"
MKDTBOIMG="${MKDTBOIMG:-$ROOT_DIR/tools/mkdtboimg.py}"
LTO_MODE="${LTO_MODE:-full}"
CLANG_AUTOFDO_PROFILE="${CLANG_AUTOFDO_PROFILE:-}"
USE_CCACHE="${USE_CCACHE:-0}"
DTBO_ONLY="${DTBO_ONLY:-0}"
JOBS="${JOBS:-$(nproc)}"

export PATH="$CLANG_DIR/bin:$PATH"
export ARCH=arm64
export SUBARCH=arm64
export LLVM=1
export LLVM_IAS=1
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-Helix}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-Tweaked}"

# Unisoc BSP environment variables required by in-tree DT & external Kbuilds
# Keep BSP_KERNEL_VERSION="kernel5.15" so companion Kbuild relative paths resolve cleanly.
export BSP_KERNEL_VERSION="kernel5.15"
export BSP_BUILD_DT_OVERLAY="y"
export BSP_BUILD_ANDROID_OS="y"
export BSP_BUILD_FAMILY="qogirl6"
export BSP_MODULE_DISP_VERSION="ums9230"
export BSP_BOARD_NAME="ums9230_x6525"
export BSP_DTBO="ums9230-x6525-overlay"
export TARGET_BOARD_PLATFORM="ums9230"
export TARGET_BUILD_VARIANT="userdebug"
export MALI_PLATFORM_NAME="qogirl6"
export BSP_BOARD_CAMERA_MODULE_ISP_VERSION="isp2.6"
export BSP_BOARD_CAMERA_MODULE_ISP_ADAPT_VERSION="qogirl6"
export BSP_BOARD_CAMERA_MODULE_CPP_VERSION="lite_r6p0"
export BSP_BOARD_CAMERA_MODULE_CSI_VERSION="receiver_r3p1"
export BSP_BOARD_CAMERA_MODULE_DVFS="qogirl6"
export BSP_BOARD_CAMERA_MODULE_VSP_ADAPT_VERSION="qogirl6"
export BSP_KERNEL_BUILD_CONFIG="build.config.gki.aarch64.ums9230_"

if [ "$USE_CCACHE" = "1" ] && command -v ccache >/dev/null 2>&1; then
  CC_BIN="ccache clang"
  HOSTCC_BIN="ccache clang"
  HOSTCXX_BIN="ccache clang++"
else
  CC_BIN="clang"
  HOSTCC_BIN="clang"
  HOSTCXX_BIN="clang++"
fi

MAKE_FLAGS=(
  "O=$OUT_DIR"
  "ARCH=arm64"
  "LLVM=1"
  "LLVM_IAS=1"
  "CC=$CC_BIN"
  "LD=ld.lld"
  "AR=llvm-ar"
  "NM=llvm-nm"
  "OBJCOPY=llvm-objcopy"
  "OBJDUMP=llvm-objdump"
  "STRIP=llvm-strip"
  "HOSTCC=$HOSTCC_BIN"
  "HOSTCXX=$HOSTCXX_BIN"
  "KCFLAGS=-D__ANDROID_COMMON_KERNEL__"
  "DTC_FLAGS=-@"
  "LOCALVERSION="
)

if [ -n "$CLANG_AUTOFDO_PROFILE" ] && [ -f "$CLANG_AUTOFDO_PROFILE" ]; then
  echo "=== AutoFDO profile detected: $CLANG_AUTOFDO_PROFILE ==="
  MAKE_FLAGS+=("CLANG_AUTOFDO_PROFILE=$CLANG_AUTOFDO_PROFILE")
fi

mkdir -p "$OUT_DIR" "$DIST_DIR"/{boot,dtb,dtbo,vendor_dlkm,modules/all,modules/vendor_boot,modules/vendor_dlkm,logs}

VER="$(awk -F'= ' '/^VERSION =/{print $2; exit}' "$KERNEL_DIR/Makefile")"
PL="$(awk -F'= ' '/^PATCHLEVEL =/{print $2; exit}' "$KERNEL_DIR/Makefile")"
SL="$(awk -F'= ' '/^SUBLEVEL =/{print $2; exit}' "$KERNEL_DIR/Makefile")"
EXPECTED_KREL="${VER}.${PL}.${SL}-Helix-Tweaked-v1.0"

# Wire built-in ReSukiSU (KernelSU) into drivers/kernelsu before config/build
if [ -d "$KERNEL_DIR/ReSukiSU/kernel" ]; then
  echo "=== [0/6] Wiring built-in ReSukiSU into drivers/kernelsu ==="
  ln -sfn ../ReSukiSU/kernel "$KERNEL_DIR/drivers/kernelsu"
  if ! grep -q 'kernelsu' "$KERNEL_DIR/drivers/Makefile"; then
    echo 'obj-$(CONFIG_KSU) += kernelsu/' >> "$KERNEL_DIR/drivers/Makefile"
  fi
  if ! grep -q 'drivers/kernelsu/Kconfig' "$KERNEL_DIR/drivers/Kconfig"; then
    sed -i '$i source "drivers/kernelsu/Kconfig"' "$KERNEL_DIR/drivers/Kconfig"
  fi
fi

echo "=== [1/6] Configuring kernel (gki_defconfig + sprd_gki_x6525_618.fragment, target=$EXPECTED_KREL, LTO=$LTO_MODE, CCACHE=$USE_CCACHE) ==="
cd "$KERNEL_DIR"
scripts/kconfig/merge_config.sh -O "$OUT_DIR" -m -r \
  arch/arm64/configs/gki_defconfig \
  arch/arm64/configs/sprd_gki_x6525_618.fragment

case "$LTO_MODE" in
  none)
    scripts/config --file "$OUT_DIR/.config" \
      -d LTO_CLANG_FULL -d LTO_CLANG_THIN -e LTO_NONE \
      -d CFI -d CFI_CLANG -d SHADOW_CALL_STACK
    ;;
  thin)
    scripts/config --file "$OUT_DIR/.config" \
      -d LTO_CLANG_FULL -e LTO_CLANG_THIN -d LTO_NONE \
      -d CFI -d CFI_CLANG -d SHADOW_CALL_STACK
    ;;
  full)
    scripts/config --file "$OUT_DIR/.config" \
      -e LTO_CLANG_FULL -d LTO_CLANG_THIN -d LTO_NONE \
      -d CFI -d CFI_CLANG -d SHADOW_CALL_STACK
    ;;
  *)
    echo "ERROR: Unsupported LTO_MODE='$LTO_MODE' (expected none|thin|full)" >&2
    exit 1
    ;;
esac

# Enforce 6.18 M1 invariants: C Binder, no Rust, no KVM/pKVM, no module sig protect, no BTF/WERROR
scripts/config --file "$OUT_DIR/.config" \
  -d RUST \
  -d RUST_FW_LOADER_ABSTRACTIONS \
  -d RUST_INLINE_HELPERS \
  -e ANDROID_BINDER_IPC \
  -e ANDROID_BINDERFS \
  -d ANDROID_BINDER_IPC_RUST \
  -e ASHMEM \
  -d VIRTUALIZATION \
  -d KVM \
  -d MTK_GZVM \
  -d TRIM_UNUSED_KSYMS \
  -d MODULE_SIG_FORCE \
  -d MODULE_SIG_ALL \
  -d MODULE_SIG_PROTECT \
  -d DEBUG_INFO_BTF \
  -d GENDWARFKSYMS \
  -d WERROR \
  -e PSTORE \
  -e PSTORE_RAM \
  -e PSTORE_CONSOLE \
  -e PSTORE_PMSG

if [ -n "$CLANG_AUTOFDO_PROFILE" ] && [ -f "$CLANG_AUTOFDO_PROFILE" ]; then
  scripts/config --file "$OUT_DIR/.config" -e AUTOFDO_CLANG
else
  scripts/config --file "$OUT_DIR/.config" \
    -d AUTOFDO_CLANG \
    -e DEBUG_INFO_NONE \
    -d DEBUG_INFO \
    -d DEBUG_INFO_DWARF5 \
    -d DEBUG_INFO_DWARF4 \
    -d DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT \
    -d DEBUG_INFO_COMPRESSED_ZSTD
fi

make "${MAKE_FLAGS[@]}" olddefconfig

echo "=== [2/6] Building DTBs first (fail-fast) then Image, Image.lz4, Image.gz, and in-tree modules ==="
make "${MAKE_FLAGS[@]}" -j"$JOBS" dtbs

if [ "$DTBO_ONLY" = "1" ]; then
  echo "=== [DTBO_ONLY=1] Fast packaging & verifying DTB + DTBO only ==="
  cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-base.dtb" "$DIST_DIR/dtb/"
  cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-x6525-overlay.dtbo" "$DIST_DIR/dtbo/"
  cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-x6528-overlay.dtbo" "$DIST_DIR/dtbo/"
  cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-x6528b-overlay.dtbo" "$DIST_DIR/dtbo/"
  cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-m5a-overlay.dtbo" "$DIST_DIR/dtbo/"
  BASE_DTB="$DIST_DIR/dtb/ums9230-base.dtb"
  DTBO_FILE="$DIST_DIR/dtbo/ums9230-x6525-overlay.dtbo"
  DTBO_X6528="$DIST_DIR/dtbo/ums9230-x6528-overlay.dtbo"
  DTBO_X6528B="$DIST_DIR/dtbo/ums9230-x6528b-overlay.dtbo"
  DTBO_M5A="$DIST_DIR/dtbo/ums9230-m5a-overlay.dtbo"
  if [ -f "$MKDTBOIMG" ]; then
    python3 "$MKDTBOIMG" create "$DIST_DIR/dtb/dtb-vendor_boot.img" --page_size=2048 "$BASE_DTB" --id=0x0 --rev=0x0
    python3 "$MKDTBOIMG" create "$DIST_DIR/dtbo/dtbo-single.img" --page_size=2048 "$DTBO_FILE" --id=0x00001900 --rev=0x0
    MULTI_ARGS=()
    for idx in $(seq 0 20); do
      case "$idx" in
        1|19)  MULTI_ARGS+=("$DTBO_X6528"  "--id=0x0"        "--rev=0x0") ;;
        2|18)  MULTI_ARGS+=("$DTBO_X6528B" "--id=0x0"        "--rev=0x0") ;;
        13|17) MULTI_ARGS+=("$DTBO_M5A"    "--id=0x00001100" "--rev=0x0") ;;
        *)     MULTI_ARGS+=("$DTBO_FILE"   "--id=0x00001900" "--rev=0x0") ;;
      esac
    done
    python3 "$MKDTBOIMG" create "$DIST_DIR/dtbo/dtbo-x6525-multi.img" --page_size=2048 "${MULTI_ARGS[@]}"
  fi
  for ovl in "$DTBO_FILE" "$DTBO_X6528" "$DTBO_X6528B" "$DTBO_M5A"; do
    fdtoverlay -i "$BASE_DTB" -o "$OUT_DIR/merged_$(basename "$ovl").dtb" "$ovl"
    echo "fdtoverlay merge PASS: $(basename "$ovl")"
  done
  (cd "$DIST_DIR" && sha256sum dtb/* dtbo/* > SHA256SUMS.txt)
  exit 0
fi

make "${MAKE_FLAGS[@]}" -j"$JOBS" Image Image.lz4 Image.gz modules

KREL="$(make -s "${MAKE_FLAGS[@]}" kernelrelease)"
echo "Built kernel release: $KREL"
if [ "$KREL" != "$EXPECTED_KREL" ]; then
  echo "ERROR: Unexpected kernelrelease '$KREL' (expected exact '$EXPECTED_KREL')" >&2
  exit 1
fi
case "$KREL" in
  *-dirty*|*+*)
    echo "ERROR: Dirty/unclean kernelrelease '$KREL' (must not contain '-dirty' or '+')" >&2
    exit 1
    ;;
esac

cp -v "$OUT_DIR/arch/arm64/boot/Image" "$DIST_DIR/boot/"
cp -v "$OUT_DIR/arch/arm64/boot/Image.lz4" "$DIST_DIR/boot/"
cp -v "$OUT_DIR/arch/arm64/boot/Image.gz" "$DIST_DIR/boot/"
cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-base.dtb" "$DIST_DIR/dtb/"
cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-x6525-overlay.dtbo" "$DIST_DIR/dtbo/"
cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-x6528-overlay.dtbo" "$DIST_DIR/dtbo/"
cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-x6528b-overlay.dtbo" "$DIST_DIR/dtbo/"
cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-m5a-overlay.dtbo" "$DIST_DIR/dtbo/"

echo "=== [3/6] Installing in-tree modules ==="
STAGING_DIR="$OUT_DIR/modules_staging"
rm -rf "$STAGING_DIR"
make "${MAKE_FLAGS[@]}" INSTALL_MOD_PATH="$STAGING_DIR" INSTALL_MOD_STRIP=1 modules_install

echo "=== [4/6] Building M2+M3 external Unisoc 6.18 modules (universal UMS9230 stack, zero runtime patching) ==="
find "$MODULES_DIR" -name '*.ko' -delete 2>/dev/null || true

# Full universal M2 external modules in strict dependency order for KBUILD_EXTRA_SYMBOLS accumulation
REQUIRED_EXT_MODULES=(
  # Core DMA-BUF heaps & Display
  "kernel5.15/dmabufheap"
  "kernel5.15/display/gsp"
  "kernel5.15/display/dispc"
  # Touchscreens (vendor_boot)
  "kernel5.15/touchscreen/odm/omnivision_tcm"
  "kernel5.15/touchscreen/novatek_nt36528_spi"
  "kernel5.15/touchscreen/odm/focaltech_touch"
  # Universal Fingerprint (Goodix + Silead + Microarray)
  "kernel5.15/input/fingerprint/goodix"
  "kernel5.15/input/fingerprint/silead"
  "kernel5.15/microarray"
  # WCN / Wi-Fi / Bluetooth / FM / GNSS (unisoc_wcn_bsp first)
  "kernel5.15/wcn/bsp/unisoc_wcn_bsp"
  "kernel5.15/wcn/bluetooth/driver"
  "kernel5.15/wcn/gnss/unisoc_gnss/gnss_common_ctl"
  "kernel5.15/wcn/gnss/unisoc_gnss/gnss_dbg"
  "kernel5.15/wcn/gnss/unisoc_gnss/gnss_pmnotify_ctl"
  "kernel5.15/wcn/fm/driver"
  "kernel5.15/wcn/wlan/wlan_combo"
  # Camera power/DVFS + Video VPU/JPG
  "common/camera/power"
  "common/camera/mmdvfs"
  "kernel5.15/video/sprd-vsp-power"
  "kernel5.15/video/sprd-vpu"
  "kernel5.15/video/sprd-jpg"
  # Full Audio stack (25 modules in symbol export order)
  "kernel5.15/audio/sprd_audio/audiomem"
  "kernel5.15/audio/sprd_audio/agdsp_pd"
  "kernel5.15/audio/sprd_audio/audiosipc"
  "kernel5.15/audio/sprd_audio/audiodvfs"
  "kernel5.15/audio/sprd_audio/audio_pipe"
  "kernel5.15/audio/sprd_audio/audiodspdump"
  "kernel5.15/audio/sprd_audio/audiocpboot"
  "kernel5.15/audio/sprd_audio/mcdt/mcdt_r2p0"
  "kernel5.15/audio/sprd_audio/audiopipe"
  "kernel5.15/audio/sprd_audio/usb_offload"
  "kernel5.15/audio/sprd/codec/sprd/sipa_drv_3_1_10/driver"
  "kernel5.15/audio/sprd/codec/sprd/sipa_drv_3_1_10/tuning"
  "kernel5.15/audio/sprd/machine/sprd_card"
  "kernel5.15/audio/sprd/platform/platform_routing"
  "kernel5.15/audio/sprd/platform/deepbuffer"
  "kernel5.15/audio/sprd/platform/dmaengine_pcm"
  "kernel5.15/audio/sprd/platform/compr_2stage_dma"
  "kernel5.15/audio/sprd/dai/vbc/v4/vbc_dai"
  "kernel5.15/audio/sprd/dai/vbc/v4/fe_dai"
  "kernel5.15/audio/sprd/codec/dummy-codec"
  "kernel5.15/audio/sprd/codec/sprd/sc2730/power_dev"
  "kernel5.15/audio/sprd/codec/sprd/sc2730/power"
  "kernel5.15/audio/sprd/codec/sprd/sc2730/codec"
  "kernel5.15/audio/sprd/codec/sprd/pdm_r2p0"
  "kernel5.15/audio/sprd/codec/sprd/ucp1301"
  # Camera CPP, Flashlight, Sensor & ISP2.6 Core
  "common/camera/cpp"
  "common/camera/flash/flash_drv"
  "common/camera/flash/aw36515"
  "common/camera/flash/ocp8137"
  "common/camera/flash/ocp81375"
  "common/camera/sensor"
  "common/camera/core"
)

EXTRA_SYMVERS=""
BUILT_EXT=()

build_ext_mod() {
  local rel="$1"
  local mod_path="$MODULES_DIR/$rel"
  local safe_name="${rel//\//_}"
  local log_file="$DIST_DIR/logs/ext_${safe_name}.log"

  if [ ! -d "$mod_path" ]; then
    echo "ERROR: Missing required M2 module directory: $mod_path" >&2
    return 1
  fi

  echo "--- Building M2 external module: $rel ---"
  rm -f "$mod_path"/*.mod.c "$mod_path"/*.mod.o "$mod_path"/*.mod
  local extra_kcflags=""
  if [[ "$rel" == *sipa_drv_3_1_10* ]]; then
    extra_kcflags="KCFLAGS=-D__ANDROID_COMMON_KERNEL__ -Wno-frame-larger-than"
  fi
  local cmd=(
    make "${MAKE_FLAGS[@]}"
    -j"$JOBS"
    "M=$mod_path"
    "KBUILD_EXTRA_SYMBOLS=$EXTRA_SYMVERS"
    ${extra_kcflags:+"$extra_kcflags"}
    modules
  )
  if "${cmd[@]}" >"$log_file" 2>&1; then
    make "${MAKE_FLAGS[@]}" "M=$mod_path" "KBUILD_EXTRA_SYMBOLS=$EXTRA_SYMVERS" \
      INSTALL_MOD_PATH="$STAGING_DIR" INSTALL_MOD_STRIP=1 modules_install >>"$log_file" 2>&1 || true
    if [ -f "$mod_path/Module.symvers" ]; then
      EXTRA_SYMVERS="$EXTRA_SYMVERS $mod_path/Module.symvers"
    fi
    BUILT_EXT+=("$rel")
    echo "[OK] $rel"
  else
    echo "[FAIL] $rel (last 40 lines):" >&2
    tail -n 40 "$log_file" >&2
    return 1
  fi
}

for m in "${REQUIRED_EXT_MODULES[@]}"; do
  build_ext_mod "$m"
done

# Build Mali GPU (kernel5.15/gpu/natt/mali) with qogirl6 platform Kbuild variables (Tier-2 900 MHz @ 850mV OC + safe 850 MHz fallback)
echo "--- Building M2+M3 Mali GPU (kernel5.15/gpu/natt/mali) ---"
MALI_DIR="$MODULES_DIR/kernel5.15/gpu/natt/mali"
MALI_LOG="$DIST_DIR/logs/ext_gpu_natt_mali.log"
if [ ! -d "$MALI_DIR" ]; then
  echo "ERROR: Missing Mali directory: $MALI_DIR" >&2
  exit 1
fi
rm -f "$MALI_DIR"/*.mod.c "$MALI_DIR"/*.mod.o "$MALI_DIR"/*.mod \
  "$MALI_DIR/hw_access/backend/mali_kbase_hw_access_model_linux.o"
if make "${MAKE_FLAGS[@]}" -j"$JOBS" \
  "M=$MALI_DIR" \
  "CONFIG_MALI_MIDGARD=m" \
  "CONFIG_MALI_REAL_HW=y" \
  "CONFIG_MALI_NO_MALI=n" \
  "CONFIG_MALI_DEVFREQ=y" \
  "CONFIG_MALI_DUMP_KATOM=y" \
  "CONFIG_MALI_TRACE_POWER_GPU_WORK_PERIOD=y" \
  "CONFIG_MALI_PLATFORM_NAME=qogirl6" \
  "CONFIG_MALI_BOARD_PLATFORM=ums9230" \
  "CONFIG_TARGET_BOARD=ums9230_x6525" \
  "EXTRA_CFLAGS=-DCONFIG_MALI_REAL_HW=1 -DCONFIG_MALI_DEVFREQ=1 -DCONFIG_MALI_DUMP_KATOM=1 -DCONFIG_MALI_TRACE_POWER_GPU_WORK_PERIOD=1" \
  "KBUILD_EXTRA_SYMBOLS=$EXTRA_SYMVERS" \
  modules >"$MALI_LOG" 2>&1; then
  make "${MAKE_FLAGS[@]}" "M=$MALI_DIR" \
    INSTALL_MOD_PATH="$STAGING_DIR" INSTALL_MOD_STRIP=1 modules_install >>"$MALI_LOG" 2>&1 || true
  if [ -f "$MALI_DIR/Module.symvers" ]; then
    EXTRA_SYMVERS="$EXTRA_SYMVERS $MALI_DIR/Module.symvers"
  fi
  BUILT_EXT+=("kernel5.15/gpu/natt/mali")
  echo "[OK] kernel5.15/gpu/natt/mali"
else
  echo "[FAIL] Mali build failed (last 40 lines):" >&2
  tail -n 40 "$MALI_LOG" >&2
  exit 1
fi

grep -q ' pulsecore_register_touch_ops$' "$OUT_DIR/System.map" ||
  { echo "Gate: Dar-Link symbol missing from vmlinux" >&2; exit 1; }
TOUCH_KO="$(find "$STAGING_DIR" -name 'omnivision_tcm-modules.ko' | head -n1)"
[ -n "$TOUCH_KO" ] && grep -q pulsecore_register_touch_ops "$TOUCH_KO" ||
  { echo "Gate: omnivision_tcm lacks Dar-Link hooks (apply the modules patch)" >&2; exit 1; }

echo "=== [5/6] Packaging DTB/DTBO images & verified M1 module partitions ==="
BASE_DTB="$DIST_DIR/dtb/ums9230-base.dtb"
DTBO_FILE="$DIST_DIR/dtbo/ums9230-x6525-overlay.dtbo"
DTBO_X6528="$DIST_DIR/dtbo/ums9230-x6528-overlay.dtbo"
DTBO_X6528B="$DIST_DIR/dtbo/ums9230-x6528b-overlay.dtbo"
DTBO_M5A="$DIST_DIR/dtbo/ums9230-m5a-overlay.dtbo"
if [ -f "$MKDTBOIMG" ]; then
  python3 "$MKDTBOIMG" create "$DIST_DIR/dtb/dtb-vendor_boot.img" \
    --page_size=2048 \
    "$BASE_DTB" --id=0x0 --rev=0x0
  python3 "$MKDTBOIMG" create "$DIST_DIR/dtbo/dtbo-single.img" \
    --page_size=2048 \
    "$DTBO_FILE" --id=0x00001900 --rev=0x0
  MULTI_ARGS=()
  for idx in $(seq 0 20); do
    case "$idx" in
      1|19)  MULTI_ARGS+=("$DTBO_X6528"  "--id=0x0"        "--rev=0x0") ;;
      2|18)  MULTI_ARGS+=("$DTBO_X6528B" "--id=0x0"        "--rev=0x0") ;;
      13|17) MULTI_ARGS+=("$DTBO_M5A"    "--id=0x00001100" "--rev=0x0") ;;
      *)     MULTI_ARGS+=("$DTBO_FILE"   "--id=0x00001900" "--rev=0x0") ;;
    esac
  done
  python3 "$MKDTBOIMG" create "$DIST_DIR/dtbo/dtbo-x6525-multi.img" \
    --page_size=2048 \
    "${MULTI_ARGS[@]}"
fi

# Collect all built .ko files flat into dist/modules/all and strip debug sections
rm -f "$DIST_DIR/modules/all"/*.ko "$DIST_DIR/modules/vendor_boot"/* "$DIST_DIR/modules/vendor_dlkm"/*
find "$STAGING_DIR/lib/modules/$KREL" -name '*.ko' -exec cp -f {} "$DIST_DIR/modules/all/" \;
for ext_rel in "${REQUIRED_EXT_MODULES[@]}" "kernel5.15/gpu/natt/mali"; do
  find "$MODULES_DIR/$ext_rel" -name '*.ko' -exec cp -f {} "$DIST_DIR/modules/all/" \;
done
for ko in "$DIST_DIR/modules/all"/*.ko; do
  [ -f "$ko" ] && llvm-strip --strip-debug "$ko" || true
done

# Drop aggressive Unisoc hang-panic debug watchdogs if present
rm -f "$DIST_DIR/modules/all/native_hang_monitor.ko" \
      "$DIST_DIR/modules/all/sprd_aphang.ko" \
      "$DIST_DIR/modules/all/shutdown_detect.ko"

# Trim unused non-UMS9230 stock GKI desktop/VM/WPAN/CAN/CoreSight/PCIe/NFC modules
# from vendor_dlkm so vendor_dlkm.img stays well under FreeYond M5A's 7,290,880 B cap
# while keeping 100% of UMS9230, WCN/BT/Wi-Fi, Audio, Camera, NTFS3, USB/OTG, and VPN modules.
rm -f \
  "$DIST_DIR/modules/all/tipc.ko" \
  "$DIST_DIR/modules/all/tipc_diag.ko" \
  "$DIST_DIR/modules/all/thunderbolt.ko" \
  "$DIST_DIR/modules/all/netfs.ko" \
  "$DIST_DIR/modules/all/9pnet.ko" \
  "$DIST_DIR/modules/all/9pnet_fd.ko" \
  "$DIST_DIR/modules/all/ieee802154.ko" \
  "$DIST_DIR/modules/all/mac802154.ko" \
  "$DIST_DIR/modules/all/ieee802154_socket.ko" \
  "$DIST_DIR/modules/all/ieee802154_6lowpan.ko" \
  "$DIST_DIR/modules/all/6lowpan.ko" \
  "$DIST_DIR/modules/all/nhc_udp.ko" \
  "$DIST_DIR/modules/all/nhc_mobility.ko" \
  "$DIST_DIR/modules/all/nhc_fragment.ko" \
  "$DIST_DIR/modules/all/nhc_routing.ko" \
  "$DIST_DIR/modules/all/nhc_dest.ko" \
  "$DIST_DIR/modules/all/nhc_ipv6.ko" \
  "$DIST_DIR/modules/all/nhc_hop.ko" \
  "$DIST_DIR/modules/all/coresight.ko" \
  "$DIST_DIR/modules/all/coresight-etm4x.ko" \
  "$DIST_DIR/modules/all/coresight-trbe.ko" \
  "$DIST_DIR/modules/all/coresight-replicator.ko" \
  "$DIST_DIR/modules/all/coresight-funnel.ko" \
  "$DIST_DIR/modules/all/nfc.ko" \
  "$DIST_DIR/modules/all/macsec.ko" \
  "$DIST_DIR/modules/all/can.ko" \
  "$DIST_DIR/modules/all/can-dev.ko" \
  "$DIST_DIR/modules/all/can-bcm.ko" \
  "$DIST_DIR/modules/all/can-raw.ko" \
  "$DIST_DIR/modules/all/can-gw.ko" \
  "$DIST_DIR/modules/all/slcan.ko" \
  "$DIST_DIR/modules/all/vcan.ko" \
  "$DIST_DIR/modules/all/virtio_pci.ko" \
  "$DIST_DIR/modules/all/virtio_console.ko" \
  "$DIST_DIR/modules/all/virtio_blk.ko" \
  "$DIST_DIR/modules/all/virtio_balloon.ko" \
  "$DIST_DIR/modules/all/vmw_vsock_virtio_transport.ko" \
  "$DIST_DIR/modules/all/virtio_pci_modern_dev.ko" \
  "$DIST_DIR/modules/all/virtio_pci_legacy_dev.ko" \
  "$DIST_DIR/modules/all/vcpu_stall_detector.ko" \
  "$DIST_DIR/modules/all/wwan.ko" \
  "$DIST_DIR/modules/all/dwc_pcie_pmu.ko" \
  "$DIST_DIR/modules/all/open-dice.ko" \
  "$DIST_DIR/modules/all/gnss.ko" \
  "$DIST_DIR/modules/all/cctrng.ko"

# Partition modules into vendor_boot (M2+M3 universal transitive closure) and vendor_dlkm,
# topologically sort all modules.load* files, generate depmod metadata, and run Gate-2 verification.
export DIST_DIR OUT_DIR KREL KERNEL_DIR EXPECTED_KREL LTO_MODE
python3 - <<'PYEOF'
import os, re, shutil, struct, subprocess, collections, sys

dist = os.environ["DIST_DIR"]
out_dir = os.environ["OUT_DIR"]
krel = os.environ["KREL"]
kdir = os.environ["KERNEL_DIR"]
exp_krel = os.environ["EXPECTED_KREL"]

all_dir = f"{dist}/modules/all"
vb_dir = f"{dist}/modules/vendor_boot"
vd_dir = f"{dist}/modules/vendor_dlkm"

all_mods = sorted(f for f in os.listdir(all_dir) if f.endswith(".ko"))
assert all_mods, "No .ko modules found in dist/modules/all!"

name_to_file = {f[:-3].replace("-", "_"): f for f in all_mods}
mod_deps = {}
vermagics = set()

for f in all_mods:
    out = subprocess.check_output(["modinfo", f"{all_dir}/{f}"], text=True, stderr=subprocess.DEVNULL)
    deps = []
    vm = None
    for line in out.splitlines():
        if line.startswith("vermagic:"):
            vm = line.split(":", 1)[1].strip()
        elif line.startswith("depends:"):
            raw = line.split(":", 1)[1].strip()
            if raw:
                deps = [d.strip() for d in raw.split(",") if d.strip()]
    mod_deps[f] = deps
    vermagics.add(vm)

assert len(vermagics) == 1, f"Multiple vermagics found: {vermagics}"
vm_str = next(iter(vermagics)) or ""
assert vm_str.startswith(f"{exp_krel} "), f"Unexpected module vermagic: {vm_str!r} (expected prefix {exp_krel!r})"
assert "-dirty" not in vm_str and "+" not in vm_str, f"Unclean module vermagic: {vm_str!r}"

# M1 vendor_boot seed patterns (X6525 Core SoC + early sprd_trng + Display + omnivision_tcm + Chargers/FGU + ZRAM)
vb_seeds = [
    "sysdump", "unisoc_mm_emem", "unisoc_mm_reclaim",
    "sprd_wdt_fiq", "sprd_sip_svc", "sprd_systimer", "sprd_time_sync", "sprd_time_sync_cp",
    "clk-sprd", "ums9230-clk", "sprd_trng",
    "spi-sprd-adi", "sprd-pmic-spi", "sprd-sc27xx-spi", "rtc-sc27xx",
    "sc2730-regulator", "sprd_soc_id", "rpmb", "sprd_hwspinlock",
    "nvmem-sc27xx-efuse", "nvmem_sprd_cache_efuse", "nvmem_sprd_efuse",
    "i2c-sprd", "i2c-sprd-hw", "i2c-sprd-hw-v2",
    "sprd-cpufreq-v2", "sprd-cpufreq-public", "sprd_7sreset", "sprd_uid",
    "trusty", "trusty-pm", "trusty-log", "trusty-irq", "trusty-ipc", "trusty-virtio", "sprd_shm",
    "gpio-eic-sprd", "gpio-sprd", "gpio-pmic-eic-sprd",
    "mmc_hsq", "mmc_swcq", "sdhci-sprd", "ufs_sprd", "ufs-sprd",
    "sprd_pmic_syscon", "sprd_pmic_wdt", "sprd_pdbg", "sprd_power_manager",
    "unisoc-mailbox", "sprd-sipc-virt-bus", "sipc-core", "spipe", "spool", "sipx", "seth",
    "sprd_modem_loader", "usb_f_vser", "sprd_iq", "slog_bridge", "sbuf_bridge", "sblock_bridge",
    "pinctrl-sprd", "pinctrl-sprd-qogirl6", "spi-sprd", "pwm-sprd",
    "sc27xx_adc", "thermal-generic-adc", "sc27xx-poweroff", "sc27xx-vibra",
    "extcon-usb-gpio", "sprd_usbpinmux", "sprd-bc1p2", "phy-sprd-commonphy", "phy-sprd-qogirl6",
    "sprd_tcpm", "sc27xx_typec", "sc27xx_pd", "musb_hdrc", "musb_sprd",
    "sprd-dma", "unisoc-iommu", "ion_ipc_trusty", "sprd-dmabuf", "cma_heap", "system_heap",
    "apsys-dvfs", "sprd-gsp", "sprd-drm",
    "omnivision_tcm-modules", "novatek_nt36528_spi_ts", "focaltech_touch-modules", "chipone_icnl9916",
    "sprd_battery_info", "sc27xx_fuel_gauge", "aw32257_charger", "sc76930_charger",
    "bq2560x-charger", "eta6937-charger", "sc27xx_fast_charger", "sprd-charger-manager",
    "zsmalloc", "zram",
]

vb_set = set()
seed_order = []
for pat in vb_seeds:
    f = name_to_file.get(pat.replace("-", "_"))
    if f and f not in vb_set:
        vb_set.add(f)
        seed_order.append(f)

# Transitive closure for vendor_boot
changed = True
while changed:
    changed = False
    for f in list(vb_set):
        for dep in mod_deps[f]:
            df = name_to_file.get(dep.replace("-", "_"))
            assert df is not None, f"CRITICAL: {f} depends on missing module {dep}!"
            if df not in vb_set:
                vb_set.add(df)
                seed_order.append(df)
                changed = True

vd_set = set(all_mods) - vb_set

for f in sorted(vb_set):
    shutil.copy2(f"{all_dir}/{f}", f"{vb_dir}/{f}")
for f in sorted(vd_set):
    shutil.copy2(f"{all_dir}/{f}", f"{vd_dir}/{f}")

def topo_sort(mods, preloaded=set(), pref_order=None):
    mods = set(mods)
    pref_idx = {m: i for i, m in enumerate(pref_order or [])}
    indeg = {m: 0 for m in mods}
    adj = collections.defaultdict(list)
    for m in mods:
        for dep in mod_deps[m]:
            df = name_to_file.get(dep.replace("-", "_"))
            assert df is not None, f"Missing dep {dep} for {m}"
            if df in preloaded:
                continue
            assert df in mods, f"Cross-partition dep violation: {m} needs {df}"
            adj[df].append(m)
            indeg[m] += 1
    ready = sorted([m for m, d in indeg.items() if d == 0], key=lambda x: (pref_idx.get(x, 10**6), x))
    result = []
    while ready:
        cur = ready.pop(0)
        result.append(cur)
        for nxt in adj[cur]:
            indeg[nxt] -= 1
            if indeg[nxt] == 0:
                ready.append(nxt)
                ready.sort(key=lambda x: (pref_idx.get(x, 10**6), x))
    assert len(result) == len(mods), f"Dependency cycle detected among: {sorted(mods - set(result))}"
    return result

vd_pref_seeds = [
    "sprd_thermal", "sc27xx_tsensor_thermal",
    "sprd_soc_thm", "sprd_virt_thm", "sprd_cpu_cooling",
    "sprd_thermal_ctl", "mali_kbase",
    "dmc_drv", "sprd_ddr_dvfs",
]
vd_pref_order = [
    name_to_file[p.replace("-", "_")]
    for p in vd_pref_seeds
    if name_to_file.get(p.replace("-", "_")) in vd_set
]

vb_load = topo_sort(vb_set, preloaded=set(), pref_order=seed_order)
vd_load = topo_sort(vd_set, preloaded=vb_set, pref_order=vd_pref_order)

def closed_subset(seeds, pool):
    s = {name_to_file[p.replace("-", "_")] for p in seeds if name_to_file.get(p.replace("-", "_")) in pool}
    ch = True
    while ch:
        ch = False
        for m in list(s):
            for dep in mod_deps[m]:
                df = name_to_file.get(dep.replace("-", "_"))
                if df in pool and df not in s:
                    s.add(df)
                    ch = True
    return topo_sort(s, preloaded=vb_set, pref_order=vd_pref_order)

charger_load = closed_subset([
    "leds-sc27xx-bltc", "ledtrig-pattern", "sc27xx_tsensor_thermal",
    "sprd_thermal", "sprd_soc_thm", "sprd_thermal_ctl",
    "sprd_cpu_cooling", "sprd_map", "trusty-tui",
    "bq2560x-charger", "bq2597x-charger", "eta6937-charger", "sc27xx_fast_charger",
], vd_set)

cali_load = closed_subset([
    "leds-sc27xx-bltc", "sc27xx_tsensor_thermal", "sprd_thermal",
    "unisoc_wcn_bsp", "sprd_wlan_combo", "sprdbt_tty", "sprd_fm",
    "unisoc_gnss_common_ctl_all", "sprd_audio_usb_offload",
], vd_set)

def write_list(path, items):
    with open(path, "w") as fp:
        for it in items:
            fp.write(it + "\n")

write_list(f"{vb_dir}/modules.load", vb_load)
write_list(f"{vb_dir}/modules.load.recovery", vb_load)
write_list(f"{vd_dir}/modules.load", vd_load)
write_list(f"{vd_dir}/modules.load.charger", charger_load)
write_list(f"{vd_dir}/modules.load.cali", cali_load)

with open(f"{vd_dir}/init.insmod.cfg", "w") as fp:
    fp.write("modprobe|*\nsetprop|vendor.all.modules.ready\n")

def write_depmod_meta(target_dir, prefix, pool, preloaded=set()):
    order = topo_sort(pool, preloaded=preloaded)
    pos_map = {m: i for i, m in enumerate(order)}
    with open(f"{target_dir}/modules.dep", "w") as fp:
        for m in sorted(pool):
            seen = set()
            stack = list(mod_deps[m])
            while stack:
                d = stack.pop()
                df = name_to_file.get(d.replace("-", "_"))
                if df and df in pool and df not in seen:
                    seen.add(df)
                    stack.extend(mod_deps[df])
            ordered_deps = sorted(seen, key=lambda x: -pos_map[x])
            if ordered_deps:
                rhs = " ".join(f"{prefix}/{d}" for d in ordered_deps)
                fp.write(f"{prefix}/{m}: {rhs}\n")
            else:
                fp.write(f"{prefix}/{m}:\n")

    tmp_root = f"{out_dir}/depmod_tmp"
    shutil.rmtree(tmp_root, ignore_errors=True)
    mod_root = f"{tmp_root}/lib/modules/{krel}"
    os.makedirs(mod_root, exist_ok=True)
    for f in pool:
        shutil.copy2(f"{target_dir}/{f}", f"{mod_root}/{f}")
    for meta in ("modules.order", "modules.builtin"):
        src = f"{out_dir}/{meta}"
        if os.path.exists(src):
            shutil.copy2(src, f"{mod_root}/{meta}")
    subprocess.run(["depmod", "-b", tmp_root, krel], check=False)
    for meta in ("modules.alias", "modules.softdep"):
        src = f"{mod_root}/{meta}"
        if os.path.exists(src):
            shutil.copy2(src, f"{target_dir}/{meta}")

write_depmod_meta(vb_dir, "/lib/modules", vb_set, preloaded=set())
write_depmod_meta(vd_dir, "/vendor/lib/modules", vd_set, preloaded=vb_set)

# ==========================================================
# STRICT M1 GATE-2 SELF-VERIFICATION (FAIL-FAST ON ANY BUG!)
# ==========================================================
print("=== Running M1 Gate-2 Binary, IKCONFIG & Dependency Self-Verification ===")

# 1. Kernel ARM64 magic & exact 6.18.XX-Helix-Tweaked banner
img_bytes = open(f"{dist}/boot/Image", "rb").read()
magic = struct.unpack("<I", img_bytes[56:60])[0]
assert magic == 0x644d5241, f"Bad Image magic 0x{magic:08x}"
m_ver = re.search(rb"Linux version ([^\x00\n]+)", img_bytes)
assert m_ver, "Missing Linux version banner in Image!"
banner = m_ver.group(1).decode("ascii", "ignore")
assert banner.startswith(f"{exp_krel} "), f"Unexpected Image banner: {banner!r}"
assert "-dirty" not in banner and "+" not in banner.split()[0], f"Unclean Image banner: {banner!r}"

# 1b. IKCONFIG verification (embedded in Image via scripts/extract-ikconfig)
ikcfg_script = f"{kdir}/scripts/extract-ikconfig"
assert os.path.exists(ikcfg_script), f"Missing {ikcfg_script}"
ikcfg = subprocess.check_output(["sh", ikcfg_script, f"{dist}/boot/Image"], text=True)
ik_lines = set(ikcfg.splitlines())
for req_y in (
    "CONFIG_ANDROID_BINDER_IPC=y",
    "CONFIG_ANDROID_BINDERFS=y",
    "CONFIG_ASHMEM=y",
    "CONFIG_NETFILTER_XTABLES_LEGACY=y",
    "CONFIG_IP_NF_IPTABLES_LEGACY=y",
    "CONFIG_BRIDGE=y",
    "CONFIG_VETH=y",
    "CONFIG_IP_SET=y",
    "CONFIG_SYSVIPC=y",
    "CONFIG_PID_NS=y",
    "CONFIG_NET_NS=y",
    "CONFIG_USER_NS=y",
    "CONFIG_CGROUP_PIDS=y",
    "CONFIG_OVERLAY_FS=y",
    "CONFIG_SPRD_SENSOR_HUB=m",
    "CONFIG_SPRD_IMS_BRIDGE=m",
    "CONFIG_TOUCHSCREEN_CHIPONE_ICNL9916=m",
    "CONFIG_CHARGER_BQ2597X=m",
    "CONFIG_FINGERPRINT_CHIPONE_FP=m",
    "CONFIG_NFC_PN557=m",
    "CONFIG_PREEMPT_LAZY=y",
    "CONFIG_PREEMPT_DYNAMIC=y",
    "CONFIG_MQ_IOSCHED_PULSEIO=y",
    "CONFIG_CFG80211=m",
    "CONFIG_RFKILL=m",
    "CONFIG_BT=m",
    "CONFIG_PULSECORE=y",
    "CONFIG_CPU_FREQ_GOV_PULSEGOV=y",
    "CONFIG_CPU_FREQ_DEFAULT_GOV_PULSEGOV=y",
    "CONFIG_DEVFREQ_GOV_PULSEGPU=y",
    "CONFIG_MQ_IOSCHED_PULSEIO=y",
    "CONFIG_NET_SCH_DEFAULT=y",
    "CONFIG_DEFAULT_FQ_CODEL=y",
    "CONFIG_TCP_CONG_BBR3=y",
    "CONFIG_DEFAULT_BBR3=y",
    "CONFIG_ZRAM_DEF_COMP_LZ4=y",
    "CONFIG_ZRAM_BACKEND_LZ4HC=y",
    "CONFIG_ZRAM_MULTI_COMP=y",
    "CONFIG_EROFS_FS_ZIP_ACCEL=y",
    "CONFIG_SCHED_PROXY_EXEC=y",
    "CONFIG_PER_VMA_LOCK=y",
    "CONFIG_LRU_GEN_ENABLED=y",
    "CONFIG_MEM_ALLOC_PROFILING=y",
    "CONFIG_RCU_LAZY=y",
    "CONFIG_RCU_LAZY_DEFAULT_OFF=y",
    "CONFIG_HZ_300=y",
    "CONFIG_ARM64_UMS9230_TUNE=y",
    "CONFIG_KSU=y",
    "CONFIG_NOMOUNT=y",
    "CONFIG_FW_LOADER_BUILTIN_FALLBACK=y",
    'CONFIG_EXTRA_FIRMWARE="X6525/hdl_firmware_00.img X6525/hdl_firmware_01.img X6525/focaltech_ts_fw.bin X6525/novatek_ts_fw.bin X6525/wcnmodem.bin X6525/gnssmodem.bin X6525/wifi_board_config.ini X6525/bt_configure_pskey.ini X6525/bt_configure_rf.ini X6525/fm_board_config.ini X6525/regulatory.db X6525/regulatory.db.p7s X6525/fsmaudio_params.bin X6525/fsmaudio_params_fast.bin X6525/fsmaudio_params_voip.bin"',
    'CONFIG_EXTRA_FIRMWARE_DIR="firmware"',
):
    assert req_y in ik_lines, f"CRITICAL IKCONFIG mismatch: missing {req_y}"
for fw_name in (
    b"X6525/hdl_firmware_00.img",
    b"X6525/hdl_firmware_01.img",
    b"X6525/focaltech_ts_fw.bin",
    b"X6525/novatek_ts_fw.bin",
    b"X6525/wcnmodem.bin",
    b"X6525/gnssmodem.bin",
    b"X6525/wifi_board_config.ini",
    b"X6525/bt_configure_pskey.ini",
    b"X6525/bt_configure_rf.ini",
    b"X6525/fm_board_config.ini",
    b"X6525/regulatory.db",
    b"X6525/regulatory.db.p7s",
    b"X6525/fsmaudio_params.bin",
    b"X6525/fsmaudio_params_fast.bin",
    b"X6525/fsmaudio_params_voip.bin",
):
    assert fw_name in img_bytes, f"CRITICAL Image missing built-in firmware marker {fw_name!r}"
lto_mode = os.environ.get("LTO_MODE", "full")
if lto_mode == "thin":
    assert "CONFIG_LTO_CLANG_THIN=y" in ik_lines, "CRITICAL IKCONFIG mismatch: missing CONFIG_LTO_CLANG_THIN=y"
elif lto_mode == "full":
    assert "CONFIG_LTO_CLANG_FULL=y" in ik_lines, "CRITICAL IKCONFIG mismatch: missing CONFIG_LTO_CLANG_FULL=y"
afdo_prof = os.environ.get("CLANG_AUTOFDO_PROFILE", "")
if afdo_prof and os.path.isfile(afdo_prof):
    assert "CONFIG_AUTOFDO_CLANG=y" in ik_lines, "CRITICAL IKCONFIG mismatch: missing CONFIG_AUTOFDO_CLANG=y"
else:
    assert "CONFIG_DEBUG_INFO_NONE=y" in ik_lines, "CRITICAL IKCONFIG mismatch: missing CONFIG_DEBUG_INFO_NONE=y"
for req_off in (
    "CONFIG_RUST",
    "CONFIG_ANDROID_BINDER_IPC_RUST",
    "CONFIG_KVM",
    "CONFIG_MODULE_SIG_PROTECT",
    "CONFIG_SPRD_IMS_BRIDGE_TRANSIT",
    "CONFIG_UBSAN_TRAP",
    "CONFIG_UBSAN_SANITIZE_ALL",
    "CONFIG_WERROR",
    "CONFIG_BLK_WBT",
    "CONFIG_BLK_WBT_MQ",
    "CONFIG_CPU_IDLE_GOV_MENU",
    "CONFIG_CFI_CLANG",
    "CONFIG_SHADOW_CALL_STACK",
    "CONFIG_BOOTPARAM_HUNG_TASK_PANIC",
    "CONFIG_INIT_ON_ALLOC_DEFAULT_ON",
    "CONFIG_BUG_ON_DATA_CORRUPTION",
    "CONFIG_DEBUG_LIST",
):
    assert f"{req_off}=y" not in ik_lines and f"{req_off}=m" not in ik_lines, \
        f"CRITICAL IKCONFIG mismatch: {req_off} must NOT be enabled!"
print("  IKCONFIG Gate-2 checks: PASS")

# 2. DTB & DTBO table headers + 100% overlay __fixups__ + preserved DTS fixes
def parse_fdt_node(data, node_name):
    m, _, off_s, off_str, _, _, _, _, _, sz_s = struct.unpack(">10I", data[:40])
    assert m == 0xd00dfeed
    pos, end, stack, props = off_s, off_s + sz_s, [], {}
    while pos < end:
        tok = struct.unpack(">I", data[pos:pos+4])[0]; pos += 4
        if tok == 1:
            z = data.index(b"\x00", pos); stack.append(data[pos:z].decode("ascii", "ignore")); pos = (z + 4) & ~3
        elif tok == 2:
            if stack: stack.pop()
        elif tok == 3:
            plen, noff = struct.unpack(">II", data[pos:pos+8]); pos += 8
            pval = data[pos:pos+plen]; pos = (pos + plen + 3) & ~3
            nz = data.index(b"\x00", off_str + noff)
            pname = data[off_str + noff:nz].decode("ascii", "ignore")
            if stack and stack[-1] == node_name: props[pname] = pval
        elif tok == 9: break
    return props

def parse_fdt_path(data, target_path):
    m, _, off_s, off_str, _, _, _, _, _, sz_s = struct.unpack(">10I", data[:40])
    assert m == 0xd00dfeed
    target = target_path.lstrip("/")
    pos, end, stack, props = off_s, off_s + sz_s, [], {}
    while pos < end:
        tok = struct.unpack(">I", data[pos:pos+4])[0]; pos += 4
        if tok == 1:
            z = data.index(b"\x00", pos); stack.append(data[pos:z].decode("ascii", "ignore")); pos = (z + 4) & ~3
        elif tok == 2:
            if stack: stack.pop()
        elif tok == 3:
            plen, noff = struct.unpack(">II", data[pos:pos+8]); pos += 8
            pval = data[pos:pos+plen]; pos = (pos + plen + 3) & ~3
            nz = data.index(b"\x00", off_str + noff)
            pname = data[off_str + noff:nz].decode("ascii", "ignore")
            if stack and "/".join(s for s in stack if s) == target: props[pname] = pval
        elif tok == 9: break
    return props

base_dtb_raw = open(f"{dist}/dtb/ums9230-base.dtb", "rb").read()
base_syms = parse_fdt_node(base_dtb_raw, "__symbols__")
assert base_syms, "ums9230-base.dtb missing __symbols__ (was -@ applied?)"
vsp_path = base_syms["vsp"].rstrip(b"\x00").decode("ascii")
vsp_props = parse_fdt_path(base_dtb_raw, vsp_path)
assert struct.unpack(">I", vsp_props["sprd,video_ip_version"])[0] == 19, f"Missing &vsp ({vsp_path}) sprd,video_ip_version = <19>"
iommu_jpg_path = base_syms["iommu_jpg"].rstrip(b"\x00").decode("ascii")
iommu_jpg_props = parse_fdt_path(base_dtb_raw, iommu_jpg_path)
assert struct.unpack(">I", iommu_jpg_props["iova-size"])[0] == 0x20000000, f"Bad &iommu_jpg ({iommu_jpg_path}) iova-size != 0x20000000"
assert b"sprd,psci-reboot" not in base_dtb_raw and b"sprd,psci-poweroff" not in base_dtb_raw, "Unexpected sprd,psci-* in base DTB!"

for ovl_name, exp_hw in [
    ("ums9230-x6525-overlay.dtbo", b"androidboot.hardware=X6525"),
    ("ums9230-x6528-overlay.dtbo", b"androidboot.hardware=X6528"),
    ("ums9230-x6528b-overlay.dtbo", b"androidboot.hardware=X6528B"),
    ("ums9230-m5a-overlay.dtbo", b"androidboot.hardware=ums9230_1h10"),
]:
    ovl_path = f"{dist}/dtbo/{ovl_name}"
    ovl_raw = open(ovl_path, "rb").read()
    ovl_fixups = parse_fdt_node(ovl_raw, "__fixups__")
    missing_fx = sorted(set(ovl_fixups) - set(base_syms))
    assert not missing_fx, f"{ovl_name} __fixups__ missing in base DTB: {missing_fx}"
    if shutil.which("fdtoverlay"):
        merged_dtb = f"{out_dir}/merged_{ovl_name}.dtb"
        subprocess.run(["fdtoverlay", "-i", f"{dist}/dtb/ums9230-base.dtb", "-o", merged_dtb, ovl_path], check=True)
        mb = open(merged_dtb, "rb").read()
        assert exp_hw in mb, f"Merged {ovl_name} missing {exp_hw!r}!"
        assert b"sprd,psci-reboot" not in mb and b"sprd,psci-poweroff" not in mb, f"Merged {ovl_name} has sprd,psci-*!"
        print(f"  fdtoverlay merge test ({ovl_name}): PASS ({len(ovl_fixups)} fixups OK)")

# Check wrapped vendor_boot DTB & 21-entry multi-device DTBO table
for path, exp_cnt, check_entries in [
    (f"{dist}/dtb/dtb-vendor_boot.img", 1, [(0, 0x0)]),
    (f"{dist}/dtbo/dtbo-x6525-multi.img", 21, [(0, 0x00001900), (1, 0x0), (2, 0x0), (13, 0x00001100), (17, 0x00001100), (18, 0x0), (19, 0x0)]),
]:
    if os.path.exists(path):
        b = open(path, "rb").read()
        m, tsz, hsz, esz, ecnt, eoff, pgsz, ver = struct.unpack(">8I", b[:32])
        assert m == 0xd7b7ab1e and ecnt == exp_cnt and pgsz == 2048 and ver == 0, f"Bad DT table {path}"
        for idx, exp_id in check_entries:
            _, fo, eid, erev, c0, c1, c2, c3 = struct.unpack(">8I", b[eoff+idx*esz:eoff+idx*esz+32])
            assert eid == exp_id and erev == 0 and (c0, c1, c2, c3) == (0, 0, 0, 0), f"Bad entry[{idx}] in {path}"
            assert struct.unpack(">I", b[fo:fo+4])[0] == 0xd00dfeed, f"Bad FDT magic in {path}"
        if path.endswith("dtbo-x6525-multi.img"):
            ovl_bytes = {
                "x6525": open(f"{dist}/dtbo/ums9230-x6525-overlay.dtbo", "rb").read(),
                "x6528": open(f"{dist}/dtbo/ums9230-x6528-overlay.dtbo", "rb").read(),
                "x6528b": open(f"{dist}/dtbo/ums9230-x6528b-overlay.dtbo", "rb").read(),
                "m5a": open(f"{dist}/dtbo/ums9230-m5a-overlay.dtbo", "rb").read(),
            }
            for i in range(ecnt):
                n, o = struct.unpack(">2I", b[eoff+i*esz:eoff+i*esz+8])
                if i in (1, 19):
                    want = ovl_bytes["x6528"]
                elif i in (2, 18):
                    want = ovl_bytes["x6528b"]
                elif i in (13, 17):
                    want = ovl_bytes["m5a"]
                else:
                    want = ovl_bytes["x6525"]
                assert b[o:o+n] == want, f"DTBO slot {i} payload mismatch!"

# 3. Verify M2+M3 vendor_boot and vendor_dlkm module completeness & zero duplicate WCN/GNSS
m2_vb_required = (
    "sprd-pmic-spi.ko", "sc2730-regulator.ko", "sdhci-sprd.ko",
    "aw32257_charger.ko", "sc76930_charger.ko", "bq2560x-charger.ko",
    "eta6937-charger.ko", "sc27xx_fast_charger.ko", "sysdump.ko",
    "sprd_usbpinmux.ko", "extcon-usb-gpio.ko", "sprd_power_manager.ko",
    "sprd-dmabuf.ko", "sprd-gsp.ko", "sprd-drm.ko", "unisoc_mm_reclaim.ko",
    "musb_sprd.ko", "omnivision_tcm-modules.ko", "novatek_nt36528_spi_ts.ko",
    "focaltech_touch-modules.ko", "chipone_icnl9916.ko", "thermal-generic-adc.ko",
    "sprd_trng.ko",
)
for req in m2_vb_required:
    assert req in vb_set, f"CRITICAL: M2 module {req} missing from vendor_boot!"
assert ("ufs_sprd.ko" in vb_set) or ("ufs-sprd.ko" in vb_set), "CRITICAL: M2 UFS module missing from vendor_boot!"
assert vb_load.index("sc27xx_adc.ko") < vb_load.index("thermal-generic-adc.ko") < vb_load.index("sprd-charger-manager.ko"), \
    "CRITICAL: vendor_boot/modules.load must order sc27xx_adc.ko -> thermal-generic-adc.ko -> sprd-charger-manager.ko!"

# Zero duplicate in-tree WCN/GNSS modules (must come exclusively from external wcn/ modules)
for dup in ("wcn_bsp.ko", "gnss_common_ctl_all.ko", "gnss_dbg.ko", "gnss_pmnotify_ctl.ko"):
    assert dup not in all_mods, f"CRITICAL: Duplicate in-tree WCN/GNSS module {dup} present!"

m2_vd_required = (
    # GPU, Thermal & Charge Pump
    "mali_kbase.ko", "sprd_thermal.ko", "sprd_thermal_ctl.ko", "bq2597x-charger.ko",
    # Universal Fingerprint (Goodix + Silead + Microarray + Chipone)
    "goodix_fp.ko", "silead_fp.ko", "microarray_fp.ko", "chipone_fp.ko",
    # In-Tree Sensorhub, IMS Bridge & X6528B PN557 NFC
    "sensorhub.ko", "ims_bridge.ko", "pn557.ko",
    # WCN / Wi-Fi / BT / FM / GNSS (cfg80211 + 7 external WCN mods)
    "cfg80211.ko", "unisoc_wcn_bsp.ko", "sprd_wlan_combo.ko",
    "sprdbt_tty.ko", "sprd_fm.ko",
    "unisoc_gnss_common_ctl_all.ko", "unisoc_gnss_dbg.ko", "unisoc_gnss_pmnotify_ctl.ko",
    # Camera & Flashlight (9 mods)
    "sprd_camsys_pw_domain.ko", "mmdvfs.ko", "sprd_cpp.ko",
    "sprd_flash_drv.ko", "flash_ic_aw36515.ko", "flash_ic_ocp8137.ko", "flash_ic_ocp81375.ko",
    "sprd_sensor.ko", "sprd_camera.ko",
    # Video VPU & JPG (3 mods)
    "sprd-vsp-pw-domain.ko", "vpu.ko", "jpg.ko",
    # Full Audio Stack (25 mods)
    "audio_mem.ko", "agdsp_pd.ko", "audio_sipc.ko", "sprd_audcp_dvfs.ko",
    "sprd_apipe.ko", "audio-dsp-dump.ko", "sprd_audcp_boot.ko", "mcdt_hw_r2p0.ko",
    "audio-pipe.ko", "sprd_audio_usb_offload.ko",
    "snd-soc-sipa.ko", "snd-soc-sipa-tuning.ko", "snd-soc-sprd-card.ko",
    "sprd-platform-pcm-routing.ko", "sprd-deepbuffer.ko", "sprd-dmaengine-pcm.ko",
    "sprd-compr-2stage-dma.ko", "snd-soc-sprd-vbc-v4.ko", "snd-soc-sprd-vbc-fe.ko",
    "snd-soc-sprd-dummy-codec.ko", "snd-soc-sprd-codec-sc2730-power-dev.ko",
    "snd-soc-sprd-codec-sc2730-power.ko", "snd-soc-sprd-codec-sc2730.ko",
    "snd-soc-sprd-pdm-r2p0.ko", "snd-soc-sprd-pa-ucp1301.ko",
)
for req in m2_vd_required:
    assert req in vd_set, f"CRITICAL: M2 module {req} missing from vendor_dlkm!"

assert vd_load.index("sprd_thermal.ko") < vd_load.index("sprd_thermal_ctl.ko") < vd_load.index("mali_kbase.ko"), \
    "CRITICAL: vendor_dlkm/modules.load must order sprd_thermal.ko -> sprd_thermal_ctl.ko -> mali_kbase.ko!"

# 4. Verify topological order on all 5 load files
def verify_order(path, pool, preloaded):
    loaded = set(preloaded)
    for line in open(path):
        f = line.strip()
        if not f: continue
        assert f in pool, f"{f} in {path} not in target dir!"
        for dep in mod_deps[f]:
            df = name_to_file[dep.replace("-", "_")]
            assert df in loaded, f"ORDER BUG in {path}: {f} before {df}"
        loaded.add(f)

verify_order(f"{vb_dir}/modules.load", vb_set, set())
verify_order(f"{vb_dir}/modules.load.recovery", vb_set, set())
verify_order(f"{vd_dir}/modules.load", vd_set, vb_set)
verify_order(f"{vd_dir}/modules.load.charger", vd_set, vb_set)
verify_order(f"{vd_dir}/modules.load.cali", vd_set, vb_set)

# 5. Verify modules.dep prefixes and completeness
vb_dep_lines = [l for l in open(f"{vb_dir}/modules.dep") if l.strip()]
vd_dep_lines = [l for l in open(f"{vd_dir}/modules.dep") if l.strip()]
assert len(vb_dep_lines) == len(vb_set), f"vendor_boot modules.dep count mismatch: {len(vb_dep_lines)} != {len(vb_set)}"
assert len(vd_dep_lines) == len(vd_set), f"vendor_dlkm modules.dep count mismatch: {len(vd_dep_lines)} != {len(vd_set)}"
for l in vb_dep_lines:
    assert l.startswith("/lib/modules/"), f"Bad vendor_boot dep prefix: {l}"
for l in vd_dep_lines:
    assert l.startswith("/vendor/lib/modules/"), f"Bad vendor_dlkm dep prefix: {l}"

print(f"PASS! M1 Gate-2 verification succeeded: {len(all_mods)} modules (vendor_boot={len(vb_set)}, vendor_dlkm={len(vd_set)}), 0 dep/order bugs, vermagic={vm_str}!")
PYEOF

# Build ready-to-flash EROFS vendor_dlkm.img with root ownership & AOSP SELinux file_contexts
if command -v mkfs.erofs >/dev/null 2>&1; then
  VD_IMG_ROOT="$OUT_DIR/vendor_dlkm_root"
  VD_FC="$OUT_DIR/vendor_dlkm_file_contexts"
  rm -rf "$VD_IMG_ROOT"
  mkdir -p "$VD_IMG_ROOT/lib/modules"
  cp -a "$DIST_DIR/modules/vendor_dlkm/." "$VD_IMG_ROOT/lib/modules/"
  find "$VD_IMG_ROOT" -type d -exec chmod 0755 {} +
  find "$VD_IMG_ROOT" -type f -exec chmod 0644 {} +
  cat > "$VD_FC" <<'FCEOF'
/.*               u:object_r:vendor_file:s0
/                 u:object_r:vendor_file:s0
/etc(/.*)?        u:object_r:vendor_configs_file:s0
FCEOF
  mkfs.erofs -zlz4hc,12 -T 0 --all-root --file-contexts="$VD_FC" "$DIST_DIR/vendor_dlkm/vendor_dlkm.img" "$VD_IMG_ROOT" \
    || mkfs.erofs -zlz4hc -T 0 --all-root --file-contexts="$VD_FC" "$DIST_DIR/vendor_dlkm/vendor_dlkm.img" "$VD_IMG_ROOT" \
    || mkfs.erofs -zlz4 -T 0 --all-root --file-contexts="$VD_FC" "$DIST_DIR/vendor_dlkm/vendor_dlkm.img" "$VD_IMG_ROOT"
  python3 -c 'import sys; d=open(sys.argv[1],"rb").read(); assert b"u:object_r:vendor_file:s0" in d, "vendor_dlkm.img missing SELinux label!"' "$DIST_DIR/vendor_dlkm/vendor_dlkm.img"
  VD_SZ=$(stat -c%s "$DIST_DIR/vendor_dlkm/vendor_dlkm.img")
  echo "Built SELinux-labeled EROFS vendor_dlkm.img: $VD_SZ bytes (FreeYond M5A hard cap = 7290880 bytes; X6525 cap = 9555968 bytes)"
  if [ "$VD_SZ" -gt 7290880 ]; then
    echo "ERROR: vendor_dlkm.img ($VD_SZ bytes) exceeds FreeYond M5A 7.29 MiB partition cap (7290880 bytes)!" >&2
    exit 1
  fi
fi

echo "=== [6/6] Writing M2+M3 build summary ==="
TOTAL_KO="$(ls -1 "$DIST_DIR/modules/all"/*.ko 2>/dev/null | wc -l)"
VB_KO="$(ls -1 "$DIST_DIR/modules/vendor_boot"/*.ko 2>/dev/null | wc -l)"
VD_KO="$(ls -1 "$DIST_DIR/modules/vendor_dlkm"/*.ko 2>/dev/null | wc -l)"
SAMPLE_KO="$(ls -1 "$DIST_DIR/modules/all"/*.ko 2>/dev/null | head -n1 || true)"
VERMAGIC="$( [ -n "$SAMPLE_KO" ] && modinfo -F vermagic "$SAMPLE_KO" 2>/dev/null || echo unknown )"

{
  echo "# UMS9230 (X6525/X6528/X6528B/M5A) Linux 6.18 GKI M2+M3 Build Summary"
  echo ""
  echo "- **Kernel Release:** \`$KREL\`"
  echo "- **Vermagic:** \`$VERMAGIC\`"
  echo "- **LTO Mode:** \`$LTO_MODE\` (ccache=$USE_CCACHE)"
  echo "- **Total .ko modules:** $TOTAL_KO (vendor_boot: $VB_KO, vendor_dlkm: $VD_KO)"
  echo "- **Built external modules (${#BUILT_EXT[@]}):** ${BUILT_EXT[*]:-none}"
  echo ""
  echo "## Key Artifacts"
  ls -lh "$DIST_DIR/boot" "$DIST_DIR/dtb" "$DIST_DIR/dtbo" "$DIST_DIR/vendor_dlkm"
} | tee "$DIST_DIR/build-summary.txt"

(cd "$DIST_DIR" && sha256sum boot/* dtb/* dtbo/* vendor_dlkm/* 2>/dev/null > SHA256SUMS.txt || sha256sum boot/* dtb/* dtbo/* > SHA256SUMS.txt)
echo "=== DONE ==="
