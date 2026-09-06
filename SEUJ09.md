# Seuj09 — bootable HULK / UMS9230 5.15 GKI

**Base upstream:** `realme-kernel-opensource/android_kernel_realme_ums9230` branch `realme/ums9230_v_15.0`  
**Base SHA:** `b5a613ab9f46756d5e475fbdb0a01e4f29018f3e` (5.15.178 / RMX3830 export)

**Scope:** bootable-only stock A15 HULK GKI. No KernelSU/KSUN, no baseband-guard/BBG.

**Locked working repo (target):** https://github.com/Seuj09/android_kernel_ums9230_5.15  
(This fork is the seed source until that repo holds the full tree.)

## Companion (modules + DT)

- Upstream: https://github.com/realme-kernel-opensource/android_kernel_modules_and_devicetree_realme_ums9230
- Seuj09 mirror: https://github.com/Seuj09/android_kernel_modules_and_devicetree_realme_ums9230 (`main` @ `090fbf46e0061bdff8ac5bc0a805f95c1f2111a0`)
- Board DT for HULK lives mainly in **this** common kernel under `arch/arm64/boot/dts/sprd/` (not only the companion).

## Gate A — stock HULK Image + DTBO

Config merge:

- `gki_defconfig` ⊕ `sprd_gki.fragment` ⊕ `sprd_gki_sharkl6.fragment`

DT:

- `ums9230-base.dtb` + **`ums9230-hulk-overlay.dtbo`** (fallback `hulkM`)
- Do **not** use latte overlays for FreeYond M5A / HULK.

Artifacts: `Image` (or `Image.gz` / GKI packaging as produced by the tree) + HULK DTBO.

## Gate B — vendor_dlkm (required for bootable AnyKernel)

GKI alone is not enough: vendor modules must be built from the companion tree **against that Gate A Image** so vermagic / KMI match.

Plan:

1. Build Gate A Image; keep the matching Module.symvers / kernel build out dir.
2. Build vendor modules from `android_kernel_modules_and_devicetree_realme_ums9230` (Seuj09 mirror or upstream) pointed at that kernel (typically `KERNEL_SRC` / `OUT_DIR` / kleaf `//common:kernel_aarch64` style deps — exact command depends on whether this export is make-based or Bazel/kleaf).
3. Package modules into `vendor_dlkm` (or AnyKernel `modules/` + dlkm image as used on device).
4. Flash story: **boot Image + DTBO + vendor_dlkm** — not Image-only unless ABI compatibility with stock modules is proven.

Document exact `make`/`bazel` lines here once Gate A out dir exists.

## Flash / AnyKernel

AnyKernel.zip later packs Image + HULK DTBO + vendor_dlkm. Port M5A deltas only after Gates A+B are clean.
