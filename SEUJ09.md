# Seuj09 — bootable HULK / UMS9230 5.15 GKI

**Repo:** https://github.com/Seuj09/android_kernel_ums9230_5.15  
**Base upstream:** `realme-kernel-opensource/android_kernel_realme_ums9230` @ `realme/ums9230_v_15.0`  
**Base SHA:** `b5a613ab9f46756d5e475fbdb0a01e4f29018f3e` (5.15.178 / RMX3830 export)  
**Working branch:** `main` (base + these notes @ tip beyond base)

**Scope:** bootable-only stock A15 HULK GKI. No KernelSU/KSUN, no baseband-guard/BBG.

## Companion (modules + DT)

- Upstream: https://github.com/realme-kernel-opensource/android_kernel_modules_and_devicetree_realme_ums9230
- Seuj09 mirror: https://github.com/Seuj09/android_kernel_modules_and_devicetree_realme_ums9230 (`main` @ `090fbf46e0061bdff8ac5bc0a805f95c1f2111a0`)
- Layout expected by build.config: companion checked out beside this tree as `../modules` (paths like `../modules/kernel5.15/...`).
- Board DT for HULK is in **this** common kernel: `arch/arm64/boot/dts/sprd/ums9230-hulk-overlay.dts` (base `ums9230-base.dts`).

## Gate A — stock HULK Image + DTBO

### Verified in-tree paths

- Fragments: `arch/arm64/configs/gki_defconfig`, `sprd_gki.fragment`, `sprd_gki_sharkl6.fragment`
- Official UMS9230 GKI build.config (Realme/Unisoc):
  - `build.config/build.config.gki.aarch64.ums9230_user`
  - Merges **`gki_defconfig` ⊕ `sprd_gki_sharkl6.fragment`** only (sharkl6 is the SoC fragment; `sprd_gki.fragment` also exists if you want an explicit triple merge).
- DT (when `BSP_BUILD_DT_OVERLAY=y`, `BSP_BUILD_ANDROID_OS=y`, `BSP_BUILD_FAMILY=qogirl6`):
  - `ums9230-base.dtb` + **`ums9230-hulk-overlay.dtbo`** (fallback `ums9230-hulkM-overlay.dtbo`)
  - Do **not** use latte overlays for FreeYond M5A / HULK.

### Suggested build (AOSP `build/build.sh` style)

```bash
# Example layout:
#   $ROOT/common  -> this repo (android_kernel_ums9230_5.15)
#   $ROOT/modules -> companion (android_kernel_modules_and_devicetree_realme_ums9230)
#   $ROOT/build   -> android-kernel build scripts (from AOSP kernel/build)
#   $ROOT/prebuilts -> clang + build tools

export ROOT_DIR=$PWD
export KERNEL_DIR=common
export BUILD_CONFIG=common/build.config/build.config.gki.aarch64.ums9230_user
export BSP_BUILD_DT_OVERLAY=y
export BSP_BUILD_ANDROID_OS=y
export BSP_BUILD_FAMILY=qogirl6

build/build.sh
```

**Gate A artifacts to collect:**

- `arch/arm64/boot/Image` / `Image.gz` / `Image.lz4` (as produced)
- `arch/arm64/boot/dts/sprd/ums9230-base.dtb`
- `arch/arm64/boot/dts/sprd/ums9230-hulk-overlay.dtbo`
- Matching `Module.symvers` / out dir for Gate B

### Status / blocker (2026-09-06)

**Gate A not built.** Concrete toolchain blocker:

1. Cursor Cloud Agents unavailable on current plan (cannot run remote kernel build VM).
2. No registered Grok Bot local machines (`ListMachines` empty).
3. Coder box has ~109 GiB free but **no** `clang`, `aarch64` cross-gcc, `bazel`, or AOSP `build/build.sh` + prebuilts tree.

Unblock options: connect a Linux build PC (register machine / SSH), upgrade for Cloud Agents, or point this agent at an existing kernel build workspace with prebuilts.

## Gate B — vendor_dlkm (required for bootable AnyKernel)

GKI alone is not enough: vendor modules must be built from the companion **against that Gate A Image** so vermagic / KMI match.

The stock `ums9230_user` build.config already lists `EXT_MODULES=` under `../modules/kernel5.15/...` and `../modules/common/...` — that *is* the vendor module set when the companion is present.

Plan:

1. Complete Gate A; keep out dir + `Module.symvers`.
2. Rebuild with companion at `../modules` so `EXT_MODULES` compile against that kernel (same `BUILD_CONFIG`).
3. Package `.ko` outputs into `vendor_dlkm.img` (or AnyKernel `modules/` + device dlkm layout).
4. Flash story: **boot Image + HULK DTBO + vendor_dlkm** — not Image-only unless ABI-compatible with stock modules is proven.

Exact packaging lines for `vendor_dlkm.img` depend on the device’s Android build (`BOARD_VENDOR_DLKMIMAGE_*`); fill in once Gate A out dir exists on a real build host.

## Flash / AnyKernel

AnyKernel.zip later packs Image + HULK DTBO + vendor_dlkm. Port M5A deltas only after Gates A+B are clean.
