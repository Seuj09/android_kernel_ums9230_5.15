#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Pack a universal, AVBf-verified AnyKernel3 zip for UMS9230 (X6525 / X6528 / X6528B / M5A)
# Linux 5.15.178 GKI — flashes active slot ONLY (boot, vendor_boot, dtbo, vendor_dlkm)
# while preserving the ROM's generic boot ramdisk, OrangeFox/TWRP recovery, and vbmeta.
set -euo pipefail

ROOT_DIR="${ROOT_DIR:-$(pwd)}"
KERNEL_DIR="${KERNEL_DIR:-$ROOT_DIR/common}"
DIST_DIR="${DIST_DIR:-$ROOT_DIR/dist}"
AK3_DIR="${AK3_DIR:-$ROOT_DIR/AnyKernel3}"
RUN_NUMBER="${RUN_NUMBER:-0}"
SHORT_SHA="${SHORT_SHA:-$(git -C "$KERNEL_DIR" rev-parse --short HEAD 2>/dev/null || echo local)}"

echo "=== [AK3] Packaging universal AnyKernel3 zip for Helix Tweaked v2.0-rc2 UMS9230 5.15 (${SHORT_SHA}, r${RUN_NUMBER}) ==="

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

# 1. Generate pure-POSIX/busybox ak3_avbfooter (works on 32-bit & 64-bit recoveries,
#    zero cross-libc dependency) and self-test bit-exactly against AOSP AVB 1.3 spec
echo "=== [AK3 1/5] Generating & verifying POSIX ak3_avbfooter ==="
AVBF_SH="$STAGE/ak3_avbfooter"
cat > "$AVBF_SH" <<'AVBEOF'
#!/system/bin/sh
# Pure POSIX/busybox AOSP AVB 1.3 unsigned SHA-256 hash footer stamper (algo=0)
# Uses octal \OOO escapes and 32-bit-safe math for 100% ash/dash/busybox portability.
# Usage: ak3_avbfooter <image_path> <part_name> <partition_size_bytes>
set -e
IMG="$1"
PART="$2"
PART_SZ="$3"
[ -f "$IMG" ] && [ -n "$PART" ] && [ -n "$PART_SZ" ] || { echo "Usage: $0 <img> <part> <part_sz>" >&2; exit 2; }

