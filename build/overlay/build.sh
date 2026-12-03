#!/bin/sh
# Build overlay.ko for the CFS-C firmware's kernel (Linux 5.10.186, vermagic
# "5.10.186 SMP preempt mod_unload MIPS32_R5 32BIT", no MODVERSIONS, no module signing).
# SPDX-License-Identifier: GPL-2.0-only
#
#   build.sh CONFIG CROSS_COMPILE [OUTDIR]
#     CONFIG         the firmware kernel's own configuration: /proc/config.gz from the printer
#                    (gunzip it), or `scripts/extract-ikconfig vmlinux` on its unpacked kernel
#     CROSS_COMPILE  prefix of a 32-bit little-endian MIPS gcc, e.g. .../bin/mipsel-linux-
#                    (built with Buildroot 2025.02's gcc 13.4 here)
#
# Linux 5.10.186 from kernel.org (SHA-256 checked) with two local changes for the build only:
#   0001: Creality's kernel is built for Ingenic's own platform (MACH_XBURST2, SOC_X2000), which
#         mainline lacks. The Malta platform stands in, changed to select what the X2000 does
#         where it matters to a module's binary interface: 32-byte cache lines
#         (MIPS_L1_CACHE_SHIFT=5), WEAK_ORDERING and WEAK_REORDERING_BEYOND_LLSC (the memory
#         barriers), MMU_NOTIFIER (struct mm_struct), SMP without MT/CPS, no ZONE_DMA.
#   0002: scripts/extract-cert without OpenSSL's ENGINE API (the build host's OpenSSL has none).
# Then: the firmware's configuration, MACH_XBURST2 -> MIPS_MALTA, MIPS_MT_SMP off,
# OVERLAY_FS=m, olddefconfig, modules_prepare, M=fs/overlayfs. The script compares the result's
# configuration with the firmware's for the options that shape a module's binary interface.
set -eu
CONFIG=$(realpath "$1"); CC=$2; OUT=$(realpath -m "${3:-out}")
HERE=$(cd "$(dirname "$0")" && pwd)
V=5.10.186
SHA=1e60296a135d272bb7ce645f6ae68fbd4ffd1972cb4b82c38c6faa1172481be3
mkdir -p "$OUT"; cd "$OUT"
[ -f linux-$V.tar.xz ] || curl -fsSLO https://cdn.kernel.org/pub/linux/kernel/v5.x/linux-$V.tar.xz
echo "$SHA  linux-$V.tar.xz" | sha256sum -c -
rm -rf linux-$V build; tar -xJf linux-$V.tar.xz
cd linux-$V
patch -p1 < "$HERE/0001-malta-as-x2000-abi.patch"
patch -p1 < "$HERE/0002-extract-cert-without-engine.patch"
mkdir -p ../build
sed 's/^CONFIG_MACH_XBURST2=y/CONFIG_MIPS_MALTA=y/; s/^# CONFIG_OVERLAY_FS is not set/CONFIG_OVERLAY_FS=m/' "$CONFIG" > ../build/.config
echo "# CONFIG_MIPS_MT_SMP is not set" >> ../build/.config
M="make ARCH=mips CROSS_COMPILE=$CC O=../build"
$M olddefconfig >/dev/null
for o in SMP PREEMPT NR_CPUS CPU_MIPS32_R5 32BIT HIGHMEM PAGE_SIZE_4KB MIPS_L1_CACHE_SHIFT \
         WEAK_ORDERING WEAK_REORDERING_BEYOND_LLSC MMU_NOTIFIER DEBUG_SPINLOCK DEBUG_LOCK_ALLOC \
         MODVERSIONS MODULE_SIG ZONE_DMA FS_POSIX_ACL FSNOTIFY FILE_LOCKING QUOTA SECURITY \
         CPU_LITTLE_ENDIAN MIPS_MT_SMP LOCKDEP MEMCG CGROUPS; do
    a=$(grep -E "^CONFIG_$o=" "$CONFIG" | head -1); b=$(grep -E "^CONFIG_$o=" ../build/.config | head -1)   # "not set" = absent
    [ "$a" = "$b" ] || { echo "configuration differs from the firmware's: '$a' vs '$b'"; exit 1; }
done
$M -j"$(nproc)" modules_prepare >/dev/null
$M -j"$(nproc)" M=fs/overlayfs modules >/dev/null
"${CC}strip" --strip-debug -o "$OUT/overlay.ko" ../build/fs/overlayfs/overlay.ko
modinfo -F vermagic "$OUT/overlay.ko"
sha256sum "$OUT/overlay.ko"
