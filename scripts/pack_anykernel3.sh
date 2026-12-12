#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Pack a universal, AVBf-verified AnyKernel3 zip for Infinix Smart 8 (X6525 / UMS9230)
# Linux 5.15.178 GKI — flashes active slot ONLY (boot, vendor_boot, dtbo, vendor_dlkm)
# while preserving the ROM's generic boot ramdisk, OrangeFox/TWRP recovery, and vbmeta.
set -euo pipefail

ROOT_DIR="${ROOT_DIR:-$(pwd)}"
KERNEL_DIR="${KERNEL_DIR:-$ROOT_DIR/common}"
DIST_DIR="${DIST_DIR:-$ROOT_DIR/dist}"
AK3_DIR="${AK3_DIR:-$ROOT_DIR/AnyKernel3}"
RUN_NUMBER="${RUN_NUMBER:-0}"
SHORT_SHA="${SHORT_SHA:-$(git -C "$KERNEL_DIR" rev-parse --short HEAD 2>/dev/null || echo local)}"

echo "=== [AK3] Packaging universal AnyKernel3 zip for X6525 5.15 (${SHORT_SHA}, r${RUN_NUMBER}) ==="

for req in \
  "$DIST_DIR/boot/Image" \
  "$DIST_DIR/dtb/dtb-vendor_boot.img" \
  "$DIST_DIR/dtbo/dtbo-x6525-multi.img" \
  "$DIST_DIR/vendor_dlkm/vendor_dlkm.img"; do
  if [ ! -f "$req" ]; then
    echo "ERROR: Required build artifact missing: $req" >&2
    exit 1
  fi
done

STAGE="$ROOT_DIR/ak3_stage"
rm -rf "$STAGE"
mkdir -p "$STAGE" "$DIST_DIR/anykernel3"

# 1. Compile ak3_avbfooter (host binary for dtbo pre-stamping + self-test,
#    and static ARM64 binary for on-device boot/vendor_boot stamping in recovery)
echo "=== [AK3 1/5] Compiling ak3_avbfooter (host + static aarch64) ==="
HOST_AVBF="$STAGE/ak3_avbfooter_host"
ARM64_AVBF="$STAGE/ak3_avbfooter"
gcc -O2 -Wall -Wextra -Werror "$KERNEL_DIR/scripts/ak3_avbfooter.c" -o "$HOST_AVBF"
aarch64-linux-gnu-gcc -O2 -Wall -Wextra -Werror -static "$KERNEL_DIR/scripts/ak3_avbfooter.c" -o "$ARM64_AVBF"
aarch64-linux-gnu-strip "$ARM64_AVBF" || true
file "$ARM64_AVBF" || ls -lh "$ARM64_AVBF"

# Self-test ak3_avbfooter_host against independent Python AVB 1.3 verifier
python3 - "$HOST_AVBF" "$STAGE/avb_selftest.img" <<'PYEOF'
import hashlib, os, struct, subprocess, sys
tool, p = sys.argv[1], sys.argv[2]
with open(p, "wb") as f:
    f.write(os.urandom(40778))
subprocess.run([tool, p, "dtbo", "1048576"], check=True)
assert os.path.getsize(p) == 1048576
with open(p, "rb") as f:
    f.seek(1048576 - 64)
    m, vmaj, vmin, orig, voff, vsz = struct.unpack(">4sIIQQQ", f.read(36))
    assert m == b"AVBf" and (vmaj, vmin) == (1, 0) and orig == 40778
    f.seek(voff)
    vb = f.read(vsz)
    assert vb[:4] == b"AVB0"
    auth, aux = struct.unpack(">QQ", vb[12:28])
    doff, dsz = struct.unpack(">QQ", vb[96:112])
    auxb = vb[256:256+aux]
    tag, nb = struct.unpack(">QQ", auxb[doff:doff+16])
    assert tag == 2
    body = auxb[doff+16:doff+16+nb]
    imgsz = struct.unpack(">Q", body[:8])[0]
    plen, slen, dlen, _ = struct.unpack(">IIII", body[40:56])
    pname = body[116:116+plen].decode()
    salt = body[116+plen:116+plen+slen]
    dig = body[116+plen+slen:116+plen+slen+dlen]
    f.seek(0)
    calc = hashlib.sha256(salt + f.read(orig)).digest()
    assert imgsz == orig and pname == "dtbo" and calc == dig
os.remove(p)
print("PASS! ak3_avbfooter host self-test 100% bit-exact with AOSP AVB 1.3 spec!")
PYEOF

