#!/usr/bin/env bash
set -euo pipefail

# Infinix Smart 8 (X6525 / UMS9230 / T606) - Linux 5.15.178 GKI + Vendor Modules Builder
# Expected workspace layout:
#   $ROOT_DIR/common   -> Seuj09/android_kernel_ums9230_5.15 (branch x6525-5.15)
#   $ROOT_DIR/modules  -> symlink or copy of companion repo's bsp/modules
#   $CLANG_DIR         -> AOSP clang-r450784e directory

ROOT_DIR="${ROOT_DIR:-$(cd "$(dirname "$0")/../.." && pwd)}"
KERNEL_DIR="${KERNEL_DIR:-$ROOT_DIR/common}"
MODULES_DIR="${MODULES_DIR:-$ROOT_DIR/modules}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/out}"
DIST_DIR="${DIST_DIR:-$ROOT_DIR/dist}"
CLANG_DIR="${CLANG_DIR:-$ROOT_DIR/clang}"
MKDTBOIMG="${MKDTBOIMG:-$ROOT_DIR/tools/mkdtboimg.py}"
LTO_MODE="${LTO_MODE:-thin}"
PGO_MODE="${PGO_MODE:-auto}"
PGO_PROFDATA="${PGO_PROFDATA:-$KERNEL_DIR/pgo/vmlinux.profdata}"
PGO_PROFRAW_XZ="${PGO_PROFRAW_XZ:-$KERNEL_DIR/pgo/vmlinux.profraw.xz}"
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

# Unisoc 5.15 BSP environment variables required by in-tree DT & external Kbuilds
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

mkdir -p "$OUT_DIR" "$DIST_DIR"/{boot,dtb,dtbo,vendor_dlkm,modules/all,modules/vendor_boot,modules/vendor_dlkm,logs}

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

if [ "$PGO_MODE" = "auto" ]; then
  if [ -f "$PGO_PROFDATA" ] || [ -f "$PGO_PROFRAW_XZ" ]; then
    PGO_MODE="use"
  else
    PGO_MODE="off"
  fi
fi

# For PGO instrumentation pass, use LTO=none for clean section bounds & fast profiling build.
# For PGO production release (PGO=use), keep ThinLTO (with PGO-guided -import-instr-limit=40
# + hot/cold split): matches Google Pixel/GKI production PGO and avoids 16GB runner OOM on Full LTO.
if [ "$PGO_MODE" = "generate" ]; then
  LTO_MODE="none"
fi

echo "=== [1/6] Configuring kernel (gki_defconfig + sprd_gki_x6525.fragment, LTO=$LTO_MODE, PGO=$PGO_MODE, CCACHE=$USE_CCACHE) ==="
cd "$KERNEL_DIR"
scripts/kconfig/merge_config.sh -O "$OUT_DIR" -m -r \
  arch/arm64/configs/gki_defconfig \
  arch/arm64/configs/sprd_gki_x6525.fragment

case "$LTO_MODE" in
  none)
    scripts/config --file "$OUT_DIR/.config" \
      -d LTO_CLANG_FULL -d LTO_CLANG_THIN -e LTO_NONE \
      -d CFI_CLANG -d SHADOW_CALL_STACK
    ;;
  thin)
    scripts/config --file "$OUT_DIR/.config" \
      -d LTO_CLANG_FULL -e LTO_CLANG_THIN -d LTO_NONE
    ;;
  full)
    scripts/config --file "$OUT_DIR/.config" \
      -e LTO_CLANG_FULL -d LTO_CLANG_THIN -d LTO_NONE
    ;;
esac

case "$PGO_MODE" in
  generate)
    echo "=== [PGO] Enabling CONFIG_PGO_CLANG instrumentation pass (/sys/kernel/debug/pgo/vmlinux.profraw) ==="
    scripts/config --file "$OUT_DIR/.config" -e PGO_CLANG -e DEBUG_FS -e DEBUG_FS_ALLOW_ALL
    ;;
  use)
    if [ ! -f "$PGO_PROFDATA" ] && [ -f "$PGO_PROFRAW_XZ" ]; then
      echo "=== [PGO] Decompressing & merging $PGO_PROFRAW_XZ with AOSP Clang llvm-profdata ==="
      xz -dc "$PGO_PROFRAW_XZ" > "$OUT_DIR/vmlinux.profraw"
      "$CLANG_DIR/bin/llvm-profdata" merge -output="$OUT_DIR/vmlinux.profdata" "$OUT_DIR/vmlinux.profraw"
      "$CLANG_DIR/bin/llvm-profdata" show --topn=15 "$OUT_DIR/vmlinux.profdata" || true
      rm -f "$OUT_DIR/vmlinux.profraw"
      PGO_PROFDATA="$OUT_DIR/vmlinux.profdata"
    fi
    if [ ! -f "$PGO_PROFDATA" ]; then
      echo "ERROR: PGO_MODE=use requested but neither $PGO_PROFDATA nor $PGO_PROFRAW_XZ found!" >&2
      exit 1
    fi
    echo "=== [PGO] Using merged profile: $PGO_PROFDATA ($(du -h "$PGO_PROFDATA" | awk '{print $1}')) ==="
    # Match PGO-generate CFG (no CFI indirect-call trap blocks) so 100% of
    # hot scheduler/VFS/locking/PM functions apply profile data without hash mismatch.
    scripts/config --file "$OUT_DIR/.config" -d PGO_CLANG -d CFI_CLANG -d CFI_CLANG_SHADOW
    MAKE_FLAGS+=("PGO_PROFILE_FILE=$PGO_PROFDATA")
    ;;
  off)
    scripts/config --file "$OUT_DIR/.config" -d PGO_CLANG
    ;;
esac

# Disable KMI symbol trimming & forced module signing so out-of-tree X6525 modules load cleanly
scripts/config --file "$OUT_DIR/.config" \
  -d TRIM_UNUSED_KSYMS \
  -d MODULE_SIG_FORCE \
  -d MODULE_SIG_ALL \
  -e PSTORE \
  -e PSTORE_RAM \
  -e PSTORE_CONSOLE \
  -e PSTORE_PMSG

make "${MAKE_FLAGS[@]}" olddefconfig

echo "=== [2/6] Building DTBs first (fail-fast) then Image, Image.lz4, Image.gz, and in-tree modules ==="
make "${MAKE_FLAGS[@]}" -j"$JOBS" dtbs

