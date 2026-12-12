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
USE_CCACHE="${USE_CCACHE:-0}"
DTBO_ONLY="${DTBO_ONLY:-0}"
JOBS="${JOBS:-$(nproc)}"

export PATH="$CLANG_DIR/bin:$PATH"
export ARCH=arm64
export SUBARCH=arm64
export LLVM=1
export LLVM_IAS=1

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
)

mkdir -p "$OUT_DIR" "$DIST_DIR"/{boot,dtb,dtbo,vendor_dlkm,modules/all,modules/vendor_boot,modules/vendor_dlkm,logs}

echo "=== [1/6] Configuring kernel (gki_defconfig + sprd_gki_x6525.fragment, LTO=$LTO_MODE, CCACHE=$USE_CCACHE) ==="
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

cp -v "$OUT_DIR/arch/arm64/boot/Image" "$DIST_DIR/boot/"
cp -v "$OUT_DIR/arch/arm64/boot/Image.lz4" "$DIST_DIR/boot/"
cp -v "$OUT_DIR/arch/arm64/boot/Image.gz" "$DIST_DIR/boot/"
cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-base.dtb" "$DIST_DIR/dtb/"
cp -v "$OUT_DIR/arch/arm64/boot/dts/sprd/ums9230-x6525-overlay.dtbo" "$DIST_DIR/dtbo/"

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

# 4b) Adapt omnivision_tcm for X6525 TD4160 panels + stock hdl_firmware_00/01.img + 16-bit 8x subpixel coords + hwinfo stub
OVT_DIR="$MODULES_DIR/kernel5.15/touchscreen/odm/omnivision_tcm"
if [ -d "$OVT_DIR" ] && [ ! -f "$OVT_DIR/x6525_hwinfo_stub.c" ]; then
  # Stock X6525 /tran_touch: supplier-0 = TXD (hdl_firmware_00.img), supplier-1 = HX (hdl_firmware_01.img)
  sed -i 's/"lcd_td4160_cw_old_mipi_hd"/"lcd_td4160_txd_mipi_hdp_x6525"/g' "$OVT_DIR/omnivision_tcm_core.c"
  sed -i 's/"lcd_td4160_cw_new_mipi_hd"/"lcd_td4160_hx_mipi_hdp_x6525"/g' "$OVT_DIR/omnivision_tcm_core.c"
  sed -i 's/"hdl_firmware_0.img"/"hdl_firmware_00.img"/g' "$OVT_DIR/omnivision_tcm_zeroflash.c"
  sed -i 's/"hdl_firmware_1.img"/"hdl_firmware_01.img"/g' "$OVT_DIR/omnivision_tcm_zeroflash.c"
  sed -i 's/msleep(10000);/msleep(2000);/g' "$OVT_DIR/omnivision_tcm_zeroflash.c"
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

# 4c) Adapt silead_fp for X6525 (vddldo1 regulator power, non-fatal pinctrl, strip hardware_info)
SILEAD_DIR="$MODULES_DIR/kernel5.15/input/fingerprint/silead"
if [ -d "$SILEAD_DIR" ]; then
  sed -i '/get_hardware_info_data(/d' "$SILEAD_DIR/silead_fp.c" || true
  python3 - "$SILEAD_DIR/silead_fp.h" "$SILEAD_DIR/silead_fp_sprd.c" <<'PYEOF'
import sys
p_h, p_sprd = sys.argv[1], sys.argv[2]

sh = open(p_h, "r").read()
if "//#define BSP_SIL_POWER_SUPPLY_REGULATOR" in sh:
    sh = sh.replace("//#define BSP_SIL_POWER_SUPPLY_REGULATOR", "#define BSP_SIL_POWER_SUPPLY_REGULATOR", 1)
    sh = sh.replace("#define BSP_SIL_POWER_SUPPLY_GPIO", "//#define BSP_SIL_POWER_SUPPLY_GPIO", 1)
    open(p_h, "w").write(sh)
    print("Patched silead_fp.h: enabled BSP_SIL_POWER_SUPPLY_REGULATOR")

sc = open(p_sprd, "r").read()
if "x6525: regulator IS_ERR guards" not in sc:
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
    open(p_sprd, "w").write(sc)
    print("Patched silead_fp_sprd.c: regulator IS_ERR guards + non-fatal pinctrl")