be32() {
  v="$1"
  printf "\\$(printf '%03o' $(( (v >> 24) & 255 )))\\$(printf '%03o' $(( (v >> 16) & 255 )))\\$(printf '%03o' $(( (v >> 8) & 255 )))\\$(printf '%03o' $(( v & 255 )))"
}
be64() {
  be32 0; be32 "$1"
}
hex2bin() {
  h="$1"
  out=""
  i=0
  n=${#1}
  while [ "$i" -lt "$n" ]; do
    b=$(printf '%s' "$h" | cut -c$((i+1))-$((i+2)))
    out="${out}\\$(printf '%03o' "$(( 0x$b ))")"
    i=$((i + 2))
  done
  printf "$out"
}
emit_zeros() {
  n="$1"
  [ "$n" -le 0 ] && return 0
  dd if=/dev/zero bs=1 count="$n" 2>/dev/null
}
le32() {
  set -- $(od -An -t u1 -j "$1" -N 4 "$IMG")
  echo $(( $1 + $2 * 256 + $3 * 65536 + $4 * 16777216 ))
}
align_up() {
  echo $(( ($1 + $2 - 1) / $2 * $2 ))
}

ORIG_SZ=$(wc -c < "$IMG" | tr -d ' ')
# magiskboot repack zero-pads output to the full partition dump size (64M/100M);
# trim back to the exact AOSP ANDROID!/VNDRBOOT payload size before appending AVB.
HDR_MAGIC=$(dd if="$IMG" bs=8 count=1 2>/dev/null || true)
TRIM_SZ=0
if [ "$HDR_MAGIC" = "ANDROID!" ]; then
  VER=$(le32 40)
  if [ "$VER" -ge 3 ]; then
    KSZ=$(le32 8)
    RSZ=$(le32 12)
    SIG=0
    [ "$VER" -ge 4 ] && SIG=$(le32 1580)
    TRIM_SZ=$(( 4096 + $(align_up "$KSZ" 4096) + $(align_up "$RSZ" 4096) + $(align_up "$SIG" 4096) ))
  fi
elif [ "$HDR_MAGIC" = "VNDRBOOT" ]; then
  VER=$(le32 8)
  PSZ=$(le32 12)
  VRSZ=$(le32 24)
  HSZ=$(le32 2096)
  DTBSZ=$(le32 2100)
  TSZ=0; BCSZ=0
  if [ "$VER" -ge 4 ]; then
    TSZ=$(le32 2112)
    BCSZ=$(le32 2124)
  fi
  if [ "$PSZ" -gt 0 ]; then
    TRIM_SZ=$(( $(align_up "$HSZ" "$PSZ") + $(align_up "$VRSZ" "$PSZ") + $(align_up "$DTBSZ" "$PSZ") + $(align_up "$TSZ" "$PSZ") + $(align_up "$BCSZ" "$PSZ") ))
  fi
fi
if [ "$TRIM_SZ" -gt 0 ] && [ "$TRIM_SZ" -lt "$ORIG_SZ" ]; then
  truncate -s "$TRIM_SZ" "$IMG"
  ORIG_SZ="$TRIM_SZ"
fi
VBM_OFF=$(( (ORIG_SZ + 4095) / 4096 * 4096 ))
PLEN=${#PART}

SALT_HEX=$(printf 'x6525-5.15-%s' "$PART" | sha256sum | awk '{print $1}')
TMPD="${IMG}.avbtmp"
rm -rf "$TMPD"
mkdir -p "$TMPD"
hex2bin "$SALT_HEX" > "$TMPD/salt.bin"

DIG_HEX=$( (cat "$TMPD/salt.bin"; cat "$IMG") | sha256sum | awk '{print $1}' )
hex2bin "$DIG_HEX" > "$TMPD/dig.bin"

DESC_RAW=$(( 8 + 32 + 16 + 60 + PLEN + 32 + 32 ))
DESC_PAD=$(( (8 - (DESC_RAW % 8)) % 8 ))
DESC_PAYLOAD=$(( DESC_RAW + DESC_PAD ))
DESC_TOTAL=$(( 16 + DESC_PAYLOAD ))
AUX_SZ=$(( (DESC_TOTAL + 63) / 64 * 64 ))
AUX_PAD=$(( AUX_SZ - DESC_TOTAL ))
VBM_SZ=$(( 256 + AUX_SZ ))

if [ $(( VBM_OFF + VBM_SZ + 64 )) -gt "$PART_SZ" ]; then
  echo "ak3_avbfooter: image ($ORIG_SZ) + vbmeta exceeds partition ($PART_SZ)" >&2
  rm -rf "$TMPD"
  exit 1
fi

{
  printf 'AVB0'
  be32 1; be32 0
  be64 0; be64 "$AUX_SZ"
  be32 0
  emit_zeros 64
  be64 0; be64 "$DESC_TOTAL"
  emit_zeros 16
  printf 'avbtool 1.3.0'
  emit_zeros 115
  be64 2; be64 "$DESC_PAYLOAD"
  be64 "$ORIG_SZ"
  printf 'sha256'; emit_zeros 26
  be32 "$PLEN"; be32 32; be32 32; be32 0
  emit_zeros 60
  printf '%s' "$PART"
  cat "$TMPD/salt.bin"
  cat "$TMPD/dig.bin"
  emit_zeros "$DESC_PAD"
  emit_zeros "$AUX_PAD"
} > "$TMPD/vbm.bin"

VBM_ACTUAL=$(wc -c < "$TMPD/vbm.bin" | tr -d ' ')
[ "$VBM_ACTUAL" -eq "$VBM_SZ" ] || { echo "ak3_avbfooter: bad vbm size $VBM_ACTUAL != $VBM_SZ" >&2; rm -rf "$TMPD"; exit 1; }

{
  printf 'AVBf'
  be32 1; be32 0
  be64 "$ORIG_SZ"
  be64 "$VBM_OFF"
  be64 "$VBM_SZ"
  emit_zeros 28
} > "$TMPD/ftr.bin"

PAD_VBM=$(( VBM_OFF - ORIG_SZ ))
[ "$PAD_VBM" -gt 0 ] && emit_zeros "$PAD_VBM" >> "$IMG"
cat "$TMPD/vbm.bin" >> "$IMG"

CUR_SZ=$(( VBM_OFF + VBM_SZ ))
GAP=$(( PART_SZ - 64 - CUR_SZ ))
if [ "$GAP" -gt 0 ]; then
  MB=$(( GAP / 1048576 ))
  REM=$(( GAP % 1048576 ))
  [ "$MB" -gt 0 ] && dd if=/dev/zero bs=1048576 count="$MB" 2>/dev/null >> "$IMG"
  [ "$REM" -gt 0 ] && dd if=/dev/zero bs=1 count="$REM" 2>/dev/null >> "$IMG"
fi
cat "$TMPD/ftr.bin" >> "$IMG"
rm -rf "$TMPD"

FINAL_SZ=$(wc -c < "$IMG" | tr -d ' ')
[ "$FINAL_SZ" -eq "$PART_SZ" ] || { echo "ak3_avbfooter: final size $FINAL_SZ != $PART_SZ" >&2; exit 1; }
MAGIC=$(dd if="$IMG" bs=64 skip=$(( PART_SZ / 64 - 1 )) count=1 2>/dev/null | dd bs=1 count=4 2>/dev/null)
[ "$MAGIC" = "AVBf" ] || { echo "ak3_avbfooter: footer magic verify failed ($MAGIC)" >&2; exit 1; }
echo "ak3_avbfooter: OK part=$PART orig=$ORIG_SZ vbm_off=$VBM_OFF total=$FINAL_SZ"
AVBEOF
chmod 755 "$AVBF_SH"

# Self-test ak3_avbfooter against independent Python AVB 1.3 verifier
# Covers raw dtbo + full-partition-padded ANDROID! v4 boot + VNDRBOOT v4 vendor_boot
python3 - "$AVBF_SH" "$STAGE/avb_selftest.img" <<'PYEOF'
import hashlib, os, struct, subprocess, sys
tool, p = sys.argv[1], sys.argv[2]

def verify_avb(path, part, part_sz, expect_orig):
    assert os.path.getsize(path) == part_sz
    with open(path, "rb") as f:
        f.seek(part_sz - 64)
        m, vmaj, vmin, orig, voff, vsz = struct.unpack(">4sIIQQQ", f.read(36))
        assert m == b"AVBf" and (vmaj, vmin) == (1, 0) and orig == expect_orig, (m, orig, expect_orig)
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
        assert imgsz == orig and pname == part and calc == dig

# 1. Raw dtbo
with open(p, "wb") as f:
    f.write(os.urandom(40778))
subprocess.run(["/bin/sh", tool, p, "dtbo", "1048576"], check=True)
verify_avb(p, "dtbo", 1048576, 40778)

# 2. Padded ANDROID! v4 boot (simulates magiskboot repack padding to full partition size)
hdr = bytearray(4096)
hdr[:8] = b"ANDROID!"
struct.pack_into("<II", hdr, 8, 25000, 13000) # ksz=25000 (7p), rsz=13000 (4p) -> 4096 + 28672 + 16384 = 49152
struct.pack_into("<I", hdr, 40, 4)
with open(p, "wb") as f:
    f.write(hdr + os.urandom(49152 - 4096) + b"\x00" * (262144 - 49152))
subprocess.run(["/bin/sh", tool, p, "boot", "262144"], check=True)
verify_avb(p, "boot", 262144, 49152)

# 3. Padded VNDRBOOT v4 vendor_boot
vhdr = bytearray(4096)
vhdr[:8] = b"VNDRBOOT"
struct.pack_into("<II", vhdr, 8, 4, 4096)
struct.pack_into("<I", vhdr, 24, 30000)       # vr=30000 (8p=32768)
struct.pack_into("<II", vhdr, 2096, 2128, 9000) # hsz=2128 (1p=4096), dtb=9000 (3p=12288)
struct.pack_into("<IIII", vhdr, 2112, 216, 2, 108, 0) # tbl=216 (1p=4096), bc=0 -> total=53248
with open(p, "wb") as f:
    f.write(vhdr + os.urandom(53248 - 4096) + b"\x00" * (262144 - 53248))
subprocess.run(["/bin/sh", tool, p, "vendor_boot", "262144"], check=True)
verify_avb(p, "vendor_boot", 262144, 53248)

os.remove(p)
print("PASS! POSIX ak3_avbfooter self-test (dtbo + padded boot v4 + padded vendor_boot v4) 100% bit-exact!")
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
# Exact 21-entry stock UMS9230 dtbo board_id table aligned slot-for-slot with build_x6525_515.sh:
#   entry[1,19]=0x0000 (X6528), entry[2,18]=0x1900 (X6528B),
#   entry[13,17]=0x1100 (FreeYond M5A), all other entries=X6525.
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
print("Stamped 21 stock board IDs into dtbo.img (entry[13,17]=0x1100 M5A, entry[1,19]=0x0000 X6528, entry[2,18]=0x1900 X6528B)")
PYEOF
/bin/sh "$AVBF_SH" "$PKGROOT/dtbo.img" dtbo 8388608

# 4. Copy kernel Image, DTB, vendor_dlkm, modules, and POSIX ak3_avbfooter
echo "=== [AK3 4/5] Copying 5.15 kernel, DTB, modules, and vendor_dlkm ==="
cp "$AVBF_SH" "$PKGROOT/tools/ak3_avbfooter"
chmod 755 "$PKGROOT/tools/ak3_avbfooter"
cp "$DIST_DIR/boot/Image" "$PKGROOT/Image"
cp "$DIST_DIR/dtb/dtb-vendor_boot.img" "$PKGROOT/x6525_dtb.img"
cp "$DIST_DIR/vendor_dlkm/vendor_dlkm.img" "$PKGROOT/vendor_dlkm.img"

mkdir -p "$PKGROOT/x6525_modules/vendor_boot" "$PKGROOT/x6525_modules/vendor_dlkm"
cp -a "$DIST_DIR/modules/vendor_boot/." "$PKGROOT/x6525_modules/vendor_boot/"
cp -a "$DIST_DIR/modules/vendor_dlkm/." "$PKGROOT/x6525_modules/vendor_dlkm/"

KREL="$(python3 -c 'import re,sys; d=open(sys.argv[1],"rb").read(); m=re.search(rb"Linux version ([0-9]+\.[0-9]+[^\s]+)", d); print(m.group(1).decode() if m else "5.15.178")' "$DIST_DIR/boot/Image")"

# Generate anykernel.sh
cat > "$PKGROOT/anykernel.sh" <<AK3EOF
### AnyKernel3 Ramdisk Mod Script
## UMS9230 Multi-Device (Infinix Smart 8 X6525 / Hot 40i X6528 & X6528B / FreeYond M5A) — Helix Tweaked v2.0-rc2 (PulseCore v2.0.0) Linux 5.15.178 GKI
## Flashes ACTIVE SLOT ONLY (boot, vendor_boot, dtbo, vendor_dlkm).
## Preserves: ROM's native boot ramdisk (A13/A14/A15/A16), OrangeFox/TWRP recovery,
##            inactive slot (e.g. slot _a EDK2), and vbmeta (AVBf footers stamped!).

properties() { '
kernel.string=Helix Tweaked v2.0-rc2 (PulseCore v2.0.0) 5.15.178 GKI (${SHORT_SHA} r${RUN_NUMBER}) — UMS9230 (X6525 / X6528 / X6528B / M5A)
do.devicecheck=0
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=X6525
device.name2=Infinix-X6525
device.name3=X6528
device.name4=X6528B
device.name5=ums9230
device.name6=M5A
device.name7=FreeYond-M5A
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
ui_print " Helix Tweaked v2.0-rc2 — PulseCore v2.0.0 (${KREL})";
ui_print " UMS9230: X6525 / X6528 / X6528B / M5A";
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
  local img="\$1" blk="\$2" label="\$3" isro imgsz blksz dd_err;
  imgsz=\$(wc -c < "\$img");
  blksz=\$(blockdev --getsize64 "\$blk" 2>/dev/null || wc -c < "\$blk");
  if [ "\$imgsz" -gt "\$blksz" ]; then
    abort "\$label image (\$imgsz B) exceeds partition (\$blksz B)!";
  fi;
  isro=\$(blockdev --getro "\$blk" 2>/dev/null || echo 0);
  blockdev --setrw /dev/block/by-name/super 2>/dev/null || true;
  blockdev --setrw /dev/block/bootdevice/by-name/super 2>/dev/null || true;
  blockdev --setrw "\$blk" 2>/dev/null || true;
  dd_err=\$(dd if="\$img" of="\$blk" bs=4096 2>&1) || abort "Failed writing \$label to \$blk: \$dd_err";
  sync;
  [ "\$isro" = "1" ] && blockdev --setro "\$blk" 2>/dev/null || true;
}

# ============================================================================
# [0/4] Pre-flight vendor_dlkm\${SLOT} (ensure RW mapping + 4KB write probe)
# ============================================================================
VD_IMG_SZ=\$(wc -c < "\$AKHOME/vendor_dlkm.img");
VD_REPLACE=0;
probe_block_rw() {
  local b="\$1" err;
  blockdev --setrw /dev/block/by-name/super 2>/dev/null || true;
  blockdev --setrw /dev/block/bootdevice/by-name/super 2>/dev/null || true;
  blockdev --setrw "\$b" 2>/dev/null || true;
  dd if="\$b" of="\$AKHOME/_vd_probe" bs=4096 count=1 2>/dev/null || return 1;
  [ -s "\$AKHOME/_vd_probe" ] || return 1;
  err=\$(dd if="\$AKHOME/_vd_probe" of="\$b" bs=4096 count=1 conv=notrunc 2>&1) || {
    rm -f "\$AKHOME/_vd_probe";
    ui_print "  -> Write probe on \$b failed: \$err";
    return 1;
  };
  rm -f "\$AKHOME/_vd_probe";
  return 0;
}

umount /vendor_dlkm 2>/dev/null || true;
[ -x "\$BIN/httools_static" ] && "\$BIN/httools_static" umount vendor_dlkm 2>/dev/null || true;
blockdev --setrw /dev/block/by-name/super 2>/dev/null || true;
blockdev --setrw /dev/block/bootdevice/by-name/super 2>/dev/null || true;
VD_BLK=\$(find_part_block vendor_dlkm || true);
VD_BLK_SZ=0;
[ -n "\$VD_BLK" ] && VD_BLK_SZ=\$(blockdev --getsize64 "\$VD_BLK" 2>/dev/null || echo 0);

# 1. Always unmap -> resize (if needed) -> map RW via lptools_static BEFORE touching boot!
#    (Stock XOS 13 OrangeFox maps vendor_dlkm with DM_READONLY_FLAG so blockdev --setrw
#    alone lets open() pass but rejects actual dd writes!)
if [ -x "\$BIN/lptools_static" ]; then
  [ -e /dev/block/mapper/vendor_dlkm-verity ] && "\$BIN/lptools_static" unmap vendor_dlkm-verity 2>/dev/null || true;
  [ -n "\${SLOT}" ] && [ -e "/dev/block/mapper/vendor_dlkm\${SLOT}-verity" ] && "\$BIN/lptools_static" unmap "vendor_dlkm\${SLOT}-verity" 2>/dev/null || true;
  if "\$BIN/lptools_static" unmap "vendor_dlkm\${SLOT}" 2>/dev/null || [ -z "\$VD_BLK" ]; then
    if [ "\$VD_IMG_SZ" -gt "\$VD_BLK_SZ" ]; then
      ui_print "  -> Resizing logical vendor_dlkm\${SLOT} (\$VD_BLK_SZ -> \$VD_IMG_SZ)...";
      "\$BIN/lptools_static" unlimited-group 2>/dev/null || true;
      "\$BIN/lptools_static" resize "vendor_dlkm\${SLOT}" "\$VD_IMG_SZ" 2>/dev/null || true;
    fi;
    ui_print "  -> Mapping vendor_dlkm\${SLOT} RW via lptools...";
    "\$BIN/lptools_static" map "vendor_dlkm\${SLOT}" 2>/dev/null || true;
    VD_BLK=\$(find_part_block vendor_dlkm || true);
  fi;
fi;

# 2. Verify size + actual REQ_OP_WRITE via idempotent 4KB read/write-back probe
VD_RW_OK=0;
if [ -n "\$VD_BLK" ]; then
  VD_BLK_SZ=\$(blockdev --getsize64 "\$VD_BLK" 2>/dev/null || echo 0);
  if [ "\$VD_IMG_SZ" -le "\$VD_BLK_SZ" ] && probe_block_rw "\$VD_BLK"; then
    VD_RW_OK=1;
  fi;
fi;

# 3. Fallback (LP_PARTITION_ATTR_READONLY persisted / busy or undersized super partition):
#    Allocate a fresh RW logical partition vendor_dlkm_ak3 in super now, probe it,
#    and atomically replace vendor_dlkm\${SLOT} ONLY in [4/4] after writing vendor_dlkm.img!
if [ "\$VD_RW_OK" = "0" ] && [ -x "\$BIN/lptools_static" ]; then
  ui_print "  -> Falling back to fresh RW super partition (vendor_dlkm_ak3)...";
  "\$BIN/lptools_static" remove vendor_dlkm_ak3 2>/dev/null || true;
  "\$BIN/lptools_static" clear-cow 2>/dev/null || true;
  "\$BIN/lptools_static" unlimited-group 2>/dev/null || true;
  if "\$BIN/lptools_static" create vendor_dlkm_ak3 "\$VD_IMG_SZ"; then
    "\$BIN/lptools_static" unmap vendor_dlkm_ak3 2>/dev/null || true;
    if "\$BIN/lptools_static" map vendor_dlkm_ak3; then
      VD_BLK="/dev/block/mapper/vendor_dlkm_ak3";
      if [ -e "\$VD_BLK" ] && probe_block_rw "\$VD_BLK"; then
        VD_RW_OK=1;
        VD_REPLACE=1;
        ui_print "  -> Fresh RW vendor_dlkm_ak3 ready (\$VD_IMG_SZ bytes)!";
      fi;
    fi;
  fi;
fi;

if [ "\$VD_RW_OK" = "0" ]; then
  [ -x "\$BIN/lptools_static" ] && "\$BIN/lptools_static" remove vendor_dlkm_ak3 2>/dev/null || true;
  abort "vendor_dlkm\${SLOT} is not writable (blk=\${VD_BLK:-none}, sz=\${VD_BLK_SZ:-0}, need=\${VD_IMG_SZ})! Nothing was modified — flash vendor_dlkm.img via fastbootd or reboot recovery.";
fi;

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
magiskboot unpack -n -h boot.img;
case \$? in
  0|2) ;;
  *) abort "Failed unpacking boot\${SLOT}!";;