if [ "$DTBO_ONLY" = "1" ]; then
  echo "=== [DTBO_ONLY=1] Fast packaging & verifying DTB + DTBO only ==="
  cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-base.dtb" "$DIST_DIR/dtb/"
  cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-x6525-overlay.dtbo" "$DIST_DIR/dtbo/"
  BASE_DTB="$DIST_DIR/dtb/ums9230-base.dtb"
  DTBO_FILE="$DIST_DIR/dtbo/ums9230-x6525-overlay.dtbo"
  if [ -f "$MKDTBOIMG" ]; then
    python3 "$MKDTBOIMG" create "$DIST_DIR/dtb/dtb-vendor_boot.img" --page_size=2048 "$BASE_DTB" --id=0x0 --rev=0x0
    python3 "$MKDTBOIMG" create "$DIST_DIR/dtbo/dtbo-single.img" --page_size=2048 "$DTBO_FILE" --id=0x00001900 --rev=0x0
    MULTI_ARGS=()
    for idx in $(seq 0 20); do
      MULTI_ARGS+=("$DTBO_FILE" "--id=0x00001900" "--rev=0x0")
    done
    python3 "$MKDTBOIMG" create "$DIST_DIR/dtbo/dtbo-x6525-multi.img" --page_size=2048 "${MULTI_ARGS[@]}"
  fi
  fdtoverlay -i "$BASE_DTB" -o "$OUT_DIR/merged_verify.dtb" "$DTBO_FILE"
  echo "fdtoverlay merge PASS!"
  (cd "$DIST_DIR" && sha256sum dtb/* dtbo/* > SHA256SUMS.txt)
  exit 0
fi

make "${MAKE_FLAGS[@]}" -j"$JOBS" Image Image.lz4 Image.gz modules

KREL="$(make -s "${MAKE_FLAGS[@]}" kernelrelease)"
echo "Built kernel release: $KREL"
case "$KREL" in
  *Helix-Tweaked*) ;;
  *)
    echo "ERROR: Unexpected kernelrelease '$KREL' (expected 'Helix-Tweaked' branding)" >&2
    exit 1
    ;;
esac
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

echo "=== [4/6] Patching & building external Unisoc 5.15 modules for X6525 ==="

# 4a) Stub Realme-only Himax/OCP2131 ODM hooks in dispc so sprd-drm.ko is standalone on X6525
DISPC_DIR="$MODULES_DIR/kernel5.15/display/dispc"
if [ -d "$DISPC_DIR" ] && [ ! -f "$DISPC_DIR/x6525_odm_stubs.c" ]; then
  cat > "$DISPC_DIR/x6525_odm_stubs.c" <<'EOF'
// SPDX-License-Identifier: GPL-2.0-only
#include <linux/types.h>

int tp_gesture;
int touch_black_test;
int himax_mcu_vsn_recovery_flag;

int set_lcm_bias_voltage_parameter(u8 *val, int size) { return 0; }
int set_lcm_bias_voltage_for_sprd(void) { return 0; }
int set_lcm_bias_voltage_parameter_ocp2131(u8 *val, int size) { return 0; }
int set_lcm_bias_voltage_for_sprd_ocp2131(void) { return 0; }
int lcd_bias_get_register_val(u8 register_addr) { return 0; }
int himax_chip_common_resume_esd(void) { return 0; }
int himax_chip_common_suspend_esd(void) { return 0; }
EOF
  sed -i 's/^obj-\$(CONFIG_UNISOC_DISP) := sprd-drm.o/sprd-drm-y += x6525_odm_stubs.o\nobj-$(CONFIG_UNISOC_DISP) := sprd-drm.o/' "$DISPC_DIR/Kbuild"
fi

# 4b) Adapt omnivision_tcm for X6525 + X6528/X6528B TD4160 panels + hdl_firmware_00/01/02.img + 16-bit 8x subpixel coords + hwinfo stub
OVT_DIR="$MODULES_DIR/kernel5.15/touchscreen/odm/omnivision_tcm"
if [ -d "$OVT_DIR" ] && [ ! -f "$OVT_DIR/x6525_hwinfo_stub.c" ]; then
  # Substring match via strstr(): matches _x6525 (Smart 8), bare (Hot 40i X6528), and _x6528b (Hot 40i NFC)
  sed -i 's/"lcd_td4160_cw_old_mipi_hd"/"lcd_td4160_txd_mipi_hdp"/g' "$OVT_DIR/omnivision_tcm_core.c"
  sed -i 's/"lcd_td4160_cw_new_mipi_hd"/"lcd_td4160_hx_mipi_hdp"/g' "$OVT_DIR/omnivision_tcm_core.c"
  sed -i 's/"hdl_firmware_0.img"/"hdl_firmware_00.img"/g' "$OVT_DIR/omnivision_tcm_zeroflash.c"
  sed -i 's/"hdl_firmware_1.img"/"hdl_firmware_01.img"/g' "$OVT_DIR/omnivision_tcm_zeroflash.c"
  # Hot 40i ships hdl_firmware_02.img for HX TD4160; fall back from _01.img to _02.img automatically
  python3 - "$OVT_DIR/omnivision_tcm_zeroflash.c" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r").read()
old = (
    "\t\tcase 1:\n"
    "\t\t\tretval = request_firmware(&zeroflash_hcd->fw_entry,\n"
    "\t\t\t\t\tFW_IMAGE_NAME_PANEL_CHUANGWEI_1,\n"
    "\t\t\t\t\ttcm_hcd->pdev->dev.parent);\n"
)
new = (
    "\t\tcase 1:\n"
    "\t\t\tretval = request_firmware(&zeroflash_hcd->fw_entry,\n"
    "\t\t\t\t\tFW_IMAGE_NAME_PANEL_CHUANGWEI_1,\n"
    "\t\t\t\t\ttcm_hcd->pdev->dev.parent);\n"
    "\t\t\tif (retval < 0)\n"
    "\t\t\t\tretval = request_firmware(&zeroflash_hcd->fw_entry,\n"
    "\t\t\t\t\t\t\"hdl_firmware_02.img\",\n"
    "\t\t\t\t\t\ttcm_hcd->pdev->dev.parent);\n"
)
assert old in s, "Failed to find case 1 request_firmware in omnivision_tcm_zeroflash.c"
open(p, "w").write(s.replace(old, new, 1))
print("Patched omnivision_tcm_zeroflash.c: added hdl_firmware_02.img fallback for X6528/X6528B HX")
PYEOF
  sed -i 's/msleep(10000);/msleep(2000);/g' "$OVT_DIR/omnivision_tcm_zeroflash.c"
  # Drop -DDEBUG from Kbuild so touch_report LOGD does not spam kmsg at 120Hz
  sed -i '/-DDEBUG/d' "$OVT_DIR/Kbuild"
  # X6525 TD4160 firmware runs at 8x subpixel resolution (max_x=5759 [13-bit], max_y=12895 [14-bit]).
  # Realme's 12-bit report config truncates X/Y at 4095, causing bottom touches to wrap/clamp to upper screen!
  python3 - "$OVT_DIR/omnivision_tcm_touch.c" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r").read()
old = (
    "\ttouch_hcd->out.buf[idx++] = TOUCH_OBJECT_N_X_POSITION;\n"
    "\ttouch_hcd->out.buf[idx++] = 12;\n"
    "\ttouch_hcd->out.buf[idx++] = TOUCH_OBJECT_N_Y_POSITION;\n"
    "\ttouch_hcd->out.buf[idx++] = 12;\n"
)
new = (
    "\ttouch_hcd->out.buf[idx++] = TOUCH_OBJECT_N_X_POSITION;\n"
    "\ttouch_hcd->out.buf[idx++] = 16;\n"
    "\ttouch_hcd->out.buf[idx++] = TOUCH_OBJECT_N_Y_POSITION;\n"
    "\ttouch_hcd->out.buf[idx++] = 16;\n"
)
assert old in s, "Failed to find 12-bit X/Y report config in omnivision_tcm_touch.c"
s = s.replace(old, new, 1)
marker = "\tinput_set_abs_params(touch_hcd->input_dev,\n\t\t\tABS_MT_POSITION_X, 0, touch_hcd->max_x, 0, 0);\n"
assert marker in s, "Failed to find input_set_abs_params in omnivision_tcm_touch.c"
s = s.replace(
    marker,
    '\tpr_info("x6525 ovt_tcm: input params max_x=%u max_y=%u max_objects=%u\\n",\n'
    '\t\ttouch_hcd->max_x, touch_hcd->max_y, touch_hcd->max_objects);\n' + marker,
    1,
)
open(p, "w").write(s)
print("Patched omnivision_tcm_touch.c: 16-bit X/Y report config + max_x/max_y log")
PYEOF
  cat > "$OVT_DIR/x6525_hwinfo_stub.c" <<'EOF'
// SPDX-License-Identifier: GPL-2.0-only
#include <linux/hardware_info.h>
void get_hardware_info_data(enum hardware_id id, const void *data) {}
EOF
fi

# 4b2) Adapt novatek_nt36528_spi (Hot 40i NT36528) & focaltech_touch (Smart 8 + Hot 40i FT8057S)
# Both drivers gate on lcd_name in module_init before spi_register_driver(), so all 3 touch drivers
# share spi3@0 with zero CS0 probe conflict.
NVT_DIR="$MODULES_DIR/kernel5.15/touchscreen/novatek_nt36528_spi"
if [ -d "$NVT_DIR" ]; then
  python3 - "$NVT_DIR/nt36xxx.c" "$NVT_DIR/nt36xxx.h" "$NVT_DIR/Kbuild" <<'PYEOF'
import sys
p_c, p_h, p_kb = sys.argv[1], sys.argv[2], sys.argv[3]

sc = open(p_c, "r").read()
assert '"lcd_nt36528_boe_mipi_hdp"' in sc or '"lcd_nt36528_djn_mipi_hdp"' in sc, "Missing LCD_NAME_NT36528_BOE in nt36xxx.c"
sc = sc.replace('"lcd_nt36528_boe_mipi_hdp"', '"lcd_nt36528_djn_mipi_hdp"')
sc = sc.replace('"lcd_nt36528_kti_mipi_hdp"', '"nt36528"')
open(p_c, "w").write(sc)

sh = open(p_h, "r").read()
assert '"nt36528_truly_ts_fw.bin"' in sh or '"novatek_ts_fw.bin"' in sh, "Missing BOOT_UPDATE_FIRMWARE_NAME in nt36xxx.h"
sh = sh.replace('"nt36528_truly_ts_fw.bin"', '"novatek_ts_fw.bin"')
sh = sh.replace('"nt36528_ts_mp.bin"', '"novatek_ts_mp.bin"')
sh = sh.replace("#define NVT_DEBUG 1", "#define NVT_DEBUG 0")
open(p_h, "w").write(sh)

kb = "\n".join(l for l in open(p_kb, "r").read().splitlines() if "-DDEBUG" not in l) + "\n"
open(p_kb, "w").write(kb)
print("Patched novatek_nt36528_spi: Hot 40i NT36528 lcd_name gate + novatek_ts_fw.bin + quiet logs")
PYEOF
fi

FTS_DIR="$MODULES_DIR/kernel5.15/touchscreen/odm/focaltech_touch"
if [ -d "$FTS_DIR" ]; then
  python3 - "$FTS_DIR/focaltech_config.h" "$FTS_DIR/focaltech_core.h" "$FTS_DIR/focaltech_flash_spi.c" "$FTS_DIR/focaltech_test.c" "$FTS_DIR/focaltech_spi_v2.c" "$FTS_DIR/Kbuild" <<'PYEOF'
import sys
p_cfg, p_ch, p_fl, p_tst, p_spi, p_kb = sys.argv[1:7]

cfg = open(p_cfg, "r").read()
if "#define FTS_CHIP_TYPE   _FT8057P" in cfg:
    cfg = cfg.replace("#define FTS_CHIP_TYPE   _FT8057P", "//#define FTS_CHIP_TYPE   _FT8057P", 1)
    cfg = cfg.replace("//#define FTS_CHIP_TYPE   _FT8057S", "#define FTS_CHIP_TYPE   _FT8057S", 1)
assert "\n#define FTS_CHIP_TYPE   _FT8057S\n" in cfg, "Failed to switch FTS_CHIP_TYPE to _FT8057S"
open(p_cfg, "w").write(cfg)

ch = open(p_ch, "r").read()
assert '"lcd_ft8057p_ld_mipi_hd"' in ch or '"lcd_ft8057s_dpt_mipi_hdp"' in ch, "Missing LCD_NAME_LT in focaltech_core.h"
ch = ch.replace('"lcd_ft8057p_ld_mipi_hd"', '"lcd_ft8057s_dpt_mipi_hdp"')
ch = ch.replace('"lcd_ft8057p_s_ld_mipi_hd"', '"ft8057"')
open(p_ch, "w").write(ch)

fl = open(p_fl, "r").read()
fl = fl.replace('#include "linux/hardware_info.h"\n', "")
fl = fl.replace("        get_hardware_info_data(HWID_CTP_FW_INFO,firmware_version);\n", "")
fl = fl.replace("        get_hardware_info_data(HWID_CTP_DRIVER, FTS_HWID_CTP_DRIVER);\n", "")
old_fw1 = (
    "\tif (strstr(lcd_name,LCD_NAME_LT)) {\n"
    "\tsnprintf(fwname, FILE_NAME_LENGTH, \"%s%s.bin\", \\\n"
    "                 FTS_FW_NAME_PREX_WITH_REQUEST, upg->module_info->vendor_name);\n"
    "\t} else if (strstr(lcd_name,LCD_NAME_HK)) {\n"
    "\tsnprintf(fwname, FILE_NAME_LENGTH, \"%s%s.bin\", \\\n"
    "                 FTS_FW_NAME_PREX_WITH_REQUEST_HK, upg->module_info->vendor_name);\n"
    "\t\t\t\t}"
)
new_fw1 = '\tsnprintf(fwname, FILE_NAME_LENGTH, "focaltech_ts_fw.bin");'
if old_fw1 in fl:
    fl = fl.replace(old_fw1, new_fw1, 1)
elif new_fw1 not in fl:
    raise SystemExit("ERROR: Failed to find first fwname block in focaltech_flash_spi.c")

old_fw2 = (
    "\tif (strstr(lcd_name,LCD_NAME_LT)) {\n"
    "\tsnprintf(fwname, FILE_NAME_LENGTH, \"%s%s.bin\", \\\n"
    "             FTS_FW_NAME_PREX_WITH_REQUEST, \\\n"
    "             upg->module_info->vendor_name);\n"
    "    } else if (strstr(lcd_name,LCD_NAME_HK)) {\n"
    "\tsnprintf(fwname, FILE_NAME_LENGTH, \"%s%s.bin\", \\\n"
    "             FTS_FW_NAME_PREX_WITH_REQUEST_HK, \\\n"
    "             upg->module_info->vendor_name);\n"
    "\t}"
)
if old_fw2 in fl:
    fl = fl.replace(old_fw2, new_fw1, 1)
elif fl.count(new_fw1) < 2:
    raise SystemExit("ERROR: Failed to find second fwname block in focaltech_flash_spi.c")
open(p_fl, "w").write(fl)

tst = open(p_tst, "r").read()
tst = tst.replace("extern int touch_black_test;", "static int touch_black_test = 0;")
tst = tst.replace("extern int tp_gesture;", "static int tp_gesture = 0;")
assert "static int touch_black_test = 0;" in tst and "static int tp_gesture = 0;" in tst, "Failed to localize focaltech_test.c globals"
open(p_tst, "w").write(tst)

spi_s = open(p_spi, "r").read()
spi_s = spi_s.replace("while(*s != ' ')", "while(*s != ' ' && *s != '\\0')")
open(p_spi, "w").write(spi_s)

kb = "\n".join(l for l in open(p_kb, "r").read().splitlines() if "-DDEBUG" not in l) + "\n"
open(p_kb, "w").write(kb)
print("Patched focaltech_touch: FT8057S chip ID + lcd_name gate + focaltech_ts_fw.bin + self-contained globals")
PYEOF
fi

# 4c) Adapt silead_fp for X6525 (vddldo1 2.8-3.3V regulator power, safe GPIO ownership, non-fatal pinctrl)
SILEAD_DIR="$MODULES_DIR/kernel5.15/input/fingerprint/silead"
if [ -d "$SILEAD_DIR" ]; then
  sed -i '/get_hardware_info_data(/d' "$SILEAD_DIR/silead_fp.c" || true
  python3 - "$SILEAD_DIR/silead_fp.h" "$SILEAD_DIR/silead_fp_sprd.c" "$SILEAD_DIR/silead_fp.c" <<'PYEOF'
import sys
p_h, p_sprd, p_core = sys.argv[1], sys.argv[2], sys.argv[3]

sh = open(p_h, "r").read()
if "//#define BSP_SIL_POWER_SUPPLY_REGULATOR" in sh:
    sh = sh.replace("//#define BSP_SIL_POWER_SUPPLY_REGULATOR", "#define BSP_SIL_POWER_SUPPLY_REGULATOR", 1)
    sh = sh.replace("#define BSP_SIL_POWER_SUPPLY_GPIO", "//#define BSP_SIL_POWER_SUPPLY_GPIO", 1)
    open(p_h, "w").write(sh)
    print("Patched silead_fp.h: enabled BSP_SIL_POWER_SUPPLY_REGULATOR")

sc = open(p_sprd, "r").read()
if "x6525: regulator IS_ERR guards" not in sc:
    old_avdd_v = '        err = regulator_set_voltage(fp_dev->avdd_ldo, AVDD_MIN, AVDD_MAX);\t/*set 2.8v*/\n'
    new_avdd_v = '        err = regulator_set_voltage(fp_dev->avdd_ldo, 2800000, 3300000);\t/*x6525: 2.8v-3.3v*/\n'
    assert old_avdd_v in sc, "Failed to find avdd regulator_set_voltage line in silead_fp_sprd.c"
    sc = sc.replace(old_avdd_v, new_avdd_v, 1)

    old_reg = (
        '    fp_dev->avdd_ldo = regulator_get(&fp_dev->spi->dev, "avdd");\n'
        '    fp_dev->vddio_ldo= regulator_get(&fp_dev->spi->dev, "vddio");\n'
    )
    new_reg = (
        '    /* x6525: regulator IS_ERR guards */\n'
        '    fp_dev->avdd_ldo = regulator_get(&fp_dev->spi->dev, "avdd");\n'
        '    if (IS_ERR(fp_dev->avdd_ldo)) {\n'
        '        LOG_MSG_DEBUG(ERR_LOG, "%s: avdd regulator_get failed: %ld\\n", __func__, PTR_ERR(fp_dev->avdd_ldo));\n'
        '        fp_dev->avdd_ldo = NULL;\n'
        '    }\n'
        '    fp_dev->vddio_ldo = regulator_get(&fp_dev->spi->dev, "vddio");\n'
        '    if (IS_ERR(fp_dev->vddio_ldo))\n'
        '        fp_dev->vddio_ldo = NULL;\n'
    )
    assert old_reg in sc, "Failed to find regulator_get lines in silead_fp_sprd.c"
    sc = sc.replace(old_reg, new_reg, 1)

    old_pinctrl = (
        '    status = use_pinctrl_init(fp_dev);\n'
        '    if (status) {\n'
        '        LOG_MSG_DEBUG(ERR_LOG,"[%s] spi pinctrl init failed\\n",__func__);\n'
        '        goto pinctrl_err;\n'
        '    }\n'
    )
    new_pinctrl = (
        '    if (use_pinctrl_init(fp_dev)) {\n'
        '        LOG_MSG_DEBUG(INFO_LOG,"[%s] no spi pinctrl configured, continuing\\n",__func__);\n'
        '        fp_dev->fingerprint_pinctrl = NULL;\n'
        '    }\n'
    )
    assert old_pinctrl in sc, "Failed to find use_pinctrl_init block in silead_fp_sprd.c"
    sc = sc.replace(old_pinctrl, new_pinctrl, 1)
    sc = sc.replace("pinctrl_err:\n", "", 1)

    # Remove unsafe blind gpio_free() before gpio_request() so Goodix's shared GPIOs are never stolen
    old_rst_free = (
        '    fp_dev->rst_port = of_get_named_gpio(fp_dev->spi->dev.of_node, "rst-gpios", 0);\n'
        '    if (fp_dev->rst_port >= 0 ) {\n'
        '        gpio_free(fp_dev->rst_port);\n'
        '    }\n'
        '\n'
        '    if (fp_dev->rst_port >= 0 ) {\n'
        '        ret = gpio_request(fp_dev->rst_port, "SILFP_RST_PIN");\n'
        '        if (ret < 0) {\n'
        '            LOG_MSG_DEBUG(ERR_LOG, "[%s] Failed to request GPIO=%d, ret=%d",__func__,(s32)fp_dev->rst_port, ret);\n'
        '            status = -ENODEV;\n'
        '            goto err_rst;\n'
        '        } else {\n'
    )
    new_rst_free = (
        '    fp_dev->rst_port = of_get_named_gpio(fp_dev->spi->dev.of_node, "rst-gpios", 0);\n'
        '    if (fp_dev->rst_port >= 0 ) {\n'
        '        ret = gpio_request(fp_dev->rst_port, "SILFP_RST_PIN");\n'
        '        if (ret < 0) {\n'
        '            LOG_MSG_DEBUG(ERR_LOG, "[%s] Failed to request GPIO=%d, ret=%d",__func__,(s32)fp_dev->rst_port, ret);\n'
        '            status = -ENODEV;\n'
        '            goto err;\n'
        '        } else {\n'
    )
    assert old_rst_free in sc, "Failed to find rst_port gpio_free/request block in silead_fp_sprd.c"
    sc = sc.replace(old_rst_free, new_rst_free, 1)

    old_int_free = (
        '    if (fp_dev->int_port >= 0 ) {\n'
        '        gpio_free(fp_dev->int_port);\n'
        '    }\n'
        '\n'
        '    ret = gpio_request(fp_dev->int_port, "SILFP_INT_IRQ");\n'
        '    if (ret < 0) {\n'
        '        LOG_MSG_DEBUG(ERR_LOG, "[%s] Failed to request GPIO=%d, ret=%d",__func__,(s32)fp_dev->int_port, ret);\n'
        '        status = -ENODEV;\n'
        '        goto err;\n'
        '    } else {\n'
    )
    new_int_free = (
        '    ret = gpio_request(fp_dev->int_port, "SILFP_INT_IRQ");\n'
        '    if (ret < 0) {\n'
        '        LOG_MSG_DEBUG(ERR_LOG, "[%s] Failed to request GPIO=%d, ret=%d",__func__,(s32)fp_dev->int_port, ret);\n'
        '        if (fp_dev->rst_port >= 0)\n'
        '            gpio_free(fp_dev->rst_port);\n'
        '        status = -ENODEV;\n'
        '        goto err;\n'
        '    } else {\n'
    )
    assert old_int_free in sc, "Failed to find int_port gpio_free/request block in silead_fp_sprd.c"
    sc = sc.replace(old_int_free, new_int_free, 1)

    old_err_unwind = (
        'err_input:\n'
        '    if (fp_dev->rst_port >= 0 ) {\n'
        '        gpio_free(fp_dev->rst_port);\n'
        '    }\n'
        '\n'
        'err_rst:\n'
        '    free_irq(fp_dev->irq, fp_dev);\n'
        '    gpio_direction_input(fp_dev->int_port);\n'
        '\n'
        'err_irq:\n'
        '    gpio_free(fp_dev->int_port);\n'
    )
    new_err_unwind = (
        'err_input:\n'
        '    free_irq(fp_dev->irq, fp_dev);\n'
        '    gpio_direction_input(fp_dev->int_port);\n'
        '\n'
        'err_irq:\n'
        '    gpio_free(fp_dev->int_port);\n'
        '    if (fp_dev->rst_port >= 0 ) {\n'
        '        gpio_free(fp_dev->rst_port);\n'
        '    }\n'
    )
    assert old_err_unwind in sc, "Failed to find err_input/err_rst/err_irq unwind block in silead_fp_sprd.c"
    sc = sc.replace(old_err_unwind, new_err_unwind, 1)

    sc = sc.replace(
        "    if ( fp_dev->avdd_ldo ) {\n        regulator_disable(fp_dev->avdd_ldo);",
        "    if ( fp_dev->avdd_ldo ) {\n        if (regulator_is_enabled(fp_dev->avdd_ldo) > 0)\n            regulator_disable(fp_dev->avdd_ldo);",
        1,
    )
    sc = sc.replace(
        "    if ( fp_dev->vddio_ldo ) {\n        regulator_disable(fp_dev->vddio_ldo);",
        "    if ( fp_dev->vddio_ldo ) {\n        if (regulator_is_enabled(fp_dev->vddio_ldo) > 0)\n            regulator_disable(fp_dev->vddio_ldo);",
        1,
    )
    open(p_sprd, "w").write(sc)
    print("Patched silead_fp_sprd.c: 2.8-3.3V avdd + IS_ERR guards + safe GPIO request + non-fatal pinctrl")

s_core = open(p_core, "r").read()
if "x6525: clean gpio_free on deinit" not in s_core:
    old_deinit = (
        '            silfp_pwdn(fp_dev, SIFP_PWDN_POWEROFF);\n'
        '            fp_dev->irq_no_use = 0;\n'
        '            fp_dev->int_port = -1;\n'
        '            fp_dev->rst_port = -1;\n'
    )
    new_deinit = (
        '            silfp_pwdn(fp_dev, SIFP_PWDN_POWEROFF);\n'
        '            /* x6525: clean gpio_free on deinit so Goodix/Silead share GPIOs safely */\n'
        '            if (fp_dev->int_port >= 0) {\n'
        '                gpio_direction_input(fp_dev->int_port);\n'
        '                gpio_free(fp_dev->int_port);\n'
        '            }\n'
        '            if (fp_dev->rst_port >= 0) {\n'
        '                gpio_free(fp_dev->rst_port);\n'
        '            }\n'
        '            fp_dev->irq_no_use = 0;\n'
        '            fp_dev->int_port = -1;\n'
        '            fp_dev->rst_port = -1;\n'
    )
    assert old_deinit in s_core, "Failed to find silfp_resource_deinit block in silead_fp.c"
    s_core = s_core.replace(old_deinit, new_deinit, 1)
    open(p_core, "w").write(s_core)
    print("Patched silead_fp.c: clean gpio_free in silfp_resource_deinit()")
PYEOF
fi

# 4c2) Stage & build goodix_fp.ko for X6525 Goodix fingerprint hardware (/dev/goodix_fp, goodix,goodix-fp)
GOODIX_DIR="$MODULES_DIR/kernel5.15/input/fingerprint/goodix"
mkdir -p "$GOODIX_DIR"
cat > "$GOODIX_DIR/Kbuild" <<'EOF'
KO_MODULE_NAME := goodix_fp
obj-m := $(KO_MODULE_NAME).o
EOF
cat > "$GOODIX_DIR/goodix_fp.c" <<'EOF'
// SPDX-License-Identifier: GPL-2.0-only
/*
 * Goodix Fingerprint Driver (TEE / Trusty platform device) for Unisoc UMS9230 5.15
 * Matches stock X6525 /fingerprint@1 ("goodix,goodix-fp") and gf_fingerprint.default.so ABI:
 *  - Char device: /dev/goodix_fp
 *  - Netlink protocol: NETLINK_TEST (25), reported to HAL via GF_IOC_INIT
 *  - Lazy GPIO/IRQ/regulator acquisition on open() so silead_fp & goodix_fp coexist cleanly
 */

#include <linux/init.h>
#include <linux/module.h>
#include <linux/ioctl.h>
#include <linux/fs.h>
#include <linux/device.h>
#include <linux/input.h>
#include <linux/err.h>
#include <linux/errno.h>
#include <linux/mutex.h>
#include <linux/slab.h>
#include <linux/compat.h>
#include <linux/delay.h>
#include <linux/uaccess.h>
#include <linux/interrupt.h>
#include <linux/irq.h>
#include <linux/gpio.h>
#include <linux/of_gpio.h>
#include <linux/of_device.h>
#include <linux/platform_device.h>
#include <linux/regulator/consumer.h>
#include <linux/pm_wakeup.h>
#include <linux/cdev.h>
#include <linux/spinlock.h>
#include <linux/notifier.h>
#include <net/sock.h>
#include <net/netlink.h>
#ifdef CONFIG_PULSECORE
#include <linux/pulsecore.h>
#endif

#define GF_DEV_NAME          "goodix_fp"
#define GF_CLASS_NAME        "goodix_fp"
#define GF_INPUT_NAME        "qwerty"
#define GF_NETLINK_ROUTE     25
#define GF_NL_MAX_MSGSIZE    32

#define GF_NET_EVENT_IRQ        1
#define GF_NET_EVENT_FB_BLACK   2
#define GF_NET_EVENT_FB_UNBLACK 3

#define GF_AVDD_MIN_UV       2800000
#define GF_AVDD_MAX_UV       3300000

enum gf_key_event {
	GF_KEY_NONE = 0,
	GF_KEY_HOME,
	GF_KEY_POWER,
	GF_KEY_MENU,
	GF_KEY_BACK,
	GF_KEY_CAMERA,
};

struct gf_key {
	enum gf_key_event key;
	u32 value;
};

enum gf_nav_event {
	GF_NAV_NONE = 0,
	GF_NAV_FINGER_UP,
	GF_NAV_FINGER_DOWN,
	GF_NAV_UP,
	GF_NAV_DOWN,
	GF_NAV_LEFT,
	GF_NAV_RIGHT,
	GF_NAV_CLICK,
	GF_NAV_HEAVY,
	GF_NAV_LONG_PRESS,
	GF_NAV_DOUBLE_CLICK,
};

struct gf_ioc_chip_info {
	u8 vendor_id;
	u8 mode;
	u8 operation;
	u8 reserved[5];
};

#define GF_IOC_MAGIC            'g'
#define GF_IOC_INIT             _IOR(GF_IOC_MAGIC, 0, u8)
#define GF_IOC_EXIT             _IO(GF_IOC_MAGIC, 1)
#define GF_IOC_RESET            _IO(GF_IOC_MAGIC, 2)
#define GF_IOC_ENABLE_IRQ       _IO(GF_IOC_MAGIC, 3)
#define GF_IOC_DISABLE_IRQ      _IO(GF_IOC_MAGIC, 4)
#define GF_IOC_ENABLE_SPI_CLK   _IOW(GF_IOC_MAGIC, 5, u32)
#define GF_IOC_DISABLE_SPI_CLK  _IO(GF_IOC_MAGIC, 6)
#define GF_IOC_ENABLE_POWER     _IO(GF_IOC_MAGIC, 7)
#define GF_IOC_DISABLE_POWER    _IO(GF_IOC_MAGIC, 8)
#define GF_IOC_INPUT_KEY_EVENT  _IOW(GF_IOC_MAGIC, 9, struct gf_key)
#define GF_IOC_ENTER_SLEEP_MODE _IO(GF_IOC_MAGIC, 10)
#define GF_IOC_GET_FW_INFO      _IOR(GF_IOC_MAGIC, 11, u8)
#define GF_IOC_REMOVE           _IO(GF_IOC_MAGIC, 12)
#define GF_IOC_CHIP_INFO        _IOW(GF_IOC_MAGIC, 13, struct gf_ioc_chip_info)
#define GF_IOC_NAV_EVENT        _IOW(GF_IOC_MAGIC, 14, u32)

struct gf_dev {
	struct platform_device *pdev;
	struct device *dev;
	struct cdev cdev;
	dev_t devt;
	struct class *cls;
	struct input_dev *input;
	struct wakeup_source *ws;
	struct regulator *avdd;
	struct mutex lock;
	spinlock_t irq_lock;
	int irq_gpio;
	int reset_gpio;
	int irq;
	bool hw_acquired;
	bool irq_enabled;
	bool power_enabled;
	unsigned int users;
#ifdef CONFIG_PULSECORE
	struct notifier_block screen_nb;
	bool screen_nb_registered;
#endif
};

static struct sock *gf_nl_sk;
static u32 gf_nl_pid;
static struct gf_dev *g_gf_dev;

static int gf_sendnlmsg(char msg)
{
	struct sk_buff *skb;
	struct nlmsghdr *nlh;
	int len = NLMSG_SPACE(GF_NL_MAX_MSGSIZE);
	int ret;

	if (!gf_nl_sk || !gf_nl_pid)
		return -ENODEV;

	skb = alloc_skb(len, GFP_ATOMIC);
	if (!skb)
		return -ENOMEM;

	nlh = nlmsg_put(skb, 0, 0, 0, GF_NL_MAX_MSGSIZE, 0);
	if (!nlh) {
		kfree_skb(skb);
		return -EMSGSIZE;
	}

	NETLINK_CB(skb).portid = 0;
	NETLINK_CB(skb).dst_group = 0;
	*(char *)NLMSG_DATA(nlh) = msg;

	ret = netlink_unicast(gf_nl_sk, skb, gf_nl_pid, MSG_DONTWAIT);
	return ret > 0 ? 0 : ret;
}

static void gf_nl_data_ready(struct sk_buff *__skb)
{
	struct sk_buff *skb;
	struct nlmsghdr *nlh;

	skb = skb_get(__skb);
	if (skb && skb->len >= NLMSG_SPACE(0)) {
		nlh = nlmsg_hdr(skb);
		gf_nl_pid = nlh->nlmsg_pid;
	}
	if (skb)
		kfree_skb(skb);
}

static int gf_netlink_init(void)
{
	struct netlink_kernel_cfg cfg = {
		.input = gf_nl_data_ready,
	};

	gf_nl_sk = netlink_kernel_create(&init_net, GF_NETLINK_ROUTE, &cfg);
	if (!gf_nl_sk) {
		pr_err("goodix_fp: failed to create netlink socket %d\n", GF_NETLINK_ROUTE);
		return -ENOMEM;
	}
	return 0;
}

static void gf_netlink_exit(void)
{
	if (gf_nl_sk) {
		netlink_kernel_release(gf_nl_sk);
		gf_nl_sk = NULL;
	}
	gf_nl_pid = 0;
}

#ifdef CONFIG_PULSECORE
static int gf_screen_notifier_cb(struct notifier_block *nb,
				 unsigned long action, void *data)
{
	if (action)
		gf_sendnlmsg(GF_NET_EVENT_FB_UNBLACK);
	else
		gf_sendnlmsg(GF_NET_EVENT_FB_BLACK);
	return NOTIFY_OK;
}
#endif

static void gf_enable_irq(struct gf_dev *gf)
{
	unsigned long flags;

	if (gf->irq <= 0)
		return;
	spin_lock_irqsave(&gf->irq_lock, flags);
	if (!gf->irq_enabled) {
		enable_irq(gf->irq);
		gf->irq_enabled = true;
	}
	spin_unlock_irqrestore(&gf->irq_lock, flags);
}

static void gf_disable_irq(struct gf_dev *gf)
{
	unsigned long flags;

	if (gf->irq <= 0)
		return;
	spin_lock_irqsave(&gf->irq_lock, flags);
	if (gf->irq_enabled) {
		disable_irq_nosync(gf->irq);
		gf->irq_enabled = false;
	}
	spin_unlock_irqrestore(&gf->irq_lock, flags);
}

static irqreturn_t gf_irq_handler(int irq, void *handle)
{
	struct gf_dev *gf = handle;

	if (gf->ws)
		__pm_wakeup_event(gf->ws, 1000);
	gf_sendnlmsg(GF_NET_EVENT_IRQ);
	return IRQ_HANDLED;
}

static int gf_power_on(struct gf_dev *gf)
{
	int rc;

	if (!gf->avdd || gf->power_enabled)
		return 0;

	rc = regulator_set_voltage(gf->avdd, GF_AVDD_MIN_UV, GF_AVDD_MAX_UV);
	if (rc)
		dev_warn(gf->dev, "avdd set_voltage failed: %d\n", rc);

	rc = regulator_enable(gf->avdd);
	if (rc) {
		dev_err(gf->dev, "avdd enable failed: %d\n", rc);
		return rc;
	}
	gf->power_enabled = true;
	msleep(10);
	return 0;
}

static int gf_power_off(struct gf_dev *gf)
{
	int rc;

	if (!gf->avdd || !gf->power_enabled)
		return 0;

	rc = regulator_disable(gf->avdd);
	if (rc)
		dev_err(gf->dev, "avdd disable failed: %d\n", rc);
	gf->power_enabled = false;
	return rc;
}

static void gf_hw_reset(struct gf_dev *gf, unsigned int delay_ms)
{
	if (!gpio_is_valid(gf->reset_gpio))
		return;
	gpio_direction_output(gf->reset_gpio, 0);
	usleep_range(10000, 11000);
	gpio_set_value(gf->reset_gpio, 1);
	if (delay_ms)
		mdelay(delay_ms);
}

static int gf_hw_acquire(struct gf_dev *gf)
{
	struct device_node *np = gf->dev->of_node;
	int rc;

	if (gf->hw_acquired)
		return 0;

	gf->reset_gpio = of_get_named_gpio(np, "fp-gpio-reset", 0);
	if (!gpio_is_valid(gf->reset_gpio)) {
		dev_err(gf->dev, "missing fp-gpio-reset (%d)\n", gf->reset_gpio);
		return -ENODEV;
	}
	gf->irq_gpio = of_get_named_gpio(np, "fp-gpio-irq", 0);
	if (!gpio_is_valid(gf->irq_gpio)) {
		dev_err(gf->dev, "missing fp-gpio-irq (%d)\n", gf->irq_gpio);
		return -ENODEV;
	}

	rc = gpio_request(gf->reset_gpio, "goodix_reset");
	if (rc) {
		dev_err(gf->dev, "gpio_request reset(%d) failed: %d\n", gf->reset_gpio, rc);
		return rc;
	}
	gpio_direction_output(gf->reset_gpio, 1);

	rc = gpio_request(gf->irq_gpio, "goodix_irq");
	if (rc) {
		dev_err(gf->dev, "gpio_request irq(%d) failed: %d\n", gf->irq_gpio, rc);
		goto err_irq_gpio;
	}
	gpio_direction_input(gf->irq_gpio);

	gf->avdd = regulator_get_optional(gf->dev, "avdd");
	if (IS_ERR(gf->avdd)) {
		dev_info(gf->dev, "optional avdd regulator not found (%ld)\n", PTR_ERR(gf->avdd));
		gf->avdd = NULL;
	}
	gf_power_on(gf);

	gf->irq = gpio_to_irq(gf->irq_gpio);
	if (gf->irq < 0) {
		dev_err(gf->dev, "gpio_to_irq(%d) failed: %d\n", gf->irq_gpio, gf->irq);
		rc = gf->irq;
		goto err_irq;
	}

	gf->irq_enabled = true;
	rc = request_threaded_irq(gf->irq, NULL, gf_irq_handler,
				  IRQF_TRIGGER_RISING | IRQF_ONESHOT,
				  "fp-gpio-irq", gf);
	if (rc) {
		dev_err(gf->dev, "request_threaded_irq(%d) failed: %d\n", gf->irq, rc);
		gf->irq = -1;
		gf->irq_enabled = false;
		goto err_irq;
	}
	gf_disable_irq(gf);
	enable_irq_wake(gf->irq);

	gf->hw_acquired = true;
	dev_info(gf->dev, "acquired rst=%d irq_gpio=%d irq=%d avdd=%s\n",
		 gf->reset_gpio, gf->irq_gpio, gf->irq, gf->avdd ? "yes" : "none");
	return 0;

err_irq:
	gf_power_off(gf);
	if (gf->avdd) {
		regulator_put(gf->avdd);
		gf->avdd = NULL;
	}
	gpio_free(gf->irq_gpio);
err_irq_gpio:
	gpio_free(gf->reset_gpio);
	gf->reset_gpio = -1;
	gf->irq_gpio = -1;
	return rc;
}

static void gf_hw_release(struct gf_dev *gf)
{
	if (!gf->hw_acquired)
		return;

	if (gf->irq > 0) {
		disable_irq_wake(gf->irq);
		gf_disable_irq(gf);
		free_irq(gf->irq, gf);
		gf->irq = -1;
	}
	gf_power_off(gf);
	if (gf->avdd) {
		regulator_put(gf->avdd);
		gf->avdd = NULL;
	}
	if (gpio_is_valid(gf->irq_gpio)) {
		gpio_free(gf->irq_gpio);
		gf->irq_gpio = -1;
	}
	if (gpio_is_valid(gf->reset_gpio)) {
		gpio_free(gf->reset_gpio);
		gf->reset_gpio = -1;
	}
	gf->hw_acquired = false;
}

static void gf_report_key(struct gf_dev *gf, unsigned int code, u32 val)
{
	if (!gf->input || !code)
		return;
	input_report_key(gf->input, code, val ? 1 : 0);
	input_sync(gf->input);
}

static long gf_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)
{
	struct gf_dev *gf = filp->private_data;
	u8 netlink_route = GF_NETLINK_ROUTE;
	u8 fw_info = 0;
	struct gf_key k;
	u32 nav = 0;
	unsigned int keycode = 0;
	int retval = 0;

	if (!gf)
		return -ENODEV;
	if (_IOC_TYPE(cmd) != GF_IOC_MAGIC)
		return -ENOTTY;

	switch (cmd) {
	case GF_IOC_INIT:
		if (copy_to_user((void __user *)arg, &netlink_route, sizeof(u8)))
			retval = -EFAULT;
		break;
	case GF_IOC_EXIT:
		break;
	case GF_IOC_RESET:
		gf_hw_reset(gf, 3);
		break;
	case GF_IOC_ENABLE_IRQ:
		gf_enable_irq(gf);
		break;
	case GF_IOC_DISABLE_IRQ:
		gf_disable_irq(gf);
		break;
	case GF_IOC_ENABLE_SPI_CLK:
	case GF_IOC_DISABLE_SPI_CLK:
	case GF_IOC_ENTER_SLEEP_MODE:
	case GF_IOC_CHIP_INFO:
		break;
	case GF_IOC_ENABLE_POWER:
		retval = gf_power_on(gf);
		break;
	case GF_IOC_DISABLE_POWER:
		retval = gf_power_off(gf);
		break;
	case GF_IOC_GET_FW_INFO:
		if (copy_to_user((void __user *)arg, &fw_info, sizeof(u8)))
			retval = -EFAULT;
		break;
	case GF_IOC_REMOVE:
		mutex_lock(&gf->lock);
		gf_hw_release(gf);
		mutex_unlock(&gf->lock);
		break;
	case GF_IOC_INPUT_KEY_EVENT:
		if (copy_from_user(&k, (void __user *)arg, sizeof(k))) {
			retval = -EFAULT;
			break;
		}
		switch (k.key) {
		case GF_KEY_HOME:   keycode = KEY_HOME; break;
		case GF_KEY_POWER:  keycode = KEY_POWER; break;
		case GF_KEY_MENU:   keycode = KEY_MENU; break;
		case GF_KEY_BACK:   keycode = KEY_BACK; break;
		case GF_KEY_CAMERA: keycode = KEY_CAMERA; break;
		default: break;
		}
		gf_report_key(gf, keycode, k.value);
		break;
	case GF_IOC_NAV_EVENT:
		if (copy_from_user(&nav, (void __user *)arg, sizeof(nav))) {
			retval = -EFAULT;
			break;
		}
		switch (nav) {
		case GF_NAV_UP:           keycode = KEY_UP; break;
		case GF_NAV_DOWN:         keycode = KEY_DOWN; break;
		case GF_NAV_LEFT:         keycode = KEY_LEFT; break;
		case GF_NAV_RIGHT:        keycode = KEY_RIGHT; break;
		case GF_NAV_CLICK:        keycode = KEY_VOLUMEDOWN; break;
		case GF_NAV_DOUBLE_CLICK: keycode = KEY_VOLUMEUP; break;
		case GF_NAV_LONG_PRESS:   keycode = KEY_SEARCH; break;
		case GF_NAV_HEAVY:        keycode = KEY_CHAT; break;
		default: break;
		}
		if (keycode) {
			gf_report_key(gf, keycode, 1);
			gf_report_key(gf, keycode, 0);
		}
		break;
	default:
		dev_dbg(gf->dev, "unhandled ioctl nr=%u cmd=0x%x\n", _IOC_NR(cmd), cmd);
		break;
	}

	return retval;
}

#ifdef CONFIG_COMPAT
static long gf_compat_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)
{
	return gf_ioctl(filp, cmd, (unsigned long)compat_ptr(arg));
}
#endif

static int gf_open(struct inode *inode, struct file *filp)
{
	struct gf_dev *gf = g_gf_dev;
	int rc = 0;

	if (!gf)
		return -ENODEV;

	mutex_lock(&gf->lock);
	if (gf->users == 0) {
		rc = gf_hw_acquire(gf);
		if (rc) {
			mutex_unlock(&gf->lock);
			return rc;
		}
	}
	gf->users++;
	filp->private_data = gf;
	nonseekable_open(inode, filp);
	mutex_unlock(&gf->lock);
	return 0;
}

static int gf_release(struct inode *inode, struct file *filp)
{
	struct gf_dev *gf = filp->private_data;

	if (!gf)
		return 0;

	mutex_lock(&gf->lock);
	if (gf->users > 0)
		gf->users--;
	if (gf->users == 0)
		gf_hw_release(gf);
	filp->private_data = NULL;
	mutex_unlock(&gf->lock);
	return 0;
}

static const struct file_operations gf_fops = {
	.owner          = THIS_MODULE,
	.unlocked_ioctl = gf_ioctl,
#ifdef CONFIG_COMPAT
	.compat_ioctl   = gf_compat_ioctl,
#endif
	.open           = gf_open,
	.release        = gf_release,
};

static char *gf_devnode(struct device *dev, umode_t *mode)
{
	if (mode)
		*mode = 0666;
	return kasprintf(GFP_KERNEL, "%s", GF_DEV_NAME);
}

static int gf_probe(struct platform_device *pdev)
{
	struct gf_dev *gf;
	struct device *cdev_node;
	int rc;

	gf = devm_kzalloc(&pdev->dev, sizeof(*gf), GFP_KERNEL);
	if (!gf)
		return -ENOMEM;

	gf->pdev = pdev;
	gf->dev = &pdev->dev;
	gf->irq_gpio = -1;
	gf->reset_gpio = -1;
	gf->irq = -1;
	mutex_init(&gf->lock);
	spin_lock_init(&gf->irq_lock);
	platform_set_drvdata(pdev, gf);

	gf->input = devm_input_allocate_device(&pdev->dev);
	if (gf->input) {
		gf->input->name = GF_INPUT_NAME;
		input_set_capability(gf->input, EV_KEY, KEY_HOME);
		input_set_capability(gf->input, EV_KEY, KEY_POWER);
		input_set_capability(gf->input, EV_KEY, KEY_MENU);
		input_set_capability(gf->input, EV_KEY, KEY_BACK);
		input_set_capability(gf->input, EV_KEY, KEY_CAMERA);
		input_set_capability(gf->input, EV_KEY, KEY_UP);
		input_set_capability(gf->input, EV_KEY, KEY_DOWN);
		input_set_capability(gf->input, EV_KEY, KEY_LEFT);
		input_set_capability(gf->input, EV_KEY, KEY_RIGHT);
		input_set_capability(gf->input, EV_KEY, KEY_VOLUMEDOWN);
		input_set_capability(gf->input, EV_KEY, KEY_VOLUMEUP);
		input_set_capability(gf->input, EV_KEY, KEY_SEARCH);
		input_set_capability(gf->input, EV_KEY, KEY_CHAT);
		rc = input_register_device(gf->input);
		if (rc) {
			dev_warn(&pdev->dev, "input_register_device failed: %d\n", rc);
			gf->input = NULL;
		}
	}

	gf->ws = wakeup_source_register(&pdev->dev, "goodix_fp_ws");

	rc = alloc_chrdev_region(&gf->devt, 0, 1, GF_DEV_NAME);
	if (rc) {
		dev_err(&pdev->dev, "alloc_chrdev_region failed: %d\n", rc);
		goto err_ws;
	}

	cdev_init(&gf->cdev, &gf_fops);
	gf->cdev.owner = THIS_MODULE;
	rc = cdev_add(&gf->cdev, gf->devt, 1);
	if (rc) {
		dev_err(&pdev->dev, "cdev_add failed: %d\n", rc);
		goto err_chrdev;
	}

	gf->cls = class_create(THIS_MODULE, GF_CLASS_NAME);
	if (IS_ERR(gf->cls)) {
		rc = PTR_ERR(gf->cls);
		goto err_cdev;
	}
	gf->cls->devnode = gf_devnode;

	cdev_node = device_create(gf->cls, &pdev->dev, gf->devt, gf, GF_DEV_NAME);
	if (IS_ERR(cdev_node)) {
		rc = PTR_ERR(cdev_node);
		goto err_class;
	}

	rc = gf_netlink_init();
	if (rc)
		goto err_dev;

	g_gf_dev = gf;
#ifdef CONFIG_PULSECORE
	gf->screen_nb.notifier_call = gf_screen_notifier_cb;
	if (!pulsecore_register_screen_notifier(&gf->screen_nb))
		gf->screen_nb_registered = true;
	else
		dev_warn(&pdev->dev, "goodix_fp: failed to register screen notifier\n");
#endif
	dev_info(&pdev->dev, "goodix_fp probed (/dev/%s, netlink=%d)\n",
		 GF_DEV_NAME, GF_NETLINK_ROUTE);
	return 0;

err_dev:
	device_destroy(gf->cls, gf->devt);
err_class:
	class_destroy(gf->cls);
err_cdev:
	cdev_del(&gf->cdev);
err_chrdev:
	unregister_chrdev_region(gf->devt, 1);
err_ws:
	if (gf->ws)
		wakeup_source_unregister(gf->ws);
	return rc;
}

