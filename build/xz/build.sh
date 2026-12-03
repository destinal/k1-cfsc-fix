#!/bin/sh
# Build the static mipsel xz that the installer uses to re-compress the kernel's initramfs on
# the printer (its busybox can only decompress XZ). XZ Utils 5.8.1 (0BSD / public domain),
# zig 0.17 as the cross compiler (musl, soft float, MIPS32r2).
# SPDX-License-Identifier: GPL-2.0-only
#   build.sh [OUTDIR]
set -eu
OUT=$(realpath -m "${1:-out}")
V=5.8.1
SHA=507825b599356c10dca1cd720c9d0d0c9d5400b9de300af00e4d1ea150795543
mkdir -p "$OUT"; cd "$OUT"
[ -f xz-$V.tar.gz ] || curl -fsSLO https://github.com/tukaani-project/xz/releases/download/v$V/xz-$V.tar.gz
echo "$SHA  xz-$V.tar.gz" | sha256sum -c -
rm -rf xz-$V; tar -xzf xz-$V.tar.gz; cd xz-$V
CC="zig cc -target mipsel-linux-musleabi -mcpu=mips32r2" AR="zig ar" RANLIB="zig ranlib" \
./configure --host=mipsel-linux-musl --disable-shared --enable-static --disable-nls --disable-threads \
    --disable-xzdec --disable-lzmadec --disable-lzmainfo --disable-lzma-links --disable-scripts \
    --disable-doc --enable-small CFLAGS="-Os" LDFLAGS="-static" >/dev/null
make -j"$(nproc)" >/dev/null
cp src/xz/xz "$OUT/xz"
sha256sum "$OUT/xz"