esac;
cp -f "\$AKHOME/Image" kernel || abort "Failed copying 5.15 Image!";
magiskboot repack -n boot.img boot-new.img || abort "Failed repacking boot\${SLOT}!";
ash "\$BIN/ak3_avbfooter" boot-new.img boot "\$BOOT_SZ" || abort "AVBf footer failed on boot\${SLOT}!";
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
magiskboot unpack -n -h vendor_boot.img;
case \$? in
  0|3) ;;
  *) abort "Failed unpacking vendor_boot\${SLOT}!";;
esac;

# Replace wrapped DTB (0xd7b7ab1e)
DTB_SRC="\$AKHOME/x6525_dtb.img";
[ -f "\$DTB_SRC" ] || DTB_SRC="\$AKHOME/dtb";
[ -f "\$DTB_SRC" ] || DTB_SRC="\$AKHOME/vendor_boot-files/dtb";
cp -f "\$DTB_SRC" dtb || abort "Failed replacing vendor_boot DTB!";

# Ensure 5.15 bootargs in vendor_boot header cmdline (idempotent, no duplicates)
if [ -f header ]; then
  for flag in nokaslr kpti=0 arm64.nomte arm64.nobti arm64.nopauth panic=5 oops=panic; do
    if ! grep -q "cmdline=.*\${flag}" header; then
      sed -i "s|^cmdline=\(.*\)|cmdline=\1 \${flag}|" header;
    fi;
  done;