static int gf_remove(struct platform_device *pdev)
{
	struct gf_dev *gf = platform_get_drvdata(pdev);

	if (!gf)
		return 0;
#ifdef CONFIG_PULSECORE
	if (gf->screen_nb_registered) {
		pulsecore_unregister_screen_notifier(&gf->screen_nb);
		gf->screen_nb_registered = false;
	}
#endif
	g_gf_dev = NULL;
	gf_netlink_exit();
	mutex_lock(&gf->lock);
	gf_hw_release(gf);
	mutex_unlock(&gf->lock);
	device_destroy(gf->cls, gf->devt);
	class_destroy(gf->cls);
	cdev_del(&gf->cdev);
	unregister_chrdev_region(gf->devt, 1);
	if (gf->ws)
		wakeup_source_unregister(gf->ws);
	return 0;
}

static const struct of_device_id gf_of_match[] = {
	{ .compatible = "goodix,goodix-fp" },
	{ }
};
MODULE_DEVICE_TABLE(of, gf_of_match);

static struct platform_driver gf_driver = {
	.driver = {
		.name = GF_DEV_NAME,
		.of_match_table = gf_of_match,
	},
	.probe  = gf_probe,
	.remove = gf_remove,
};

module_platform_driver(gf_driver);

MODULE_AUTHOR("X6525 5.15 Port");
MODULE_DESCRIPTION("Goodix Fingerprint Platform Driver for Unisoc UMS9230 5.15");
MODULE_LICENSE("GPL");
EOF

# 4c-2) Align camera stack ABI (isp2.6, sensor, cpp) to X6525 stock Android 13 HAL
# Realme 5.15's cam_sys + sprd_camsys.h + sprd_isp_2v6.h + sprd_cpp.h + sprd_sensor.h
# broke every camera ioctl struct size and removed 32-bit CONFIG_COMPAT sensor ioctls.
# Stock X6525 kernel_transsion_ums9230 camera/core/isp2.6 already has native Linux 5.15
# sprd_dmabuf + dma_heap porting built in (cam_kernel_adapt.h / cam_porting.c).
TRANSSION_CAM_DIR="${TRANSSION_CAM_DIR:-$ROOT_DIR/transsion/kernel_modules/common/camera}"
if [ -d "$TRANSSION_CAM_DIR/core/isp2.6" ]; then
  echo "--- Overlaying stock X6525 isp2.6 / sensor / interface camera ABI ---"
  rm -rf "$MODULES_DIR/common/camera/common" "$MODULES_DIR/common/camera/sensor"
  cp -a "$TRANSSION_CAM_DIR/common" "$MODULES_DIR/common/camera/common"
  cp -a "$TRANSSION_CAM_DIR/sensor" "$MODULES_DIR/common/camera/sensor"
  cp -af "$TRANSSION_CAM_DIR/interface/"*.h "$MODULES_DIR/common/camera/interface/"
  rm -rf "$MODULES_DIR/common/camera/core/isp2.6"
  cp -a "$TRANSSION_CAM_DIR/core/isp2.6" "$MODULES_DIR/common/camera/core/isp2.6"
  cp -af "$TRANSSION_CAM_DIR/core/Kbuild" "$MODULES_DIR/common/camera/core/Kbuild"
  cp -af "$TRANSSION_CAM_DIR/core/Makefile" "$MODULES_DIR/common/camera/core/Makefile"

  # Keep isp2.6 selected on kernel5.15 instead of overriding to cam_sys
  sed -i '/ISP_DIR := cam_sys/d' "$MODULES_DIR/common/camera/core/Kbuild"

  # Include <linux/sprd_dmabuf.h> + <linux/fcntl.h> for 5.15 sprd_dmabuf prototypes and O_RDWR|O_CLOEXEC
  # Also fix silent ioctl drops in isp2.6/src/cam_core.c + cam_ioctl.c when Android 13 HALs pass
  # trailing fields in SPRD_IMG_IO_START_CAPTURE (nr 27) or SPRD_IMG_IO_SET_FUNCTION_MODE (nr 49).
  python3 - "$MODULES_DIR/common/camera/core/isp2.6/inc/cam_kernel_adapt.h" \
            "$MODULES_DIR/common/camera/core/isp2.6/src/cam_porting.c" \
            "$MODULES_DIR/common/camera/interface/cam_sys/sprd_cpp.h" \
            "$MODULES_DIR/common/camera/core/isp2.6/src/cam_ioctl.c" \
            "$MODULES_DIR/common/camera/core/isp2.6/src/cam_core.c" <<'PYEOF'
import sys
p_adapt, p_port, p_cpp, p_ioctl, p_core = sys.argv[1:6]

s = open(p_adapt, "r").read().replace("\r\n", "\n")
assert "#include <uapi/linux/sprd_dmabuf.h>" in s, "cam_kernel_adapt.h mismatch"
s = s.replace("#include <uapi/linux/sprd_dmabuf.h>", "#include <linux/fcntl.h>\n#include <linux/sprd_dmabuf.h>")
open(p_adapt, "w").write(s)

p = open(p_port, "r").read().replace("\r\n", "\n")
assert "return ion_alloc(len, heap_id_mask, flags);" in p, "cam_porting.c mismatch"
old_ion = """struct dma_buf * cam_ion_alloc(size_t len, unsigned int heap_id_mask,
\t\t\t\t\tunsigned int flags)
{
\treturn ion_alloc(len, heap_id_mask, flags);
}"""
new_ion = """struct dma_buf * cam_ion_alloc(size_t len, unsigned int heap_id_mask,
\t\t\t\t\tunsigned int flags)
{
#if (LINUX_VERSION_CODE >= KERNEL_VERSION(5, 15, 0))
\treturn NULL;
#else
\treturn ion_alloc(len, heap_id_mask, flags);
#endif
}"""
if old_ion in p:
    p = p.replace(old_ion, new_ion, 1)
else:
    p = p.replace("return ion_alloc(len, heap_id_mask, flags);",
                  "#if (LINUX_VERSION_CODE >= KERNEL_VERSION(5, 15, 0))\n\treturn NULL;\n#else\n\treturn ion_alloc(len, heap_id_mask, flags);\n#endif", 1)
# Avoid leaking dma_heap reference on every camera buffer allocation
old_alloc = "\tbuf_info->dmabuf_p[0] = dma_heap_buffer_alloc(dmaheap, size, O_RDWR | O_CLOEXEC, 0);\n\treturn ret;"
new_alloc = "\tbuf_info->dmabuf_p[0] = dma_heap_buffer_alloc(dmaheap, size, O_RDWR | O_CLOEXEC, 0);\n\tdma_heap_put(dmaheap);\n\treturn ret;"
if old_alloc in p:
    p = p.replace(old_alloc, new_alloc, 1)
open(p_port, "w").write(p)

# Align sprd_cpp_addr in interface/cam_sys/sprd_cpp.h too (5.4 uses unsigned int y/u/v)
c = open(p_cpp, "r").read().replace("\r\n", "\n")
old_addr = "struct sprd_cpp_addr {\n\tunsigned long long y;\n\tunsigned long long u;\n\tunsigned long long v;\n\tint mfd[3];\n};"
new_addr = "struct sprd_cpp_addr {\n\tunsigned int y;\n\tunsigned int u;\n\tunsigned int v;\n\tunsigned int mfd[3];\n};"
if old_addr in c:
    c = c.replace(old_addr, new_addr, 1)
    open(p_cpp, "w").write(c)
    print("Aligned struct sprd_cpp_addr to X6525 5.4 ABI in interface/cam_sys/sprd_cpp.h")

# Add size-safe function_mode helper to cam_ioctl.c (handles shorter/longer trailing-field HAL structs)
ci = open(p_ioctl, "r").read().replace("\r\n", "\n")
if "camioctl_function_mode_set_sz(" not in ci:
    old_fm_hdr = "static int camioctl_function_mode_set(struct camera_module *module,\n\t\tunsigned long arg)\n{"
    assert old_fm_hdr in ci, "cam_ioctl.c camioctl_function_mode_set anchor mismatch"
    fm_sz_fn = """static int camioctl_function_mode_set_sz(struct camera_module *module,
\t\tunsigned long arg, size_t user_sz)
{
\tstruct sprd_img_function_mode kparam;
\tstruct cam_hw_info *hw = module->grp->hw_info;
\tsize_t csz = min_t(size_t, user_sz, sizeof(kparam));

\tmemset(&kparam, 0, sizeof(kparam));
\tif (copy_from_user(&kparam, (void __user *)arg, csz)) {
\t\tpr_err("fail to copy from user\\n");
\t\treturn -EFAULT;
\t}

\tmodule->cam_uinfo.is_4in1 = kparam.need_4in1;
\tmodule->cam_uinfo.is_dual = kparam.dual_cam;
\tmodule->cam_uinfo.is_raw_alg = kparam.is_raw_alg;
\tmodule->cam_uinfo.param_frame_sync = kparam.param_frame_sync;
\tmodule->cam_uinfo.raw_alg_type = kparam.raw_alg_type;
\tmodule->cam_uinfo.fdr_cap_pre_num = kparam.fdr_preview_captured_num;
\tmodule->cam_uinfo.zoom_conflict_with_ltm = kparam.zoom_conflict_with_ltm;
\tmodule->cam_uinfo.need_dcam_raw = kparam.need_dcam_raw;
\tmodule->cam_uinfo.virtualsensor = kparam.virtualsensor;
\tmodule->master_flag = kparam.master_flag;
\tmodule->cam_uinfo.ipg_skip_first_frm = kparam.ipg_skip_first_frm;

\tmodule->cam_uinfo.is_rgb_ltm = hw->ip_isp->rgb_ltm_support;
\tmodule->cam_uinfo.is_yuv_ltm = hw->ip_isp->yuv_ltm_support;
\tmodule->cam_uinfo.is_rgb_gtm = hw->ip_isp->rgb_gtm_support;
\tif (g_pyr_dec_offline_bypass || module->channel[CAM_CH_CAP].ch_uinfo.is_high_fps
\t\t|| module->cam_uinfo.sn_size.w > DCAM_64M_WIDTH)
\t\tmodule->cam_uinfo.is_pyr_dec = 0;
\telse
\t\tmodule->cam_uinfo.is_pyr_dec = hw->ip_isp->pyr_dec_support;
\tmodule->cam_uinfo.need_nonzsl_cap_statis = 0;

\tpr_info("4in1:[%d], rgb_ltm[%d], yuv_ltm[%d], gtm[%d], dual[%d], dec %d, raw_alg_type:%d, zoom_conflict_with_ltm %d,"
\t\t" %d. dcam_raw %d, param_frame_sync:%d,virtualsensor %d, master_flag:%d, ipg_skip_first_frm %d\\n",
\t\tmodule->cam_uinfo.is_4in1, module->cam_uinfo.is_rgb_ltm,
\t\tmodule->cam_uinfo.is_yuv_ltm, module->cam_uinfo.is_rgb_gtm,
\t\tmodule->cam_uinfo.is_dual, module->cam_uinfo.is_pyr_dec,
\t\tmodule->cam_uinfo.raw_alg_type,
\t\tmodule->cam_uinfo.zoom_conflict_with_ltm,
\t\tmodule->cam_uinfo.is_raw_alg,
\t\tmodule->cam_uinfo.need_dcam_raw,
\t\tmodule->cam_uinfo.param_frame_sync,
\t\tmodule->cam_uinfo.virtualsensor,
\t\tmodule->master_flag, module->cam_uinfo.ipg_skip_first_frm);
\treturn 0;
}

"""
    ci = ci.replace(old_fm_hdr, fm_sz_fn + old_fm_hdr, 1)
    open(p_ioctl, "w").write(ci)
    print("Patched cam_ioctl.c: added camioctl_function_mode_set_sz() for trailing-field ABI compat")

# Allow trailing-field size-compatible dispatch for START_CAPTURE & SET_FUNCTION_MODE in cam_core.c,
# and upgrade any other ioctl mismatch from silent pr_debug() to pr_warn_ratelimited().
cc = open(p_core, "r").read().replace("\r\n", "\n")
if "compat-size ioctl" not in cc:
    old_chk = (
        "\tioctl_cmd_p = &ioctl_cmds_table[nr];\n"
        "\tif (unlikely((ioctl_cmd_p->cmd != cmd) ||\n"
        "\t\t\t(ioctl_cmd_p->cmd_proc == NULL))) {\n"
        "\t\tpr_debug(\"unsupported cmd_k: 0x%x, cmd_u: 0x%x, nr: %d\\n\",\n"
        "\t\t\tioctl_cmd_p->cmd, cmd, nr);\n"
        "\t\treturn 0;\n"
        "\t}"
    )
    new_chk = (
        "\tioctl_cmd_p = &ioctl_cmds_table[nr];\n"
        "\tif (unlikely((ioctl_cmd_p->cmd != cmd) ||\n"
        "\t\t\t(ioctl_cmd_p->cmd_proc == NULL))) {\n"
        "\t\tbool compat_size_ok = false;\n"
        "\n"
        "\t\tif (ioctl_cmd_p->cmd_proc != NULL &&\n"
        "\t\t    _IOC_TYPE(cmd) == _IOC_TYPE(ioctl_cmd_p->cmd) &&\n"
        "\t\t    _IOC_DIR(cmd) == _IOC_DIR(ioctl_cmd_p->cmd)) {\n"
        "\t\t\tif (nr == _IOC_NR(SPRD_IMG_IO_START_CAPTURE) &&\n"
        "\t\t\t    _IOC_SIZE(cmd) >= sizeof(struct sprd_img_capture_param)) {\n"
        "\t\t\t\tcompat_size_ok = true;\n"
        "\t\t\t} else if (nr == _IOC_NR(SPRD_IMG_IO_SET_FUNCTION_MODE) &&\n"
        "\t\t\t\t   _IOC_SIZE(cmd) >= offsetof(struct sprd_img_function_mode, ipg_skip_first_frm)) {\n"
        "\t\t\t\tcompat_size_ok = true;\n"
        "\t\t\t}\n"
        "\t\t}\n"
        "\t\tif (!compat_size_ok) {\n"
        "\t\t\tpr_warn_ratelimited(\"unsupported cmd_k: 0x%x(sz=%u), cmd_u: 0x%x(sz=%u), nr: %d\\n\",\n"
        "\t\t\t\tioctl_cmd_p->cmd, _IOC_SIZE(ioctl_cmd_p->cmd),\n"
        "\t\t\t\tcmd, _IOC_SIZE(cmd), nr);\n"
        "\t\t\treturn 0;\n"
        "\t\t}\n"
        "\t\tpr_info_once(\"compat-size ioctl nr=%d cmd_k=0x%x(sz=%u) cmd_u=0x%x(sz=%u)\\n\",\n"
        "\t\t\tnr, ioctl_cmd_p->cmd, _IOC_SIZE(ioctl_cmd_p->cmd),\n"
        "\t\t\tcmd, _IOC_SIZE(cmd));\n"
        "\t}"
    )
    assert old_chk in cc, "cam_core.c ioctl cmd check mismatch"
    cc = cc.replace(old_chk, new_chk, 1)

    old_call = "\t\tret = ioctl_cmd_p->cmd_proc(module, arg);"
    new_call = (
        "\t\tif (unlikely(nr == _IOC_NR(SPRD_IMG_IO_SET_FUNCTION_MODE) &&\n"
        "\t\t\t     ioctl_cmd_p->cmd != cmd))\n"
        "\t\t\tret = camioctl_function_mode_set_sz(module, arg, _IOC_SIZE(cmd));\n"
        "\t\telse\n"
        "\t\t\tret = ioctl_cmd_p->cmd_proc(module, arg);"
    )
    assert cc.count(old_call) == 1, f"cam_core.c cmd_proc call count={cc.count(old_call)}"
    cc = cc.replace(old_call, new_call, 1)
    open(p_core, "w").write(cc)
    print("Patched cam_core.c: compat-size START_CAPTURE/SET_FUNCTION_MODE dispatch + warn on cmd mismatch")
PYEOF
fi

CAM_SENSOR_DIR="$MODULES_DIR/common/camera/sensor"
if [ -d "$CAM_SENSOR_DIR" ]; then
  sed -i '/hardware_info\.h/d' "$CAM_SENSOR_DIR/sprd_sensor_core.c" || true
  sed -i '/get_hardware_info_data(/d' "$CAM_SENSOR_DIR/sprd_sensor_core.c" || true
  # Align enum sprd_sensor_vdd_e to X6525 Android 13 HAL (3300MV=0, 1800MV=6, 1000MV=11, CLOSED=12)
  python3 - "$CAM_SENSOR_DIR/sprd_sensor_core.h" "$CAM_SENSOR_DIR/sprd_sensor_core.c" <<'PYEOF'
import sys
p_h, p_c = sys.argv[1], sys.argv[2]

sh = open(p_h, "r").read().replace("\r\n", "\n")
changed_h = False
old_enum = "\tSPRD_SENSOR_VDD_3800MV = 0,\n\tSPRD_SENSOR_VDD_3300MV,"
new_enum = "\tSPRD_SENSOR_VDD_3300MV = 0,"
if old_enum in sh:
    sh = sh.replace(old_enum, new_enum, 1)
    changed_h = True
old_1050 = "\tSPRD_SENSOR_VDD_1050MV,\n"
if old_1050 in sh:
    sh = sh.replace(old_1050, "", 1)
    changed_h = True
if changed_h:
    open(p_h, "w").write(sh)
    print("Patched sprd_sensor_core.h: aligned enum sprd_sensor_vdd_e (3300MV=0, 1800MV=6, 1000MV=11, CLOSED=12)")

sc = open(p_c, "r").read().replace("\r\n", "\n")
changed_c = False
for case_blk in (
    "\tcase SPRD_SENSOR_VDD_3800MV:\n\t\tvolt_value = SPRD_SENSOR_VDD_3800MV_VAL;\n\t\tbreak;\n",
    "\tcase SPRD_SENSOR_VDD_1050MV:\n\t\tvolt_value = SPRD_SENSOR_VDD_1050MV_VAL;\n\t\tbreak;\n",
):
    if case_blk in sc:
        sc = sc.replace(case_blk, "", 1)
        changed_c = True
if changed_c:
    open(p_c, "w").write(sc)
    print("Patched sprd_sensor_core.c: removed shifted 3800MV/1050MV switch cases")
PYEOF
fi

# 4c-3) Fix flash_ic_ocp81375_drv.c: default torch/flash tables, X6525 flash-torch-en-gpios,
# FreeYond M5A sprd,flash-ic fallback, optional flash-chip-en-gpios power control, and default LED1_BK.
OCP_FLASH_C="$MODULES_DIR/common/camera/flash/ocp81375/flash_ic_ocp81375_drv.c"
if [ -f "$OCP_FLASH_C" ] && ! grep -q 'chip_en_gpio' "$OCP_FLASH_C"; then
  python3 - "$OCP_FLASH_C" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r").read().replace("\r\n", "\n")

old1 = "\tstruct flash_ic_cfg flash_cfg;\n};"
assert old1 in s, "ocp81375 struct mismatch"
s = s.replace(
    old1,
    "\tstruct flash_ic_cfg flash_cfg;\n\tint torch_en_gpio;\n\tint chip_en_gpio;\n};",
    1
)

# Add chip_en_gpio wake/sleep helper before sprd_flash_ocp81375_init()
old_init_hdr = "static int sprd_flash_ocp81375_init(void *drvd)\n{"
assert old_init_hdr in s, "ocp81375 init header mismatch"
chip_en_helper = (
    "static void ocp81375_chip_en_set(struct ocp81375_flash_driver_data *drv_data, bool on)\n"
    "{\n"
    "\tif (!drv_data || !gpio_is_valid(drv_data->chip_en_gpio))\n"
    "\t\treturn;\n"
    "\tif (on) {\n"
    "\t\tif (!gpio_get_value_cansleep(drv_data->chip_en_gpio)) {\n"
    "\t\t\tgpio_direction_output(drv_data->chip_en_gpio, 1);\n"
    "\t\t\tusleep_range(2000, 3000);\n"
    "\t\t\tif (drv_data->i2c_info) {\n"
    "\t\t\t\tflash_ocp81375_driver_reg_write(drv_data->i2c_info, FLASH_IC_REG_TIMEOUT, 0x19);\n"
    "\t\t\t\tflash_ocp81375_driver_reg_write(drv_data->i2c_info, FLASH_IC_REG_IVFM, 0x59);\n"
    "\t\t\t\tflash_ocp81375_driver_reg_write(drv_data->i2c_info, REG_BOOST_CONFIG, 0x0B);\n"
    "\t\t\t}\n"
    "\t\t}\n"
    "\t} else {\n"
    "\t\tif (!(ocp81375_reg_value[FLASH_IC_REG_ENABLE] & 0x03) && !highlight_open)\n"
    "\t\t\tgpio_direction_output(drv_data->chip_en_gpio, 0);\n"
    "\t}\n"
    "}\n\n"
)
s = s.replace(old_init_hdr, chip_en_helper + old_init_hdr, 1)

# Wake chip_en_gpio before clear_flag() on every torch / preflash / highlight open
old_ot_bk = (
    "static int ocp81375_open_torch_bk(void *drvd, uint8_t idx)\n"
    "{\n"
    "\tu8 data = 0;\n"
    "\tstruct ocp81375_flash_driver_data *drv_data = (struct ocp81375_flash_driver_data *)drvd;\n"
    "\tif (!drv_data)\n"
    "\t\treturn -EFAULT;\n"
    "// add search&clear all flag. ping.luan@transsion.com, 2021-6-24 add start*/\n"
    "\tsprd_flash_ocp81375_clear_flag(drv_data);\n"
)
assert old_ot_bk in s, "ocp81375 open_torch_bk clear_flag mismatch"
s = s.replace(
    old_ot_bk,
    old_ot_bk.replace(
        "\tsprd_flash_ocp81375_clear_flag(drv_data);\n",
        "\tocp81375_chip_en_set(drv_data, true);\n\tsprd_flash_ocp81375_clear_flag(drv_data);\n",
        1
    ),
    1
)

old_ot_fr = (
    "static int ocp81375_open_torch_front(void *drvd, uint8_t idx)\n"
    "{\n"
    "\tu8 data = 0;\n"
    "\tstruct ocp81375_flash_driver_data *drv_data = (struct ocp81375_flash_driver_data *)drvd;\n"
    "\tif (!drv_data)\n"
    "\t\treturn -EFAULT;\n"
    "// add search&clear all flag. ping.luan@transsion.com, 2021-6-24 add start*/\n"
    "\tsprd_flash_ocp81375_clear_flag(drv_data);\n"
)
assert old_ot_fr in s, "ocp81375 open_torch_front clear_flag mismatch"
s = s.replace(
    old_ot_fr,
    old_ot_fr.replace(
        "\tsprd_flash_ocp81375_clear_flag(drv_data);\n",
        "\tocp81375_chip_en_set(drv_data, true);\n\tsprd_flash_ocp81375_clear_flag(drv_data);\n",
        1
    ),
    1
)

old_oh_bk = (
    "\tpr_info(\"sprd_flash_ocp81375_open_highlight_bk  idx = %d\\n\",idx);\n"
    "// add search&clear all flag. ping.luan@transsion.com, 2021-6-24 add start*/\n"
    "\tsprd_flash_ocp81375_clear_flag(drv_data);\n"
    "// add search&clear all flag. ping.luan@transsion.com, 2021-6-24 add end*/\n"
    "\tif (!drv_data)\n"
    "\t\treturn -EFAULT;\n"
)
assert old_oh_bk in s, "ocp81375 open_highlight_bk mismatch"
s = s.replace(
    old_oh_bk,
    "\tpr_info(\"sprd_flash_ocp81375_open_highlight_bk  idx = %d\\n\",idx);\n"
    "\tif (!drv_data)\n"
    "\t\treturn -EFAULT;\n"
    "\tocp81375_chip_en_set(drv_data, true);\n"
    "// add search&clear all flag. ping.luan@transsion.com, 2021-6-24 add start*/\n"
    "\tsprd_flash_ocp81375_clear_flag(drv_data);\n"
    "// add search&clear all flag. ping.luan@transsion.com, 2021-6-24 add end*/\n",
    1
)

old_oh_fr = (
    "\tstruct ocp81375_flash_driver_data *drv_data = (struct ocp81375_flash_driver_data *)drvd;\n"
    "// add search&clear all flag. ping.luan@transsion.com, 2021-6-24 add start*/\n"
    "\tsprd_flash_ocp81375_clear_flag(drv_data);\n"
    "// add search&clear all flag. ping.luan@transsion.com, 2021-6-24 add end*/\n"
    "\tif (!drv_data)\n"
    "\t\treturn -EFAULT;\n"
)
assert old_oh_fr in s, "ocp81375 open_highlight_front mismatch"
s = s.replace(
    old_oh_fr,
    "\tstruct ocp81375_flash_driver_data *drv_data = (struct ocp81375_flash_driver_data *)drvd;\n"
    "\tif (!drv_data)\n"
    "\t\treturn -EFAULT;\n"
    "\tocp81375_chip_en_set(drv_data, true);\n"
    "// add search&clear all flag. ping.luan@transsion.com, 2021-6-24 add start*/\n"
    "\tsprd_flash_ocp81375_clear_flag(drv_data);\n"
    "// add search&clear all flag. ping.luan@transsion.com, 2021-6-24 add end*/\n",
    1
)

old2 = "\tif (drv_data->i2c_info) {\n\t\tif( LED1_BK == drv_data->flash_cfg.flash_idx || LED1_BK_LED2_FRONT == drv_data->flash_cfg.flash_idx){\n\t\t\t/*add by bingfeng.li for sprd platform support 360flash systemUI flash device node. add start*/"
assert old2 in s, "ocp81375 open_torch_bk mismatch"
s = s.replace(
    old2,
    "\tif (gpio_is_valid(drv_data->torch_en_gpio))\n\t\tgpio_direction_output(drv_data->torch_en_gpio, 1);\n\tif (ocp81375_reg_value[REG_TORCH_CURRENT_LED1] == 0)\n\t\tocp81375_reg_value[REG_TORCH_CURRENT_LED1] = led1_level_torch[7] ? led1_level_torch[7] : 0x16;\n\tif (ocp81375_reg_value[REG_TORCH_CURRENT_LED2] == 0)\n\t\tocp81375_reg_value[REG_TORCH_CURRENT_LED2] = led2_level_torch[7] ? led2_level_torch[7] : 0x16;\n" + old2,
    1
)