PYEOF
fi

CAM_SENSOR_DIR="$MODULES_DIR/common/camera/sensor"
if [ -d "$CAM_SENSOR_DIR" ]; then
  sed -i 's|../../../../kernel5.15/kernel5.15/include/linux/hardware_info.h|linux/hardware_info.h|g' "$CAM_SENSOR_DIR/sprd_sensor_core.c" || true
  sed -i '/get_hardware_info_data(/d' "$CAM_SENSOR_DIR/sprd_sensor_core.c" || true
fi

# 4d) Fix missing sound/usb header path for usb_offload
USB_OFFLOAD_DIR="$MODULES_DIR/kernel5.15/audio/sprd_audio/usb_offload"
if [ -d "$USB_OFFLOAD_DIR" ] && ! grep -q 'sound/usb' "$USB_OFFLOAD_DIR/Kbuild"; then
  sed -i '1i ccflags-y += -I$(srctree)/sound/usb' "$USB_OFFLOAD_DIR/Kbuild"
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
)

OPTIONAL_EXT_MODULES=(
  "kernel5.15/touchscreen/odm/omnivision_tcm"
  "kernel5.15/input/fingerprint/silead"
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
  "common/camera/flash/ocp81375"
  "common/camera/sensor"
  "common/camera/cam_sys"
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
  local cmd=(
    make "${MAKE_FLAGS[@]}"
    -j"$JOBS"
    "M=$mod_path"
    "KBUILD_EXTRA_SYMBOLS=$EXTRA_SYMVERS"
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
if [ -f "$MKDTBOIMG" ]; then
  # Stock vendor_boot_b wraps base DTB in a 1-entry mkdtboimg table (magic=0xd7b7ab1e, id=0, rev=0, page_size=2048)
  python3 "$MKDTBOIMG" create "$DIST_DIR/dtb/dtb-vendor_boot.img" \
    --page_size=2048 \
    "$BASE_DTB" --id=0x0 --rev=0x0
  # Single-entry X6525 DTBO with stock board_id=0x00001900
  python3 "$MKDTBOIMG" create "$DIST_DIR/dtbo/dtbo-single.img" \
    --page_size=2048 \
    "$DTBO_FILE" --id=0x00001900 --rev=0x0
  # Multi-slot DTBO (21 entries: indices 0..20) matching stock dtbo_b.img entry[18] (id=0x1900, rev=0, custom=0)
  MULTI_ARGS=()
  for idx in $(seq 0 20); do
    MULTI_ARGS+=("$DTBO_FILE" "--id=0x00001900" "--rev=0x0")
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
    "mmc_hsq", "mmc_swcq", "sdhci-sprd",
    "sprd_pmic_syscon", "sprd_pmic_wdt", "sprd_pdbg", "sprd_power_manager",
    "unisoc-mailbox", "sprd-sipc-virt-bus", "sipc-core", "spipe", "spool", "sipx", "seth",
    "sprd_modem_loader", "usb_f_vser", "sprd_iq", "slog_bridge", "sbuf_bridge", "sblock_bridge",
    "pinctrl-sprd", "pinctrl-sprd-qogirl6", "spi-sprd", "pwm-sprd",
    "sc27xx_adc", "sc27xx-poweroff", "sc27xx-vibra",
    "extcon-usb-gpio", "sprd_usbpinmux", "sprd-bc1p2", "phy-sprd-commonphy", "phy-sprd-qogirl6",
    "sprd_tcpm", "sc27xx_typec", "sc27xx_pd", "musb_hdrc", "musb_sprd",
    "sprd-dma", "unisoc-iommu", "ion_ipc_trusty", "sprd-dmabuf", "cma_heap", "system_heap",
    "apsys-dvfs", "sprd-gsp", "sprd-drm",
    "omnivision_tcm-modules",
    "sprd_battery_info", "sc27xx_fuel_gauge", "aw32257_charger", "sprd-charger-manager",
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
    "sprd_cpu_cooling", "sprd_map", "trusty-tui"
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
ovl_fixups = parse_fdt_node(open(f"{dist}/dtbo/ums9230-x6525-overlay.dtbo", "rb").read(), "__fixups__")
missing_fx = sorted(set(ovl_fixups) - set(base_syms))
assert not missing_fx, f"Overlay __fixups__ missing in base DTB: {missing_fx}"

# Real libfdt fdtoverlay merge verification (proves LK libfdt can merge cleanly!)
if shutil.which("fdtoverlay"):
    merged_dtb = f"{out_dir}/merged_verify.dtb"
    subprocess.run(["fdtoverlay", "-i", f"{dist}/dtb/ums9230-base.dtb", "-o", merged_dtb, f"{dist}/dtbo/ums9230-x6525-overlay.dtbo"], check=True)
    mb = open(merged_dtb, "rb").read()
    assert b"androidboot.hardware=X6525" in mb, "Merged DTB missing androidboot.hardware=X6525!"
    assert b"tkv-mem@b7200000" in mb, "Merged DTB missing tkv-mem@b7200000!"
    print("  fdtoverlay merge test: PASS (androidboot.hardware=X6525 & tkv-mem@b7200000 verified)")

# Check wrapped vendor_boot DTB & 21-entry DTBO table
for path, exp_cnt, exp_id in [
    (f"{dist}/dtb/dtb-vendor_boot.img", 1, 0x0),
    (f"{dist}/dtbo/dtbo-x6525-multi.img", 21, 0x00001900),
]:
    if os.path.exists(path):
        b = open(path, "rb").read()
        m, tsz, hsz, esz, ecnt, eoff, pgsz, ver = struct.unpack(">8I", b[:32])
        assert m == 0xd7b7ab1e and ecnt == exp_cnt and pgsz == 2048 and ver == 0, f"Bad DT table {path}"
        idx = 18 if ecnt > 18 else 0
        _, fo, eid, erev, c0, c1, c2, c3 = struct.unpack(">8I", b[eoff+idx*esz:eoff+idx*esz+32])
        assert eid == exp_id and erev == 0 and (c0, c1, c2, c3) == (0, 0, 0, 0), f"Bad entry[{idx}] in {path}"
        assert struct.unpack(">I", b[fo:fo+4])[0] == 0xd00dfeed, f"Bad FDT magic in {path}"

# 3. Verify 0 duplicate WCN/GNSS modules
assert not os.path.exists(f"{all_dir}/wcn_bsp.ko"), "Duplicate wcn_bsp.ko still present!"

# 4. Verify critical boot modules are in vendor_boot
for req in ("sprd-pmic-spi.ko", "sc2730-regulator.ko", "sdhci-sprd.ko", "sysdump.ko", "sprd_usbpinmux.ko", "extcon-usb-gpio.ko", "sprd_power_manager.ko", "sprd-drm.ko", "unisoc_mm_reclaim.ko", "musb_sprd.ko"):
    assert req in vb_set, f"CRITICAL: {req} missing from vendor_boot!"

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

# Build ready-to-flash EROFS vendor_dlkm.img (matching stock /dev/block/dm-6 EROFS LZ4)
if command -v mkfs.erofs >/dev/null 2>&1; then
  VD_IMG_ROOT="$OUT_DIR/vendor_dlkm_root"
  rm -rf "$VD_IMG_ROOT"
  mkdir -p "$VD_IMG_ROOT/lib/modules"
  cp -a "$DIST_DIR/modules/vendor_dlkm/." "$VD_IMG_ROOT/lib/modules/"
  mkfs.erofs -zlz4hc -T 0 "$DIST_DIR/vendor_dlkm/vendor_dlkm.img" "$VD_IMG_ROOT" \
    || mkfs.erofs -zlz4 -T 0 "$DIST_DIR/vendor_dlkm/vendor_dlkm.img" "$VD_IMG_ROOT"
  VD_SZ=$(stat -c%s "$DIST_DIR/vendor_dlkm/vendor_dlkm.img")
  echo "Built EROFS vendor_dlkm.img: $VD_SZ bytes (stock vendor_dlkm_b partition = 9555968 bytes)"
  if [ "$VD_SZ" -gt 9555968 ]; then
    echo "WARNING: vendor_dlkm.img ($VD_SZ) exceeds stock vendor_dlkm_b size (9555968)!"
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