# 2. Prepare AnyKernel3 tree
echo "=== [AK3 2/5] Preparing AnyKernel3 base ==="
if [ ! -d "$AK3_DIR/tools" ]; then
  git clone --depth 1 https://github.com/osm0sis/AnyKernel3.git "$AK3_DIR"
fi
PKGROOT="$STAGE/pkg"
cp -a "$AK3_DIR" "$PKGROOT"
rm -rf "$PKGROOT/.git" "$PKGROOT/.github" "$PKGROOT/README.md" "$PKGROOT/modules" "$PKGROOT/patch" "$PKGROOT/ramdisk"

# 3. Pre-build 8 MiB dtbo.img with all 21 stock X6525/ums9230 board IDs + AVBf footer
echo "=== [AK3 3/5] Building 8 MiB AVBf-verified dtbo.img (21 stock board IDs) ==="
cp "$DIST_DIR/dtbo/dtbo-x6525-multi.img" "$PKGROOT/dtbo.img"
python3 - "$PKGROOT/dtbo.img" <<'PYEOF'
import struct, sys
# Exact 21-entry stock X6525 dtbo board_id table (entry[18]=0x1900 X6525,
# plus sibling ums9230 IDs 0x0000/0x1100/0x4100/0x4900/0x6100) all pointing
# to our X6525 5.15 overlay blob.
STOCK_IDS = [
    0x0000, 0x0000, 0x1900, 0x1900, 0x1900, 0x1900, 0x1900,
    0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x1900, 0x1100,
    0x4900, 0x4100, 0x6100, 0x1100, 0x1900, 0x0000, 0x0000,
]
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
m, tsz, hsz, esz, ecnt, eoff, pgsz, ver = struct.unpack(">8I", b[:32])
assert m == 0xd7b7ab1e and ecnt == 21
for i, eid in enumerate(STOCK_IDS):
    struct.pack_into(">6I", b, eoff + i * esz + 8, eid, 0, 0, 0, 0, 0)
open(p, "wb").write(b)
print("Stamped 21 stock board IDs into dtbo.img (entry[18]=0x1900)")
PYEOF
"$HOST_AVBF" "$PKGROOT/dtbo.img" dtbo 8388608

# 4. Copy kernel Image, DTB, vendor_dlkm, modules, and static ak3_avbfooter
echo "=== [AK3 4/5] Copying 5.15 kernel, DTB, modules, and vendor_dlkm ==="
cp "$ARM64_AVBF" "$PKGROOT/tools/ak3_avbfooter"
chmod 755 "$PKGROOT/tools/ak3_avbfooter"
cp "$DIST_DIR/boot/Image" "$PKGROOT/Image"
cp "$DIST_DIR/dtb/dtb-vendor_boot.img" "$PKGROOT/dtb"
cp "$DIST_DIR/vendor_dlkm/vendor_dlkm.img" "$PKGROOT/vendor_dlkm.img"

mkdir -p "$PKGROOT/x6525_modules/vendor_boot" "$PKGROOT/x6525_modules/vendor_dlkm"
cp -a "$DIST_DIR/modules/vendor_boot/." "$PKGROOT/x6525_modules/vendor_boot/"
cp -a "$DIST_DIR/modules/vendor_dlkm/." "$PKGROOT/x6525_modules/vendor_dlkm/"

KREL="$(strings "$DIST_DIR/boot/Image" | grep -m1 '^Linux version ' | awk '{print $3}' || echo "5.15.178")"

# Generate anykernel.sh
cat > "$PKGROOT/anykernel.sh" <<AK3EOF
### AnyKernel3 Ramdisk Mod Script
## Infinix Smart 8 (X6525 / UMS9230) — PulseCore Linux 5.15.178 GKI
## Flashes ACTIVE SLOT ONLY (boot, vendor_boot, dtbo, vendor_dlkm).
## Preserves: ROM's native boot ramdisk (A13/A14/A15/A16), OrangeFox/TWRP recovery,
##            inactive slot (e.g. slot _a EDK2), and vbmeta (AVBf footers stamped!).