old3 = "\t\t\tpr_err(\"Error::sprd_flash_ocp81375_close_torch_bk  idx = %d!!!\\n\",drv_data->flash_cfg.flash_idx);\n\t\t}\n\t}\n\treturn 0;\n}"
assert old3 in s, "ocp81375 close_torch_bk mismatch"
s = s.replace(
    old3,
    "\t\t\tpr_err(\"Error::sprd_flash_ocp81375_close_torch_bk  idx = %d!!!\\n\",drv_data->flash_cfg.flash_idx);\n\t\t}\n\t}\n\tif (gpio_is_valid(drv_data->torch_en_gpio))\n\t\tgpio_direction_output(drv_data->torch_en_gpio, 0);\n\tocp81375_chip_en_set(drv_data, false);\n\treturn 0;\n}",
    1
)

old_ct_fr = "\t\tpr_info(\"sprd_flash_ocp81375_close_torch_front  idx = %d\\n\",idx);\n\t}\n\treturn 0;\n}"
assert old_ct_fr in s, "ocp81375 close_torch_front mismatch"
s = s.replace(
    old_ct_fr,
    "\t\tpr_info(\"sprd_flash_ocp81375_close_torch_front  idx = %d\\n\",idx);\n\t}\n\tocp81375_chip_en_set(drv_data, false);\n\treturn 0;\n}",
    1
)

old_cpreflash = (
    "\tif (drv_data->i2c_info) {\n"
    "\t\tflash_ocp81375_driver_reg_write(drv_data->i2c_info, REG_BOOST_CONFIG, 0x0B);\n"
    "\t}\n"
    "\treturn 0;\n"
    "}"
)
assert old_cpreflash in s, "ocp81375 close_preflash mismatch"
s = s.replace(
    old_cpreflash,
    "\tif (drv_data->i2c_info) {\n"
    "\t\tflash_ocp81375_driver_reg_write(drv_data->i2c_info, REG_BOOST_CONFIG, 0x0B);\n"
    "\t}\n"
    "\tocp81375_chip_en_set(drv_data, false);\n"
    "\treturn 0;\n"
    "}",
    1
)

old_chl = (
    "\tif (drv_data->i2c_info) {\n"
    "\t\tret = flash_ocp81375_driver_reg_write(drv_data->i2c_info, FLASH_IC_REG_ENABLE, 0x00);\n"
    "\t\tpr_info(\"sprd_flash_ocp81375_close_highlight  ret= %d,idx = %d\\n\", ret,idx);\n"
    "\t}\n"
    "#ifdef OCP81375_SOFT_TIMEOUT\n"
    "\tif(1 ==  g_timer_flag)\n"
    "\t{\n"
    "\t\thrtimer_cancel(&g_timeOutTimer);\n"
    "\t\tg_timer_flag = 0;\n"
    "\t}\n"
    "#endif\n"
    "\thighlight_open = 0;\n"
    "\treturn ret;\n"
    "}"
)
assert old_chl in s, "ocp81375 close_highlight mismatch"
s = s.replace(
    old_chl,
    "\tif (drv_data->i2c_info) {\n"
    "\t\tret = flash_ocp81375_driver_reg_write(drv_data->i2c_info, FLASH_IC_REG_ENABLE, 0x00);\n"
    "\t\tocp81375_reg_value[FLASH_IC_REG_ENABLE] = 0x0;\n"
    "\t\tpr_info(\"sprd_flash_ocp81375_close_highlight  ret= %d,idx = %d\\n\", ret,idx);\n"
    "\t}\n"
    "#ifdef OCP81375_SOFT_TIMEOUT\n"
    "\tif(1 ==  g_timer_flag)\n"
    "\t{\n"
    "\t\thrtimer_cancel(&g_timeOutTimer);\n"
    "\t\tg_timer_flag = 0;\n"
    "\t}\n"
    "#endif\n"
    "\thighlight_open = 0;\n"
    "\tocp81375_chip_en_set(drv_data, false);\n"
    "\treturn ret;\n"
    "}",
    1
)

# Fall back "flash-ic" -> "sprd,flash-ic" for FreeYond M5A stock DTBO
old_ic = "\tret = of_property_read_u32(dev->of_node, \"flash-ic\", &j);\n\tif (ret || j != 81375)\n\t\treturn -ENODEV;"
assert old_ic in s, "ocp81375 flash-ic property mismatch"
s = s.replace(
    old_ic,
    "\tret = of_property_read_u32(dev->of_node, \"flash-ic\", &j);\n"
    "\tif (ret)\n"
    "\t\tret = of_property_read_u32(dev->of_node, \"sprd,flash-ic\", &j);\n"
    "\tif (ret || j != 81375)\n"
    "\t\treturn -ENODEV;",
    1
)

# Request optional flash-chip-en-gpios and drive HIGH + settle before REG_DEVICE_ID (0x0C) read
old5 = "\tflash_ocp81375_driver_reg_read(client, REG_DEVICE_ID, &device_id);\n\tif(device_id  != OCP81375_DEVICE_ID){\n\t\tpr_err(\"device id not match!,id = %d\\n\",device_id);\n\t\tgoto exit;\n\t}"
assert old5 in s, "ocp81375 device_id mismatch"
s = s.replace(
    old5,
    "\tpdata->chip_en_gpio = of_get_named_gpio(dev->of_node, \"flash-chip-en-gpios\", 0);\n"
    "\tif (gpio_is_valid(pdata->chip_en_gpio)) {\n"
    "\t\tif (devm_gpio_request_one(dev, pdata->chip_en_gpio, GPIOF_OUT_INIT_HIGH, \"flash-chip-en\"))\n"
    "\t\t\tpdata->chip_en_gpio = -EINVAL;\n"
    "\t\telse\n"
    "\t\t\tusleep_range(2000, 3000);\n"
    "\t}\n"
    "\tflash_ocp81375_driver_reg_read(client, REG_DEVICE_ID, &device_id);\n"
    "\tif(device_id  != OCP81375_DEVICE_ID){\n"
    "\t\tpr_err(\"device id not match!,id = 0x%x\\n\",device_id);\n"
    "\t\tret = -ENODEV;\n"
    "\t\tgoto exit;\n"
    "\t}",
    1
)

# Default flash-idx to LED1_BK (1) when absent in DTBO (e.g. FreeYond M5A)
old_idx = (
    "\tret = of_property_read_u32(dev->of_node, \"flash-idx\", &pdata->flash_cfg.flash_idx);\n"
    "\tif (ret){\n"
    "\t\tpdata->flash_cfg.flash_idx = 0;\n"
    "\t\tpr_err(\"flash-idx no cfg\\n\");\n"
    "\t\tgoto exit;\n"
    "\t}"
)
assert old_idx in s, "ocp81375 flash-idx mismatch"
s = s.replace(
    old_idx,
    "\tret = of_property_read_u32(dev->of_node, \"flash-idx\", &pdata->flash_cfg.flash_idx);\n"
    "\tif (ret) {\n"
    "\t\tpdata->flash_cfg.flash_idx = LED1_BK;\n"
    "\t\tret = 0;\n"
    "\t\tpr_info(\"flash-idx no cfg, defaulting to LED1_BK (%u)\\n\", LED1_BK);\n"
    "\t}",
    1
)

old4 = "\tdrv_data_tmp = pdata;\n\tpr_info(\"flash-ic-driver ocp81375 probe succeed\\n\");\n\treturn 0;\nexit:\n\tpr_info(\"flash-ic-driver ocp81375 probe failed\\n\");"
assert old4 in s, "ocp81375 probe mismatch"
s = s.replace(
    old4,
    "\tpdata->torch_en_gpio = of_get_named_gpio(dev->of_node, \"flash-torch-en-gpios\", 0);\n"
    "\tif (gpio_is_valid(pdata->torch_en_gpio)) {\n"
    "\t\tif (devm_gpio_request_one(dev, pdata->torch_en_gpio, GPIOF_OUT_INIT_LOW, \"flash-torch-en\"))\n"
    "\t\t\tpdata->torch_en_gpio = -EINVAL;\n"
    "\t}\n"
    "\tfor (j = 0; j < OCP81375_LEVEL_NUM; j++) {\n"
    "\t\tled1_level_torch[j] = ((18000 / OCP81375_LEVEL_NUM) * (j + 1)) / 390;\n"
    "\t\tif (led1_level_torch[j] < 1) led1_level_torch[j] = 1;\n"
    "\t\tled2_level_torch[j] = led1_level_torch[j];\n"
    "\t\tled1_level_flash[j] = ((100000 / OCP81375_LEVEL_NUM) * (j + 1)) / 1563;\n"
    "\t\tif (led1_level_flash[j] < 1) led1_level_flash[j] = 1;\n"
    "\t\tled2_level_flash[j] = led1_level_flash[j];\n"
    "\t}\n"
    "\tocp81375_reg_value[REG_TORCH_CURRENT_LED1] = led1_level_torch[7];\n"
    "\tocp81375_reg_value[REG_TORCH_CURRENT_LED2] = led2_level_torch[7];\n"
    "\tdrv_data_tmp = pdata;\n"
    "\tocp81375_chip_en_set(pdata, false);\n"
    "\tpr_info(\"flash-ic-driver ocp81375 probe succeed\\n\");\n"
    "\treturn 0;\n"
    "exit:\n"
    "\tif (gpio_is_valid(pdata->chip_en_gpio))\n"
    "\t\tgpio_direction_output(pdata->chip_en_gpio, 0);\n"
    "\tpr_info(\"flash-ic-driver ocp81375 probe failed\\n\");",
    1
)

open(p, "w").write(s)
print("Patched flash_ic_ocp81375_drv.c: sprd,flash-ic fallback + flash-chip-en-gpios + LED1_BK default + torch tables")
PYEOF
fi

# 4c-3b) Fix flash_ic_aw36515_drv.c for X6525 (LED2 rear torch/flash + non-OCP81375 guard):
# Upstream aw36515 opens LED2 (reg 0x01 = 0x0a/0x0e) but cfg_value_* only wrote LED1 current
# regs (0x05/0x03) and never checked for OCP81375 (reg 0x0C == 0x3A). Write BOTH LED1 & LED2
# current regs, initialize safe 0x3F defaults, and yield cleanly if an OCP81375 IC is present.
AW_FLASH_C="$MODULES_DIR/common/camera/flash/aw36515/flash_ic_aw36515_drv.c"
if [ -f "$AW_FLASH_C" ] && ! grep -q 'X6525: aw36515 LED2' "$AW_FLASH_C"; then
  python3 - "$AW_FLASH_C" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r").read().replace("\r\n", "\n")

old_init = (
    "\tif (drv_data->i2c_info) {\n"
    "\t\tret = flash_ic_driver_reg_write(drv_data->i2c_info, 0x01, 0x00);\n"
    "\t\tret = flash_ic_driver_reg_write(drv_data->i2c_info, 0x08, 0x1f);\n"
    "\t\tpr_info(\"flash ic init ret %d %d\\n\", ret, __LINE__);\n"
    "\t}"
)
assert old_init in s, "aw36515 init mismatch"
s = s.replace(
    old_init,
    "\t/* X6525: aw36515 LED2 rear torch/flash defaults */\n"
    "\tif (drv_data->i2c_info) {\n"
    "\t\tret = flash_ic_driver_reg_write(drv_data->i2c_info, 0x01, 0x00);\n"
    "\t\tret = flash_ic_driver_reg_write(drv_data->i2c_info, 0x03, 0x3f);\n"
    "\t\tret = flash_ic_driver_reg_write(drv_data->i2c_info, 0x04, 0x3f);\n"
    "\t\tret = flash_ic_driver_reg_write(drv_data->i2c_info, 0x05, 0x3f);\n"
    "\t\tret = flash_ic_driver_reg_write(drv_data->i2c_info, 0x06, 0x3f);\n"
    "\t\tret = flash_ic_driver_reg_write(drv_data->i2c_info, 0x08, 0x1f);\n"
    "\t\tpr_info(\"flash ic aw36515 init ret %d %d\\n\", ret, __LINE__);\n"
    "\t}",
    1
)

# Write BOTH LED1 (0x05/0x03) and LED2 (0x06/0x04) current registers
old_cfg_t = "\t\tflash_ic_driver_reg_write(drv_data->i2c_info, 0x05, element->index * 8);"
assert s.count(old_cfg_t) == 2, f"aw36515 cfg_torch count={s.count(old_cfg_t)}"
s = s.replace(
    old_cfg_t,
    "\t\tu8 cur = element->index ? (u8)min_t(int, element->index * 8, 0x7f) : 0x3f;\n"
    "\t\tflash_ic_driver_reg_write(drv_data->i2c_info, 0x05, cur);\n"
    "\t\tflash_ic_driver_reg_write(drv_data->i2c_info, 0x06, cur);"
)

old_cfg_h = "\t\tflash_ic_driver_reg_write(drv_data->i2c_info, 0x03, element->index * 8);"
assert old_cfg_h in s, "aw36515 cfg_highlight mismatch"
s = s.replace(
    old_cfg_h,
    "\t\tu8 cur = element->index ? (u8)min_t(int, element->index * 8, 0x7f) : 0x3f;\n"
    "\t\tflash_ic_driver_reg_write(drv_data->i2c_info, 0x03, cur);\n"
    "\t\tflash_ic_driver_reg_write(drv_data->i2c_info, 0x04, cur);",
    1
)

# Yield cleanly if an OCP81375 chip (reg 0x0C == 0x3A) is on the bus instead of AW36515
old_probe = "\tret = sprd_flash_ic_init(pdata);"
assert old_probe in s, "aw36515 probe init call mismatch"
s = s.replace(
    old_probe,
    "\t{\n"
    "\t\tint id0 = i2c_smbus_read_byte_data(client, 0x00);\n"
    "\t\tint idc = i2c_smbus_read_byte_data(client, 0x0C);\n"
    "\t\tpr_info(\"aw36515 probe: reg0x00=0x%x reg0x0C=0x%x\\n\", id0, idc);\n"
    "\t\tif (idc == 0x3A) {\n"
    "\t\t\tpr_info(\"aw36515: OCP81375 detected (0x3A), yielding\\n\");\n"
    "\t\t\treturn -ENODEV;\n"
    "\t\t}\n"
    "\t\tif (id0 < 0 && idc < 0) {\n"
    "\t\t\tpr_err(\"aw36515: no I2C ACK at 0x%x\\n\", client->addr);\n"
    "\t\t\treturn -ENODEV;\n"
    "\t\t}\n"
    "\t}\n"
    "\tret = sprd_flash_ic_init(pdata);",
    1
)

open(p, "w").write(s)
print("Patched flash_ic_aw36515_drv.c: LED2 current regs + defaults + OCP81375 yield guard")
PYEOF
fi

# 4c-4) Screen Recorder & VPU ABI v2 fix (sprd-vpu/sprd_vpu.h, sprd_vpu.c, common_drv.c):
#  - Preserve unconditional dma_buf attach/map cache sync (fixes video flashing dots).
#  - Support all 3 GET_IOVA/FREE_IOVA ABI layouts cleanly without overrunning user buffers:
#      32-byte native (VPU_GET_IOVA/FREE_IOVA), 24-byte 5.4 legacy (VPU_GET_IOVA_V54/FREE_IOVA_V54),
#      and 12-byte 32-bit compat (COMPAT_VPU_GET_IOVA/FREE_IOVA).
#  - Implement VPU_SET_CODEC_ID, VPU_SET_SCENE, and VPU_GET_SCENE in sprd_vpu.c.
#  - Use (*dmabuf)->size in vsp_get_dmabuf() so non-system gralloc/Surface buffers work cleanly.
VPU_DIR="$MODULES_DIR/kernel5.15/video/sprd-vpu"
VPU_H="$VPU_DIR/sprd_vpu.h"
VPU_C="$VPU_DIR/sprd_vpu.c"
VPU_COMMON_C="$VPU_DIR/common_drv.c"
if [ -f "$VPU_H" ] && [ -f "$VPU_C" ] && [ -f "$VPU_COMMON_C" ] && ! grep -q 'X6525_VPU_ABI_V2' "$VPU_H"; then
  python3 - "$VPU_H" "$VPU_C" "$VPU_COMMON_C" <<'PYEOF'
import sys
p_h, p_c, p_common = sys.argv[1], sys.argv[2], sys.argv[3]

# --- 1. sprd_vpu.h: add 24-byte 5.4 legacy & 12-byte 32-bit compat IOVA structs/ioctls ---
sh = open(p_h, "r").read().replace("\r\n", "\n")
old_h = (
    "struct iommu_map_data {\n"
    "\tint fd;\n"
    "\tuint64_t size;\n"
    "\tuint64_t iova_addr;\n"
    "\tuint8_t  need_cache_sync;\n"
    "};\n"
)
new_h = old_h + (
    "\n"
    "/* X6525_VPU_ABI_V2: 24-byte 5.4 legacy + 12-byte 32-bit compat IOVA ABI */\n"
    "struct iommu_map_data_v54 {\n"
    "\tint fd;\n"
    "\tuint64_t size;\n"
    "\tuint64_t iova_addr;\n"
    "};\n"
    "#define VPU_GET_IOVA_V54   _IOWR(SPRD_VPU_IOCTL_MAGIC, 11, struct iommu_map_data_v54)\n"
    "#define VPU_FREE_IOVA_V54  _IOW(SPRD_VPU_IOCTL_MAGIC, 12, struct iommu_map_data_v54)\n"
    "\n"
    "#ifdef __KERNEL__\n"
    "#ifdef CONFIG_COMPAT\n"
    "struct compat_iommu_map_data {\n"
    "\tcompat_int_t fd;\n"
    "\tcompat_size_t size;\n"
    "\tcompat_ulong_t iova_addr;\n"
    "};\n"
    "#define COMPAT_VPU_GET_IOVA   _IOWR(SPRD_VPU_IOCTL_MAGIC, 11, struct compat_iommu_map_data)\n"
    "#define COMPAT_VPU_FREE_IOVA  _IOW(SPRD_VPU_IOCTL_MAGIC, 12, struct compat_iommu_map_data)\n"
    "#endif\n"
    "#endif\n"
)
assert old_h in sh, "sprd_vpu.h struct iommu_map_data mismatch"
sh = sh.replace(old_h, new_h, 1)
open(p_h, "w").write(sh)

# --- 2. common_drv.c: compat_vpu_ioctl (12B), vsp_get_dmabuf size, get_iova no copy_to_user ---
sc = open(p_common, "r").read().replace("\r\n", "\n")

old_compat = (
    "#ifdef CONFIG_COMPAT\n"
    "long compat_vpu_ioctl(struct file *filp, unsigned int cmd,\n"
    "\t\t\t     unsigned long arg)\n"
    "{\n"
    "\tif (!filp->f_op->unlocked_ioctl)\n"
    "\t\treturn -ENOTTY;\n"
    "\n"
    "\treturn filp->f_op->unlocked_ioctl(filp, cmd, (unsigned long)\n"
    "\t\t\t\t\t\t  compat_ptr(arg));\n"
    "}\n"
    "#endif"
)
new_compat = (
    "#ifdef CONFIG_COMPAT\n"
    "long compat_vpu_ioctl(struct file *filp, unsigned int cmd,\n"
    "\t\t\t     unsigned long arg)\n"
    "{\n"
    "\tif (!filp->f_op->unlocked_ioctl)\n"
    "\t\treturn -ENOTTY;\n"
    "\n"
    "\t/* X6525_VPU_ABI_V2: 12-byte 32-bit compat GET_IOVA / FREE_IOVA */\n"
    "\tswitch (cmd) {\n"
    "\tcase COMPAT_VPU_GET_IOVA: {\n"
    "\t\tstruct vpu_fp *vpu_fp = filp->private_data;\n"
    "\t\tstruct vpu_platform_data *data;\n"
    "\t\tstruct compat_iommu_map_data data32;\n"
    "\t\tstruct iommu_map_data mapdata;\n"
    "\t\tint ret;\n"
    "\n"
    "\t\tif (!vpu_fp || !vpu_fp->dev_data)\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\tdata = vpu_fp->dev_data;\n"
    "\t\tif (copy_from_user(&data32, compat_ptr(arg), sizeof(data32)))\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\tif (data32.fd < 0)\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\tmemset(&mapdata, 0, sizeof(mapdata));\n"
    "\t\tmapdata.fd = data32.fd;\n"
    "\t\tmapdata.size = data32.size;\n"
    "\t\tmapdata.iova_addr = data32.iova_addr;\n"
    "\t\tmapdata.need_cache_sync = 1;\n"
    "\t\tret = get_iova((void *)vpu_fp, data, &mapdata, NULL);\n"
    "\t\tif (ret)\n"
    "\t\t\treturn ret;\n"
    "\t\tdata32.fd = mapdata.fd;\n"
    "\t\tdata32.size = (compat_size_t)mapdata.size;\n"
    "\t\tdata32.iova_addr = (compat_ulong_t)mapdata.iova_addr;\n"
    "\t\tif (copy_to_user(compat_ptr(arg), &data32, sizeof(data32))) {\n"
    "\t\t\tfree_iova((void *)vpu_fp, data, &mapdata);\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\t}\n"
    "\t\treturn 0;\n"
    "\t}\n"
    "\tcase COMPAT_VPU_FREE_IOVA: {\n"
    "\t\tstruct vpu_fp *vpu_fp = filp->private_data;\n"
    "\t\tstruct vpu_platform_data *data;\n"
    "\t\tstruct compat_iommu_map_data data32;\n"
    "\t\tstruct iommu_map_data ummapdata;\n"
    "\n"
    "\t\tif (!vpu_fp || !vpu_fp->dev_data)\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\tdata = vpu_fp->dev_data;\n"
    "\t\tif (copy_from_user(&data32, compat_ptr(arg), sizeof(data32)))\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\tif (data32.fd < 0)\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\tmemset(&ummapdata, 0, sizeof(ummapdata));\n"
    "\t\tummapdata.fd = data32.fd;\n"
    "\t\tummapdata.size = data32.size;\n"
    "\t\tummapdata.iova_addr = data32.iova_addr;\n"
    "\t\tummapdata.need_cache_sync = 1;\n"
    "\t\treturn free_iova((void *)vpu_fp, data, &ummapdata);\n"
    "\t}\n"
    "\tdefault:\n"
    "\t\treturn filp->f_op->unlocked_ioctl(filp, cmd, (unsigned long)\n"
    "\t\t\t\t\t\t  compat_ptr(arg));\n"
    "\t}\n"
    "}\n"
    "#endif"
)
assert old_compat in sc, "common_drv.c compat_vpu_ioctl mismatch"
sc = sc.replace(old_compat, new_compat, 1)

old_size = "\t*buf = (void *)buffer;\n\t*size = buffer->len;\n"
new_size = "\t*buf = (void *)buffer;\n\t*size = (*dmabuf)->size;\n"
assert old_size in sc, "common_drv.c vsp_get_dmabuf size mismatch"
sc = sc.replace(old_size, new_size, 1)

old_get = "\tif (mapdata->need_cache_sync) {\n\t\tattachment = dma_buf_attach(dmabuf, data->dev);"
assert old_get in sc, "common_drv.c get_iova cache_sync mismatch"
sc = sc.replace(
    old_get,
    "\t/* X6525: always sync VPU dmabuf (stock 5.4 OMX leaves need_cache_sync=0) */\n"
    "\t(void)arg;\n"
    "\tmapdata->need_cache_sync = 1;\n" + old_get,
    1
)

# Remove copy_to_user inside get_iova() so every ioctl caller copies back its exact struct size
old_ctu = (
    "\t\tret = copy_to_user((void __user *)arg, (void *)mapdata,\n"
    "\t\t\t\t\tsizeof(struct iommu_map_data));\n"
    "\t\tif (ret) {\n"
    "\t\t\tdev_err(dev, \"fatal error! copy_to_user failed, ret=%d\\n\", ret);\n"
    "\t\t\tgoto err_copy_to_user;\n"
    "\t\t}\n"
)
assert old_ctu in sc, "common_drv.c get_iova copy_to_user mismatch"
sc = sc.replace(old_ctu, "", 1)

old_err_ctu = (
    "err_copy_to_user:\n"
    "\t\tmutex_lock(&data->map_lock);\n"
    "\t\tlist_del(&entry->list);\n"
    "\t\tkfree(entry);\n"
    "\t\tmutex_unlock(&data->map_lock);\n"
)
assert old_err_ctu in sc, "common_drv.c err_copy_to_user label mismatch"
sc = sc.replace(old_err_ctu, "", 1)

old_free = "\tif (ummapdata->need_cache_sync) {\n\t\tdma_buf_unmap_attachment(entry->attachment, entry->table, DMA_BIDIRECTIONAL);"
assert old_free in sc, "common_drv.c free_iova mismatch"
sc = sc.replace(
    old_free,
    "\tif (entry->need_cache_sync && entry->attachment && entry->table) {\n\t\tdma_buf_unmap_attachment(entry->attachment, entry->table, DMA_BIDIRECTIONAL);",
    1
)
open(p_common, "w").write(sc)

# --- 3. sprd_vpu.c: 32B/24B IOVA ioctls + VPU_SET_CODEC_ID / VPU_SET_SCENE / VPU_GET_SCENE ---
sv = open(p_c, "r").read().replace("\r\n", "\n")

old_vpu_hdr = "static long vpu_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)\n{"
new_vpu_hdr = (
    "/* X6525_VPU_ABI_V2: scene mode & codec_id state for Screen Recorder / OMX */\n"
    "static atomic_t vpu_scene_mode = ATOMIC_INIT(0);\n"
    "static atomic_t vpu_last_codec_id = ATOMIC_INIT(0);\n\n"
    + old_vpu_hdr
)
assert old_vpu_hdr in sv, "sprd_vpu.c vpu_ioctl header mismatch"
sv = sv.replace(old_vpu_hdr, new_vpu_hdr, 1)