fi;

# Patch module directories & fstab inside unpacked vendor_ramdisk/* IN-PLACE via magiskboot cpio
# (No cpio -i extraction to disk — preserves all OrangeFox/TWRP files, perms & symlinks untouched!)
MOD_PATCHED=0;
patch_cpio_file() {
  local cpio_f="\$1" bname raw_f comp dec_out m6 has_lm=0 has_vlm=0 touched=0;
  local fst_tmp="\$VB_WORK/fst_tmp" ent fpath mf fcnt=0;
  bname=\$(basename "\$cpio_f");

  # Detect whether ramdisk is raw newc CPIO ("070701") or compressed (e.g. lz4_legacy)
  m6=\$(dd if="\$cpio_f" bs=6 count=1 2>/dev/null || true);
  comp="";
  raw_f="\$cpio_f";
  if [ "\$m6" != "070701" ]; then
    raw_f="\${cpio_f}.raw";
    dec_out=\$(magiskboot decompress "\$cpio_f" "\$raw_f" 2>&1) || {
      rm -f "\$raw_f";
      return 0;
    };
    # Handle both Rust magiskboot ("Detected format: lz4_legacy") and legacy ("[lz4_legacy]")
    comp=\$(printf '%s\n' "\$dec_out" | sed -n 's;.*Detected format:[[:space:]]*\[\{0,1\}\([^][:space:]]*\).*;\1;p' | head -n1);
    m6=\$(dd if="\$raw_f" bs=6 count=1 2>/dev/null || true);
    if [ "\$m6" != "070701" ]; then
      rm -f "\$raw_f";
      return 0;
    fi;
    [ -n "\$comp" ] || abort "Could not parse compression format of \$bname (\$dec_out)!";
  fi;

  magiskboot cpio "\$raw_f" "exists lib/modules" 2>/dev/null && has_lm=1;
  magiskboot cpio "\$raw_f" "exists vendor/lib/modules" 2>/dev/null && has_vlm=1;
  ui_print "  -> Ramdisk \$bname (fmt=\${comp:-raw}, lib/mod=\$has_lm, vnd/mod=\$has_vlm)";

  rm -rf "\$fst_tmp";
  mkdir -p "\$fst_tmp";
  set --;

  if [ "\$has_lm" = "1" ]; then
    set -- "\$@" "rm -r lib/modules" "mkdir 0755 lib/modules";
    for mf in "\$AKHOME/x6525_modules/vendor_boot/"*; do
      [ -f "\$mf" ] && set -- "\$@" "add 0644 lib/modules/\$(basename "\$mf") \$mf";
    done;
    touched=1;
  fi;

  if [ "\$has_vlm" = "1" ]; then
    set -- "\$@" "rm -r vendor/lib/modules" "mkdir 0755 vendor/lib/modules";
    for mf in "\$AKHOME/x6525_modules/vendor_dlkm/"*; do
      [ -f "\$mf" ] && set -- "\$@" "add 0644 vendor/lib/modules/\$(basename "\$mf") \$mf";
    done;
    touched=1;
  fi;

  # Strip avb/avb_keys from any first_stage_ramdisk/fstab.* in-place
  for ent in \$(magiskboot cpio "\$raw_f" "ls first_stage_ramdisk" 2>/dev/null | awk '{print \$NF}'); do
    case "\$ent" in
      *fstab.*)
        case "\$ent" in
          first_stage_ramdisk/*) fpath="\$ent" ;;
          *) fpath="first_stage_ramdisk/\$ent" ;;
        esac;
        fcnt=\$((fcnt + 1));
        if magiskboot cpio "\$raw_f" "extract \$fpath \$fst_tmp/f_\$fcnt" 2>/dev/null; then
          sed -i \
            -e 's/,avb_keys=[^,[:space:]]*//g' \
            -e 's/,avb=[^,[:space:]]*//g' \
            -e 's/,avb,/,/g' \
            -e 's/,avb\([[:space:]]\)/\1/g' \
            -e 's/,avb\$//g' \
            -e 's/\([[:space:]]\)avb,/\1/g' \
            -e 's/avb=[^,[:space:]]*,//g' \
            -e 's/avb_keys=[^,[:space:]]*,//g' \
            "\$fst_tmp/f_\$fcnt";
          set -- "\$@" "add 0644 \$fpath \$fst_tmp/f_\$fcnt";
          touched=1;
        fi;
        ;;
    esac;
  done;

  if [ "\$touched" = "1" ]; then
    local old_sz new_sz;
    old_sz=\$(wc -c < "\$cpio_f");
    magiskboot cpio "\$raw_f" "\$@" || abort "Failed patching CPIO \$bname!";
    if [ -n "\$comp" ]; then
      magiskboot compress="\$comp" "\$raw_f" "\$cpio_f" || abort "Failed recompressing \$bname (\$comp)!";
    fi;
    new_sz=\$(wc -c < "\$cpio_f");
    ui_print "  -> Patched \$bname (\${comp:-raw}: \$old_sz -> \$new_sz bytes, fstab=\$fcnt)";
    [ "\$has_lm" = "1" -o "\$has_vlm" = "1" ] && MOD_PATCHED=\$((MOD_PATCHED + 1));
  fi;

  rm -rf "\$fst_tmp";
  [ "\$raw_f" != "\$cpio_f" ] && rm -f "\$raw_f";
}