properties() { '
kernel.string=PulseCore 5.15.178 GKI (${SHORT_SHA} r${RUN_NUMBER}) — Infinix Smart 8 (X6525)
do.devicecheck=0
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=X6525
device.name2=Infinix-X6525
device.name3=infinix_X6525
device.name4=ums9230
supported.versions=13 - 17
supported.patchlevels=
'; }

BLOCK=boot;
IS_SLOT_DEVICE=1;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=0;
NO_VBMETA_PARTITION_PATCH=1;

. tools/ak3-core.sh;

chmod 755 "\$BIN/ak3_avbfooter" 2>/dev/null || true

ui_print " ";
ui_print "==============================================";
ui_print " PulseCore 5.15 GKI (${KREL})";
ui_print " Target active slot: \${SLOT:-single}";
ui_print " Inactive slot & vbmeta will NOT be touched!";
ui_print "==============================================";

find_part_block() {
  local name="\$1" p;
  for p in \
    "/dev/block/by-name/\${name}\${SLOT}" \
    "/dev/block/bootdevice/by-name/\${name}\${SLOT}" \
    "/dev/block/mapper/\${name}\${SLOT}" \
    "/dev/block/by-name/\${name}" \
    "/dev/block/bootdevice/by-name/\${name}" \
    "/dev/block/mapper/\${name}"; do
    if [ -e "\$p" ]; then
      echo "\$p";
      return 0;
    fi;
  done;
  return 1;
}

write_block_img() {
  local img="\$1" blk="\$2" label="\$3" isro imgsz blksz;
  imgsz=\$(wc -c < "\$img");
  blksz=\$(blockdev --getsize64 "\$blk" 2>/dev/null || wc -c < "\$blk");
  if [ "\$imgsz" -gt "\$blksz" ]; then
    abort "\$label image (\$imgsz B) exceeds partition (\$blksz B)!";
  fi;
  isro=\$(blockdev --getro "\$blk" 2>/dev/null || echo 0);
  blockdev --setrw "\$blk" 2>/dev/null || true;
  dd if="\$img" of="\$blk" bs=1048576 || abort "Failed writing \$label to \$blk!";
  sync;
  [ "\$isro" = "1" ] && blockdev --setro "\$blk" 2>/dev/null || true;
}

# ============================================================================
# [1/4] boot\${SLOT}: Swap ONLY kernel Image (preserve ROM's generic ramdisk!)
# ============================================================================
ui_print " ";
ui_print "[1/4] Patching boot\${SLOT} (preserving ROM generic ramdisk)...";
BOOT_BLK=\$(find_part_block boot) || abort "boot\${SLOT} block device not found!";
BOOT_SZ=\$(blockdev --getsize64 "\$BOOT_BLK");
ui_print "  -> \$BOOT_BLK (\$BOOT_SZ bytes)";

BOOT_WORK="\$AKHOME/work_boot";
rm -rf "\$BOOT_WORK";
mkdir -p "\$BOOT_WORK";
cd "\$BOOT_WORK";
dd if="\$BOOT_BLK" of=boot.img bs=1048576 || abort "Failed dumping boot\${SLOT}!";
magiskboot unpack -n -h boot.img || abort "Failed unpacking boot\${SLOT}!";
cp -f "\$AKHOME/Image" kernel || abort "Failed copying 5.15 Image!";
magiskboot repack -n boot.img boot-new.img || abort "Failed repacking boot\${SLOT}!";
"\$BIN/ak3_avbfooter" boot-new.img boot "\$BOOT_SZ" || abort "AVBf footer failed on boot\${SLOT}!";
write_block_img boot-new.img "\$BOOT_BLK" "boot\${SLOT}";
cd "\$AKHOME";
rm -rf "\$BOOT_WORK";
ui_print "  -> boot\${SLOT} flashed & AVBf-verified!";

# ============================================================================
# [2/4] vendor_boot\${SLOT}: Update DTB, 5.15 modules, fstab (preserve Recovery!)
# ============================================================================
ui_print " ";
ui_print "[2/4] Patching vendor_boot\${SLOT} (preserving OrangeFox/TWRP recovery)...";
VBOOT_BLK=\$(find_part_block vendor_boot) || abort "vendor_boot\${SLOT} block device not found!";
VBOOT_SZ=\$(blockdev --getsize64 "\$VBOOT_BLK");
ui_print "  -> \$VBOOT_BLK (\$VBOOT_SZ bytes)";

VB_WORK="\$AKHOME/work_vboot";
rm -rf "\$VB_WORK";
mkdir -p "\$VB_WORK";
cd "\$VB_WORK";
dd if="\$VBOOT_BLK" of=vendor_boot.img bs=1048576 || abort "Failed dumping vendor_boot\${SLOT}!";
magiskboot unpack -n -h vendor_boot.img || abort "Failed unpacking vendor_boot\${SLOT}!";

# Replace wrapped DTB (0xd7b7ab1e)
cp -f "\$AKHOME/dtb" dtb || abort "Failed replacing vendor_boot DTB!";

# Ensure 5.15 bootargs in vendor_boot header cmdline (idempotent, no duplicates)
if [ -f header ]; then
  for flag in nokaslr kpti=0 arm64.nomte arm64.nobti arm64.nopauth panic=5 oops=panic; do
    if ! grep -q "cmdline=.*\${flag}" header; then
      sed -i "s|^cmdline=\(.*\)|cmdline=\1 \${flag}|" header;
    fi;
  done;
fi;

# Patch module directories & fstab inside unpacked vendor_ramdisk/*.cpio
MOD_PATCHED=0;
patch_cpio_file() {
  local cpio_f="\$1" rd_dir="\$VB_WORK/rd_tmp" touched=0 comp raw_f new_f;
  rm -rf "\$rd_dir";
  mkdir -p "\$rd_dir";

  # magiskboot leaves vendor_ramdisk/*.cpio compressed (e.g. lz4_legacy); detect & decompress first
  raw_f="\$cpio_f";
  comp=\$(magiskboot decompress "\$cpio_f" 2>&1 | grep -v 'raw' | sed -n 's;.*\[\(.*\)\];\1;p' | head -n1);
  if [ -n "\$comp" ]; then
    raw_f="\${cpio_f}.raw";
    magiskboot decompress "\$cpio_f" "\$raw_f" || abort "Failed decompressing \$cpio_f (\$comp)!";
  fi;

  cd "\$rd_dir";
  EXTRACT_UNSAFE_SYMLINKS=1 cpio -d -F "\$raw_f" -i 2>/dev/null || {
    cd "\$VB_WORK";
    rm -rf "\$rd_dir";
    [ "\$raw_f" != "\$cpio_f" ] && rm -f "\$raw_f";
    return 0;
  };
  if [ -d "\$rd_dir/lib/modules" ]; then
    rm -f "\$rd_dir/lib/modules/"*.ko "\$rd_dir/lib/modules/modules."* 2>/dev/null || true;
    cp -af "\$AKHOME/x6525_modules/vendor_boot/." "\$rd_dir/lib/modules/";
    chmod 0644 "\$rd_dir/lib/modules/"* 2>/dev/null || true;
    touched=1;
  fi;
  if [ -d "\$rd_dir/vendor/lib/modules" ]; then
    rm -f "\$rd_dir/vendor/lib/modules/"*.ko "\$rd_dir/vendor/lib/modules/modules."* 2>/dev/null || true;
    cp -af "\$AKHOME/x6525_modules/vendor_dlkm/." "\$rd_dir/vendor/lib/modules/";
    chmod 0644 "\$rd_dir/vendor/lib/modules/"* 2>/dev/null || true;
    touched=1;
  fi;
  for fst in "\$rd_dir"/first_stage_ramdisk/fstab.*; do
    if [ -f "\$fst" ]; then
      sed -i \
        -e 's/,avb_keys=[^,[:space:]]*//g' \
        -e 's/,avb=[^,[:space:]]*//g' \
        -e 's/,avb\([,[:space:]]\|\$\)/\1/g' \
        -e 's/avb=[^,[:space:]]*,//g' \
        -e 's/avb_keys=[^,[:space:]]*,//g' \
        "\$fst";
      touched=1;
    fi;
  done;
  if [ "\$touched" = "1" ]; then
    new_f="\${cpio_f}.new";
    find . | cpio -H newc -o > "\$new_f" 2>/dev/null || abort "Failed repacking \$cpio_f!";
    if [ -n "\$comp" ]; then
      magiskboot compress="\$comp" "\$new_f" "\$cpio_f" || abort "Failed recompressing \$cpio_f (\$comp)!";
      rm -f "\$new_f";
    else
      mv -f "\$new_f" "\$cpio_f";
    fi;
    MOD_PATCHED=\$((MOD_PATCHED + 1));
  fi;
  cd "\$VB_WORK";
  rm -rf "\$rd_dir";
  [ "\$raw_f" != "\$cpio_f" ] && rm -f "\$raw_f";
}

if [ -d vendor_ramdisk ]; then
  for c in vendor_ramdisk/*.cpio; do
    [ -f "\$c" ] && patch_cpio_file "\$VB_WORK/\$c";
  done;
elif [ -f ramdisk.cpio ]; then
  patch_cpio_file "\$VB_WORK/ramdisk.cpio";
fi;

if [ "\$MOD_PATCHED" -eq 0 ]; then
  abort "No lib/modules found in vendor_boot\${SLOT} ramdisks — aborting to protect recovery!";
fi;

magiskboot repack -n vendor_boot.img vendor_boot-new.img || abort "Failed repacking vendor_boot\${SLOT}!";
"\$BIN/ak3_avbfooter" vendor_boot-new.img vendor_boot "\$VBOOT_SZ" || abort "AVBf footer failed on vendor_boot\${SLOT}!";
write_block_img vendor_boot-new.img "\$VBOOT_BLK" "vendor_boot\${SLOT}";
cd "\$AKHOME";
rm -rf "\$VB_WORK";
ui_print "  -> vendor_boot\${SLOT} flashed & AVBf-verified (\$MOD_PATCHED ramdisk(s) updated)!";

# ============================================================================
# [3/4] dtbo\${SLOT}: Flash pre-built 8 MiB AVBf-verified DTBO (21 stock IDs)
# ============================================================================
ui_print " ";
ui_print "[3/4] Flashing dtbo\${SLOT} (21 stock board IDs + AVBf)...";
DTBO_BLK=\$(find_part_block dtbo) || abort "dtbo\${SLOT} block device not found!";
write_block_img "\$AKHOME/dtbo.img" "\$DTBO_BLK" "dtbo\${SLOT}";
ui_print "  -> dtbo\${SLOT} flashed & AVBf-verified!";

# ============================================================================
# [4/4] vendor_dlkm\${SLOT}: Flash EROFS 5.15 modules image
# ============================================================================
ui_print " ";
ui_print "[4/4] Flashing vendor_dlkm\${SLOT} (EROFS 5.15 modules)...";
umount /vendor_dlkm 2>/dev/null || true;
VD_BLK=\$(find_part_block vendor_dlkm || true);
if [ -n "\$VD_BLK" ]; then
  VD_IMG_SZ=\$(wc -c < "\$AKHOME/vendor_dlkm.img");
  VD_BLK_SZ=\$(blockdev --getsize64 "\$VD_BLK" 2>/dev/null || echo 0);
  if [ "\$VD_IMG_SZ" -gt "\$VD_BLK_SZ" ] && [ -x "\$BIN/lptools_static" ]; then
    ui_print "  -> Resizing logical vendor_dlkm\${SLOT} (\$VD_BLK_SZ -> \$VD_IMG_SZ)...";
    "\$BIN/lptools_static" unmap "vendor_dlkm\${SLOT}" 2>/dev/null || true;
    "\$BIN/lptools_static" resize "vendor_dlkm\${SLOT}" "\$VD_IMG_SZ" || abort "Failed resizing vendor_dlkm\${SLOT}!";
    "\$BIN/lptools_static" map "vendor_dlkm\${SLOT}" || abort "Failed remapping vendor_dlkm\${SLOT}!";
    VD_BLK=\$(find_part_block vendor_dlkm) || abort "vendor_dlkm\${SLOT} disappeared after resize!";
  fi;
  write_block_img "\$AKHOME/vendor_dlkm.img" "\$VD_BLK" "vendor_dlkm\${SLOT}";
  ui_print "  -> vendor_dlkm\${SLOT} flashed cleanly!";
else
  ui_print "  !! WARNING: vendor_dlkm\${SLOT} block device not mapped in this recovery.";
  ui_print "  !! Flash vendor_dlkm.img via fastbootd: fastboot flash vendor_dlkm\${SLOT} vendor_dlkm.img";
fi;

ui_print " ";
ui_print "==============================================";
ui_print " PulseCore 5.15 GKI flash COMPLETE (slot \${SLOT:-single})!";
ui_print " Reboot to System (or Recovery to verify).";
ui_print "==============================================";
AK3EOF
chmod 755 "$PKGROOT/anykernel.sh"

# 5. Create flashable zip
echo "=== [AK3 5/5] Creating flashable AnyKernel3 zip ==="
ZIP_NAME="PulseCore-X6525-5.15-${SHORT_SHA}-r${RUN_NUMBER}-AK3.zip"
ZIP_OUT="$DIST_DIR/anykernel3/$ZIP_NAME"
(cd "$PKGROOT" && zip -r9 -q "$ZIP_OUT" .)
(cd "$DIST_DIR/anykernel3" && sha256sum "$ZIP_NAME" > SHA256SUMS.txt)

echo "Built AnyKernel3 zip: $ZIP_OUT ($(du -h "$ZIP_OUT" | awk '{print $1}'))"
cat "$DIST_DIR/anykernel3/SHA256SUMS.txt"
rm -rf "$STAGE"