old_vpu_iova = (
    "\tcase VPU_GET_IOVA:\n"
    "\t\tret =\n"
    "\t\t    copy_from_user((void *)&mapdata,\n"
    "\t\t\t\t   (const void __user *)arg,\n"
    "\t\t\t\t   sizeof(struct iommu_map_data));\n"
    "\t\tif (ret) {\n"
    "\t\t\tdev_err(dev, \"copy mapdata failed, ret %d\\n\", ret);\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\t}\n"
    "\t\tif (mapdata.fd < 0) {\n"
    "\t\t\tdev_err(dev, \"%s %d, mapdata.fd < 0, INVALID!\\n\", __func__, __LINE__);\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\t}\n"
    "\n"
    "\t\tret = get_iova((void *)vpu_fp, data, &mapdata, (void __user *)arg);\n"
    "\n"
    "\t\tbreak;\n"
    "\n"
    "\tcase VPU_FREE_IOVA:\n"
    "\t\tret =\n"
    "\t\t    copy_from_user((void *)&ummapdata,\n"
    "\t\t\t\t   (const void __user *)arg,\n"
    "\t\t\t\t   sizeof(struct iommu_map_data));\n"
    "\t\tif (ret) {\n"
    "\t\t\tdev_err(dev, \"copy ummapdata failed, ret %d\\n\", ret);\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\t}\n"
    "\t\tif (ummapdata.fd < 0) {\n"
    "\t\t\tdev_err(dev, \"%s %d, ummapdata.fd < 0, INVALID!\\n\", __func__, __LINE__);\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\t}\n"
    "\n"
    "\t\tret = free_iova((void *)vpu_fp, data, &ummapdata);\n"
    "\t\tbreak;\n"
    "\n"
    "\tcase VPU_SET_CODEC_ID:\n"
    "\n"
    "\t\tbreak;\n"
    "\n"
    "\tcase VPU_GET_CODEC_COUNTER:\n"
    "\n"
    "\t\tput_user((u32)atomic_read(&data->instance_cnt),\n"
    "\t\t\t(int __user *)arg);\n"
    "\t\t/*dev_dbg(dev, \"total counter %d\\n\", data->instance_cnt);*/\n"
    "\t\tbreak;\n"
    "\n"
    "\tcase VPU_SET_SCENE:\n"
    "\n"
    "\t\tbreak;\n"
    "\n"
    "\tcase VPU_GET_SCENE:\n"
    "\t\tput_user(0, (int __user *)arg);\n"
    "\t\tdev_dbg(dev, \"VPU_GET_SCENE_MODE %d\\n\", ret);\n"
    "\t\tbreak;\n"
)
new_vpu_iova = (
    "\tcase VPU_GET_IOVA:\n"
    "\t\tret =\n"
    "\t\t    copy_from_user((void *)&mapdata,\n"
    "\t\t\t\t   (const void __user *)arg,\n"
    "\t\t\t\t   sizeof(struct iommu_map_data));\n"
    "\t\tif (ret) {\n"
    "\t\t\tdev_err(dev, \"copy mapdata failed, ret %d\\n\", ret);\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\t}\n"
    "\t\tif (mapdata.fd < 0) {\n"
    "\t\t\tdev_err(dev, \"%s %d, mapdata.fd < 0, INVALID!\\n\", __func__, __LINE__);\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\t}\n"
    "\t\tret = get_iova((void *)vpu_fp, data, &mapdata, NULL);\n"
    "\t\tif (!ret && copy_to_user((void __user *)arg, (void *)&mapdata,\n"
    "\t\t\t\t\t sizeof(struct iommu_map_data))) {\n"
    "\t\t\tfree_iova((void *)vpu_fp, data, &mapdata);\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\t}\n"
    "\t\tbreak;\n"
    "\n"
    "\tcase VPU_GET_IOVA_V54: {\n"
    "\t\tstruct iommu_map_data_v54 map54;\n"
    "\n"
    "\t\tif (copy_from_user(&map54, (const void __user *)arg, sizeof(map54))) {\n"
    "\t\t\tdev_err(dev, \"copy map54 failed\\n\");\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\t}\n"
    "\t\tif (map54.fd < 0)\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\tmemset(&mapdata, 0, sizeof(mapdata));\n"
    "\t\tmapdata.fd = map54.fd;\n"
    "\t\tmapdata.size = map54.size;\n"
    "\t\tmapdata.iova_addr = map54.iova_addr;\n"
    "\t\tmapdata.need_cache_sync = 1;\n"
    "\t\tret = get_iova((void *)vpu_fp, data, &mapdata, NULL);\n"
    "\t\tif (!ret) {\n"
    "\t\t\tmap54.fd = mapdata.fd;\n"
    "\t\t\tmap54.size = mapdata.size;\n"
    "\t\t\tmap54.iova_addr = mapdata.iova_addr;\n"
    "\t\t\tif (copy_to_user((void __user *)arg, &map54, sizeof(map54))) {\n"
    "\t\t\t\tfree_iova((void *)vpu_fp, data, &mapdata);\n"
    "\t\t\t\treturn -EFAULT;\n"
    "\t\t\t}\n"
    "\t\t}\n"
    "\t\tbreak;\n"
    "\t}\n"
    "\n"
    "\tcase VPU_FREE_IOVA:\n"
    "\t\tret =\n"
    "\t\t    copy_from_user((void *)&ummapdata,\n"
    "\t\t\t\t   (const void __user *)arg,\n"
    "\t\t\t\t   sizeof(struct iommu_map_data));\n"
    "\t\tif (ret) {\n"
    "\t\t\tdev_err(dev, \"copy ummapdata failed, ret %d\\n\", ret);\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\t}\n"
    "\t\tif (ummapdata.fd < 0) {\n"
    "\t\t\tdev_err(dev, \"%s %d, ummapdata.fd < 0, INVALID!\\n\", __func__, __LINE__);\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\t}\n"
    "\t\tret = free_iova((void *)vpu_fp, data, &ummapdata);\n"
    "\t\tbreak;\n"
    "\n"
    "\tcase VPU_FREE_IOVA_V54: {\n"
    "\t\tstruct iommu_map_data_v54 unmap54;\n"
    "\n"
    "\t\tif (copy_from_user(&unmap54, (const void __user *)arg, sizeof(unmap54))) {\n"
    "\t\t\tdev_err(dev, \"copy unmap54 failed\\n\");\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\t}\n"
    "\t\tif (unmap54.fd < 0)\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\tmemset(&ummapdata, 0, sizeof(ummapdata));\n"
    "\t\tummapdata.fd = unmap54.fd;\n"
    "\t\tummapdata.size = unmap54.size;\n"
    "\t\tummapdata.iova_addr = unmap54.iova_addr;\n"
    "\t\tummapdata.need_cache_sync = 1;\n"
    "\t\tret = free_iova((void *)vpu_fp, data, &ummapdata);\n"
    "\t\tbreak;\n"
    "\t}\n"
    "\n"
    "\tcase VPU_SET_CODEC_ID: {\n"
    "\t\tunsigned int tmp_codec_id = 0;\n"
    "\n"
    "\t\tif (get_user(tmp_codec_id, (unsigned int __user *)arg))\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\tatomic_set(&vpu_last_codec_id, (int)tmp_codec_id);\n"
    "\t\tdev_dbg(dev, \"VPU_SET_CODEC_ID %u\\n\", tmp_codec_id);\n"
    "\t\tbreak;\n"
    "\t}\n"
    "\n"
    "\tcase VPU_GET_CODEC_COUNTER:\n"
    "\n"
    "\t\tput_user((u32)atomic_read(&data->instance_cnt),\n"
    "\t\t\t(int __user *)arg);\n"
    "\t\t/*dev_dbg(dev, \"total counter %d\\n\", data->instance_cnt);*/\n"
    "\t\tbreak;\n"
    "\n"
    "\tcase VPU_SET_SCENE: {\n"
    "\t\tint tmp_scene = 0;\n"
    "\n"
    "\t\tif (get_user(tmp_scene, (int __user *)arg))\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\tatomic_set(&vpu_scene_mode, tmp_scene);\n"
    "\t\tdev_dbg(dev, \"VPU_SET_SCENE_MODE %d\\n\", tmp_scene);\n"
    "\t\tbreak;\n"
    "\t}\n"
    "\n"
    "\tcase VPU_GET_SCENE: {\n"
    "\t\tint tmp_scene = atomic_read(&vpu_scene_mode);\n"
    "\n"
    "\t\tif (put_user(tmp_scene, (int __user *)arg))\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\tdev_dbg(dev, \"VPU_GET_SCENE_MODE %d\\n\", tmp_scene);\n"
    "\t\tbreak;\n"
    "\t}\n"
)
assert old_vpu_iova in sv, "sprd_vpu.c IOVA/codec_id/scene switch mismatch"
sv = sv.replace(old_vpu_iova, new_vpu_iova, 1)
open(p_c, "w").write(sv)

print("Patched sprd-vpu: 32B/24B/12B IOVA ABI + dmabuf->size + cache sync + SET_CODEC_ID/SET_SCENE/GET_SCENE")
PYEOF
fi

# 4c-5) Fix Camera JPEG photo saving in sprd-jpg (sprd_jpg_common.c & sprd_jpg.c):
#  - Implement 32-bit COMPAT_JPG_GET_IOVA / COMPAT_JPG_FREE_IOVA (12B <-> 24B) without
#    overwriting 24 bytes into a 12-byte 32-bit user buffer.
#  - Use dmabuf->size instead of ((struct system_heap_buffer *)(dmabuf->priv))->len.
#  - Guard NULL jpg_fp in jpg_isr() before dereferencing jpg_fp->is_clock_enabled.
JPG_COMMON_C="$MODULES_DIR/kernel5.15/video/sprd-jpg/sprd_jpg_common.c"
JPG_C="$MODULES_DIR/kernel5.15/video/sprd-jpg/sprd_jpg.c"
if [ -f "$JPG_COMMON_C" ] && [ -f "$JPG_C" ] && ! grep -q 'X6525_JPG_COMPAT_V2' "$JPG_COMMON_C"; then
  python3 - "$JPG_COMMON_C" "$JPG_C" <<'PYEOF'
import sys
p_common, p_jpg = sys.argv[1], sys.argv[2]

sc = open(p_common, "r").read().replace("\r\n", "\n")

old_compat = (
    "\tswitch (cmd) {\n"
    "\tdefault:\n"
    "\t\treturn filp->f_op->unlocked_ioctl(filp, cmd, (unsigned long)\n"
    "\t\t\t\t\t\t  compat_ptr(arg));\n"
    "\t}\n"
)
new_compat = (
    "\t/* X6525_JPG_COMPAT_V2: 32-bit compat GET_IOVA/FREE_IOVA (12B <-> 24B) */\n"
    "\tswitch (cmd) {\n"
    "\tcase COMPAT_JPG_GET_IOVA: {\n"
    "\t\tstruct compat_jpg_iommu_map_data data32;\n"
    "\t\tstruct jpg_iommu_map_data mapdata;\n"
    "\n"
    "\t\tif (!jpg_fp->hw_dev)\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\tif (jpg_fp->is_clock_enabled == 0) {\n"
    "\t\t\tpr_err(\"%s: jpg clk is disabled\\n\", __func__);\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\t}\n"
    "\t\tif (copy_from_user(&data32, compat_ptr(arg), sizeof(data32)))\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\tmemset(&mapdata, 0, sizeof(mapdata));\n"
    "\t\tmapdata.fd = data32.fd;\n"
    "\t\tmapdata.size = data32.size;\n"
    "\t\tmapdata.iova_addr = data32.iova_addr;\n"
    "\t\tret = jpg_get_iova(jpg_fp->hw_dev, &mapdata, NULL);\n"
    "\t\tif (ret)\n"
    "\t\t\treturn ret;\n"
    "\t\tdata32.fd = mapdata.fd;\n"
    "\t\tdata32.size = (compat_size_t)mapdata.size;\n"
    "\t\tdata32.iova_addr = (compat_ulong_t)mapdata.iova_addr;\n"
    "\t\tif (copy_to_user(compat_ptr(arg), &data32, sizeof(data32))) {\n"
    "\t\t\tjpg_free_iova(jpg_fp->hw_dev, &mapdata);\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\t}\n"
    "\t\treturn 0;\n"
    "\t}\n"
    "\tcase COMPAT_JPG_FREE_IOVA: {\n"
    "\t\tstruct compat_jpg_iommu_map_data data32;\n"
    "\t\tstruct jpg_iommu_map_data ummapdata;\n"
    "\n"
    "\t\tif (!jpg_fp->hw_dev)\n"
    "\t\t\treturn -EINVAL;\n"
    "\t\tif (jpg_fp->is_clock_enabled == 0) {\n"
    "\t\t\tpr_err(\"%s: jpg clk is disabled\\n\", __func__);\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\t}\n"
    "\t\tif (copy_from_user(&data32, compat_ptr(arg), sizeof(data32)))\n"
    "\t\t\treturn -EFAULT;\n"
    "\t\tmemset(&ummapdata, 0, sizeof(ummapdata));\n"
    "\t\tummapdata.fd = data32.fd;\n"
    "\t\tummapdata.size = data32.size;\n"
    "\t\tummapdata.iova_addr = data32.iova_addr;\n"
    "\t\treturn jpg_free_iova(jpg_fp->hw_dev, &ummapdata);\n"
    "\t}\n"
    "\tdefault:\n"
    "\t\treturn filp->f_op->unlocked_ioctl(filp, cmd, (unsigned long)\n"
    "\t\t\t\t\t\t  compat_ptr(arg));\n"
    "\t}\n"
)
assert old_compat in sc, "sprd_jpg_common.c compat_jpg_ioctl switch mismatch"
sc = sc.replace(old_compat, new_compat, 1)

old_sz = "\t\tiommu_map_data.iova_size = ((struct system_heap_buffer *)(dmabuf->priv))->len;\n"
new_sz = "\t\tiommu_map_data.iova_size = dmabuf->size;\n"
assert old_sz in sc, "sprd_jpg_common.c dmabuf->priv len mismatch"
sc = sc.replace(old_sz, new_sz, 1)

old_ctu1 = (
    "\t\t\tret =\n"
    "\t\t\t    copy_to_user((void __user *)arg,\n"
    "\t\t\t\t\t (void *)mapdata,\n"
    "\t\t\t\t\t sizeof(struct jpg_iommu_map_data));\n"
    "\t\t\tif (ret) {\n"
    "\t\t\t\tpr_err(\"fatal error! copy_to_user failed, ret=%d\\n\", ret);\n"
    "\t\t\t\tgoto err_copy_to_user;\n"
    "\t\t\t}\n"
)
new_ctu1 = (
    "\t\t\tif (arg) {\n"
    "\t\t\t\tret =\n"
    "\t\t\t\t    copy_to_user((void __user *)arg,\n"
    "\t\t\t\t\t\t (void *)mapdata,\n"
    "\t\t\t\t\t\t sizeof(struct jpg_iommu_map_data));\n"
    "\t\t\t\tif (ret) {\n"
    "\t\t\t\t\tpr_err(\"fatal error! copy_to_user failed, ret=%d\\n\", ret);\n"
    "\t\t\t\t\tiommu_ummap_data.iova_addr = iommu_map_data.iova_addr;\n"
    "\t\t\t\t\tiommu_ummap_data.iova_size = iommu_map_data.iova_size;\n"
    "\t\t\t\t\tiommu_ummap_data.ch_type = SPRD_IOMMU_FM_CH_RW;\n"
    "\t\t\t\t\tiommu_ummap_data.buf = NULL;\n"
    "\t\t\t\t\tgoto err_copy_to_user;\n"
    "\t\t\t\t}\n"
    "\t\t\t}\n"
)
assert old_ctu1 in sc, "sprd_jpg_common.c jpg_get_iova copy_to_user mismatch"
sc = sc.replace(old_ctu1, new_ctu1, 1)

old_ctu2 = (
    "\t} else {\n"
    "\t\tret =\n"
    "\t\t    copy_to_user((void __user *)arg,\n"
    "\t\t\t\t (void *)mapdata,\n"
    "\t\t\t\t sizeof(struct jpg_iommu_map_data));\n"
)
new_ctu2 = (
    "\t} else if (arg) {\n"
    "\t\tret =\n"
    "\t\t    copy_to_user((void __user *)arg,\n"
    "\t\t\t\t (void *)mapdata,\n"
    "\t\t\t\t sizeof(struct jpg_iommu_map_data));\n"
)
assert old_ctu2 in sc, "sprd_jpg_common.c jpg_get_iova else copy_to_user mismatch"
sc = sc.replace(old_ctu2, new_ctu2, 1)

open(p_common, "w").write(sc)

sj = open(p_jpg, "r").read().replace("\r\n", "\n")
old_isr = (
    "\tstruct jpg_fh *jpg_fp = hw_dev.jpg_fp;\n"
    "\n"
    "\tif (jpg_fp->is_clock_enabled == 0) {\n"
)
new_isr = (
    "\tstruct jpg_fh *jpg_fp = hw_dev.jpg_fp;\n"
    "\n"
    "\tif (!jpg_fp)\n"
    "\t\treturn IRQ_NONE;\n"
    "\n"
    "\tif (jpg_fp->is_clock_enabled == 0) {\n"
)
assert old_isr in sj, "sprd_jpg.c jpg_isr mismatch"
sj = sj.replace(old_isr, new_isr, 1)
open(p_jpg, "w").write(sj)

print("Patched sprd-jpg: 32-bit COMPAT_JPG_GET/FREE_IOVA + dmabuf->size + jpg_isr NULL guard")
PYEOF
fi

# 4d) Fix missing sound/usb header path for usb_offload
USB_OFFLOAD_DIR="$MODULES_DIR/kernel5.15/audio/sprd_audio/usb_offload"
if [ -d "$USB_OFFLOAD_DIR" ] && ! grep -q 'sound/usb' "$USB_OFFLOAD_DIR/Kbuild"; then
  sed -i '1i ccflags-y += -I$(srctree)/sound/usb' "$USB_OFFLOAD_DIR/Kbuild"
fi

# 4d2) Fix Realme ODM hacks & Android extcon reporting in SC2730 3.5mm headset & speaker PA
#  - Re-enable sprd_detect_type_through_mdet() (#if 0 -> #if 1) so 4-pole headsets wait for MDET.
#  - When MDET does not assert (3-pole or high-Z mic with INSERT_ALL/GDET/LDETH/LDETL=1, STS0=0xB800),
#    report SND_JACK_HEADPHONE instead of 0 (unplugged) while keeping HDST_MDET_EIC armed for upgrade.
#  - Register a dedicated extcon device (EXTCON_JACK_HEADPHONE + EXTCON_JACK_MICROPHONE) in
#    sprd-headset-sc2730.c and sync AOSP WiredAccessoryExtconObserver semantics (4-pole: MICROPHONE=1,
#    HEADPHONE=0 -> BIT_HEADSET; 3-pole: HEADPHONE=1, MICROPHONE=0 -> BIT_HEADSET_NO_MIC; unplug: 0/0)
#    so both Stock ROM (devinputjack=true) and AOSP/GSI ROMs (devinputjack=false) route audio cleanly.
#  - Raise GENERAL_SPK_MODE from 10 -> 16 so Transsion's stock sprd,spk-ext-pa-info mode=13 isn't clamped to 0.
HDST_SC2730_H="$MODULES_DIR/kernel5.15/audio/sprd/codec/sprd/sc2730/codec/sprd-headset-2730.h"
HDST_SC2730_C="$MODULES_DIR/kernel5.15/audio/sprd/codec/sprd/sc2730/codec/sprd-headset-sc2730.c"
if [ -f "$HDST_SC2730_H" ]; then
  python3 - "$HDST_SC2730_H" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r").read()
old_edev = "\tstruct extcon_dev *edev;\n"
new_edev = "\tstruct extcon_dev *edev;\n\tstruct extcon_dev *jack_edev;\n"
if "struct extcon_dev *jack_edev;" not in s:
    if old_edev not in s:
        raise SystemExit("ERROR: Failed to find struct extcon_dev *edev in sprd-headset-2730.h")
    s = s.replace(old_edev, new_edev, 1)
    open(p, "w").write(s)
print("Patched sprd-headset-2730.h: added jack_edev to struct sprd_headset")
PYEOF
fi
if [ -f "$HDST_SC2730_C" ]; then
  python3 - "$HDST_SC2730_C" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r").read()

old_inc = "#include <linux/extcon.h>\n"
new_inc = "#include <linux/extcon.h>\n#include <linux/extcon-provider.h>\n"
if "#include <linux/extcon-provider.h>" not in s:
    if old_inc not in s:
        raise SystemExit("ERROR: Failed to find #include <linux/extcon.h> in sprd-headset-sc2730.c")
    s = s.replace(old_inc, new_inc, 1)

old_report = (
    "static void sprd_headset_jack_report(struct sprd_headset *hdst,\n"
    "\tstruct snd_soc_jack *jack, int status, int mask)\n"
    "{\n"
    "\tif (mask & SND_JACK_HEADPHONE)\n"
    "\t\tdapm_jack_switch_control(hdst->codec, !!status);\n"
    "\n"
    "\tsnd_soc_jack_report(jack, status, mask);\n"
    "}\n"
)
new_report = (
    "static const unsigned int sprd_hdst_extcon_cable[] = {\n"
    "\tEXTCON_JACK_HEADPHONE,\n"
    "\tEXTCON_JACK_MICROPHONE,\n"
    "\tEXTCON_NONE,\n"
    "};\n"
    "\n"
    "static void sprd_headset_jack_report(struct sprd_headset *hdst,\n"
    "\tstruct snd_soc_jack *jack, int status, int mask)\n"
    "{\n"
    "\tif (mask & SND_JACK_HEADPHONE)\n"
    "\t\tdapm_jack_switch_control(hdst->codec, !!status);\n"
    "\n"
    "\tsnd_soc_jack_report(jack, status, mask);\n"
    "\n"
    "\tif (jack == &hdst->hdst_jack && hdst->jack_edev) {\n"
    "\t\tbool has_mic = !!(status & SND_JACK_MICROPHONE);\n"
    "\t\tbool has_hp = !!(status & SND_JACK_HEADPHONE);\n"
    "\n"
    "\t\textcon_set_state(hdst->jack_edev, EXTCON_JACK_MICROPHONE, has_mic);\n"
    "\t\textcon_set_state(hdst->jack_edev, EXTCON_JACK_HEADPHONE,\n"
    "\t\t\t\t has_hp && !has_mic);\n"
    "\t\textcon_sync(hdst->jack_edev,\n"
    "\t\t\t    has_mic ? EXTCON_JACK_MICROPHONE : EXTCON_JACK_HEADPHONE);\n"
    "\t}\n"
    "}\n"
)
if old_report in s:
    s = s.replace(old_report, new_report, 1)
elif new_report not in s:
    raise SystemExit("ERROR: Failed to find sprd_headset_jack_report() in sprd-headset-sc2730.c")

old_reg = "\tsprd_headset_debug_sysfs_init();\n"
new_reg = (
    "\tsprd_headset_debug_sysfs_init();\n"
    "\thdst->jack_edev = devm_extcon_dev_allocate(dev, sprd_hdst_extcon_cable);\n"
    "\tif (IS_ERR(hdst->jack_edev)) {\n"
    "\t\tpr_warn(\"sprd_headset: extcon allocate failed (%ld)\\n\",\n"
    "\t\t\tPTR_ERR(hdst->jack_edev));\n"
    "\t\thdst->jack_edev = NULL;\n"
    "\t} else {\n"
    "\t\tret = devm_extcon_dev_register(dev, hdst->jack_edev);\n"
    "\t\tif (ret) {\n"
    "\t\t\tpr_warn(\"sprd_headset: extcon register failed (%d)\\n\", ret);\n"
    "\t\t\thdst->jack_edev = NULL;\n"
    "\t\t} else {\n"
    "\t\t\tpr_info(\"sprd_headset: registered extcon jack device\\n\");\n"
    "\t\t}\n"
    "\t}\n"
)
if "registered extcon jack device" not in s:
    if old_reg not in s:
        raise SystemExit("ERROR: Failed to find sprd_headset_debug_sysfs_init() in sprd-headset-sc2730.c")
    s = s.replace(old_reg, new_reg, 1)

old_mdet = (
    "static enum sprd_headset_type\n"
    "sprd_detect_type_through_mdet(struct sprd_headset *hdst)\n"
    "{\n"
    "\tenum sprd_headset_type headset_type;\n"
    "\thdst->mdet_tried = true;\n"
    "\theadset_type = HEADSET_ELINE_NO_TOTAL;\n"
    "\n"
    "#if 0\n"
    "\tunsigned long rc;\n"
    "\tint ret;\n"
)
new_mdet = (
    "static enum sprd_headset_type\n"
    "sprd_detect_type_through_mdet(struct sprd_headset *hdst)\n"
    "{\n"
    "\tenum sprd_headset_type headset_type;\n"
    "\tunsigned long rc;\n"
    "\tint ret;\n"
    "\n"
    "\thdst->mdet_tried = true;\n"
    "\theadset_type = HEADSET_ELINE_NO_TOTAL;\n"
    "\n"
    "#if 1\n"
)
if old_mdet in s:
    s = s.replace(old_mdet, new_mdet, 1)
elif new_mdet not in s:
    raise SystemExit("ERROR: Failed to find #if 0 in sprd_detect_type_through_mdet()")

old_eline = (
    "\tcase HEADSET_ELINE_NO_TOTAL:\n"
    "\t\thdst->headphone = HEADSET_ELINE_NO_TOTAL;\n"
    "\t\thdst->plug_state_last = 1;\n"
    "\t\thdst->report = 0;\n"
    "\t\tsprd_headset_jack_report(hdst, &hdst->hdst_jack,\n"
    "\t\t\t0, SPRD_HEADSET_JACK_MASK);\n"
)
new_eline = (
    "\tcase HEADSET_ELINE_NO_TOTAL:\n"
    "\t\tpr_info(\"sprd_headset: no mdet -> 3pole fallback (SND_JACK_HEADPHONE)\\n\");\n"
    "\t\thdst->headphone = HEADSET_NO_MIC;\n"
    "\t\thdst->hdst_type_status = SND_JACK_HEADPHONE;\n"
    "\t\tif (hdst->report == 0) {\n"
    "\t\t\tsprd_headset_jack_report(hdst, &hdst->hdst_jack,\n"
    "\t\t\t\thdst->hdst_type_status, SND_JACK_HEADPHONE);\n"
    "\t\t\thdst->hdst_hw_status = HW_INSERT_ALL_PLUG_IN;\n"
    "\t\t\thdst->plug_state_last = 1;\n"
    "\t\t}\n"
    "\t\thdst->report = 1;\n"
)
if old_eline in s:
    s = s.replace(old_eline, new_eline, 1)
elif new_eline not in s:
    raise SystemExit("ERROR: Failed to find HEADSET_ELINE_NO_TOTAL report block in sprd-headset-sc2730.c")

open(p, "w").write(s)
print("Patched sprd-headset-sc2730.c: extcon jack reporting + MDET wait + 3-pole fallback")
PYEOF
fi

SC2730_CODEC_C="$MODULES_DIR/kernel5.15/audio/sprd/codec/sprd/sc2730/codec/sprd-codec.c"
if [ -f "$SC2730_CODEC_C" ] && ! grep -q 'X6525_AUDIO_MAX_VOL' "$SC2730_CODEC_C"; then
  python3 - "$SC2730_CODEC_C" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r").read().replace("\r\n", "\n")

old_pabst = (
    "\t\t /* defaut is 0x5A->6v, 0x49 ->5.5v */\n"
    "\t\tvalue = PABST_V(0x49) | PABST_VADJ_TRIG;\n"
)
new_pabst = (
    "\t\t /* X6525_AUDIO_MAX_VOL: restore 6.0 V stock default (0x5A vs 0x49 5.5 V) */\n"
    "\t\tvalue = PABST_V(0x5A) | PABST_VADJ_TRIG;\n"
)
assert old_pabst in s, "sprd-codec.c PABST_V(0x49) mismatch"
s = s.replace(old_pabst, new_pabst, 1)

old_pa_d = (
    "\tif (on)\n"
    "\t\tsprd_codec_psg_state_init(codec);\n"
    "\telse\n"
    "\t\tsprd_codec_psg_state_exit(codec);\n"
    "\tsprd_codec_intc_enable(on, FGU_LOW_LIMIT_INT_EN |\n"
    "\t\t\t       FGU_HIGH_LIMIT_INT_EN);\n"
    "\tsnd_soc_component_update_bits(codec, SOC_REG(ANA_DCL2), FGU_DIG_EN,\n"
    "\t\t\t    on ? FGU_DIG_EN : 0);\n"
)
new_pa_d = (
    "\tif (on) {\n"
    "\t\tsnd_soc_component_update_bits(codec, SOC_REG(ANA_DCL2), FGU_DIG_EN,\n"
    "\t\t\t\t\t      FGU_DIG_EN);\n"
    "\t\tusleep_range(500, 1000);\n"
    "\t\tsprd_codec_psg_state_init(codec);\n"
    "\t\tsprd_codec_intc_enable(on, FGU_LOW_LIMIT_INT_EN |\n"
    "\t\t\t\t       FGU_HIGH_LIMIT_INT_EN);\n"
    "\t} else {\n"
    "\t\tsprd_codec_intc_enable(on, FGU_LOW_LIMIT_INT_EN |\n"
    "\t\t\t\t       FGU_HIGH_LIMIT_INT_EN);\n"
    "\t\tsprd_codec_psg_state_exit(codec);\n"
    "\t\tsnd_soc_component_update_bits(codec, SOC_REG(ANA_DCL2), FGU_DIG_EN, 0);\n"
    "\t}\n"
)
assert old_pa_d in s, "sprd-codec.c sprd_codec_pa_d_en mismatch"
s = s.replace(old_pa_d, new_pa_d, 1)