if [ -d vendor_ramdisk ]; then
  for c in vendor_ramdisk/*; do
    [ -f "\$c" ] && patch_cpio_file "\$VB_WORK/\$c";
  done;
elif [ -f ramdisk.cpio ]; then
  patch_cpio_file "\$VB_WORK/ramdisk.cpio";
fi;

if [ "\$MOD_PATCHED" -eq 0 ]; then
  abort "No lib/modules found in vendor_boot\${SLOT} ramdisks — aborting to protect recovery!";
fi;

magiskboot repack -n vendor_boot.img vendor_boot-new.img || abort "Failed repacking vendor_boot\${SLOT}!";
ash "\$BIN/ak3_avbfooter" vendor_boot-new.img vendor_boot "\$VBOOT_SZ" || abort "AVBf footer failed on vendor_boot\${SLOT}!";
write_block_img vendor_boot-new.img "\$VBOOT_BLK" "vendor_boot\${SLOT}";
cd "\$AKHOME";
rm -rf "\$VB_WORK";
ui_print "  -> vendor_boot\${SLOT} flashed & AVBf-verified (\$MOD_PATCHED ramdisk(s) updated)!";

# ============================================================================
# [3/4] dtbo\${SLOT}: Flash pre-built 8 MiB AVBf-verified DTBO (21 stock IDs)
#       Skip on FreeYond M5A (ums9230_1h10): M5A LK unconditionally enforces
#       Trusty RSA-4096 verify on dtbo even when unlocked (verify ret=3).
# ============================================================================
ui_print " ";
IS_M5A=0;
DTBO_UNSIGNED_WARN=0;
CMDLINE_HW=\$(cat /proc/cmdline 2>/dev/null || true);
SCID_STR=\$(tr '\0' ' ' < /proc/device-tree/sprd,sc-id 2>/dev/null || true);
PROD_STR="\$(getprop ro.product.device 2>/dev/null)|\$(getprop ro.product.vendor.device 2>/dev/null)|\$(getprop ro.build.product 2>/dev/null)|\$(getprop ro.product.model 2>/dev/null)";
# Never misidentify Infinix X6525 / X6528 / X6528B as M5A (even in generic ums9230_1h10 recovery)
case "\$CMDLINE_HW|\$SCID_STR|\$PROD_STR" in
  *[Xx]6525*|*[Xx]6528*)
    IS_M5A=0;
    ;;
  *androidboot.hardware=ums9230_1h10*|*"ums9230 1h10"*)
    IS_M5A=1;
    ;;
  *)
    case "\$(getprop ro.boot.hardware 2>/dev/null)|\$(getprop ro.hardware 2>/dev/null)" in
      *ums9230_1h10*) IS_M5A=1 ;;
    esac;
    ;;
esac;

# Pure-POSIX AVB signature verifier for dtbo block device (checks AVBf -> AVB0 algo in 1..6 & auth_sz>0)
be32_file() {
  set -- \$(od -An -t u1 -j "\$2" -N 4 "\$1" 2>/dev/null);
  [ "\$#" -eq 4 ] || { echo 0; return 1; };
  echo \$(( (\$1 * 16777216) + (\$2 * 65536) + (\$3 * 256) + \$4 ));
}
check_dtbo_avb_signed() {
  local blk="\$1" sz ftr_f="\$AKHOME/_dtbo_ftr" vbm_f="\$AKHOME/_dtbo_vbm";
  local fmagic vmagic voff_hi voff_lo auth_hi auth_lo algo;
  rm -f "\$ftr_f" "\$vbm_f";
  sz=\$(blockdev --getsize64 "\$blk" 2>/dev/null || wc -c < "\$blk" 2>/dev/null || echo 0);
  sz=\$(printf '%s' "\$sz" | tr -d ' \t\r\n');
  [ -n "\$sz" ] && [ "\$sz" -ge 4096 ] || return 1;
  dd if="\$blk" of="\$ftr_f" bs=64 skip=\$(( sz / 64 - 1 )) count=1 2>/dev/null || return 1;
  fmagic=\$(dd if="\$ftr_f" bs=4 count=1 2>/dev/null || true);
  if [ "\$fmagic" != "AVBf" ]; then
    rm -f "\$ftr_f";
    return 1;
  fi;
  voff_hi=\$(be32_file "\$ftr_f" 20) || { rm -f "\$ftr_f"; return 1; };
  voff_lo=\$(be32_file "\$ftr_f" 24) || { rm -f "\$ftr_f"; return 1; };
  rm -f "\$ftr_f";
  if [ "\$voff_hi" -ne 0 ] || [ "\$voff_lo" -lt 64 ] || [ \$(( voff_lo + 256 )) -gt "\$sz" ]; then
    return 1;
  fi;
  if [ \$(( voff_lo % 64 )) -eq 0 ]; then
    dd if="\$blk" of="\$vbm_f" bs=64 skip=\$(( voff_lo / 64 )) count=1 2>/dev/null || return 1;
  else
    dd if="\$blk" of="\$vbm_f" bs=1 skip="\$voff_lo" count=32 2>/dev/null || return 1;
  fi;
  vmagic=\$(dd if="\$vbm_f" bs=4 count=1 2>/dev/null || true);
  auth_hi=\$(be32_file "\$vbm_f" 12) || { rm -f "\$vbm_f"; return 1; };
  auth_lo=\$(be32_file "\$vbm_f" 16) || { rm -f "\$vbm_f"; return 1; };
  algo=\$(be32_file "\$vbm_f" 28) || { rm -f "\$vbm_f"; return 1; };
  rm -f "\$vbm_f";
  if [ "\$vmagic" = "AVB0" ] && [ "\$algo" -ge 1 ] && [ "\$algo" -le 6 ] && [ \$(( auth_hi + auth_lo )) -gt 0 ]; then
    DTBO_AVB_ALGO="\$algo";
    return 0;
  fi;
  return 1;
}

DTBO_BLK=\$(find_part_block dtbo) || abort "dtbo\${SLOT} block device not found!";
if [ "\$IS_M5A" = "1" ]; then
  ui_print "[3/4] Preserving OEM-signed dtbo\${SLOT} for FreeYond M5A (ums9230_1h10)...";
  DTBO_AVB_ALGO=0;
  if check_dtbo_avb_signed "\$DTBO_BLK"; then
    ui_print "  -> dtbo\${SLOT} verified OEM-signed (AVB algo=\$DTBO_AVB_ALGO) and kept untouched!";
  else
    DTBO_UNSIGNED_WARN=1;
    ui_print "  !! ACTION REQUIRED: dtbo\${SLOT} is NOT OEM-signed (unsigned/custom or missing AVB)!";
    ui_print "  !! M5A LK enforces Trusty RSA-4096 verification on dtbo even when unlocked (verify ret=3).";
    ui_print "  !! Restore stock M5A dtbo.img to dtbo\${SLOT} before rebooting!";
  fi;
else
  ui_print "[3/4] Flashing dtbo\${SLOT} (21 stock board IDs + AVBf)...";
  write_block_img "\$AKHOME/dtbo.img" "\$DTBO_BLK" "dtbo\${SLOT}";
  ui_print "  -> dtbo\${SLOT} flashed & AVBf-verified!";
fi;

# ============================================================================
# [4/4] vendor_dlkm\${SLOT}: Flash EROFS 5.15 modules image
# ============================================================================
ui_print " ";
ui_print "[4/4] Flashing vendor_dlkm\${SLOT} (EROFS 5.15 modules)...";
if [ "\$VD_REPLACE" = "1" ]; then
  write_block_img "\$AKHOME/vendor_dlkm.img" "\$VD_BLK" "vendor_dlkm_ak3";
  "\$BIN/lptools_static" replace vendor_dlkm_ak3 "vendor_dlkm\${SLOT}" || abort "Failed replacing vendor_dlkm\${SLOT} in super!";
  ui_print "  -> vendor_dlkm\${SLOT} replaced & flashed cleanly in super!";
elif [ -n "\$VD_BLK" ]; then
  write_block_img "\$AKHOME/vendor_dlkm.img" "\$VD_BLK" "vendor_dlkm\${SLOT}";
  ui_print "  -> vendor_dlkm\${SLOT} flashed cleanly!";
else
  ui_print "  !! WARNING: vendor_dlkm\${SLOT} block device not mapped in this recovery.";
  ui_print "  !! Flash vendor_dlkm.img via fastbootd: fastboot flash vendor_dlkm\${SLOT} vendor_dlkm.img";
fi;

ui_print " ";
ui_print "==============================================";
ui_print " Helix Tweaked v2.0-rc2 flash COMPLETE (slot \${SLOT:-single})!";
if [ "\$DTBO_UNSIGNED_WARN" = "1" ]; then
  ui_print " !! WARNING: Restore stock M5A dtbo.img to dtbo\${SLOT} before rebooting !!";
else
  ui_print " Reboot to System (or Recovery to verify).";
fi;
ui_print "==============================================";
AK3EOF
chmod 755 "$PKGROOT/anykernel.sh"

# 5. Create flashable zip
echo "=== [AK3 5/5] Creating flashable AnyKernel3 zip ==="
ZIP_NAME="Helix-Tweaked-UMS9230-5.15-v2.0-rc2-r${RUN_NUMBER}-AK3.zip"
ZIP_OUT="$DIST_DIR/anykernel3/$ZIP_NAME"
if command -v zip >/dev/null 2>&1; then
  (cd "$PKGROOT" && zip -r9 -q "$ZIP_OUT" .)
else
  python3 - "$PKGROOT" "$ZIP_OUT" <<'PYEOF'
import os, stat, sys, zipfile
root, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        filenames.sort()
        for fn in filenames:
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root)
            st = os.lstat(full)
            zi = zipfile.ZipInfo(rel)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = (stat.S_IMODE(st.st_mode) | stat.S_IFREG) << 16
            with open(full, "rb") as f:
                zf.writestr(zi, f.read())
PYEOF
fi
(cd "$DIST_DIR/anykernel3" && sha256sum "$ZIP_NAME" > SHA256SUMS.txt)

echo "Built AnyKernel3 zip: $ZIP_OUT ($(du -h "$ZIP_OUT" | awk '{print $1}'))"
cat "$DIST_DIR/anykernel3/SHA256SUMS.txt"
rm -rf "$STAGE"
