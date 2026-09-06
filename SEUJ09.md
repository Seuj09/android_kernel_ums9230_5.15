# Seuj09 — bootable HULK / UMS9230 5.15 GKI

**Base upstream:** `realme-kernel-opensource/android_kernel_realme_ums9230` branch `realme/ums9230_v_15.0`  
**Base SHA:** `b5a613ab9f46756d5e475fbdb0a01e4f29018f3e` (5.15.178 / RMX3830 export)

**Scope:** bootable-only stock A15 HULK GKI. No KernelSU/KSUN, no baseband-guard/BBG.

## Companion (modules + DT)

- Upstream: https://github.com/realme-kernel-opensource/android_kernel_modules_and_devicetree_realme_ums9230
- Seuj09 mirror: https://github.com/Seuj09/android_kernel_modules_and_devicetree_realme_ums9230 (`main` @ `090fbf46e0061bdff8ac5bc0a805f95c1f2111a0`)
- Board DT for HULK lives mainly in **this** common kernel under `arch/arm64/boot/dts/sprd/` (not only the companion).

## First stock HULK build gate

Config merge:

- `gki_defconfig` ⊕ `sprd_gki.fragment` ⊕ `sprd_gki_sharkl6.fragment`

DT:

- `ums9230-base.dtb` + **`ums9230-hulk-overlay.dtbo`** (fallback `hulkM`)
- Do **not** use latte overlays for FreeYond M5A / HULK.

Flash later via AnyKernel.zip. Port M5A deltas only after this stock build is clean.