old_psg = (
    "\tif (vbatt > fgu->vh)\n"
    "\t\tstate = PSG_STATE_BOOST_LARGE_GAIN;\n"
)
new_psg = (
    "\tif (vbatt == 0 || vbatt > fgu->vh)\n"
    "\t\tstate = PSG_STATE_BOOST_LARGE_GAIN;\n"
)
assert old_psg in s, "sprd-codec.c sprd_codec_psg_state_init mismatch"
s = s.replace(old_psg, new_psg, 1)

old_pga = (
    "\tif (sprd_codec->psg_state > PSG_STATE_BOOST_LARGE_GAIN)\n"
    "\t\tucontrol->value.integer.value[0] = sprd_codec->spk_fall_dg;\n"
)
new_pga = (
    "\tif (sprd_codec->psg_state > PSG_STATE_BOOST_LARGE_GAIN &&\n"
    "\t    sprd_codec->spk_fall_dg > 0)\n"
    "\t\tucontrol->value.integer.value[0] = sprd_codec->spk_fall_dg;\n"
)
assert old_pga in s, "sprd-codec.c sprd_codec_spk_pga_put mismatch"
s = s.replace(old_pga, new_pga, 1)

open(p, "w").write(s)
print("Patched sprd-codec.c: PABST_V 6.0V + FGU_DIG_EN order + vbatt==0 LARGE_GAIN + spk_fall_dg>0 guard")
PYEOF
fi

CARD_HOOK_C="$MODULES_DIR/kernel5.15/audio/sprd/machine/sprd_card/sprd-asoc-card-utils-hook.c"
if [ -f "$CARD_HOOK_C" ] && ! grep -q 'X6525_AUDIO_MAX_VOL' "$CARD_HOOK_C"; then
  python3 - "$CARD_HOOK_C" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r").read().replace("\r\n", "\n")

if "#define GENERAL_SPK_MODE 10" in s:
    s = s.replace("#define GENERAL_SPK_MODE 10", "#define GENERAL_SPK_MODE 16", 1)

old_pulse = (
    "\tspin_lock_irqsave(lock, flags);\n"
    "\tfor (i = 1; i < mode; i++) {\n"
    "\t\tgpio_set_value(gpio, EN_LEVEL);\n"
    "\t\tudelay(2);\n"
    "\t\tgpio_set_value(gpio, !EN_LEVEL);\n"
    "\t\tudelay(2);\n"
    "\t}\n"
)
new_pulse = (
    "\tspin_lock_irqsave(lock, flags);\n"
    "\t/* X6525_AUDIO_MAX_VOL: stock Transsion 10 us 1-wire pulse timing + clean LOW->HIGH start */\n"
    "\tif (gpio_get_value(gpio) == EN_LEVEL) {\n"
    "\t\tgpio_set_value(gpio, !EN_LEVEL);\n"
    "\t\tudelay(500);\n"
    "\t}\n"
    "\tfor (i = 1; i < mode; i++) {\n"
    "\t\tgpio_set_value(gpio, EN_LEVEL);\n"
    "\t\tudelay(10);\n"
    "\t\tgpio_set_value(gpio, !EN_LEVEL);\n"
    "\t\tudelay(10);\n"
    "\t}\n"
)
assert old_pulse in s, "sprd-asoc-card-utils-hook.c hook_gpio_pulse_control mismatch"
s = s.replace(old_pulse, new_pulse, 1)

old_off = (
    "\tif (!on) {\n"
    "\t\tgpio_set_value(gpio, !EN_LEVEL);\n"
    "\t\t/* aviod pulses less than 1ms */\n"
    "\t\tmsleep(2);\n"
    "\t\treturn HOOK_OK;\n"
    "\t}\n"
)
new_off = (
    "\tif (!on) {\n"
    "\t\tgpio_set_value(gpio, !EN_LEVEL);\n"
    "\t\t/* stock Transsion 5ms PA shutdown settle */\n"
    "\t\tmsleep(5);\n"
    "\t\treturn HOOK_OK;\n"
    "\t}\n"
)
assert old_off in s, "sprd-asoc-card-utils-hook.c hook_general_spk off delay mismatch"
s = s.replace(old_off, new_off, 1)

old_init = '\t{"general_speaker", hook_general_spk, EN_LEVEL},\n'
new_init = '\t{"general_speaker", hook_general_spk, !EN_LEVEL},\n'
assert old_init in s, "sprd-asoc-card-utils-hook.c ext_hook_arr general_speaker mismatch"
s = s.replace(old_init, new_init, 1)

open(p, "w").write(s)
print("Patched sprd-asoc-card-utils-hook.c: GENERAL_SPK_MODE=16 + stock 10us/5ms PA timing + GPIOF_INIT_LOW")
PYEOF
fi

# 4e) Inject /dev/ion + /dev/sprd_ion -> dma_heap compatibility bridge into sprd-dmabuf.c
# Stock X6525 5.4 /vendor HALs (mali_gralloc allocator@4.0, libmemion, camera, VSP/OMX)
# open /dev/ion and /dev/sprd_ion (ION ABI v2 + ION_IOC_PHY). Bridging directly to 5.15
# dma_heap keeps /vendor 100% untouched.
DMABUF_C="$MODULES_DIR/kernel5.15/dmabufheap/sprd-dmabuf.c"
if [ -f "$DMABUF_C" ] && ! grep -q 'x6525_ion_compat_init' "$DMABUF_C"; then
  python3 - "$DMABUF_C" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r").read()

if "#include <linux/fcntl.h>" not in s:
    s = "#include <linux/fcntl.h>\n" + s

ion_bridge = r'''
/* ============================================================================
 * X6525 5.4 Vendor Compatibility: /dev/ion & /dev/sprd_ion -> dma_heap bridge
 * ============================================================================
 */
#define X6525_ION_CURRENT_ABI_VERSION  2
#define X6525_ION_HEAP_TYPE_SYSTEM     0
#define X6525_ION_HEAP_TYPE_DMA        2
#define X6525_ION_FLAG_CACHED          1
#define X6525_ION_MAX_HEAP_NAME        32

struct x6525_ion_allocation_data {
	__u64 len;
	__u32 heap_id_mask;
	__u32 flags;
	__u32 fd;
	__u32 unused;
};

struct x6525_ion_heap_data {
	char name[X6525_ION_MAX_HEAP_NAME];
	__u32 type;
	__u32 heap_id;
	__u32 reserved0;
	__u32 reserved1;
	__u32 reserved2;
};

struct x6525_ion_heap_query {
	__u32 cnt;
	__u32 reserved0;
	__u64 heaps;
	__u32 reserved1;
	__u32 reserved2;
};

struct x6525_ion_phy_data {
	__u32 fd;
	__u64 len;
	__u64 addr;
};

#define X6525_ION_IOC_MAGIC        'I'
#define X6525_ION_IOC_ALLOC        _IOWR(X6525_ION_IOC_MAGIC, 0, struct x6525_ion_allocation_data)
#define X6525_ION_IOC_HEAP_QUERY   _IOWR(X6525_ION_IOC_MAGIC, 8, struct x6525_ion_heap_query)
#define X6525_ION_IOC_ABI_VERSION  _IOR(X6525_ION_IOC_MAGIC, 9, __u32)
#define X6525_ION_IOC_PHY          _IOWR(X6525_ION_IOC_MAGIC, 11, struct x6525_ion_phy_data)

struct x6525_ion_heap_map {
	const char *ion_name;
	__u32 ion_type;
	__u32 ion_id;
	const char *dma_heap_cached;
	const char *dma_heap_uncached;
	const char *dma_heap_fallback;
};

static const struct x6525_ion_heap_map x6525_ion_heaps[] = {
	{ "ion_system_heap",    X6525_ION_HEAP_TYPE_SYSTEM, 0, "system",                "system-uncached",       "system"     },
	{ "carveout_mm",        X6525_ION_HEAP_TYPE_DMA,    1, "uncached_carveout_mm",  "uncached_carveout_mm",  "dmabuf,cma" },
	{ "carveout_fd",        X6525_ION_HEAP_TYPE_DMA,    4, "carveout_fd",           "carveout_fd",           "dmabuf,cma" },
	{ "ion_protected_heap", X6525_ION_HEAP_TYPE_DMA,    5, "protected",             "protected",             NULL         },
	{ "carveout_oemcrypto", X6525_ION_HEAP_TYPE_DMA,    7, "uncached_carveout_oem", "uncached_carveout_oem", NULL         },
};

static struct dma_heap *x6525_find_heap_for_entry(const struct x6525_ion_heap_map *m, __u32 flags)
{
	struct dma_heap *heap = NULL;
	const char *primary = (flags & X6525_ION_FLAG_CACHED) ? m->dma_heap_cached : m->dma_heap_uncached;
	const char *secondary = (flags & X6525_ION_FLAG_CACHED) ? m->dma_heap_uncached : m->dma_heap_cached;

	if (primary) {
		heap = dma_heap_find(primary);
		if (!IS_ERR_OR_NULL(heap))
			return heap;
	}
	if (secondary && (!primary || strcmp(secondary, primary) != 0)) {
		heap = dma_heap_find(secondary);
		if (!IS_ERR_OR_NULL(heap))
			return heap;
	}
	if (m->dma_heap_fallback) {
		heap = dma_heap_find(m->dma_heap_fallback);
		if (!IS_ERR_OR_NULL(heap))
			return heap;
	}
	return NULL;
}

static int x6525_ion_query_heaps(struct x6525_ion_heap_query *query)
{
	struct x6525_ion_heap_data __user *ubuf =
		(struct x6525_ion_heap_data __user *)(uintptr_t)query->heaps;
	struct x6525_ion_heap_data hdata;
	struct dma_heap *heap;
	__u32 i, cnt = 0, max_cnt = query->cnt;

	if (query->reserved0 || query->reserved1 || query->reserved2)
		return -EINVAL;

	for (i = 0; i < ARRAY_SIZE(x6525_ion_heaps); i++) {
		heap = x6525_find_heap_for_entry(&x6525_ion_heaps[i], X6525_ION_FLAG_CACHED);
		if (!heap)
			continue;
		dma_heap_put(heap);

		if (ubuf) {
			if (cnt >= max_cnt)
				break;
			memset(&hdata, 0, sizeof(hdata));
			strscpy(hdata.name, x6525_ion_heaps[i].ion_name, sizeof(hdata.name));
			hdata.type = x6525_ion_heaps[i].ion_type;
			hdata.heap_id = x6525_ion_heaps[i].ion_id;
			if (copy_to_user(&ubuf[cnt], &hdata, sizeof(hdata)))
				return -EFAULT;
		}
		cnt++;
	}

	query->cnt = cnt;
	return 0;
}

static int x6525_ion_alloc_fd(__u64 len, __u32 heap_id_mask, __u32 flags)
{
	struct dma_heap *heap = NULL;
	__u32 i;
	int fd;

	if (!len)
		return -EINVAL;

	for (i = 0; i < ARRAY_SIZE(x6525_ion_heaps); i++) {
		if (!(heap_id_mask & (1U << x6525_ion_heaps[i].ion_id)))
			continue;
		heap = x6525_find_heap_for_entry(&x6525_ion_heaps[i], flags);
		if (heap)
			break;
	}

	/* Fallback for legacy overlay/fb/cma bitmasks not explicitly listed */
	if (!heap && heap_id_mask) {
		if (heap_id_mask & ~1U) {
			heap = dma_heap_find("dmabuf,cma");
			if (IS_ERR_OR_NULL(heap))
				heap = NULL;
		}
		if (!heap)
			heap = x6525_find_heap_for_entry(&x6525_ion_heaps[0], flags);
	}

	if (!heap) {
		pr_err_ratelimited("x6525_ion_compat: no dma_heap for mask=0x%x flags=0x%x\n",
				   heap_id_mask, flags);
		return -ENODEV;
	}

	fd = dma_heap_bufferfd_alloc(heap, (size_t)len, O_RDWR | O_CLOEXEC, 0);
	dma_heap_put(heap);
	return fd;
}

static int x6525_ion_get_phys(int fd, __u64 *addr_out, __u64 *len_out)
{
	struct dma_buf *dmabuf;
	int ret = -EPERM;

	if (fd < 0)
		return -EINVAL;

	dmabuf = dma_buf_get(fd);
	if (IS_ERR_OR_NULL(dmabuf))
		return -EBADF;

	if (dmabuf->ops == &carveout_heap_buf_ops) {
		struct carveout_heap_buffer *cbuf = dmabuf->priv;

		if (cbuf && cbuf->sg_table && cbuf->sg_table->sgl) {
			*addr_out = (u64)sg_phys(cbuf->sg_table->sgl);
			*len_out = (u64)cbuf->len;
			ret = 0;
		} else {
			ret = -EINVAL;
		}
	} else if (dmabuf->exp_name && strstr(dmabuf->exp_name, "cma")) {
		struct cma_heap_buffer *cmabuf = dmabuf->priv;

		if (cmabuf && cmabuf->sg_table.sgl) {
			*addr_out = (u64)sg_phys(cmabuf->sg_table.sgl);
			*len_out = (u64)cmabuf->len;
			ret = 0;
		} else {
			ret = -EINVAL;
		}
	} else if (dmabuf->exp_name &&
		   (!strcmp(dmabuf->exp_name, "system") ||
		    !strcmp(dmabuf->exp_name, "system-uncached"))) {
		if (dmabuf->size == PAGE_SIZE) {
			struct system_heap_buffer *sbuf = dmabuf->priv;

			if (sbuf && sbuf->sg_table.sgl) {
				*addr_out = (u64)sg_phys(sbuf->sg_table.sgl);
				*len_out = (u64)sbuf->len;
				ret = 0;
			} else {
				ret = -EINVAL;
			}
		}
	}

	dma_buf_put(dmabuf);
	return ret;
}

union x6525_ion_ioctl_arg {
	struct x6525_ion_allocation_data allocation;
	struct x6525_ion_heap_query query;
	struct x6525_ion_phy_data phy;
	__u32 abi_version;
};

static long x6525_ion_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)
{
	union x6525_ion_ioctl_arg data;
	int ret = 0;

	if (_IOC_SIZE(cmd) > sizeof(data))
		return -EINVAL;

	if (_IOC_DIR(cmd) & _IOC_WRITE) {
		if (copy_from_user(&data, (void __user *)arg, _IOC_SIZE(cmd)))
			return -EFAULT;
	} else {
		memset(&data, 0, sizeof(data));
	}

	switch (cmd) {
	case X6525_ION_IOC_ALLOC: {
		int fd = x6525_ion_alloc_fd(data.allocation.len,
					    data.allocation.heap_id_mask,
					    data.allocation.flags);
		if (fd < 0)
			return fd;
		data.allocation.fd = fd;
		break;
	}
	case X6525_ION_IOC_HEAP_QUERY:
		ret = x6525_ion_query_heaps(&data.query);
		break;
	case X6525_ION_IOC_ABI_VERSION:
		data.abi_version = X6525_ION_CURRENT_ABI_VERSION;
		break;
	case X6525_ION_IOC_PHY:
		ret = x6525_ion_get_phys(data.phy.fd, &data.phy.addr, &data.phy.len);
		break;
	default:
		return -ENOTTY;
	}

	if (!ret && (_IOC_DIR(cmd) & _IOC_READ)) {
		if (copy_to_user((void __user *)arg, &data, _IOC_SIZE(cmd)))
			return -EFAULT;
	}
	return ret;
}

static const struct file_operations x6525_ion_fops = {
	.owner          = THIS_MODULE,
	.unlocked_ioctl = x6525_ion_ioctl,
	.compat_ioctl   = x6525_ion_ioctl,
};

static struct miscdevice x6525_ion_misc = {
	.minor = MISC_DYNAMIC_MINOR,
	.name  = "ion",
	.fops  = &x6525_ion_fops,
	.mode  = 0666,
};

static struct miscdevice x6525_sprd_ion_misc = {
	.minor = MISC_DYNAMIC_MINOR,
	.name  = "sprd_ion",
	.fops  = &x6525_ion_fops,
	.mode  = 0666,
};

static int x6525_ion_compat_init(void)
{
	int ret;

	ret = misc_register(&x6525_ion_misc);
	if (ret) {
		pr_err("x6525_ion_compat: failed to register /dev/ion: %d\n", ret);
		return ret;
	}
	ret = misc_register(&x6525_sprd_ion_misc);
	if (ret) {
		pr_err("x6525_ion_compat: failed to register /dev/sprd_ion: %d\n", ret);
		misc_deregister(&x6525_ion_misc);
		return ret;
	}
	pr_info("x6525_ion_compat: registered /dev/ion and /dev/sprd_ion (dma_heap bridge)\n");
	return 0;
}
'''

marker = "static int sprd_dmabuf_probe(struct platform_device *pdev)"
assert marker in s, "Failed to find sprd_dmabuf_probe in sprd-dmabuf.c"
s = s.replace(marker, ion_bridge + "\n" + marker, 1)

ret_marker = "\treturn sprd_dmabuf_device_create();\n}"
assert ret_marker in s, "Failed to find sprd_dmabuf_device_create return in sprd-dmabuf.c"
s = s.replace(
    ret_marker,
    "\tret = sprd_dmabuf_device_create();\n"
    "\tif (!ret)\n"
    "\t\tx6525_ion_compat_init();\n"
    "\treturn ret;\n}",
    1,
)
open(p, "w").write(s)
print("Patched sprd-dmabuf.c: added /dev/ion + /dev/sprd_ion dma_heap compatibility bridge")
PYEOF
fi

# 4f) Fix Realme hardcoded Wi-Fi INI fallbacks (_hulk.ini / _latte_CD.ini -> wifi_board_config.ini)
# X6525 ships /odm/firmware/wifi_board_config.ini; without this sc2355 triggers
# WCN BASE error: fw assert:[CMD] CMD_DOWNLOAD_INI, [REASON] LOAD_INI_DATA_FAILED.
WLAN_SC2355_DIR="$MODULES_DIR/kernel5.15/wcn/wlan/wlan_combo/sc2355"
if [ -d "$WLAN_SC2355_DIR" ]; then
  python3 - "$WLAN_SC2355_DIR/hw_param.c" "$WLAN_SC2355_DIR/hw_sipc_param.c" <<'PYEOF'
import sys

p1, p2 = sys.argv[1], sys.argv[2]

s1 = open(p1, "r").read()
old1 = '\t}else{\n\t\tprintk("[kernel] SYSTEM_WIFI_CONFIG_FILE");\n\t\treturn hw_param_nvm_parse(priv, SYSTEM_WIFI_CONFIG_FILE_HULK, (void *)p);\n\t}'
new1 = '\t}else{\n\t\tprintk("[kernel] SYSTEM_WIFI_CONFIG_FILE (x6525)\\n");\n\t\treturn hw_param_nvm_parse(priv, SYSTEM_WIFI_CONFIG_FILE, (void *)p);\n\t}'
if old1 in s1:
    s1 = s1.replace(old1, new1, 1)
    open(p1, "w").write(s1)
    print("Patched sc2355/hw_param.c default fallback -> wifi_board_config.ini")
elif "SYSTEM_WIFI_CONFIG_FILE (x6525)" not in s1:
    raise SystemExit("ERROR: Failed to find default fallback in sc2355/hw_param.c")

s2 = open(p2, "r").read()
old2 = '\t}else {\n\t\tprintk("No project number was obtained, default parameters apply");\n\t\t\treturn wifi_nvm_parse(priv, SYSTEM_WIFI_CONFIG_FILE_LATTE_CD, (void *)p);\n\t}'
new2 = '\t}else {\n\t\tprintk("No project number was obtained, default parameters apply (x6525)\\n");\n\t\t\treturn wifi_nvm_parse(priv, SYSTEM_WIFI_CONFIG_FILE, (void *)p);\n\t}'
if old2 in s2:
    s2 = s2.replace(old2, new2, 1)
    open(p2, "w").write(s2)
    print("Patched sc2355/hw_sipc_param.c default fallback -> wifi_board_config.ini")
elif "default parameters apply (x6525)" not in s2:
    raise SystemExit("ERROR: Failed to find default fallback in sc2355/hw_sipc_param.c")
PYEOF
fi

# 4g) Restore 5.4 GSP DRM ioctl ABI (remove 5.15 char version[32] field/checks)
# Stock X6525 5.4 /vendor/lib64/hw/gsp.unisoc.so passes 5.4 struct drm_gsp_capability (16B)
# and struct drm_gsp_cfg_user (24B) without version[32]; 5.15 version checks fail capability
# query with ret=-1 and cause android.hardware.graphics.composer@2.4-service SIGSEGV.
GSP_DEV_C="$MODULES_DIR/kernel5.15/display/gsp/gsp_dev.c"
SPRD_IOC32_C="$MODULES_DIR/kernel5.15/display/dispc/sprd_ioc32.c"
if [ -f "$GSP_DEV_C" ] && [ -f "$SPRD_IOC32_C" ]; then
  python3 - "$GSP_DEV_C" "$SPRD_IOC32_C" <<'PYEOF'
import sys

p_gsp, p_ioc32 = sys.argv[1], sys.argv[2]

s = open(p_gsp, "r").read()
if "x6525: 5.4 GSP ioctl ABI" not in s:
    old_cap = (
        '\tchar version[32];\n'
        '\tint ret = -1;\n'
        '\tstruct platform_device *pdev = NULL;\n'
        '\tstruct gsp_dev *gsp = NULL;\n'
        '\tstruct drm_gsp_capability *drm_capa = data;\n'
        '\tstruct sprd_drm *priv = NULL;\n'
        '\tstruct device *dev = NULL;\n'
        '\tstruct gsp_capability *capa = NULL;\n'
        '\tsize_t size;\n'
        '\tsize_t gsp_id;\n\n'
        '\tgsp_id = drm_capa->gsp_id;\n'
        '\tpriv = drm_dev->dev_private;\n'
        '\tsize = drm_capa->size;\n'
        '\tstrcpy(version, drm_capa->version);\n\n'
        '\tif (IS_ERR_OR_NULL(priv)) {\n'
        '\t\tGSP_ERR("null priv\\n");\n'
        '\t\treturn -1;\n'
        '\t}\n\n'
        '\tif (gsp_id != 0 && gsp_id != 1) {\n'
        '\t\tGSP_DEV_ERR(dev, "get gsp_id exceed error\\n");\n'
        '\t\treturn -1;\n'
        '\t}\n\n'
        '\tif(size == GSP_CAPA && strcmp("init", version) == 0){\n'
        '\t\tGSP_DEV_DEBUG(dev, "frist get capality\\n");\n'
        '\t} else if(size == LITE_R2P0_CAPA && strcmp(GSP_LITE_R2P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else if(size == LITE_R3P0_CAPA && strcmp(GSP_LITE_R3P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else if(size == LITE_R4P0_CAPA && strcmp(GSP_LITE_R4P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else if(size == R6P0_CAPA && strcmp(GSP_R6P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else if(size == R8P0_CAPA && strcmp(GSP_R8P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else if(size == R9P0_CAPA && strcmp(GSP_R9P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else {\n'
        '\t\tGSP_DEV_ERR(dev, "get capability size or version exceed error\\n");\n'
        '\t\treturn -1;\n'
        '\t}'
    )
    new_cap = (
        '\t/* x6525: 5.4 GSP ioctl ABI (no version[32] field) */\n'
        '\tint ret = -1;\n'
        '\tstruct platform_device *pdev = NULL;\n'
        '\tstruct gsp_dev *gsp = NULL;\n'
        '\tstruct drm_gsp_capability *drm_capa = data;\n'
        '\tstruct sprd_drm *priv = NULL;\n'
        '\tstruct device *dev = NULL;\n'
        '\tstruct gsp_capability *capa = NULL;\n'
        '\tsize_t size;\n'
        '\tsize_t gsp_id;\n\n'
        '\tgsp_id = drm_capa->gsp_id;\n'
        '\tpriv = drm_dev->dev_private;\n'
        '\tsize = drm_capa->size;\n\n'
        '\tif (IS_ERR_OR_NULL(priv)) {\n'
        '\t\tGSP_ERR("null priv\\n");\n'
        '\t\treturn -1;\n'
        '\t}\n\n'
        '\tif (gsp_id != 0 && gsp_id != 1) {\n'
        '\t\tGSP_DEV_ERR(dev, "get gsp_id exceed error\\n");\n'
        '\t\treturn -1;\n'
        '\t}\n\n'
        '\tif (size < sizeof(*capa)) {\n'
        '\t\tGSP_DEV_ERR(dev, "size: %zu less than request: %zu.\\n",\n'
        '\t\t\tsize, sizeof(struct gsp_capability));\n'
        '\t\treturn -1;\n'
        '\t}'
    )
    assert old_cap in s, "Failed to find sprd_gsp_get_capability_ioctl block in gsp_dev.c"
    s = s.replace(old_cap, new_cap, 1)

    old_trig_decl = '\tchar version[32];\n\tint ret = -1;\n\tint cnt = 0;\n'
    new_trig_decl = '\tint ret = -1;\n\tint cnt = 0;\n'
    assert old_trig_decl in s, "Failed to find version decl in sprd_gsp_trigger_ioctl"
    s = s.replace(old_trig_decl, new_trig_decl, 1)

    old_trig_chk = (
        '\tstart = ktime_get();\n'
        '\tstrcpy(version, cmd->version);\n\n'
        '\tGSP_DEV_DEBUG(dev, "async: %d, split: %d, cnt: %d, version: %s\\n",\n'
        '\t\t\tasync, split, cnt, version);\n'
        '\tif (cnt > GSP_MAX_IO_CNT(gsp) || cnt < 1) {\n'
        '\t\tGSP_DEV_ERR(dev, "request error number kcfgs\\n");\n'
        '\t\tret = -EINVAL;\n'
        '\t\tgoto exit;\n'
        '\t}\n\n'
        '\tif(size == LITE_R2P0_CFG && strcmp(GSP_LITE_R2P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else if(size == LITE_R3P0_CFG && strcmp(GSP_LITE_R3P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else if(size == LITE_R4P0_CFG && strcmp(GSP_LITE_R4P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else if(size == R6P0_CFG && strcmp(GSP_R6P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else if(size == R8P0_CFG && strcmp(GSP_R8P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else if(size == R9P0_CFG && strcmp(GSP_R9P0_NAME, version) == 0) {\n'
        '\t\tGSP_DEV_DEBUG(dev, "board version is: %s\\n", version);\n'
        '\t} else {\n'
        '\t\tGSP_DEV_ERR(dev, "error parameters size is: %zu, version is: %s\\n", size, version);\n'
        '\t\tret = -EINVAL;\n'
        '\t\tgoto exit;\n'
        '\t}'
    )
    new_trig_chk = (
        '\tstart = ktime_get();\n\n'
        '\tGSP_DEV_DEBUG(dev, "async: %d, split: %d, cnt: %d\\n",\n'
        '\t\t\tasync, split, cnt);\n'
        '\tif (cnt > GSP_MAX_IO_CNT(gsp) || cnt < 1) {\n'
        '\t\tGSP_DEV_ERR(dev, "request error number kcfgs\\n");\n'
        '\t\tret = -EINVAL;\n'
        '\t\tgoto exit;\n'
        '\t}\n\n'
        '\tif (size < sizeof(struct gsp_cfg)) {\n'
        '\t\tGSP_DEV_ERR(dev, "error base cfg size: %zu\\n", size);\n'
        '\t\tret = -EINVAL;\n'
        '\t\tgoto exit;\n'
        '\t}'
    )
    assert old_trig_chk in s, "Failed to find sprd_gsp_trigger_ioctl version check in gsp_dev.c"
    s = s.replace(old_trig_chk, new_trig_chk, 1)
    open(p_gsp, "w").write(s)
    print("Patched gsp_dev.c: restored 5.4 GSP ioctl ABI (no version[32])")

s32 = open(p_ioc32, "r").read()
if "char version[32];" in s32:
    s32 = s32.replace("\tchar version[32];\n", "")
    s32 = s32.replace("\tstrcpy(getparam.version, getparam32.version);\n", "")
    open(p_ioc32, "w").write(s32)
    print("Patched sprd_ioc32.c: restored 5.4 32-bit GSP ioctl ABI")
PYEOF
fi

REQUIRED_EXT_MODULES=(
  "kernel5.15/dmabufheap"
  "kernel5.15/display/gsp"
  "kernel5.15/display/dispc"
  "kernel5.15/input/fingerprint/goodix"
)

OPTIONAL_EXT_MODULES=(
  "kernel5.15/touchscreen/odm/omnivision_tcm"
  "kernel5.15/touchscreen/novatek_nt36528_spi"
  "kernel5.15/touchscreen/odm/focaltech_touch"
  "kernel5.15/input/fingerprint/silead"
  "kernel5.15/microarray"
  "kernel5.15/wcn/bsp/unisoc_wcn_bsp"
  "kernel5.15/wcn/bluetooth/driver"
  "kernel5.15/wcn/gnss/unisoc_gnss/gnss_common_ctl"
  "kernel5.15/wcn/gnss/unisoc_gnss/gnss_dbg"
  "kernel5.15/wcn/gnss/unisoc_gnss/gnss_pmnotify_ctl"
  "kernel5.15/wcn/fm/driver"
  "kernel5.15/wcn/wlan/wlan_combo"
  "common/camera/power"
  "kernel5.15/video/sprd-vsp-power"
  "kernel5.15/video/sprd-vpu"
  "kernel5.15/video/sprd-jpg"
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
  "common/camera/mmdvfs"
  "common/camera/cpp"
  "common/camera/flash/flash_drv"
  "common/camera/flash/aw36515"
  "common/camera/flash/ocp81375"
  "common/camera/sensor"
  "common/camera/core"
)

# Accumulate extra Module.symvers across dependent external modules
EXTRA_SYMVERS=""
BUILT_EXT=()
FAILED_OPT=()

build_ext_mod() {
  local rel="$1"
  local required="$2"
  local mod_path="$MODULES_DIR/$rel"
  local safe_name="${rel//\//_}"
  local log_file="$DIST_DIR/logs/ext_${safe_name}.log"

  if [ ! -d "$mod_path" ]; then
    echo "[SKIP] Missing directory: $mod_path"
    if [ "$required" = "1" ]; then return 1; fi
    FAILED_OPT+=("$rel (missing dir)")
    return 0
  fi

  echo "--- Building external module: $rel (required=$required) ---"
  rm -f "$mod_path"/*.mod.c "$mod_path"/*.mod.o "$mod_path"/*.mod
  local extra_kcflags=""
  if [[ "$rel" == *sipa_drv_3_1_10* ]]; then
    extra_kcflags="KCFLAGS=-Wno-frame-larger-than"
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
    echo "[FAIL] $rel (last 30 lines):"
    tail -n 30 "$log_file"
    if [ "$required" = "1" ]; then
      return 1
    fi
    FAILED_OPT+=("$rel")
  fi
}

for m in "${REQUIRED_EXT_MODULES[@]}"; do
  build_ext_mod "$m" 1
done

# Build Mali GPU (gpu/natt/mali) with its qogirl6 platform Kbuild variables (real HW backend)
echo "--- Building Mali GPU (kernel5.15/gpu/natt/mali) ---"
MALI_DIR="$MODULES_DIR/kernel5.15/gpu/natt/mali"
MALI_LOG="$DIST_DIR/logs/ext_gpu_natt_mali.log"
rm -f "$MALI_DIR"/*.mod.c "$MALI_DIR"/*.mod.o "$MALI_DIR"/*.mod \
  "$MALI_DIR/hw_access/backend/mali_kbase_hw_access_model_linux.o"
sed -i '/^    mali_power_gpu_work_period_trace.o \\$/d' "$MALI_DIR/Kbuild" || true
# Default 23100000.gpu to PulseCore's pulsegpu governor at boot & upgrade to Full FEAS 20 ms polling
if [ -f "$MALI_DIR/backend/gpu/mali_kbase_devfreq.c" ]; then
  sed -i 's/devfreq_add_device(kbdev->dev, dp, "simple_ondemand", data)/devfreq_add_device(kbdev->dev, dp, "pulsegpu", data)/g' "$MALI_DIR/backend/gpu/mali_kbase_devfreq.c"
  sed -i 's/dp->polling_ms = (unsigned int)gpu_pollingtime;/dp->polling_ms = 20;/g' "$MALI_DIR/backend/gpu/mali_kbase_devfreq.c"
  sed -i 's/dp->polling_ms = 100;/dp->polling_ms = 20;/g' "$MALI_DIR/backend/gpu/mali_kbase_devfreq.c"
fi
# Trim per-context Mali RAM hoarding (64MB -> 8MB kctx, 64MB -> 32MB kbdev) for 4GB RAM headroom
if [ -f "$MALI_DIR/mali_kbase_mem.h" ]; then
  sed -i 's/#define KBASE_MEM_POOL_MAX_SIZE_KBDEV (SZ_64M >> PAGE_SHIFT)/#define KBASE_MEM_POOL_MAX_SIZE_KBDEV (SZ_32M >> PAGE_SHIFT)/g' "$MALI_DIR/mali_kbase_mem.h"
  sed -i 's/#define KBASE_MEM_POOL_MAX_SIZE_KCTX (SZ_64M >> PAGE_SHIFT)/#define KBASE_MEM_POOL_MAX_SIZE_KCTX (SZ_8M >> PAGE_SHIFT)/g' "$MALI_DIR/mali_kbase_mem.h"
fi
# Silence hot-path per-frame GPU_DVFS printk(KERN_ERR/KERN_INFO) spam in qogirl6 platform driver
MALI_QOGIRL6="$MODULES_DIR/kernel5.15/gpu/sprd/natt/platform/qogirl6/mali_kbase_config_qogirl6.c"
if [ -f "$MALI_QOGIRL6" ]; then
  sed -i \
    -e 's/printk(KERN_ERR "mali GPU_DVFS /pr_debug("mali GPU_DVFS /g' \
    -e 's/printk(KERN_INFO "GPU_DVFS /pr_debug("GPU_DVFS /g' \
    "$MALI_QOGIRL6"
  # Tier-2 GPU OC v2 (900 MHz @ 850 mV strict cap): Top-DVFS Gear 3 = 0x110 (850 mV,
  # shared DCDC_MODEM rail safety), HW slot >=5 mux/div copy + Gear 3 mapping,
  # glitch-free twpll-768m parking, gpu_oc_max_khz/gpu_oc_fallback params, ThermFlow
  # 82C/75C hysteresis cap, 3-strike GPLL fallback latch, and PulseCore GPU OC callback.
  python3 - "$MALI_QOGIRL6" <<'PYEOF'
import sys

p = sys.argv[1]
s = open(p, "r").read()

marker = "X6525_TIER2_GPU_OC"
if marker in s:
    for req in ("gpu_gpll_rate_khz", "gpu_oc_enabled", "gpu_oc_max_khz", "gpu_oc_fallback", "mali_park_and_set_gpll", "mali_get_effective_max_khz", "pulsecore_register_gpu_oc_cap_cb"):
        if req not in s:
            raise SystemExit(f"ERROR: partial {marker} patch detected (missing {req}) in {p}")
    print(f"[OK] {marker} already applied to {p}")
    sys.exit(0)

hunks = [
    (
        "pulsecore header",
        """#include <gpu,qogirl6-regs.h>
#include <gpu,qogirl6-mask.h>""",
        """#include <gpu,qogirl6-regs.h>
#include <gpu,qogirl6-mask.h>
#ifdef CONFIG_PULSECORE
#include <linux/pulsecore.h>
#endif""",
    ),
    (
        "state tracking + OC cap/thermal/fallback + PulseCore CB",
        """DEFINE_SEMAPHORE(gpu_dfs_sem);
static struct gpu_dvfs_context gpu_dvfs_ctx=
{
\t.gpu_clock_on=0,
\t.gpu_power_on=0,

\t.sem=&gpu_dfs_sem,
};""",
        """DEFINE_SEMAPHORE(gpu_dfs_sem);
static struct gpu_dvfs_context gpu_dvfs_ctx=
{
\t.gpu_clock_on=0,
\t.gpu_power_on=0,

\t.sem=&gpu_dfs_sem,
};

/* X6525_TIER2_GPU_OC: dynamic GPLL rate + Gear 3 (850 mV cap) + v2 cap/thermal/fallback state */
static u32 gpu_gpll_rate_khz;
static bool gpu_oc_enabled;
static unsigned int gpu_oc_max_khz = 900000;
static unsigned int gpu_oc_fallback;
static unsigned int gpu_oc_fail_streak;
static int gpu_oc_last_err;
static unsigned int gpu_oc_last_dbg;
static bool gpu_oc_thermal_capped;

static void mali_sync_gpll_rate_khz(void)
{
\tunsigned long rate_hz;

\tif (gpu_dvfs_ctx.gpu_clk_num <= 4 || !gpu_dvfs_ctx.gpu_clk_src[4])
\t\treturn;
\trate_hz = clk_get_rate(gpu_dvfs_ctx.gpu_clk_src[4]);
\tif (rate_hz)
\t\tgpu_gpll_rate_khz = (u32)(rate_hz / FREQ_KHZ);
}

static void mali_note_gpll_result(int ret)
{
\tWRITE_ONCE(gpu_oc_last_err, ret);
\tif (ret == 0) {
\t\tgpu_oc_fail_streak = 0;
\t\treturn;
\t}
\tif (gpu_oc_fail_streak < 3)
\t\tgpu_oc_fail_streak++;
\tif (gpu_oc_fail_streak >= 3 && !READ_ONCE(gpu_oc_fallback)) {
\t\tWRITE_ONCE(gpu_oc_fallback, 1);
\t\tWRITE_ONCE(gpu_oc_max_khz, 850000);
\t\tpr_warn("mali: %u consecutive GPLL OC failures (last=%d dbg=0x%x); latching fallback to 850000 kHz\\n",
\t\t\tgpu_oc_fail_streak, ret, READ_ONCE(gpu_oc_last_dbg));
\t}
}

static u32 mali_get_effective_max_khz(void)
{
\tu32 eff = READ_ONCE(gpu_oc_max_khz);

\tif (eff != 850000 && eff != 900000)
\t\teff = 850000;
\tif (READ_ONCE(gpu_oc_fallback))
\t\teff = 850000;
#ifdef CONFIG_PULSECORE
\t{
\t\tint temp_mc = pulsecore_thermflow_gpu_temp_mc();

\t\tif (!gpu_oc_thermal_capped && temp_mc >= 82000)
\t\t\tgpu_oc_thermal_capped = true;
\t\telse if (gpu_oc_thermal_capped && temp_mc > 0 && temp_mc < 75000)
\t\t\tgpu_oc_thermal_capped = false;
\t\tif (gpu_oc_thermal_capped && eff > 850000)
\t\t\teff = 850000;
\t}
#endif
\treturn eff;
}

static int mali_clamp_opp_index(int index, u32 max_khz)
{
\tif (index < 0 || index >= gpu_dvfs_ctx.freq_list_len)
\t\treturn index;
\twhile (index > 0 && (u32)gpu_dvfs_ctx.freq_list[index].freq > max_khz)
\t\tindex--;
\treturn index;
}

static int mali_park_and_set_gpll(u32 target_khz, int *park_slot_out)
{
\tint park_slot = (gpu_dvfs_ctx.freq_list_len > 3 &&
\t\t\t gpu_dvfs_ctx.freq_list[3].clk_src !=
\t\t\t gpu_dvfs_ctx.gpu_clk_src[4]) ? 3 : 0;
\tu32 park_idx = gpu_dvfs_ctx.freq_list[park_slot].dvfs_index;
\tu32 park_map = 0, map4 = 0, cgm_dbg = 0, st_dbg = 0;
\tu32 park_sel = 0, gpll_sel = 0, cur_sel = 0;
\tbool have_park_sel = false, have_gpll_sel = false;
\tbool have_cur_sel = false, last_busy = false, parked = false;
\tint tries, ret;

\tif (park_slot_out)
\t\t*park_slot_out = park_slot;

\tif (!regmap_read(gpu_dvfs_ctx.gpu_dvfs_apb_base_ptr,
\t\t\t REG_GPU_DVFS_APB_RF_GPU_CORE_INDEX0_MAP + 4 * park_idx,
\t\t\t &park_map)) {
\t\tpark_sel = park_map & MASK_GPU_DVFS_APB_RF_CGM_GPU_CORE_SEL_INDEX0;
\t\thave_park_sel = true;
\t}
\tif (!regmap_read(gpu_dvfs_ctx.gpu_dvfs_apb_base_ptr,
\t\t\t REG_GPU_DVFS_APB_RF_GPU_CORE_INDEX4_MAP,
\t\t\t &map4)) {
\t\tgpll_sel = map4 & MASK_GPU_DVFS_APB_RF_CGM_GPU_CORE_SEL_INDEX4;
\t\thave_gpll_sel = true;
\t}

\t/* Fast path: if GPU core is already off GPLL (e.g. TWPLL/LPLL 384..768 MHz) and not busy,
\t * retune GPLL directly without forcing an unnecessary 0.70V -> 0.80V parking ramp. */
\tif (!regmap_read(gpu_dvfs_ctx.gpu_dvfs_apb_base_ptr,
\t\t\t REG_GPU_DVFS_APB_RF_GPU_DVFS_STATE_DBG,
\t\t\t &st_dbg))
\t\tlast_busy = !!(st_dbg & MASK_GPU_DVFS_APB_RF_GPU_TOP_DVFS_BUSY);
\tif (!regmap_read(gpu_dvfs_ctx.gpu_dvfs_apb_base_ptr,
\t\t\t REG_GPU_DVFS_APB_RF_GPU_DVFS_CGM_CFG_DBG,
\t\t\t &cgm_dbg)) {
\t\tcur_sel = (cgm_dbg & MASK_GPU_DVFS_APB_RF_CGM_GPU_CORE_SEL_DVFS) >> 12;
\t\thave_cur_sel = true;
\t}
\tif (!last_busy && have_cur_sel && have_gpll_sel && cur_sel != gpll_sel) {
\t\tparked = true;
\t} else {
\t\tregmap_update_bits(gpu_dvfs_ctx.dvfs_index_cfg.regmap_ptr,
\t\t\t\t   gpu_dvfs_ctx.dvfs_index_cfg.args[0],
\t\t\t\t   gpu_dvfs_ctx.dvfs_index_cfg.args[1],
\t\t\t\t   park_idx);

\t\t/* Wait up to 2 ms for HW DVFS mux + SC2730 Top-DVFS handshake to settle off GPLL */
\t\tfor (tries = 0; tries < 200; tries++) {
\t\t\tbool busy = false;

\t\t\thave_cur_sel = false;
\t\t\tudelay(10);
\t\t\tif (!regmap_read(gpu_dvfs_ctx.gpu_dvfs_apb_base_ptr,
\t\t\t\t\t REG_GPU_DVFS_APB_RF_GPU_DVFS_STATE_DBG,
\t\t\t\t\t &st_dbg))
\t\t\t\tbusy = !!(st_dbg & MASK_GPU_DVFS_APB_RF_GPU_TOP_DVFS_BUSY);
\t\t\tlast_busy = busy;
\t\t\tif (!regmap_read(gpu_dvfs_ctx.gpu_dvfs_apb_base_ptr,
\t\t\t\t\t REG_GPU_DVFS_APB_RF_GPU_DVFS_CGM_CFG_DBG,
\t\t\t\t\t &cgm_dbg)) {
\t\t\t\tcur_sel = (cgm_dbg & MASK_GPU_DVFS_APB_RF_CGM_GPU_CORE_SEL_DVFS) >> 12;
\t\t\t\thave_cur_sel = true;
\t\t\t}

\t\t\tif (!busy && have_cur_sel &&
\t\t\t    ((have_park_sel && cur_sel == park_sel) ||
\t\t\t     (have_gpll_sel && cur_sel != gpll_sel))) {
\t\t\t\tparked = true;
\t\t\t\tbreak;
\t\t\t}
\t\t}
\t}

\tWRITE_ONCE(gpu_oc_last_dbg,
\t\t   (st_dbg & 0xffff0000U) |
\t\t   ((last_busy ? 1U : 0U) << 15) |
\t\t   ((have_cur_sel ? 1U : 0U) << 14) |
\t\t   ((cur_sel & 0x7U) << 8) |
\t\t   ((gpll_sel & 0x7U) << 4) |
\t\t   (park_sel & 0x7U));

\tif (!parked && (last_busy || !have_cur_sel ||
\t\t\t(have_gpll_sel && cur_sel == gpll_sel))) {
\t\tpr_err("mali: hw dvfs park timed out (sel=%u gpll=%u park=%u busy=%d st=0x%x) after 2ms, aborting gpll retune\\n",
\t\t       cur_sel, gpll_sel, park_sel, last_busy ? 1 : 0, st_dbg);
\t\tmali_note_gpll_result(-ETIMEDOUT);
\t\treturn -ETIMEDOUT;
\t}

\tret = clk_set_rate(gpu_dvfs_ctx.gpu_clk_src[4],
\t\t\t   (unsigned long)target_khz * FREQ_KHZ);
\tif (ret) {
\t\tmali_sync_gpll_rate_khz();
\t\tmali_note_gpll_result(ret);
\t\treturn ret;
\t}
\tgpu_gpll_rate_khz = target_khz;
\tmali_note_gpll_result(0);
\treturn 0;
}

static int mali_set_gpu_oc_max_khz(u32 khz)
{
\tif (khz != 850000 && khz != 900000)
\t\treturn -EINVAL;
\tif (READ_ONCE(gpu_oc_fallback) && khz > 850000)
\t\treturn -EPERM;
\tWRITE_ONCE(gpu_oc_max_khz, khz);
\tif (gpu_oc_enabled && gpu_dvfs_ctx.freq_list) {
\t\tdown(gpu_dvfs_ctx.sem);
\t\tif (gpu_dvfs_ctx.freq_cur &&
\t\t    (u32)gpu_dvfs_ctx.freq_cur->freq > khz) {
\t\t\tint clamped = mali_clamp_opp_index(gpu_dvfs_ctx.cur_index, khz);
\t\t\tstruct gpu_freq_info *target = &gpu_dvfs_ctx.freq_list[clamped];

\t\t\tif (gpu_dvfs_ctx.gpu_power_on && gpu_dvfs_ctx.gpu_clock_on) {
\t\t\t\tif (gpu_dvfs_ctx.gpu_clk_num > 4 &&
\t\t\t\t    target->clk_src == gpu_dvfs_ctx.gpu_clk_src[4] &&
\t\t\t\t    (u32)target->freq != gpu_gpll_rate_khz) {
\t\t\t\t\tint park_slot = 0;

\t\t\t\t\tif (!mali_park_and_set_gpll((u32)target->freq, &park_slot)) {
\t\t\t\t\t\tregmap_update_bits(gpu_dvfs_ctx.dvfs_index_cfg.regmap_ptr,
\t\t\t\t\t\t\t\t   gpu_dvfs_ctx.dvfs_index_cfg.args[0],
\t\t\t\t\t\t\t\t   gpu_dvfs_ctx.dvfs_index_cfg.args[1],
\t\t\t\t\t\t\t\t   target->dvfs_index);
\t\t\t\t\t} else {
\t\t\t\t\t\tclamped = park_slot;
\t\t\t\t\t\ttarget = &gpu_dvfs_ctx.freq_list[clamped];
\t\t\t\t\t}
\t\t\t\t} else {
\t\t\t\t\tregmap_update_bits(gpu_dvfs_ctx.dvfs_index_cfg.regmap_ptr,
\t\t\t\t\t\t\t   gpu_dvfs_ctx.dvfs_index_cfg.args[0],
\t\t\t\t\t\t\t   gpu_dvfs_ctx.dvfs_index_cfg.args[1],
\t\t\t\t\t\t\t   target->dvfs_index);
\t\t\t\t}
\t\t\t}
\t\t\tgpu_dvfs_ctx.cur_index = clamped;
\t\t\tgpu_dvfs_ctx.freq_cur = target;
\t\t\tgpu_dvfs_ctx.cur_voltage = target->volt;
\t\t}
\t\tup(gpu_dvfs_ctx.sem);
\t}
\treturn 0;
}

static int gpu_oc_max_khz_param_set(const char *val, const struct kernel_param *kp)
{
\tunsigned int v = 0;
\tint ret = kstrtouint(val, 0, &v);

\tif (ret)
\t\treturn ret;
\treturn mali_set_gpu_oc_max_khz((u32)v);
}

static const struct kernel_param_ops gpu_oc_max_khz_param_ops = {
\t.set = gpu_oc_max_khz_param_set,
\t.get = param_get_uint,
};
module_param_cb(gpu_oc_max_khz, &gpu_oc_max_khz_param_ops, &gpu_oc_max_khz, 0644);
module_param(gpu_oc_fallback, uint, 0444);
module_param(gpu_oc_last_err, int, 0444);
module_param(gpu_oc_last_dbg, uint, 0444);

#ifdef CONFIG_PULSECORE
static int mali_pc_gpu_oc_set(u32 khz, void *data)
{
\treturn mali_set_gpu_oc_max_khz(khz);
}

static u32 mali_pc_gpu_oc_get(void *data)
{
\treturn READ_ONCE(gpu_oc_max_khz);
}

static int mali_pc_gpu_oc_fb(void *data)
{
\treturn READ_ONCE(gpu_oc_fallback) ? 1 : 0;
}
#endif""",
    ),
    (
        "mali_freq_init Gear 3 850 mV cap",
        """\tof_property_read_u32(dev->of_node, "sprd,dvfs-default", &i);
\tgpu_dvfs_ctx.freq_default = &gpu_dvfs_ctx.freq_list[i];""",
        """\t/* X6525_TIER2_GPU_OC: cap Top-DVFS Gear 3 strictly at 850 mV (0x110) */
\tgpu_oc_enabled = false;
\tfor (i = 0; i < gpu_dvfs_ctx.freq_list_len; i++) {
\t\tif (gpu_dvfs_ctx.freq_list[i].freq > 850000) {
\t\t\tgpu_oc_enabled = true;
\t\t\tregmap_update_bits(gpu_dvfs_ctx.dvfs_voltage_value1.regmap_ptr,
\t\t\t\t\t   gpu_dvfs_ctx.dvfs_voltage_value1.args[0],
\t\t\t\t\t   gpu_dvfs_ctx.dvfs_voltage_value1.args[1],
\t\t\t\t\t   0x110);
\t\t\tbreak;
\t\t}
\t}
\tmali_sync_gpll_rate_khz();
\ti = 0;

\tof_property_read_u32(dev->of_node, "sprd,dvfs-default", &i);
\tgpu_dvfs_ctx.freq_default = &gpu_dvfs_ctx.freq_list[i];""",
    ),
    (
        "mali_clock_on OC slot map + GPLL sync + effective cap clamp",
        """\t//update freq cfg
\tregmap_update_bits(gpu_dvfs_ctx.freq_upd_cfg.regmap_ptr, gpu_dvfs_ctx.freq_upd_cfg.args[0], gpu_dvfs_ctx.freq_upd_cfg.args[1], 1);

\t//init freq
\tregmap_update_bits(gpu_dvfs_ctx.dvfs_index_cfg.regmap_ptr, gpu_dvfs_ctx.dvfs_index_cfg.args[0], gpu_dvfs_ctx.dvfs_index_cfg.args[1], gpu_dvfs_ctx.freq_list[gpu_dvfs_ctx.cur_index].dvfs_index);""",
        """\t/* X6525_TIER2_GPU_OC: map >850 MHz HW slots (<8) to GPLL mux/divs + Gear 3 (850 mV) */
\tif (gpu_oc_enabled) {
\t\tu32 map4 = 0;
\t\tbool have_map4 = !regmap_read(gpu_dvfs_ctx.gpu_dvfs_apb_base_ptr,
\t\t\t\t\t      REG_GPU_DVFS_APB_RF_GPU_CORE_INDEX4_MAP,
\t\t\t\t\t      &map4) && map4;

\t\tfor (i = 0; i < gpu_dvfs_ctx.freq_list_len && i < 8; i++) {
\t\t\tif (gpu_dvfs_ctx.freq_list[i].freq > 850000) {
\t\t\t\tu32 reg = REG_GPU_DVFS_APB_RF_GPU_CORE_INDEX0_MAP + 4 * i;

\t\t\t\tif (have_map4 && i >= 5) {
\t\t\t\t\tregmap_write(gpu_dvfs_ctx.gpu_dvfs_apb_base_ptr,
\t\t\t\t\t\t     reg,
\t\t\t\t\t\t     (map4 & ~MASK_GPU_DVFS_APB_RF_GPU_CORE_VOL_INDEX4) |
\t\t\t\t\t\t     (3U << 14));
\t\t\t\t} else {
\t\t\t\t\tregmap_update_bits(gpu_dvfs_ctx.gpu_dvfs_apb_base_ptr,
\t\t\t\t\t\t\t   reg,
\t\t\t\t\t\t\t   MASK_GPU_DVFS_APB_RF_GPU_CORE_VOL_INDEX0,
\t\t\t\t\t\t\t   3U << 14);
\t\t\t\t}
\t\t\t}
\t\t}
\t}

\t//update freq cfg
\tregmap_update_bits(gpu_dvfs_ctx.freq_upd_cfg.regmap_ptr, gpu_dvfs_ctx.freq_upd_cfg.args[0], gpu_dvfs_ctx.freq_upd_cfg.args[1], 1);

\t/* X6525_TIER2_GPU_OC: clamp cur_index + refresh GPLL HW rate glitch-free before restore */
\tif (gpu_oc_enabled && gpu_dvfs_ctx.gpu_clk_num > 4) {
\t\tint clamped = mali_clamp_opp_index(gpu_dvfs_ctx.cur_index,
\t\t\t\t\t\t   mali_get_effective_max_khz());

\t\tif (clamped != gpu_dvfs_ctx.cur_index) {
\t\t\tgpu_dvfs_ctx.cur_index = clamped;
\t\t\tgpu_dvfs_ctx.freq_cur = &gpu_dvfs_ctx.freq_list[clamped];
\t\t\tgpu_dvfs_ctx.cur_voltage = gpu_dvfs_ctx.freq_cur->volt;
\t\t}
\t\tmali_sync_gpll_rate_khz();
\t\tif (gpu_dvfs_ctx.freq_cur &&
\t\t    gpu_dvfs_ctx.freq_cur->clk_src == gpu_dvfs_ctx.gpu_clk_src[4] &&
\t\t    (u32)gpu_dvfs_ctx.freq_cur->freq != gpu_gpll_rate_khz) {
\t\t\tint park_slot = 0, gpll_ret;

\t\t\tgpll_ret = mali_park_and_set_gpll((u32)gpu_dvfs_ctx.freq_cur->freq, &park_slot);
\t\t\tif (gpll_ret) {
\t\t\t\tpr_err("mali: gpll retune(%d kHz) failed: %d, falling back to %d kHz\\n",
\t\t\t\t       gpu_dvfs_ctx.freq_cur->freq, gpll_ret,
\t\t\t\t       gpu_dvfs_ctx.freq_list[park_slot].freq);
\t\t\t\tgpu_dvfs_ctx.cur_index = park_slot;
\t\t\t\tgpu_dvfs_ctx.freq_cur = &gpu_dvfs_ctx.freq_list[park_slot];
\t\t\t\tgpu_dvfs_ctx.cur_voltage = gpu_dvfs_ctx.freq_cur->volt;
\t\t\t}
\t\t}
\t}

\t//init freq
\tregmap_update_bits(gpu_dvfs_ctx.dvfs_index_cfg.regmap_ptr, gpu_dvfs_ctx.dvfs_index_cfg.args[0], gpu_dvfs_ctx.dvfs_index_cfg.args[1], gpu_dvfs_ctx.freq_list[gpu_dvfs_ctx.cur_index].dvfs_index);""",
    ),
    (
        "mali_platform_init/term PulseCore GPU OC callback",
        """\t//clock on
\tmali_clock_on();

\treturn 0;
}

static void mali_platform_term(struct kbase_device *kbdev)
{
\tdown(gpu_dvfs_ctx.sem);""",
        """\t//clock on
\tmali_clock_on();

#ifdef CONFIG_PULSECORE
\tpulsecore_register_gpu_oc_cap_cb(mali_pc_gpu_oc_set,
\t\t\t\t\t mali_pc_gpu_oc_get,
\t\t\t\t\t mali_pc_gpu_oc_fb,
\t\t\t\t\t kbdev);
#endif

\treturn 0;
}

static void mali_platform_term(struct kbase_device *kbdev)
{
#ifdef CONFIG_PULSECORE
\tpulsecore_unregister_gpu_oc_cap_cb(kbdev);
#endif
\tdown(gpu_dvfs_ctx.sem);""",
    ),
    (
        "kbase_platform_set_freq_volt cap clamp + glitch-free GPLL switch",
        """\tif (0 <= index)
\t{
\t\tdown(gpu_dvfs_ctx.sem);

\t\t//set frequency
\t\tif (gpu_dvfs_ctx.gpu_power_on && gpu_dvfs_ctx.gpu_clock_on)
\t\t{
\t\t\t//set dvfs index, 0: 384M 1:512M 2:614.4M 3:768M 4:800M
\t\t\tregmap_update_bits(gpu_dvfs_ctx.dvfs_index_cfg.regmap_ptr, gpu_dvfs_ctx.dvfs_index_cfg.args[0], gpu_dvfs_ctx.dvfs_index_cfg.args[1], gpu_dvfs_ctx.freq_list[index].dvfs_index);
\t\t}
\t\tgpu_dvfs_ctx.cur_index = index;
\t\tgpu_dvfs_ctx.freq_cur = &gpu_dvfs_ctx.freq_list[index];
\t\t//trace_clock_set_rate(VENDOR_FTRACE_MODULE_NAME, gpu_dvfs_ctx.freq_cur->freq, raw_smp_processor_id());
\t\tup(gpu_dvfs_ctx.sem);
\t}

\treturn 0;""",
        """\tif (0 <= index)
\t{
\t\tstruct gpu_freq_info *target;
\t\tint ret = 0;

\t\tdown(gpu_dvfs_ctx.sem);
\t\tif (gpu_oc_enabled)
\t\t\tindex = mali_clamp_opp_index(index, mali_get_effective_max_khz());
\t\ttarget = &gpu_dvfs_ctx.freq_list[index];

\t\t//set frequency
\t\tif (gpu_dvfs_ctx.gpu_power_on && gpu_dvfs_ctx.gpu_clock_on)
\t\t{
\t\t\t/* X6525_TIER2_GPU_OC: glitch-free twpll-768m park + HW DVFS poll before GPLL retune */
\t\t\tif (gpu_oc_enabled && gpu_dvfs_ctx.gpu_clk_num > 4 &&
\t\t\t    target->clk_src == gpu_dvfs_ctx.gpu_clk_src[4] &&
\t\t\t    (u32)target->freq != gpu_gpll_rate_khz) {
\t\t\t\tint park_slot = 0;

\t\t\t\tret = mali_park_and_set_gpll((u32)target->freq, &park_slot);
\t\t\t\tif (ret == -ETIMEDOUT) {
\t\t\t\t\tif (gpu_dvfs_ctx.freq_cur)
\t\t\t\t\t\tregmap_update_bits(gpu_dvfs_ctx.dvfs_index_cfg.regmap_ptr,
\t\t\t\t\t\t\t\t   gpu_dvfs_ctx.dvfs_index_cfg.args[0],
\t\t\t\t\t\t\t\t   gpu_dvfs_ctx.dvfs_index_cfg.args[1],
\t\t\t\t\t\t\t\t   gpu_dvfs_ctx.freq_cur->dvfs_index);
\t\t\t\t\tpr_err("mali: gpll retune(%d kHz) timed out (%d), keeping %d kHz\\n",
\t\t\t\t\t       target->freq, ret,
\t\t\t\t\t       gpu_dvfs_ctx.freq_cur ? gpu_dvfs_ctx.freq_cur->freq : 0);
\t\t\t\t\tup(gpu_dvfs_ctx.sem);
\t\t\t\t\treturn ret;
\t\t\t\t} else if (ret) {
\t\t\t\t\tpr_err("mali: gpll retune(%d kHz) failed: %d, staying at %d kHz\\n",
\t\t\t\t\t       target->freq, ret,
\t\t\t\t\t       gpu_dvfs_ctx.freq_list[park_slot].freq);
\t\t\t\t\tgpu_dvfs_ctx.cur_index = park_slot;
\t\t\t\t\tgpu_dvfs_ctx.freq_cur = &gpu_dvfs_ctx.freq_list[park_slot];
\t\t\t\t\tgpu_dvfs_ctx.cur_voltage = gpu_dvfs_ctx.freq_cur->volt;
\t\t\t\t\tup(gpu_dvfs_ctx.sem);
\t\t\t\t\treturn ret;
\t\t\t\t}
\t\t\t}
\t\t\t//set dvfs index, 0: 384M 1:512M 2:614.4M 3:768M 4:850M 5:900M
\t\t\tregmap_update_bits(gpu_dvfs_ctx.dvfs_index_cfg.regmap_ptr, gpu_dvfs_ctx.dvfs_index_cfg.args[0], gpu_dvfs_ctx.dvfs_index_cfg.args[1], target->dvfs_index);
\t\t}
\t\tgpu_dvfs_ctx.cur_index = index;
\t\tgpu_dvfs_ctx.freq_cur = target;
\t\tgpu_dvfs_ctx.cur_voltage = target->volt;
\t\t//trace_clock_set_rate(VENDOR_FTRACE_MODULE_NAME, gpu_dvfs_ctx.freq_cur->freq, raw_smp_processor_id());
\t\tup(gpu_dvfs_ctx.sem);
\t\treturn ret;
\t}

\treturn 0;""",
    ),
    (
        "kbase_platform_modify_target_freq sync devfreq cur_freq with effective OC cap",
        """\tif (1 == modify_flag)
\t{
\t\tpr_debug("GPU_DVFS %s gpu_boost_level:%d gpu_boost_level2:%d min_freq=%dMHz max_freq=%dMHz target_freq=%ldMHz \\n",
\t\t\t__func__, gpu_boost_level, gpu_boost_level2, freq_min->freq / FREQ_KHZ, freq_max->freq / FREQ_KHZ, *target_freq / (FREQ_KHZ * FREQ_KHZ));
\t}""",
        """\tif (1 == modify_flag)
\t{
\t\tpr_debug("GPU_DVFS %s gpu_boost_level:%d gpu_boost_level2:%d min_freq=%dMHz max_freq=%dMHz target_freq=%ldMHz \\n",
\t\t\t__func__, gpu_boost_level, gpu_boost_level2, freq_min->freq / FREQ_KHZ, freq_max->freq / FREQ_KHZ, *target_freq / (FREQ_KHZ * FREQ_KHZ));
\t}

\tif (gpu_oc_enabled) {
\t\tunsigned long eff_max_hz = (unsigned long)mali_get_effective_max_khz() * FREQ_KHZ;

\t\tif (*target_freq > eff_max_hz)
\t\t\t*target_freq = eff_max_hz;
\t}""",
    ),
]

for label, old, new in hunks:
    cnt = s.count(old)
    if cnt != 1:
        raise SystemExit(f"ERROR: {marker} hunk '{label}' matched {cnt} times (expected 1) in {p}")
    s = s.replace(old, new, 1)

open(p, "w").write(s)
print(f"[OK] Applied {marker} v2 (900 MHz @ 850 mV Gear 3 + cap/thermal/3-strike fallback + PulseCore CB) to {p}")
PYEOF
fi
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
  echo "[WARN] Mali build failed (last 30 lines):"
  tail -n 30 "$MALI_LOG"
  FAILED_OPT+=("kernel5.15/gpu/natt/mali")
fi

for m in "${OPTIONAL_EXT_MODULES[@]}"; do
  build_ext_mod "$m" 0
done

# Pass 2: retry any optional modules that failed due to cross-module KBUILD_EXTRA_SYMBOLS ordering
if [ "${#FAILED_OPT[@]}" -gt 0 ]; then
  echo "=== [4b/6] Pass-2 retry for ${#FAILED_OPT[@]} optional module(s) with full KBUILD_EXTRA_SYMBOLS ==="
  RETRY_LIST=("${FAILED_OPT[@]}")
  FAILED_OPT=()
  for m in "${RETRY_LIST[@]}"; do
    if [[ "$m" == *"(missing dir)"* ]] || [[ "$m" == "kernel5.15/gpu/natt/mali" ]]; then
      FAILED_OPT+=("$m")
      continue
    fi
    build_ext_mod "$m" 0
  done
fi

echo "=== [5/6] Packaging DTB/DTBO images (stock slot B header parity) & verified module partitions ==="
BASE_DTB="$DIST_DIR/dtb/ums9230-base.dtb"
DTBO_FILE="$DIST_DIR/dtbo/ums9230-x6525-overlay.dtbo"
DTBO_X6528="$DIST_DIR/dtbo/ums9230-x6528-overlay.dtbo"
DTBO_X6528B="$DIST_DIR/dtbo/ums9230-x6528b-overlay.dtbo"
DTBO_M5A="$DIST_DIR/dtbo/ums9230-m5a-overlay.dtbo"
if [ -f "$MKDTBOIMG" ]; then
  # Stock vendor_boot wraps base DTB in a 1-entry mkdtboimg table (magic=0xd7b7ab1e, id=0, rev=0, page_size=2048)
  python3 "$MKDTBOIMG" create "$DIST_DIR/dtb/dtb-vendor_boot.img" \
    --page_size=2048 \
    "$BASE_DTB" --id=0x0 --rev=0x0
  # Single-entry X6525 DTBO with stock board_id=0x00001900
  python3 "$MKDTBOIMG" create "$DIST_DIR/dtbo/dtbo-single.img" \
    --page_size=2048 \
    "$DTBO_FILE" --id=0x00001900 --rev=0x0
  # Universal 21-entry multi-device DTBO table (X6525 + X6528 + X6528B + FreeYond M5A):
  # Unisoc LK matches sprd,sc-id (X6525/X6528/X6528B) or sprd,board_id=0x1100 (M5A):
  #   entry[1,19]=X6528, entry[2,18]=X6528B, entry[13,17]=M5A (0x1100), others=X6525 (0x1900)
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

# Collect all built .ko files flat into dist/modules/all and cleanly strip debug sections
rm -f "$DIST_DIR/modules/all"/*.ko "$DIST_DIR/modules/vendor_boot"/* "$DIST_DIR/modules/vendor_dlkm"/*
find "$STAGING_DIR/lib/modules/$KREL" -name '*.ko' -exec cp -f {} "$DIST_DIR/modules/all/" \;
find "$MODULES_DIR" -name '*.ko' -exec cp -f {} "$DIST_DIR/modules/all/" \;
for ko in "$DIST_DIR/modules/all"/*.ko; do
  [ -f "$ko" ] && llvm-strip --strip-debug "$ko" || true
done

# Drop duplicate in-tree WCN/GNSS modules when external unisoc_* counterparts exist
if [ -f "$DIST_DIR/modules/all/unisoc_wcn_bsp.ko" ]; then
  rm -f "$DIST_DIR/modules/all/wcn_bsp.ko" \
        "$DIST_DIR/modules/all/gnss_common_ctl_all.ko" \
        "$DIST_DIR/modules/all/gnss_dbg.ko" \
        "$DIST_DIR/modules/all/gnss_pmnotify_ctl.ko"
fi

# Drop aggressive Unisoc/Oplus hang-panic debug watchdogs (native_hang_monitor panics
# if any vendor_dlkm insmod takes >2000ms during concurrent apexd eMMC I/O)
rm -f "$DIST_DIR/modules/all/native_hang_monitor.ko" \
      "$DIST_DIR/modules/all/sprd_aphang.ko" \
      "$DIST_DIR/modules/all/shutdown_detect.ko"

# Partition modules into vendor_boot (with automatic transitive dependency closure) and vendor_dlkm,
# topologically sort all modules.load* files, generate depmod metadata with exact stock path prefixes,
# and run a strict self-verification gate before exiting.
export DIST_DIR OUT_DIR KREL
python3 - <<'PYEOF'
import os, shutil, struct, subprocess, collections, sys

dist = os.environ["DIST_DIR"]
out_dir = os.environ["OUT_DIR"]
krel = os.environ["KREL"]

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

# First-stage + recovery seed patterns (exact X6525 stock + 5.15 renamed equivalents)
vb_seeds = [
    "sysdump", "unisoc-sched", "unisoc_mm_emem", "unisoc_mm_reclaim",
    "sprd_wdt_fiq", "sprd_sip_svc", "sprd_systimer", "sprd_time_sync", "sprd_time_sync_cp",
    "clk-sprd", "ums9230-clk",
    "spi-sprd-adi", "sprd-pmic-spi", "sprd-sc27xx-spi", "rtc-sc27xx",
    "sc2730-regulator", "sprd_soc_id", "rpmb", "sprd_hwspinlock",
    "nvmem-sc27xx-efuse", "nvmem_sprd_cache_efuse", "nvmem_sprd_efuse",
    "i2c-sprd", "i2c-sprd-hw", "i2c-sprd-hw-v2",
    "sprd-cpufreq-v2", "sprd-cpufreq-public", "sprd_7sreset", "sprd_uid",
    "trusty", "trusty-pm", "trusty-log", "trusty-irq", "trusty-ipc", "trusty-virtio", "sprd_shm",
    "gpio-eic-sprd", "gpio-sprd", "gpio-pmic-eic-sprd",
    "mmc_hsq", "mmc_swcq", "sdhci-sprd", "ufs_sprd",
    "sprd_pmic_syscon", "sprd_pmic_wdt", "sprd_pdbg", "sprd_power_manager",
    "unisoc-mailbox", "sprd-sipc-virt-bus", "sipc-core", "spipe", "spool", "sipx", "seth",
    "sprd_modem_loader", "usb_f_vser", "sprd_iq", "slog_bridge", "sbuf_bridge", "sblock_bridge",
    "pinctrl-sprd", "pinctrl-sprd-qogirl6", "spi-sprd", "pwm-sprd",
    "sc27xx_adc", "sc27xx-poweroff", "sc27xx-vibra",
    "extcon-usb-gpio", "sprd_usbpinmux", "sprd-bc1p2", "phy-sprd-commonphy", "phy-sprd-qogirl6",
    "sprd_tcpm", "sc27xx_typec", "sc27xx_pd", "musb_hdrc", "musb_sprd",
    "sprd-dma", "unisoc-iommu", "ion_ipc_trusty", "sprd-dmabuf", "cma_heap", "system_heap",
    "apsys-dvfs", "sprd-gsp", "sprd-drm",
    "omnivision_tcm-modules", "novatek_nt36528_spi_ts", "focaltech_touch-modules", "chipone_icnl9916",
    "sprd_battery_info", "sc27xx_fuel_gauge", "aw32257_charger", "sc76930_charger",
    "bq2560x-charger", "eta6937-charger", "sc27xx_fast_charger", "sprd-charger-manager",
    "zsmalloc", "zram",
]

# Resolve seed filenames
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

vb_load = topo_sort(vb_set, preloaded=set(), pref_order=seed_order)
vd_load = topo_sort(vd_set, preloaded=vb_set)

# Offline charger & cali load subsets for vendor_dlkm (strictly closed & topo-sorted)
def closed_subset(seeds, pool):
    s = {name_to_file[p.replace("-", "_")] for p in seeds if name_to_file.get(p.replace("-", "_")) in pool}
    ch = True
    while ch:
        ch = False
        for m in list(s):
            for dep in mod_deps[m]:
                df = name_to_file.get(dep.replace("-", "_"))
                if df in pool and df not in s:
                    s.add(df); ch = True
    return topo_sort(s, preloaded=vb_set)

charger_load = closed_subset([
    "leds-sc27xx-bltc", "ledtrig-pattern", "sc27xx_tsensor_thermal",
    "sprd_thermal", "sprd_thermal_ctl", "thermal-generic-adc",
    "sprd_cpu_cooling", "sprd_map", "trusty-tui",
    "bq2560x-charger", "eta6937-charger", "sc27xx_fast_charger"
], vd_set)

cali_load = closed_subset([
    "leds-sc27xx-bltc", "sc27xx_tsensor_thermal", "sprd_thermal",
    "unisoc_wcn_bsp", "sprd_wlan_combo", "sprdbt_tty", "sprd_fm",
    "unisoc_gnss_common_ctl_all", "sprd_audio_usb_offload"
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

# Stock init.insmod.cfg used by /vendor/bin/init.insmod.sh
with open(f"{vd_dir}/init.insmod.cfg", "w") as fp:
    fp.write("modprobe|*\nsetprop|vendor.all.modules.ready\n")

# Generate modules.dep directly from verified modinfo graph with exact stock prefixes:
#   vendor_boot -> /lib/modules/<name>.ko:
#   vendor_dlkm -> /vendor/lib/modules/<name>.ko:
# and run depmod for modules.alias / modules.softdep.
def write_depmod_meta(target_dir, prefix, pool, preloaded=set()):
    # Compute full transitive deps inside pool in reverse-topo order (standard depmod format)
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
# STRICT CI SELF-VERIFICATION GATE (FAIL-FAST ON ANY BUG!)
# ==========================================================
print("=== Running CI Binary & Dependency Self-Verification Gate ===")

# 1. Kernel ARM64 magic
img_hdr = open(f"{dist}/boot/Image", "rb").read(64)
magic = struct.unpack("<I", img_hdr[56:60])[0]
assert magic == 0x644d5241, f"Bad Image magic 0x{magic:08x}"

# 2. DTB & DTBO table headers + 100% overlay __fixups__ check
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

base_syms = parse_fdt_node(open(f"{dist}/dtb/ums9230-base.dtb", "rb").read(), "__symbols__")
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
    if "m5a" in ovl_name:
        assert b"sprd,ums9230-1h10" in ovl_raw, f"Raw {ovl_name} missing sprd,ums9230-1h10!"
        assert b"ums9230 1h10 1000" in ovl_raw, f"Raw {ovl_name} missing sprd,sc-id 'ums9230 1h10 1000'!"
    if shutil.which("fdtoverlay"):
        merged_dtb = f"{out_dir}/merged_{ovl_name}.dtb"
        subprocess.run(["fdtoverlay", "-i", f"{dist}/dtb/ums9230-base.dtb", "-o", merged_dtb, ovl_path], check=True)
        mb = open(merged_dtb, "rb").read()
        assert exp_hw in mb, f"Merged {ovl_name} missing {exp_hw!r}!"
        if "x652" in ovl_name:
            assert b"tkv-mem@b7200000" in mb, f"Merged {ovl_name} missing tkv-mem@b7200000!"
        if "x6528" in ovl_name or "m5a" in ovl_name:
            assert b"widevine@df400000" in mb, f"Merged {ovl_name} missing widevine@df400000!"
            assert b"widevine@e4c00000" not in mb, f"Merged {ovl_name} still has overlapping widevine@e4c00000!"
        if "m5a" in ovl_name:
            for m5a_tok in (b"lcd_icnl9916_hlt_mipi_hd_90", b"chipone_tddi", b"chipone,fingerprint", b"ti,bq2560x_chg"):
                assert m5a_tok in mb, f"Merged {ovl_name} missing {m5a_tok!r}!"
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

# 3. Verify 0 duplicate WCN/GNSS modules
assert not os.path.exists(f"{all_dir}/wcn_bsp.ko"), "Duplicate wcn_bsp.ko still present!"

# 4. Verify critical boot modules are in vendor_boot and vendor_dlkm parity modules exist
for req in ("sprd-pmic-spi.ko", "sc2730-regulator.ko", "sdhci-sprd.ko", "ufs_sprd.ko", "aw32257_charger.ko", "sc76930_charger.ko", "bq2560x-charger.ko", "eta6937-charger.ko", "sc27xx_fast_charger.ko", "sysdump.ko", "sprd_usbpinmux.ko", "extcon-usb-gpio.ko", "sprd_power_manager.ko", "sprd-drm.ko", "unisoc_mm_reclaim.ko", "musb_sprd.ko", "omnivision_tcm-modules.ko", "novatek_nt36528_spi_ts.ko", "focaltech_touch-modules.ko", "chipone_icnl9916.ko"):
    assert req in vb_set, f"CRITICAL: {req} missing from vendor_boot!"
for req in ("goodix_fp.ko", "silead_fp.ko", "mali_kbase.ko", "vpu.ko", "sprd_camera.ko", "flash_ic_ocp81375.ko", "flash_ic_aw36515.ko", "snd-soc-sipa.ko", "snd-soc-sprd-card.ko", "snd-soc-sprd-vbc-v4.ko", "snd-soc-sprd-codec-sc2730.ko", "nfc_i2c.ko", "chipone_fp.ko"):
    assert req in vd_set, f"CRITICAL: {req} missing from vendor_dlkm!"
hdst_ko = open(f"{vd_dir}/snd-soc-sprd-codec-sc2730.ko", "rb").read()
assert b"no mdet -> 3pole fallback" in hdst_ko, \
    "CRITICAL: snd-soc-sprd-codec-sc2730.ko missing 3.5mm headset 3pole fallback patch!"
assert b"registered extcon jack device" in hdst_ko, \
    "CRITICAL: snd-soc-sprd-codec-sc2730.ko missing extcon jack device patch!"

# 5. Verify topological order on all 5 load files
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

# 6. Verify modules.dep prefixes and completeness
vb_dep_lines = [l for l in open(f"{vb_dir}/modules.dep") if l.strip()]
vd_dep_lines = [l for l in open(f"{vd_dir}/modules.dep") if l.strip()]
assert len(vb_dep_lines) == len(vb_set), f"vendor_boot modules.dep count mismatch: {len(vb_dep_lines)} != {len(vb_set)}"
assert len(vd_dep_lines) == len(vd_set), f"vendor_dlkm modules.dep count mismatch: {len(vd_dep_lines)} != {len(vd_set)}"
for l in vb_dep_lines:
    assert l.startswith("/lib/modules/"), f"Bad vendor_boot dep prefix: {l}"
for l in vd_dep_lines:
    assert l.startswith("/vendor/lib/modules/"), f"Bad vendor_dlkm dep prefix: {l}"

print(f"PASS! All verification checks succeeded: {len(all_mods)} modules (vendor_boot={len(vb_set)}, vendor_dlkm={len(vd_set)}), 0 dep/order bugs, {len(ovl_fixups)}/{len(ovl_fixups)} DT fixups OK!")
PYEOF

# Build ready-to-flash EROFS vendor_dlkm.img (matching stock /dev/block/dm-6 EROFS LZ4,
# with root ownership and AOSP SELinux file_contexts so SELinux-enforcing Stock ROMs load modules!)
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
  mkfs.erofs -zlz4hc -T 0 --all-root --file-contexts="$VD_FC" "$DIST_DIR/vendor_dlkm/vendor_dlkm.img" "$VD_IMG_ROOT" \
    || mkfs.erofs -zlz4 -T 0 --all-root --file-contexts="$VD_FC" "$DIST_DIR/vendor_dlkm/vendor_dlkm.img" "$VD_IMG_ROOT"
  python3 -c 'import sys; d=open(sys.argv[1],"rb").read(); assert b"u:object_r:vendor_file:s0" in d, "vendor_dlkm.img missing SELinux label!"' "$DIST_DIR/vendor_dlkm/vendor_dlkm.img"
  VD_SZ=$(stat -c%s "$DIST_DIR/vendor_dlkm/vendor_dlkm.img")
  echo "Built SELinux-labeled EROFS vendor_dlkm.img: $VD_SZ bytes (M5A cap = 7290880 bytes; X6525/X6528 cap = 9555968 bytes)"
  if [ "$VD_SZ" -gt 7290880 ]; then
    echo "ERROR: vendor_dlkm.img ($VD_SZ bytes) exceeds FreeYond M5A vendor_dlkm partition cap (7290880 bytes)!" >&2
    exit 1
  fi
fi

echo "=== [6/6] Writing build summary ==="
TOTAL_KO="$(ls -1 "$DIST_DIR/modules/all"/*.ko 2>/dev/null | wc -l)"
VB_KO="$(ls -1 "$DIST_DIR/modules/vendor_boot"/*.ko 2>/dev/null | wc -l)"
VD_KO="$(ls -1 "$DIST_DIR/modules/vendor_dlkm"/*.ko 2>/dev/null | wc -l)"
SAMPLE_KO="$(ls -1 "$DIST_DIR/modules/all"/*.ko 2>/dev/null | head -n1 || true)"
VERMAGIC="$( [ -n "$SAMPLE_KO" ] && modinfo -F vermagic "$SAMPLE_KO" 2>/dev/null || echo unknown )"

{
  echo "# Infinix Smart 8 (X6525 / UMS9230) 5.15 GKI Build Summary"
  echo ""
  echo "- **Kernel Release:** \`$KREL\`"
  echo "- **Vermagic:** \`$VERMAGIC\`"
  echo "- **LTO Mode:** \`$LTO_MODE\` (ccache=$USE_CCACHE)"
  echo "- **Total .ko modules:** $TOTAL_KO (vendor_boot: $VB_KO, vendor_dlkm: $VD_KO)"
  echo "- **Built external modules (${#BUILT_EXT[@]}):** ${BUILT_EXT[*]:-none}"
  echo "- **Failed/skipped optional external modules (${#FAILED_OPT[@]}):** ${FAILED_OPT[*]:-none}"
  echo ""
  echo "## Key Artifacts"
  ls -lh "$DIST_DIR/boot" "$DIST_DIR/dtb" "$DIST_DIR/dtbo" "$DIST_DIR/vendor_dlkm"
} | tee "$DIST_DIR/build-summary.txt"

(cd "$DIST_DIR" && sha256sum boot/* dtb/* dtbo/* vendor_dlkm/* 2>/dev/null > SHA256SUMS.txt || sha256sum boot/* dtb/* dtbo/* > SHA256SUMS.txt)
echo "=== DONE ==="
